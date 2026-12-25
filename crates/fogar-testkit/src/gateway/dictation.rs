//! `/speech/dictation` (client-protocol §16), as gateway 5.0.0's `api/dictation_routes.py` runs
//! it, with 5.22's `dictation_incomplete` before every 4901 and 1011 of its own:
//! - handshake `{protocol, token}` (same closes as `/ws/stream`: 4001 binary, 4002 too large, 4000
//!   invalid, 4003 protocol, 4010 key, 4011 scope; 4900 timeout), then 4901 with the STT off
//!   (`MockConfig::voice = false`); NO `ready`: audio may follow at once;
//! - binary f32 frames; `transcription_partial` every `partial_every_frames`, a `transcription`
//!   (a whole sentence) every `dictation_final_every_frames`; anything else in text is ignored;
//! - `end`, `dictation_idle` without a frame or `dictation_max` end the take: an open sentence
//!   gets its partial and final and the socket closes 1000 (GUESSED: the mock's STT finishes it);
//!   nothing open: 1000 after `dictation_settle`, nothing repeated. With `dictation_hang_final` the
//!   STT finishes nothing at the end of the take: a partial already said waits `dictation_final_wait` and closes 4901,
//!   otherwise 1000 after `dictation_settle` (the gateway's `pending`);
//! - one dictation per device: a new one closes the previous with 4901; `Ctl::Close` plays a
//!   revocation (4200) or anything else, also during the wait after the take;
//! - `dictation_incomplete` ends a take as one that lost text: what was heard, the message, and
//!   4901 (1011 for `stt_failed`). `dictation_explains = false`: closes without the message.
//!
//! Source: fogar-gateway `d77a805` (v5.0.0), `api/dictation_routes.py` and `core/config.py`.
//! The message is from the doc at the pin (5.22.1). NOT modelled: 1011 for an unreadable device
//! config.

use super::driver::{ClientIn, Ctl, MockConfig, ServerOut, ServerTransport, SharedLog};
use fogar_proto::{
    ClientMsg,
    client::PROTOCOL_VERSION,
    close::{CLOSE_INTERNAL_ERROR, CLOSE_SPEECH_UNAVAILABLE},
    decode_client, decode_dictation_handshake,
    limits::HANDSHAKE_MAX_CHARS,
    server::{DictationIncomplete, IncompleteReason, ServerMsg, Transcription},
};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};
use tokio::{sync::mpsc, time::Instant};

/// The device's open dictation (its control channel): a new one closes it with 4901.
pub(crate) type DictationSlot = Arc<Mutex<Option<mpsc::Sender<Ctl>>>>;

