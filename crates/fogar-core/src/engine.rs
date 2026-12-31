//! The engine task: IPC commands (typed text, cancel, takes) and `/events` events -> the
//! conversation store ([`Chat`]) and the view; REST calls to the gateway; capture and playback
//! gates. Single task, single owner of all conversation state (no locks). Every await is either
//! a cancel-safe `select!` branch or bounded by a deadline.
//!
//! S4 PR 4a (Task 4), the chat over HTTP:
//! - REST calls run in one owned `JoinSet` (`queues`: writes ≤ `REST_IN_FLIGHT`, reads one per
//!   kind), each under `Config::http_timeout`, bodies capped by the port; results come back
//!   through a `select!` branch and are dropped when stale (account epoch, open sequence).
//!   Nothing is called before the first `ready` (`Inbound::Up`).
//! - A fresh link (`Up` not resumed: first connect or account change) fetches `/auth/me` (the
//!   write scope), the list and the open conversation; `resync` fetches the list, the open
//!   conversation and, one by one, the state of each that had a turn running (IPC v24). A resumed
//!   link and the 25 s rotation fetch nothing (the gateway replays).
//! - `SendText`: with a conversation open `POST …/messages`; with none `POST /conversations
//!   {message}` and the new one opens. Answered once the call is admitted (`TextAccepted` =
//!   "accepted by the agent"); my text then appears from its `message` event (no local echo); a
//!   failed post shows as a failed message. `CancelTurn`: `POST …/cancel` of the open one, with
//!   `{"turn_id"}` of its running turn when one is known (5.1: only that turn stops).
//! - `403 missing_scope` on a write (or `/auth/me` without `conversations:write`) is
//!   remembered: later texts are refused `MissingScope` without a call; the view says
//!   `read_only`.
//! - S4 PR 5b, dictation: each take opens one `/speech/dictation` (`dictation.rs`, a task in the
//!   engine's own `JoinSet`, one at a time: a start while one is open is refused `Busy`). The
//!   take's chunks stream to it; its partials show live and feed the silence cut; when the take
//!   ends with `Send` its finals go out through the same path as a typed text (falling back to
//!   the text box if that path refuses), with `Review` to the text box, with `Discard` nowhere.
//!   An automatic cut, the gateway ending the take first, words lost or cut (the gateway's
//!   `dictation_incomplete`, or a 4901, a 1011… without it) or any failure never sends, and lost
//!   words are always explained (`Notice::Incomplete`, `Dictation::incomplete`). A 4901 because
//!   there is no speech, before anything was heard, shows the transcriber down for
//!   `stt_cooldown`. Nothing plays: no path feeds the playback gate.
//!
//! - S4 PR 6, «Escuchar»: a `Listen` of a finished reply runs one `/speech` task (`listen.rs`,
//!   its own `JoinSet`, one at a time: a new one replaces the old). Pressing Listen IS the
//!   confirmation that the reply is on screen, so the gate gets it as a visible turn at once.
//!   Its audio is read at the speaker's pace (`queues`). Asked for, it plays to the end (Sito
//!   2026-12-01): only `StopListening`, an accepted take, a new `Listen`, a sign-out (or revoked
//!   credential), a fresh link of another account, the asking connection leaving and the agent
//!   stopping end it. Opening another conversation, `CancelTurn`, the link down or a fresh link
//!   of the same account do not. The view's top-level
//!   `listen` (naming its conversation) follows it whatever conversation is open.
//!
//! - IPC v9, the account and the home's state: each `/auth/me` answer says who is signed in
//!   (published in [`EngineStatus`] for the status report) and whether the account is an
//!   administrator (role `owner`/`admin` AND `home:admin` among the effective scopes). While at
//!   least one connection watches (`Command::WatchSystemState`, only who may: `sees_state`), the
//!   engine reads `GET /system/state` one call at a time, the next one `SYSTEM_STATE_EVERY` after the
//!   previous ended, and publishes each read (and OpenClaw's state from it) on its own watch.
//!   The `/events` stream carries no service `status` (only `/ws/stream` does), so outside these
//!   reads the orchestrator is `Unknown`.
//!
//! - IPC v12, the person's vocabulary (gateway G1/G2): the `dictation_id` of a take's finals waits
//!   in memory with its text (a `Review` draft, or a `Send` that could not start) and goes in the
//!   `POST …/messages` that posts it, once; a new take, a sign-out, another account or 10 minutes
//!   drop it, and `POST /conversations` never carries it. `vocabulary_learned` events (not a
//!   conversation's: the store never sees them) reach the app in `ConversationView::learned`;
//!   `ListVocabulary`/`Add…`/`DeleteVocabulary` are one REST call each (`vocabulary.rs`), answered
//!   when the gateway did. Counters only: no text and no id is ever printed or stored.
//!
//! - IPC v20, timers, reminders and their alerts (`alerts.rs`): both lists are read on every fresh
//!   link and `resync` and when an event says they changed (never by polling; a read that failed is
//!   asked again until it comes). An alert's voice is a listen like any other (one slot, one output
//!   point), started by `AlertShown` (the app has it on screen: only if it rings now and nothing
//!   else sounds or records, once) or by `ListenAlert` (the person asked). It stops when the alert
//!   is dealt with anywhere.
//!
//! - An alert that rings while no connection watches the alerts opens the app in the background
//!   (`AppOpener`), once per alert, after `OPEN_APP_GRACE` without any (an app that restarts).
//!
//! S2 Decision 1: the microphone is never opened at start. The engine does not hold the
//! microphone at all: it owns the consent gate (`capture.rs`), the single point that can open a
//! take, and only on a `Command::CaptureStart` carrying the person's `UserAct`. Gateway events
//! can end a take (a dropped link) but never start one.
//!
//! S2 3c: the engine does not hold the speaker either. Output goes through the playback gate
//! (`playback.rs`), the single output point.

use crate::{
    account::SignedIn,
    alerts::{self, Alerts},
    approvals::{self, Added, Change, Tray},
    capture::{CaptureGate, Cut, Dictated, GateEvent, Outlet, Owner, Readiness, Reply, Start},
    config::Config,
    conversation::{self, Chat, Effect, HISTORY_LIMIT},
    dictation::{self, Ending, Finish, Outcome},
    groups,
    link::{Api, HttpClass, Inbound, classify_http},
    links, listen,
    playback::PlaybackGate,
    queues,
    stats::Stats,
    time::{deadline, sleep_until_opt},
    vocabulary,
};
use fogar_ports::{
    app_opener::AppOpener,
    audio::MicPermission,
    clock::{Clock, Mono},
    gateway::GatewayLink,
    gateway_http::{GatewayHttp, HttpCall, HttpError, HttpReply, PathId},
    ipc::{
        AccountInfo, ActionRefusal, AlertView, ApprovalDecision, ApprovalOutcome, ApprovalsView,
        AutomationView, CaptureMode, CaptureRefusal, CaptureThen, ConversationList,
        ConversationView, IncompleteReason, ListenState, ListenView, Notice, OlderPage,
        RunningTurn, SYSTEM_STATE_EVERY, SYSTEM_STATE_TOO_LARGE_EVERY, ServiceState,
        SystemStateError, SystemStateUpdate, TextRefusal, UserActivity,
    },
};
use fogar_proto::{
    account::{ApiError, Me, Scope, UpdateMe},
    approvals::{AnswerApproval, ApprovalAnswered, decode_approvals},
    automations::Snooze,
    close::CLOSE_SPEECH_UNAVAILABLE,
    conversations::{
        Agents, CancelTurn, Conversation, ConversationState, CreateConversation, History,
        OpenedMessages, PostMessage,
    },
    encode_upload_f32le,
    events::Event,
};
use secrecy::{ExposeSecret, zeroize::Zeroizing};
use std::{borrow::Cow, collections::VecDeque, convert::Infallible, sync::Arc, time::Duration};
use tokio::{
    sync::{mpsc, oneshot, watch},
    task::{AbortHandle, JoinSet},
};
use tokio_util::sync::CancellationToken;

/// The app is told of a change of the running turns at most this often (IPC v24).
const ACTIVITY_EVERY: Duration = Duration::from_millis(250);
/// A running turn whose state got no answer after a resync is asked again this much later.
const CHECK_RETRY_AFTER: Duration = Duration::from_secs(15);
/// Each time twice as late, at most this.
const CHECK_RETRY_MAX: Duration = Duration::from_secs(300);
/// An unknown conversation in an event: the list is fetched once this much later (several
/// events of a new conversation make one call).
const LIST_DEBOUNCE: Duration = Duration::from_secs(1);
/// ... and never more often than this for unknown conversations.
const UNKNOWN_REFRESH_EVERY: Duration = Duration::from_secs(30);
/// A failed open step is tried again after this (the conversation stays on screen as it was).
const REOPEN_AFTER: Duration = Duration::from_secs(5);
/// ... but one whose state did not fit the read cap (#71: a running turn with long tool steps)
/// is read again only after this: the same body would be cut again until the turn ends.
/// shortcut: spaced retry, not on the turn's `turn_end`; upgrade if opening mid-turn matters.
const REOPEN_TOO_LARGE_AFTER: Duration = Duration::from_secs(60);
/// The files of a reply that are on their way: the history is read again this much later (the
/// gateway waits 10 s for one before it says that it did not come)...
const FILES_AFTER: Duration = Duration::from_secs(12);
/// ... and at most this many times, then they say that they did not come.
const FILES_TRIES: u8 = 5;
/// Reads for files without one that settled them all: new turns with files on their way renew the
/// tries, never this. The person opening the conversation does.
const FILES_READS: u8 = 50;
/// A fresh link's failed `/auth/me` or agents list is asked once more after this.
const FETCH_RETRY_AFTER: Duration = Duration::from_secs(5);
/// How long a take's `dictation_id` is worth sending back: the gateway forgets a pending
/// dictation after 10 minutes (`pending_dictations.py`), so a later send would pair nothing.
/// The window runs on the monotonic clock, which may stop while the Mac sleeps: after a sleep an
/// id can outlive the gateway's 10 minutes, and then the gateway finds nothing to pair.
const DICTATION_ID_TTL: Duration = Duration::from_secs(10 * 60);
/// «Posponer 10 minutos».
const SNOOZE_S: u32 = 10 * 60;
/// The app is opened for an alert only after this long with no app watching: the agent just
/// started, or the app restarts, updates or is still opening.
const OPEN_APP_GRACE: Duration = Duration::from_secs(10);
/// ... and at most `OPEN_APP_MAX` times in any `OPEN_APP_WINDOW`, whatever the gateway sends: it
/// must not be able to keep open an app the person closes. The window does not count the time the
/// Mac sleeps, so with a sleep in it it only gets longer.
const OPEN_APP_MAX: usize = 3;
const OPEN_APP_WINDOW: Duration = Duration::from_secs(30 * 60);
/// The system takes this long at most to take the request.
const OPEN_APP_TIMEOUT: Duration = Duration::from_secs(10);
/// How long a `vocabulary_learned` stays in the view (the app shows it when it arrives; one that
/// connects later within this still sees it, an old one never comes back).
const LEARNED_SHOWN_FOR: Duration = Duration::from_secs(30);

/// What the status report shows from the engine (IPC v9).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub(crate) struct EngineStatus {
    /// From the last `/auth/me`; `None` before it and after a sign-out.
    pub(crate) account: Option<AccountInfo>,
    /// From the last `/system/state` read; `Unknown` while nobody watches it.
    pub(crate) orchestrator: ServiceState,
}

/// The last `/system/state` read, numbered so a watcher pushes each one once.
pub(crate) type SystemStateFeed = (u64, Option<SystemStateUpdate>);

/// The gateway's `ConnectionState` of OpenClaw (`services.orchestrator.state` of
/// `/system/state`, gateway `services/reconnection.py`): CONNECTED, RECONNECTING, DEGRADED.
fn orchestrator_state(state: &serde_json::Value) -> ServiceState {
    match state
        .pointer("/services/orchestrator/state")
        .and_then(serde_json::Value::as_str)
    {
        Some("CONNECTED") => ServiceState::Up,
        Some("RECONNECTING") => ServiceState::Reconnecting,
        Some("DEGRADED") => ServiceState::Down,
        _ => ServiceState::Unknown,
    }
}

/// A `/system/state` body: the JSON object as text, and OpenClaw's state in it. `None` for
/// anything that is not one JSON object.
fn system_state(body: &[u8]) -> Option<(String, ServiceState)> {
    let v: serde_json::Value = serde_json::from_slice(body).ok()?;
    if !v.is_object() {
        return None;
    }
    let text = std::str::from_utf8(body).ok()?.trim().to_owned();
    Some((text, orchestrator_state(&v)))
}

/// The gateway decides (5.4): `manage` among `levels` (anything else in the list grants
/// nothing). A gateway before 5.4 sends no `levels`: then owner/admin with `home:admin` granted
/// to this device, its rule then.
fn is_admin(me: &Me) -> bool {
    match &me.levels {
        Some(levels) => levels.iter().any(|l| l == "manage"),
        None => {
            matches!(me.user.role.as_str(), "owner" | "admin")
                && me.scopes.contains(&Scope::HomeAdmin)
        }
    }
}

/// Whether the person may read `/system/state`: the gateway's permissions that open it. One
/// without permissions (before its own roles): an administrator.
fn sees_state(me: &Me) -> bool {
    match &me.permissions {
        Some(held) => held.iter().any(|p| p == "status" || p == "settings"),
        None => is_admin(me),
    }
}

/// The status block of `me`, each field bounded like an id (gateway text).
fn account_info(me: &Me) -> AccountInfo {
    let b = |s: &str| conversation::bounded(s).to_owned();
    let home = me.home.as_ref().map(|h| b(&h.name)).unwrap_or_default();
    AccountInfo::new(
        b(&me.user.display_name),
        b(&me.user.username),
        b(&me.user.role),
        home,
    )
    .with_admin(is_admin(me))
    .with_permissions(permissions(me))
}

/// Most permissions kept (the gateway has 14).
const PERMISSIONS_MAX: usize = 64;

/// The person's permissions; an odd or overlong one is left out, never cut into another.
fn permissions(me: &Me) -> Vec<String> {
    me.permissions
        .iter()
        .flatten()
        .filter_map(serde_json::Value::as_str)
        .filter(|p| (1..=64).contains(&p.len()))
        .take(PERMISSIONS_MAX)
        .map(str::to_owned)
        .collect()
}

/// IPC -> engine (`queues::ENGINE_COMMANDS`). Each carries the reply channel; the IPC side waits
/// for it under `write_timeout` and drops it on expiry, and the engine then skips the command
/// (`is_closed`) instead of acting on a request the UI was told failed.
pub(crate) enum Command {
    /// The text, and `interrupt` («Enviar ya»: the running turn ends `interrupted`).
    SendText(String, bool, oneshot::Sender<Result<(), TextRefusal>>),
    /// «Quitar» a pending message of the open conversation; answered after the gateway did.
    Withdraw(String, oneshot::Sender<Result<(), ActionRefusal>>),
    /// `true`: handled (sent, or nothing to stop); `false`: a conversation is open but there is
    /// no link, so nothing could be asked to stop.
    Cancel(oneshot::Sender<bool>),
    /// Show this conversation (state + history, then live).
    Open(String, oneshot::Sender<()>),
    /// Nothing open: the next text starts a new conversation, with this agent (one of the
    /// view's `agents`; `None`: the gateway's default).
    New(Option<String>, oneshot::Sender<Result<(), ActionRefusal>>),
    /// The page of history before `before` (`None`: the view's `older_from`); answered after
    /// the call.
    LoadOlder(Option<String>, OlderReply),
    /// Make this Mac the person's notification device (or clear it); answered after the call.
    SetNotify(bool, oneshot::Sender<Result<(), ActionRefusal>>),
    /// The relay's own `PATCH /auth/me` went well: what the gateway answered, and the account it
    /// was asked with (seen: any later change of it discards this).
    MeUpdated(Box<Me>, watch::Receiver<SignedIn>, oneshot::Sender<()>),
    /// The relay asked to delete a conversation, or to create one: done, refused or unknown, the
    /// list says how it is (the gateway has no event for a deletion that starts or fails).
    ReadList(oneshot::Sender<()>),
    /// The relay sent a message with files. If its text was dictated, the `dictation_id` that
    /// waits is not of the next one.
    FilesSent(oneshot::Sender<()>),
    /// The person pressed the microphone button (only `ipc.rs` can build the `Start`). `owner`
    /// closes when the connection that asked goes away.
    CaptureStart {
        start: Start,
        owner: Owner,
        outlet: Outlet,
        reply: Reply,
    },
    /// The open take's gesture became known; `false`: no take is open.
    SetCaptureMode(CaptureMode, oneshot::Sender<bool>),
    CaptureEnd(CaptureThen, oneshot::Sender<()>),
    RequestMicPermission(oneshot::Sender<MicPermission>),
    /// «Escuchar» a finished reply of the open conversation. `owner` closes when the connection
    /// that asked goes away (the sound stops).
    Listen {
        conversation: String,
        turn_id: Option<String>,
        history_id: Option<String>,
        owner: oneshot::Receiver<Infallible>,
        reply: oneshot::Sender<Result<(), ActionRefusal>>,
    },
    StopListening(oneshot::Sender<()>),
    /// A connection watches the home's state until `owner` closes (only who may: `sees_state`).
    WatchSystemState {
        owner: oneshot::Receiver<Infallible>,
        reply: oneshot::Sender<Result<(), ActionRefusal>>,
    },
    /// Approve or deny one approval of the tray; answered after the gateway did.
    AnswerApproval {
        id: String,
        approve: bool,
        reply: oneshot::Sender<ApprovalOutcome>,
    },
    /// The app shows this alert: its voice starts if it may. Answers whether it did.
    AlertShown {
        id: String,
        owner: oneshot::Receiver<Infallible>,
        reply: oneshot::Sender<bool>,
    },
    /// «Escuchar» an alert, like `Listen`.
    ListenAlert {
        id: String,
        owner: oneshot::Receiver<Infallible>,
        reply: oneshot::Sender<Result<(), ActionRefusal>>,
    },
    /// Seen, snooze or cancel; answered after the gateway did.
    Alert(
        AlertAction,
        String,
        oneshot::Sender<Result<(), ActionRefusal>>,
    ),
    /// The person's vocabulary (list, add, delete); answered after the gateway did.
    Vocabulary(vocabulary::Request, oneshot::Sender<vocabulary::Answer>),
    /// A conversation group request (create, move, rename, delete); answered after the gateway
    /// did.
    Groups(groups::Request, oneshot::Sender<groups::Answer>),
    /// A GitHub link's state (v17); answered after the gateway did, `None` when it has none.
    GithubState(
        fogar_ports::gateway_http::GithubRef,
        oneshot::Sender<Option<fogar_ports::ipc::GithubState>>,
    ),
}

/// What the person does with an alert, or with a timer or reminder (`Cancel`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AlertAction {
    Seen,
    Snooze,
    Cancel,
    /// An order that waits for a permission goes on, by its alert.
    Continue,
}

