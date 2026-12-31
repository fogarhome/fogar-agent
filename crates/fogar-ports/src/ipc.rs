//! IPC server port: the local UI (Swift app on macOS) talks to the agent over a local socket.
//! ADR-0002: Unix domain socket, not XPC. This port is the transport + peer identity only; the
//! request vocabulary is the small closed enum below (fogar-secure-rust IPC-4: no "run arbitrary
//! command/path" method, typed messages, bounded frames).
//!
//! - ASYNC (accept and request/response latency are real I/O). Not dyn-compatible: the core is
//!   generic over `S: IpcServer`.
//! - `accept` and `IpcConn::recv` MUST be **cancel-safe** (they are `select!` branches).
//! - Adapters authenticate the peer BEFORE returning from `accept` (uid via `SO_PEERCRED` /
//!   `getpeereid`; on macOS also the audit token -> SecCode designated requirement). A peer that
//!   fails is dropped inside the adapter and never reaches the core.
//! - Adapters bound frame size (`MAX_FRAME_BYTES`) and reject unknown fields.
//!
//! How Windows/Linux would do this: Linux UDS in `$XDG_RUNTIME_DIR` + `SO_PEERCRED`;
//! Windows named pipe with a user-SID DACL, `reject_remote_clients(true)`. Same port.

use crate::{Support, gateway_http::GatewayOp};
use std::future::Future;

/// Largest IPC frame an adapter accepts or sends.
pub const MAX_FRAME_BYTES: usize = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub struct IpcCaps {
    /// The adapter verifies the peer's OS user.
    pub peer_uid: Support,
    /// The adapter verifies the peer's code signature (macOS audit token + SecCode).
    pub peer_code_identity: Support,
}

impl IpcCaps {
    pub const NONE: Self = Self {
        peer_uid: Support::Unsupported,
        peer_code_identity: Support::Unsupported,
    };
}

/// Who is on the other end, as verified by the adapter. Never derived from message content.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct PeerIdentity {
    pub uid: Option<u32>,
    /// Private: only [`PeerIdentity::verified_signer`] sets it, so elevating a peer is always an
    /// explicit, greppable act in an adapter.
    code_id: Option<String>,
}

impl PeerIdentity {
    /// A peer authenticated by OS user only.
    pub fn uid_only(uid: Option<u32>) -> Self {
        Self { uid, code_id: None }
    }
    /// A peer the adapter VERIFIED is signed by the same signer as the agent and carries the
    /// expected identifier (ADR-0002 amendment). Grants `PeerCheck::SameSigner`.
    pub fn verified_signer(uid: Option<u32>, code_id: String) -> Self {
        Self {
            uid,
            code_id: Some(code_id),
        }
    }
    pub fn code_id(&self) -> Option<&str> {
        self.code_id.as_deref()
    }
    pub fn check(&self) -> PeerCheck {
        if self.code_id.is_some() {
            PeerCheck::SameSigner
        } else {
            PeerCheck::UidOnly
        }
    }
}

/// Largest password accepted (UTF-8 bytes; the gateway caps it at 1024).
pub const PASSWORD_MAX_BYTES: usize = 1024;

/// The person's account password, exactly as typed (never trimmed). It crosses the IPC once,
/// for `Login`: redacted `Debug`, wiped on drop, never stored.
#[derive(Clone, PartialEq, Eq)]
pub struct Password(secrecy::zeroize::Zeroizing<String>);

impl Password {
    /// Keeps the password only if it is 1..=`PASSWORD_MAX_BYTES` bytes.
    pub fn parse(typed: &str) -> Option<Self> {
        (!typed.is_empty() && typed.len() <= PASSWORD_MAX_BYTES)
            .then(|| Self(secrecy::zeroize::Zeroizing::new(typed.to_owned())))
    }
    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for Password {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Password(<redacted>)")
    }
}

/// Largest JSON body the app may send with a `GatewayCall`.
pub const GATEWAY_BODY_MAX_BYTES: usize = 16 * 1024;
/// Largest JSON body of `GatewayOp::MessageSend`, all its `GatewayBody` parts together: the
/// gateway's own limit (6 MiB of files in base64, and the rest).
pub const GATEWAY_FILES_BODY_MAX_BYTES: usize = 9 * 1024 * 1024;
/// Largest text of one `IpcResponse::GatewayPart`. In JSON a quote or a line break takes two
/// bytes, so half the frame would do; this leaves room for more.
pub const GATEWAY_PART_MAX_BYTES: usize = 24 * 1024;

/// A body on its way between the app and the gateway: passwords go up, device keys and pairing
/// codes come down. Wiped on drop; `Debug` shows its size.
#[derive(Clone, PartialEq, Eq)]
pub struct GatewayText(secrecy::zeroize::Zeroizing<String>);

impl GatewayText {
    pub fn new(text: String) -> Self {
        Self(secrecy::zeroize::Zeroizing::new(text))
    }
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for GatewayText {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "GatewayText({} B)", self.0.len())
    }
}

/// Why a `GatewayCall` got no answer from the gateway (v24). A write that ends in `Offline`,
/// `Timeout` or `TooLarge` may have happened: nobody repeats it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum GatewayFailure {
    /// No account, no gateway, or the connection (or the account) went away midway.
    Offline,
    /// Over its deadline (a stream: too long without a byte).
    Timeout,
    /// The gateway answered, over the operation's cap: what it said, also of a write, is lost.
    TooLarge,
    /// Not sent: the id is missing, wrong or not wanted, or the body is not JSON, is over
    /// `GATEWAY_BODY_MAX_BYTES` or goes with a read.
    Invalid,
    /// Not sent: too many calls in flight.
    Busy,
    /// Not sent, for sure: the call carries a secret, the address is in clear and Tailscale does
    /// not say now that it is one of the person's own machines.
    Insecure,
}

/// What the person typed to sign in. `password` is `None` when it is empty or over
/// `PASSWORD_MAX_BYTES`: the core answers `BadCredentialsInput` without calling the gateway.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoginForm {
    pub address: String,
    pub username: String,
    pub password: Option<Password>,
    /// Only after `LoginFailure::PasswordChangeRequired`: the one the person chooses instead of
    /// `password` (v26).
    pub new_password: Option<Password>,
}

