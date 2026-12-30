//! The relay (IPC v24, `GatewayCall`): one operation of a closed list, asked by the signed app and
//! answered with the gateway's own status and body, uninterpreted.
//!
//! It runs in the connection's own task, not in the engine: a slow gateway delays only the
//! connection that asked. The engine is told of one answer, that of `MeUpdate`, because it keeps
//! whether this Mac is the notification device. Nothing is ever repeated here: a write that got no answer may have
//! happened. A `401` goes to the app like any other answer; as with the engine's calls, it is the
//! link that signs out, when its own `/events` is refused.
//!
//! What one person asked is never delivered to another: the address and token come with the
//! account generation they belong to, which is looked at again before every part.
//!
//! A call that carries a secret in clear goes only to an address that Tailscale lists now, as a
//! sign-in does (`Account::secure_enough`): with Tailscale off, 100.64/10 may be anybody's. So does
//! any call while the link is not connected: all of them carry the account's token.

use super::*;
use crate::{
    account::SignedIn, link::read_capped, queues::GATEWAY_PART_JSON_BYTES, stats::LinkState,
};
use fogar_ports::{
    gateway_http::{GatewayOp, HttpCall, HttpError, MAX_BODY_BYTES, MAX_FILE_BYTES, ResponseBody},
    ipc::{
        GATEWAY_BODY_MAX_BYTES, GATEWAY_FILES_BODY_MAX_BYTES, GATEWAY_PART_MAX_BYTES,
        GatewayFailure, GatewayText,
    },
};
use secrecy::zeroize::Zeroizing;
use std::io;

/// Why a wait ended before its result.
enum Cut {
    /// Signed out, or in as somebody else.
    Account,
    /// The app closed the connection or sent too much on it, or the agent stops: nobody to answer.
    Gone,
}