/// Redacting `Debug`: the text is the user's.
impl std::fmt::Debug for Command {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Command::SendText(t, now, _) => {
                write!(f, "SendText(<redacted {} bytes>, now: {now})", t.len())
            }
            Command::Withdraw(id, _) => write!(f, "Withdraw({})", conversation::bounded(id)),
            Command::Cancel(_) => f.write_str("Cancel"),
            Command::Open(id, _) => write!(f, "Open({id})"),
            Command::New(agent, _) => {
                let agent = agent.as_deref().map(conversation::bounded);
                write!(f, "New({agent:?})")
            }
            Command::LoadOlder(before, _) => {
                let before = before.as_deref().map(conversation::bounded);
                write!(f, "LoadOlder({before:?})")
            }
            Command::SetNotify(on, _) => write!(f, "SetNotify({on})"),
            Command::MeUpdated(..) => f.write_str("MeUpdated"),
            Command::ReadList(_) => f.write_str("ReadList"),
            Command::FilesSent(_) => f.write_str("FilesSent"),
            Command::CaptureStart { start, .. } => write!(f, "CaptureStart({start:?})"),
            Command::SetCaptureMode(mode, _) => write!(f, "SetCaptureMode({mode:?})"),
            Command::CaptureEnd(then, _) => write!(f, "CaptureEnd({then:?})"),
            Command::RequestMicPermission(_) => f.write_str("RequestMicPermission"),
            Command::Listen {
                turn_id,
                history_id,
                ..
            } => {
                let t = turn_id.as_deref().map(conversation::bounded);
                let h = history_id.as_deref().map(conversation::bounded);
                write!(f, "Listen({t:?}, {h:?})")
            }
            Command::StopListening(_) => f.write_str("StopListening"),
            Command::WatchSystemState { .. } => f.write_str("WatchSystemState"),
            Command::AnswerApproval { id, approve, .. } => {
                write!(
                    f,
                    "AnswerApproval({}, {approve})",
                    conversation::bounded(id)
                )
            }
            Command::AlertShown { .. } => f.write_str("AlertShown"),
            Command::ListenAlert { .. } => f.write_str("ListenAlert"),
            Command::Alert(a, ..) => write!(f, "Alert({a:?})"),
            Command::Vocabulary(r, _) => write!(f, "Vocabulary({r:?})"),
            Command::Groups(r, _) => write!(f, "Groups({r:?})"),
            Command::GithubState(r, _) => write!(f, "GithubState({r:?})"),
        }
    }
}

/// The answer to a `LoadOlder`.
pub(crate) type OlderReply = oneshot::Sender<Result<Box<OlderPage>, ActionRefusal>>;

pub(crate) struct Engine<C, H, L, A> {
    pub(crate) clock: Arc<C>,
    pub(crate) cfg: Arc<Config>,
    pub(crate) stats: Arc<Stats>,
    pub(crate) http: Arc<H>,
    /// `/speech/dictation`, one session per take.
    pub(crate) link: Arc<L>,
    /// Opens the desktop app in the background.
    pub(crate) app: Arc<A>,
    /// How many connections watch the alerts; closed: no IPC, so no app to show anything.
    pub(crate) watching: watch::Receiver<usize>,
    /// How many connections watch the running turns: with none, nothing is copied nor timed.
    pub(crate) activity_watching: watch::Receiver<usize>,
    /// The relay changed the person and could not say it (`Account::me_owed`).
    pub(crate) me_owed: Arc<tokio::sync::Notify>,
    pub(crate) in_rx: mpsc::Receiver<Inbound>,
    pub(crate) cmd_rx: mpsc::Receiver<Command>,
    pub(crate) conv: watch::Sender<ConversationView>,
    pub(crate) chat: watch::Sender<Chat>,
    /// The list as the UI draws it (its own watch: a token never wakes a list subscriber).
    pub(crate) list: watch::Sender<ConversationList>,
    /// The group catalogue (IPC v15); `None` = this gateway has no groups, or not known yet.
    pub(crate) groups: watch::Sender<Option<fogar_ports::ipc::GroupNames>>,
    /// This Mac is the notification device: the link opens `/events?audio=1`. Push audio is
    /// still dropped by the link (S4b); nothing here feeds the playback gate.
    pub(crate) audio: watch::Sender<Option<String>>,
    /// The account and OpenClaw, for the status report (IPC v9).
    pub(crate) status: watch::Sender<EngineStatus>,
    /// Each `/system/state` read, for the connections that watch it (IPC v9).
    pub(crate) system: watch::Sender<SystemStateFeed>,
    /// The turns running in every conversation (IPC v24).
    pub(crate) activity: watch::Sender<Vec<RunningTurn>>,
    /// The approvals tray as the app draws it (IPC v10).
    pub(crate) approvals: watch::Sender<ApprovalsView>,
    /// The alerts nobody has seen, and the active timers and reminders (IPC v20); `None` = this
    /// gateway has none, or not known yet.
    pub(crate) alerts: watch::Sender<Option<Vec<AlertView>>>,
    pub(crate) automations: watch::Sender<Option<Vec<AutomationView>>>,
}

/// What a REST call was for. Holds the user's text for a write (never printed).
enum Job {
    List,
    Me,
    Agents,
    /// Whether the turn of `conv` still runs after a resync (`last`: its latest event then).
    Running {
        conv: String,
        last: u64,
        seq: u64,
    },
    /// An older page of `conv`; the waiting replies are in `State`.
    Older {
        conv: String,
    },
    /// `messages`: its history was asked with it.
    State {
        id: String,
        seq: u64,
        messages: bool,
    },
    /// `limit`: messages asked (smaller after a reply that did not fit, #71).
    History {
        id: String,
        seq: u64,
        limit: u16,
    },
    /// The history of the open conversation again, for the files on their way (`State::files`).
    Files {
        id: String,
        seq: u64,
        limit: u16,
    },
    /// `conv`: where it was posted (a failure shows only there).
    /// `seen`: its own arrived copies already shown when it started ([`Chat::own_sent`]).
    Send {
        conv: String,
        text: String,
        seen: usize,
        /// The take (`State::take_seq`) whose words these are, as they came.
        take: Option<u64>,
    },
    /// `seq`: `State::open_seq` when it was asked for.
    Create {
        text: String,
        seq: u64,
    },
    Cancel,
    /// `DELETE …/messages/{id}`; answered when the gateway did.
    Withdraw {
        reply: oneshot::Sender<Result<(), ActionRefusal>>,
    },
    /// `PATCH /auth/me {notify_client_id}`; the waiting replies are in `State`.
    UpdateMe,
    /// `GET/POST/DELETE /me/vocabulary[/replacements]` for the app; answered when the gateway
    /// did. Its writes count with the other writes (`REST_IN_FLIGHT`); its reads are not writes
    /// (one at a time, `State::vocab_read`).
    Vocab {
        shape: vocabulary::Shape,
        /// A delete: the row it removes, to drop from the learned notice once it is gone.
        forget: Option<(fogar_ports::ipc::VocabularyKind, u64)>,
        reply: oneshot::Sender<vocabulary::Answer>,
    },
    /// `GET /conversations/groups`: replaces the catalogue.
    Groups,
    /// A group write for the app; answered when the gateway did. `manage`: a rename or delete,
    /// whose `403` is about the request, not the account's write scope.
    Group {
        manage: bool,
        reply: oneshot::Sender<groups::Answer>,
    },
    /// `GET /system/state`, for the watchers in `State`.
    SystemState,
    /// `GET /approvals`: replaces the tray.
    Approvals,
    /// `GET /notices` and `GET /automations`: each replaces its list.
    Notices,
    Automations,
    /// An alert seen or snoozed, an automation cancelled or an order continued; answered when the
    /// gateway did.
    Alert {
        action: AlertAction,
        id: String,
        reply: oneshot::Sender<Result<(), ActionRefusal>>,
    },
    /// `GET /links/preview` for the app; a read, one at a time (`State::link_read`).
    Link {
        reply: oneshot::Sender<Option<fogar_ports::ipc::GithubState>>,
    },
    /// `POST /approvals/{id}`; answered when the gateway did.
    Answer {
        id: String,
        reply: oneshot::Sender<ApprovalOutcome>,
    },
}

impl Job {
    fn is_write(&self) -> bool {
        matches!(
            self,
            Job::Send { .. }
                | Job::Create { .. }
                | Job::Cancel
                | Job::Withdraw { .. }
                | Job::UpdateMe
                | Job::Answer { .. }
                | Job::Alert { .. }
                | Job::Group { .. }
        ) || matches!(self, Job::Vocab { shape, .. } if shape.is_write())
    }
}

/// What [`Engine::send_text`] did. The text comes back when it was not sent.
enum TextOutcome {
    /// Posted (or shown as failed: an agent the list no longer has).
    Accepted,
    Refused(TextRefusal, String),
    /// A create in flight, or writes at their cap: try again soon.
    Busy(String),
}

/// The gateway's error code (`{"detail": "<code>"}`) of a reply.
fn detail(r: &HttpReply) -> Option<String> {
    decode::<ApiError>(r).and_then(|e| e.code().map(str::to_owned))
}

/// A finished call: `reply` is `None` on a transport failure or a missed deadline.
struct Done {
    epoch: u64,
    job: Job,
    reply: Option<HttpReply>,
    /// The adapter cut the body at the call's cap (`HttpError::TooLarge`).
    too_large: bool,
}

/// The take's `/speech/dictation`, as the engine follows it.
struct Dictation {
    take: u64,
    task: tokio::task::Id,
    audio: mpsc::Sender<Vec<u8>>,
    /// Taken when the take ends with `Send`/`Review` (dropping it discards the dictation).
    finish: Option<oneshot::Sender<Finish>>,
    /// `None` while recording; then where the words go and the cut that ended it (`None`: the
    /// person did).
    ended: Option<(CaptureThen, Option<Cut>)>,
    /// Where the words go when the core ends the take itself.
    then: CaptureThen,
    /// A system take's one answer to its owner. Dropped with the handle, it tells the owner the
    /// take failed (always before the view leaves `Recording`/`Transcribing`); of any other
    /// take, only that it is over.
    dictated: Option<Dictated>,
    /// Dropping the handle (discard, link down, sign-out, agent stop) stops the task in any
    /// phase: it closes its socket within `close_timeout` and ends.
    _stop: tokio_util::sync::DropGuard,
}

impl Dictation {
    /// Dictated for another app (S10): nothing of it may reach the shared view but `activity`.
    fn system(&self) -> bool {
        self.then == CaptureThen::Deliver
    }
}

/// What is being listened to.
enum Heard {
    Reply {
        /// Its conversation (it plays on when another one is opened).
        conversation: String,
        /// The matched entry's live turn id, and the history id `/speech` uses (`None` while a
        /// live reply's is still being looked up). The view shows both: the app matches either.
        turn_id: Option<String>,
        history_id: Option<String>,
    },
    Alert {
        id: String,
        /// It started by itself, not by `ListenAlert`: when (this clock, and the wall's).
        own: Option<(Mono, u64)>,
    },
}

/// The reply or alert being listened to.
struct Listening {
    seq: u64,
    what: Heard,
    state: ListenState,
    /// The task ended (its audio may still be sounding).
    ended: bool,
    /// ... cut or stalled after some audio (counted failed once it played out).
    cut: bool,
    task: AbortHandle,
}

impl Listening {
    /// It sounds or is about to (a failed one only shows its error).
    fn active(&self) -> bool {
        matches!(self.state, ListenState::Loading | ListenState::Playing)
    }
}

/// The wait for the files of a reply that are on their way (`attachment_pending`).
#[derive(Default)]
struct FilesWait {
    /// The conversation it is for: another one starts its own.
    conv: Option<String>,
    /// When the history is read again.
    at: Option<Mono>,
    /// The read in flight: the `open_seq` it was asked in (of an older one, it is ignored).
    reading: Option<u64>,
    tries: u8,
    /// Reads since the person opened it or one settled every file (≤ [`FILES_READS`]).
    reads: u8,
    /// The last read failed, or did not reach their messages: whether they came is not known.
    failed: bool,
}

struct State {
    capture: CaptureGate,
    playback: PlaybackGate,
    /// The take's dictation (`None`: no take, or it was discarded).
    dictation: Option<Dictation>,
    /// The dictation tasks (`queues::DICTATIONS`; discarded ones close here too).
    dictations: JoinSet<Outcome>,
    take_seq: u64,
    /// `(take, partial)` from the dictation (`queues::DICTATION_PARTIALS`); the sender is kept so
    /// the branch never sees a closed channel.
    partials_rx: mpsc::Receiver<(u64, String)>,
    partials_tx: mpsc::Sender<(u64, String)>,
    /// The transcriber shows down until then (a 4901 before anything was heard).
    stt_down_until: Option<Mono>,
    /// The link is up (`Up` seen, no `Down`/`SignedOut` since).
    online: bool,
    /// The latest account handle (one token copy).
    api: Option<Api>,
    /// Bumped on every fresh link and sign-out: older results are dropped.
    epoch: u64,
    /// Bumped on every open: older open steps are dropped.
    open_seq: u64,
    /// The conversation open when the take started (`None`: a new one): its words are for it, even
    /// if another is open by the time they come.
    take_conv: Option<String>,
    /// The open a `LoadOlder` with no cursor read again: once until a re-read brings history
    /// back (`Job::History` clears it), so a gateway whose history never comes back cannot loop
    /// the app's automatic loads into re-reads.
    reread_seq: Option<u64>,
    rest: JoinSet<Done>,
    writes: usize,
    open_step: Option<AbortHandle>,
    list_in_flight: bool,
    list_again: bool,
    list_at: Option<Mono>,
    /// The last list asked for has not come (it failed, or there was no link to ask through).
    list_missing: bool,
    /// One `/auth/me` at a time (`queues`); one asked meanwhile runs after it.
    me_in_flight: bool,
    me_again: bool,
    /// The one in flight may bring what was before a `MeUpdated`: it is asked again instead.
    me_stale: bool,
    /// The last one asked for could not start (no link): asked when the link resumes.
    me_missing: bool,
    /// One `GET /conversations/agents` at a time; one asked meanwhile runs after it.
    agents_in_flight: bool,
    agents_again: bool,
    /// One delayed retry per fresh link for a failed `/auth/me` / agents list (`queues`).
    me_retry: Retry,
    agents_retry: Retry,
    /// The agent chosen with «Nueva» for the next create (`None`: the default).
    new_agent: Option<String>,
    /// One older page at a time: `(conversation, before)` of the one in flight; the `LoadOlder`s
    /// for that same page wait for it (≤ `IPC_MAX_CONNS`), any other is refused busy.
    older_in_flight: Option<(String, String)>,
    older_waiters: Vec<OlderReply>,
    /// This Mac is (`Some(true)`) the person's notification device, per the last `/auth/me`.
    notify: Option<bool>,
    /// One `PATCH /auth/me` at a time, for `notify_on`; the same choice asked meanwhile waits
    /// for it (≤ `IPC_MAX_CONNS`), the other one is refused busy.
    notify_waiters: Vec<oneshot::Sender<Result<(), ActionRefusal>>>,
    notify_on: bool,
    /// When the last refresh asked by an unknown conversation was due.
    unknown_refreshed: Option<Mono>,
    reopen_at: Option<Mono>,
    /// The files of the open conversation on their way (`queues`).
    files: FilesWait,
    creating: bool,
    /// A write got `403 missing_scope` (or `/auth/me` lacks `conversations:write`).
    write_denied: bool,
    /// «Escuchar»: the reply being listened to, its task (`queues::LISTENS`) and its audio
    /// (`queues::LISTEN_AUDIO`; the sender is kept so the branch never sees a closed channel).
    listen: Option<Listening>,
    listens: JoinSet<(u64, listen::Outcome)>,
    listen_seq: u64,
    listen_rx: mpsc::Receiver<(u64, listen::Piece)>,
    listen_tx: mpsc::Sender<(u64, listen::Piece)>,
    /// The last `/auth/me` said the account is an administrator (`None`: not known yet).
    admin: Option<bool>,
    /// The same answer let this account read the home's state (`None`: not known yet).
    sees_state: Option<bool>,
    /// The connections watching the home's state (one owner each, ≤ `IPC_MAX_CONNS`).
    sys_watchers: Vec<oneshot::Receiver<Infallible>>,
    /// One `/system/state` read at a time; the next is due at `sys_at`.
    sys_in_flight: bool,
    sys_at: Option<Mono>,
    /// The conversations still to ask whether their turn runs, after a resync; bumped with each
    /// one, so the replies of an older round are dropped.
    checks: VecDeque<(String, u64)>,
    check_seq: u64,
    checking: bool,
    /// The ones that got no answer, when they are asked again and the wait after that.
    check_again: VecDeque<(String, u64)>,
    check_at: Option<Mono>,
    check_wait: Duration,
    /// The `Chat::activity_rev` the app was told, and when it may be told again.
    activity_rev: u64,
    activity_at: Option<Mono>,
    /// Every pending approval the account sees, and the just-closed ones (`approvals.rs`).
    tray: Tray,
    /// One `GET /approvals` at a time; one asked meanwhile runs after it.
    appr_in_flight: bool,
    appr_again: bool,
    /// The `approval_*` events that came while a read was in flight, already cut, replayed on
    /// top of it (`queues::APPROVALS_REPLAY`; past it the read is simply done again).
    appr_replay: Vec<Change>,
    /// One delayed retry per fresh link of a failed `GET /approvals` (a restarted gateway's
    /// forgotten ids must not stay pending until some later resync).
    appr_retry: Retry,
    /// `GET /approvals` answered 404 (a gateway before 5.16): only live events until the next
    /// fresh link.
    appr_unsupported: bool,
    /// Alerts, timers and reminders (`alerts.rs`).
    alerts: Alerts,
    /// Since when no app watches them (`None`: one does, or there is no IPC).
    unwatched: Option<Mono>,
    /// The app being opened (one at a time).
    opens: JoinSet<()>,
    /// The last times it was, oldest first. Not in `alerts`: a sign-out does not forget them.
    opened: [Option<Mono>; OPEN_APP_MAX],
    /// The `dictation_id` of the take whose text is waiting to be sent (the draft in the app's
    /// box, or a send that could not start) and when it stops being worth sending. In memory
    /// only; cleared when used, by a new take, a sign-out or another account. Never printed.
    dictation_id: Option<(String, Mono)>,
    /// `vocabulary_learned` events shown so far (numbers each one in the view), and when the
    /// last one leaves the view.
    learned_seq: u64,
    learned_until: Option<Mono>,
    /// A vocabulary list read is in flight: reads are not writes (outside `REST_IN_FLIGHT`), but
    /// only one runs at a time.
    vocab_read: bool,
    /// A link preview read is in flight: like `vocab_read`, one at a time (the app asks one by
    /// one; another asked meanwhile gets no state).
    link_read: bool,
    /// The group catalogue read is in flight; one asked meanwhile runs once after it.
    groups_in_flight: bool,
    groups_again: bool,
    /// One more catalogue read after a failed one (a quiet home may send no event for hours).
    groups_retry: Retry,
}