/// Requests a UI may send. Closed set (no generic "exec"). The address in `Login` is the person's
/// raw input; the core validates it (`GatewayAddr::parse`). `GatewayCall` names one of a closed
/// list of operations, never a route.
///
/// Authorization (IPC-4): `Login` and `Logout` change where the agent sends the user's voice and
/// under whose account, and `Reconnect` makes the agent spend the stored key to take the conversation back from another
/// session of the user, so the core answers them only for a `PeerCheck::SameSigner` peer; a
/// `UidOnly` peer gets `Refused` unless the composition root explicitly opts in for development
/// builds. Everything else is read-only and open to any authenticated peer.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum IpcRequest {
    /// Version handshake: the UI states the IPC protocol version it speaks.
    Hello { version: u32 },
    /// Current health snapshot.
    Status,
    /// From now on the agent pushes `IpcResponse::Event` with the latest status whenever it
    /// changes (latest value only, never a backlog). Answered with `Subscribed` + one `Event`.
    /// A subscribed connection is not closed for being idle, but a pushed `Event` that misses
    /// the write deadline closes it (a client that stops reading cannot hold a slot), and
    /// subscribers share the bounded connection slots (`IPC_MAX_CONNS`).
    Subscribe,
    /// Look for gateways (saved address, this Mac, the tailnet peers). Answered with `Discovered`.
    Discover,
    /// Sign in to a gateway with the person's account (v5). Answered with `LoggedIn` or
    /// `LoginFailed`. Boxed so the enum (and every queue slot carrying it) stays its v4 size.
    Login(Box<LoginForm>),
    /// Sign out: tell the gateway (best effort), delete the account from the secret store and
    /// stop the link. Answered with `LoggedOut`.
    Logout,
    /// The person asks to connect again after the link parked for a reason only they can settle
    /// (gateway close 4011 "missing scope" or 4020/4021 agent refused once the admin fixed it,
    /// 4003 once the gateway was updated). Answered with `Reconnecting` (one new attempt; progress arrives as status
    /// `Event`s), or `Refused` when the link is not parked for such a reason.
    Reconnect,
    // ---- conversation (v4). Strictly `PeerCheck::SameSigner`: they carry or reveal user
    // content and can open the microphone. NOT `may_pair()`: the development uid-only opt-in
    // for signing in never extends to these. ----
    /// From now on the agent pushes `IpcResponse::Conversation` (latest view only). Answered
    /// with `ConversationSubscribed` + one `Conversation`. Only a subscribed connection may
    /// start a take or confirm a turn as visible.
    SubscribeConversation,
    /// Typed (or reviewed) text. Answered with `TextAccepted` or `TextRefused`. `interrupt`
    /// («Enviar ya», v7): the running turn of the open conversation ends `interrupted` and this
    /// message goes next (gateway `POST …/messages {interrupt: true}`); ignored when it creates
    /// a conversation.
    SendText { text: UserText, interrupt: bool },
    /// The person pressed the microphone button. The core's single consent point decides.
    /// Answered with `CaptureStarted` or `CaptureRefused`. The take belongs to the connection
    /// that opened it: if that connection closes or stops being subscribed (including being
    /// dropped for missing a push deadline), the take ends with `Discard`.
    ///
    /// Ordering (issue #26): before it answers `CaptureStarted`, the core publishes the view
    /// with `activity = UserActivity::Recording` (every later `Conversation` push carries it
    /// until the take ends). The app treats a view with any other activity received after
    /// `CaptureStarted` as "take closed", so a push of the previous view arriving after the answer would close the
    /// take with the microphone still open. This is a core obligation (the IPC adapter only
    /// frames what the core sends, in order); it is tested in fogar-core, not in the
    /// `ipc_server` contract suite.
    ///
    /// v11: `mode` says how the take ends (it may change with `SetCaptureMode`); `then` is where
    /// the transcript goes when the core ends the take itself (an `Auto` silence or a cut). The
    /// chat sends `Review`; system dictation (S10) sends `Deliver`, or `Send` for its «send to
    /// Fogar» key. The 5 s silence cut is for the chat's takes (`then: Review`) and for `Auto`:
    /// any other `Hold` or `HandsFree` take waits for the person through any pause. No take lasts
    /// more than 5 minutes. A cut (silence, safety, the gateway's own) never sends: `Send` falls
    /// back to `Review`, `Deliver` delivers marked `partial`. An `Auto` silence end is the
    /// person's own end, like `CaptureEnd { then }` (with `Send`: only a clean, non-empty take is
    /// sent, as for `CaptureEnd { Send }`). It counts the audio since the last voice or new
    /// words, so it never ends a take in which nobody has spoken yet (the 5 s cut does), nor one
    /// whose microphone stalled.
    ///
    /// A take started with `then: Deliver` is a *system take*, whatever ends it:
    /// - its words never reach the shared `ConversationView`: no `live` partials, no `draft`, no
    ///   entries; only `activity` changes;
    /// - while its owner is connected, it gets exactly one `Dictated` per take, for every end:
    ///   `CaptureEnd { Deliver | Review }`, an `Auto` silence, a cut, a take shorter than the
    ///   minimum, a failure, a sign-out or the agent stopping (empty text when nothing usable);
    ///   `CaptureEnd { Discard }` delivers an empty text; `CaptureEnd { Send }` sends instead (the
    ///   person switched to «send to Fogar»), with no `Dictated`. A take that could not be sent
    ///   (not clean, empty, no link, a read-only account, busy) gets its `Dictated` after all;
    ///   otherwise it is a message like a typed one, and shows as failed in the chat if the
    ///   gateway does not take it or the agent chosen for a new conversation is gone. When the
    ///   agent stops, the `Dictated` is best effort.
    ///
    /// A take started with any other `then` never produces a `Dictated`; its `CaptureEnd { Deliver }`
    /// is handled as `Discard`. The connection must still be conversation-subscribed to start
    /// either kind.
    CaptureStart {
        gesture: CaptureGesture,
        mode: CaptureMode,
        then: CaptureThen,
    },
    /// The person ended the take. Answered with `CaptureEnded`. `Discard` also throws away a
    /// take that ended already while its words are on their way (`Transcribing`; v14): with
    /// `Auto` the core ends it, and the person may still change their mind.
    CaptureEnd { then: CaptureThen },
    /// v11: changes how the open take ends. Only the connection that owns it; answered with
    /// `CaptureModeSet`, or `Refused` when it owns none.
    SetCaptureMode { mode: CaptureMode },
    /// Cancel button. Answered with `TurnCancelSent`.
    CancelTurn,
    // ---- the conversations (v6). Same-signer only, like the conversation above. ----
    /// From now on the agent pushes `IpcResponse::Conversations` (latest list only). Answered
    /// with `ListSubscribed` + one `Conversations`.
    ListConversations,
    /// Show this conversation (an id from the list). Answered with `ConversationOpened`; what it
    /// holds arrives in the next `Conversation` pushes.
    OpenConversation { id: String },
    /// Nothing open: the next `SendText` starts a new conversation, with `agent` (v7: one of
    /// `ConversationView::agents`; `None` = the gateway's default). Answered with
    /// `ConversationOpened`, or `ActionRefused(AgentNotAllowed)` for an agent not in the list.
    NewConversation { agent: Option<String> },
    /// The person asked to allow the microphone (may show the system prompt). Answered with
    /// `MicPermission` once decided.
    RequestMicPermission,
    // ---- writing for real (v7). Same-signer only, like the conversation above. ----
    /// «Quitar» a pending message of the open conversation (this device's or another's).
    /// Answered with `Withdrawn`, also when it already started (nothing changes: the gateway's
    /// `404 not_pending` is quiet), or `ActionRefused`.
    Withdraw { message_id: String },
    /// «Ver más antiguos»: the page of history of the open conversation before the history id
    /// `before` (a page's `next`), or before the view's `older_from` when `None`. Answered with
    /// `OlderPage` or `ActionRefused`. Stateless: the agent keeps no pages and no cursor, so the
    /// app holds where it is (a relaunch starts again from the view's `older_from`). With no
    /// `before` while the view has older history but none of its own (its bounds pushed it all
    /// out), the agent reads the conversation again and answers an empty page with `has_more`:
    /// the view read again carries the `older_from` to go on from.
    LoadOlder { before: Option<String> },
    /// «Recibir avisos en este Mac»: make this device the person's notification device (`on`)
    /// or clear it. Answered with `NotifyDeviceSet` (the view's `notify_device` follows) or
    /// `ActionRefused`.
    SetNotifyDevice { on: bool },
    // ---- listening on demand (v8). Same-signer and conversation-subscribed only: it spends
    // paid TTS and makes sound. ----
    /// «Escuchar»: play the voice of a finished reply of the open conversation `conversation`.
    /// The turn is named as the view names it: `history_id` for a reply from history, else its
    /// live `turn_id` (when both are given `history_id` wins). Answered with `ListenStarted`
    /// (what happens shows in `ConversationView::listen`) or `ActionRefused`. One at a time: a
    /// new `Listen` replaces the one playing. Once started it plays to the end, also when
    /// another conversation is opened, a turn is cancelled or the link drops; only
    /// `StopListening`, a take, a sign-out or the asking connection closing stop it.
    Listen {
        conversation: String,
        turn_id: Option<String>,
        history_id: Option<String>,
    },
    /// Stop the reply being listened to (idempotent). Answered with `ListenStopped`.
    StopListening,
    // ---- the home's state for who may see it (v9). Same-signer only. ----
    /// «Estado» opened (`on`) or closed. While on, and while the account may (`status` or
    /// `settings` among `AccountInfo::permissions`; on a gateway without permissions,
    /// `AccountInfo::admin`), the agent reads the gateway's `GET /system/state` every
    /// `SYSTEM_STATE_EVERY` (one call at a time, shared by every connection that asked) and
    /// pushes `IpcResponse::SystemState` to this connection. Answered with `SystemStateWatch`,
    /// or `ActionRefused(MissingScope)` for an account that may not and
    /// `ActionRefused(NotReady)` while that is not known yet. It stops with `on: false`, when
    /// this connection closes, when the agent stops, and at a `Failed(Forbidden)`.
    WatchSystemState { on: bool },
    // ---- the turns running in every conversation (v24). Same-signer only: a step's `detail` is
    // the command, the query or the path. ----
    /// «Actividad» opened (`on`) or closed. While on, the agent pushes `IpcResponse::Activity` to
    /// this connection. Answered with `ActivityWatch`, then (`on`) one `Activity`. While the
    /// gateway is away the last set stays; it empties at once with the account. It stops with
    /// `on: false` and when this connection closes.
    WatchActivity { on: bool },
    // ---- approvals (v10, gateway §20). Same-signer only: they show the commands OpenClaw wants
    // to run and answering one lets it run. ----
    /// From now on the agent pushes `IpcResponse::Approvals` (latest view only, every
    /// conversation the account sees). Answered with `ApprovalsSubscribed` + one `Approvals`.
    WatchApprovals,
    /// «Aprobar» (`approve`) or «Denegar» an approval of the view by its `id`. Answered with
    /// `ApprovalAnswered`; the view follows the gateway's `approval_resolved`.
    AnswerApproval { id: String, approve: bool },
    /// The input and output of one step of the open conversation (v13, when the person unfolds
    /// it): `turn` is the `TurnView::turn_id` or, for a turn from history, its `history_id`;
    /// `step` its `StepView::step`. Answered with `StepIo`.
    StepIo { turn: String, step: u32 },
    // ---- the person's speech vocabulary (v12). Same-signer only: it is the person's words. ----
    /// «Mi vocabulario»: the person's words (`kind: Term`) or rules (`kind: Rule`) from the
    /// gateway (`GET /me/vocabulary[/replacements]`). Answered with `VocabularyList` or
    /// `VocabularyRefused`.
    ListVocabulary { kind: VocabularyKind },
    /// Add a word by hand (`POST /me/vocabulary`). Answered with `VocabularyAdded` (also when it
    /// was already there) or `VocabularyRefused`.
    AddVocabularyTerm { term: UserText },
    /// Add a replacement rule by hand (`POST /me/vocabulary/replacements`). Answered like
    /// `AddVocabularyTerm`; the same `from` with another `to` is `Conflict`.
    AddVocabularyRule { from: UserText, to: UserText },
    /// Delete a row of the list by its `id` (also «Deshacer» of a learned entry: the gateway then
    /// blocks that pair for 60 days). Answered with `VocabularyDeleted` (also when the row was
    /// already gone: `NotFound` is not sent for it) or `VocabularyRefused`.
    DeleteVocabulary { kind: VocabularyKind, id: u64 },
    // ---- conversation groups (v15, gateway 5.18 §14). Same-signer only: group names are
    // people's words and the catalogue is shared by the whole home. Each is answered with
    // `GroupDone` or `GroupRefused`; the list and the catalogue follow in their pushes. A name
    // is trimmed, 1..=`GROUP_NAME_MAX_BYTES` and free of control, bidi and invisible characters
    // (else `Invalid`, no call). ----
    /// «Nuevo grupo»: an empty group (`POST /conversations/groups`); one that exists is no error.
    CreateGroup { name: UserText },
    /// Put a conversation of the list in `group` (one not in the catalogue joins it), or take it
    /// out of any with `None` (`PUT /conversations/{id}/group`). A conversation with no message
    /// yet has no OpenClaw session: the gateway refuses it (`Unavailable`), so the app does not
    /// offer it.
    MoveToGroup { id: String, group: Option<UserText> },
    /// Rename a group for everyone (`PATCH /conversations/groups/{name}`): only an administrator
    /// (`AccountInfo::admin`), else `Forbidden`.
    RenameGroup { name: UserText, to: UserText },
    /// Delete a group for everyone; its conversations stay, with no group
    /// (`DELETE /conversations/groups/{name}`). Administrator only, like `RenameGroup`.
    DeleteGroup { name: UserText },
    /// The state of a public GitHub pull request or issue the chat links to (v17), asked of the
    /// gateway (`/links/preview`, which caches it). Answered with `GithubState`: `None` when it
    /// has none (private, missing, an older gateway, GitHub's limit, offline) or the parts are not
    /// a GitHub link (`fogar_ports::gateway_http::GithubRef`). Same-signer only. Owner and repo
    /// are what the person reads: `UserText` keeps them out of `Debug`.
    AskGithubState {
        owner: UserText,
        repo: UserText,
        pull: bool,
        number: u32,
    },
    // ---- timers, reminders and what they leave when their time comes (v20). «Alert» here is the
    // gateway's `notice` (`Notice` already names a take's). Same-signer only: they are the
    // person's words and they make sound. An `id` is one of the last view's. ----
    /// From now on the agent pushes `IpcResponse::Alerts` and `IpcResponse::Automations` (latest
    /// views only). Answered with `AlertsSubscribed` + one of each.
    WatchAlerts,
    /// The app has this alert in view (nothing sounds without something visible): if it rings on
    /// this Mac, its voice plays, once. It stays silent while the person dictates or something
    /// already sounds; the app then offers `ListenAlert`. That was its one chance, except without a
    /// link: say it again once it is back. A voice that has not started when `ring_until_ms`
    /// passes, or that a sleep carried past it, stops. Answered with `AlertDone` either way:
    /// `AlertView::voice` tells what sounds.
    AlertShown { id: String },
    /// «Escuchar» an alert: the person asked, so it replaces whatever is being listened to, like
    /// `Listen`. `StopListening` stops it. Answered with `ListenStarted` or `ActionRefused`.
    ListenAlert { id: String },
    /// «Hecho»: seen on every device. Answered with `AlertDone` (also when it was already gone)
    /// or `ActionRefused`.
    AlertSeen { id: String },
    /// «Posponer 10 minutos»: the same thing again in 10 minutes, and this one seen. Answered with
    /// `AlertDone` once the new one exists (also when somebody had already seen it), or
    /// `ActionRefused` (the alert stays; asking again never makes two).
    SnoozeAlert { id: String },
    /// Cancel an active timer or reminder. Answered like `AlertSeen`.
    CancelAutomation { id: String },
    /// «Continuar» (v22) an order that waits for a permission, by its alert: the agent goes on in
    /// the same chat and asks for the permission again, so the person must be there. Nothing is
    /// authorized here. Answered with `AlertDone` (the alert goes) or `ActionRefused`
    /// (`NotWaiting`: it had ended, or somebody else went on with it).
    ContinueOrder { id: String },
    /// One operation of the gateway for the app's own screens (v24), as the signed-in person.
    /// Same authorization as `Login` (it reads and changes the home). Answered with one or more
    /// `GatewayPart` in order, or `GatewayFailed`; `HouseStream` keeps answering until the
    /// gateway ends it. Closing the connection cuts the call at once. One more request may wait
    /// its turn on the connection; a second one, or any during a stream, closes it.
    /// `MessageSend` has no `body`: it follows in `GatewayBody` parts, each sent only after a
    /// `GatewayNext`. The answer of `MessageFile` is the file in base64.
    GatewayCall {
        op: GatewayOp,
        /// Only for the operations that take one; for `VoiceUpdate`, the `etag` of the last
        /// `Voice`; for `ToolCalls` and `HouseActivity`, optional, the last row it has (the next
        /// page); for `HomeTerm*` and `HomeRule*`, the home's.
        id: Option<String>,
        /// The second id, only for `DeviceToolSet` (the tool), `DeviceProfileSet` and
        /// `DeviceProfileDelete` (the profile), `HomeTermDelete` and `HomeRuleDelete` (the row).
        sub: Option<String>,
        /// JSON, sent as is.
        body: Option<GatewayText>,
    },
    /// A piece of the body of the `MessageSend` just asked (v27): its text is the JSON cut where
    /// the app likes, whole after `last`. One at a time: with another request queued behind it,
    /// nobody could tell who wrote a part (ADR-0002) and the connection closes.
    GatewayBody { text: GatewayText, last: bool },
}

