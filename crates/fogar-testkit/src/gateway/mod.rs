//! Mock gateway for protocol v1, at gateway 5.0. One connection driver (`driver.rs`) implements
//! the server side of the protocol as PROTOCOL-SPEC.md describes it; two transports run it:
//! - [`MockGateway`]: a real local WebSocket server (tokio-tungstenite) for end-to-end tests;
//! - [`FakeGatewayLink`]: an in-memory `GatewayLink` for paused-time tests (reconnect/backoff,
//!   72 h soak), where real sockets would race the auto-advancing clock.
//!
//! Server behaviour modelled (spec section in brackets): handshake without `type`, 5 s timeout,
//! 4096-char limit, `protocol: 5` (close 4003, checked before the key; `ready` repeats it, 5.0
//! #417), credential in `token` (a handshake without it, e.g. the 4.x `client_key`, is 4000),
//! key check (4010; the exact 1008 reasons with `m19 = false`) then 4011 `missing scope` when
//! `MockConfig::missing_scope` [§1, §13]; `POST /auth/login` is scripted per test; optional `status` before
//! `ready` [§5]; `end` -> `transcription_partial` + `transcription` [§7]; `send` replaces the
//! active turn [§9]; `turn_start`/`token`/paced `0xA1` audio/`turn_end` [§7, §12]; `cancel` ->
//! `turn_end` [§6]; idle close 1000 after client silence [§13]; malformed JSON ->
//! `INVALID_MESSAGE` (non-fatal) [§6]; scripted closes with any code/reason and abrupt drops.
//! The REST surface (`/.well-known/fogar-gateway`, `/auth/*`) is served on the same port as
//! scripted [`HttpRoutes`] (`MockGateway::routes`).
//! A push waits behind the user's streaming turn; a push arriving while another push is open is
//! dropped (3.0.1 §10: another conversation's push; the same conversation's would fold in).
//! The chat over HTTP (5.0, §16) is [`EventsHub`]: a stateful `GET /events` + conversations
//! gateway installed into the same `HttpRoutes` (`EventsHub::install`), so `FakeGatewayHttp`
//! and `MockHttpServer` serve it alike.
//! `/speech/dictation` (5.0, §16) is its own server (`dictation.rs`, after gateway 5.0.0's
//! `dictation_routes.py`): handshake `{protocol, token}` without `ready`, partials and finals,
//! 1000 after `end`, 4901 with the STT off or a sentence left without its final (each explained by
//! `dictation_incomplete`, 5.22), the 10 s / 310 s ends of a take and one dictation per device; both
//! transports pick it by route.
//! Approvals (§20, 5.11+; `GET /approvals` 5.16) are served by [`EventsHub`] too.
//! Timers, reminders and notices (`automations.rs`, §21) are served by it as well.
//! NOT modelled: STT/barge-in from audio partials, conversations, tool calls, pipeline events,
//! `phrase_interrupted`, `turn_step` (5.9; the turn's and the history's `steps` are always
//! empty: the mock runs no tools), `vocabulary_learned` (5.17, §16 «Learning»), the optional
//! `dictation_id` of `transcription` / `send` / `POST …/messages` and `applied_replacements` of
//! `transcription` (5.17), the login's `installation_id` (the same device again), the title the
//! gateway gives a conversation on its own (#451), what an order does besides its notice (creating,
//! changing and running it, 5.32), the `notices` capability of the handshake (5.29), the caps of
//! `attachment_limits`, `speaker_role` (a TV's remotes), the household's and the OpenClaw isolation
//! codes, and the history of a reply that comes later than its `turn_end` (only its files do).
//!
//! The spec this mock follows is pinned below; `tests/spec_pin.rs` fails when a gateway checkout
//! (`FOGAR_GATEWAY_DIR`) has a different `docs/client-protocol.md`: review the diff, update the
//! mock, then bump both constants.

/// fogar-gateway commit (`v5.44.0` and the contract of `reply_attachments`) whose `docs/client-protocol.md` this mock
/// was last checked against.
pub const SPEC_GATEWAY_COMMIT: &str = "4c59df0fd52907d6a39e3d8291f88e410f6b63ae";
/// `git hash-object docs/client-protocol.md` at [`SPEC_GATEWAY_COMMIT`].
pub const SPEC_BLOB: &str = "9292cb4c1b0b5c1cd7d04dafa01f0aefdb20eb72";

mod automations;
mod dictation;
mod driver;
mod events;
mod http;
mod memory;
mod vocab;
mod ws;

pub use automations::Planted;
pub use driver::{
    Ctl, GatewayLog, MockConfig, REASON_BAD_JSON, REASON_BAD_KEY, REASON_NOT_TEXT, REASON_PROTOCOL,
    REASON_TIMEOUT, REASON_TOO_LARGE,
};
pub use events::{
    APPROVALS_MAX, EventsHub, HubConfig, Learn, QUEUE_MAX, REPLY_FILE_LOST, REPLY_FILE_WAIT,
    RING_MAX, ReplyFile, Scope,
};
pub use http::{
    FakeGatewayHttp, FakeStreamBody, HttpRoutes, MockHttpServer, SeenRequest, StreamStep,
};
pub use memory::{FAKE_MAX_FRAME, FakeGatewayLink, FakeSession};
pub use ws::MockGateway;

/// Which `WsRoute` each accepted connection used, oldest first.
pub trait RouteLog {
    fn routes_used(&self) -> Vec<fogar_ports::gateway::WsRoute>;
}