fn decode<T: serde::de::DeserializeOwned>(r: &HttpReply) -> Option<T> {
    serde_json::from_slice(&r.body).ok()
}

/// The one delayed retry of a fresh link's `/auth/me` or agents list.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Retry {
    Unused,
    At(Mono),
    Spent,
}

impl Retry {
    fn at(self) -> Option<Mono> {
        match self {
            Retry::At(t) => Some(t),
            _ => None,
        }
    }
    /// A failure: the retry is scheduled if it was not used yet.
    fn failed(&mut self, now: Mono) {
        if *self == Retry::Unused {
            *self = Retry::At(now.saturating_add(FETCH_RETRY_AFTER));
        }
    }
    /// Due now: spent (asked once more).
    fn due(&mut self, now: Mono) -> bool {
        let due = self.at().is_some_and(|t| t.0 <= now.0);
        if due {
            *self = Retry::Spent;
        }
        due
    }
}

fn min_opt(a: Option<Mono>, b: Option<Mono>) -> Option<Mono> {
    match (a, b) {
        (Some(a), Some(b)) => Some(if a.0 <= b.0 { a } else { b }),
        (a, b) => a.or(b),
    }
}

impl<C: Clock, H: GatewayHttp, L: GatewayLink, A: AppOpener> Engine<C, H, L, A> {
    /// `capture` is the single consent point, the only holder of the microphone; `playback`
    /// the single output point, the only holder of the speaker. Both live in the task's state
    /// (not in `Engine`, which `&self` methods share across awaits).
    pub(crate) async fn run(
        mut self,
        capture: CaptureGate,
        playback: PlaybackGate,
        ingress: CancellationToken,
    ) {
        let (partials_tx, partials_rx) = mpsc::channel(queues::DICTATION_PARTIALS);
        let (listen_tx, listen_rx) = mpsc::channel(queues::LISTEN_AUDIO);
        let mut st = State {
            capture,
            playback,
            dictation: None,
            dictations: JoinSet::new(),
            take_seq: 0,
            partials_rx,
            partials_tx,
            stt_down_until: None,
            online: false,
            api: None,
            epoch: 0,
            open_seq: 0,
            take_conv: None,
            reread_seq: None,
            rest: JoinSet::new(),
            writes: 0,
            open_step: None,
            list_in_flight: false,
            list_again: false,
            list_at: None,
            list_missing: false,
            me_in_flight: false,
            me_again: false,
            me_stale: false,
            me_missing: false,
            agents_in_flight: false,
            agents_again: false,
            me_retry: Retry::Unused,
            agents_retry: Retry::Unused,
            new_agent: None,
            older_in_flight: None,
            older_waiters: Vec::new(),
            notify: None,
            notify_waiters: Vec::new(),
            notify_on: false,
            unknown_refreshed: None,
            reopen_at: None,
            files: FilesWait::default(),
            creating: false,
            write_denied: false,
            listen: None,
            listens: JoinSet::new(),
            listen_seq: 0,
            listen_rx,
            listen_tx,
            admin: None,
            sees_state: None,
            sys_watchers: Vec::new(),
            sys_in_flight: false,
            sys_at: None,
            checks: VecDeque::new(),
            check_seq: 0,
            checking: false,
            check_again: VecDeque::new(),
            check_at: None,
            check_wait: CHECK_RETRY_AFTER,
            activity_rev: 0,
            activity_at: None,
            tray: Tray::default(),
            appr_in_flight: false,
            appr_again: false,
            appr_replay: Vec::new(),
            appr_retry: Retry::Unused,
            appr_unsupported: false,
            alerts: Alerts::default(),
            unwatched: Some(self.clock.now()),
            opens: JoinSet::new(),
            opened: [None; OPEN_APP_MAX],
            dictation_id: None,
            learned_seq: 0,
            learned_until: None,
            vocab_read: false,
            link_read: false,
            groups_in_flight: false,
            groups_again: false,
            groups_retry: Retry::Unused,
        };
        self.refresh_mic(&st);
        // No IPC (or it stopped): the closed channel must not turn the branch into a hot loop.
        let mut cmds_open = true;
        let mut ipc_open = true;
        loop {
            let retry_at = min_opt(
                min_opt(st.me_retry.at(), st.agents_retry.at()),
                min_opt(st.appr_retry.at(), st.groups_retry.at()),
            );
            let wake_at = min_opt(
                min_opt(
                    min_opt(st.list_at, min_opt(st.reopen_at, st.files.at)),
                    min_opt(retry_at, st.sys_at),
                ),
                min_opt(
                    min_opt(
                        min_opt(st.stt_down_until, st.learned_until),
                        self.listen_poll(&st),
                    ),
                    min_opt(
                        min_opt(
                            st.tray.next_at(),
                            min_opt(st.check_at, self.activity_due(&st)),
                        ),
                        min_opt(self.alerts_wake(&st), self.open_app_at(&st)),
                    ),
                ),
            );
            let room = st.playback.queued_samples() < listen::AHEAD;
            tokio::select! {
                biased;
                () = ingress.cancelled() => break,
                // Review M3: the take before the gateway. A gateway that keeps `in_rx` full must
                // never starve the take's cuts (safety, silence, owner gone) or its device jobs.
                ev = st.capture.next(&*self.clock) => self.on_capture(&mut st, ev),
                // The output's own timers and device jobs are not starved by a busy gateway.
                () = st.playback.next(&*self.clock) => {}
                // The take's dictation, before the gateway's events too (its partials drive the
                // silence cut). An empty set resolves `None` at once: only polled while one runs.
                Some(done) = st.dictations.join_next_with_id(), if !st.dictations.is_empty() => {
                    self.on_dictation(&mut st, done);
                }
                Some((take, text)) = st.partials_rx.recv() => self.on_partial(&mut st, take, &text),
                // A listened reply's audio, read only while the speaker has room (backpressure).
                Some((seq, piece)) = st.listen_rx.recv(), if room => self.on_listen_piece(&mut st, seq, piece),
                Some(done) = st.listens.join_next(), if !st.listens.is_empty() => {
                    // An aborted (replaced, stopped) listen ends with a `JoinError`: nothing to do.
                    if let Ok((seq, out)) = done {
                        self.on_listen_end(&mut st, seq, out);
                    }
                }
                // An empty set resolves `None` at once: only polled while calls run.
                Some(done) = st.rest.join_next(), if !st.rest.is_empty() => {
                    if let Ok(done) = done {
                        self.on_done(&mut st, done);
                    }
                }
                Some(_) = st.opens.join_next(), if !st.opens.is_empty() => {}
                r = self.watching.changed(), if ipc_open => {
                    ipc_open = r.is_ok();
                    let nobody = *self.watching.borrow_and_update() == 0;
                    st.unwatched = (ipc_open && nobody).then(|| self.clock.now());
                }
                // The first one in: `push_activity` below. Without IPC the branch is off.
                Ok(()) = self.activity_watching.changed() => {}
                () = self.me_owed.notified() => {
                    st.me_stale = st.me_in_flight;
                    self.refresh_me(&mut st);
                }
                ev = self.in_rx.recv() => match ev {
                    None => break,
                    Some(ev) => self.on_inbound(&mut st, ev),
                },
                cmd = self.cmd_rx.recv(), if cmds_open => match cmd {
                    None => cmds_open = false,
                    Some(cmd) => self.on_command(&mut st, cmd),
                },
                () = sleep_until_opt(&*self.clock, wake_at), if wake_at.is_some() => {
                    self.on_timer(&mut st);
                }
            }
            self.listen_tick(&mut st);
            self.files_tick(&mut st);
            self.push_activity(&mut st);
            self.check_ringing(&mut st);
            self.open_app(&mut st);
        }
        // Agent stop (`ingress`): calls in flight are dropped, the take closes, the output goes
        // silent, and both devices are closed (gate tasks). The dictation is discarded: it
        // gets `dictation::CLOSE_ON_STOP` to close its socket, then it is aborted.
        st.rest.abort_all();
        st.listens.abort_all();
        st.opens.abort_all();
        st.dictation = None;
        let clock = &*self.clock;
        let dictations = &mut st.dictations;
        let close = self.cfg.close_timeout.min(dictation::CLOSE_ON_STOP);
        tokio::join!(
            st.capture.shutdown(clock),
            st.playback.shutdown(clock),
            deadline(clock, close, async {
                while dictations.join_next().await.is_some() {}
            }),
        );
        st.dictations.abort_all();
    }

    /// Applies `f` to the store; when it says it changed, publishes the store and the view.
    fn store<R: Default>(&self, f: impl FnOnce(&mut Chat) -> (R, bool)) -> R {
        let mut out = R::default();
        let changed = self.chat.send_if_modified(|c| {
            let (r, changed) = f(c);
            out = r;
            changed
        });
        if changed {
            let chat = self.chat.borrow();
            self.conv.send_if_modified(|v| chat.render(v));
            self.list.send_if_modified(|l| chat.render_list(l));
        }
        out
    }

    /// `write_denied` changed (or may have): the view and the status say so.
    fn publish_read_only(&self, st: &State) {
        let r = st.write_denied;
        self.conv
            .send_if_modified(|v| conversation::set_read_only(v, r));
        self.publish_transcriber(st);
    }

    /// The view says whether this Mac is the notification device (unknown while offline); the
    /// link asks for push audio while it is (it reopens only when that changes).
    fn publish_notify(&self, st: &State) {
        let shown = st.notify.filter(|_| st.online);
        self.conv
            .send_if_modified(|v| conversation::set_notify(v, shown));
        // Unknown (a fresh link before its `/auth/me`) keeps the stream as it is: one reopen
        // less when nothing changed. A sign-out clears it (`set_audio`).
        if let Some(on) = st.notify {
            let me = st.api.as_ref().map(|a| a.client_id.clone());
            self.set_audio(me.filter(|_| on));
        }
    }

    /// Names the notification device for the link (`None`: none); the link asks for push
    /// audio only on that device's own stream.
    fn set_audio(&self, device: Option<String>) {
        self.audio.send_if_modified(|a| {
            let changed = *a != device;
            *a = device;
            changed
        });
    }

    /// `/auth/me` (or its `PATCH`) said who is signed in and who the notification device is.
    fn on_me(&self, st: &mut State, me: &Me) {
        let info = account_info(me);
        st.admin = Some(info.admin);
        st.sees_state = Some(sees_state(me));
        self.status.send_if_modified(|s| {
            let changed = s.account.as_ref() != Some(&info);
            s.account = Some(info);
            changed
        });
        if st.sees_state == Some(false) {
            self.stop_system_state(st);
        }
        self.publish_approvals(st);
        // The development key has no client id: unknown, not «no» (T2-L8).
        st.notify = st
            .api
            .as_ref()
            .map(|a| a.client_id.as_str())
            .filter(|c| !c.is_empty())
            .map(|c| me.notify_client_id.as_deref() == Some(c));
        self.publish_notify(st);
    }

    /// `SetNotifyDevice`: `PATCH /auth/me` naming this device, or `null`.
    fn set_notify(
        &self,
        st: &mut State,
        on: bool,
        reply: oneshot::Sender<Result<(), ActionRefusal>>,
    ) {
        if !st.notify_waiters.is_empty() {
            if on == st.notify_on && st.notify_waiters.len() < queues::IPC_MAX_CONNS {
                st.notify_waiters.push(reply);
            } else {
                let _ = reply.send(Err(ActionRefusal::Busy));
            }
            return;
        }
        let id = st
            .api
            .as_ref()
            .map(|a| a.client_id.clone())
            .unwrap_or_default();
        // The development key has no client id: nothing to name.
        if !st.online || id.is_empty() {
            let _ = reply.send(Err(ActionRefusal::NotReady));
            return;
        }
        let body = serde_json::to_vec(&UpdateMe {
            notify_client_id: on.then_some(Cow::Borrowed(id.as_str())),
        });
        let started = body.is_ok_and(|b| self.call(st, Job::UpdateMe, HttpCall::UpdateMe, Some(b)));
        if started {
            st.notify_on = on;
            st.notify_waiters.push(reply);
        } else {
            let _ = reply.send(Err(ActionRefusal::Busy));
        }
    }

    /// `MeUpdated`: only for the account (and its version) this engine works with.
    fn me_updated(&self, st: &mut State, me: &Me, account: &watch::Receiver<SignedIn>) {
        let same = !account.has_changed().unwrap_or(true)
            && st.api.as_ref().is_some_and(|api| {
                account.borrow().as_ref().is_some_and(|(addr, token)| {
                    *addr == api.addr && token.expose_secret() == api.token.expose_secret()
                })
            });
        if same {
            st.me_stale = st.me_in_flight;
            self.on_me(st, me);
        }
    }

    fn set_orchestrator(&self, s: ServiceState) {
        self.status.send_if_modified(|v| {
            let changed = v.orchestrator != s;
            v.orchestrator = s;
            changed
        });
    }

    /// Forgets the account shown (sign-out, another account): it is unknown until `/auth/me`.
    fn forget_account(&self, st: &mut State) {
        // What belongs to the person: a take's id waiting for its message, what was learned, and
        // what the last take left in the view (live line, notice, draft).
        st.dictation_id = None;
        st.learned_until = None;
        self.conv
            .send_if_modified(|v| conversation::clear_learned(v) | conversation::take_started(v));
        st.admin = None;
        st.sees_state = None;
        self.stop_system_state(st);
        st.tray.clear();
        self.publish_approvals(st);
        st.alerts = Alerts::default();
        self.publish_alerts(st);
        self.status.send_if_modified(|s| s.account.take().is_some());
    }

    /// The store starts empty, and the app hears at once that nothing it was told runs.
    fn forget_chat(&self, st: &mut State) {
        self.store(|c| ((), c.clear()));
        st.check_seq += 1;
        st.checks.clear();
        st.check_again.clear();
        st.checking = false;
        st.check_at = None;
        st.activity_at = None;
    }

    fn push_system(&self, u: SystemStateUpdate) {
        self.system.send_modify(|(n, v)| {
            *n = n.wrapping_add(1);
            *v = Some(u);
        });
    }

    /// Keeps only the watchers whose connection is still there.
    fn prune_watchers(st: &mut State) {
        st.sys_watchers
            .retain_mut(|o| matches!(o.try_recv(), Err(oneshot::error::TryRecvError::Empty)));
    }

    /// `WatchSystemState { on: true }` of one connection.
    fn watch_system_state(
        &self,
        st: &mut State,
        owner: oneshot::Receiver<Infallible>,
        reply: oneshot::Sender<Result<(), ActionRefusal>>,
    ) {
        let refusal = match st.sees_state {
            Some(true) => None,
            Some(false) => Some(ActionRefusal::MissingScope),
            None => Some(ActionRefusal::NotReady),
        };
        Self::prune_watchers(st);
        let refusal = refusal
            .or((st.sys_watchers.len() >= queues::IPC_MAX_CONNS).then_some(ActionRefusal::Busy));
        if let Some(r) = refusal {
            let _ = reply.send(Err(r));
            return;
        }
        st.sys_watchers.push(owner);
        let _ = reply.send(Ok(()));
        // The first watcher reads at once; later ones join the reads already going.
        if !st.sys_in_flight && st.sys_at.is_none() {
            self.read_system_state(st);
        }
    }

    /// One `/system/state` read, if anyone still watches and none is in flight.
    fn read_system_state(&self, st: &mut State) {
        st.sys_at = None;
        Self::prune_watchers(st);
        if st.sys_watchers.is_empty() {
            self.set_orchestrator(ServiceState::Unknown);
            return;
        }
        if st.sys_in_flight {
            return;
        }
        st.sys_in_flight = self.call(st, Job::SystemState, HttpCall::SystemState, None);
        if !st.sys_in_flight {
            // Offline: tried again later (never a call before the link is up).
            self.set_orchestrator(ServiceState::Unknown);
            st.sys_at = Some(self.clock.now().saturating_add(SYSTEM_STATE_EVERY));
        }
    }

    /// The reads stop for every watcher (401/403, a sign-out, no permission any more): they are
    /// told `Forbidden` and must ask again.
    fn stop_system_state(&self, st: &mut State) {
        let had = !st.sys_watchers.is_empty();
        st.sys_watchers.clear();
        st.sys_at = None;
        // `sys_in_flight` stays: that call is still running (it is lowered when it ends, or by
        // the epoch change / sign-out that drops it), so a watch asked now never doubles it.
        self.set_orchestrator(ServiceState::Unknown);
        if had {
            self.push_system(SystemStateUpdate::Failed(SystemStateError::Forbidden));
        }
    }

    /// A read ended: `status` is `None` without an answer.
    fn on_system_state(
        &self,
        st: &mut State,
        status: Option<u16>,
        body: Option<&[u8]>,
        too_large: bool,
    ) {
        st.sys_in_flight = false;
        if matches!(status, Some(401 | 403)) {
            self.stop_system_state(st);
            return;
        }
        Self::prune_watchers(st);
        if st.sys_watchers.is_empty() {
            self.set_orchestrator(ServiceState::Unknown);
            return;
        }
        match body.and_then(system_state) {
            Some((json, orchestrator)) => {
                self.set_orchestrator(orchestrator);
                self.push_system(SystemStateUpdate::State(json));
            }
            None if too_large => {
                // It will not fit the next time either: the reads are spaced, not hammered.
                self.set_orchestrator(ServiceState::Unknown);
                self.push_system(SystemStateUpdate::Failed(SystemStateError::TooLarge));
                st.sys_at = Some(
                    self.clock
                        .now()
                        .saturating_add(SYSTEM_STATE_TOO_LARGE_EVERY),
                );
                return;
            }
            None => {
                self.set_orchestrator(ServiceState::Unknown);
                self.push_system(SystemStateUpdate::Failed(SystemStateError::Unavailable));
            }
        }
        st.sys_at = Some(self.clock.now().saturating_add(SYSTEM_STATE_EVERY));
    }

    /// When a change of the running turns that waits its turn goes out.
    fn activity_due(&self, st: &State) -> Option<Mono> {
        st.activity_at.filter(|_| self.activity_waits(st))
    }

    /// Something to tell and someone to hear it (an empty set is always told: the account's).
    fn activity_waits(&self, st: &State) -> bool {
        let chat = self.chat.borrow();
        chat.activity_rev() != st.activity_rev
            && (chat.idle() || *self.activity_watching.borrow() > 0)
    }

    /// The running turns, when they changed: at once, then at most every [`ACTIVITY_EVERY`].
    fn push_activity(&self, st: &mut State) {
        let now = self.clock.now();
        if !self.activity_waits(st) || st.activity_at.is_some_and(|t| t.0 > now.0) {
            return;
        }
        let chat = self.chat.borrow();
        st.activity_rev = chat.activity_rev();
        let turns = chat.activity();
        let changed = self.activity.send_if_modified(|v| {
            let changed = *v != turns;
            *v = turns;
            changed
        });
        st.activity_at = changed.then(|| now.saturating_add(ACTIVITY_EVERY));
    }

