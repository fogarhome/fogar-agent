//! GatewayHttp port: the gateway's closed REST call set (client-protocol §0 and JGW Spec 5.0):
//! discovery (`/.well-known/*`), login/session and the conversation
//! calls. [`HttpCall`] is the whole set: fixed method and path per variant, so the port cannot
//! be used as a generic HTTP client.
//!
//! TRANSPORT ONLY, like `GatewayLink`: status code + body bytes. Request bodies and response
//! parsing live in fogar-proto + fogar-core, so the adapter cannot drift from the protocol and
//! the fake exercises the real codec.
//!
//! - ASYNC (real network latency), desugared `fn -> impl Future + Send`. Not dyn-compatible: the
//!   core is generic over `H: GatewayHttp`.
//! - Bearer token: authenticated calls (`HttpCall::authenticated`) carry
//!   `Authorization: Bearer <token>`. A missing, empty or non-printable-ASCII token is `Refused`
//!   before a byte is sent, and so is a token on an unauthenticated call (discovery,
//!   login): it would leak to a gateway that has not been authenticated. The adapter writes the token straight from its secret buffer into
//!   the socket; it is never copied into a `String`, a log or an error.
//! - Secrets in clear text: every call except `WellKnown`/`WellKnownLegacy` (and every stream)
//!   carries a secret, so over plain http it is `Refused` unless EVERY resolved IP passes
//!   `gateway::secret_cleartext_allowed` (loopback or tailnet; never the home LAN).
//! - Streaming calls (`HttpCall::is_stream`) are refused by `request`: they go through
//!   `open_stream`, which returns the status once the response head arrived and a
//!   [`ResponseBody`] read chunk by chunk (at most `MAX_CHUNK_BYTES` each). Dial, request and
//!   response head run under the adapter's call deadline; the body has none (the core wraps
//!   every `chunk()`), no total cap (on a non-2xx status the core caps it at `MAX_BODY_BYTES`),
//!   and dropping it closes the connection. `chunk()` is cancel-safe: the adapter keeps read
//!   bytes and decoder state in the body, never in the future.
//! - NOT select branches: the core wraps each call in its own deadline (1–2 s per probe, spec §0)
//!   and drops it on expiry. Dropping an in-flight call must not leak a socket or poison the
//!   adapter: the next call works.
//! - Transport policy: `Scheme::Plain` only when `gateway::cleartext_allowed` holds for every
//!   resolved socket address (checked before sending a byte; else `Refused`). `Scheme::Tls`
//!   verifies the certificate against the platform roots; no "accept invalid" switch.
//! - One request per connection (`Connection: close`), no pooling: a cancelled call can never
//!   hand a half-read connection to the next one.
//! - Per-call body cap (`HttpCall::max_body`: `MAX_BODY_BYTES`, `MAX_LIST_BODY_BYTES` for
//!   list replies and a conversation's state, `SYSTEM_STATE_MAX_BODY_BYTES` for `/system/state`) enforced WHILE reading: a larger or endless body (lying `Content-Length`,
//!   `chunked`) is `TooLarge` as soon as the limit is crossed, never buffered first. `chunked`
//!   replies are decoded; the cap counts decoded bytes. It never follows redirects (a redirect
//!   could move the key exchange to another host).
//! - Bodies are wiped from memory on drop and never printed: the `/auth/login` reply carries
//!   the `token` exactly once. Adapters read the body into ONE buffer pre-sized from
//!   `Content-Length` (capped at the call's limit), so growth never leaves stray copies.
//!
//! How Windows/Linux would do this: the same portable HTTP/1.1 client (fogar-host); nothing OS
//! specific, so no capabilities.

use crate::gateway::GatewayAddr;
use secrecy::{ExposeSecret, SecretString, zeroize::Zeroizing};
use std::{fmt, future::Future};

/// Default response body cap (`HttpCall::max_body`): replies are small JSON objects.
pub const MAX_BODY_BYTES: usize = 16 * 1024;

/// Largest piece `ResponseBody::chunk` returns.
pub const MAX_CHUNK_BYTES: usize = 16 * 1024;

/// Longest `Last-Event-ID` accepted by `open_stream`.
pub const MAX_LAST_EVENT_ID: usize = 128;

/// Largest response body for list-shaped replies (conversations, messages, agents, approvals) and for a
/// conversation's state: since gateway 5.9 its running `turn` carries every `turn_step` as is
/// (up to ~12 000 characters each), which a `MAX_BODY_BYTES` cap cut after one or two (#71).
pub const MAX_LIST_BODY_BYTES: usize = 256 * 1024;

