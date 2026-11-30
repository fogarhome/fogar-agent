//! `/speech/dictation` (client-protocol §16), as gateway 5.0.0's `api/dictation_routes.py` runs
//! it. The doc at the pin is older on how a take ends (it says "no final after `end`: 4901"); the
//! released code is what this follows:
//! - handshake `{protocol, token}` (same closes as `/ws/stream`: 4001 binary, 4002 too large, 4000
//!   invalid, 4003 protocol, 4010 key, 4011 scope; 4900 timeout), then 4901 with the STT off
//!   (`MockConfig::voice = false`); NO `ready`: audio may follow at once;
//! - binary f32 frames; `transcription_partial` every `partial_every_frames`, a `transcription`
//!   (a whole sentence) every `dictation_final_every_frames`; anything else in text is ignored;
//! - `end`, `dictation_idle` without audio or `dictation_max` end the take: the sentence still
//!   open gets its partial and final and the socket closes 1000 (no audio since the last final:
//!   1000 after `dictation_settle`, nothing repeated); with `dictation_hang_final` the final never
//!   comes and the close is 4901 after `dictation_final_wait`;
//! - one dictation per device: a new one closes the previous with 4901; `Ctl::Close` plays a
//!   revocation (4200) or anything else.

use super::driver::{ClientIn, Ctl, MockConfig, ServerOut, ServerTransport, SharedLog};
use fogar_proto::{
    ClientMsg,
    client::PROTOCOL_VERSION,
    close::CLOSE_SPEECH_UNAVAILABLE,
    decode_client, decode_dictation_handshake,
    limits::HANDSHAKE_MAX_CHARS,
    server::{ServerMsg, Transcription},
};
use std::sync::{Arc, Mutex};
use tokio::{sync::mpsc, time::Instant};

/// The device's open dictation (its control channel): a new one closes it with 4901.
pub(crate) type DictationSlot = Arc<Mutex<Option<mpsc::Sender<Ctl>>>>;

const SPEECH_UNAVAILABLE: &str = "speech unavailable";

/// How the take loop ended.
enum Ended {
    /// `end`, idle or the maximum: the open sentence is finished, then the socket closes.
    Take,
    /// Closed already (by the client, a control, or the transport is gone).
    Gone,
}

/// Runs one `/speech/dictation` connection to completion. `me` is this connection's own control
/// sender (kept in `slot` while it is the device's dictation).
pub(crate) async fn run_dictation<T: ServerTransport>(
    mut t: T,
    cfg: MockConfig,
    log: SharedLog,
    slot: DictationSlot,
    me: mpsc::Sender<Ctl>,
    mut ctl: mpsc::Receiver<Ctl>,
) {
    {
        let mut l = log.lock().unwrap();
        l.connections += 1;
        l.live += 1;
    }
    let d = Dictation {
        cfg,
        log: log.clone(),
    };
    if d.handshake(&mut t).await {
        let previous = slot.lock().unwrap().replace(me.clone());
        if let Some(previous) = previous {
            let _ = previous.try_send(Ctl::Close {
                code: CLOSE_SPEECH_UNAVAILABLE,
                reason: SPEECH_UNAVAILABLE.into(),
            });
        }
        d.take(&mut t, &mut ctl).await;
        let mut s = slot.lock().unwrap();
        if s.as_ref().is_some_and(|x| x.same_channel(&me)) {
            *s = None;
        }
    }
    log.lock().unwrap().live -= 1;
}

struct Dictation {
    cfg: MockConfig,
    log: SharedLog,
}

impl Dictation {
    async fn close<T: ServerTransport>(&self, t: &mut T, code: u16, reason: &str) {
        if self.cfg.record {
            self.log
                .lock()
                .unwrap()
                .closes_sent
                .push((code, reason.to_owned()));
        }
        t.close(code, reason).await;
    }

    async fn refuse<T: ServerTransport>(&self, t: &mut T, code: u16, reason: &str) -> bool {
        self.log.lock().unwrap().handshakes_rejected += 1;
        self.close(t, code, reason).await;
        false
    }