/// Where a GitHub pull request or issue is (v17), as the gateway says it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GithubState {
    Open,
    /// A pull request still in draft.
    Draft,
    /// A pull request that was merged.
    Merged,
    Closed,
}

/// Longest group name the agent shows or sends, in UTF-8 bytes. The gateway takes up to 512
/// UTF-16 units; this keeps the list and the catalogue inside one IPC frame. A longer name, or one
/// with control, bidi or invisible characters, is not shown (its conversations show with no
/// group). shortcut: names over 128 bytes are hidden, raise it with a frame-fit pass if people
/// hit it.
pub const GROUP_NAME_MAX_BYTES: usize = 128;
/// Most groups in the catalogue (the gateway's cap).
pub const GROUPS_MAX: usize = 100;

/// The group catalogue, in OpenClaw's order. People's words: `Debug` shows the count.
#[derive(Clone, PartialEq, Eq, Default)]
pub struct GroupNames(pub Vec<String>);

impl std::fmt::Debug for GroupNames {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "GroupNames({})", self.0.len())
    }
}

/// Why a group request gave nothing. One sentence each in the UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum GroupFailure {
    /// The name was not accepted (blank, too long, odd characters; also the gateway's `422`).
    Invalid,
    /// `404`: that group, or that conversation, is not there (any more).
    NotFound,
    /// `409 group_exists`: a group with the new name already exists.
    Exists,
    /// `409 too_many_groups`: the catalogue is full (100).
    TooMany,
    /// `403`: renaming and deleting are for administrators; or the account cannot write.
    Forbidden,
    /// OpenClaw is not answering or refused it (`502`/`503`): try again later.
    Unavailable,
    /// No link, no answer in time, a reply that could not be read, or the agent is busy.
    NotReady,
}

/// Which of the two vocabulary lists.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum VocabularyKind {
    /// A word the transcriber should expect.
    Term,
    /// A rule that replaces `from` with `to` in what was dictated.
    Rule,
}

/// Longest word and longest side of a rule, in bytes (the gateway's own limits), and the most
/// rows of one list / entries of one learned notice the agent keeps.
pub const VOCABULARY_TERM_MAX_BYTES: usize = 40;
pub const VOCABULARY_RULE_MAX_BYTES: usize = 60;
pub const VOCABULARY_LIST_MAX: usize = 200;
pub const VOCABULARY_LEARNED_MAX: usize = 20;

/// One word or rule of the person's vocabulary (a row of the list, or something just learned).
/// `id` is the gateway's row id: what `DeleteVocabulary` takes. `Debug` shows sizes only.
#[derive(Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum VocabularyEntry {
    Term {
        id: u64,
        term: String,
        /// The gateway learned it (else the person added it).
        learned: bool,
    },
    Rule {
        id: u64,
        from: String,
        to: String,
        learned: bool,
    },
}

impl VocabularyEntry {
    pub fn kind(&self) -> VocabularyKind {
        match self {
            VocabularyEntry::Term { .. } => VocabularyKind::Term,
            VocabularyEntry::Rule { .. } => VocabularyKind::Rule,
        }
    }
    pub fn id(&self) -> u64 {
        match self {
            VocabularyEntry::Term { id, .. } | VocabularyEntry::Rule { id, .. } => *id,
        }
    }
}

impl std::fmt::Debug for VocabularyEntry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            VocabularyEntry::Term { id, term, learned } => {
                write!(f, "Term({id}, {} B, learned {learned})", term.len())
            }
            VocabularyEntry::Rule {
                id,
                from,
                to,
                learned,
            } => write!(
                f,
                "Rule({id}, {} B -> {} B, learned {learned})",
                from.len(),
                to.len()
            ),
        }
    }
}

/// The answer to `ListVocabulary`: every row the gateway has, at most `VOCABULARY_LIST_MAX`
/// (the wire layer trims it further if it would not fit one frame).
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct VocabularyList {
    pub kind: VocabularyKind,
    pub entries: Vec<VocabularyEntry>,
}

impl VocabularyList {
    pub fn new(kind: VocabularyKind, entries: Vec<VocabularyEntry>) -> Self {
        Self { kind, entries }
    }
}

/// Why a vocabulary request gave nothing. One sentence each in the UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum VocabularyFailure {
    /// `404` on a list or an add: this gateway does not learn vocabulary yet.
    Unsupported,
    /// `403 person_required`: a household device has no person; sign in with an account.
    PersonRequired,
    /// `429`: too many writes in a minute; wait a moment.
    TooManyWrites,
    /// `409 vocabulary_full`: the person is at the cap and nothing may be forgotten.
    Full,
    /// `409 rule_exists` / `vocabulary_conflict`: that `from` has another rule (delete it first).
    Conflict,
    /// `422`: the text was not accepted (empty, too long, odd characters).
    Invalid,
    /// The account may read but not write conversations (`403 missing_scope`).
    MissingScope,
    /// No link, no answer in time, a 5xx or a reply that could not be read: try again.
    NotReady,
    /// The agent is busy with other calls: try again.
    Busy,
}

/// What the gateway just learned of the person's vocabulary (`vocabulary_learned` on `/events`),
/// as the conversation view carries it. Latest wins (the view is latest-only): `seq` grows with
/// every event so the app shows each one once, however many views it sees it in. A new account
/// or a sign-out clears it.
#[derive(Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct LearnedView {
    pub seq: u64,
    /// At most `VOCABULARY_LEARNED_MAX`; every one has `learned: true`.
    pub entries: Vec<VocabularyEntry>,
}

impl LearnedView {
    pub fn new(seq: u64, entries: Vec<VocabularyEntry>) -> Self {
        Self { seq, entries }
    }
}

impl std::fmt::Debug for LearnedView {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "LearnedView({}, {} entries)",
            self.seq,
            self.entries.len()
        )
    }
}

/// How often the agent reads `/system/state` while someone watches it.
pub const SYSTEM_STATE_EVERY: std::time::Duration = std::time::Duration::from_millis(2500);

/// How long the agent waits after a read whose body was over the cap
/// (`gateway_http::SYSTEM_STATE_MAX_BODY_BYTES`): it would not fit next time either.
pub const SYSTEM_STATE_TOO_LARGE_EVERY: std::time::Duration = std::time::Duration::from_secs(30);

/// Why a `/system/state` read gave nothing to show.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum SystemStateError {
    /// The state does not fit one IPC frame (the read is cut at
    /// `gateway_http::SYSTEM_STATE_MAX_BODY_BYTES`); the next read tries again, spaced by
    /// `SYSTEM_STATE_TOO_LARGE_EVERY`.
    TooLarge,
    /// No answer, a missed deadline, a 5xx or a body that is not a JSON object; the next read
    /// tries again.
    Unavailable,
    /// `401`/`403`, or the account may no longer see it: the watch STOPPED (a new
    /// `WatchSystemState { on: true }` starts it again).
    Forbidden,
}

/// One read of `/system/state`, pushed to the connections that watch it.
#[derive(Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum SystemStateUpdate {
    /// The gateway's JSON object exactly as it came (compact text). It is the home's live
    /// state: sessions, services, devices; no secrets by the gateway's contract.
    State(String),
    Failed(SystemStateError),
}

/// Size only: the state names people's devices.
impl std::fmt::Debug for SystemStateUpdate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SystemStateUpdate::State(s) => write!(f, "State({} B)", s.len()),
            SystemStateUpdate::Failed(e) => write!(f, "Failed({e:?})"),
        }
    }
}

/// Who is signed in, as the last `/auth/me` said (v9). Never carries the token.
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct AccountInfo {
    pub display_name: String,
    pub username: String,
    /// As the gateway says it (`owner`, `admin`, `member`; may grow).
    pub role: String,
    /// The home's name; empty when the account has no home.
    pub home: String,
    /// `role` is `owner` or `admin` AND this device's effective scopes hold `home:admin`.
    pub admin: bool,
    /// What the person may see and do, as the gateway says it (`house.view`, `people`…; may
    /// grow). Empty with a gateway that does not send them. Only to show or hide: the gateway
    /// checks each call.
    pub permissions: Vec<String>,
}

