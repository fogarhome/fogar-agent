//! One `/speech/dictation` per take (S4 PR 5b; gateway 5.0.0 `dictation_routes.py`). The engine
//! spawns [`run`] into its own `JoinSet` when the consent gate opens a take, feeds it the take's
//! audio and tells it how the take ended; the task returns an [`Outcome`] (what was heard and how
//! the socket ended). It never reconnects and never opens a take: any failure ends the take.
//!
//! - Connect under `connect_timeout`; the handshake `{protocol, token}` goes first (no `ready`
//!   comes back: audio follows at once). The token is only read here, never printed.
//! - Audio arrives over `queues::DICTATION_AUDIO` (the engine `try_send`s; full = the engine cuts
//!   the take to Review). Each write runs under `write_timeout`.
//! - [`Finish::End`]: the queued audio goes out, then `{"type":"end"}`; the gateway finishes the
//!   open sentence and closes (1000, or 4901 for a sentence left without its final). Past
//!   `end_wait` the task closes itself. [`Finish::Discard`] (or the handle dropped): closes at
//!   once, without `end`.
//! - Finals are joined (one space) and capped at `SEND_TEXT_MAX_BYTES` here, in the task: they
//!   come back in the [`Outcome`], never through a lossy queue. Partials go to the engine for the
//!   live line over `queues::DICTATION_PARTIALS` (shed newest when full, counted).

use crate::{
    conversation::cut,
    stats::Stats,
    time::{deadline, sleep_until_opt},
};
use fogar_ports::{
    clock::{Clock, Mono},
    gateway::{Frame, GatewayAddr, GatewayLink, LinkEvent, LinkSession, WsRoute},
    ipc::SEND_TEXT_MAX_BYTES,
};
use fogar_proto::{
    ClientMsg, ServerMsg,
    client::{DictationHandshake, PROTOCOL_VERSION},
    decode_server, encode_client, encode_dictation_handshake,
};
use secrecy::{ExposeSecret, SecretString, zeroize::Zeroizing};
use std::{borrow::Cow, sync::Arc, time::Duration};
use tokio::sync::{mpsc, oneshot};

/// On agent stop, how long the discarded dictations get to close their socket before they are
/// aborted (inside the ingress phase, next to the capture release).
pub(crate) const CLOSE_ON_STOP: Duration = Duration::from_millis(500);

/// How the person's take ended, as the dictation must act on it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Finish {
    /// Send `end` and wait for the gateway's close.
    End,
    /// Close without `end`: nothing heard matters.
    Discard,
}

/// How a dictation ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Ending {
    /// The gateway closed with this code.
    Closed(u16),
    /// Connect, handshake or a write failed, or the transport died without a close.
    Failed,
    /// No close within `end_wait` after `end`.
    TimedOut,
    /// The engine discarded it.
    Discarded,
}

/// What a dictation heard and how it ended. `Debug` prints sizes only.
pub(crate) struct Outcome {
    pub(crate) take: u64,
    pub(crate) ending: Ending,
    /// `end` went out before the dictation ended.
    pub(crate) sent_end: bool,
    /// The finals in order, joined by a space; at most `SEND_TEXT_MAX_BYTES`.
    pub(crate) text: String,
    /// The last partial not followed by its final (a sentence left hanging).
    pub(crate) hanging: String,
}

impl std::fmt::Debug for Outcome {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Outcome")
            .field("take", &self.take)
            .field("ending", &self.ending)
            .field("sent_end", &self.sent_end)
            .field("text_bytes", &self.text.len())
            .field("hanging_bytes", &self.hanging.len())
            .finish()
    }
}

/// Appends `s` (trimmed) to `text` after a space, never past `SEND_TEXT_MAX_BYTES` (cut at a
/// char boundary; once full it stays as it is).
pub(crate) fn join(text: &mut String, s: &str) {
    let s = s.trim();
    let sep = usize::from(!text.is_empty());
    let room = SEND_TEXT_MAX_BYTES.saturating_sub(text.len() + sep);
    let piece = cut(s, room);
    if piece.is_empty() {
        return;
    }
    if sep == 1 {
        text.push(' ');
    }
    text.push_str(piece);
}