    /// Asks the next conversation that had a turn running whether it still does, one at a time.
    /// Offline they wait for the next `Up`: what was last known stays.
    fn next_check(&self, st: &mut State) {
        while !st.checking && st.online {
            let Some((conv, last)) = st.checks.pop_front() else {
                if !st.check_again.is_empty() && st.check_at.is_none() {
                    st.check_at = Some(self.clock.now().saturating_add(st.check_wait));
                    st.check_wait = (st.check_wait * 2).min(CHECK_RETRY_MAX);
                }
                return;
            };
            // It ended, or an event said it runs.
            if !self.chat.borrow().unsure(&conv, last) {
                continue;
            }
            let Some(id) = PathId::new(&conv) else {
                self.store(|c| ((), c.check_refused(&conv, last)));
                continue;
            };
            let job = Job::Running {
                conv,
                last,
                seq: st.check_seq,
            };
            let messages = None;
            st.checking = self.call(st, job, HttpCall::GetConversation { id, messages }, None);
        }
    }

    /// The ones that got no answer, now.
    fn check_again(&self, st: &mut State) {
        st.check_at = None;
        let mut again = std::mem::take(&mut st.check_again);
        st.checks.append(&mut again);
        self.next_check(st);
    }

    /// The tray as the app draws it; `can_approve_high` follows `/auth/me` (interface only:
    /// the gateway's 403 decides).
    fn publish_approvals(&self, st: &State) {
        let mut view = ApprovalsView::default();
        view.items = st.tray.items();
        view.can_approve_high = st.admin;
        self.approvals.send_if_modified(|v| {
            let changed = *v != view;
            *v = view;
            changed
        });
    }

    /// `GET /approvals`, unless the gateway is too old for it; one asked while one runs is
    /// folded into one more after it.
    fn read_approvals(&self, st: &mut State) {
        if st.appr_unsupported {
            return;
        }
        if st.appr_in_flight {
            st.appr_again = true;
            return;
        }
        st.appr_in_flight = self.call(st, Job::Approvals, HttpCall::ListApprovals, None);
    }

    /// An `approval_*` event: straight into the tray (never the conversation store: there it
    /// could be buffered, cut or dropped by an open in progress). While a read is in flight its
    /// cut form is also kept, to be replayed on top of the read.
    fn on_approval(&self, st: &mut State, ev: Event) {
        let Some(ch) = approvals::change(ev) else {
            return;
        };
        if st.appr_in_flight {
            if st.appr_replay.len() < queues::APPROVALS_REPLAY {
                st.appr_replay.push(ch.clone());
            } else {
                st.appr_again = true;
            }
        }
        if self.apply_approval(st, ch, true) {
            self.publish_approvals(st);
        }
    }

    /// `live`: counted when refused (a replay was counted when it came).
    fn apply_approval(&self, st: &mut State, ch: Change, live: bool) -> bool {
        match ch {
            Change::Requested(v) => match st.tray.request(v) {
                Added::Changed => true,
                Added::Same => false,
                Added::Full => {
                    if live {
                        Stats::inc(&self.stats.approvals_refused_full);
                    }
                    false
                }
            },
            Change::Resolved { id, decision, by } => {
                st.tray
                    .resolve(&id, decision, by.as_deref(), self.clock.now())
            }
        }
    }

    /// A `GET /approvals` ended (`reply` whatever its status; `None`: no answer).
    fn on_approvals_read(&self, st: &mut State, reply: Option<&HttpReply>) {
        st.appr_in_flight = false;
        let replay = std::mem::take(&mut st.appr_replay);
        let mut changed = false;
        let ok = reply.filter(|r| (200..300).contains(&r.status));
        match ok.and_then(|r| decode_approvals(&r.body)) {
            Some(list) => changed |= st.tray.replace(list),
            // A gateway before 5.16 (its own JSON 404, not a proxy's page): live events only,
            // not asked again on this link.
            None if reply.is_some_and(|r| r.status == 404 && decode::<ApiError>(r).is_some()) => {
                st.appr_unsupported = true;
                st.appr_again = false;
            }
            // Kept as it was: once more a little later (once per fresh link), then on resync.
            None => st.appr_retry.failed(self.clock.now()),
        }
        for ch in replay {
            changed |= self.apply_approval(st, ch, false);
        }
        if changed {
            self.publish_approvals(st);
        }
        if std::mem::take(&mut st.appr_again) {
            self.read_approvals(st);
        }
    }

    /// `AnswerApproval`: only an id pending in the tray is ever sent (never one the app made up).
    fn answer_approval(
        &self,
        st: &mut State,
        id: String,
        approve: bool,
        reply: oneshot::Sender<ApprovalOutcome>,
    ) {
        let path = st.tray.is_pending(&id).then(|| PathId::new(&id)).flatten();
        let Some(path) = path else {
            let _ = reply.send(ApprovalOutcome::Gone);
            return;
        };
        if !st.online {
            let _ = reply.send(ApprovalOutcome::NotReady);
            return;
        }
        let Ok(body) = serde_json::to_vec(&AnswerApproval::new(approve)) else {
            let _ = reply.send(ApprovalOutcome::NotReady);
            return;
        };
        let job = Job::Answer { id, reply };
        // Online, so only the writes' cap refuses it: still pending, try again.
        if let Err(Job::Answer { reply, .. }) =
            self.try_call(st, job, HttpCall::AnswerApproval { id: path }, Some(body))
        {
            let _ = reply.send(ApprovalOutcome::Retry);
        }
    }

    /// `POST /approvals/{id}` ended (`reply` whatever its status; `None`: no answer at all, the
    /// gateway may have it: its `approval_resolved` will say).
    fn on_answer(
        &self,
        st: &mut State,
        id: &str,
        reply: Option<&HttpReply>,
        answer: oneshot::Sender<ApprovalOutcome>,
    ) {
        let now = self.clock.now();
        let (outcome, changed) = match reply.map(|r| r.status) {
            Some(200..=299) => {
                let d = reply
                    .and_then(decode::<ApprovalAnswered>)
                    .map_or(ApprovalDecision::Resolved, |a| {
                        approvals::decision(a.decision)
                    });
                (ApprovalOutcome::Done, st.tray.resolve(id, d, None, now))
            }
            Some(409) => (
                ApprovalOutcome::AlreadyResolved,
                st.tray.resolve(id, ApprovalDecision::Resolved, None, now),
            ),
            // Only the gateway's own «not found» removes it (a proxy's 404 says nothing).
            Some(404) if reply.and_then(detail).as_deref() == Some("approval_not_found") => {
                (ApprovalOutcome::Gone, st.tray.remove(id))
            }
            Some(403) => (ApprovalOutcome::Forbidden, false),
            Some(503) => (ApprovalOutcome::Retry, false),
            // 401: the credential (the link signs out); 422: a body this agent should never
            // build; anything else or no answer: not answered as far as we know.
            _ => (ApprovalOutcome::NotReady, false),
        };
        let _ = answer.send(outcome);
        if changed {
            self.publish_approvals(st);
        }
    }

    /// Both lists as the app draws them, each pushed only if it changed. The voice of an alert that
    /// is no longer listed stops: nothing sounds without something visible.
    fn publish_alerts(&self, st: &mut State) {
        let gone = matches!(&st.listen, Some(Listening { what: Heard::Alert { id, .. }, .. })
            if st.alerts.has_alert(id) != Some(true));
        if gone {
            // It publishes the lists again.
            self.stop_listen(st);
            return;
        }
        let voice = st.listen.as_ref().and_then(|l| match &l.what {
            Heard::Alert { id, .. } => Some((id.as_str(), l.state)),
            Heard::Reply { .. } => None,
        });
        let alerts = st.alerts.alerts(voice);
        self.alerts.send_if_modified(|v| {
            let changed = *v != alerts;
            *v = alerts;
            changed
        });
        let automations = st.alerts.automations();
        self.automations.send_if_modified(|v| {
            let changed = *v != automations;
            *v = automations;
            changed
        });
    }

    /// What no longer rings is published so, and a voice that started by itself for it stops if
    /// nothing of it sounded yet or the Mac slept since. Awake, one that sounds ends its sentence.
    fn check_ringing(&self, st: &mut State) {
        let wall_ms = self.clock.unix_ms();
        if st.alerts.expire(wall_ms) {
            self.publish_alerts(st);
        }
        let Some((id, (since, since_ms), state)) = st.listen.as_ref().and_then(own_voice) else {
            return;
        };
        let awake = self.clock.now().saturating_since(since).as_millis();
        let slept = u128::from(wall_ms.abs_diff(since_ms)).abs_diff(awake)
            > u128::from(alerts::CLOCK_SLACK_MS);
        if !st.alerts.rings(id) && (slept || state == ListenState::Loading) {
            self.stop_listen(st);
        }
    }

    /// When the app is to be opened for an alert nobody could see (`None`: no need).
    fn open_app_at(&self, st: &State) -> Option<Mono> {
        let since = st.unwatched?;
        let wanted = st.alerts.wants_app()
            && st.opens.is_empty()
            // `unwatched` may be a step behind.
            && *self.watching.borrow() == 0
            && self.app.capabilities().is_available();
        let grace = since.saturating_add(OPEN_APP_GRACE);
        let allowed = st.opened[0].map_or(grace, |t| t.saturating_add(OPEN_APP_WINDOW));
        wanted.then(|| grace.max(allowed))
    }

    /// Opens it if it is time, right after [`Engine::check_ringing`]. If it does not come, the
    /// alerts wait in the list: never tried again for them.
    fn open_app(&self, st: &mut State) {
        let now = self.clock.now();
        if self.open_app_at(st).is_none_or(|at| at.0 > now.0) {
            return;
        }
        st.alerts.app_asked();
        // An alert that comes while it opens gives it the same time to connect.
        st.unwatched = Some(now);
        st.opened.rotate_left(1);
        st.opened[OPEN_APP_MAX - 1] = Some(now);
        Stats::inc(&self.stats.app_opens);
        let (clock, app, stats) = (self.clock.clone(), self.app.clone(), self.stats.clone());
        st.opens.spawn(async move {
            if !matches!(
                deadline(&*clock, OPEN_APP_TIMEOUT, app.open()).await,
                Some(Ok(()))
            ) {
                Stats::inc(&stats.app_opens_failed);
            }
        });
    }

    /// The failed reads asked again, the next alert that stops ringing, and, while a voice that
    /// started by itself sounds, a look at the wall clock. Nothing at rest.
    fn alerts_wake(&self, st: &State) -> Option<Mono> {
        let a = &st.alerts;
        let ring = a
            .ring_check(self.clock.unix_ms())
            .map(|d| self.clock.now().saturating_add(d));
        let voice = st
            .listen
            .as_ref()
            .and_then(own_voice)
            .map(|_| self.clock.now().saturating_add(listen::POLL));
        min_opt(
            min_opt(ring, voice),
            min_opt(a.notices.retry_at(), a.automations.retry_at()),
        )
    }

    fn read_notices(&self, st: &mut State) {
        if st.alerts.notices.want() {
            let sent = self.clock.unix_ms();
            let started = self.call(st, Job::Notices, HttpCall::ListNotices, None);
            st.alerts.notices.started(started.then_some(sent));
        }
    }

    fn read_automations(&self, st: &mut State) {
        if st.alerts.automations.want() {
            let sent = self.clock.unix_ms();
            let started = self.call(st, Job::Automations, HttpCall::ListAutomations, None);
            st.alerts.automations.started(started.then_some(sent));
        }
    }

    /// A read of the alerts (`notices`) or of the timers ended.
    fn on_alerts_read(
        &self,
        st: &mut State,
        notices: bool,
        reply: Option<&HttpReply>,
        too_large: bool,
        class: HttpClass,
    ) {
        // A 404 is an older gateway, not a failure.
        if class != HttpClass::Ok && reply.is_none_or(|r| r.status != 404) {
            Stats::inc(&self.stats.rest_failures);
        }
        let ended = alerts::Ended {
            reply,
            retry: class == HttpClass::Retry && !too_large,
            now: self.clock.now(),
            wall_ms: self.clock.unix_ms(),
            longest: self.cfg.http_timeout,
            retry_after: (FETCH_RETRY_AFTER, UNKNOWN_REFRESH_EVERY),
        };
        if notices {
            st.alerts.notices_read(&ended);
            if st.alerts.notices.reread() {
                self.read_notices(st);
            }
        } else {
            st.alerts.automations_read(&ended);
            if st.alerts.automations.reread() {
                self.read_automations(st);
            }
        }
        self.publish_alerts(st);
    }

    /// `AlertShown`: its voice starts by itself if it rings now and nothing else sounds or
    /// records. Its one chance: silent now, it stays silent until the person asks. Without a link
    /// it keeps the chance for when the app says it again.
    fn alert_shown(
        &self,
        st: &mut State,
        id: String,
        owner: oneshot::Receiver<Infallible>,
    ) -> bool {
        st.alerts.shown(&id);
        // The Mac may have slept past its ringing since the last look.
        self.check_ringing(st);
        if matches!(self.may_listen(st), Err(ActionRefusal::NotReady)) {
            return false;
        }
        let own = Some((self.clock.now(), self.clock.unix_ms()));
        st.alerts.announce(&id)
            && !st.listen.as_ref().is_some_and(Listening::active)
            && self.listen_alert(st, id, own, owner).is_ok()
    }

    /// The voice of an alert, asked for or its own (`own`: [`Heard::Alert`]).
    fn listen_alert(
        &self,
        st: &mut State,
        id: String,
        own: Option<(Mono, u64)>,
        owner: oneshot::Receiver<Infallible>,
    ) -> Result<(), ActionRefusal> {
        let api = self.may_listen(st)?;
        let path = PathId::new(&id)
            .filter(|_| st.alerts.has_alert(&id) == Some(true))
            .ok_or(ActionRefusal::NotReady)?;
        st.alerts.listened(&id);
        let source = listen::Source::Call(HttpCall::NoticeSpeech { id: path });
        self.play(st, api, source, Heard::Alert { id, own }, owner);
        Ok(())
    }

    /// Seen, snooze, cancel or continue. An id no longer listed was dealt with already: done, no
    /// call. Except to continue: nothing goes on then, and it is said.
    fn alert_action(
        &self,
        st: &mut State,
        action: AlertAction,
        id: String,
        reply: oneshot::Sender<Result<(), ActionRefusal>>,
    ) {
        let listed = match action {
            AlertAction::Seen | AlertAction::Snooze | AlertAction::Continue => {
                st.alerts.has_alert(&id)
            }
            AlertAction::Cancel => st.alerts.has_automation(&id),
        };
        let refusal = match (listed, st.online) {
            (Some(false), _) if action == AlertAction::Continue => {
                Some(Err(ActionRefusal::NotWaiting))
            }
            (Some(false), _) => Some(Ok(())),
            _ if st.write_denied => Some(Err(ActionRefusal::MissingScope)),
            (None, _) | (_, false) => Some(Err(ActionRefusal::NotReady)),
            (Some(true), true) => None,
        };
        if let Some(answer) = refusal {
            let _ = reply.send(answer);
            return;
        }
        let path = match action {
            AlertAction::Continue => st
                .alerts
                .waiting_order(&id)
                .ok_or(ActionRefusal::NotWaiting),
            _ => PathId::new(&id).ok_or(ActionRefusal::NotReady),
        };
        let path = match path {
            Ok(path) => path,
            Err(why) => {
                let _ = reply.send(Err(why));
                return;
            }
        };
        let (call, body) = match action {
            AlertAction::Seen => (HttpCall::NoticeSeen { id: path }, None),
            AlertAction::Cancel => (HttpCall::DeleteAutomation { id: path }, None),
            AlertAction::Continue => (HttpCall::ContinueOrder { id: path }, None),
            AlertAction::Snooze => {
                // The notice's id, the same for every try: a lost answer never makes a second.
                let body = serde_json::to_vec(&Snooze {
                    in_s: SNOOZE_S,
                    request_id: &id,
                });
                (HttpCall::SnoozeNotice { id: path }, body.ok())
            }
        };
        let job = Job::Alert { action, id, reply };
        if let Err(Job::Alert { reply, .. }) = self.try_call(st, job, call, body) {
            let _ = reply.send(Err(ActionRefusal::Busy));
        }
    }

    fn on_alert_action(
        &self,
        st: &mut State,
        action: AlertAction,
        id: &str,
        reply: Option<&HttpReply>,
        class: HttpClass,
    ) -> Result<(), ActionRefusal> {
        let code = reply.and_then(detail);
        match (reply.map(|r| r.status), code.as_deref()) {
            // It ended, or another device went on with it: the list says what there is now.
            (Some(404), _) | (Some(409), Some("order_not_waiting"))
                if action == AlertAction::Continue =>
            {
                self.read_notices(st);
                return Err(ActionRefusal::NotWaiting);
            }
            // Done, or somebody had dealt with it.
            (Some(200..=299 | 404), _) | (Some(409), Some("notice_seen")) => {}
            (Some(409), Some("automations_limit")) => return Err(ActionRefusal::LimitReached),
            _ if class == HttpClass::MissingScope => return Err(ActionRefusal::MissingScope),
            _ => {
                Stats::inc(&self.stats.rest_failures);
                return Err(ActionRefusal::NotReady);
            }
        }
        match action {
            AlertAction::Seen | AlertAction::Snooze | AlertAction::Continue => {
                st.alerts.remove_alert(id);
            }
            AlertAction::Cancel => st.alerts.remove_automation(id),
        }
        self.publish_alerts(st);
        Ok(())
    }

    fn publish_activity(&self, st: &State) {
        let a = activity(st);
        self.conv
            .send_if_modified(|v| conversation::set_activity(v, a));
    }

    /// Up while online (a take may open), down for `stt_cooldown` after a 4901 that came
    /// before anything was heard, unknown offline. Also unknown for a read-only account
    /// (`write_denied`): `/speech/dictation` refuses it (4011) before it checks the STT, so the
    /// agent cannot know, and the consent gate refuses its takes `NoTranscriber` before the
    /// microphone opens.
    fn publish_transcriber(&self, st: &State) {
        let s = match (st.online && !st.write_denied, st.stt_down_until) {
            (false, _) => ServiceState::Unknown,
            (true, Some(_)) => ServiceState::Down,
            (true, None) => ServiceState::Up,
        };
        self.conv
            .send_if_modified(|v| conversation::set_transcriber(v, s));
    }

    /// The permission STATUS only (the port guarantees it never prompts).
    fn refresh_mic(&self, st: &State) {
        let m = st.capture.permission();
        self.conv.send_if_modified(|v| conversation::set_mic(v, m));
    }

    /// Starts one REST call. `false` = not started (offline, or writes at their cap).
    fn call(&self, st: &mut State, job: Job, call: HttpCall, body: Option<Vec<u8>>) -> bool {
        self.try_call(st, job, call, body).is_ok()
    }