    async fn handshake<T: ServerTransport>(&self, t: &mut T) -> bool {
        let by = Instant::now() + self.cfg.handshake_timeout;
        let inp = tokio::select! {
            inp = t.recv() => inp,
            () = tokio::time::sleep_until(by) => {
                return self.refuse(t, 4900, "handshake timeout").await;
            }
        };
        let text = match inp {
            Some(ClientIn::Text(s)) => s,
            Some(ClientIn::Binary(_)) => {
                return self.refuse(t, 4001, "handshake must be a text frame").await;
            }
            Some(ClientIn::Closed) | None => return false,
        };
        if text.chars().count() > HANDSHAKE_MAX_CHARS {
            return self.refuse(t, 4002, "handshake too large").await;
        }
        let Some(obj) = serde_json::from_str::<serde_json::Value>(&text)
            .ok()
            .and_then(|v| v.as_object().cloned())
        else {
            return self.refuse(t, 4000, "invalid handshake").await;
        };
        // The protocol is checked before the token (`_handshake`: 4003 first).
        if obj.get("protocol").and_then(serde_json::Value::as_u64)
            != Some(u64::from(PROTOCOL_VERSION))
        {
            return self.refuse(t, 4003, "protocol version not supported").await;
        }
        let Ok(hs) = decode_dictation_handshake(&text) else {
            return self.refuse(t, 4000, "invalid handshake").await;
        };
        if hs.token.is_empty() {
            return self.refuse(t, 4000, "invalid handshake").await;
        }
        if hs.token != self.cfg.client_key {
            return self.refuse(t, 4010, "invalid or inactive credential").await;
        }
        if self.cfg.missing_scope {
            return self.refuse(t, 4011, "missing scope").await;
        }
        if !self.cfg.voice {
            return self
                .refuse(t, CLOSE_SPEECH_UNAVAILABLE, SPEECH_UNAVAILABLE)
                .await;
        }
        self.log.lock().unwrap().handshakes_ok += 1;
        true
    }

    async fn say<T: ServerTransport>(&self, t: &mut T, m: &ServerMsg) -> bool {
        t.send(ServerOut::Text(
            serde_json::to_string(m).expect("server msg serialises"),
        ))
        .await
    }

    fn sentence(&self) -> Transcription {
        Transcription {
            text: self.cfg.transcript.clone(),
        }
    }

    async fn take<T: ServerTransport>(&self, t: &mut T, ctl: &mut mpsc::Receiver<Ctl>) {
        let deadline = Instant::now() + self.cfg.dictation_max;
        let mut frames: u64 = 0;
        // Audio since the last final: the sentence still open.
        let mut open = false;
        let ended = loop {
            let idle = (Instant::now() + self.cfg.dictation_idle).min(deadline);
            let inp = tokio::select! {
                biased;
                cmd = ctl.recv() => {
                    match cmd {
                        Some(Ctl::Close { code, reason }) => self.close(t, code, &reason).await,
                        Some(Ctl::Abort) | None => {}
                        Some(Ctl::Push) => continue,
                    }
                    break Ended::Gone;
                }
                inp = t.recv() => inp,
                () = tokio::time::sleep_until(idle) => break Ended::Take,
            };
            match inp {
                Some(ClientIn::Binary(b)) => {
                    {
                        let mut l = self.log.lock().unwrap();
                        l.audio_frames += 1;
                        l.audio_bytes += b.len() as u64;
                    }
                    frames += 1;
                    open = true;
                    let every =
                        |n: Option<u64>| n.is_some_and(|n| n > 0 && frames.is_multiple_of(n));
                    if every(self.cfg.partial_every_frames)
                        && !self
                            .say(t, &ServerMsg::TranscriptionPartial(self.sentence()))
                            .await
                    {
                        break Ended::Gone;
                    }
                    if every(self.cfg.dictation_final_every_frames) {
                        if !self
                            .say(t, &ServerMsg::Transcription(self.sentence()))
                            .await
                        {
                            break Ended::Gone;
                        }
                        open = false;
                    }
                }
                Some(ClientIn::Text(s)) => {
                    let ty = match decode_client(&s) {
                        Ok(ClientMsg::End) => Some("end".to_owned()),
                        _ => serde_json::from_str::<serde_json::Value>(&s)
                            .ok()
                            .and_then(|v| {
                                v.get("type").and_then(|x| x.as_str()).map(str::to_owned)
                            }),
                    };
                    let end = ty.as_deref() == Some("end");
                    if let Some(ty) = ty.filter(|_| self.cfg.record) {
                        self.log.lock().unwrap().client_msgs.push(ty);
                    }
                    if end {
                        break Ended::Take;
                    }
                }
                Some(ClientIn::Closed) => {
                    self.log.lock().unwrap().client_closes += 1;
                    break Ended::Gone;
                }
                None => break Ended::Gone,
            }
        };
        if matches!(ended, Ended::Gone) {
            return;
        }
        if !open {
            // Nothing half-said: a moment in case the last audio still gives a final, then 1000.
            tokio::time::sleep(self.cfg.dictation_settle).await;
            self.close(t, 1000, "").await;
            return;
        }
        if !self
            .say(t, &ServerMsg::TranscriptionPartial(self.sentence()))
            .await
        {
            return;
        }
        if self.cfg.dictation_hang_final {
            tokio::time::sleep(self.cfg.dictation_final_wait).await;
            self.close(t, CLOSE_SPEECH_UNAVAILABLE, SPEECH_UNAVAILABLE)
                .await;
            return;
        }
        if self
            .say(t, &ServerMsg::Transcription(self.sentence()))
            .await
        {
            self.close(t, 1000, "").await;
        }
    }
}