/// The deadlines of one dictation (from `Config`).
#[derive(Debug, Clone, Copy)]
pub(crate) struct Limits {
    pub(crate) connect: Duration,
    pub(crate) write: Duration,
    pub(crate) close: Duration,
    pub(crate) end_wait: Duration,
}

/// Everything one dictation task owns.
pub(crate) struct Task<C, L> {
    pub(crate) clock: Arc<C>,
    pub(crate) link: Arc<L>,
    pub(crate) stats: Arc<Stats>,
    pub(crate) limits: Limits,
    pub(crate) take: u64,
    pub(crate) addr: GatewayAddr,
    pub(crate) token: SecretString,
    pub(crate) audio: mpsc::Receiver<Vec<u8>>,
    pub(crate) finish: oneshot::Receiver<Finish>,
    /// `(take, partial)` to the engine's live line.
    pub(crate) partials: mpsc::Sender<(u64, String)>,
}

impl<C: Clock, L: GatewayLink> Task<C, L> {
    /// Runs the dictation to its end. Every await is a cancel-safe `select!` branch or under a
    /// deadline; the session is closed (under `close`) whatever happened.
    pub(crate) async fn run(mut self) -> Outcome {
        let mut out = Outcome {
            take: self.take,
            ending: Ending::Failed,
            sent_end: false,
            text: String::new(),
            hanging: String::new(),
        };
        let clock = self.clock.clone();
        let link = self.link.clone();
        // An `end` asked while connecting is sent once connected; a discard stops here.
        let mut ended = false;
        let mut s = {
            let connect = deadline(
                &*clock,
                self.limits.connect,
                link.connect(&self.addr, WsRoute::Dictation),
            );
            tokio::pin!(connect);
            loop {
                tokio::select! {
                    biased;
                    f = &mut self.finish, if !ended => match f {
                        Ok(Finish::End) => ended = true,
                        Ok(Finish::Discard) | Err(_) => {
                            out.ending = Ending::Discarded;
                            return out;
                        }
                    },
                    r = &mut connect => match r {
                        Some(Ok(s)) => break s,
                        _ => return out,
                    },
                }
            }
        };
        out.ending = self.session(&mut s, ended, &mut out).await;
        let _ = deadline(&*clock, self.limits.close, s.close(1000, "")).await;
        out
    }

    async fn write<S: LinkSession>(&self, s: &mut S, f: Frame) -> bool {
        matches!(
            deadline(&*self.clock, self.limits.write, s.send(f)).await,
            Some(Ok(()))
        )
    }

    /// The queued audio, then `end`. `false`: a write failed.
    async fn end<S: LinkSession>(&mut self, s: &mut S) -> bool {
        while let Ok(buf) = self.audio.try_recv() {
            if !self.write(s, Frame::Binary(buf)).await {
                return false;
            }
        }
        match encode_client(&ClientMsg::End) {
            Ok(end) => self.write(s, Frame::Text(end)).await,
            Err(_) => false,
        }
    }

    fn heard(&self, text: &str, out: &mut Outcome) {
        match decode_server(text) {
            Ok(ServerMsg::TranscriptionPartial(p)) => {
                out.hanging.clear();
                out.hanging
                    .push_str(cut(p.text.trim(), SEND_TEXT_MAX_BYTES));
                if self.partials.try_send((self.take, p.text)).is_err() {
                    Stats::inc(&self.stats.dictation_partials_shed);
                }
            }
            Ok(ServerMsg::Transcription(t)) => {
                join(&mut out.text, &t.text);
                out.hanging.clear();
            }
            // Nothing else is said on a dictation; ignored.
            _ => {}
        }
    }