impl AccountInfo {
    pub fn new(display_name: String, username: String, role: String, home: String) -> Self {
        Self {
            display_name,
            username,
            role,
            home,
            admin: false,
            permissions: Vec::new(),
        }
    }
    pub fn with_admin(mut self, admin: bool) -> Self {
        self.admin = admin;
        self
    }
    pub fn with_permissions(mut self, permissions: Vec<String>) -> Self {
        self.permissions = permissions;
        self
    }
}

/// Personal data stays out of logs: role and admin only.
impl std::fmt::Debug for AccountInfo {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AccountInfo")
            .field("role", &self.role)
            .field("admin", &self.admin)
            .finish_non_exhaustive()
    }
}

/// Link state as the UI shows it. Mirrors fogar-core's link states without their internals.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum LinkPhase {
    /// No account (wire value kept from S1): the UI shows the sign-in screen.
    NotPaired,
    Connecting,
    Ready,
    /// Waiting before the next attempt.
    Reconnecting,
    /// The gateway refused us in a way retrying on our own will not fix (bad config, client bug,
    /// missing scope). Some reasons accept a `Reconnect`.
    Parked,
    Stopping,
}

/// The gateway the agent is signed in to. Never carries the token.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct GatewayInfo {
    /// `http(s)://host:port` form of the address.
    pub address: String,
    /// The home's name (the gateway's `name`, e.g. "green-house").
    pub name: String,
    /// Gateway version from the last `/.well-known` or `ready`; empty when unknown.
    pub version: String,
    /// The name this client was registered with (the admin may have overridden ours).
    pub client_name: String,
    /// The signed-in person's display name; empty when unknown.
    pub user: String,
}

impl GatewayInfo {
    pub fn new(address: String, name: String, version: String, client_name: String) -> Self {
        Self {
            address,
            name,
            version,
            client_name,
            user: String::new(),
        }
    }
    pub fn with_user(mut self, user: String) -> Self {
        self.user = user;
        self
    }
}

/// How the IPC adapter authenticated this UI (shown honestly in the app).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum PeerCheck {
    /// Same OS user only (Linux; unsigned/ad-hoc builds on macOS).
    UidOnly,
    /// Same user AND same code signer as the agent + expected bundle id (macOS).
    SameSigner,
}

/// Plain status data for the UI. Contains no secrets and no user content.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct StatusReport {
    /// Human-readable link label (as in slice 0), for logs and the CLI.
    pub link: String,
    pub phase: LinkPhase,
    /// `None` when not signed in. Boxed so pushed status events stay small in every queue.
    pub gateway: Option<Box<GatewayInfo>>,
    pub sessions: u64,
    pub turns_completed: u64,
    pub boot_mode: String,
    pub peer_check: PeerCheck,
    /// The gateway's transcriber and TTS as last heard (`Unknown` until a session is ready).
    pub transcriber: ServiceState,
    pub tts: ServiceState,
    /// The account lacks `conversations:write` (`/auth/me`, or a `403 missing_scope`).
    pub read_only: bool,
    /// Who is signed in, from the last `/auth/me`; `None` until it answered (and signed out).
    /// Boxed so pushed status events stay small in every queue.
    pub account: Option<Box<AccountInfo>>,
    /// The gateway's orchestrator (OpenClaw), from the last `/system/state` read: `Up`,
    /// `Reconnecting` or `Down`; `Unknown` whenever nobody watches the state (v9).
    pub orchestrator: ServiceState,
    /// The last times this Mac lost the gateway and got it back, newest first (v24, at most
    /// [`OUTAGES_MAX`]); since the agent started and for this account only.
    pub outages: Vec<Outage>,
}

/// A time without the gateway that is over (v24).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Outage {
    /// When it was lost, in ms since 1970 on this Mac's clock.
    pub at_ms: u64,
    /// How long, not counting while the Mac slept.
    pub secs: u64,
}

pub const OUTAGES_MAX: usize = 5;

impl StatusReport {
    pub fn with_outages(mut self, outages: Vec<Outage>) -> Self {
        self.outages = outages;
        self
    }
    pub fn with_account(mut self, account: Option<AccountInfo>) -> Self {
        self.account = account.map(Box::new);
        self
    }
    pub fn with_orchestrator(mut self, orchestrator: ServiceState) -> Self {
        self.orchestrator = orchestrator;
        self
    }
    pub fn with_voice(mut self, transcriber: ServiceState, tts: ServiceState) -> Self {
        self.transcriber = transcriber;
        self.tts = tts;
        self
    }
    pub fn with_read_only(mut self, read_only: bool) -> Self {
        self.read_only = read_only;
        self
    }
    pub fn new(
        link: String,
        phase: LinkPhase,
        gateway: Option<GatewayInfo>,
        sessions: u64,
        turns_completed: u64,
        boot_mode: String,
        peer_check: PeerCheck,
    ) -> Self {
        Self {
            link,
            phase,
            gateway: gateway.map(Box::new),
            sessions,
            turns_completed,
            boot_mode,
            peer_check,
            transcriber: ServiceState::Unknown,
            tts: ServiceState::Unknown,
            read_only: false,
            account: None,
            orchestrator: ServiceState::Unknown,
            outages: Vec::new(),
        }
    }
}

/// A gateway found by `Discover`.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct GatewayCandidate {
    /// `http(s)://host:port`, ready to send back in `Login`.
    pub address: String,
    pub name: String,
    pub version: String,
}

impl GatewayCandidate {
    pub fn new(address: String, name: String, version: String) -> Self {
        Self {
            address,
            name,
            version,
        }
    }
}

/// Why signing in did not happen. Each maps to one sentence in the UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum LoginFailure {
    /// The address does not parse.
    BadAddress,
    /// The password would travel in clear text over the home network: use `https://`, a
    /// `.ts.net` name or a tailnet address (option B). Nothing was sent.
    NeedsSecureAddress,
    /// Username or password empty or too long (never sent to the gateway).
    BadCredentialsInput,
    /// Nothing answered at that address.
    Unreachable,
    /// Something answered, but it is not a Fogar gateway.
    NotAGateway,
    /// 401: wrong username or password.
    InvalidCredentials,
    /// 403 `insecure_transport`: the gateway refuses passwords over this path.
    InsecureTransport,
    /// 429: too many attempts; wait and retry.
    TooManyAttempts,
    /// 5xx, an unexpected answer or none after sending.
    GatewayError,
    /// Signed in, but the account could not be stored.
    StorageFailed,
    /// Already signed in: sign out first.
    AlreadySignedIn,
    /// Another sign-in is in progress.
    Busy,
    /// 403 `password_change_required` (v26): right, but someone else set it; sign in again with
    /// `LoginForm::new_password`.
    PasswordChangeRequired,
    /// 403 `password_change_on_device` (v26): right, but it can only be changed where the person is
    /// already signed in.
    PasswordChangeOnDevice,
    /// 422 `password_unchanged` (v26): the new password is the old one.
    PasswordUnchanged,
}

#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum IpcResponse {
    Hello {
        version: u32,
    },
    Status(StatusReport),
    /// The request was understood but refused (e.g. version mismatch).
    Refused {
        reason: &'static str,
    },
    Subscribed,
    /// Pushed WITHOUT a request after `Subscribe`: the latest status.
    Event(StatusReport),
    Discovered(Vec<GatewayCandidate>),
    LoggedIn(Box<GatewayInfo>),
    LoginFailed(LoginFailure),
    /// The account is gone from this machine (always, even when the gateway did not answer).
    /// `gateway_reached` = the gateway answered the logout.
    LoggedOut {
        gateway_reached: bool,
    },
    /// `Reconnect` accepted: the parked link makes one new attempt.
    Reconnecting,
    /// `SubscribeConversation` accepted; one `Conversation` follows, then one per change.
    ConversationSubscribed,
    /// Pushed WITHOUT a request after `SubscribeConversation`: the latest view (watch, no backlog).
    Conversation(ConversationView),
    /// A take is open: the microphone is on.
    CaptureStarted,
    CaptureRefused(CaptureRefusal),
    /// `CaptureEnd` handled (also when no take was open: ending is idempotent). What happens
    /// to the transcript shows in the next `Conversation` (or, for `Deliver`, in `Dictated`).
    CaptureEnded,
    /// `SetCaptureMode` handled (v11).
    CaptureModeSet,
    /// Pushed WITHOUT a request to the take's owner only, while its take records (v11): the
    /// voice level, latest only, at most `CAPTURE_LEVEL_HZ` a second, over that connection only
    /// (never the shared view). Nothing at rest; it stops when the microphone closes.
    CaptureLevel(u8),
    /// Pushed WITHOUT a request to the take's owner only (v11), for a system take (see
    /// `IpcRequest::CaptureStart`): exactly one per take, bound to it (never delivered for a
    /// later take or to another connection; dropped if the owner went away). Ordering (like
    /// issue #26): it comes BEFORE the `Conversation` push whose activity leaves
    /// `Recording`/`Transcribing`. The core cuts the text to `SEND_TEXT_MAX_BYTES` on a char
    /// boundary (`partial` set) before pushing it.
    Dictated(Dictation),
    TextAccepted,
    TextRefused(TextRefusal),
    /// `CancelTurn` handled: `cancel` sent if a turn of the open conversation may run.
    TurnCancelSent,
    /// `CancelTurn` with a conversation open but no link to the gateway: nothing was sent.
    TurnCancelNotReady,
    /// `ListConversations` accepted; one `Conversations` follows, then one per change.
    ListSubscribed,
    /// Pushed WITHOUT a request after `ListConversations`: the latest list (watch, no backlog).
    Conversations(ConversationList),
    /// `OpenConversation` / `NewConversation` handled.
    ConversationOpened,
    /// Answer to `RequestMicPermission` (after the system prompt, if one was shown).
    MicPermission(crate::audio::MicPermission),
    /// `Withdraw` handled: the message goes (its `withdrawn` event removes it from the view) or
    /// it had already started (nothing changes).
    Withdrawn,
    /// Answer to `LoadOlder`. Boxed: it can be large and the enum stays small.
    OlderPage(Box<OlderPage>),
    /// `SetNotifyDevice` accepted by the gateway.
    NotifyDeviceSet,
    /// A v7 action (`Withdraw`, `LoadOlder`, `SetNotifyDevice`, `NewConversation` with an
    /// agent) was not done.
    ActionRefused(ActionRefusal),
    /// `Listen` accepted: `ConversationView::listen` follows it.
    ListenStarted,
    /// `StopListening` handled.
    ListenStopped,
    /// `WatchSystemState` accepted: `on` is what the connection asked.
    SystemStateWatch {
        on: bool,
    },
    /// Pushed WITHOUT a request while this connection watches the state (v9): each read.
    SystemState(SystemStateUpdate),
    /// `WatchActivity` accepted: `on` is what the connection asked.
    ActivityWatch {
        on: bool,
    },
    /// Pushed WITHOUT a request while this connection watches the activity (v24): every running
    /// turn the agent knows, the one that started last at the end (≤ `ACTIVITY_TURNS_MAX`). The
    /// whole set each time, only when it changed, at most four times a second.
    Activity(Vec<RunningTurn>),
    /// `WatchApprovals` accepted; one `Approvals` follows, then one per change.
    ApprovalsSubscribed,
    /// Pushed WITHOUT a request after `WatchApprovals`: the latest view (watch, no backlog).
    Approvals(ApprovalsView),
    /// Answer to `AnswerApproval`.
    ApprovalAnswered(ApprovalOutcome),
    /// Answer to `StepIo`: `None` when the step is no longer kept (another conversation, a turn
    /// that left the view, an older page, or its texts shed to the memory budget).
    StepIo(Option<StepIo>),
    /// Answer to `ListVocabulary` (v12). Boxed: it can be large.
    VocabularyList(Box<VocabularyList>),
    /// Answer to `AddVocabularyTerm` / `AddVocabularyRule`: the row as the gateway keeps it.
    VocabularyAdded(Box<VocabularyEntry>),
    /// `DeleteVocabulary` done (or the row was already gone).
    VocabularyDeleted,
    /// A vocabulary request gave nothing.
    VocabularyRefused(VocabularyFailure),
    /// Pushed WITHOUT a request after `ListConversations` (v15), next to `Conversations`: the
    /// group catalogue in OpenClaw's order (≤ `GROUPS_MAX`), latest only. `None`: this gateway
    /// has no groups (before 5.18) or it is not known yet; the app hides groups.
    ConversationGroups(Option<GroupNames>),
    /// A group request was done (v15).
    GroupDone,
    /// A group request gave nothing (v15).
    GroupRefused(GroupFailure),
    /// The answer to `AskGithubState` (v17).
    GithubState(Option<GithubState>),
    /// `WatchAlerts` accepted; one `Alerts` and one `Automations` follow, then one per change.
    AlertsSubscribed,
    /// Pushed WITHOUT a request after `WatchAlerts` (v20): what nobody has seen yet. `None`: this
    /// gateway has no timers, or it is not known yet; the app hides the whole feature.
    Alerts(Option<Vec<AlertView>>),
    /// Pushed like `Alerts`: the active timers and reminders.
    Automations(Option<Vec<AutomationView>>),
    /// `AlertShown`, `AlertSeen`, `SnoozeAlert`, `CancelAutomation` or `ContinueOrder` done.
    AlertDone,
    /// A piece of the gateway's answer to `GatewayCall` (v24): its status (the same in every
    /// part, also when it is an error) and up to `GATEWAY_PART_MAX_BYTES` of its body, never a
    /// split character. The answer is whole after `last`.
    GatewayPart {
        status: u16,
        text: GatewayText,
        last: bool,
    },
    /// The next `GatewayBody` of the `MessageSend` just asked may come (v27).
    GatewayNext,
    /// `GatewayCall` got no answer. After some parts: they are not one, throw them away.
    GatewayFailed(GatewayFailure),
}