    /// [`Engine::call`] that gives the job back when it did not start (its reply is answered).
    fn try_call(
        &self,
        st: &mut State,
        job: Job,
        call: HttpCall,
        body: Option<Vec<u8>>,
    ) -> Result<(), Job> {
        let Some(api) = st.api.clone().filter(|_| st.online) else {
            return Err(job);
        };
        if job.is_write() {
            if st.writes >= queues::REST_IN_FLIGHT {
                Stats::inc(&self.stats.rest_busy);
                return Err(job);
            }
            st.writes += 1;
        }
        Stats::inc(&self.stats.rest_calls);
        let (clock, http, d, epoch) = (
            self.clock.clone(),
            self.http.clone(),
            self.cfg.http_timeout,
            st.epoch,
        );
        let open = matches!(job, Job::State { .. } | Job::History { .. });
        let handle = st.rest.spawn(async move {
            let req = http.request(&api.addr, &call, Some(&api.token), body.map(Zeroizing::new));
            let res = deadline(&*clock, d, req).await;
            let too_large = matches!(res, Some(Err(HttpError::TooLarge { .. })));
            let reply = res.and_then(Result::ok);
            Done {
                epoch,
                job,
                reply,
                too_large,
            }
        });
        if open && let Some(old) = st.open_step.replace(handle) {
            old.abort();
        }
        Ok(())
    }

    fn refresh_list(&self, st: &mut State) {
        st.list_at = None;
        if st.list_in_flight {
            st.list_again = true;
            return;
        }
        Stats::inc(&self.stats.list_refreshes);
        st.list_in_flight = self.call(st, Job::List, HttpCall::ListConversations, None);
        st.list_missing |= !st.list_in_flight;
    }

    /// `GET /conversations/groups`; folded like the list.
    fn refresh_groups(&self, st: &mut State) {
        if st.groups_in_flight {
            st.groups_again = true;
            return;
        }
        st.groups_in_flight = self.call(st, Job::Groups, HttpCall::ListGroups, None);
    }

    /// A group request of the app: one REST call, answered when the gateway did. A read-only
    /// account and an offline link are answered without a call. The names were validated at the
    /// IPC (`Conn::groups`).
    fn group(&self, st: &mut State, req: groups::Request, reply: oneshot::Sender<groups::Answer>) {
        use fogar_ports::ipc::GroupFailure as F;
        if st.write_denied {
            let _ = reply.send(Err(F::Forbidden));
            return;
        }
        let Some((call, body)) = req.call() else {
            let _ = reply.send(Err(F::Invalid));
            return;
        };
        let job = Job::Group {
            manage: req.needs_manage(),
            reply,
        };
        if let Err(Job::Group { reply, .. }) = self.try_call(st, job, call, body) {
            let _ = reply.send(Err(F::NotReady));
        }
    }

    /// The catalogue arrived (or did not): a 404 is a gateway without groups (hidden), anything
    /// unreadable keeps what was known.
    fn on_groups_read(&self, st: &mut State, reply: Option<&HttpReply>) {
        st.groups_in_flight = false;
        if let Some(read) = groups::read(reply) {
            let read = read.map(fogar_ports::ipc::GroupNames);
            self.groups.send_if_modified(|g| {
                let changed = *g != read;
                *g = read;
                changed
            });
        } else {
            Stats::inc(&self.stats.rest_failures);
            st.groups_retry.failed(self.clock.now());
        }
        if std::mem::take(&mut st.groups_again) {
            self.refresh_groups(st);
        }
    }

    /// `/auth/me` (the write scope); one asked while one runs is folded into one more after it.
    fn refresh_me(&self, st: &mut State) {
        if st.me_in_flight {
            st.me_again = true;
            return;
        }
        st.me_in_flight = self.call(st, Job::Me, HttpCall::Me, None);
        st.me_missing = !st.me_in_flight;
    }

    /// `GET /conversations/agents`; folded like `/auth/me`.
    fn refresh_agents(&self, st: &mut State) {
        if st.agents_in_flight {
            st.agents_again = true;
            return;
        }
        st.agents_in_flight = self.call(st, Job::Agents, HttpCall::ListAgents, None);
    }

    /// `LoadOlder`: the page before `before` (a page's `next`), or before the view's
    /// `older_from`. Stateless: nothing here remembers what was paged. One call in flight; the
    /// same page asked meanwhile waits for it, another one is refused busy.
    fn load_older(&self, st: &mut State, before: Option<String>, reply: OlderReply) {
        let (id, older, history) = {
            let chat = self.chat.borrow();
            let id = chat.open_id().map(str::to_owned);
            let older = chat
                .older()
                .map(|(from, more)| (from.map(str::to_owned), more));
            (id, older, chat.shows_history())
        };
        let (Some(id), Some((from, more)), true) = (id, older, st.online) else {
            let _ = reply.send(Err(ActionRefusal::NotReady));
            return;
        };
        // The view's bounds pushed out all its history and the app has no cursor (it was
        // relaunched): read the conversation again, whose fresh history is a cursor with no gap
        // (the live entries that left are history at the gateway by now). The empty page says
        // there is more; the view read again says from where.
        if before.is_none() && more && !history {
            if st.reread_seq == Some(st.open_seq) {
                // Read again already, and still no history: nothing to page from.
                let _ = reply.send(Err(ActionRefusal::NoHistoryId));
                return;
            }
            self.reopen(st);
            st.reread_seq = Some(st.open_seq);
            let mut page = OlderPage::default();
            page.conversation = id;
            page.has_more = true;
            let _ = reply.send(Ok(Box::new(page)));
            return;
        }
        // From the view's start there may be nothing older; a `next` says there is.
        let more = more || before.is_some();
        // GUESSED: a history id outside the path-safe set cannot be a cursor either.
        let Some(before) = before.or(from) else {
            let _ = reply.send(Err(ActionRefusal::NoHistoryId));
            return;
        };
        let (Some(at), Some(path)) = (PathId::new(&before), PathId::new(&id)) else {
            let _ = reply.send(Err(ActionRefusal::NoHistoryId));
            return;
        };
        if !more {
            let mut page = OlderPage::default();
            page.conversation = id;
            let _ = reply.send(Ok(Box::new(page)));
            return;
        }
        let key = (id, before);
        if let Some(flying) = &st.older_in_flight {
            if *flying == key && st.older_waiters.len() < queues::IPC_MAX_CONNS {
                st.older_waiters.push(reply);
            } else {
                let _ = reply.send(Err(ActionRefusal::Busy));
            }
            return;
        }
        let call = HttpCall::GetMessages {
            id: path,
            before: Some(at),
            limit: HISTORY_LIMIT,
        };
        let job = Job::Older {
            conv: key.0.clone(),
        };
        if self.call(st, job, call, None) {
            st.older_in_flight = Some(key);
            st.older_waiters.push(reply);
        } else {
            let _ = reply.send(Err(ActionRefusal::NotReady));
        }
    }

    fn open_id(&self) -> Option<String> {
        self.chat.borrow().open_id().map(str::to_owned)
    }

    /// (Re)opens `id`: its state is asked first, with its history if the gateway knows how.
    fn open(&self, st: &mut State, id: &str) {
        st.reopen_at = None;
        st.open_seq += 1;
        // The step of another open: left here, it would pass for this one's if ours cannot start.
        if let Some(step) = st.open_step.take() {
            step.abort();
        }
        self.store(|c| ((), c.open(id)));
        if PathId::new(id).is_none() {
            // Not an id the gateway could have given: nothing to show.
            self.store(|c| ((), c.close()));
            return;
        }
        self.ask_state(st, id.to_owned(), st.open_seq, true);
    }

    fn ask_state(&self, st: &mut State, id: String, seq: u64, messages: bool) {
        let path = PathId::new(&id);
        let job = Job::State { id, seq, messages };
        let started = path.is_some_and(|id| {
            let messages = messages.then_some(HISTORY_LIMIT);
            self.call(st, job, HttpCall::GetConversation { id, messages }, None)
        });
        if !started {
            self.retry_open(st);
        }
    }

    /// The opening's history step: the last `limit` messages of `id`.
    fn ask_history(&self, st: &mut State, id: String, seq: u64, limit: u16) {
        let path = PathId::new(&id);
        let next = Job::History { id, seq, limit };
        let started = path.is_some_and(|id| {
            self.call(
                st,
                next,
                HttpCall::GetMessages {
                    id,
                    before: None,
                    limit,
                },
                None,
            )
        });
        if !started {
            self.retry_open(st);
        }
    }

    /// Tries the open again later; offline, the next `Up` does it (no timer while offline).
    fn retry_open(&self, st: &mut State) {
        self.store(|c| ((), c.open_failed()));
        if st.online {
            st.reopen_at = Some(self.clock.now().saturating_add(REOPEN_AFTER));
        }
    }

    fn reopen(&self, st: &mut State) {
        let id = self.chat.borrow().open_id().map(str::to_owned);
        if let Some(id) = id {
            self.open(st, &id);
        }
    }

    /// While the open conversation has files on their way, its history is read again every
    /// [`FILES_AFTER`], [`FILES_TRIES`] times at most. Runs after every step of the loop, so `at`
    /// is set only while it can fire.
    fn files_tick(&self, st: &mut State) {
        let (waiting, running) = {
            let chat = self.chat.borrow();
            if st.files.conv.as_deref() != chat.open_id() {
                st.files = FilesWait {
                    conv: chat.open_id().map(str::to_owned),
                    ..FilesWait::default()
                };
            }
            (chat.files_waiting(), chat.running_turn_id().is_some())
        };
        let named = match waiting {
            Some((true, named)) if st.online => named,
            // Nothing to wait for, or a whole read is on its way (also on the next link).
            _ => {
                st.files.at = None;
                // Some tries and nothing on its way: they were settled, not given up.
                if waiting == Some((false, false)) && st.files.tries > 0 {
                    st.files.tries = 0;
                    st.files.reads = 0;
                }
                return;
            }
        };
        if st.files.reading == Some(st.open_seq) {
            return;
        }
        if st.files.tries >= FILES_TRIES || st.files.reads >= FILES_READS {
            st.files.at = None;
            // The end of the turn that runs may still bring them.
            if !running {
                let code = if st.files.failed || st.files.tries == 0 {
                    "orchestrator_unavailable"
                } else {
                    conversation::FILE_NOT_DELIVERED
                };
                st.files.tries = 0;
                self.store(|c| ((), c.files_given_up(code)));
            }
            return;
        }
        let now = self.clock.now();
        let at = *st.files.at.get_or_insert(now.saturating_add(FILES_AFTER));
        if at.0 > now.0 {
            return;
        }
        st.files.at = None;
        st.files.tries += 1;
        st.files.failed = false;
        if named {
            self.read_files(st, HISTORY_LIMIT);
        } else {
            st.files.reads += 1;
            self.reopen(st);
        }
    }

    fn read_files(&self, st: &mut State, limit: u16) {
        let Some(id) = self.open_id() else { return };
        let seq = st.open_seq;
        let started = PathId::new(&id).is_some_and(|path| {
            let call = HttpCall::GetMessages {
                id: path,
                before: None,
                limit,
            };
            self.call(st, Job::Files { id, seq, limit }, call, None)
        });
        st.files.reads += 1;
        st.files.reading = started.then_some(seq);
        st.files.failed = !started;
    }

    fn on_timer(&self, st: &mut State) {
        let now = self.clock.now();
        if st.list_at.is_some_and(|t| t.0 <= now.0) {
            self.refresh_list(st);
        }
        if st.reopen_at.is_some_and(|t| t.0 <= now.0) {
            self.reopen(st);
        }
        if st.me_retry.due(now) {
            self.refresh_me(st);
        }
        if st.agents_retry.due(now) {
            self.refresh_agents(st);
        }
        if st.groups_retry.due(now) {
            self.refresh_groups(st);
        }
        if st.stt_down_until.is_some_and(|t| t.0 <= now.0) {
            st.stt_down_until = None;
            self.drop_empty_notice(|r| r == IncompleteReason::SpeechOff);
            self.publish_transcriber(st);
        }
        if st.sys_at.is_some_and(|t| t.0 <= now.0) {
            self.read_system_state(st);
        }
        if st.check_at.is_some_and(|t| t.0 <= now.0) {
            self.check_again(st);
        }
        if st.appr_retry.due(now) {
            self.read_approvals(st);
        }
        if st.alerts.notices.due(now) {
            self.read_notices(st);
        }
        if st.alerts.automations.due(now) {
            self.read_automations(st);
        }
        if st.tray.tick(now) {
            self.publish_approvals(st);
        }
        if st.learned_until.is_some_and(|t| t.0 <= now.0) {
            st.learned_until = None;
            self.conv.send_if_modified(conversation::clear_learned);
        }
    }

    fn effect(&self, st: &mut State, fx: Effect) {
        if fx.refresh_list {
            // A conversation that stays unlisted (beyond `LIST_MAX`, or one the gateway does
            // not list us) while it streams asks again at most every `UNKNOWN_REFRESH_EVERY`.
            let now = self.clock.now();
            let soon = now.saturating_add(LIST_DEBOUNCE);
            let at = match st.unknown_refreshed {
                Some(last) => {
                    let next = last.saturating_add(UNKNOWN_REFRESH_EVERY);
                    if next.0 > soon.0 { next } else { soon }
                }
                None => soon,
            };
            // A later one due (a deletion going on, a failed read) does not hold it back.
            if st.list_at.is_none_or(|t| at.0 < t.0) {
                st.list_at = Some(at);
                st.unknown_refreshed = Some(at);
            }
        }
        if fx.reopen {
            Stats::inc(&self.stats.open_overflows);
            // A reopen is already due (a failed or too-large open, #71): its timer opens again
            // with a fresh buffer; reopening now would read a state that is still too large.
            if st.reopen_at.is_none() {
                self.reopen(st);
            }
        }
    }

    /// The `dictation_id` waiting for its message, if it is still worth sending.
    fn dictation_id_to_send(&self, st: &mut State) -> Option<String> {
        let now = self.clock.now();
        if st
            .dictation_id
            .as_ref()
            .is_some_and(|(_, until)| now.0 >= until.0)
        {
            st.dictation_id = None;
        }
        // Already well formed: the proto reader kept nothing else.
        st.dictation_id.as_ref().map(|(id, _)| id.clone())
    }

    /// The person's text (typed, or a take ended with `Send`): with a conversation open
    /// `POST …/messages`, with none `POST /conversations {message}`. Not sent gives the text back.
    /// `to`: a conversation, or `None` = a new one. `take`: the take it comes from, if any.
    fn send_text(
        &self,
        st: &mut State,
        to: Option<String>,
        text: String,
        interrupt: bool,
        take: Option<u64>,
    ) -> TextOutcome {
        if st.write_denied {
            return TextOutcome::Refused(TextRefusal::MissingScope, text);
        }
        if !st.online {
            return TextOutcome::Refused(TextRefusal::NotReady, text);
        }
        if st.creating {
            return TextOutcome::Busy(text);
        }
        // Only `POST …/messages` takes it (`POST /conversations` refuses unknown fields).
        let mut dictation_id = None;
        let started = match to {
            Some(id) => {
                dictation_id = self.dictation_id_to_send(st);
                let body = serde_json::to_vec(&PostMessage {
                    text: Cow::Borrowed(&text),
                    interrupt: interrupt.then_some(true),
                    dictation_id: dictation_id.as_deref().map(Cow::Borrowed),
                });
                let seen = self.chat.borrow().own_sent(&id, &text);
                let (Some(path), Ok(body)) = (PathId::new(&id), body) else {
                    return TextOutcome::Busy(text);
                };
                let job = Job::Send {
                    conv: id,
                    text,
                    seen,
                    take,
                };
                self.try_call(st, job, HttpCall::PostMessage { id: path }, Some(body))
            }
            None => {
                // A choice the current list no longer has (a fresh link's list) is refused like
                // the gateway's 422, without a call (T2-L4). An unknown list (empty) lets the
                // gateway decide.
                let gone = st.new_agent.as_ref().is_some_and(|a| {
                    let v = self.conv.borrow();
                    !v.agents.is_empty() && !v.agents.contains(a)
                });
                if gone {
                    st.new_agent = None;
                    self.store(|c| {
                        let changed = c.send_failed(&text, "agent_not_available");
                        ((), changed)
                    });
                    return TextOutcome::Accepted;
                }
                let body = serde_json::to_vec(&CreateConversation {
                    agent: st
                        .new_agent
                        .as_deref()
                        .or(self.cfg.agent.as_deref())
                        .map(Cow::Borrowed),
                    message: Some(Cow::Borrowed(&text)),
                });
                let Ok(body) = body else {
                    return TextOutcome::Busy(text);
                };
                let r = self.try_call(
                    st,
                    Job::Create {
                        text,
                        seq: st.open_seq,
                    },
                    HttpCall::CreateConversation,
                    Some(body),
                );
                if r.is_ok() {
                    st.creating = true;
                    self.store(|c| {
                        c.begin_create();
                        ((), false)
                    });
                }
                r
            }
        };
        match started {
            Ok(()) => {
                Stats::inc(&self.stats.texts_sent);
                if dictation_id.is_some() {
                    Stats::inc(&self.stats.dictation_ids_sent);
                }
                // Used (or, for a new conversation, not carried: the gateway then pairs by
                // device): a later message never carries it.
                st.dictation_id = None;
                TextOutcome::Accepted
            }
            // Not started (writes at their cap).
            Err(Job::Send { text, .. } | Job::Create { text, .. }) => TextOutcome::Busy(text),
            Err(_) => TextOutcome::Busy(String::new()),
        }
    }

