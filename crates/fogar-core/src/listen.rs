//! «Escuchar» (S4 PR 6; gateway 5.1.1 `conversation_routes.py::message_speech`): the voice of a
//! finished reply, paid only when the person presses Listen. The engine spawns one [`Task`] per
//! listen into its own `JoinSet` (one at a time: a new listen aborts the old one) and plays what
//! it sends through the playback gate, the single output point.
//!
//! - A live reply's history id comes in its `turn_end` (`message_id`, gateway 5.1.2). Only when
//!   that is absent (the reply reached the history after the run's final, or an older gateway)
//!   the task reads the newest history page once (under `http_timeout`) and takes the newest
//!   assistant message whose text is the reply's ([`same_reply`]); none is `Unavailable`.
//! - `POST …/messages/{id}/speech` is opened under `http_timeout`; every `chunk()` runs under
//!   [`IDLE`] (a bit above the gateway's own 30 s cap without TTS progress). The body is PCM16 LE
//!   mono 24 kHz; an odd byte is carried to the next chunk, so the engine only sees whole samples.
//! - An alert's voice (IPC v20, `POST /notices/{id}/speech`) is the same stream, asked directly.
//! - The audio goes over `queues::LISTEN_AUDIO`, tagged with the listen's sequence (a replaced
//!   listen's late chunks are dropped). The task awaits room (backpressure on the stream, never a
//!   drop); the engine reads only while the gate has little queued.
//! - The task ends at once when the connection that asked goes away (`owner` closes), and
//!   dropping it (abort) closes the HTTP connection.

use crate::{
    conversation::HISTORY_LIMIT,
    link::{HttpClass, classify_http, read_capped},
    time::deadline,
};
use fogar_ports::{
    clock::Clock,
    gateway::GatewayAddr,
    gateway_http::{GatewayHttp, HttpCall, MAX_BODY_BYTES, PathId, ResponseBody},
};
use fogar_proto::{
    account::ApiError,
    conversations::{History, Role},
};
use secrecy::SecretString;
use std::{convert::Infallible, sync::Arc, time::Duration};
use tokio::sync::{mpsc, oneshot};

/// No byte of the body for this long ends the listen (the gateway's own cap is 30 s).
pub(crate) const IDLE: Duration = Duration::from_secs(35);
/// The engine reads more of the stream only while the gate holds less than this (2 s at 24 kHz;
/// below the gate's 3 s `UNSEEN_MAX_SAMPLES`, so nothing is dropped while the device opens).
pub(crate) const AHEAD: usize = 2 * fogar_proto::audio::TTS_RATE_HZ as usize;
/// ... and looks again this often while it holds more.
pub(crate) const POLL: Duration = Duration::from_millis(250);

/// What a listen's task sends the engine, in order.
#[derive(Debug)]
pub(crate) enum Piece {
    /// A live reply's history id, found in the history (the view names it from then on).
    Found(String),
    /// Whole PCM16 LE samples.
    Pcm(Vec<u8>),
}

/// How a listen ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Outcome {
    /// The body ended (done, or the TTS dropped mid-way: the gateway ends it cleanly).
    /// `sounded`: some audio came.
    Ended { sounded: bool },
    /// 404: no such reply (or no history id for a live one).
    Unavailable,
    /// 503 `tts_unavailable`.
    NoVoice,
    /// 403 `missing_scope`: the account may not write (TTS is a write).
    MissingScope,
    /// No answer, a refusal, a broken body, or no byte for [`IDLE`].
    Failed { sounded: bool },
    /// The connection that asked went away.
    OwnerGone,
}

/// Where the voice comes from.
pub(crate) enum Source {
    /// This streamed call.
    Call(HttpCall),
    /// A live reply of `conv` whose `turn_end` had no history id: found by its text.
    Find { conv: PathId, reply: String },
}

/// One listen.
pub(crate) struct Task<C, H> {
    pub(crate) clock: Arc<C>,
    pub(crate) http: Arc<H>,
    pub(crate) addr: GatewayAddr,
    pub(crate) token: SecretString,
    pub(crate) source: Source,
    pub(crate) seq: u64,
    pub(crate) audio: mpsc::Sender<(u64, Piece)>,
    pub(crate) http_timeout: Duration,
}

/// The history text is the reply's. Compared trimmed (the live text came as tokens). A reply
/// cut by the view's text bounds matches the history text it starts. Fallback only, for a
/// `turn_end` without `message_id`. GUESSED: the gateway's history text equals what its tokens
/// streamed.
pub(crate) fn same_reply(history: &str, reply: &str) -> bool {
    let (h, r) = (history.trim(), reply.trim());
    !r.is_empty() && (h == r || (r.len() >= 1024 && h.starts_with(r)))
}