const SPEECH_UNAVAILABLE: &str = "speech unavailable";
/// `Close.NORMAL`'s reason.
const NORMAL: &str = "session ended";
/// `CREDENTIAL_MAX_LEN`: a longer token is an invalid handshake (4000).
const TOKEN_MAX_CHARS: usize = 1024;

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
        text_sent: AtomicBool::new(false),
    };
    if d.handshake(&mut t).await {
        let previous = slot.lock().unwrap().replace(me.clone());
        if let Some(previous) = previous {
            let _ = previous.try_send(Ctl::Replaced);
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
    /// A `transcription` went out in this take.
    text_sent: AtomicBool,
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
        if hs.token.is_empty() || hs.token.chars().count() > TOKEN_MAX_CHARS {
            return self.refuse(t, 4000, "invalid handshake").await;
        }
        if hs.token != self.cfg.client_key {
            return self.refuse(t, 4010, "invalid or inactive credential").await;
        }
        if self.cfg.missing_scope {
            return self.refuse(t, 4011, "missing scope").await;
        }
        if !self.cfg.voice {
            self.log.lock().unwrap().handshakes_rejected += 1;
            self.incomplete(t, IncompleteReason::SpeechOff).await;
            return false;
        }
        self.log.lock().unwrap().handshakes_ok += 1;
        true
    }

    /// The take's text may be incomplete: says why, then closes.
    async fn incomplete<T: ServerTransport>(&self, t: &mut T, reason: IncompleteReason) {
        if self.cfg.dictation_explains {
            let text_sent = self.text_sent.load(Ordering::Relaxed);
            let m = ServerMsg::DictationIncomplete(DictationIncomplete { reason, text_sent });
            if !self.say(t, &m).await {
                return;
            }
        }
        if reason == IncompleteReason::SttFailed {
            self.close(t, CLOSE_INTERNAL_ERROR, "internal error").await;
        } else {
            self.close(t, CLOSE_SPEECH_UNAVAILABLE, SPEECH_UNAVAILABLE)
                .await;
        }
    }

    async fn say<T: ServerTransport>(&self, t: &mut T, m: &ServerMsg) -> bool {
        if matches!(m, ServerMsg::Transcription(_)) {
            self.text_sent.store(true, Ordering::Relaxed);
        }
        t.send(ServerOut::Text(
            serde_json::to_string(m).expect("server msg serialises"),
        ))
        .await
    }

    /// A partial never carries the `dictation_id`; a final does when `MockConfig::dictation_id`
    /// is set (G2: the same one for every final of the take).
    fn sentence(&self, is_final: bool) -> Transcription {
        Transcription {
            text: self.cfg.transcript.clone(),
            dictation_id: self.cfg.dictation_id.clone().filter(|_| is_final),
        }
    }

    async fn take<T: ServerTransport>(&self, t: &mut T, ctl: &mut mpsc::Receiver<Ctl>) {
        let deadline = Instant::now() + self.cfg.dictation_max;
        let mut frames: u64 = 0;
        // Audio since the last final: the sentence still open.
        let mut open = false;
        // The last thing said was a partial (the gateway's `pending`).
        let mut pending = false;
        let mut idle = (Instant::now() + self.cfg.dictation_idle).min(deadline);
        let ended = loop {
            let inp = tokio::select! {
                biased;
                cmd = ctl.recv() => {
                    match cmd {
                        Some(Ctl::Close { code, reason }) => self.close(t, code, &reason).await,
                        Some(Ctl::Replaced) => {
                            self.incomplete(t, IncompleteReason::Replaced).await;
                        }
                        Some(Ctl::Abort) | None => {}
                        // Not a dictation thing: ignored, the idle clock keeps running.
                        Some(Ctl::Push) => continue,
                    }
                    break Ended::Gone;
                }
                // Before the client: a client that always has a frame ready cannot hold off the
                // maximum (the gateway checks `left` on every loop).
                () = tokio::time::sleep_until(idle) => break Ended::Take,
                inp = t.recv() => inp,
            };
            // Any client frame resets the idle clock (`wait_for(receive, min(left, IDLE_S))`).
            idle = (Instant::now() + self.cfg.dictation_idle).min(deadline);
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
                    if every(self.cfg.partial_every_frames) {
                        if !self
                            .say(t, &ServerMsg::TranscriptionPartial(self.sentence(false)))
                            .await
                        {
                            break Ended::Gone;
                        }
                        pending = true;
                    }
                    if every(self.cfg.dictation_final_every_frames) {
                        if !self
                            .say(t, &ServerMsg::Transcription(self.sentence(true)))
                            .await
                        {
                            break Ended::Gone;
                        }
                        open = false;
                        pending = false;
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
        // GUESSED (the mock's STT): an open sentence (audio since the last final) is finished at
        // the end of the take, its partial then its final, unless `dictation_hang_final`.
        if open && !self.cfg.dictation_hang_final {
            if self
                .say(t, &ServerMsg::TranscriptionPartial(self.sentence(false)))
                .await
                && self
                    .say(t, &ServerMsg::Transcription(self.sentence(true)))
                    .await
            {
                match self.cfg.dictation_incomplete {
                    Some(reason) => self.incomplete(t, reason).await,
                    None => self.close(t, 1000, NORMAL).await,
                }
            }
            return;
        }
        if let Some(reason) = self.cfg.dictation_incomplete {
            self.incomplete(t, reason).await;
            return;
        }
        // As the gateway: a half-said sentence (a partial without its final) waits `FINAL_S`
        // and then closes 4901; nothing half-said waits `SETTLE_S` and closes 1000. Either wait
        // still hears a revocation, a new dictation (4901 at once) or the client leaving.
        let wait = if pending {
            self.cfg.dictation_final_wait
        } else {
            self.cfg.dictation_settle
        };
        let until = Instant::now() + wait;
        loop {
            tokio::select! {
                biased;
                cmd = ctl.recv() => match cmd {
                    Some(Ctl::Close { code, reason }) => {
                        self.close(t, code, &reason).await;
                        return;
                    }
                    Some(Ctl::Replaced) => {
                        self.incomplete(t, IncompleteReason::Replaced).await;
                        return;
                    }
                    Some(Ctl::Push) => {}
                    Some(Ctl::Abort) | None => return,
                },
                // Before the client: the gateway does not read at all during this wait.
                () = tokio::time::sleep_until(until) => {
                    if pending {
                        self.incomplete(t, IncompleteReason::NoFinal).await;
                    } else {
                        self.close(t, 1000, NORMAL).await;
                    }
                    return;
                }
                inp = t.recv() => match inp {
                    Some(ClientIn::Closed) => {
                        self.log.lock().unwrap().client_closes += 1;
                        return;
                    }
                    None => return,
                    Some(_) => {} // after the take: ignored
                },
            }
        }
    }
}