    fn on_command(&self, st: &mut State, cmd: Command) {
        match cmd {
            Command::WatchSystemState { owner, reply } => {
                if !reply.is_closed() {
                    self.watch_system_state(st, owner, reply);
                }
            }
            Command::AnswerApproval { id, approve, reply } => {
                if !reply.is_closed() {
                    self.answer_approval(st, id, approve, reply);
                }
            }
            Command::Listen {
                conversation,
                turn_id,
                history_id,
                owner,
                reply,
            } => {
                if !reply.is_closed() {
                    let r = self.start_listen(st, conversation, turn_id, history_id, owner);
                    let _ = reply.send(r);
                }
            }
            Command::AlertShown { id, owner, reply } => {
                if !reply.is_closed() {
                    let started = self.alert_shown(st, id, owner);
                    let _ = reply.send(started);
                }
            }
            Command::ListenAlert { id, owner, reply } => {
                if !reply.is_closed() {
                    let _ = reply.send(self.listen_alert(st, id, None, owner));
                }
            }
            Command::Alert(action, id, reply) => {
                if !reply.is_closed() {
                    self.alert_action(st, action, id, reply);
                }
            }
            Command::StopListening(reply) => {
                let _ = reply.send(());
                self.stop_listen(st);
            }
            Command::Withdraw(message, reply) => {
                if reply.is_closed() {
                    return;
                }
                if st.write_denied {
                    let _ = reply.send(Err(ActionRefusal::MissingScope));
                    return;
                }
                let open = {
                    let chat = self.chat.borrow();
                    chat.open_id()
                        .filter(|_| chat.has_live_msg(&message))
                        .and_then(PathId::new)
                };
                let (Some(id), Some(message), true) = (open, PathId::new(&message), st.online)
                else {
                    let _ = reply.send(Err(ActionRefusal::NotReady));
                    return;
                };
                let call = HttpCall::Withdraw { id, message };
                if let Err(Job::Withdraw { reply }) =
                    self.try_call(st, Job::Withdraw { reply }, call, None)
                {
                    let _ = reply.send(Err(ActionRefusal::Busy));
                }
            }
            Command::SendText(text, interrupt, reply) => {
                // The IPC gave up (and counted it as busy): never act on it late.
                if reply.is_closed() {
                    return;
                }
                // Also while the device is opening (review B4): the take is already the person's.
                if st.capture.is_active() {
                    let _ = reply.send(Err(TextRefusal::Recording));
                    return;
                }
                match self.send_text(st, self.open_id(), text, interrupt, None) {
                    TextOutcome::Accepted => {
                        // The person has dealt with it: the box's text does not come back later
                        // without its notice.
                        self.conv.send_if_modified(|v| {
                            v.notice.take().is_some() | v.draft.take().is_some()
                        });
                        let _ = reply.send(Ok(()));
                    }
                    TextOutcome::Refused(why, _) => {
                        let _ = reply.send(Err(why));
                    }
                    // A create in flight, or writes at their cap: the dropped reply is "busy"
                    // for the IPC (try again soon).
                    TextOutcome::Busy(_) => {}
                }
            }
            Command::Cancel(reply) => {
                if reply.is_closed() {
                    return;
                }
                let open = self.chat.borrow().open_id().and_then(PathId::new);
                match open {
                    Some(_) if !st.online && !st.write_denied => {
                        let _ = reply.send(false);
                    }
                    Some(id) if !st.write_denied => {
                        // 5.1: with the running turn's id the gateway stops only that turn, so a
                        // turn that just ended never takes the next pending message with it.
                        let body = self
                            .chat
                            .borrow()
                            .running_turn_id()
                            .and_then(CancelTurn::new)
                            .and_then(|b| serde_json::to_vec(&b).ok());
                        if self.call(st, Job::Cancel, HttpCall::Cancel { id }, body) {
                            Stats::inc(&self.stats.cancels_sent);
                            let _ = reply.send(true);
                        }
                        // Not started (writes at their cap): the dropped reply is "busy".
                    }
                    // Nothing to cancel (or no right to): handled.
                    _ => {
                        let _ = reply.send(true);
                    }
                }
            }
            Command::Open(id, reply) => {
                if reply.is_closed() {
                    return;
                }
                // The choice of «Nueva» was for a new one.
                st.new_agent = None;
                // The draft of a take belongs to the conversation it was dictated in.
                st.dictation_id = None;
                self.drop_empty_notice(|_| true);
                st.files = FilesWait::default();
                self.open(st, &id);
                let _ = reply.send(());
            }
            Command::LoadOlder(before, reply) => {
                if !reply.is_closed() {
                    self.load_older(st, before, reply);
                }
            }
            Command::SetNotify(on, reply) => {
                if !reply.is_closed() {
                    self.set_notify(st, on, reply);
                }
            }
            Command::MeUpdated(me, account, reply) => {
                self.me_updated(st, &me, &account);
                let _ = reply.send(());
            }
            Command::ReadList(reply) => {
                self.refresh_list(st);
                let _ = reply.send(());
            }
            Command::FilesSent(reply) => {
                Stats::inc(&self.stats.texts_sent);
                st.dictation_id = None;
                let _ = reply.send(());
            }
            Command::New(agent, reply) => {
                if reply.is_closed() {
                    return;
                }
                // Only an agent the gateway listed for this device (no call otherwise).
                if let Some(a) = &agent
                    && !self.conv.borrow().agents.contains(a)
                {
                    let _ = reply.send(Err(ActionRefusal::AgentNotAllowed));
                    return;
                }
                st.new_agent = agent;
                // The draft of a take belongs to the conversation it was dictated in.
                st.dictation_id = None;
                self.drop_empty_notice(|_| true);
                // A late state, history or reopen of the old one must not bring it back.
                st.open_seq += 1;
                st.reopen_at = None;
                if let Some(step) = st.open_step.take() {
                    step.abort();
                }
                self.store(|c| ((), c.close()));
                let _ = reply.send(Ok(()));
            }
            Command::CaptureStart {
                start,
                owner,
                outlet,
                reply,
            } => {
                // The IPC gave up (and counted it as busy): never open the microphone late.
                if reply.is_closed() {
                    return;
                }
                // The previous take's dictation is still open (waiting for its final, or
                // closing): a new connect would close it with 4901 and lose its words.
                if st.dictations.len() >= queues::DICTATIONS {
                    Stats::inc(&self.stats.captures_refused_busy);
                    let _ = reply.send(Err(CaptureRefusal::Busy));
                    return;
                }
                let ready = Readiness {
                    link_ready: st.online,
                    transcriber: self.conv.borrow().transcriber,
                };
                if !st.capture.is_active() {
                    st.take_conv = self.open_id();
                }
                st.capture
                    .start(start, ready, owner, outlet, reply, self.clock.now());
                // Accepted (opening): the microphone must not hear a reply being listened to. A
                // refused take leaves it playing (no listen runs beside an older take).
                if st.capture.is_active() {
                    self.stop_listen(st);
                }
                // A refusal may come from a permission changed in System Settings.
                self.refresh_mic(st);
            }
            Command::SetCaptureMode(mode, reply) => {
                if !reply.is_closed() {
                    let _ = reply.send(st.capture.set_mode(mode, self.clock.now()));
                }
            }
            Command::CaptureEnd(then, reply) => {
                // Ending is always safe: done even if the IPC already gave up waiting. Before
                // the answer: no level may follow it.
                self.end_take(st, then, None);
                let _ = reply.send(());
            }
            Command::RequestMicPermission(reply) => {
                if !reply.is_closed() {
                    st.capture.ask_permission(reply);
                }
            }
            Command::Vocabulary(req, reply) => {
                if !reply.is_closed() {
                    self.vocabulary(st, req, reply);
                }
            }
            Command::Groups(req, reply) => {
                if !reply.is_closed() {
                    self.group(st, req, reply);
                }
            }
            Command::GithubState(link, reply) if !reply.is_closed() => {
                if st.link_read {
                    let _ = reply.send(None);
                } else {
                    let call = HttpCall::LinkPreview { link };
                    match self.try_call(st, Job::Link { reply }, call, None) {
                        Ok(()) => st.link_read = true,
                        Err(Job::Link { reply }) => {
                            let _ = reply.send(None);
                        }
                        Err(_) => {}
                    }
                }
            }
            Command::GithubState(..) => {}
        }
    }

    /// A vocabulary request of the app: one REST call, answered when the gateway did. A text the
    /// gateway could not take, a read-only account (writes) and an offline link are answered
    /// without a call.
    fn vocabulary(
        &self,
        st: &mut State,
        req: vocabulary::Request,
        reply: oneshot::Sender<vocabulary::Answer>,
    ) {
        use fogar_ports::ipc::VocabularyFailure as F;
        let refuse = |why: F, reply: oneshot::Sender<vocabulary::Answer>| {
            Stats::inc(&self.stats.vocabulary_refused);
            let _ = reply.send(Err(why));
        };
        // The text was validated at the IPC (`Conn::vocabulary`), the one place that does.
        if st.write_denied && req.is_write() {
            return refuse(F::MissingScope, reply);
        }
        if !req.is_write() && st.vocab_read {
            return refuse(F::Busy, reply);
        }
        let Some((call, body)) = req.call() else {
            return refuse(F::Invalid, reply);
        };
        let job = Job::Vocab {
            shape: req.shape(),
            forget: match &req {
                vocabulary::Request::Delete { kind, id } => Some((*kind, *id)),
                _ => None,
            },
            reply,
        };
        match self.try_call(st, job, call, body) {
            Ok(()) => {
                st.vocab_read |= !req.is_write();
                Stats::inc(&self.stats.vocabulary_calls);
            }
            Err(Job::Vocab { reply, .. }) => {
                let why = if st.online && st.api.is_some() {
                    F::Busy
                } else {
                    F::NotReady
                };
                refuse(why, reply);
            }
            Err(_) => {}
        }
    }

    /// `vocabulary_learned`: the view carries it (numbered) for a while; one arriving while the
    /// notice is up adds to it and restarts the wait.
    fn on_learned(&self, st: &mut State, ev: fogar_proto::vocabulary::VocabularyLearnedEv) {
        let Some(entries) = vocabulary::learned_view(ev) else {
            return;
        };
        st.learned_seq += 1;
        st.learned_until = Some(self.clock.now().saturating_add(LEARNED_SHOWN_FOR));
        Stats::inc(&self.stats.vocabulary_learned_events);
        let seq = st.learned_seq;
        self.conv
            .send_if_modified(|v| conversation::learned(v, seq, entries));
    }

    fn on_capture(&self, st: &mut State, ev: GateEvent) {
        match ev {
            GateEvent::Nothing => {}
            GateEvent::Refused { reply, why } => {
                let _ = reply.send(Err(why));
                self.refresh_mic(st);
            }
            GateEvent::Opened {
                reply,
                then,
                dictated,
            } => {
                let Some(api) = st.api.clone().filter(|_| st.online) else {
                    // The link dropped meanwhile (`Down` closes takes; defensive).
                    st.capture.close(self.clock.now(), CaptureRefusal::NotReady);
                    let _ = reply.send(Err(CaptureRefusal::NotReady));
                    self.publish_activity(st);
                    return;
                };
                st.take_seq += 1;
                let system = then == CaptureThen::Deliver;
                if !system {
                    // A new take: the id of the one before (never sent) is not this one's. (A
                    // system take leaves the chat's draft, and so its id, alone.)
                    st.dictation_id = None;
                }
                let (audio, audio_rx) = mpsc::channel(queues::DICTATION_AUDIO);
                let (finish, finish_rx) = oneshot::channel();
                let stop = CancellationToken::new();
                let task = dictation::Task {
                    clock: self.clock.clone(),
                    link: self.link.clone(),
                    stats: self.stats.clone(),
                    limits: dictation::Limits {
                        connect: self.cfg.connect_timeout,
                        write: self.cfg.write_timeout,
                        close: self.cfg.close_timeout,
                        end_wait: self.cfg.dictation_end_wait,
                    },
                    take: st.take_seq,
                    addr: api.addr,
                    token: api.token,
                    audio: audio_rx,
                    finish: finish_rx,
                    partials: st.partials_tx.clone(),
                    stop: stop.clone(),
                };
                let handle = st.dictations.spawn(task.run());
                st.dictation = Some(Dictation {
                    take: st.take_seq,
                    task: handle.id(),
                    audio,
                    finish: Some(finish),
                    ended: None,
                    then,
                    dictated: Some(dictated),
                    _stop: stop.drop_guard(),
                });
                Stats::inc(&self.stats.dictations_started);
                // Issue #26: the recording view is published BEFORE `CaptureStarted` goes back,
                // so no push of an older view can follow the answer.
                self.conv.send_if_modified(|v| {
                    (!system && conversation::take_started(v))
                        | conversation::set_activity(v, UserActivity::Recording)
                });
                if reply.send(Ok(())).is_err() {
                    // Nobody heard the answer: the microphone must not stay on.
                    self.end_take(st, CaptureThen::Discard, None);
                }
            }
            GateEvent::Chunk(c) => {
                Stats::inc(&self.stats.mic_chunks);
                let silence = st.capture.on_chunk(&c.samples, self.clock.now());
                let Some(d) = st.dictation.as_ref().filter(|d| d.ended.is_none()) else {
                    return;
                };
                let mut buf = Vec::with_capacity(c.samples.len() * 4);
                encode_upload_f32le(&c.samples, &mut buf);
                // Never a silent drop: a dictation that cannot keep up cuts the take. Closed: it
                // ended already, its outcome ends the take.
                if let Err(mpsc::error::TrySendError::Full(_)) = d.audio.try_send(buf) {
                    Stats::inc(&self.stats.dictation_audio_cuts);
                    self.cut_take(st, Cut::Backlog);
                } else if silence {
                    self.cut_take(st, Cut::Auto);
                }
            }
            GateEvent::Cut(cut) => {
                match cut {
                    Cut::Silence => Stats::inc(&self.stats.captures_silence_cut),
                    Cut::Safety => Stats::inc(&self.stats.captures_safety_cut),
                    Cut::OwnerGone | Cut::DeviceEnded | Cut::Backlog | Cut::Auto => {}
                }
                self.cut_take(st, cut);
            }
            GateEvent::Permission(p, waiters) => {
                for w in waiters {
                    let _ = w.send(p);
                }
                self.refresh_mic(st);
            }
        }
    }

    /// The core ends the take (if any) itself.
    fn cut_take(&self, st: &mut State, cut: Cut) {
        let asked = st
            .dictation
            .as_ref()
            .map_or(CaptureThen::Discard, |d| d.then);
        self.end_take(st, cut.then(asked), Some(cut));
    }

    /// Closes the take (if any): the device is closed by a gate task. A take shorter than
    /// `capture_min` is discarded whatever was asked. `Discard` drops the dictation (closed
    /// without `end`); the rest send `end` and wait for its outcome (`Transcribing`). A system
    /// take's words never go to the text box, nor a chat take's to another app.
    fn end_take(&self, st: &mut State, then: CaptureThen, cut: Option<Cut>) {
        let now = self.clock.now();
        let Some(closed) = st.capture.close(now, CaptureRefusal::Busy) else {
            // Already waiting for its transcript: the person may still throw it away.
            if then == CaptureThen::Discard
                && let Some(d) = st.dictation.take()
            {
                self.discard(st, d);
            }
            return;
        };
        let then = if closed.duration < self.cfg.capture_min {
            CaptureThen::Discard
        } else {
            then
        };
        let system = st.dictation.as_ref().is_some_and(Dictation::system);
        let then = match then {
            CaptureThen::Review if system => CaptureThen::Deliver,
            CaptureThen::Deliver if !system => CaptureThen::Discard,
            then => then,
        };
        if then == CaptureThen::Discard {
            if let Some(d) = st.dictation.take() {
                self.discard(st, d);
                return;
            }
        } else if let Some(d) = &mut st.dictation {
            if let Some(f) = d.finish.take() {
                let _ = f.send(Finish::End);
            }
            d.ended = Some((then, cut));
        }
        self.show_take_ended(st, system, cut.and_then(Cut::notice));
    }

    /// Throws a take away: its dictation closes without `end` (or stops waiting for its close).
    fn discard(&self, st: &State, mut d: Dictation) {
        Stats::inc(&self.stats.captures_discarded);
        let system = d.system();
        if let Some(f) = d.finish.take() {
            let _ = f.send(Finish::Discard);
        }
        if let Some(owner) = d.dictated.take().filter(|_| system) {
            let _ = owner.send(Some(fogar_ports::ipc::Dictation::default()));
        }
        drop(d);
        self.show_take_ended(st, system, None);
    }

    /// The view of a take that stopped recording or transcribing. Of a system take only the
    /// activity shows.
    fn show_take_ended(&self, st: &State, system: bool, notice: Option<Notice>) {
        let a = activity(st);
        self.conv.send_if_modified(|v| {
            (!system && conversation::take_ended(v, notice)) | conversation::set_activity(v, a)
        });
    }

    /// The notice of a take that left nothing in the box goes once it says nothing useful.
    fn drop_empty_notice(&self, gone: impl Fn(IncompleteReason) -> bool) {
        self.conv.send_if_modified(|v| match v.notice {
            Some(Notice::Incomplete {
                reason,
                has_text: false,
            }) if gone(reason) => v.notice.take().is_some(),
            _ => false,
        });
    }

    /// A partial of the take still recording: the live line, and something new was heard.
    fn on_partial(&self, st: &mut State, take: u64, text: &str) {
        let Some(d) = st
            .dictation
            .as_ref()
            .filter(|d| d.take == take && d.ended.is_none())
        else {
            return;
        };
        if st.capture.is_open() {
            st.capture.on_partial(text, self.clock.now());
            if !d.system() {
                self.conv
                    .send_if_modified(|v| conversation::partial(v, text));
            }
        }
    }

    /// The take's dictation ended: what it heard goes out (`Send`, only after a clean end), to
    /// the text box, to the app that dictated, or nowhere. One that was discarded (or replaced) changes nothing.
    fn on_dictation(
        &self,
        st: &mut State,
        done: Result<(tokio::task::Id, Outcome), tokio::task::JoinError>,
    ) {
        let (id, o) = match done {
            Ok((id, o)) => (id, Some(o)),
            Err(e) => (e.id(), None),
        };
        let Some(mut d) = st.dictation.take_if(|d| d.task == id) else {
            return;
        };
        let (ending, sent_end, mut text, truncated, hanging, dictation_id, told) = match o {
            Some(o) => (
                o.ending,
                o.sent_end,
                o.text,
                o.truncated,
                o.hanging,
                o.dictation_id,
                o.incomplete,
            ),
            None => (
                Ending::Failed,
                false,
                String::new(),
                false,
                String::new(),
                None,
                None,
            ),
        };
        let now = self.clock.now();
        let recording = d.ended.is_none();
        let system = d.system();
        let (mut then, cut) = d.ended.unwrap_or((Cut::Safety.then(d.then), None));
        let mut notice = cut.and_then(Cut::notice);
        let unheard = text.is_empty() && hanging.is_empty();
        // Words lost or cut: the gateway says why (5.22), or how it ended does, or why it was cut.
        let cut_short =
            matches!(cut, Some(Cut::Backlog | Cut::DeviceEnded)).then_some(IncompleteReason::Other);
        let incomplete = told.or(match ending {
            Ending::Closed(CLOSE_SPEECH_UNAVAILABLE) if !sent_end && unheard => {
                Some(IncompleteReason::SpeechOff)
            }
            Ending::Closed(1000) if !truncated && hanging.is_empty() => cut_short,
            // The view already says that the account is read-only.
            Ending::Closed(CLOSE_MISSING_SCOPE) if unheard => None,
            Ending::Discarded => None,
            Ending::Closed(_) | Ending::TimedOut | Ending::Failed => Some(IncompleteReason::Other),
        });
        match ending {
            // The gateway ended the take itself (10 s without audio, its own maximum): a cut.
            Ending::Closed(1000) if !sent_end => {
                if recording {
                    Stats::inc(&self.stats.captures_safety_cut);
                }
                notice = Some(Notice::SafetyCut);
            }
            Ending::Closed(1000) | Ending::Discarded => {}
            Ending::Closed(CLOSE_SPEECH_UNAVAILABLE) => {
                Stats::inc(&self.stats.dictations_unavailable);
                if unheard && incomplete == Some(IncompleteReason::SpeechOff) {
                    st.stt_down_until = Some(now.saturating_add(self.cfg.stt_cooldown));
                    self.publish_transcriber(st);
                }
            }
            // A read-only account (no `conversations:write`): like a REST `403 missing_scope`.
            Ending::Closed(CLOSE_MISSING_SCOPE) => {
                Stats::inc(&self.stats.dictation_failures);
                st.write_denied = true;
                self.publish_read_only(st);
            }
            Ending::TimedOut => Stats::inc(&self.stats.transcriptions_timed_out),
            Ending::Closed(_) | Ending::Failed => Stats::inc(&self.stats.dictation_failures),
        }
        // Only a dictation that ended cleanly after our `end`, whole and with every sentence
        // finished, may send; anything else goes at most to the text box, half-said sentence
        // included, unless the gateway withheld it (cut, it may say the opposite).
        let clean = sent_end && ending == Ending::Closed(1000) && incomplete.is_none();
        if !clean && incomplete != Some(IncompleteReason::PhraseLost) {
            dictation::join(&mut text, &hanging);
        }
        if !clean && then == CaptureThen::Send {
            then = CaptureThen::Review;
        }
        if let Some(reason) = incomplete {
            let has_text = !text.is_empty();
            notice = Some(Notice::Incomplete { reason, has_text });
        }
        if recording {
            // The gateway (or a failure) ended it first: the device closes too.
            st.capture.close(now, CaptureRefusal::Busy);
        }
        if system {
            let partial = !clean || cut.is_some_and(|c| c != Cut::Auto);
            let words = if then == CaptureThen::Send && !text.is_empty() {
                // The id of the chat's own draft stays with it.
                let draft_id = std::mem::replace(
                    &mut st.dictation_id,
                    dictation_id.map(|id| (id, now.saturating_add(DICTATION_ID_TTL))),
                );
                let sent = self.send_text(st, self.open_id(), text, false, None);
                st.dictation_id = draft_id;
                match sent {
                    TextOutcome::Accepted => None,
                    TextOutcome::Refused(_, text) | TextOutcome::Busy(text) => Some(text),
                }
            } else {
                Some(text)
            };
            if let Some(owner) = d.dictated.take() {
                let _ = owner.send(words.map(|text| {
                    let mut d = fogar_ports::ipc::Dictation::new(text, partial);
                    d.incomplete = incomplete;
                    d
                }));
            }
            self.show_take_ended(st, true, None);
            return;
        }
        self.show_take_ended(st, false, notice);
        if text.is_empty() {
            return;
        }
        // The id waits with the text: a `Send` below uses it at once, a draft keeps it for the
        // `SendText` the person makes from it (`send_text` clears it when it posts).
        st.dictation_id = dictation_id.map(|id| (id, now.saturating_add(DICTATION_ID_TTL)));
        let to = st.take_conv.take();
        let moved = to != self.open_id();
        let review = match then {
            // Dictated for a new conversation, and another opened since: starting it now would
            // surprise, and nothing would show it failing. It waits as a draft.
            CaptureThen::Send if moved && to.is_none() => Some(text),
            CaptureThen::Send => match self.send_text(st, to, text, false, Some(d.take)) {
                TextOutcome::Accepted => None,
                // Not sent (offline, read-only, a create in flight): the words are not lost.
                TextOutcome::Refused(_, text) | TextOutcome::Busy(text) => Some(text),
            },
            CaptureThen::Review => Some(text),
            _ => None,
        };
        if moved {
            // What is sent next from the box on screen is not this take's.
            st.dictation_id = None;
        }
        if let Some(text) = review.filter(|t| !t.is_empty()) {
            self.conv
                .send_if_modified(|v| conversation::draft(v, &text));
        }
    }