/// IPC protocol version spoken by this build. 2 = S1 (subscribe, discover, pair, unpair);
/// 3 = reconnect; 4 = conversation (S2); 5 = account (login/logout, `GatewayInfo::user`;
/// pair/unpair removed); 6 = the conversations over `/events` (list, open, new; messages and
/// turns as separate entries; `TurnVisible`, `speaking`, `awaiting_visible` and the view's
/// `tts` removed); 7 = writing for real («Enviar ya», «Quitar», the agent of a new
/// conversation, older pages, this Mac as the notification device); 8 = listening to a reply on
/// demand (`Listen`, `StopListening`, `ConversationView::listen`); 9 = the account in the
/// status (`StatusReport::account`), the orchestrator (`StatusReport::orchestrator`,
/// `ServiceState::Reconnecting`) and the home's state for administrators (`WatchSystemState`,
/// `SystemStateWatch`, `SystemState`); 10 = the approvals (`WatchApprovals`, `AnswerApproval`,
/// `ApprovalsSubscribed`, `Approvals`, `ApprovalAnswered`); 11 = dictation from any app (S10:
/// `CaptureStart { mode, then }`, `SetCaptureMode`, `CaptureThen::Deliver`, `CaptureModeSet`,
/// `CaptureLevel`, `Dictated`); 12 = the person's speech vocabulary (`ListVocabulary`,
/// `AddVocabularyTerm`, `AddVocabularyRule`, `DeleteVocabulary` and their answers) and what the
/// gateway learned of it (`ConversationView::learned`); 13 = the turn steps (`TurnView::steps`,
/// `StepIo`); 14 = the core of v11: system takes work and every take's owner is pushed
/// `CaptureLevel` (an older app takes that push for the answer to a request); 15 = the
/// conversation groups (`ConversationSummary::group`, `ConversationGroups`, `CreateGroup`,
/// `MoveToGroup`, `RenameGroup`, `DeleteGroup`, `GroupDone`, `GroupRefused`); 16 = whether the
/// list came (`ConversationList::state`); 17 = a GitHub link's state (`AskGithubState`,
/// `GithubState`); 18 = whether the open conversation's history came
/// (`ConversationView::state`); 19 = why a take's text is incomplete (`Notice::Incomplete` instead
/// of `PhraseLost`, `Dictation::incomplete`); 20 = timers, reminders and their alerts
/// (`WatchAlerts`, `AlertShown`, `ListenAlert`, `AlertSeen`, `SnoozeAlert`, `CancelAutomation`,
/// `AlertsSubscribed`, `Alerts`, `Automations`, `AlertDone`, `ActionRefusal::LimitReached`);
/// 22 = the alerts of scheduled orders (`AlertKind::Order`, `AlertView::outcome` and `sticky`,
/// `ContinueOrder`, `ActionRefusal::NotWaiting`). 21 is taken by another change under way.
/// 23 = the conversation goes whole only when it must and otherwise as what changed
/// (`conversation_patch` on the wire, `fogar_host::ipc_wire::ResponseEncoder`; the port types do
/// not change). 24 = the gateway's operations for the app's own screens (`GatewayCall`,
/// `GatewayPart`, `GatewayFailed`), the person's permissions (`AccountInfo::permissions`), the
/// turns running in every conversation (`WatchActivity`, `ActivityWatch`, `Activity`) and the last
/// times without the gateway (`StatusReport::outages`). 23 and 24 were built apart; 25 = both
/// together (an app that speaks only one of them must not pass the handshake).
/// 26 = changing one's own password (`GatewayOp::MyPassword`) and choosing it when signing in with a
/// temporary one (`LoginForm::new_password`, `LoginFailure::PasswordChange*`, `PasswordUnchanged`),
/// and archiving a conversation (`GatewayOp::ArchivedConversations`, `ConversationArchive`,
/// `ConversationUnarchive`), and deleting one (`ConversationDelete`, `ConversationSummary::deleting`).
/// 27 = files in a conversation: sending them (`GatewayOp::MessageSend`, `GatewayBody` and
/// `GatewayNext`, and
/// `GatewayOp::ConversationCreate` for a new one), `MessageView::attachments`, and their bytes
/// (`GatewayOp::MessageFile`). 28 = the files of a reply (`TurnView::files` and `files_left_out`).
pub const IPC_VERSION: u32 = 28;

/// The most `CaptureLevel` pushes a second (v11): enough for a wave, cheap for the app.
pub const CAPTURE_LEVEL_HZ: u32 = 15;

// ---- timers, reminders and their alerts (IPC v20) ----------------------------------------
//
// Every time is in ms since 1970 on THIS Mac's clock (the core corrects the gateway's), so the app
// compares it with its own `Date`. `Debug` prints sizes, never `text`.

/// Most alerts in the view; the ones that ring here go first, then the latest.
pub const ALERTS_MAX: usize = 64;
/// Most timers and reminders in the view (the gateway's active limit: 100 of the person and 100
/// of the home), soonest first.
pub const AUTOMATIONS_MAX: usize = 200;
/// Longest text the core keeps (UTF-8 bytes): the gateway's 500 characters. At these caps a list
/// may not fit one frame: fogar-host's encoder halves the longest text («…») until it does and
/// only then drops the last item.
pub const ALERT_TEXT_MAX_BYTES: usize = 2000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum AlertKind {
    Timer,
    #[default]
    Reminder,
    /// Something the agent did by itself, or could not (v22). Never in `AutomationView`.
    Order,
}

/// How an order's run ended, or what holds it (v22).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum OrderOutcome {
    Done,
    Failed,
    /// Cut half way: nobody knows whether it was done.
    Unconfirmed,
    /// It needs a permission: offer `ContinueOrder`. Seen or snoozed, that run is given up.
    Waiting,
    /// It can no longer run.
    Paused,
    /// No runs left today.
    Limit,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Weekday {
    Mon,
    Tue,
    Wed,
    Thu,
    Fri,
    Sat,
    Sun,
}

/// A timer or reminder whose time came and nobody has seen. Built by the core; fields are public so
/// it can fill a `default()` value.
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct AlertView {
    pub id: String,
    pub kind: AlertKind,
    /// `None`: a timer with no name.
    pub text: Option<String>,
    pub due_ms: u64,
    /// It is announced more than a minute after its time (this Mac slept, or was offline).
    pub late: bool,
    /// It rings on this Mac: the app brings it forward; else it only waits in the list.
    pub ring: bool,
    /// It no longer rings after this moment. `None`: until it is seen.
    pub ring_until_ms: Option<u64>,
    /// The home's, not the person's.
    pub home: bool,
    /// The conversation it was asked in; an order's, the one with its result.
    pub conversation: Option<String>,
    /// What its voice is doing; `None`: nothing (not asked, or it ended).
    pub voice: Option<ListenState>,
    /// An order's (v22). `None`: not an order, or one that ended in a way this agent does not know.
    pub outcome: Option<OrderOutcome>,
    /// It stays on screen until the person dismisses it (v22).
    pub sticky: bool,
}