/// Largest `GET /automations` and `GET /notices` body: 200 rows (the gateway's active limit, 100 of
/// the person and 100 of the home) of a 500-character text, at 4 bytes each, 20 orders of 2000, and
/// their other fields.
/// shortcut: `GET /notices` has no cap of its own; over this the list stops updating. Page it if
/// unseen notices ever pile up that far.
pub const MAX_AUTOMATIONS_BODY_BYTES: usize = 768 * 1024;

/// Room kept in an IPC frame for the JSON envelope around a `/system/state` text.
const SYSTEM_STATE_ENVELOPE_BYTES: usize = 1024;

/// Largest `/system/state` body: the text travels as a JSON string inside one IPC frame, where
/// a valid JSON text at worst doubles (`"`, `\` and whitespace escapes), so half the frame less
/// the envelope. A larger one would never fit: the read is cut (`TooLarge`) instead.
pub const SYSTEM_STATE_MAX_BODY_BYTES: usize =
    (crate::ipc::MAX_FRAME_BYTES - SYSTEM_STATE_ENVELOPE_BYTES) / 2;

/// An id that is safe to put in a URL path as-is: `[A-Za-z0-9_.:-]{1,128}`. Not a secret.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PathId(String);

impl PathId {
    pub fn new(s: &str) -> Option<PathId> {
        let ok = (1..=128).contains(&s.len())
            && !matches!(s, "." | "..") // dot-segments would be normalised out of the closed route set
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'));
        ok.then(|| PathId(s.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// A conversation group's name as one URL path segment (gateway 5.18, §14: `{name}` goes
/// percent-encoded, `%2F` for `/`). Every byte but the RFC 3986 unreserved ones is encoded, so
/// it cannot leave its segment or start a query. `.` and `..` are refused: a URL parser may
/// normalise them out of the route. Not cleaned: the name IS the group's identity, exactly as
/// the gateway gave it. `Debug` hides it (people's words); so does [`HttpCall`]'s.
#[derive(Clone, PartialEq, Eq)]
pub struct PathName(String);

impl PathName {
    /// `None` for an empty name, one over `max_bytes` (UTF-8), or one with a `.`/`..` segment
    /// between `/` or `\` (a proxy that decodes `%2F` before normalising would walk out).
    pub fn new(name: &str, max_bytes: usize) -> Option<PathName> {
        let dots = name.split(['/', '\\']).any(|s| matches!(s, "." | ".."));
        if name.is_empty() || name.len() > max_bytes || dots {
            return None;
        }
        let mut out = String::with_capacity(name.len() * 3);
        for b in name.bytes() {
            if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~') {
                out.push(char::from(b));
            } else {
                out.push_str(&format!("%{b:02X}"));
            }
        }
        Some(PathName(out))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for PathName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "PathName({} B)", self.0.len())
    }
}

/// A public GitHub pull request or issue, by its parts, checked as the gateway checks them
/// (`services/link_preview.py`): owner 1–39 of `[A-Za-z0-9-]` starting alphanumeric, repo 1–100
/// of `[A-Za-z0-9._-]` (not `.`/`..`), number 1–999 999 999. The URL the gateway gets is rebuilt
/// from them, never forwarded. `Debug` hides owner and repo (what the person reads).
#[derive(Clone, PartialEq, Eq)]
pub struct GithubRef {
    owner: String,
    repo: String,
    pull: bool,
    number: u32,
}

impl GithubRef {
    pub fn new(owner: &str, repo: &str, pull: bool, number: u32) -> Option<GithubRef> {
        let owner_ok = (1..=39).contains(&owner.len())
            && owner
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-')
            && owner.as_bytes()[0].is_ascii_alphanumeric();
        let repo_ok = (1..=100).contains(&repo.len())
            && repo
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
            && !matches!(repo, "." | "..");
        (owner_ok && repo_ok && (1..=999_999_999).contains(&number)).then(|| GithubRef {
            owner: owner.into(),
            repo: repo.into(),
            pull,
            number,
        })
    }
}

impl fmt::Debug for GithubRef {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let kind = if self.pull { "pull" } else { "issue" };
        write!(f, "GithubRef({kind} #{})", self.number)
    }
}

/// The calls the core may make. Closed set with fixed routes: the port cannot be used as a
/// generic HTTP client. The well-known paths equal `fogar_proto::pairing::WELL_KNOWN_PATHS`
/// (checked by a fogar-core test; ports do not depend on proto).
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum HttpCall {
    /// `GET /.well-known/fogar-gateway`.
    WellKnown,
    /// `GET /.well-known/jota-gateway` (gateways from before the Fogar rename).
    WellKnownLegacy,
    /// `POST /auth/login`. CERTAIN (5.0, M22)
    Login,
    /// `POST /auth/logout`. CERTAIN (5.0, M22)
    Logout,
    /// `GET /auth/me`. CERTAIN (5.0, M22)
    Me,
    /// `PATCH /auth/me`. CERTAIN (5.0, M22)
    UpdateMe,
    /// `GET /conversations`. CERTAIN (5.0, M22)
    ListConversations,
    /// `GET /conversations/agents`. CERTAIN (5.0, M22)
    ListAgents,
    /// `GET /conversations/{id}[?messages=N]`. CERTAIN (5.0, M22). With `messages` (1–1000) the
    /// reply also brings the last N, read after its state; an older gateway ignores it.
    GetConversation { id: PathId, messages: Option<u16> },
    /// `GET /conversations/{id}/messages?limit=N[&before=]`. CERTAIN (5.0, M22)
    /// The gateway accepts `limit` 1–1000; callers keep it ≤ 200 so the reply fits
    /// `MAX_LIST_BODY_BYTES`.
    GetMessages {
        id: PathId,
        before: Option<PathId>,
        limit: u16,
    },
    /// `POST /conversations`. CERTAIN (5.0, M22)
    CreateConversation,
    /// `POST /conversations/{id}/messages`. CERTAIN (5.0, M22)
    PostMessage { id: PathId },
    /// `DELETE /conversations/{id}/messages/{message}`. CERTAIN (5.0, M22)
    Withdraw { id: PathId, message: PathId },
    /// `POST /conversations/{id}/cancel`. CERTAIN (5.0, M22)
    Cancel { id: PathId },
    /// `GET /events[?audio=1]` (stream). CERTAIN (5.0, M22)
    Events { audio: bool },
    /// `POST /conversations/{id}/messages/{message}/speech` (stream). CERTAIN (5.0, M22)
    Speech { id: PathId, message: PathId },
    /// `GET /system/state` (the home's live state; the gateway asks `home:read`). CERTAIN
    /// (gateway `api/system_routes.py`, 5.x)
    SystemState,
    /// `GET /me/vocabulary`: the person's own words. CERTAIN (gateway `vocabulary_routes.py`, G1)
    ListTerms,
    /// `POST /me/vocabulary {"term"}`.
    AddTerm,
    /// `DELETE /me/vocabulary/{id}`: `id` is a row id of the list, never text.
    DeleteTerm { id: u64 },
    /// `GET /me/vocabulary/replacements`: the person's own rules.
    ListRules,
    /// `POST /me/vocabulary/replacements {"from", "to"}`.
    AddRule,
    /// `DELETE /me/vocabulary/replacements/{id}`.
    DeleteRule { id: u64 },
    /// `GET /approvals`: every pending approval the caller sees, oldest first, ≤ 64. CERTAIN
    /// (gateway 5.16, §20; older gateways answer 404)
    ListApprovals,
    /// `GET /conversations/{id}/approvals`: that conversation's pending ones. CERTAIN (gateway
    /// 5.11, §20)
    ConversationApprovals { id: PathId },
    /// `POST /approvals/{id}` `{"decision": "approve" | "deny"}`. CERTAIN (gateway 5.11, §20)
    AnswerApproval { id: PathId },
    /// `GET /conversations/groups`: OpenClaw's group names, in its order. CERTAIN (gateway 5.18,
    /// §14; older gateways answer 404)
    ListGroups,
    /// `POST /conversations/groups {"name"}`: `201 {groups}`. CERTAIN (5.18, §14)
    CreateGroup,
    /// `PATCH /conversations/groups/{name} {"name"}` (`manage`): `200 {groups}`. CERTAIN (5.18)
    RenameGroup { name: PathName },
    /// `DELETE /conversations/groups/{name}` (`manage`): `200 {groups}`. CERTAIN (5.18)
    DeleteGroup { name: PathName },
    /// `PUT /conversations/{id}/group {"group": x | null}`: `200 {group}`. CERTAIN (5.18)
    SetGroup { id: PathId },
    /// `GET /links/preview?url=…`: `200 {kind, repo, number, title, state}` or `204` (no preview:
    /// private, missing, GitHub's limit). CERTAIN (gateway `api/link_routes.py`, #517; older
    /// gateways answer 404)
    LinkPreview { link: GithubRef },
    /// `GET /automations`: the active timers and reminders of the person and the home. LIKELY
    /// (contract agreed 2026-12-25, not shipped yet; a gateway without it answers 404), like the
    /// five calls below
    ListAutomations,
    /// `DELETE /automations/{id}`: `204`.
    DeleteAutomation { id: PathId },
    /// `POST /automations/{id}/continue`: an order that waits for a permission goes on. `200`;
    /// `409 order_not_waiting`, `404 automation_not_found`. CERTAIN (gateway 5.32).
    ContinueOrder { id: PathId },
    /// `GET /notices`: the ones nobody has seen.
    ListNotices,
    /// `POST /notices/{id}/seen`: `204`, also when repeated.
    NoticeSeen { id: PathId },
    /// `POST /notices/{id}/snooze`: the same again later and this one seen, in one step. `201`, or
    /// `200` for a repeated `request_id`; `409` `notice_seen` or `automations_limit`.
    SnoozeNotice { id: PathId },
    /// `POST /notices/{id}/speech` (stream): its voice, like `Speech`.
    NoticeSpeech { id: PathId },
}

impl HttpCall {
    pub fn method(&self) -> &'static str {
        use HttpCall::*;
        match self {
            WellKnown
            | WellKnownLegacy
            | Me
            | ListConversations
            | ListAgents
            | GetConversation { .. }
            | GetMessages { .. }
            | Events { .. }
            | SystemState
            | ListTerms
            | ListRules
            | ListApprovals
            | ConversationApprovals { .. }
            | ListGroups
            | ListAutomations
            | ListNotices
            | LinkPreview { .. } => "GET",
            UpdateMe | RenameGroup { .. } => "PATCH",
            SetGroup { .. } => "PUT",
            Withdraw { .. }
            | DeleteTerm { .. }
            | DeleteRule { .. }
            | DeleteGroup { .. }
            | DeleteAutomation { .. } => "DELETE",
            Login
            | Logout
            | CreateConversation
            | PostMessage { .. }
            | Cancel { .. }
            | Speech { .. }
            | AddTerm
            | AddRule
            | AnswerApproval { .. }
            | ContinueOrder { .. }
            | SnoozeNotice { .. }
            | NoticeSeen { .. }
            | NoticeSpeech { .. }
            | CreateGroup => "POST",
        }
    }