    fn on_inbound(&self, st: &mut State, ev: Inbound) {
        match ev {
            Inbound::Up { api, resumed } => {
                // Another credential (account) than the last link's, even with no `SignedOut`.
                let other = st.api.as_ref().is_some_and(|old| {
                    use secrecy::ExposeSecret;
                    old.addr != api.addr || old.token.expose_secret() != api.token.expose_secret()
                });
                st.online = true;
                st.api = Some(api);
                self.refresh_mic(st);
                self.publish_transcriber(st);
                if !resumed {
                    // A fresh stream (first connect, new account, lost place): fetch all once.
                    st.epoch += 1;
                    // A reply being listened to plays on (`/speech` does not ride on `/events`),
                    // unless the account changed: B must not hear A's reply.
                    if other {
                        // Defensive (`Down` closes it): one account's words never go to another.
                        self.close_take(st, None);
                        self.stop_listen(st);
                        // Who is signed in, and whether they may see the home, is asked again.
                        self.forget_account(st);
                    }
                    // A read of the lost epoch is never answered: the watchers read again now.
                    if st.sys_in_flight {
                        st.sys_in_flight = false;
                        st.sys_at = Some(self.clock.now());
                    }
                    // The approvals are read again (a newer gateway may be behind this link).
                    st.appr_in_flight = false;
                    st.appr_again = false;
                    st.appr_replay.clear();
                    st.appr_retry = Retry::Unused;
                    st.appr_unsupported = false;
                    st.alerts.forget_reads();
                    st.list_in_flight = false;
                    st.list_missing = false;
                    st.groups_in_flight = false;
                    st.groups_again = false;
                    st.groups_retry = Retry::Unused;
                    st.me_in_flight = false;
                    st.me_again = false;
                    st.me_stale = false;
                    st.agents_in_flight = false;
                    st.agents_again = false;
                    st.me_retry = Retry::Unused;
                    st.agents_retry = Retry::Unused;
                    if other {
                        // Another account's (or gateway's) catalogue must not show.
                        self.groups.send_if_modified(|g| g.take().is_some());
                    }
                    // The «Nueva» choice stays: the create checks it against the new list.
                    // The page of a lost epoch is never answered (its call is dropped).
                    st.older_in_flight = None;
                    st.older_waiters.clear();
                    st.notify_waiters.clear();
                    st.notify = None;
                    st.creating = false;
                    st.write_denied = false;
                    // Nothing shown may come from before (another account, a lost place): the
                    // store starts empty and the open conversation is fetched again.
                    let open = self.chat.borrow().open_id().map(str::to_owned);
                    self.forget_chat(st);
                    self.publish_read_only(st);
                    self.refresh_me(st);
                    self.refresh_agents(st);
                    self.refresh_list(st);
                    self.read_approvals(st);
                    self.read_notices(st);
                    self.read_automations(st);
                    if let Some(id) = open {
                        self.open(st, &id);
                    }
                } else {
                    // A resumed stream replays what was missed, but OpenClaw may drop a groups
                    // change (§14): both lists are read again on every reconnect.
                    st.list_missing = false;
                    self.refresh_list(st);
                    self.check_again(st);
                    if st.me_missing {
                        self.refresh_me(st);
                    }
                    // The stream does not repeat an event it delivered: a read it asked for and
                    // that never came is still owed.
                    if st.alerts.notices.owed() {
                        self.read_notices(st);
                    }
                    if st.alerts.automations.owed() {
                        self.read_automations(st);
                    }
                }
                self.refresh_groups(st);
                if resumed
                    && st.open_step.is_none()
                    && self
                        .chat
                        .borrow()
                        .open
                        .as_ref()
                        .is_some_and(|o| !o.is_live())
                {
                    // An open that failed while offline (no retry timer then) goes on now.
                    self.reopen(st);
                }
                // Known again once online (a fresh link: unknown until its `/auth/me`).
                self.publish_notify(st);
            }
            Inbound::Down => {
                // The open turns stay: a resumed stream replays what was missed (or `resync`).
                st.online = false;
                // Its words are gone with it: said, or the box would be empty for no reason.
                let lost = Notice::Incomplete {
                    reason: IncompleteReason::Other,
                    has_text: false,
                };
                self.close_take(st, Some(lost));
                self.publish_transcriber(st);
                self.publish_notify(st);
            }
            Inbound::SignedOut => {
                st.online = false;
                st.api = None;
                st.epoch += 1;
                st.rest.abort_all();
                st.writes = 0;
                st.vocab_read = false;
                st.link_read = false;
                st.open_step = None;
                st.sys_in_flight = false; // aborted with the set
                st.appr_in_flight = false;
                st.appr_again = false;
                st.appr_replay.clear();
                st.appr_retry = Retry::Unused;
                st.appr_unsupported = false;
                st.list_in_flight = false;
                st.list_again = false;
                st.groups_in_flight = false;
                st.groups_again = false;
                st.groups_retry = Retry::Unused;
                self.groups.send_if_modified(|g| g.take().is_some());
                st.me_in_flight = false;
                st.me_again = false;
                st.me_stale = false;
                st.agents_in_flight = false;
                st.agents_again = false;
                st.me_retry = Retry::Unused;
                st.agents_retry = Retry::Unused;
                st.new_agent = None;
                st.older_in_flight = None;
                st.older_waiters.clear();
                st.notify_waiters.clear();
                st.notify = None;
                st.list_at = None;
                st.reopen_at = None;
                st.creating = false;
                st.write_denied = false;
                st.stt_down_until = None;
                // Signed out (or the credential revoked): its reply stops too.
                self.stop_listen(st);
                self.forget_account(st);
                self.close_take(st, None);
                self.publish_transcriber(st);
                self.publish_read_only(st);
                self.publish_notify(st);
                self.set_audio(None);
                self.conv
                    .send_if_modified(|v| conversation::set_agents(v, None));
                self.forget_chat(st);
            }
            Inbound::Resync => {
                // Missed `turn_end`s would leave marks for good: each one is asked.
                st.check_seq += 1;
                st.checks = self.chat.borrow().running();
                st.check_again.clear();
                st.check_at = None;
                st.check_wait = CHECK_RETRY_AFTER;
                self.next_check(st);
                // A scope granted meanwhile shows on `/auth/me` (once per resync, only then); an
                // administrator and who sees the home's state ask too: a role taken away cuts
                // `/events` and must stop that state (`on_me`).
                if st.write_denied || st.admin == Some(true) || st.sees_state == Some(true) {
                    self.refresh_me(st);
                }
                self.refresh_agents(st);
                self.refresh_list(st);
                self.read_approvals(st);
                self.read_notices(st);
                self.read_automations(st);
                self.reopen(st);
            }
            // Approvals get their own branch (the tray), never the conversation store.
            Inbound::Event {
                ev: ev @ (Event::ApprovalRequested(_) | Event::ApprovalResolved(_)),
                charge,
                ..
            } => {
                drop(charge);
                self.on_approval(st, ev);
            }
            Inbound::Event {
                ev,
                id,
                bytes,
                charge,
            } => {
                if let Event::VocabularyLearned(l) = ev {
                    // Not a conversation's: the store never sees it.
                    drop(charge);
                    self.on_learned(st, l);
                    return;
                }
                if matches!(ev, Event::ConversationGroups) {
                    // §14: no data; both lists are read again (each folded if one runs).
                    drop(charge);
                    self.refresh_list(st);
                    self.refresh_groups(st);
                    return;
                }
                if matches!(ev, Event::ConversationsChanged) {
                    drop(charge);
                    self.refresh_list(st);
                    return;
                }
                if let Event::ConversationDeleted { id } = &ev {
                    self.store(|c| ((), c.deleted(id)));
                    drop(charge);
                    self.refresh_list(st);
                    return;
                }
                match ev {
                    // Only a hint: `ring` and `late` are computed when the list is read.
                    Event::Notice => {
                        drop(charge);
                        self.read_notices(st);
                        self.read_automations(st);
                        return;
                    }
                    Event::AutomationsChanged => {
                        drop(charge);
                        self.read_automations(st);
                        return;
                    }
                    Event::NoticeSeen { id } => {
                        drop(charge);
                        st.alerts.remove_alert(&id);
                        self.publish_alerts(st);
                        return;
                    }
                    _ => {}
                }
                match &ev {
                    Event::TurnStart(_) => Stats::inc(&self.stats.turns_started),
                    Event::TurnEnd(t) => {
                        Stats::inc(&self.stats.turns_completed);
                        // Its files on their way get all their tries. Without them, one more: what
                        // the history said while it ran may not hold.
                        if t.conversation == st.files.conv {
                            let more = t.attachments.iter().any(conversation::on_its_way);
                            let most = if more { 0 } else { FILES_TRIES - 1 };
                            st.files.tries = st.files.tries.min(most);
                        }
                    }
                    _ => {}
                }
                let fx = self.store(|c| {
                    let fx = c.on_event_sized(id, ev, bytes, self.clock.unix_ms());
                    (fx, fx.view || fx.list)
                });
                // The store copied what it keeps: the queued bytes are released.
                drop(charge);
                self.effect(st, fx);
            }
        }
    }

    /// The link is gone (or the account): close the take and discard its dictation; `lost` tells the
    /// chat that its words went with it. A reply
    /// being listened to plays on (Sito 2026-12-01: asked for, it plays to the end; `/speech` is
    /// its own HTTP stream): the output stays while it does.
    fn close_take(&self, st: &mut State, lost: Option<Notice>) {
        let took = st
            .capture
            .close(self.clock.now(), CaptureRefusal::NotReady)
            .is_some();
        // A system take's owner is told by the drop.
        let system = st.dictation.take().map(|d| d.system());
        if took || system.is_some() {
            let notice = lost.filter(|_| system == Some(false));
            self.show_take_ended(st, system.unwrap_or(false), notice);
        }
        // Silence, and release the output device while offline (energy); once a listen ends,
        // the gate's idle close releases it.
        if !st.listen.as_ref().is_some_and(Listening::active) {
            st.playback.link_down(self.clock.now());
        }
    }