impl std::fmt::Debug for AlertView {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AlertView")
            .field("id", &self.id)
            .field("kind", &self.kind)
            .field("text_bytes", &self.text.as_ref().map(String::len))
            .field("due_ms", &self.due_ms)
            .field("late", &self.late)
            .field("ring", &self.ring)
            .field("ring_until_ms", &self.ring_until_ms)
            .field("home", &self.home)
            .field("voice", &self.voice)
            .field("outcome", &self.outcome)
            .field("sticky", &self.sticky)
            .finish_non_exhaustive()
    }
}

/// An active timer or reminder.
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct AutomationView {
    pub id: String,
    pub kind: AlertKind,
    pub text: Option<String>,
    /// When it goes off next.
    pub next_ms: u64,
    /// A timer's whole length.
    pub duration_s: Option<u32>,
    /// The days it repeats, Monday first; empty: once.
    pub days: Vec<Weekday>,
    pub home: bool,
}

impl std::fmt::Debug for AutomationView {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AutomationView")
            .field("id", &self.id)
            .field("kind", &self.kind)
            .field("text_bytes", &self.text.as_ref().map(String::len))
            .field("next_ms", &self.next_ms)
            .field("duration_s", &self.duration_s)
            .field("days", &self.days)
            .field("home", &self.home)
            .finish()
    }
}

// ---- approvals (IPC v10, gateway §20) ---------------------------------------------------
//
// The commands OpenClaw asks to run: user content. `Debug` prints sizes, never `title`,
// `summary` or `by`.

/// Most approvals in the view: the gateway keeps at most 64 pending (fogar-core `queues::APPROVALS`).
pub const APPROVALS_MAX: usize = 64;
/// Longest `ApprovalView::title` the core keeps (UTF-8 bytes): the gateway's 120 characters at 4
/// bytes each, so only a gateway breaking its own limit is cut.
pub const APPROVAL_TITLE_MAX_BYTES: usize = 480;
/// Longest `ApprovalView::summary` the core keeps (UTF-8 bytes): the gateway's 500 characters.
pub const APPROVAL_SUMMARY_MAX_BYTES: usize = 2000;
// Frame budget: `APPROVALS_MAX` items at these caps (~160 KB of text, more once JSON-escaped)
// do NOT fit one `MAX_FRAME_BYTES` frame; 64 ASCII items at the gateway's 120 + 500 characters
// with 64-byte ids do (~57 KB, tested in fogar-host `ipc_wire`). The wire encoder therefore
// guarantees the fit: it drops resolved items first, then halves the longest title or summary,
// appends «…» and sets that item's `ApprovalView::cut`; a pending item goes only when nothing
// else is left to cut. `cut` is the signal, not the «…»: a trailing «…» may also be the
// gateway's own cut (`clean_display`) or genuine text. The app must not offer «Aprobar» for an
// `exec` whose `cut` is true or whose summary ends in «…» (the whole command is in OpenClaw's
// Control UI).

/// `approval_requested.kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum ApprovalKind {
    /// A command on OpenClaw's machine (`summary` is the command).
    Exec,
    Plugin,
    /// A kind this agent does not know.
    #[default]
    Other,
}

/// `approval_requested.risk`. Only an administrator (`ApprovalsView::can_approve_high`) may
/// approve `High`; an unknown risk is `High`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum ApprovalRisk {
    Normal,
    #[default]
    High,
}

/// How an approval was closed (`approval_resolved.decision`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum ApprovalDecision {
    Approved,
    Denied,
    /// OpenClaw's deadline passed (the gateway says so; no timer here).
    Expired,
    /// Settled another way (OpenClaw's Control UI), or a decision this agent does not know.
    Resolved,
}

/// A closed approval, kept briefly so the app can say «Aprobado por …».
#[derive(Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct ApprovalResolution {
    pub decision: ApprovalDecision,
    /// Who answered as the gateway names them: a person, a household device, or `"OpenClaw"`
    /// when approved there; `None` for a deny or expiry in OpenClaw, or the machine.
    pub by: Option<String>,
}

impl ApprovalResolution {
    pub fn new(decision: ApprovalDecision, by: Option<String>) -> Self {
        Self { decision, by }
    }
}

impl std::fmt::Debug for ApprovalResolution {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ApprovalResolution")
            .field("decision", &self.decision)
            .field("by_bytes", &self.by.as_ref().map(String::len))
            .finish()
    }
}

/// One approval. Built by the core; fields are public so it can fill a `default()` value.
/// `title` and `summary` are plain text (render as text, never markup).
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct ApprovalView {
    /// The gateway's id: what `AnswerApproval` names.
    pub id: String,
    pub conversation: String,
    pub kind: ApprovalKind,
    /// ≤ `APPROVAL_TITLE_MAX_BYTES`.
    pub title: String,
    /// ≤ `APPROVAL_SUMMARY_MAX_BYTES`.
    pub summary: String,
    pub risk: ApprovalRisk,
    /// As the gateway sent it (ISO 8601); `None` when it did not.
    pub expires_at: Option<String>,
    /// `None` while pending.
    pub resolved: Option<ApprovalResolution>,
    /// `title` or `summary` is not exactly what the gateway sent: cut or escaped at ingest by
    /// the core (a gateway past its own limits, or hidden characters shown as `<U+XXXX>`), or
    /// cut by fogar-host's wire encoder to fit one frame. Never approve an `exec` shown cut.
    pub cut: bool,
}

impl std::fmt::Debug for ApprovalView {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ApprovalView")
            .field("id", &self.id)
            .field("conversation", &self.conversation)
            .field("kind", &self.kind)
            .field("title_bytes", &self.title.len())
            .field("summary_bytes", &self.summary.len())
            .field("risk", &self.risk)
            .field("expires_at", &self.expires_at)
            .field("resolved", &self.resolved)
            .field("cut", &self.cut)
            .finish()
    }
}

/// The approvals as the app draws them, oldest first, ≤ `APPROVALS_MAX` items.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct ApprovalsView {
    pub items: Vec<ApprovalView>,
    /// The account may approve high-risk ones (`/auth/me`: admin or owner with `home:admin`);
    /// `None` = not known yet.
    pub can_approve_high: Option<bool>,
}

/// What came of an `AnswerApproval`. One sentence each in the app.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum ApprovalOutcome {
    /// Answered in OpenClaw (`200`).
    Done,
    /// Someone else, OpenClaw or the expiry answered first (`409 already_resolved`).
    AlreadyResolved,
    /// It no longer exists or is not visible (`404 approval_not_found`).
    Gone,
    /// This account may not answer it (`403 missing_scope`: a high-risk one needs an
    /// administrator).
    Forbidden,
    /// Not answered, still pending: try again (`503 audit_unavailable` or
    /// `orchestrator_unavailable`).
    Retry,
    /// No link, no answer in time, or the agent could not ask.
    NotReady,
}

/// Why a v7 action was not done. One sentence each in the UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum ActionRefusal {
    /// The agent is not one of `ConversationView::agents` (or the gateway said
    /// `agent_not_permitted` / `agent_not_available`).
    AgentNotAllowed,
    /// No link, nothing open, or the gateway did not answer.
    NotReady,
    /// The agent is busy with other calls: try again.
    Busy,
    /// The account may read but not write conversations (v9: or, for `WatchSystemState`, is
    /// not an administrator).
    MissingScope,
    /// The oldest entry shown has no history id to page from (live-only or `id: null`).
    NoHistoryId,
    /// The person or the home has as many timers and reminders as the gateway allows (v20).
    LimitReached,
    /// The order no longer waits for a permission (v22).
    NotWaiting,
}

/// Where the reply being listened to is (`ConversationView::listen`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum ListenState {
    /// Finding the reply or waiting for its first sound.
    Loading,
    Playing,
    /// The gateway has no such reply (not an agent's reply, or out of its history window).
    Unavailable,
    /// The gateway has no voice now (TTS off or down).
    NoVoice,
    /// Could not be played (no link, no answer, cut before any sound): try again.
    Failed,
}

/// The reply being listened to: its conversation and the ids of its entry there (both when
/// known). Not tied to the open conversation: it keeps playing (and showing here) when the
/// person opens another one, so the app can offer «Parar» from anywhere. `None` in the view =
/// nothing is being listened to (also once it finished playing).
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct ListenView {
    pub conversation: String,
    pub turn_id: Option<String>,
    pub history_id: Option<String>,
    pub state: ListenState,
}

impl ListenView {
    pub fn new(
        conversation: String,
        turn_id: Option<String>,
        history_id: Option<String>,
        state: ListenState,
    ) -> Self {
        Self {
            conversation,
            turn_id,
            history_id,
            state,
        }
    }
}

/// One page of older history of a conversation, oldest first (`ViewEntry::Message` in state
/// `Past` and finished `ViewEntry::Turn`s). The wire layer trims it to fit one frame (the
/// oldest go first, and then `has_more` is set and `next` follows the oldest entry kept).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct OlderPage {
    /// The conversation it belongs to (the app drops a page for another one).
    pub conversation: String,
    pub entries: Vec<ViewEntry>,
    /// There is older history still.
    pub has_more: bool,
    /// The `before` of the page after this one (the history id of its oldest entry); `None`
    /// when there is no more or it is unknown.
    pub next: Option<String>,
}

// ---- conversation (IPC v4, spec S2) ------------------------------------------------------
//
// Everything below carries the user's content. The core answers these requests only for a
// `PeerCheck::SameSigner` peer (like Login), never logs the text, and every type here prints
// sizes, not content, in `Debug`.

/// Largest text a UI may send in one `SendText` (UTF-8 bytes; the core validates).
pub const SEND_TEXT_MAX_BYTES: usize = 8 * 1024;
/// The view keeps at most this many turns (oldest dropped first).
pub const CONVERSATION_MAX_TURNS: usize = 20;
/// ... and at most this much text across them (oldest turns dropped first). The wire codec
/// still guarantees the encoded frame fits `MAX_FRAME_BYTES` whatever the content.
pub const CONVERSATION_MAX_TEXT_BYTES: usize = 48 * 1024;

/// Text the person typed or reviewed. Redacted `Debug`.
#[derive(Clone, PartialEq, Eq)]
pub struct UserText(pub String);

impl std::fmt::Debug for UserText {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "UserText({} B)", self.0.len())
    }
}

/// How the person started a take. For logs and metrics only: the core treats both the same.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum CaptureGesture {
    /// Press and hold; release sends.
    Hold,
    /// Click to start; Stop / Send now / Discard ends it.
    Toggle,
}

/// What happens to the final transcript when the take ends.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum CaptureThen {
    /// Sent with `send`.
    Send,
    /// Goes to the text box (`ConversationView::draft`); never sent on its own.
    Review,
    /// Thrown away.
    Discard,
    /// v11: back to the take's owner only, in `Dictated` (it pastes it where the person was
    /// typing); never to the chat or the draft.
    Deliver,
}