impl<C: Clock, H: GatewayHttp> Task<C, H> {
    /// `owner` closes when the connection that asked goes away.
    pub(crate) async fn run(self, owner: oneshot::Receiver<Infallible>) -> (u64, Outcome) {
        let seq = self.seq;
        let out = tokio::select! {
            biased;
            _ = owner => Outcome::OwnerGone,

            o = self.work() => o,
        };
        (seq, out)
    }

    async fn work(&self) -> Outcome {
        let call = match &self.source {
            Source::Call(c) => c.clone(),
            Source::Find { conv, reply } => match self.find(conv, reply).await {
                Ok(Some(m)) => {
                    let found = Piece::Found(m.as_str().to_owned());
                    if self.audio.send((self.seq, found)).await.is_err() {
                        return Outcome::OwnerGone;
                    }
                    HttpCall::Speech {
                        id: conv.clone(),
                        message: m,
                    }
                }
                Ok(None) => return Outcome::Unavailable,
                Err(o) => return o,
            },
        };
        let open = self
            .http
            .open_stream(&self.addr, &call, &self.token, None, None);
        let Some(Ok(mut r)) = deadline(&*self.clock, self.http_timeout, open).await else {
            return Outcome::Failed { sounded: false };
        };
        if !(200..300).contains(&r.status) {
            let body =
                read_capped(&*self.clock, &mut r.body, MAX_BODY_BYTES, self.http_timeout).await;
            return refusal(r.status, body.and_then(Result::ok).as_deref());
        }
        let mut carry: Option<u8> = None;
        let mut sounded = false;
        loop {
            let next = match deadline(&*self.clock, IDLE, r.body.chunk()).await {
                Some(Ok(Some(b))) => b,
                Some(Ok(None)) => return Outcome::Ended { sounded },
                Some(Err(_)) | None => return Outcome::Failed { sounded },
            };
            let mut pcm = Vec::with_capacity(next.len() + 1);
            pcm.extend(carry.take());
            pcm.extend_from_slice(&next);
            if pcm.len() % 2 == 1 {
                carry = pcm.pop();
            }
            if pcm.is_empty() {
                continue;
            }
            // Backpressure: waits for the engine (which reads as the speaker drains).
            if self.audio.send((self.seq, Piece::Pcm(pcm))).await.is_err() {
                return Outcome::OwnerGone;
            }
            sounded = true;
        }
    }

    /// The history id of the newest assistant message whose text is the reply's.
    async fn find(&self, conv: &PathId, reply: &str) -> Result<Option<PathId>, Outcome> {
        let call = HttpCall::GetMessages {
            id: conv.clone(),
            before: None,
            limit: HISTORY_LIMIT,
        };
        let req = self
            .http
            .request(&self.addr, &call, Some(&self.token), None);
        let Some(Ok(r)) = deadline(&*self.clock, self.http_timeout, req).await else {
            return Err(Outcome::Failed { sounded: false });
        };
        if !(200..300).contains(&r.status) {
            return Err(refusal(r.status, Some(&r.body)));
        }
        let Ok(h) = serde_json::from_slice::<History>(&r.body) else {
            return Err(Outcome::Failed { sounded: false });
        };
        Ok(h.messages
            .iter()
            .rev()
            .find(|m| m.role == Role::Assistant && same_reply(&m.text, reply))
            .and_then(|m| m.id.as_deref())
            .and_then(PathId::new))
    }
}

/// A non-2xx answer as the person sees it.
fn refusal(status: u16, body: Option<&[u8]>) -> Outcome {
    let code = body
        .and_then(|b| serde_json::from_slice::<ApiError>(b).ok())
        .and_then(|e| e.code().map(str::to_owned));
    match (status, code.as_deref()) {
        (404, _) => Outcome::Unavailable,
        (503, Some("tts_unavailable")) => Outcome::NoVoice,
        _ if classify_http(status, body) == HttpClass::MissingScope => Outcome::MissingScope,
        _ => Outcome::Failed { sounded: false },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replies_match_trimmed_and_cut_ones_by_prefix() {
        assert!(same_reply("Hola, Sito.\n", " Hola, Sito."));
        assert!(!same_reply("Hola", ""));
        assert!(!same_reply("Hola, Sito.", "Hola"));
        let long = "a".repeat(2000);
        assert!(same_reply(&long, &long[..1500]));
        assert!(!same_reply(&long[..1500], &long));
    }

    #[test]
    fn refusals_map_to_what_the_person_sees() {
        let b = |c: &str| format!(r#"{{"detail":"{c}"}}"#).into_bytes();
        assert_eq!(
            refusal(404, Some(&b("message_not_found"))),
            Outcome::Unavailable
        );
        assert_eq!(refusal(503, Some(&b("tts_unavailable"))), Outcome::NoVoice);
        assert_eq!(
            refusal(503, Some(&b("orchestrator_unavailable"))),
            Outcome::Failed { sounded: false }
        );
        assert_eq!(
            refusal(403, Some(&b("missing_scope"))),
            Outcome::MissingScope
        );
        assert_eq!(refusal(502, None), Outcome::Failed { sounded: false });
    }
}