    async fn session<S: LinkSession>(
        &mut self,
        s: &mut S,
        ended: bool,
        out: &mut Outcome,
    ) -> Ending {
        let hs = encode_dictation_handshake(&DictationHandshake {
            protocol: PROTOCOL_VERSION,
            token: Cow::Borrowed(self.token.expose_secret()),
        })
        .map(Zeroizing::new);
        let Ok(hs) = hs else {
            return Ending::Failed;
        };
        // shortcut: the transport's copy of the handshake (the `Frame`) cannot be wiped; ours is,
        // on drop. Upgrade when the port takes a zeroizing frame.
        if !self.write(s, Frame::Text(hs.as_str().to_owned())).await {
            return Ending::Failed;
        }
        drop(hs);
        let mut end_by: Option<Mono> = None;
        let mut finish_open = !ended;
        let mut audio_open = true;
        if ended {
            if !self.end(s).await {
                return Ending::Failed;
            }
            out.sent_end = true;
            end_by = Some(self.clock.now().saturating_add(self.limits.end_wait));
        }
        loop {
            tokio::select! {
                biased;
                f = &mut self.finish, if finish_open => {
                    finish_open = false;
                    match f {
                        Ok(Finish::End) => {
                            if !self.end(s).await {
                                return Ending::Failed;
                            }
                            out.sent_end = true;
                            end_by = Some(self.clock.now().saturating_add(self.limits.end_wait));
                        }
                        Ok(Finish::Discard) | Err(_) => return Ending::Discarded,
                    }
                }
                ev = s.recv() => match ev {
                    Some(LinkEvent::Frame(Frame::Text(t))) => self.heard(&t, out),
                    Some(LinkEvent::Frame(Frame::Binary(_))) => {}
                    Some(LinkEvent::Closed { code, .. }) => return Ending::Closed(code),
                    None => return Ending::Failed,
                },
                a = self.audio.recv(), if audio_open && end_by.is_none() => match a {
                    Some(buf) => {
                        if !self.write(s, Frame::Binary(buf)).await {
                            return Ending::Failed;
                        }
                    }
                    // The engine dropped the handle: its finish (dropped too) ends the task.
                    None => audio_open = false,
                },
                () = sleep_until_opt(&*self.clock, end_by), if end_by.is_some() => {
                    return Ending::TimedOut;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::disallowed_methods)]
    use super::*;
    use fogar_testkit::{FakeGatewayLink, MockConfig, TestClock};

    struct Run {
        audio: mpsc::Sender<Vec<u8>>,
        finish: Option<oneshot::Sender<Finish>>,
        partials: mpsc::Receiver<(u64, String)>,
        task: tokio::task::JoinHandle<Outcome>,
        link: FakeGatewayLink,
    }

    fn limits() -> Limits {
        Limits {
            connect: Duration::from_secs(10),
            write: Duration::from_secs(5),
            close: Duration::from_secs(1),
            end_wait: Duration::from_secs(15),
        }
    }

    fn start(cfg: MockConfig, token: &str) -> Run {
        let link = FakeGatewayLink::new(cfg);
        let (audio, audio_rx) = mpsc::channel(150);
        let (finish, finish_rx) = oneshot::channel();
        let (ptx, partials) = mpsc::channel(8);
        let t = Task {
            clock: Arc::new(TestClock::new()),
            link: Arc::new(link.clone()),
            stats: Arc::new(Stats::default()),
            limits: limits(),
            take: 7,
            addr: link.addr(),
            token: token.to_owned().into(),
            audio: audio_rx,
            finish: finish_rx,
            partials: ptx,
        };
        Run {
            audio,
            finish: Some(finish),
            partials,
            task: tokio::spawn(t.run()),
            link,
        }
    }

    const KEY: &str = "test-client-key";

    async fn speak(r: &Run, frames: usize) {
        for _ in 0..frames {
            r.audio.send(vec![0; 1280]).await.unwrap();
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    #[test]
    fn finals_are_joined_and_capped_at_a_char_boundary() {
        let mut t = String::new();
        join(&mut t, " pon la serie ");
        join(&mut t, "");
        join(&mut t, "y la luz");
        assert_eq!(t, "pon la serie y la luz");
        let long = "é".repeat(SEND_TEXT_MAX_BYTES);
        join(&mut t, &long);
        assert!(t.len() <= SEND_TEXT_MAX_BYTES, "{}", t.len());
        assert!(t.starts_with("pon la serie y la luz é"));
        let full = t.clone();
        join(&mut t, "más");
        assert_eq!(t, full, "never grows past the cap");
    }

    #[tokio::test(start_paused = true)]
    async fn end_sends_the_audio_then_end_and_returns_the_finals() {
        let mut r = start(
            MockConfig {
                partial_every_frames: Some(5),
                dictation_final_every_frames: Some(20),
                ..MockConfig::default()
            },
            KEY,
        );
        speak(&r, 30).await;
        r.finish.take().unwrap().send(Finish::End).unwrap();
        let o = r.task.await.unwrap();
        assert_eq!(o.ending, Ending::Closed(1000));
        assert!(o.sent_end);
        assert_eq!(o.text, "pon la serie pon la serie");
        assert_eq!(o.hanging, "");
        let log = r.link.log();
        assert_eq!(log.audio_frames, 30);
        assert_eq!(log.client_msgs, ["end"]);
        let (take, p) = r.partials.recv().await.unwrap();
        assert_eq!((take, p.as_str()), (7, "pon la serie"));
    }

    #[tokio::test(start_paused = true)]
    async fn discard_closes_without_end() {
        let mut r = start(MockConfig::default(), KEY);
        speak(&r, 10).await;
        drop(r.finish.take());
        let o = r.task.await.unwrap();
        assert_eq!((o.ending, o.sent_end), (Ending::Discarded, false));
        tokio::time::sleep(Duration::from_millis(100)).await;
        let log = r.link.log();
        assert!(log.client_msgs.is_empty());
        assert_eq!((log.client_closes, r.link.live_server_tasks()), (1, 0));
    }

    #[tokio::test(start_paused = true)]
    async fn a_wrong_token_or_no_stt_ends_it_with_the_close() {
        let r = start(MockConfig::default(), "otra");
        assert_eq!(r.task.await.unwrap().ending, Ending::Closed(4010));
        let r = start(
            MockConfig {
                voice: false,
                ..MockConfig::default()
            },
            KEY,
        );
        let o = r.task.await.unwrap();
        assert_eq!((o.ending, o.sent_end), (Ending::Closed(4901), false));
    }

    #[tokio::test(start_paused = true)]
    async fn a_failed_connect_never_retries() {
        let link = FakeGatewayLink::new(MockConfig::default());
        link.fail_next_connects(1);
        let (_audio, audio_rx) = mpsc::channel(4);
        let (_finish, finish_rx) = oneshot::channel();
        let (ptx, _p) = mpsc::channel(1);
        let o = Task {
            clock: Arc::new(TestClock::new()),
            link: Arc::new(link.clone()),
            stats: Arc::new(Stats::default()),
            limits: limits(),
            take: 1,
            addr: link.addr(),
            token: KEY.to_owned().into(),
            audio: audio_rx,
            finish: finish_rx,
            partials: ptx,
        }
        .run()
        .await;
        assert_eq!(o.ending, Ending::Failed);
        assert_eq!(link.log().connections, 0);
    }

    #[tokio::test(start_paused = true)]
    async fn a_hanging_sentence_comes_back_after_4901() {
        let mut r = start(
            MockConfig {
                partial_every_frames: Some(5),
                dictation_hang_final: true,
                ..MockConfig::default()
            },
            KEY,
        );
        speak(&r, 10).await;
        r.finish.take().unwrap().send(Finish::End).unwrap();
        let o = r.task.await.unwrap();
        assert_eq!((o.ending, o.sent_end), (Ending::Closed(4901), true));
        assert_eq!((o.text.as_str(), o.hanging.as_str()), ("", "pon la serie"));
    }

    #[tokio::test(start_paused = true)]
    async fn no_close_after_end_times_out() {
        let mut r = start(
            MockConfig {
                partial_every_frames: Some(5),
                dictation_hang_final: true,
                dictation_final_wait: Duration::from_secs(60),
                ..MockConfig::default()
            },
            KEY,
        );
        speak(&r, 10).await;
        let t0 = tokio::time::Instant::now();
        r.finish.take().unwrap().send(Finish::End).unwrap();
        let o = r.task.await.unwrap();
        assert_eq!(o.ending, Ending::TimedOut);
        let waited = t0.elapsed();
        assert!(
            waited >= Duration::from_secs(15) && waited < Duration::from_secs(17),
            "{waited:?}"
        );
    }
}