    pub fn path(&self) -> String {
        use HttpCall::*;
        match self {
            WellKnown => "/.well-known/fogar-gateway".into(),
            WellKnownLegacy => "/.well-known/jota-gateway".into(),
            Login => "/auth/login".into(),
            Logout => "/auth/logout".into(),
            Me | UpdateMe => "/auth/me".into(),
            ListConversations | CreateConversation => "/conversations".into(),
            ListAgents => "/conversations/agents".into(),
            GetConversation { id, messages: None } => format!("/conversations/{}", id.as_str()),
            GetConversation {
                id,
                messages: Some(n),
            } => format!("/conversations/{}?messages={n}", id.as_str()),
            GetMessages {
                id,
                before: None,
                limit,
            } => format!("/conversations/{}/messages?limit={limit}", id.as_str()),
            GetMessages {
                id,
                before: Some(b),
                limit,
            } => format!(
                "/conversations/{}/messages?limit={limit}&before={}",
                id.as_str(),
                b.as_str()
            ),
            PostMessage { id } => format!("/conversations/{}/messages", id.as_str()),
            Withdraw { id, message } => {
                format!(
                    "/conversations/{}/messages/{}",
                    id.as_str(),
                    message.as_str()
                )
            }
            Cancel { id } => format!("/conversations/{}/cancel", id.as_str()),
            Events { audio: false } => "/events".into(),
            Events { audio: true } => "/events?audio=1".into(),
            Speech { id, message } => format!(
                "/conversations/{}/messages/{}/speech",
                id.as_str(),
                message.as_str()
            ),
            SystemState => "/system/state".into(),
            ListTerms | AddTerm => "/me/vocabulary".into(),
            DeleteTerm { id } => format!("/me/vocabulary/{id}"),
            ListRules | AddRule => "/me/vocabulary/replacements".into(),
            DeleteRule { id } => format!("/me/vocabulary/replacements/{id}"),
            ListApprovals => "/approvals".into(),
            ConversationApprovals { id } => format!("/conversations/{}/approvals", id.as_str()),
            AnswerApproval { id } => format!("/approvals/{}", id.as_str()),
            ListGroups | CreateGroup => "/conversations/groups".into(),
            RenameGroup { name } | DeleteGroup { name } => {
                format!("/conversations/groups/{}", name.as_str())
            }
            SetGroup { id } => format!("/conversations/{}/group", id.as_str()),
            ListAutomations => "/automations".into(),
            DeleteAutomation { id } => format!("/automations/{}", id.as_str()),
            ContinueOrder { id } => format!("/automations/{}/continue", id.as_str()),
            ListNotices => "/notices".into(),
            NoticeSeen { id } => format!("/notices/{}/seen", id.as_str()),
            SnoozeNotice { id } => format!("/notices/{}/snooze", id.as_str()),
            NoticeSpeech { id } => format!("/notices/{}/speech", id.as_str()),
            // The parts are `[A-Za-z0-9._-]`: only the URL's own `:` and `/` need encoding.
            LinkPreview { link } => format!(
                "/links/preview?url=https%3A%2F%2Fgithub.com%2F{}%2F{}%2F{}%2F{}",
                link.owner,
                link.repo,
                if link.pull { "pull" } else { "issues" },
                link.number
            ),
        }
    }