impl<K: IpcConn, C: Clock, H: GatewayHttp, T: TailnetPeers> Conn<K, C, H, T> {
    /// Everything but the last response, which is returned for the caller to send; `None`: close
    /// the connection. A request read while waiting (the wait watches for the app leaving) goes
    /// to `pipelined`.
    pub(super) async fn gateway_call(
        &mut self,
        op: GatewayOp,
        ids: (Option<&str>, Option<&str>),
        body: Option<GatewayText>,
        pipelined: &mut Option<IpcRequest>,
    ) -> Option<IpcResponse> {
        let Some(call) = checked(op, ids, body.as_ref()) else {
            return failed(GatewayFailure::Invalid);
        };
        // Files have their own, one each way: slow ones never hold what the screens ask for.
        let permits = match call {
            HttpCall::PostFiles { .. } => &self.account.uploads,
            HttpCall::MessageFile { .. } => &self.account.downloads,
            _ => &self.account.relay,
        };
        let Ok(_permit) = permits.clone().try_acquire_owned() else {
            Stats::inc(&self.health.stats.rest_busy);
            return failed(GatewayFailure::Busy);
        };
        // The link's copy, never the store: a keychain read would block the agent's only thread.
        let mut changed = self.account.changed.subscribe();
        let Some((addr, token)) = changed.borrow_and_update().clone() else {
            return failed(GatewayFailure::Offline);
        };
        let mut body = body.map(|b| Zeroizing::new(b.as_str().as_bytes().to_vec()));
        if matches!(call, HttpCall::PostFiles { .. }) {
            // Before any other wait: those would take the parts for a request out of turn.
            match self.body_parts(&mut changed).await {
                Ok(b) => body = Some(b),
                Err(end) => return end,
            }
        }
        let mut queue = (!call.is_stream()).then_some(pipelined);
        // Connected, the link has just asked for the token every call carries; otherwise nobody has.
        let vouched = matches!(self.health.view.borrow().state, LinkState::Ready { .. });
        if call.carries_secret() || !vouched {
            let account = self.account.clone();
            let secure = account.secure_enough(&addr, true);
            match self.unless_cut(&mut changed, &mut queue, secure).await {
                Ok(true) => {}
                Ok(false) => return failed(GatewayFailure::Insecure),
                Err(cut) => return cut.answer(),
            }
        }
        let (http, clock) = (self.account.http.clone(), self.clock.clone());
        let within = call.deadline().unwrap_or(self.account.cfg.http_timeout);
        if !call.is_stream() {
            let ask = http.request(&addr, &call, Some(&token), body);
            let ask = deadline(&*clock, within, ask);
            let got = self.unless_cut(&mut changed, &mut queue, ask).await;
            // Also with the app gone: the gateway goes on with it.
            if matches!(
                call,
                HttpCall::DeleteConversation { .. } | HttpCall::CreateConversation
            ) && !matches!(got, Err(Cut::Account))
                && !self.cancel.is_cancelled()
            {
                self.ask(Command::ReadList).await;
            }
            return match got {
                Ok(Some(Ok(r))) => {
                    if matches!(call, HttpCall::UpdateMe)
                        && (200..300).contains(&r.status)
                        && let Ok(me) = serde_json::from_slice(&r.body)
                    {
                        let account = changed.clone();
                        let told = |tx| Command::MeUpdated(Box::new(me), account, tx);
                        if self.ask(told).await.is_none() {
                            self.account.me_owed.notify_one();
                        }
                    }
                    if matches!(call, HttpCall::PostFiles { .. }) && r.status == 202 {
                        self.ask(Command::FilesSent).await;
                    }
                    self.whole(&changed, r.status, &r.body).await
                }
                Ok(Some(Err(e))) => failed(failure(&e)),
                Ok(None) => failed(GatewayFailure::Timeout),
                Err(cut) => cut.answer(),
            };
        }

        let open = http.open_stream(&addr, &call, &token, None, body);
        let open = deadline(&*clock, within, open);
        let mut stream = match self.unless_cut(&mut changed, &mut queue, open).await {
            Ok(Some(Ok(s))) => s,
            Ok(Some(Err(e))) => return failed(failure(&e)),
            Ok(None) => return failed(GatewayFailure::Timeout),
            Err(cut) => return cut.answer(),
        };
        if !(200..300).contains(&stream.status) {
            let read = read_capped(&*clock, &mut stream.body, MAX_BODY_BYTES, within);
            return match self.unless_cut(&mut changed, &mut queue, read).await {
                Ok(Some(Ok(b))) => self.whole(&changed, stream.status, &b).await,
                Ok(Some(Err(e))) => failed(failure(&e)),
                Ok(None) => failed(GatewayFailure::Timeout),
                Err(cut) => cut.answer(),
            };
        }
        if matches!(call, HttpCall::MessageFile { .. }) {
            return self.file(&mut changed, stream.status, stream.body).await;
        }
        // Bytes as they come; only a character split between two chunks waits for its end.
        let silence = self.account.cfg.events_read_timeout;
        let mut held: Vec<u8> = Vec::new();
        loop {
            let chunk = deadline(&*clock, silence, stream.body.chunk());
            match self.unless_cut(&mut changed, &mut queue, chunk).await {
                Ok(Some(Ok(Some(bytes)))) => held.extend_from_slice(&bytes),
                Ok(Some(Ok(None))) if held.is_empty() => {
                    return Some(part(stream.status, "", true));
                }
                Ok(Some(Ok(None))) => return failed(GatewayFailure::Offline),
                Ok(Some(Err(e))) => return failed(failure(&e)),
                Ok(None) => return failed(GatewayFailure::Timeout),
                Err(cut) => return cut.answer(),
            }
            let valid = match std::str::from_utf8(&held) {
                Ok(_) => held.len(),
                Err(e) if e.error_len().is_none() => e.valid_up_to(),
                Err(_) => return failed(GatewayFailure::Offline),
            };
            let mut text = std::str::from_utf8(&held[..valid]).unwrap_or_default();
            while !text.is_empty() {
                let (now, rest) = split_part(text);
                if account_changed(&changed) {
                    return failed(GatewayFailure::Offline);
                }
                if !self.send(part(stream.status, now, false)).await {
                    return None;
                }
                text = rest;
            }
            held.drain(..valid);
        }
    }

    /// The body of a `MessageSend`, which comes after it, each part when asked for. `Err`: how
    /// the call ends.
    async fn body_parts(
        &mut self,
        changed: &mut watch::Receiver<SignedIn>,
    ) -> Result<Zeroizing<Vec<u8>>, Option<IpcResponse>> {
        let mut all = Zeroizing::new(Vec::new());
        loop {
            if !self.send(IpcResponse::GatewayNext).await {
                return Err(None);
            }
            let got = tokio::select! {
                biased;
                () = self.cancel.cancelled() => return Err(None),
                _ = changed.changed() => return Err(failed(GatewayFailure::Offline)),
                r = recv_within(&*self.clock, &mut self.conn, Some(self.limits.idle_timeout)) => r,
            };
            let Some(Ok(Some(IpcRequest::GatewayBody { text, last }))) = got else {
                return Err(None);
            };
            // An empty one would hold the only permit for ever.
            if (text.as_str().is_empty() && !last)
                || all.len() + text.as_str().len() > GATEWAY_FILES_BODY_MAX_BYTES
            {
                return Err(failed(GatewayFailure::Invalid));
            }
            all.extend_from_slice(text.as_str().as_bytes());
            if last {
                let json = serde_json::from_slice::<serde::de::IgnoredAny>(&all).is_ok();
                return json
                    .then_some(all)
                    .ok_or_else(|| failed(GatewayFailure::Invalid));
            }
        }
    }