/// How a take ends (v11; spec S10).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum CaptureMode {
    /// The person ends it (`CaptureEnd`): a held key released, or the chat's buttons.
    Hold,
    /// The core ends it after this much silence (`AUTO_SILENCE_MS`), as the person's own end.
    Auto { silence_ms: u16 },
    /// The person ends it with the key again; a silence does not, only the safety cut (5 min).
    HandsFree,
}

/// `CaptureMode::Auto`'s silence, checked at the IPC boundary (outside: refused).
pub const AUTO_SILENCE_MS: std::ops::RangeInclusive<u16> = 1000..=3000;

/// A `Deliver` take's transcript (v11). `Debug` prints sizes only.
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct Dictation {
    /// At most `SEND_TEXT_MAX_BYTES`; empty when nothing was heard or the take failed.
    pub text: String,
    /// The take did not end cleanly (a cut, a failure, a sentence left without its final).
    pub partial: bool,
    /// Words were lost or cut, and why (v19; `partial` too): not to be pasted as if it were whole.
    pub incomplete: Option<IncompleteReason>,
}

impl Dictation {
    pub fn new(text: String, partial: bool) -> Self {
        Self {
            text,
            partial,
            incomplete: None,
        }
    }
}

impl std::fmt::Debug for Dictation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "Dictation({} B, partial: {}, incomplete: {:?})",
            self.text.len(),
            self.partial,
            self.incomplete
        )
    }
}

/// Why a take did not open. One sentence each in the UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum CaptureRefusal {
    /// This connection is not subscribed to the conversation (it must show «Escuchando»).
    NotSubscribed,
    /// The OS permission was never asked: offer `RequestMicPermission`.
    PermissionNotDetermined,
    /// Denied or restricted in System Settings.
    PermissionDenied,
    /// This machine cannot capture (no adapter support or no input device).
    NoMicrophone,
    /// The link to the gateway is not ready.
    NotReady,
    /// The gateway has no live transcriber.
    NoTranscriber,
    /// A take is already open.
    Busy,
}

/// Why a `SendText` was not sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum TextRefusal {
    Empty,
    /// Over `SEND_TEXT_MAX_BYTES`.
    TooLong,
    NotReady,
    /// A take is open: end it first.
    Recording,
    /// The account may read but not write conversations (`conversations:write` missing): the
    /// administrator has to grant it. Never retried on its own.
    MissingScope,
}

/// A gateway service as the agent last heard about it (`ready.live_capabilities` + `status`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum ServiceState {
    #[default]
    Unknown,
    Up,
    Degraded,
    Down,
    /// The gateway is retrying it right now (v9; only the orchestrator shows it).
    Reconnecting,
}

/// What the person is doing, as the core sees it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum UserActivity {
    #[default]
    Idle,
    /// A take is open (microphone on).
    Recording,
    /// The take ended; waiting for the final transcript.
    Transcribing,
    /// Sent; waiting for the gateway's `turn_start`.
    AwaitingReply,
}

/// The last thing worth telling the person about (cleared by their next action).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum Notice {
    /// The gateway lost or cut words of the take (v19): never sent on its own. `has_text`: what
    /// was heard is in `draft`; otherwise nothing is.
    Incomplete {
        reason: IncompleteReason,
        has_text: bool,
    },
    /// The take was cut because nothing was heard; the transcript is in `draft`.
    SilenceCut,
    /// The take hit the safety limit; the transcript is in `draft`.
    SafetyCut,
}

/// Why a take's text may be incomplete (v19; the gateway's `dictation_incomplete`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum IncompleteReason {
    /// A phrase was cut and withheld.
    PhraseLost,
    /// Part of a phrase is missing.
    PhraseTruncated,
    /// A half-said phrase never got its final.
    NoFinal,
    /// The gateway has no speech now: nothing was heard.
    SpeechOff,
    /// Another dictation of this device took over.
    Replaced,
    /// The transcriber failed mid-take.
    SttFailed,
    /// Not said (an older gateway, a failure on the way) or unknown.
    Other,
}

/// Who opened a turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum TurnSource {
    #[default]
    Mine,
    /// Agent-initiated (a reminder): shown as «Fogar te escribió».
    Push,
}

/// Mirrors the gateway's `turn_progress` phases; unknown ones are `Working`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum ProgressKind {
    Preparing,
    Thinking,
    /// `TurnView::tool` names the tool when the gateway gave a name.
    Tool,
    Working,
}

/// How a turn ended (gateway `turn_end.reason`). `Error` comes with `TurnView::error_code`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum TurnOutcome {
    Done,
    Cancelled,
    Interrupted,
    Replaced,
    Timeout,
    Error,
    Closed,
}

/// One turn of the agent (v6: the person's message is its own [`MessageView`]). Built by the
/// core; fields are public so it can fill a `default()` value (the struct is `non_exhaustive`).
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct TurnView {
    /// Empty for a turn from history.
    pub turn_id: String,
    pub source: TurnSource,
    /// The device that started it (a person's turn), as the gateway names it.
    pub by_name: Option<String>,
    /// Started from this device.
    pub by_self: bool,
    /// Fogar's reply so far.
    pub reply: String,
    /// Current progress while no text is arriving; `None` once tokens flow or the turn ended.
    pub progress: Option<ProgressKind>,
    pub tool: Option<String>,
    /// `None` while the turn is open.
    pub outcome: Option<TurnOutcome>,
    /// The gateway's stable code when `outcome` is `Error`.
    pub error_code: Option<String>,
    /// The history id of a turn that came from history (the app matches entries by it).
    pub history_id: Option<String>,
    /// Its steps (v13) in start order, at most `TURN_STEPS_MAX`.
    pub steps: Vec<StepView>,
    /// The files of the reply (v28), at most `ATTACHMENTS_MAX`; with some, `reply` may be empty.
    pub files: Vec<ReplyFileView>,
    /// How many more it has that are not in `files`: at least these (the agent keeps 200 at most).
    pub files_left_out: u32,
}

impl std::fmt::Debug for TurnView {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TurnView")
            .field("turn_id", &self.turn_id)
            .field("source", &self.source)
            .field("by_name_bytes", &self.by_name.as_ref().map(String::len))
            .field("by_self", &self.by_self)
            .field("reply_bytes", &self.reply.len())
            .field("progress", &self.progress)
            .field("outcome", &self.outcome)
            .field("steps", &self.steps)
            .field("files", &self.files)
            .field("files_left_out", &self.files_left_out)
            .finish_non_exhaustive()
    }
}

/// A step's state (gateway `turn_step.state`). A `Running` step of a turn that has an
/// `outcome` never finished (cancelled, error, orchestrator down): shown without a final state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum StepState {
    #[default]
    Running,
    Done,
    Failed,
}

/// Steps kept per turn: the gateway sends at most 200 (fogar-core `queues::TURN_STEPS`).
pub const TURN_STEPS_MAX: usize = 200;
/// Longest `StepView::detail` in the view (UTF-8 bytes, cut at a character with «…»): one short
/// line, like the gateway panel's 80 characters. `StepIo::detail` has it whole.
pub const STEP_DETAIL_VIEW_MAX_BYTES: usize = 96;
/// Longest `StepIo::detail` (the gateway's 200 characters, cut with `StepIo::cut`).
pub const STEP_DETAIL_MAX_BYTES: usize = 512;
/// Longest `StepIo::input` and `StepIo::output` (decision D2 of the spec: about 2 KB each).
pub const STEP_IO_MAX_BYTES: usize = 2048;

/// One step (tool call) of a turn as the view shows it (v13), folded at its place in the reply:
/// the header only. Its input and output are asked for with `IpcRequest::StepIo`. `Debug` prints
/// sizes.
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct StepView {
    /// The gateway's number within the turn (from 1); in history its position (from 1).
    pub step: u32,
    /// The tool (an identifier); `None`: «Usando una herramienta».
    pub name: Option<String>,
    pub state: StepState,
    /// How long it took (only live, once finished; history has no durations).
    pub ms: Option<u32>,
    /// What the call did in one line (the command, the query, the path…), at most
    /// `STEP_DETAIL_VIEW_MAX_BYTES`; hidden characters written out as `<U+XXXX>`.
    pub detail: Option<String>,
    /// Where it happened: the reply's length before it in UTF-16 units (Swift `utf16.count`).
    /// May be past the end of a reply the view cut: clamp it.
    pub at: u32,
    /// The agent keeps its input or output: `StepIo` can answer.
    pub io: bool,
}

impl std::fmt::Debug for StepView {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StepView")
            .field("step", &self.step)
            .field("name", &self.name)
            .field("state", &self.state)
            .field("ms", &self.ms)
            .field("detail_bytes", &self.detail.as_ref().map(String::len))
            .field("at", &self.at)
            .field("io", &self.io)
            .finish()
    }
}

/// Most turns in `IpcResponse::Activity` (one per conversation).
pub const ACTIVITY_TURNS_MAX: usize = 50;
/// Most steps of each. At these caps they may not fit one frame: fogar-host's encoder leaves out
/// the oldest steps of the turn that has most (counted in `RunningTurn::steps_left_out`) and only
/// then the oldest turn.
pub const ACTIVITY_STEPS_MAX: usize = 32;

/// A turn running now in a conversation, open or not (v24). Never its reply, nor a step's input
/// or output. `Debug` prints sizes (`StepView`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct RunningTurn {
    pub conversation: String,
    pub turn_id: String,
    /// When the agent saw it start, in ms since 1970 on this Mac's clock; `None`: it was already
    /// running when the agent learned of it.
    pub since_ms: Option<u64>,
    /// `None`: nothing said yet, or the reply's text is arriving.
    pub progress: Option<ProgressKind>,
    pub tool: Option<String>,
    /// In start order; `at` is 0 and `io` false (they belong to the open conversation's view).
    pub steps: Vec<StepView>,
    /// Older steps known but not in `steps`.
    pub steps_left_out: u32,
}

/// The texts of one step (answer to `IpcRequest::StepIo`): the command and what it printed, as
/// plain text (never markup). Control, bidi and invisible characters but `\n` and `\t` are
/// written out as `<U+XXXX>`. `Debug` prints sizes.
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct StepIo {
    pub turn: String,
    pub step: u32,
    pub detail: Option<String>,
    pub input: Option<String>,
    pub output: Option<String>,
    /// A text was cut to its bound or had hidden characters written out: it is not the whole
    /// original.
    pub cut: bool,
}

impl std::fmt::Debug for StepIo {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StepIo")
            .field("turn", &self.turn)
            .field("step", &self.step)
            .field("detail_bytes", &self.detail.as_ref().map(String::len))
            .field("input_bytes", &self.input.as_ref().map(String::len))
            .field("output_bytes", &self.output.as_ref().map(String::len))
            .field("cut", &self.cut)
            .finish()
    }
}