    pub fn max_body(&self) -> usize {
        use HttpCall::*;
        match self {
            ListConversations
            | ListAgents
            | GetConversation { .. }
            | GetMessages { .. }
            | ListTerms
            | ListRules
            | ListApprovals
            | ConversationApprovals { .. }
            // Every catalogue answer carries all the names (≤ 100 × 512 UTF-16 units).
            | ListGroups
            | CreateGroup
            | RenameGroup { .. }
            | DeleteGroup { .. } => MAX_LIST_BODY_BYTES,
            ListAutomations | ListNotices => MAX_AUTOMATIONS_BODY_BYTES,
            SystemState => SYSTEM_STATE_MAX_BODY_BYTES,
            _ => MAX_BODY_BYTES,
        }
    }

    pub fn is_stream(&self) -> bool {
        use HttpCall::*;
        matches!(self, Events { .. } | Speech { .. } | NoticeSpeech { .. })
    }

    /// Needs the session credential (everything except discovery and login).
    pub fn authenticated(&self) -> bool {
        !matches!(
            self,
            HttpCall::WellKnown | HttpCall::WellKnownLegacy | HttpCall::Login
        )
    }
}

/// A complete HTTP response. The body is zeroized on drop.
pub struct HttpReply {
    pub status: u16,
    pub body: Zeroizing<Vec<u8>>,
}