    fn on_done(&self, st: &mut State, done: Done) {
        let Done {
            epoch,
            job,
            reply,
            too_large,
        } = done;
        if job.is_write() {
            st.writes = st.writes.saturating_sub(1);
        }
        if matches!(&job, Job::Vocab { shape, .. } if !shape.is_write()) {
            st.vocab_read = false;
        }
        if matches!(job, Job::Link { .. }) {
            st.link_read = false;
        }
        if epoch != st.epoch {
            if job.is_write() {
                Stats::inc(&self.stats.rest_stale_writes);
            }
            match job {
                Job::Answer { reply, .. } => {
                    let _ = reply.send(ApprovalOutcome::NotReady);
                }
                Job::Group { reply, .. } => {
                    let _ = reply.send(Err(fogar_ports::ipc::GroupFailure::NotReady));
                }
                Job::Alert { reply, .. } => {
                    let _ = reply.send(Err(ActionRefusal::NotReady));
                }
                _ => {}
            }
            return;
        }
        let class = reply.as_ref().map_or(HttpClass::Retry, |r| {
            classify_http(r.status, Some(r.body.as_slice()))
        });
        // No answer at all (our deadline, a cut connection): the gateway may have it.
        let code = if reply.is_none() {
            "unknown"
        } else {
            failure_code(class)
        };
        let ok = class == HttpClass::Ok;
        if matches!(job, Job::Groups) {
            self.on_groups_read(st, reply.as_ref());
            return;
        }
        if matches!(job, Job::Notices | Job::Automations) {
            let notices = matches!(job, Job::Notices);
            self.on_alerts_read(st, notices, reply.as_ref(), too_large, class);
            return;
        }
        // No preview (204), an older gateway (404) or GitHub's limit is no state, not a failure.
        if let Job::Link { reply: answer } = job {
            let _ = answer.send(links::state(reply.as_ref()));
            return;
        }
        // A vocabulary job counts its own failures below: a 404 on a delete, a 409, 422 or 429 is
        // the person's answer, not a REST failure.
        if !ok
            && !matches!(
                job,
                Job::Vocab { .. } | Job::Group { .. } | Job::Alert { .. }
            )
        {
            Stats::inc(&self.stats.rest_failures);
        }
        // A missing scope on a write is the account's (the gateway's `/me/vocabulary` writes need
        // `conversations:write`); on a vocabulary read it is not (the account may still write).
        // An approval's 403 is about that approval (high risk), not the account's write scope.
        // A rename or delete asks `manage`: its 403 says nothing of the account's write scope.
        if class == HttpClass::MissingScope
            && job.is_write()
            && !matches!(job, Job::Answer { .. } | Job::Group { manage: true, .. })
        {
            Stats::inc(&self.stats.writes_missing_scope);
            st.write_denied = true;
            self.publish_read_only(st);
        }
        if let Job::Vocab {
            shape,
            forget,
            reply: answer,
        } = job
        {
            let result = vocabulary::answer(shape, reply.as_ref());
            // A row the person deleted (or that was already gone) must not come back in a notice
            // that a later event merges: the notice drops it, and goes when it is empty.
            if let (Some((kind, id)), Ok(vocabulary::Reply::Deleted)) = (forget, &result)
                && self
                    .conv
                    .send_if_modified(|v| conversation::forget_learned(v, kind, id))
                && self.conv.borrow().learned.is_none()
            {
                st.learned_until = None;
            }
            if result.is_err() {
                Stats::inc(&self.stats.vocabulary_refused);
            }
            if result
                .as_ref()
                .is_err_and(|f| *f == fogar_ports::ipc::VocabularyFailure::NotReady)
            {
                Stats::inc(&self.stats.rest_failures);
            }
            let _ = answer.send(result);
            return;
        }
        if let Job::Answer { id, reply: answer } = job {
            self.on_answer(st, &id, reply.as_ref(), answer);
            return;
        }
        if let Job::Alert {
            action,
            id,
            reply: answer,
        } = job
        {
            let _ = answer.send(self.on_alert_action(st, action, &id, reply.as_ref(), class));
            return;
        }
        if let Job::Group { reply: answer, .. } = job {
            let result = groups::answer(reply.as_ref());
            if result == Err(fogar_ports::ipc::GroupFailure::NotReady) {
                Stats::inc(&self.stats.rest_failures);
            }
            // Done, or refused because the lists are not what the app saw: both are read again
            // (an event may never come: an older gateway, or a move only this account sees).
            if !matches!(
                result,
                Err(fogar_ports::ipc::GroupFailure::NotReady
                    | fogar_ports::ipc::GroupFailure::Unavailable)
            ) {
                self.refresh_list(st);
                self.refresh_groups(st);
            }
            let _ = answer.send(result);
            return;
        }
        if matches!(job, Job::Approvals) {
            self.on_approvals_read(st, reply.as_ref());
            return;
        }
        if matches!(job, Job::SystemState) {
            let status = reply.as_ref().map(|r| r.status);
            let body = reply.as_ref().filter(|_| ok).map(|r| r.body.as_slice());
            self.on_system_state(st, status, body, too_large);
            return;
        }
        // Read before the body is dropped: some refusals are answers (`not_pending`).
        let refusal = reply.as_ref().filter(|_| !ok).and_then(detail);
        let reply = reply.filter(|_| ok);
        match job {
            Job::Withdraw { reply: answer } => {
                let _ = answer.send(match (ok, class, refusal.as_deref()) {
                    // It already started (or went): nothing to quit, nothing changes (Sito).
                    (true, ..) | (_, _, Some("not_pending")) => Ok(()),
                    (_, HttpClass::MissingScope, _) => Err(ActionRefusal::MissingScope),
                    _ => Err(ActionRefusal::NotReady),
                });
            }
            Job::List => {
                st.list_in_flight = false;
                if let Some(list) = reply.as_ref().and_then(decode::<Vec<Conversation>>) {
                    st.list_missing = false;
                    self.store(|c| ((), c.set_list(&list)));
                    // No event says that a deletion failed after all: only the list does.
                    if st.online && list.iter().any(|c| c.deleting) {
                        st.list_at = Some(self.clock.now().saturating_add(UNKNOWN_REFRESH_EVERY));
                    }
                } else {
                    self.store(|c| ((), c.list_failed()));
                    // The person's conversations are not there: asked again until the list
                    // comes, slower after the first retry (or at once if it came but cannot be
                    // read). Offline, the next `Up` asks. Too large stays too large.
                    let after = if st.list_missing || ok {
                        UNKNOWN_REFRESH_EVERY
                    } else {
                        FETCH_RETRY_AFTER
                    };
                    // A refusal stays one too.
                    st.list_missing = !too_large && (ok || class == HttpClass::Retry);
                    if st.online && st.list_missing {
                        st.list_at = Some(self.clock.now().saturating_add(after));
                    }
                }
                if std::mem::take(&mut st.list_again) {
                    self.refresh_list(st);
                }
            }
            Job::Agents => {
                st.agents_in_flight = false;
                if let Some(a) = reply.as_ref().and_then(decode::<Agents>) {
                    self.conv
                        .send_if_modified(|v| conversation::set_agents(v, Some(&a)));
                } else {
                    st.agents_retry.failed(self.clock.now());
                }
                if std::mem::take(&mut st.agents_again) {
                    self.refresh_agents(st);
                }
            }
            Job::Older { conv } => {
                st.older_in_flight = None;
                let waiters = std::mem::take(&mut st.older_waiters);
                let answer = match reply.as_ref().and_then(decode::<History>) {
                    Some(h) => Ok(Box::new(conversation::older_page(&conv, h))),
                    None if class == HttpClass::MissingScope => Err(ActionRefusal::MissingScope),
                    None => Err(ActionRefusal::NotReady),
                };
                for w in waiters {
                    let _ = w.send(answer.clone());
                }
            }
            Job::Me => {
                st.me_in_flight = false;
                if std::mem::take(&mut st.me_stale) {
                    self.refresh_me(st);
                    return;
                }
                // Unknown scopes (an old gateway, an odd body) deny nothing.
                if let Some(me) = reply.as_ref().and_then(decode::<Me>) {
                    if !me.scopes.is_empty() {
                        st.write_denied = !me.scopes.contains(&Scope::ConversationsWrite);
                        self.publish_read_only(st);
                    }
                    self.on_me(st, &me);
                } else {
                    st.me_retry.failed(self.clock.now());
                }
                if std::mem::take(&mut st.me_again) && st.write_denied {
                    self.refresh_me(st);
                }
            }
            Job::UpdateMe => {
                let waiters = std::mem::take(&mut st.notify_waiters);
                let asked = st
                    .api
                    .as_ref()
                    .filter(|_| st.notify_on)
                    .map(|a| a.client_id.clone());
                // Done only when the reply names what was asked (T2-L3); otherwise the view
                // keeps what `/auth/me` said. `422 invalid_notify_device` (not one of the
                // person's devices now), offline or no answer: not done either.
                let me = reply
                    .as_ref()
                    .and_then(decode::<Me>)
                    .filter(|me| me.notify_client_id == asked);
                if let Some(me) = &me {
                    self.on_me(st, me);
                }
                let answer = if me.is_some() {
                    Ok(())
                } else {
                    Err(ActionRefusal::NotReady)
                };
                for w in waiters {
                    let _ = w.send(answer);
                }
            }
            Job::State { id, seq, messages } if seq == st.open_seq => {
                st.open_step = None;
                match reply.as_ref().and_then(decode::<ConversationState>) {
                    Some(state) => {
                        if let Some(m) = reply.as_ref().and_then(decode::<OpenedMessages>) {
                            let history = History {
                                conversation_id: id.clone(),
                                messages: m.messages,
                                has_more: m.has_more,
                            };
                            self.store(|c| {
                                let ok = c.on_state(&id, state) && c.on_history(&id, history);
                                ((), ok)
                            });
                            self.history_came(st);
                            return;
                        }
                        // Not a view change yet (the history comes next); the list may mark it.
                        if !self.store(|c| {
                            let ok = c.on_state(&id, state);
                            (ok, ok)
                        }) {
                            return;
                        }
                        self.ask_history(st, id, seq, HISTORY_LIMIT);
                    }
                    // The history did not fit with it: apart, where fewer can be asked.
                    None if too_large && messages => self.ask_state(st, id, seq, false),
                    None if too_large => {
                        self.store(|c| ((), c.open_failed()));
                        // The same body would be cut again: not every `REOPEN_AFTER`.
                        if st.online {
                            st.reopen_at =
                                Some(self.clock.now().saturating_add(REOPEN_TOO_LARGE_AFTER));
                        }
                    }
                    None => self.open_failed(st, class),
                }
            }
            Job::History { id, seq, limit } if seq == st.open_seq => {
                st.open_step = None;
                if reply.is_none() && too_large {
                    match conversation::smaller_history_limit(limit) {
                        Some(fewer) => self.ask_history(st, id, seq, fewer),
                        // Not even one message fits: shown without history, older pages
                        // still say there is more.
                        None => {
                            self.store(|c| {
                                let changed = c.on_history(
                                    &id,
                                    History {
                                        conversation_id: id.clone(),
                                        messages: Vec::new(),
                                        has_more: true,
                                    },
                                );
                                (changed, changed)
                            });
                        }
                    }
                    return;
                }
                match reply.as_ref().and_then(decode::<History>) {
                    Some(h) => {
                        self.store(|c| {
                            let changed = c.on_history(&id, h);
                            (changed, changed)
                        });
                        self.history_came(st);
                    }
                    None => self.open_failed(st, class),
                }
            }
            // Of another opening: what it shows was read after this was asked.
            Job::Files { seq, .. } if seq != st.open_seq => {}
            Job::Files { id, limit, .. } => {
                st.files.reading = None;
                if reply.is_none()
                    && too_large
                    && st.files.reads < FILES_READS
                    && let Some(fewer) = conversation::smaller_history_limit(limit)
                {
                    self.read_files(st, fewer);
                    return;
                }
                match reply.as_ref().and_then(decode::<History>) {
                    Some(h) => {
                        st.files.failed = !self.chat.borrow().has_awaited(&h);
                        self.store(|c| ((), c.on_files(&id, &h)));
                    }
                    None => st.files.failed = true,
                }
            }
            Job::Running { conv, last, seq } if seq == st.check_seq => {
                st.checking = false;
                match reply.as_ref().and_then(decode::<ConversationState>) {
                    Some(state) => self.store(|c| ((), c.on_check(&conv, &state))),
                    // Only a running turn (its text and steps) makes a state that long.
                    None if too_large => {}
                    // No answer, or not one we can read: what was last known stays, and it is
                    // asked again after the others.
                    None if ok || class == HttpClass::Retry => {
                        st.check_again.push_back((conv, last));
                    }
                    None => self.store(|c| ((), c.check_refused(&conv, last))),
                }
                self.next_check(st);
            }
            // Of an older resync: the newest one's round goes on.
            Job::Running { .. } => {
                st.checking = false;
                self.next_check(st);
            }
            // A newer open replaced it.
            Job::State { .. } | Job::History { .. } => {}
            Job::Send {
                conv,
                text,
                seen,
                take,
            } => {
                // Shown only in its own conversation (else counted in `rest_failures` only);
                // if it did arrive, its `message` replaces the failed entry.
                if reply.is_none() {
                    let code = refusal.as_deref().and_then(send_refusal).unwrap_or(code);
                    self.store(|c| {
                        let changed = c.send_failed_in(&conv, &text, code, seen);
                        (changed, changed)
                    });
                    // Dictated there and another open since: its words come back as the draft of
                    // that take, unless a newer one has the box.
                    if take == Some(st.take_seq) && self.open_id().as_deref() != Some(&*conv) {
                        self.conv
                            .send_if_modified(|v| conversation::draft(v, &text));
                    }
                }
            }
            Job::Create { text, seq } => {
                st.creating = false;
                match reply.as_ref().and_then(decode::<Conversation>) {
                    Some(conv) => {
                        // The person's text started it: the view switches to the new
                        // conversation, unless they asked for another (or «Nueva») meanwhile:
                        // what they are writing there is not for this one.
                        let opens = seq == st.open_seq;
                        let fx = self.store(|c| (c.created(&conv, opens), true));
                        if opens {
                            st.new_agent = None;
                            st.open_seq += 1;
                            // A take started while it was being created goes on in it.
                            if st.take_conv.is_none() {
                                st.take_conv = self.open_id();
                            }
                        }
                        // A list on its way may be from before it, and would take it out.
                        st.list_again |= st.list_in_flight;
                        self.effect(st, fx);
                    }
                    None => {
                        // Shown as a failed message only while nothing is open (opened
                        // meanwhile: counted in `rest_failures` only, never shown in another).
                        // The agent refusals say which (Review focus 5; no retry).
                        let code = match refusal.as_deref() {
                            Some(c @ ("agent_not_permitted" | "agent_not_available")) => {
                                // That agent will not do: the next create uses the default.
                                st.new_agent = None;
                                c
                            }
                            other => other.and_then(send_refusal).unwrap_or(code),
                        };
                        self.store(|c| {
                            c.create_failed();
                            let changed = c.open_id().is_none() && c.send_failed(&text, code);
                            ((), changed)
                        });
                    }
                }
            }
            // Handled above (`on_system_state`).
            Job::Cancel
            | Job::SystemState
            | Job::Groups
            | Job::Group { .. }
            | Job::Vocab { .. }
            | Job::Approvals
            | Job::Notices
            | Job::Automations
            | Job::Alert { .. }
            | Job::Link { .. }
            | Job::Answer { .. } => {}
        }
    }

    /// Who to ask for a voice; refused without a link, read-only, or during a take.
    fn may_listen(&self, st: &State) -> Result<Api, ActionRefusal> {
        if st.write_denied {
            return Err(ActionRefusal::MissingScope);
        }
        if st.capture.is_active() || st.dictation.is_some() {
            return Err(ActionRefusal::Busy);
        }
        st.api
            .clone()
            .filter(|_| st.online)
            .ok_or(ActionRefusal::NotReady)
    }

    /// «Escuchar»: a finished reply of the open conversation, as the view names it. Replaces the
    /// one being listened to. Refused without a link or that reply, read-only, or during a take.
    fn start_listen(
        &self,
        st: &mut State,
        conversation: String,
        turn_id: Option<String>,
        history_id: Option<String>,
        owner: oneshot::Receiver<Infallible>,
    ) -> Result<(), ActionRefusal> {
        let api = self.may_listen(st)?;
        let (live, hist, text) = self
            .chat
            .borrow()
            .finished_reply(&conversation, turn_id.as_deref(), history_id.as_deref())
            .ok_or(ActionRefusal::NotReady)?;
        let conv = PathId::new(&conversation).ok_or(ActionRefusal::NotReady)?;
        let source = match &hist {
            Some(h) => listen::Source::Call(HttpCall::Speech {
                id: conv,
                message: PathId::new(h).ok_or(ActionRefusal::NotReady)?,
            }),
            None => listen::Source::Find { conv, reply: text },
        };
        let what = Heard::Reply {
            conversation,
            turn_id: live,
            history_id: hist,
        };
        self.play(st, api, source, what, owner);
        Ok(())
    }

    /// Starts a listen in place of the one there is. The caller knows that what is heard is on
    /// screen.
    fn play(
        &self,
        st: &mut State,
        api: Api,
        source: listen::Source,
        what: Heard,
        owner: oneshot::Receiver<Infallible>,
    ) {
        self.stop_listen(st);
        st.listen_seq += 1;
        let seq = st.listen_seq;
        let task = listen::Task {
            clock: self.clock.clone(),
            http: self.http.clone(),
            addr: api.addr,
            token: api.token,
            source,
            seq,
            audio: st.listen_tx.clone(),
            http_timeout: self.cfg.http_timeout,
        };
        let task = st.listens.spawn(task.run(owner));
        // Pressing Listen (or `AlertShown`) is the confirmation that it is on screen: visible at once.
        let now = self.clock.now();
        let key = listen_key(seq);
        st.playback.follow(Some((&key, gate_seq(seq))), now);
        st.playback.visible(&key, now);
        st.listen = Some(Listening {
            seq,
            what,
            state: ListenState::Loading,
            ended: false,
            cut: false,
            task,
        });
        Stats::inc(&self.stats.listens_started);
        self.publish_listen(st);
    }

    /// Silence the reply being listened to (and forget a failed one shown).
    fn stop_listen(&self, st: &mut State) {
        if let Some(l) = st.listen.take() {
            // A cut stream still playing out has not been counted yet (`listen_tick` would).
            if l.cut && l.active() {
                Stats::inc(&self.stats.listens_failed);
            }
            l.task.abort();
            let now = self.clock.now();
            st.playback.stop(now);
            st.playback.follow(None, now);
            self.publish_listen(st);
        }
    }

    /// The conversation view says which reply is heard, the alerts which alert.
    fn publish_listen(&self, st: &mut State) {
        let l = st.listen.as_ref().and_then(|l| match &l.what {
            Heard::Reply {
                conversation,
                turn_id,
                history_id,
            } => Some(ListenView::new(
                conversation.clone(),
                turn_id.clone(),
                history_id.clone(),
                l.state,
            )),
            Heard::Alert { .. } => None,
        });
        self.conv
            .send_if_modified(|v| conversation::set_listen(v, l));
        self.publish_alerts(st);
    }

    fn on_listen_piece(&self, st: &mut State, seq: u64, piece: listen::Piece) {
        // The first thing to run after a sleep may be this.
        self.check_ringing(st);
        let Some(l) = st.listen.as_mut().filter(|l| l.seq == seq) else {
            return; // a replaced listen's late audio
        };
        let pcm = match piece {
            listen::Piece::Found(h) => {
                if let Heard::Reply { history_id, .. } = &mut l.what {
                    *history_id = Some(conversation::bounded(&h).to_owned());
                }
                self.publish_listen(st);
                return;
            }
            listen::Piece::Pcm(pcm) => pcm,
        };
        if !l.active() {
            return;
        }
        let first = l.state == ListenState::Loading;
        l.state = ListenState::Playing;
        st.playback.on_pcm(gate_seq(seq), &pcm, self.clock.now());
        if first {
            self.publish_listen(st);
        }
    }

    fn on_listen_end(&self, st: &mut State, seq: u64, out: listen::Outcome) {
        use listen::Outcome as O;
        if st.listen.as_ref().is_none_or(|l| l.seq != seq) {
            return;
        }
        let failed = match out {
            O::OwnerGone => {
                self.stop_listen(st);
                return;
            }
            O::Ended { sounded: true } => None,
            // Cut or stalled after some sound: what came plays out, counted then.
            O::Failed { sounded: true } => {
                if let Some(l) = st.listen.as_mut() {
                    l.cut = true;
                }
                None
            }
            O::Ended { sounded: false } | O::Failed { sounded: false } => Some(ListenState::Failed),
            O::Unavailable => Some(ListenState::Unavailable),
            O::NoVoice => Some(ListenState::NoVoice),
            O::MissingScope => {
                Stats::inc(&self.stats.writes_missing_scope);
                st.write_denied = true;
                self.publish_read_only(st);
                Some(ListenState::Failed)
            }
        };
        if let Some(state) = failed {
            Stats::inc(&self.stats.listens_failed);
            let now = self.clock.now();
            st.playback.stop(now);
            st.playback.follow(None, now);
            if let Some(l) = st.listen.as_mut() {
                l.state = state;
            }
            self.publish_listen(st);
        }
        if let Some(l) = st.listen.as_mut() {
            l.ended = true;
        }
    }

    /// A listened reply whose stream ended goes idle once all of it sounded; `Failed` if the
    /// output accepted none of it (no device, or it dropped everything).
    fn listen_tick(&self, st: &mut State) {
        let Some(l) = st.listen.as_ref() else {
            return;
        };
        let done = l.ended && l.active() && st.listen_rx.is_empty() && !st.playback.playing();
        if !done {
            return;
        }
        let heard = st.playback.played(&listen_key(l.seq));
        if l.cut || !heard {
            Stats::inc(&self.stats.listens_failed);
        }
        st.playback.follow(None, self.clock.now());
        if heard {
            st.listen = None;
        } else if let Some(l) = st.listen.as_mut() {
            l.state = ListenState::Failed;
        }
        self.publish_listen(st);
    }

    /// While the speaker is full and audio waits, look again soon (the read branch is off).
    fn listen_poll(&self, st: &State) -> Option<Mono> {
        (st.listen.is_some()
            && !st.listen_rx.is_empty()
            && st.playback.queued_samples() >= listen::AHEAD)
            .then(|| self.clock.now().saturating_add(listen::POLL))
    }

    /// History is back: a later loss of it may be read again (the guard is only for re-reads
    /// that bring none).
    fn history_came(&self, st: &mut State) {
        if self.chat.borrow().shows_history() {
            st.reread_seq = None;
        }
    }

    /// An open step failed: a gone conversation closes, anything else is tried again later.
    fn open_failed(&self, st: &mut State, class: HttpClass) {
        if class == HttpClass::Fatal {
            self.store(|c| ((), c.close()));
            self.refresh_list(st);
        } else {
            self.retry_open(st);
        }
    }
}

/// `/speech/dictation` closes a device without `conversations:write` with this (before the STT
/// check), like `/ws/stream` (`fogar_proto::close`).
const CLOSE_MISSING_SCOPE: u16 = 4011;

/// The alert whose voice started by itself and sounds or is about to, since when, and its state.
fn own_voice(l: &Listening) -> Option<(&str, (Mono, u64), ListenState)> {
    match &l.what {
        Heard::Alert { id, own: Some(at) } if l.active() => Some((id, *at, l.state)),
        _ => None,
    }
}

/// What the person is doing: recording, waiting for the take's transcript, or nothing.
fn activity(st: &State) -> UserActivity {
    if st.capture.is_active() {
        UserActivity::Recording
    } else if st.dictation.as_ref().is_some_and(|d| d.ended.is_some()) {
        UserActivity::Transcribing
    } else {
        UserActivity::Idle
    }
}

/// How the playback gate names a listen (the app never confirms it: pressing Listen did).
fn listen_key(seq: u64) -> String {
    format!("listen:{seq}")
}

fn gate_seq(seq: u64) -> u16 {
    u16::try_from(seq % 65_536).unwrap_or(0)
}

/// The gateway's own reason a message did not go, when the app has words for it (trying again
/// would not help, which is what the general ones say).
fn send_refusal(code: &str) -> Option<&str> {
    matches!(
        code,
        "agent_not_permitted"
            | "command_not_permitted"
            | "conversation_deleting"
            | "guest_not_allowed"
            | "orchestrator_isolation_unknown"
            | "orchestrator_not_isolated"
    )
    .then_some(code)
}

/// The code a failed post shows with.
fn failure_code(class: HttpClass) -> &'static str {
    match class {
        HttpClass::MissingScope => "missing_scope",
        HttpClass::Revoked => "not_authenticated",
        HttpClass::Fatal => "refused",
        HttpClass::Ok | HttpClass::Retry => "not_sent",
    }
}

#[cfg(test)]
mod tests;