    /// A file's bytes in base64, as they come: any three make four characters of their own.
    async fn file<B: ResponseBody>(
        &mut self,
        changed: &mut watch::Receiver<SignedIn>,
        status: u16,
        mut body: B,
    ) -> Option<IpcResponse> {
        let (clock, silence) = (self.clock.clone(), self.account.cfg.events_read_timeout);
        let (mut held, mut total): (Vec<u8>, usize) = (Vec::new(), 0);
        loop {
            let chunk = deadline(&*clock, silence, body.chunk());
            let done = match self.unless_cut(changed, &mut None, chunk).await {
                Ok(Some(Ok(Some(bytes)))) => {
                    total += bytes.len();
                    if total > MAX_FILE_BYTES {
                        return failed(GatewayFailure::TooLarge);
                    }
                    held.extend_from_slice(&bytes);
                    false
                }
                Ok(Some(Ok(None))) => true,
                Ok(Some(Err(e))) => return failed(failure(&e)),
                Ok(None) => return failed(GatewayFailure::Timeout),
                Err(cut) => return cut.answer(),
            };
            let ready = if done { held.len() } else { held.len() / 3 * 3 };
            let text = base64(&held[..ready]);
            held.drain(..ready);
            let mut text = text.as_str();
            while !text.is_empty() {
                let (now, rest) = split_part(text);
                if account_changed(changed) {
                    return failed(GatewayFailure::Offline);
                }
                if !self.send(part(status, now, false)).await {
                    return None;
                }
                text = rest;
            }
            if done {
                return Some(part(status, "", true));
            }
        }
    }

    /// A body that is already here, in as many parts as it needs (at least one).
    async fn whole(
        &mut self,
        changed: &watch::Receiver<SignedIn>,
        status: u16,
        body: &[u8],
    ) -> Option<IpcResponse> {
        // Not text: a proxy's answer, not the gateway's.
        let Ok(mut text) = std::str::from_utf8(body) else {
            return failed(GatewayFailure::Offline);
        };
        loop {
            let (now, rest) = split_part(text);
            if account_changed(changed) {
                return failed(GatewayFailure::Offline);
            }
            if rest.is_empty() {
                return Some(part(status, now, true));
            }
            if !self.send(part(status, now, false)).await {
                return None;
            }
            text = rest;
        }
    }

    /// Waits for `f` (which has its own deadline) unless the agent stops, the account changes or
    /// the app leaves: then `f` is dropped, which closes its socket. The app is watched all the
    /// time, so what it sends meanwhile has to go somewhere: one request to `queue` (`None`: the
    /// stream, which may not end); more than that closes the connection.
    async fn unless_cut<F: Future>(
        &mut self,
        changed: &mut watch::Receiver<SignedIn>,
        queue: &mut Option<&mut Option<IpcRequest>>,
        f: F,
    ) -> Result<F::Output, Cut> {
        tokio::pin!(f);
        loop {
            tokio::select! {
                biased;
                () = self.cancel.cancelled() => return Err(Cut::Gone),
                _ = changed.changed() => return Err(Cut::Account),
                r = self.conn.recv() => match (r, queue.as_deref_mut()) {
                    (Ok(Some(req)), Some(free @ None)) => *free = Some(req),
                    _ => return Err(Cut::Gone),
                },
                v = &mut f => return Ok(v),
            }
        }
    }
}

impl Cut {
    fn answer(self) -> Option<IpcResponse> {
        match self {
            Cut::Account => failed(GatewayFailure::Offline),
            Cut::Gone => None,
        }
    }
}

fn failed(why: GatewayFailure) -> Option<IpcResponse> {
    Some(IpcResponse::GatewayFailed(why))
}

fn part(status: u16, text: &str, last: bool) -> IpcResponse {
    IpcResponse::GatewayPart {
        status,
        text: GatewayText::new(text.to_owned()),
        last,
    }
}

fn account_changed(changed: &watch::Receiver<SignedIn>) -> bool {
    changed.has_changed().unwrap_or(true)
}

/// The call, if the request is one the gateway could take: the right ids, and a body only on a
/// write, bounded, that is JSON. That of `PostFiles` comes after the call (`body_parts`).
fn checked(
    op: GatewayOp,
    (id, sub): (Option<&str>, Option<&str>),
    body: Option<&GatewayText>,
) -> Option<HttpCall> {
    let call = op.call(id, sub)?;
    let body_ok = body.is_none_or(|b| {
        call.method() != "GET"
            && !matches!(call, HttpCall::PostFiles { .. })
            && b.as_str().len() <= GATEWAY_BODY_MAX_BYTES
            && serde_json::from_str::<serde::de::IgnoredAny>(b.as_str()).is_ok()
    });
    body_ok.then_some(call)
}