impl HttpReply {
    pub fn new(status: u16, body: Vec<u8>) -> Self {
        Self {
            status,
            body: Zeroizing::new(body),
        }
    }
}

/// Never print the body (it may carry the client key): only status + size.
impl fmt::Debug for HttpReply {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "HttpReply({}, {} bytes)", self.status, self.body.len())
    }
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum HttpError {
    /// Nothing answered (refused, DNS failure, no route). The core tries the next candidate.
    #[error("gateway unreachable")]
    Unreachable,
    /// The adapter's transport policy refuses this address (e.g. TLS not available).
    #[error("address refused by transport policy")]
    Refused,
    #[error("response body too large (> {max} bytes)")]
    TooLarge { max: usize },
    /// Connected, but the exchange failed midway (reset, malformed HTTP, TLS error).
    #[error("http transport failure")]
    Transport(#[source] Box<dyn std::error::Error + Send + Sync>),
}

/// The body of a streamed response.
pub trait ResponseBody: Send + 'static {
    /// Next bytes of the body (1..=`MAX_CHUNK_BYTES`), `Ok(None)` at the end. Cancel-safe: a
    /// dropped call loses no bytes. No deadline of its own: the core wraps it.
    fn chunk(&mut self) -> impl Future<Output = Result<Option<Vec<u8>>, HttpError>> + Send;
}

/// A body that is never produced, for `GatewayHttp` doubles without streams.
impl ResponseBody for std::convert::Infallible {
    async fn chunk(&mut self) -> Result<Option<Vec<u8>>, HttpError> {
        match *self {}
    }
}

/// Status + streamed body of an `open_stream` call.
pub struct StreamReply<B> {
    pub status: u16,
    pub body: B,
}

/// Status only: the body is a live connection.
impl<B> fmt::Debug for StreamReply<B> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "StreamReply({})", self.status)
    }
}

pub trait GatewayHttp: Send + Sync + 'static {
    type Body: ResponseBody;

    /// One request/response exchange. Method, path and `Content-Type: application/json` (only
    /// when there is a body) come from `call`; the body is wiped after sending. The token goes
    /// out as `Authorization: Bearer <token>`.
    ///
    /// `Refused`, without touching the network, when `call.is_stream()` (streams have their own
    /// entry point), when `call.authenticated()` and `token` is `None`, when `token` is given on
    /// an unauthenticated call, or when the token is empty or has a byte outside `0x21..=0x7E`
    /// (it could break the header line).
    fn request(
        &self,
        addr: &GatewayAddr,
        call: &HttpCall,
        token: Option<&SecretString>,
        body: Option<Zeroizing<Vec<u8>>>,
    ) -> impl Future<Output = Result<HttpReply, HttpError>> + Send;

    /// Opens a streamed response (`call.is_stream()`): returns once the response head arrived.
    /// Sends `Accept: text/event-stream` for `Events`, `application/octet-stream` for `Speech`,
    /// and `Last-Event-ID` when given. `Refused`, without touching the network, unless
    /// [`stream_allowed`] holds, or when the transport policy refuses `addr`.
    fn open_stream(
        &self,
        addr: &GatewayAddr,
        call: &HttpCall,
        token: &SecretString,
        last_event_id: Option<&str>,
        body: Option<Zeroizing<Vec<u8>>>,
    ) -> impl Future<Output = Result<StreamReply<Self::Body>, HttpError>> + Send;
}