/// Where a person's message is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub enum MessageState {
    /// Waiting behind a running turn.
    Pending,
    /// Reached the agent.
    #[default]
    Delivered,
    /// From history.
    Past,
    /// Our send failed (`MessageView::error_code` says why). Code `unknown`: no answer in
    /// time, it may have reached the gateway; any other code: it did not.
    Failed,
}

/// Attachments a message (the gateway takes 4) or a reply shows, and the longest name or type
/// (UTF-8 bytes).
pub const ATTACHMENTS_MAX: usize = 8;
pub const ATTACHMENT_NAME_MAX_BYTES: usize = 200;

/// A file or a picture of a message (v27). `Debug` hides its name.
#[derive(Clone, PartialEq, Eq, Default)]
pub struct AttachmentView {
    /// Its place in the message, to ask for its bytes (`GatewayOp::MessageFile`).
    pub index: u32,
    pub name: String,
    pub mime: String,
    /// Bytes; 0: not known.
    pub size: u32,
    pub width: Option<u32>,
    pub height: Option<u32>,
}

impl std::fmt::Debug for AttachmentView {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "AttachmentView({}, {} B)", self.index, self.size)
    }
}

/// A file of a reply (v28). `Debug` hides its name.
#[derive(Clone, PartialEq, Eq, Default)]
pub struct ReplyFileView {
    /// The history message it is in: with `index`, what its bytes are asked with
    /// (`GatewayOp::MessageFile`). A turn may leave files in several messages. `None`: not known.
    pub message_id: Option<String>,
    /// Its place in that message. `None`: there is nothing to ask for, and `error` says why.
    pub index: Option<u32>,
    pub name: String,
    pub mime: String,
    /// Bytes; 0: not known.
    pub size: u32,
    pub width: Option<u32>,
    pub height: Option<u32>,
    /// Why its bytes cannot be had: the gateway's stable code, an open list (one not known reads
    /// as `attachment_not_delivered`). `attachment_pending`: it is on its way.
    pub error: Option<String>,
}

impl std::fmt::Debug for ReplyFileView {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ReplyFileView")
            .field("message_id", &self.message_id)
            .field("index", &self.index)
            .field("size", &self.size)
            .field("error", &self.error)
            .finish_non_exhaustive()
    }
}

/// A person's message (this device's or another's).
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct MessageView {
    /// The gateway's id of a live message; empty for history and failures.
    pub id: String,
    pub text: String,
    /// Sent from this device.
    pub mine: bool,
    /// The sending device's name when another device sent it.
    pub from_name: Option<String>,
    pub state: MessageState,
    pub error_code: Option<String>,
    /// The history id of a message that came from history (the app matches entries by it).
    pub history_id: Option<String>,
    /// At most `ATTACHMENTS_MAX`; with some, `text` may be empty.
    pub attachments: Vec<AttachmentView>,
}

impl std::fmt::Debug for MessageView {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("MessageView")
            .field("id", &self.id)
            .field("text_bytes", &self.text.len())
            .field("mine", &self.mine)
            .field("from_name_bytes", &self.from_name.as_ref().map(String::len))
            .field("state", &self.state)
            .field("error_code", &self.error_code)
            .field("attachments", &self.attachments)
            .finish()
    }
}

/// One line of the conversation, oldest first.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum ViewEntry {
    Message(MessageView),
    Turn(TurnView),
}

/// Whether [`ConversationList`] is what the gateway has: no conversations and no answer are not
/// the same (v16).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ListState {
    /// It has not come yet (also while there is no link to ask through).
    #[default]
    Loading,
    /// The last one asked for did not come (failed, refused, too large, unreadable). What it shows,
    /// if anything, was started from here meanwhile.
    Failed,
    /// It came (it stays so if a later refresh fails and it has conversations).
    Ready,
}

/// The conversation list, newest first.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct ConversationList {
    pub conversations: Vec<ConversationSummary>,
    pub state: ListState,
}

/// One conversation of the list. `Debug` hides the title (derived from user text) and the device's
/// name (a person chose it).
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct ConversationSummary {
    pub id: String,
    pub title: Option<String>,
    /// Private to one person, else the home's.
    pub private: bool,
    /// As the gateway gave it (ISO 8601); `None` when it never had a turn.
    pub last_turn_at: Option<String>,
    /// A turn runs in it now (any device): «en marcha».
    pub running: bool,
    /// Its group (v15), exactly as the gateway names it; `None` = none, or a name the agent does
    /// not show (see `GROUP_NAME_MAX_BYTES`).
    pub group: Option<String>,
    /// The agent that answers in it (v24), named as in `ConversationView::agents`.
    pub agent: Option<String>,
    /// The name of the device it was started from (v24).
    pub device: Option<String>,
    /// Being deleted (v26): it takes no message.
    pub deleting: bool,
}

impl std::fmt::Debug for ConversationSummary {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ConversationSummary")
            .field("id", &self.id)
            .field("title_bytes", &self.title.as_ref().map(String::len))
            .field("private", &self.private)
            .field("running", &self.running)
            .field("grouped", &self.group.is_some())
            .finish_non_exhaustive()
    }
}

/// The conversation as the UI draws it: a bounded snapshot pushed latest-only (Decision 3 of
/// spec S2). The UI keeps nothing of its own.
#[derive(Clone, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct ConversationView {
    /// The open conversation; `None` = nothing open (the next text starts one).
    pub id: Option<String>,
    pub activity: UserActivity,
    /// The live `transcription_partial` while recording.
    pub live: String,
    /// The transcript waiting for review in the text box.
    pub draft: Option<String>,
    /// Oldest first, bounded by `CONVERSATION_MAX_TURNS` exchanges and
    /// `CONVERSATION_MAX_TEXT_BYTES` of text.
    pub entries: Vec<ViewEntry>,
    /// Whether the history of `id` came (v18). `Loading` and `Failed` (tried again by itself) may
    /// carry the entries last seen; `Ready` with none = an empty conversation, or nothing open.
    pub state: ListState,
    pub mic: crate::audio::MicPermission,
    pub transcriber: ServiceState,
    pub notice: Option<Notice>,
    /// The account lacks `conversations:write`: it can read, not send.
    pub read_only: bool,
    /// The agents a new conversation may use (`GET /conversations/agents`); empty = unknown.
    pub agents: Vec<String>,
    /// The one used when none is chosen; `None` = unknown, or the gateway's default is not
    /// allowed for this device (one must be chosen).
    pub default_agent: Option<String>,
    /// This Mac is (`Some(true)`) or is not the person's notification device; `None` = unknown
    /// (not signed in, offline, `/auth/me` not read yet).
    pub notify_device: Option<bool>,
    /// The open conversation has older history to load (`LoadOlder`).
    pub has_older: bool,
    /// The history id of the oldest history entry in `entries` (opaque to the app): where
    /// paging starts. `None` = none has one (`LoadOlder` is refused `NoHistoryId`).
    pub older_from: Option<String>,
    /// The reply being listened to (v8), in any conversation (not only `id`); `None` = none.
    pub listen: Option<ListenView>,
    /// What the gateway last learned of the person's vocabulary (v12); `None` = nothing yet.
    pub learned: Option<Box<LearnedView>>,
}

impl std::fmt::Debug for ConversationView {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ConversationView")
            .field("id", &self.id)
            .field("activity", &self.activity)
            .field("live_bytes", &self.live.len())
            .field("draft_bytes", &self.draft.as_ref().map(String::len))
            .field("entries", &self.entries)
            .field("state", &self.state)
            .field("mic", &self.mic)
            .field("transcriber", &self.transcriber)
            .field("notice", &self.notice)
            .field("read_only", &self.read_only)
            .field("agents", &self.agents.len())
            .field("notify_device", &self.notify_device)
            .field("has_older", &self.has_older)
            .field("older_from", &self.older_from)
            .field("listen", &self.listen)
            .field("learned", &self.learned)
            .finish_non_exhaustive()
    }
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum IpcError {
    #[error("not supported by this adapter: {0}")]
    Unsupported(&'static str),
    #[error("frame too large: {len} > {max}")]
    TooLarge { len: usize, max: usize },
    #[error("malformed frame")]
    Malformed,
    #[error("ipc transport failure")]
    Transport(#[source] Box<dyn std::error::Error + Send + Sync>),
}

pub trait IpcConn: Send + 'static {
    /// Next request; `Ok(None)` = the peer closed. **Cancel-safe.**
    fn recv(&mut self) -> impl Future<Output = Result<Option<IpcRequest>, IpcError>> + Send;
    /// Sends one response. Not a select branch; the core wraps it in a deadline. May be called
    /// without a preceding request (pushed `Event`s after `Subscribe`), and between a `recv`
    /// that was cancelled mid-frame and the next one: the partial request is kept and completed
    /// by the next `recv` (contract clause `recv_is_cancel_safe_around_pushes`). After an `Err`,
    /// or a send dropped before it finished (the deadline), the connection must not be used
    /// again: the peer may have missed a frame, and v23 conversation patches assume none is lost.
    fn send(&mut self, resp: IpcResponse) -> impl Future<Output = Result<(), IpcError>> + Send;
}

pub trait IpcServer: Send + Sync + 'static {
    type Conn: IpcConn;
    fn capabilities(&self) -> IpcCaps;
    /// Next authenticated connection. **Cancel-safe.**
    fn accept(&self) -> impl Future<Output = Result<(PeerIdentity, Self::Conn), IpcError>> + Send;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn password_parse_bounds_and_redacts() {
        assert!(Password::parse("").is_none());
        assert!(Password::parse(&"a".repeat(PASSWORD_MAX_BYTES + 1)).is_none());
        // Bytes, not characters: 513 two-byte chars are over the cap.
        assert!(Password::parse(&"ñ".repeat(513)).is_none());
        for ok in [
            " ",
            " espacios \"y\" \\ ",
            "x",
            &"a".repeat(PASSWORD_MAX_BYTES),
        ] {
            let p = Password::parse(ok).unwrap_or_else(|| panic!("{ok:?}"));
            assert_eq!(p.expose(), ok, "never trimmed or altered");
        }
        let p = Password::parse("hunter2-secreta").unwrap();
        assert_eq!(format!("{p:?}"), "Password(<redacted>)");
        let r = IpcRequest::Login(Box::new(LoginForm {
            address: "https://casa".into(),
            username: "sito".into(),
            password: Some(p.clone()),
            new_password: Some(p),
        }));
        assert!(!format!("{r:?}").contains("hunter2"));
    }
}