/// Standard base64, with padding.
fn base64(bytes: &[u8]) -> String {
    const ABC: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for c in bytes.chunks(3) {
        let at = |i: usize| u32::from(c.get(i).copied().unwrap_or(0));
        let n = at(0) << 16 | at(1) << 8 | at(2);
        for i in 0..4 {
            let six = (n >> (18 - 6 * i)) & 63;
            out.push(if i > c.len() {
                '='
            } else {
                char::from(ABC[six as usize])
            });
        }
    }
    out
}

fn failure(e: &HttpError) -> GatewayFailure {
    match e {
        HttpError::TooLarge { .. } => GatewayFailure::TooLarge,
        // The adapter's own deadline, when it fires before the core's.
        HttpError::Transport(e)
            if e.downcast_ref::<io::Error>()
                .is_some_and(|e| e.kind() == io::ErrorKind::TimedOut) =>
        {
            GatewayFailure::Timeout
        }
        HttpError::Refused => GatewayFailure::Insecure,
        _ => GatewayFailure::Offline,
    }
}

/// The first part of `text` and the rest, cut between characters: at most
/// `GATEWAY_PART_MAX_BYTES`, and `GATEWAY_PART_JSON_BYTES` once escaped, so it fits a frame.
fn split_part(text: &str) -> (&str, &str) {
    let mut json = 0;
    for (i, c) in text.char_indices() {
        json += match c {
            '"' | '\\' | '\n' | '\r' | '\t' | '\x08' | '\x0c' => 2,
            c if c < ' ' => 6,
            c => c.len_utf8(),
        };
        if i + c.len_utf8() > GATEWAY_PART_MAX_BYTES || json > GATEWAY_PART_JSON_BYTES {
            return text.split_at(i);
        }
    }
    (text, "")
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;

    #[test]
    fn parts_fit_a_frame_and_never_split_a_character() {
        for unit in ["a", "ñ", "€", "🔥", "\"", "\n", "\u{1}", "a🔥\"\u{1}é"] {
            let text = unit.repeat(100_000 / unit.len());
            let (mut rest, mut joined) = (text.as_str(), String::new());
            while !rest.is_empty() {
                let (now, next) = split_part(rest);
                assert!(!now.is_empty() && now.len() <= GATEWAY_PART_MAX_BYTES);
                let json = serde_json::to_string(now).unwrap();
                assert!(json.len() <= GATEWAY_PART_JSON_BYTES + 2, "{unit:?}");
                joined.push_str(now);
                rest = next;
            }
            assert_eq!(joined, text);
        }
        assert_eq!(split_part(""), ("", ""));
        let exact = "a".repeat(GATEWAY_PART_MAX_BYTES);
        assert_eq!(split_part(&exact), (exact.as_str(), ""));
    }

    #[test]
    fn base64_is_the_standard_one() {
        for (bytes, text) in [
            (&b""[..], ""),
            (b"f", "Zg=="),
            (b"fo", "Zm8="),
            (b"foo", "Zm9v"),
            (b"foob", "Zm9vYg=="),
            (&[0xfb, 0xff, 0xfe], "+//+"),
        ] {
            assert_eq!(base64(bytes), text);
        }
    }

    #[test]
    fn only_what_the_gateway_could_take_is_sent() {
        use GatewayOp as Op;
        let text = |s: &str| Some(GatewayText::new(s.to_owned()));
        let long = format!("\"{}\"", "a".repeat(GATEWAY_BODY_MAX_BYTES - 2));
        for (op, id, body, ok) in [
            (Op::Users, None, None, true),
            (Op::Users, None, text("{}"), false),
            (Op::Users, Some("u-1"), None, false),
            (Op::UserUpdate, None, text("{}"), false),
            (Op::UserUpdate, Some("u-1"), text("{}"), true),
            (Op::UserUpdate, Some("u-1/password"), text("{}"), false),
            (Op::UserCreate, None, text("{"), false),
            (Op::UserCreate, None, text(""), false),
            (Op::UserCreate, None, text("{} {}"), false),
            (Op::UserCreate, None, text(&long), true),
            (Op::UserCreate, None, text(&format!("{long} ")), false),
            (Op::MyDeviceDelete, Some("c-1"), None, true),
            (Op::MyDeviceDelete, Some("c-1"), text("{}"), true),
        ] {
            assert_eq!(
                checked(op, (id, None), body.as_ref()).is_some(),
                ok,
                "{op:?} {id:?} {body:?}"
            );
        }
    }
}