/// Whether `token` may be written into a header line (and so be sent at all).
pub fn token_is_sendable(token: &SecretString) -> bool {
    let t = token.expose_secret().as_bytes();
    !t.is_empty() && t.iter().all(|b| (0x21..=0x7E).contains(b))
}

/// The checks every adapter and fake applies before touching the network.
pub fn request_allowed(call: &HttpCall, token: Option<&SecretString>) -> bool {
    !call.is_stream()
        && match token {
            Some(t) => call.authenticated() && token_is_sendable(t),
            None => !call.authenticated(),
        }
}

/// The checks every adapter and fake applies before opening a stream: a stream call, a
/// sendable token and, when given, a non-empty `Last-Event-ID` of at most `MAX_LAST_EVENT_ID`
/// bytes in `0x21..=0x7E`.
pub fn stream_allowed(call: &HttpCall, token: &SecretString, last_event_id: Option<&str>) -> bool {
    call.is_stream()
        && call.authenticated()
        && token_is_sendable(token)
        && last_event_id.is_none_or(|id| {
            !id.is_empty()
                && id.len() <= MAX_LAST_EVENT_ID
                && id.bytes().all(|b| (0x21..=0x7E).contains(&b))
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stream_checks() {
        let ev = HttpCall::Events { audio: true };
        let t = SecretString::from("t");
        let ok = "x".repeat(MAX_LAST_EVENT_ID);
        let long = "x".repeat(MAX_LAST_EVENT_ID + 1);
        for (call, tok, id, want) in [
            (&ev, "t", None, true),
            (&ev, "t", Some(ok.as_str()), true),
            (&ev, "t", Some("41"), true),
            (&ev, "t", Some(long.as_str()), false),
            (&ev, "t", Some("a\nb"), false),
            (&ev, "t", Some("a b"), false),
            (&ev, "t", Some(""), false),
            (&ev, "t", Some("ñ"), false),
            (&ev, "a b", None, false),
            (&ev, "", None, false),
            (&HttpCall::Me, "t", None, false),
        ] {
            assert_eq!(
                stream_allowed(call, &SecretString::from(tok), id),
                want,
                "{call:?} {id:?}"
            );
        }
        assert!(!request_allowed(&ev, Some(&t)));
        assert_eq!(
            format!(
                "{:?}",
                StreamReply {
                    status: 503,
                    body: ()
                }
            ),
            "StreamReply(503)"
        );
    }

    #[test]
    fn path_id_accepts_only_the_safe_charset() {
        for ok in ["c-1", "agent:main:abc", "A_b.9", &"x".repeat(128)] {
            assert!(PathId::new(ok).is_some(), "{ok}");
        }
        for bad in [
            ".",
            "..",
            "",
            "../x",
            "a/b",
            "a b",
            "%2F",
            "a?b",
            "a#b",
            "ñ",
            &"x".repeat(129),
            "a\r\nb",
        ] {
            assert!(PathId::new(bad).is_none(), "{bad:?}");
        }
    }

    #[test]
    fn path_id_dots_only_rejected_when_exact() {
        for ok in ["a.b", "..x", "x..", ".a"] {
            assert!(PathId::new(ok).is_some(), "{ok}");
        }
    }

    #[test]
    fn get_messages_path_has_limit_and_before() {
        let id = PathId::new("c1").unwrap();
        let first = HttpCall::GetMessages {
            id: id.clone(),
            before: None,
            limit: 50,
        };
        assert_eq!(first.path(), "/conversations/c1/messages?limit=50");
        let older = HttpCall::GetMessages {
            id,
            before: PathId::new("m9"),
            limit: 1,
        };
        assert_eq!(older.path(), "/conversations/c1/messages?limit=1&before=m9");
    }

    #[test]
    fn calls_map_to_method_path_and_limits() {
        let id = || PathId::new("c1").unwrap();
        let m = || PathId::new("m9").unwrap();
        // (call, method, path, authenticated, is_stream)
        let cases = [
            (
                HttpCall::WellKnown,
                "GET",
                "/.well-known/fogar-gateway",
                false,
                false,
            ),
            (
                HttpCall::WellKnownLegacy,
                "GET",
                "/.well-known/jota-gateway",
                false,
                false,
            ),
            (HttpCall::Login, "POST", "/auth/login", false, false),
            (HttpCall::Logout, "POST", "/auth/logout", true, false),
            (HttpCall::Me, "GET", "/auth/me", true, false),
            (HttpCall::UpdateMe, "PATCH", "/auth/me", true, false),
            (
                HttpCall::ListConversations,
                "GET",
                "/conversations",
                true,
                false,
            ),
            (
                HttpCall::ListAgents,
                "GET",
                "/conversations/agents",
                true,
                false,
            ),
            (
                HttpCall::GetConversation {
                    id: id(),
                    messages: None,
                },
                "GET",
                "/conversations/c1",
                true,
                false,
            ),
            (
                HttpCall::GetConversation {
                    id: id(),
                    messages: Some(50),
                },
                "GET",
                "/conversations/c1?messages=50",
                true,
                false,
            ),
            (
                HttpCall::GetMessages {
                    id: id(),
                    before: None,
                    limit: 50,
                },
                "GET",
                "/conversations/c1/messages?limit=50",
                true,
                false,
            ),
            (
                HttpCall::GetMessages {
                    id: id(),
                    before: Some(m()),
                    limit: 50,
                },
                "GET",
                "/conversations/c1/messages?limit=50&before=m9",
                true,
                false,
            ),
            (
                HttpCall::CreateConversation,
                "POST",
                "/conversations",
                true,
                false,
            ),
            (
                HttpCall::PostMessage { id: id() },
                "POST",
                "/conversations/c1/messages",
                true,
                false,
            ),
            (
                HttpCall::Withdraw {
                    id: id(),
                    message: m(),
                },
                "DELETE",
                "/conversations/c1/messages/m9",
                true,
                false,
            ),
            (
                HttpCall::Cancel { id: id() },
                "POST",
                "/conversations/c1/cancel",
                true,
                false,
            ),
            (
                HttpCall::Events { audio: false },
                "GET",
                "/events",
                true,
                true,
            ),
            (
                HttpCall::Events { audio: true },
                "GET",
                "/events?audio=1",
                true,
                true,
            ),
            (
                HttpCall::Speech {
                    id: id(),
                    message: m(),
                },
                "POST",
                "/conversations/c1/messages/m9/speech",
                true,
                true,
            ),
            (HttpCall::SystemState, "GET", "/system/state", true, false),
            (HttpCall::ListTerms, "GET", "/me/vocabulary", true, false),
            (HttpCall::AddTerm, "POST", "/me/vocabulary", true, false),
            (
                HttpCall::DeleteTerm { id: 7 },
                "DELETE",
                "/me/vocabulary/7",
                true,
                false,
            ),
            (
                HttpCall::ListRules,
                "GET",
                "/me/vocabulary/replacements",
                true,
                false,
            ),
            (
                HttpCall::AddRule,
                "POST",
                "/me/vocabulary/replacements",
                true,
                false,
            ),
            (
                HttpCall::DeleteRule { id: 9 },
                "DELETE",
                "/me/vocabulary/replacements/9",
                true,
                false,
            ),
            (HttpCall::ListApprovals, "GET", "/approvals", true, false),
            (
                HttpCall::ConversationApprovals { id: id() },
                "GET",
                "/conversations/c1/approvals",
                true,
                false,
            ),
            (
                HttpCall::AnswerApproval { id: id() },
                "POST",
                "/approvals/c1",
                true,
                false,
            ),
            (
                HttpCall::ListGroups,
                "GET",
                "/conversations/groups",
                true,
                false,
            ),
            (
                HttpCall::CreateGroup,
                "POST",
                "/conversations/groups",
                true,
                false,
            ),
            (
                HttpCall::RenameGroup {
                    name: PathName::new("a b", 64).unwrap(),
                },
                "PATCH",
                "/conversations/groups/a%20b",
                true,
                false,
            ),
            (
                HttpCall::DeleteGroup {
                    name: PathName::new("x", 64).unwrap(),
                },
                "DELETE",
                "/conversations/groups/x",
                true,
                false,
            ),
            (
                HttpCall::SetGroup { id: id() },
                "PUT",
                "/conversations/c1/group",
                true,
                false,
            ),
            (
                HttpCall::LinkPreview {
                    link: GithubRef::new("fogarhome", "fogar-agent", true, 116).unwrap(),
                },
                "GET",
                "/links/preview?url=https%3A%2F%2Fgithub.com%2Ffogarhome%2Ffogar-agent%2Fpull%2F116",
                true,
                false,
            ),
            (
                HttpCall::LinkPreview {
                    link: GithubRef::new("a", "b.c_d", false, 9).unwrap(),
                },
                "GET",
                "/links/preview?url=https%3A%2F%2Fgithub.com%2Fa%2Fb.c_d%2Fissues%2F9",
                true,
                false,
            ),
            (
                HttpCall::ListAutomations,
                "GET",
                "/automations",
                true,
                false,
            ),
            (
                HttpCall::SnoozeNotice { id: id() },
                "POST",
                "/notices/c1/snooze",
                true,
                false,
            ),
            (
                HttpCall::DeleteAutomation { id: id() },
                "DELETE",
                "/automations/c1",
                true,
                false,
            ),
            (
                HttpCall::ContinueOrder { id: id() },
                "POST",
                "/automations/c1/continue",
                true,
                false,
            ),
            (HttpCall::ListNotices, "GET", "/notices", true, false),
            (
                HttpCall::NoticeSeen { id: id() },
                "POST",
                "/notices/c1/seen",
                true,
                false,
            ),
            (
                HttpCall::NoticeSpeech { id: id() },
                "POST",
                "/notices/c1/speech",
                true,
                true,
            ),
        ];
        for (call, method, path, auth, stream) in cases {
            assert_eq!(
                (
                    call.method(),
                    call.path(),
                    call.authenticated(),
                    call.is_stream()
                ),
                (method, path.to_string(), auth, stream),
                "{call:?}"
            );
            let max = match call {
                HttpCall::ListConversations
                | HttpCall::ListAgents
                | HttpCall::GetConversation { .. }
                | HttpCall::GetMessages { .. }
                | HttpCall::ListTerms
                | HttpCall::ListRules
                | HttpCall::ListApprovals
                | HttpCall::ConversationApprovals { .. }
                | HttpCall::ListGroups
                | HttpCall::CreateGroup
                | HttpCall::RenameGroup { .. }
                | HttpCall::DeleteGroup { .. } => MAX_LIST_BODY_BYTES,
                HttpCall::ListAutomations | HttpCall::ListNotices => MAX_AUTOMATIONS_BODY_BYTES,
                HttpCall::SystemState => SYSTEM_STATE_MAX_BODY_BYTES,
                _ => MAX_BODY_BYTES,
            };
            assert_eq!(call.max_body(), max, "{call:?}");
        }
    }

    /// A group name stays inside its one path segment whatever it holds, and never shows in
    /// `Debug` (not even through `HttpCall`).
    #[test]
    fn group_name_is_one_encoded_segment() {
        let n = PathName::new("Trabajo/2026 %?#&é🔥 sentinel.~-_", 1536).unwrap();
        assert_eq!(
            n.as_str(),
            "Trabajo%2F2026%20%25%3F%23%26%C3%A9%F0%9F%94%A5%20sentinel.~-_"
        );
        assert!(
            n.as_str()
                .bytes()
                .all(|b| b.is_ascii_graphic() && b != b'/')
        );
        let call = HttpCall::DeleteGroup { name: n };
        assert!(!format!("{call:?}").contains("sentinel"));
        for bad in ["", ".", "..", "a/../b", "../x", "x/.", "a\\..\\b"] {
            assert!(PathName::new(bad, 64).is_none(), "{bad:?}");
        }
        assert!(PathName::new("...", 64).is_some());
        assert!(PathName::new("abcd", 3).is_none());
    }

    /// Only what the gateway itself accepts makes a `GithubRef`, so the query never needs more
    /// encoding than `:` and `/`; `Debug` shows no owner or repo.
    #[test]
    fn github_ref_takes_only_the_gateway_shape() {
        let long = "a".repeat(40);
        let repo = "r".repeat(101);
        for (o, r, n) in [
            ("", "r", 1),
            ("-a", "r", 1),
            (long.as_str(), "r", 1),
            ("a_b", "r", 1),
            ("a", "", 1),
            ("a", ".", 1),
            ("a", "..", 1),
            ("a", "r/x", 1),
            ("a", "r%2F", 1),
            ("a", "r?x", 1),
            ("a", repo.as_str(), 1),
            ("a", "r", 0),
            ("a", "r", 1_000_000_000),
        ] {
            assert!(GithubRef::new(o, r, true, n).is_none(), "{o:?} {r:?} {n}");
        }
        let g = GithubRef::new("Owner-1", "...", false, 999_999_999).unwrap();
        let call = HttpCall::LinkPreview { link: g };
        assert!(!format!("{call:?}").contains("Owner"));
    }
}
