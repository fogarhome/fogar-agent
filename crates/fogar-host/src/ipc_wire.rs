//! The local UI wire format (ADR-0002, ADR-0004), shared by every OS's IPC adapter and the single
//! source for the Swift types (typeshare, S1): 4-byte big-endian length + one JSON object, at most
//! `MAX_FRAME_BYTES`, `"type"`-tagged, `deny_unknown_fields`, closed vocabulary.
//!
//! Sans-I/O: framing works on byte buffers; adapters own the socket and peer authentication.
//! Account passwords cross this layer once; in the agent the frame buffers holding them are
//! wiped (`take_frame`, `Zeroizing` bodies, pre-sized encode and read buffers) and so is the
//! decoded `WirePassword`. Known limit: serde_json's internal scratch for a string with escapes
//! is not wiped: a password containing `"`, `\` or a control character leaves one unwiped copy
//! in freed memory of the agent. The Swift app does not wipe at all: it gets a plain `String`
//! (and Foundation's buffers), which must never be printed or logged. The person's own session
//! token never crosses IPC. The relay's bodies (v24) do carry passwords up and new device keys
//! and pairing codes down: `WireGatewayText` and every buffer around it get the same care, and
//! the scratch limit above always applies to a body going up (JSON inside a JSON string).

use fogar_ports::{
    audio::MicPermission,
    gateway_http::GatewayOp,
    ipc::{
        AUTO_SILENCE_MS, AccountInfo, ActionRefusal, AlertKind, AlertView, ApprovalDecision,
        ApprovalKind, ApprovalOutcome, ApprovalResolution, ApprovalRisk, ApprovalView,
        ApprovalsView, AttachmentView, AutomationView, CaptureGesture, CaptureMode, CaptureRefusal,
        CaptureThen, ConversationList, ConversationSummary, ConversationView, Dictation,
        GatewayCandidate, GatewayFailure, GatewayInfo, GatewayText, GithubState, GroupFailure,
        GroupNames, IncompleteReason, IpcError, IpcRequest, IpcResponse, LearnedView, LinkPhase,
        ListState, ListenState, ListenView, LoginFailure, LoginForm, MAX_FRAME_BYTES, MessageState,
        MessageView, Notice, OlderPage, OrderOutcome, Outage, Password, PeerCheck, ProgressKind,
        ReplyFileView, RunningTurn, ServiceState, StatusReport, StepIo, StepState, StepView,
        SystemStateError, SystemStateUpdate, TextRefusal, TurnOutcome, TurnSource, TurnView,
        UserActivity, UserText, ViewEntry, VocabularyEntry, VocabularyFailure, VocabularyKind,
        VocabularyList, Weekday,
    },
};
use secrecy::zeroize::{Zeroize, Zeroizing};
use serde::{Deserialize, Serialize};

/// The account password on the wire. In the agent: redacted `Debug`, wiped on drop. In the
/// Swift app it is a plain `String` that is not wiped: never print or log it.
#[cfg_attr(typeshare, typeshare)]
#[derive(Serialize, Deserialize)]
#[serde(transparent)]
pub struct WirePassword(String);

impl std::fmt::Debug for WirePassword {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("<redacted>")
    }
}

impl Drop for WirePassword {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

// Shape rules (so `typeshare --lang=swift` can generate `Codable` types, ADR-0004): enums
// that carry data are adjacently tagged `{"type": ..., "data": {...}}` with one struct per
// variant; data-less variants are `{"type": ...}`; counters are `u64` sent as Swift `Int`.
// Changing any of this, or adding an enum value, is an IPC_VERSION bump (the Swift enums are
// closed). The golden JSON test below pins the shape.

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireHello {
    pub version: u32,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireLogin {
    pub address: String,
    pub username: String,
    pub password: WirePassword,
    /// v26, after `password_change_required`: the one the person chooses instead.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_password: Option<WirePassword>,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(
    tag = "type",
    content = "data",
    rename_all = "snake_case",
    deny_unknown_fields
)]
pub enum WireRequest {
    Hello(WireHello),
    Status,
    Subscribe,
    Discover,
    Login(WireLogin),
    Logout,
    Reconnect,
    SubscribeConversation,
    SendText(WireSendText),
    CaptureStart(WireCaptureStart),
    CaptureEnd(WireCaptureEnd),
    SetCaptureMode(WireSetCaptureMode),
    CancelTurn,
    RequestMicPermission,
    ListConversations,
    OpenConversation(WireOpen),
    NewConversation(WireNewConversation),
    Withdraw(WireWithdraw),
    LoadOlder(WireLoadOlder),
    SetNotifyDevice(WireSetNotifyDevice),
    Listen(WireListen),
    StopListening,
    WatchSystemState(WireWatchSystemState),
    ListVocabulary(WireListVocabulary),
    AddVocabularyTerm(WireAddTerm),
    AddVocabularyRule(WireAddRule),
    DeleteVocabulary(WireDeleteVocabulary),
    WatchApprovals,
    AnswerApproval(WireAnswerApproval),
    StepIo(WireStepIoRequest),
    CreateGroup(WireGroupName),
    MoveToGroup(WireMoveToGroup),
    RenameGroup(WireRenameGroup),
    DeleteGroup(WireGroupName),
    AskGithubState(WireGithubLink),
    WatchAlerts,
    AlertShown(WireAlertId),
    ListenAlert(WireAlertId),
    AlertSeen(WireAlertId),
    SnoozeAlert(WireAlertId),
    CancelAutomation(WireAlertId),
    ContinueOrder(WireAlertId),
    GatewayCall(WireGatewayCall),
    GatewayBody(WireGatewayBody),
    WatchActivity(WireWatchActivity),
}

// ---- the gateway's operations for the app's own screens (v24).

/// A JSON body, as text. In the agent: `Debug` shows its size, wiped on drop. It may carry a
/// password (up) or a device key or pairing code (down): the app never prints, logs or stores it.
#[cfg_attr(typeshare, typeshare)]
#[derive(Serialize, Deserialize)]
#[serde(transparent)]
pub struct WireGatewayText(String);

impl std::fmt::Debug for WireGatewayText {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "WireGatewayText({} B)", self.0.len())
    }
}

impl Drop for WireGatewayText {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

impl From<WireGatewayText> for GatewayText {
    fn from(mut w: WireGatewayText) -> Self {
        GatewayText::new(std::mem::take(&mut w.0))
    }
}

/// `gateway_call`. `id` only for the operations on one thing (a person, a device, an entity…);
/// for `voice_update` it is the `etag` of the last `voice` read; for `tool_calls` and
/// `house_activity`, optional, the `id` of the last row (the next page); for `home_term*` and
/// `home_rule*`, the home's (`home.id` of `me`). `sub` is the second id, only for
/// `device_tool_set` (the tool), `device_profile_set` and `device_profile_delete` (the profile),
/// `home_term_delete` and `home_rule_delete` (the row's `id`), and `message_file`
/// (`message/index`; its answer is the file in base64). `body` is JSON, at most 16 KiB, and
/// never goes with a read.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireGatewayCall {
    pub op: WireGatewayOp,
    pub id: Option<String>,
    pub sub: Option<String>,
    pub body: Option<WireGatewayText>,
}

/// `gateway_body` (v27): a piece of the JSON of the `message_send` just asked (which has no `body`),
/// cut anywhere between characters, at most 24 KiB each and 9 MiB together. Each one waits for a
/// `gateway_next`; the call's own answer comes after `last`, or before if it could not go on.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireGatewayBody {
    pub text: WireGatewayText,
    pub last: bool,
}

/// The closed list of operations (`fogar_ports::gateway_http::GatewayOp`): never a route.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireGatewayOp {
    Me,
    MeUpdate,
    MyDevices,
    MyDeviceDelete,
    MyPassword,
    ArchivedConversations,
    ConversationArchive,
    ConversationUnarchive,
    ConversationDelete,
    ConversationCreate,
    MessageSend,
    MessageFile,
    Users,
    UserCreate,
    UserUpdate,
    UserDelete,
    UserPassword,
    UserAgentRetry,
    AgentModels,
    Roles,
    RoleCreate,
    RoleUpdate,
    RoleDelete,
    Devices,
    Device,
    DeviceCreate,
    DeviceUpdate,
    DeviceDelete,
    DeviceRotateKey,
    DeviceProfiles,
    DeviceProfileSet,
    DeviceProfileDelete,
    DeviceToolSet,
    ToolFamilies,
    ToolFamilySet,
    ToolCalls,
    Pairings,
    PairingOpen,
    Pairing,
    PairingCancel,
    Home,
    HomeUpdate,
    Voice,
    VoiceUpdate,
    VoiceVerify,
    SystemRestart,
    Speech,
    Orchestrator,
    OrchestratorReconnect,
    OrchestratorAgents,
    Isolation,
    IsolationSet,
    Plugin,
    PluginCheck,
    PluginInstall,
    Access,
    ConversationAgents,
    House,
    HouseStream,
    HouseControls,
    HouseAction,
    HousePolicies,
    HousePolicySet,
    HousePolicyDelete,
    HouseActivity,
    DeviceSay,
    HomeTerms,
    HomeTermAdd,
    HomeTermDelete,
    HomeRules,
    HomeRuleAdd,
    HomeRuleDelete,
    Sessions,
    Session,
}

/// Both directions from one list; a name missing here does not compile.
macro_rules! gateway_ops {
    ($($op:ident)*) => {
        fn op_from_wire(op: WireGatewayOp) -> GatewayOp {
            match op { $(WireGatewayOp::$op => GatewayOp::$op,)* }
        }
        fn op_to_wire(op: GatewayOp) -> WireGatewayOp {
            match op { $(GatewayOp::$op => WireGatewayOp::$op,)* }
        }
        #[cfg(test)]
        const GATEWAY_OPS: &[GatewayOp] = &[$(GatewayOp::$op,)*];
    };
}
gateway_ops! {
    Me
    MeUpdate
    MyDevices
    MyDeviceDelete
    MyPassword
    ArchivedConversations
    ConversationArchive
    ConversationUnarchive
    ConversationDelete
    ConversationCreate
    MessageSend
    MessageFile
    Users
    UserCreate
    UserUpdate
    UserDelete
    UserPassword
    UserAgentRetry
    AgentModels
    Roles
    RoleCreate
    RoleUpdate
    RoleDelete
    Devices
    Device
    DeviceCreate
    DeviceUpdate
    DeviceDelete
    DeviceRotateKey
    DeviceProfiles
    DeviceProfileSet
    DeviceProfileDelete
    DeviceToolSet
    ToolFamilies
    ToolFamilySet
    ToolCalls
    Pairings
    PairingOpen
    Pairing
    PairingCancel
    Home
    HomeUpdate
    Voice
    VoiceUpdate
    VoiceVerify
    SystemRestart
    Speech
    Orchestrator
    OrchestratorReconnect
    OrchestratorAgents
    Isolation
    IsolationSet
    Plugin
    PluginCheck
    PluginInstall
    Access
    ConversationAgents
    House
    HouseStream
    HouseControls
    HouseAction
    HousePolicies
    HousePolicySet
    HousePolicyDelete
    HouseActivity
    DeviceSay
    HomeTerms
    HomeTermAdd
    HomeTermDelete
    HomeRules
    HomeRuleAdd
    HomeRuleDelete
    Sessions
    Session
}

/// `gateway_part`: the gateway's status (the same in every part, also for an error) and a piece
/// of its body, at most 24 KiB and never a split character. Join them until `last`.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireGatewayPart {
    pub status: u16,
    pub text: WireGatewayText,
    pub last: bool,
}

/// `gateway_failed`: the gateway gave no (whole) answer; throw away any part received. A write
/// ended by `offline`, `timeout` or `too_large` may have happened: do not repeat it.
/// With `invalid`, `busy` or `insecure` (a secret, and Tailscale does not vouch for the address)
/// nothing was sent.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireGatewayFailed {
    pub reason: WireGatewayFailure,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireGatewayFailure {
    Offline,
    Timeout,
    TooLarge,
    Invalid,
    Busy,
    Insecure,
}

fn gateway_failure_to_wire(f: GatewayFailure) -> WireGatewayFailure {
    match f {
        GatewayFailure::Timeout => WireGatewayFailure::Timeout,
        GatewayFailure::TooLarge => WireGatewayFailure::TooLarge,
        GatewayFailure::Invalid => WireGatewayFailure::Invalid,
        GatewayFailure::Busy => WireGatewayFailure::Busy,
        GatewayFailure::Insecure => WireGatewayFailure::Insecure,
        // `Offline`, and any later one: no answer, and the call may have happened.
        _ => WireGatewayFailure::Offline,
    }
}

fn gateway_failure_from_wire(f: WireGatewayFailure) -> GatewayFailure {
    match f {
        WireGatewayFailure::Offline => GatewayFailure::Offline,
        WireGatewayFailure::Timeout => GatewayFailure::Timeout,
        WireGatewayFailure::TooLarge => GatewayFailure::TooLarge,
        WireGatewayFailure::Invalid => GatewayFailure::Invalid,
        WireGatewayFailure::Busy => GatewayFailure::Busy,
        WireGatewayFailure::Insecure => GatewayFailure::Insecure,
    }
}

// ---- a GitHub link's state (v17). Owner and repo are what the person reads: `Debug` hides them.

/// `ask_github_state`: a pull request (`pull`) or issue of a public repo, by its parts.
#[cfg_attr(typeshare, typeshare)]
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireGithubLink {
    pub owner: String,
    pub repo: String,
    pub pull: bool,
    pub number: u32,
}

impl std::fmt::Debug for WireGithubLink {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "WireGithubLink(pull: {}, #{})", self.pull, self.number)
    }
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireGithubState {
    Open,
    Draft,
    Merged,
    Closed,
}

/// `github_state`: `state: null` = none known (private, missing, an older gateway, offline).
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireGithubStateIs {
    pub state: Option<WireGithubState>,
}

// ---- timers, reminders and their alerts (v20). Texts are the person's: `Debug` shows sizes.
// Times are ms since 1970 on this Mac's clock.

/// The alert, or the timer or reminder, a request is about.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAlertId {
    pub id: String,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireAlertKind {
    Timer,
    Reminder,
    Order,
}

/// How an order's run ended, or what holds it (v22).
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireOrderOutcome {
    Done,
    Failed,
    Unconfirmed,
    Waiting,
    Paused,
    Limit,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireWeekday {
    Mon,
    Tue,
    Wed,
    Thu,
    Fri,
    Sat,
    Sun,
}

/// Something whose time came and nobody has seen. `ring`: it rings on this Mac (bring it forward)
/// until `ring_until_ms` (`null`: until seen); else it only waits in the list. `voice`: what its
/// voice is doing, `null` = nothing. `outcome`: an order's, `null` = not one, or not known.
/// `sticky`: it stays on screen until dismissed.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAlert {
    pub id: String,
    pub kind: WireAlertKind,
    pub text: Option<String>,
    #[cfg_attr(typeshare, typeshare(serialized_as = "Int"))]
    pub due_ms: u64,
    pub late: bool,
    pub ring: bool,
    #[cfg_attr(typeshare, typeshare(serialized_as = "Option<Int>"))]
    pub ring_until_ms: Option<u64>,
    pub home: bool,
    pub conversation: Option<String>,
    pub voice: Option<WireListenState>,
    pub outcome: Option<WireOrderOutcome>,
    pub sticky: bool,
}

impl std::fmt::Debug for WireAlert {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let text = self.text.as_ref().map(String::len);
        write!(
            f,
            "WireAlert({}, {:?}, text {text:?} B)",
            self.id, self.kind
        )
    }
}

/// `alerts: null` = this gateway has no timers, or not known yet: hide the feature.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAlerts {
    pub alerts: Option<Vec<WireAlert>>,
}

/// An active timer or reminder; `days` empty = once.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAutomation {
    pub id: String,
    pub kind: WireAlertKind,
    pub text: Option<String>,
    #[cfg_attr(typeshare, typeshare(serialized_as = "Int"))]
    pub next_ms: u64,
    pub duration_s: Option<u32>,
    pub days: Vec<WireWeekday>,
    pub home: bool,
}

impl std::fmt::Debug for WireAutomation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let text = self.text.as_ref().map(String::len);
        write!(
            f,
            "WireAutomation({}, {:?}, text {text:?} B)",
            self.id, self.kind
        )
    }
}

/// The active timers and reminders, soonest first; `null` as in `WireAlerts`.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAutomations {
    pub automations: Option<Vec<WireAutomation>>,
}

// ---- conversation groups (v15, gateway 5.18 §14). Names are people's words: `Debug` shows
// sizes. ----

/// `create_group` / `delete_group`: one group name.
#[cfg_attr(typeshare, typeshare)]
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireGroupName {
    pub name: String,
}

impl std::fmt::Debug for WireGroupName {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "WireGroupName({} B)", self.name.len())
    }
}

/// `move_to_group`: a conversation of the list into `group`, or out of any (`null`).
#[cfg_attr(typeshare, typeshare)]
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireMoveToGroup {
    pub id: String,
    pub group: Option<String>,
}

impl std::fmt::Debug for WireMoveToGroup {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let g = self.group.as_ref().map(String::len);
        write!(f, "WireMoveToGroup({}, {g:?} B)", self.id)
    }
}

/// `rename_group`: the group as the list names it, and its new name.
#[cfg_attr(typeshare, typeshare)]
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireRenameGroup {
    pub name: String,
    pub to: String,
}

impl std::fmt::Debug for WireRenameGroup {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireRenameGroup({} B, {} B)",
            self.name.len(),
            self.to.len()
        )
    }
}

/// The group catalogue in OpenClaw's order; `groups: null` = this gateway has no groups (or not
/// known yet): the app hides them.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireConversationGroups {
    pub groups: Option<Vec<String>>,
}

impl std::fmt::Debug for WireConversationGroups {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let n = self.groups.as_ref().map(Vec::len);
        write!(f, "WireConversationGroups({n:?})")
    }
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireGroupFailure {
    Invalid,
    NotFound,
    Exists,
    TooMany,
    Forbidden,
    Unavailable,
    NotReady,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireGroupRefused {
    pub reason: WireGroupFailure,
}

// ---- turn steps (v13): the commands the agent ran and what they printed (user content). ----

/// `step_io`: the input and output of step `step` of turn `turn` (a `turn_id` or a
/// `history_id`) of the open conversation.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireStepIoRequest {
    pub turn: String,
    pub step: u32,
}

/// `running` once its turn has an `outcome`: it never finished.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireStepState {
    Running,
    Done,
    Failed,
}

/// One step of a turn, folded at `at` (UTF-16 units into `WireTurn::reply`; clamp it).
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireStep {
    pub step: u32,
    pub name: Option<String>,
    pub state: WireStepState,
    pub ms: Option<u32>,
    pub detail: Option<String>,
    pub at: u32,
    /// `step_io` can answer.
    pub io: bool,
}

impl std::fmt::Debug for WireStep {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireStep({}, {:?}, detail {} B)",
            self.step,
            self.state,
            self.detail.as_ref().map_or(0, String::len)
        )
    }
}

/// Answer to `step_io`. `found` false: not kept (all else empty). Plain text, never markup.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireStepIo {
    pub turn: String,
    pub step: u32,
    pub found: bool,
    pub detail: Option<String>,
    pub input: Option<String>,
    pub output: Option<String>,
    /// Not the whole original: cut to its bound or hidden characters written out.
    pub cut: bool,
}

impl std::fmt::Debug for WireStepIo {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireStepIo({}, {}, found {}, {} B in, {} B out)",
            self.turn,
            self.step,
            self.found,
            self.input.as_ref().map_or(0, String::len),
            self.output.as_ref().map_or(0, String::len)
        )
    }
}

// ---- approvals (v10): user content (the commands OpenClaw asks to run). ----

/// `answer_approval`: approve (`true`) or deny the approval `id`.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAnswerApproval {
    pub id: String,
    pub approve: bool,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireApprovalKind {
    Exec,
    Plugin,
    Other,
}

/// `high`: only an administrator may approve it.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireApprovalRisk {
    Normal,
    High,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireApprovalDecision {
    Approved,
    Denied,
    Expired,
    Resolved,
}

/// A closed approval: how, and who answered (`"OpenClaw"` when approved there; `null` for a deny
/// or expiry in OpenClaw, or the machine).
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireApprovalResolution {
    pub decision: WireApprovalDecision,
    pub by: Option<String>,
}

impl std::fmt::Debug for WireApprovalResolution {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let by = self.by.as_ref().map(String::len);
        write!(
            f,
            "WireApprovalResolution({:?}, by {by:?} B)",
            self.decision
        )
    }
}

/// One approval. `title` and `summary` are plain text. `cut`: the agent cut the title or summary
/// to fit the frame; that flag is the signal, not a trailing «…» (which may also be the
/// gateway's own cut or genuine text). Never offer «Aprobar» for an `exec` whose `cut` is true or
/// whose summary ends in «…». `resolved` is `null` while pending.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireApproval {
    pub id: String,
    pub conversation: String,
    pub kind: WireApprovalKind,
    pub title: String,
    pub summary: String,
    pub risk: WireApprovalRisk,
    pub expires_at: Option<String>,
    pub resolved: Option<WireApprovalResolution>,
    pub cut: bool,
}

impl std::fmt::Debug for WireApproval {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireApproval({}, {:?}, {:?}, title {} B, summary {} B, {:?}, cut {})",
            self.id,
            self.kind,
            self.risk,
            self.title.len(),
            self.summary.len(),
            self.resolved,
            self.cut
        )
    }
}

/// The approvals, oldest first. `can_approve_high`: `null` while not known.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireApprovals {
    pub items: Vec<WireApproval>,
    pub can_approve_high: Option<bool>,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireApprovalOutcome {
    Done,
    AlreadyResolved,
    Gone,
    Forbidden,
    Retry,
    NotReady,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireApprovalAnswered {
    pub outcome: WireApprovalOutcome,
}

// ---- the person's speech vocabulary (v12) ----

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireVocabularyKind {
    Term,
    Rule,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireListVocabulary {
    pub kind: WireVocabularyKind,
}

/// `add_vocabulary_term`: the word the person typed. `Debug` shows its size.
#[cfg_attr(typeshare, typeshare)]
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAddTerm {
    pub term: String,
}

impl std::fmt::Debug for WireAddTerm {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "WireAddTerm({} B)", self.term.len())
    }
}

/// `add_vocabulary_rule`: what the person typed. `Debug` shows sizes.
#[cfg_attr(typeshare, typeshare)]
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAddRule {
    pub from: String,
    pub to: String,
}

impl std::fmt::Debug for WireAddRule {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "WireAddRule({} B, {} B)", self.from.len(), self.to.len())
    }
}

/// `delete_vocabulary`: a row of the list by the id the list gave.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireDeleteVocabulary {
    pub kind: WireVocabularyKind,
    #[cfg_attr(typeshare, typeshare(serialized_as = "Int"))]
    pub id: u64,
}

/// A word (`kind: term`: `term` set) or a rule (`kind: rule`: `from` and `to` set); the other
/// fields are `null`. `learned`: the gateway learned it, the person did not add it.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireVocabularyEntry {
    pub kind: WireVocabularyKind,
    #[cfg_attr(typeshare, typeshare(serialized_as = "Int"))]
    pub id: u64,
    pub term: Option<String>,
    pub from: Option<String>,
    pub to: Option<String>,
    pub learned: bool,
}

impl std::fmt::Debug for WireVocabularyEntry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "WireVocabularyEntry({:?}, {})", self.kind, self.id)
    }
}

/// `vocabulary_list`: the rows of one list.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireVocabularyList {
    pub kind: WireVocabularyKind,
    pub entries: Vec<WireVocabularyEntry>,
}

impl std::fmt::Debug for WireVocabularyList {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireVocabularyList({:?}, {} entries)",
            self.kind,
            self.entries.len()
        )
    }
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireVocabularyFailure {
    Unsupported,
    PersonRequired,
    TooManyWrites,
    Full,
    Conflict,
    Invalid,
    MissingScope,
    NotReady,
    Busy,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireVocabularyRefused {
    pub reason: WireVocabularyFailure,
}

/// What the gateway last learned (v12): `seq` grows with every event, so the app shows each
/// once.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireLearned {
    #[cfg_attr(typeshare, typeshare(serialized_as = "Int"))]
    pub seq: u64,
    pub entries: Vec<WireVocabularyEntry>,
}

impl std::fmt::Debug for WireLearned {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireLearned({}, {} entries)",
            self.seq,
            self.entries.len()
        )
    }
}

// ---- the home's state for administrators (v9) ----

/// `watch_system_state` (request) and `system_state_watch` (its answer).
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireWatchSystemState {
    pub on: bool,
}

// ---- the turns running in every conversation (v24) ----

/// `watch_activity` (request) and `activity_watch` (its answer).
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireWatchActivity {
    pub on: bool,
}

/// A turn running now in `conversation`, open or not. `since_ms`: when the agent saw it start
/// (ms since 1970, this Mac's clock), `null` = it was already running when the agent learned of
/// it. `progress: null` = nothing said yet, or the reply's text is arriving. `steps`: the latest,
/// in start order, always with `at` 0 and `io` false (`step_io` only answers for the open
/// conversation); `steps_left_out`: how many older ones are not here.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireRunningTurn {
    pub conversation: String,
    pub turn_id: String,
    #[cfg_attr(typeshare, typeshare(serialized_as = "Option<Int>"))]
    pub since_ms: Option<u64>,
    pub progress: Option<WireProgress>,
    pub tool: Option<String>,
    pub steps: Vec<WireStep>,
    pub steps_left_out: u32,
}

/// `activity`: every running turn the agent knows, the one that started last at the end. It
/// replaces the one before; empty = nothing runs.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireRunningTurns {
    pub turns: Vec<WireRunningTurn>,
}

/// `too_large`: did not fit one frame; `unavailable`: no answer, 5xx or an odd body (both: the
/// next read tries again); `forbidden`: 401/403 or no longer allowed, the watch
/// stopped.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireSystemStateError {
    TooLarge,
    Unavailable,
    Forbidden,
}

/// One read of `/system/state`: exactly one of `json` (the gateway's JSON object as text, to
/// be parsed again by the app) and `error` is set.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireSystemState {
    pub json: Option<String>,
    pub error: Option<WireSystemStateError>,
}

impl std::fmt::Debug for WireSystemState {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let len = self.json.as_ref().map(String::len);
        write!(f, "WireSystemState({len:?} B, {:?})", self.error)
    }
}

/// Who is signed in (v9), from the last `/auth/me`.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAccount {
    pub display_name: String,
    pub username: String,
    /// `owner`, `admin`, `member` (may grow).
    pub role: String,
    /// The home's name; empty when none.
    pub home: String,
    /// May watch `/system/state`.
    pub admin: bool,
    /// What the person may see and do (`house.view`, `people`…; may grow). Empty with a gateway
    /// that does not send them.
    pub permissions: Vec<String>,
}

impl std::fmt::Debug for WireAccount {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "WireAccount({}, admin {})", self.role, self.admin)
    }
}

// ---- conversation (v4): user content. Redacted `Debug` on everything that holds text. ----

#[cfg_attr(typeshare, typeshare)]
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireSendText {
    pub text: String,
    /// «Enviar ya» (v7); absent = false.
    #[serde(default)]
    pub interrupt: bool,
}

impl std::fmt::Debug for WireSendText {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireSendText({} B, interrupt {})",
            self.text.len(),
            self.interrupt
        )
    }
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireNewConversation {
    /// `null` or absent: the gateway's default.
    pub agent: Option<String>,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireWithdraw {
    pub message_id: String,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireSetNotifyDevice {
    pub on: bool,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireLoadOlder {
    /// A page's `next`; `null` or absent: from the view's `older_from`.
    pub before: Option<String>,
}

/// «Escuchar» (v8): the reply named as the view names it (`history_id` wins when both).
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireListen {
    pub conversation: String,
    pub turn_id: Option<String>,
    pub history_id: Option<String>,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireListenState {
    Loading,
    Playing,
    Unavailable,
    NoVoice,
    Failed,
}

/// The reply being listened to (v8): its conversation (not necessarily the open one: it plays
/// on when another is opened) and its entry's ids there.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireListenView {
    pub conversation: String,
    pub turn_id: Option<String>,
    pub history_id: Option<String>,
    pub state: WireListenState,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireGesture {
    Hold,
    Toggle,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireCaptureStart {
    pub gesture: WireGesture,
    pub mode: WireCaptureMode,
    pub then: WireThen,
}

/// How a take ends (v11). `auto`'s silence is checked against `AUTO_SILENCE_MS`.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "type",
    content = "data",
    rename_all = "snake_case",
    deny_unknown_fields
)]
pub enum WireCaptureMode {
    Hold,
    Auto(WireAutoMode),
    HandsFree,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAutoMode {
    pub silence_ms: u16,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireSetCaptureMode {
    pub mode: WireCaptureMode,
}

/// The voice level of the open take, 0-255 (v11).
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireCaptureLevel {
    pub level: u8,
}

/// A `deliver` take's transcript (v11): user content, never logged.
#[cfg_attr(typeshare, typeshare)]
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireDictated {
    pub text: String,
    pub partial: bool,
    /// Words were lost or cut, and why (v19).
    pub incomplete: Option<WireIncompleteReason>,
}

impl std::fmt::Debug for WireDictated {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireDictated({} B, partial: {}, incomplete: {:?})",
            self.text.len(),
            self.partial,
            self.incomplete
        )
    }
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireThen {
    Send,
    Review,
    Discard,
    Deliver,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireCaptureEnd {
    pub then: WireThen,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireOpen {
    pub id: String,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireCaptureRefusal {
    NotSubscribed,
    PermissionNotDetermined,
    PermissionDenied,
    NoMicrophone,
    NotReady,
    NoTranscriber,
    Busy,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireCaptureRefused {
    pub reason: WireCaptureRefusal,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireTextRefusal {
    Empty,
    TooLong,
    NotReady,
    Recording,
    MissingScope,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireTextRefused {
    pub reason: WireTextRefusal,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireActionRefusal {
    AgentNotAllowed,
    NotReady,
    Busy,
    MissingScope,
    NoHistoryId,
    LimitReached,
    NotWaiting,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireActionRefused {
    pub reason: WireActionRefusal,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireMic {
    Granted,
    Denied,
    NotDetermined,
    Restricted,
    Unknown,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireMicPermission {
    pub state: WireMic,
}

/// `reconnecting` (v9): only `WireStatus::orchestrator` uses it.
#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireService {
    Unknown,
    Up,
    Degraded,
    Down,
    Reconnecting,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireActivity {
    Idle,
    Recording,
    Transcribing,
    AwaitingReply,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "type",
    content = "data",
    rename_all = "snake_case",
    deny_unknown_fields
)]
pub enum WireNotice {
    SilenceCut,
    SafetyCut,
    /// Words were lost or cut (v19).
    Incomplete(WireIncomplete),
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireIncomplete {
    pub reason: WireIncompleteReason,
    /// What was heard is in the draft; otherwise nothing is.
    pub has_text: bool,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireIncompleteReason {
    PhraseLost,
    PhraseTruncated,
    NoFinal,
    SpeechOff,
    Replaced,
    SttFailed,
    Other,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireSource {
    Mine,
    Push,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireProgress {
    Preparing,
    Thinking,
    Tool,
    Working,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireOutcome {
    Done,
    Cancelled,
    Interrupted,
    Replaced,
    Timeout,
    Error,
    Closed,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireTurn {
    pub turn_id: String,
    pub source: WireSource,
    pub by_name: Option<String>,
    pub by_self: bool,
    pub reply: String,
    pub progress: Option<WireProgress>,
    pub tool: Option<String>,
    pub outcome: Option<WireOutcome>,
    pub error_code: Option<String>,
    /// From history: its id (v7).
    pub history_id: Option<String>,
    /// Its steps (v13), in start order.
    pub steps: Vec<WireStep>,
    /// The files of the reply (v28), at most 8; with some, `reply` may be empty.
    pub files: Vec<WireReplyFile>,
    /// How many more it has that are not in `files`: at least these (the agent keeps 200 at most).
    pub files_left_out: u32,
}

impl std::fmt::Debug for WireTurn {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireTurn({}, reply {} B, {} steps, {} files)",
            self.turn_id,
            self.reply.len(),
            self.steps.len(),
            self.files.len()
        )
    }
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireMessageState {
    Pending,
    Delivered,
    Past,
    Failed,
}

/// A file or a picture of a message (v27); its bytes, with `message_file`.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireAttachment {
    pub index: u32,
    /// A person's words: never printed.
    pub name: String,
    pub mime: String,
    /// Bytes; 0: not known.
    pub size: u32,
    pub width: Option<u32>,
    pub height: Option<u32>,
}

impl std::fmt::Debug for WireAttachment {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "WireAttachment({}, {} B)", self.index, self.size)
    }
}

/// A file of a reply (v28); its bytes, with `message_file` and the sub `message_id/index`.
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireReplyFile {
    /// The message it is in (a turn may leave files in several); null: not known.
    pub message_id: Option<String>,
    /// Null: there is nothing to ask for, and `error` says why.
    pub index: Option<u32>,
    /// It may say what the person asked for: never printed.
    pub name: String,
    pub mime: String,
    /// Bytes; 0: not known.
    pub size: u32,
    pub width: Option<u32>,
    pub height: Option<u32>,
    /// Why its bytes cannot be had: the gateway's code, an open list (one not known reads as
    /// `attachment_not_delivered`). `attachment_pending`: it is on its way.
    pub error: Option<String>,
}

impl std::fmt::Debug for WireReplyFile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireReplyFile({:?}/{:?}, {} B, {:?})",
            self.message_id, self.index, self.size, self.error
        )
    }
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireMessage {
    pub id: String,
    pub text: String,
    pub mine: bool,
    pub from_name: Option<String>,
    pub state: WireMessageState,
    pub error_code: Option<String>,
    /// From history: its id (v7).
    pub history_id: Option<String>,
    /// v27, at most 8; with some, `text` may be empty.
    pub attachments: Vec<WireAttachment>,
}

impl std::fmt::Debug for WireMessage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "WireMessage({:?}, {} B)", self.state, self.text.len())
    }
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "type",
    content = "data",
    rename_all = "snake_case",
    deny_unknown_fields
)]
pub enum WireEntry {
    Message(WireMessage),
    Turn(WireTurn),
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireConversation {
    pub id: Option<String>,
    pub activity: WireActivity,
    pub live: String,
    pub draft: Option<String>,
    pub entries: Vec<WireEntry>,
    /// Whether the history of `id` came (v18); a conversation being read is not an empty one.
    pub state: WireListState,
    pub mic: WireMic,
    pub transcriber: WireService,
    pub notice: Option<WireNotice>,
    pub read_only: bool,
    pub agents: Vec<String>,
    pub default_agent: Option<String>,
    pub notify_device: Option<bool>,
    pub has_older: bool,
    pub older_from: Option<String>,
    /// The reply being listened to (v8), in any conversation (not only `id`); `null` = none.
    pub listen: Option<WireListenView>,
    /// What the gateway last learned of the person's vocabulary (v12); `null` = nothing yet.
    pub learned: Option<WireLearned>,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireOlderPage {
    pub conversation: String,
    pub entries: Vec<WireEntry>,
    pub has_more: bool,
    pub next: Option<String>,
}

impl std::fmt::Debug for WireOlderPage {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireOlderPage({}, {} entries, has_more {})",
            self.conversation,
            self.entries.len(),
            self.has_more
        )
    }
}

impl std::fmt::Debug for WireConversation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireConversation({:?}, {} entries, live {} B)",
            self.activity,
            self.entries.len(),
            self.live.len()
        )
    }
}

/// What changed in the conversation since the connection's previous `conversation` or
/// `conversation_patch` (v23). The new entries are `old[drop .. drop + keep]`, then `append` is
/// added to the `reply` of the last of them (always a turn), then `tail` follows. A reader that
/// cannot apply it exactly (wrong `seq`, a range or `count` that does not match, `append` on a
/// message) keeps what it shows and asks for the whole view again (`subscribe_conversation`).
#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireConversationPatch {
    /// The previous one's plus 1; the first after a `conversation` is 1.
    pub seq: u32,
    /// Every field but `entries` (sent empty), when any of them changed.
    pub head: Option<WireConversation>,
    pub drop: u32,
    pub keep: u32,
    pub append: Option<String>,
    pub tail: Vec<WireEntry>,
    /// How many entries there are after applying it.
    pub count: u32,
}

impl std::fmt::Debug for WireConversationPatch {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "WireConversationPatch(#{}, head {}, drop {}, keep {}, append {} B, tail {}, count {})",
            self.seq,
            self.head.is_some(),
            self.drop,
            self.keep,
            self.append.as_ref().map_or(0, String::len),
            self.tail.len(),
            self.count
        )
    }
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireSummary {
    pub id: String,
    pub title: Option<String>,
    pub private: bool,
    pub last_turn_at: Option<String>,
    pub running: bool,
    /// v15: its group as the agent shows it; `null` = none.
    pub group: Option<String>,
    /// v24: the agent that answers in it, named as in `agents`.
    pub agent: Option<String>,
    /// v24: the name of the device it was started from.
    pub device: Option<String>,
    /// v26: being deleted; it takes no message.
    pub deleting: bool,
}

impl std::fmt::Debug for WireSummary {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "WireSummary({}, running {})", self.id, self.running)
    }
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireConversations {
    pub conversations: Vec<WireSummary>,
    pub state: WireListState,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireListState {
    Loading,
    Failed,
    Ready,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WirePhase {
    NotPaired,
    Connecting,
    Ready,
    Reconnecting,
    Parked,
    Stopping,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WirePeerCheck {
    UidOnly,
    SameSigner,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WireLoginFailure {
    BadAddress,
    NeedsSecureAddress,
    BadCredentialsInput,
    Unreachable,
    NotAGateway,
    InvalidCredentials,
    InsecureTransport,
    TooManyAttempts,
    GatewayError,
    StorageFailed,
    AlreadySignedIn,
    Busy,
    PasswordChangeRequired,
    PasswordChangeOnDevice,
    PasswordUnchanged,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireGateway {
    pub address: String,
    pub name: String,
    pub version: String,
    pub client_name: String,
    pub user: String,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireCandidate {
    pub address: String,
    pub name: String,
    pub version: String,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireStatus {
    pub link: String,
    pub phase: WirePhase,
    pub gateway: Option<WireGateway>,
    #[cfg_attr(typeshare, typeshare(serialized_as = "Int"))]
    pub sessions: u64,
    #[cfg_attr(typeshare, typeshare(serialized_as = "Int"))]
    pub turns_completed: u64,
    pub boot_mode: String,
    pub peer_check: WirePeerCheck,
    pub transcriber: WireService,
    pub tts: WireService,
    pub read_only: bool,
    /// v9: `null` until `/auth/me` answered.
    pub account: Option<WireAccount>,
    /// v9: OpenClaw (`up`, `reconnecting`, `down`), `unknown` while nobody watches the state.
    pub orchestrator: WireService,
    /// v24: the last times without the gateway that are over, newest first.
    pub outages: Vec<WireOutage>,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireOutage {
    /// ms since 1970 on this Mac's clock.
    #[cfg_attr(typeshare, typeshare(serialized_as = "Int"))]
    pub at_ms: u64,
    /// Not counting while the Mac slept.
    #[cfg_attr(typeshare, typeshare(serialized_as = "Int"))]
    pub secs: u64,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireRefused {
    pub reason: String,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireDiscovered {
    pub gateways: Vec<WireCandidate>,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireLoginFailed {
    pub reason: WireLoginFailure,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WireLoggedOut {
    pub gateway_reached: bool,
}

#[cfg_attr(typeshare, typeshare)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(
    tag = "type",
    content = "data",
    rename_all = "snake_case",
    deny_unknown_fields
)]
pub enum WireResponse {
    Hello(WireHello),
    Status(WireStatus),
    Refused(WireRefused),
    Subscribed,
    Event(WireStatus),
    Discovered(WireDiscovered),
    LoggedIn(WireGateway),
    LoginFailed(WireLoginFailed),
    LoggedOut(WireLoggedOut),
    Reconnecting,
    ConversationSubscribed,
    Conversation(WireConversation),
    ConversationPatch(WireConversationPatch),
    CaptureStarted,
    CaptureRefused(WireCaptureRefused),
    CaptureEnded,
    CaptureModeSet,
    CaptureLevel(WireCaptureLevel),
    Dictated(WireDictated),
    TextAccepted,
    TextRefused(WireTextRefused),
    TurnCancelSent,
    TurnCancelNotReady,
    MicPermission(WireMicPermission),
    ListSubscribed,
    Conversations(WireConversations),
    ConversationOpened,
    Withdrawn,
    OlderPage(WireOlderPage),
    NotifyDeviceSet,
    ActionRefused(WireActionRefused),
    ListenStarted,
    ListenStopped,
    SystemStateWatch(WireWatchSystemState),
    SystemState(WireSystemState),
    ActivityWatch(WireWatchActivity),
    Activity(WireRunningTurns),
    VocabularyList(WireVocabularyList),
    VocabularyAdded(WireVocabularyEntry),
    VocabularyDeleted,
    VocabularyRefused(WireVocabularyRefused),
    ApprovalsSubscribed,
    Approvals(WireApprovals),
    ApprovalAnswered(WireApprovalAnswered),
    StepIo(WireStepIo),
    ConversationGroups(WireConversationGroups),
    GroupDone,
    GroupRefused(WireGroupRefused),
    GithubState(WireGithubStateIs),
    AlertsSubscribed,
    Alerts(WireAlerts),
    Automations(WireAutomations),
    AlertDone,
    GatewayPart(WireGatewayPart),
    GatewayNext,
    GatewayFailed(WireGatewayFailed),
}

// ---- framing -----------------------------------------------------------------------------

/// Pops one complete frame body from `buf` if present (leaves partial frames in place, so a
/// reader that keeps `buf` across cancelled reads is cancel-safe).
/// The returned body and the consumed bytes of `buf` are wiped (a password may be inside). For a
/// frame that does not fit, `buf` grows here, once and wiping the old one: no reader may let it
/// reallocate by itself.
pub fn take_frame(buf: &mut Vec<u8>) -> Result<Option<Zeroizing<Vec<u8>>>, IpcError> {
    let Some(hdr) = buf.first_chunk::<4>() else {
        return Ok(None);
    };
    let len = usize::try_from(u32::from_be_bytes(*hdr)).unwrap_or(usize::MAX);
    if len > MAX_FRAME_BYTES {
        return Err(IpcError::TooLarge {
            len,
            max: MAX_FRAME_BYTES,
        });
    }
    if buf.len() < 4 + len {
        if buf.capacity() < 4 + len {
            let mut old = Zeroizing::new(Vec::with_capacity(4 + len));
            old.extend_from_slice(buf);
            std::mem::swap(buf, &mut old);
        }
        return Ok(None);
    }
    let body = Zeroizing::new(buf[4..4 + len].to_vec());
    buf[..4 + len].zeroize();
    buf.drain(..4 + len);
    Ok(Some(body))
}

/// Length-prefixes `body` into one pre-sized, wiped-on-drop buffer.
pub fn frame(body: &[u8]) -> Result<Zeroizing<Vec<u8>>, IpcError> {
    if body.len() > MAX_FRAME_BYTES {
        return Err(IpcError::TooLarge {
            len: body.len(),
            max: MAX_FRAME_BYTES,
        });
    }
    let len = u32::try_from(body.len()).map_err(|_| IpcError::Malformed)?;
    let mut out = Zeroizing::new(Vec::with_capacity(4 + body.len()));
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(body);
    Ok(out)
}

// ---- requests ----------------------------------------------------------------------------

fn then_from_wire(t: WireThen) -> CaptureThen {
    match t {
        WireThen::Send => CaptureThen::Send,
        WireThen::Review => CaptureThen::Review,
        WireThen::Discard => CaptureThen::Discard,
        WireThen::Deliver => CaptureThen::Deliver,
    }
}

fn then_to_wire(t: CaptureThen) -> WireThen {
    match t {
        CaptureThen::Send => WireThen::Send,
        CaptureThen::Review => WireThen::Review,
        CaptureThen::Deliver => WireThen::Deliver,
        // Discard and any future ending: the safe one (nothing is sent).
        _ => WireThen::Discard,
    }
}

/// An `auto` silence outside `AUTO_SILENCE_MS` is `Malformed`: the core never sees it.
fn mode_from_wire(m: WireCaptureMode) -> Result<CaptureMode, IpcError> {
    Ok(match m {
        WireCaptureMode::Hold => CaptureMode::Hold,
        WireCaptureMode::HandsFree => CaptureMode::HandsFree,
        WireCaptureMode::Auto(a) if AUTO_SILENCE_MS.contains(&a.silence_ms) => CaptureMode::Auto {
            silence_ms: a.silence_ms,
        },
        WireCaptureMode::Auto(_) => return Err(IpcError::Malformed),
    })
}

fn mode_to_wire(m: CaptureMode) -> WireCaptureMode {
    match m {
        CaptureMode::Auto { silence_ms } => WireCaptureMode::Auto(WireAutoMode { silence_ms }),
        CaptureMode::HandsFree => WireCaptureMode::HandsFree,
        // Hold and any future mode: the person ends it.
        _ => WireCaptureMode::Hold,
    }
}

/// Server side: frame body -> port request. Anything outside the vocabulary is `Malformed`.
pub fn decode_request(body: &[u8]) -> Result<IpcRequest, IpcError> {
    Ok(
        match serde_json::from_slice::<WireRequest>(body).map_err(|_| IpcError::Malformed)? {
            WireRequest::Hello(h) => IpcRequest::Hello { version: h.version },
            WireRequest::Status => IpcRequest::Status,
            WireRequest::Subscribe => IpcRequest::Subscribe,
            WireRequest::Discover => IpcRequest::Discover,
            WireRequest::Login(l) => IpcRequest::Login(Box::new(LoginForm {
                // A new one that is empty or too long spoils the whole form: signing in without it
                // would look as if it had been changed.
                password: Password::parse(&l.password.0).filter(|_| {
                    l.new_password
                        .as_ref()
                        .is_none_or(|n| Password::parse(&n.0).is_some())
                }),
                new_password: l.new_password.as_ref().and_then(|n| Password::parse(&n.0)),
                address: l.address,
                username: l.username,
            })),
            WireRequest::Logout => IpcRequest::Logout,
            WireRequest::Reconnect => IpcRequest::Reconnect,
            WireRequest::SubscribeConversation => IpcRequest::SubscribeConversation,
            WireRequest::SendText(t) => IpcRequest::SendText {
                text: UserText(t.text),
                interrupt: t.interrupt,
            },
            WireRequest::CaptureStart(c) => IpcRequest::CaptureStart {
                gesture: match c.gesture {
                    WireGesture::Hold => CaptureGesture::Hold,
                    WireGesture::Toggle => CaptureGesture::Toggle,
                },
                mode: mode_from_wire(c.mode)?,
                then: then_from_wire(c.then),
            },
            WireRequest::CaptureEnd(c) => IpcRequest::CaptureEnd {
                then: then_from_wire(c.then),
            },
            WireRequest::SetCaptureMode(m) => IpcRequest::SetCaptureMode {
                mode: mode_from_wire(m.mode)?,
            },
            WireRequest::CancelTurn => IpcRequest::CancelTurn,
            WireRequest::RequestMicPermission => IpcRequest::RequestMicPermission,
            WireRequest::ListConversations => IpcRequest::ListConversations,
            WireRequest::OpenConversation(o) => IpcRequest::OpenConversation { id: o.id },
            WireRequest::NewConversation(n) => IpcRequest::NewConversation { agent: n.agent },
            WireRequest::Withdraw(w) => IpcRequest::Withdraw {
                message_id: w.message_id,
            },
            WireRequest::LoadOlder(l) => IpcRequest::LoadOlder { before: l.before },
            WireRequest::SetNotifyDevice(s) => IpcRequest::SetNotifyDevice { on: s.on },
            WireRequest::Listen(l) => IpcRequest::Listen {
                conversation: l.conversation,
                turn_id: l.turn_id,
                history_id: l.history_id,
            },
            WireRequest::StopListening => IpcRequest::StopListening,
            WireRequest::WatchSystemState(w) => IpcRequest::WatchSystemState { on: w.on },
            WireRequest::WatchActivity(w) => IpcRequest::WatchActivity { on: w.on },
            WireRequest::ListVocabulary(l) => IpcRequest::ListVocabulary {
                kind: vocab_kind_from_wire(l.kind),
            },
            WireRequest::AddVocabularyTerm(t) => IpcRequest::AddVocabularyTerm {
                term: UserText(t.term),
            },
            WireRequest::AddVocabularyRule(r) => IpcRequest::AddVocabularyRule {
                from: UserText(r.from),
                to: UserText(r.to),
            },
            WireRequest::DeleteVocabulary(d) => IpcRequest::DeleteVocabulary {
                kind: vocab_kind_from_wire(d.kind),
                id: d.id,
            },
            WireRequest::CreateGroup(g) => IpcRequest::CreateGroup {
                name: UserText(g.name),
            },
            WireRequest::MoveToGroup(m) => IpcRequest::MoveToGroup {
                id: m.id,
                group: m.group.map(UserText),
            },
            WireRequest::RenameGroup(r) => IpcRequest::RenameGroup {
                name: UserText(r.name),
                to: UserText(r.to),
            },
            WireRequest::DeleteGroup(g) => IpcRequest::DeleteGroup {
                name: UserText(g.name),
            },
            WireRequest::AskGithubState(l) => IpcRequest::AskGithubState {
                owner: UserText(l.owner),
                repo: UserText(l.repo),
                pull: l.pull,
                number: l.number,
            },
            WireRequest::WatchAlerts => IpcRequest::WatchAlerts,
            WireRequest::AlertShown(a) => IpcRequest::AlertShown { id: a.id },
            WireRequest::ListenAlert(a) => IpcRequest::ListenAlert { id: a.id },
            WireRequest::AlertSeen(a) => IpcRequest::AlertSeen { id: a.id },
            WireRequest::SnoozeAlert(a) => IpcRequest::SnoozeAlert { id: a.id },
            WireRequest::CancelAutomation(a) => IpcRequest::CancelAutomation { id: a.id },
            WireRequest::ContinueOrder(a) => IpcRequest::ContinueOrder { id: a.id },
            WireRequest::GatewayCall(c) => IpcRequest::GatewayCall {
                op: op_from_wire(c.op),
                id: c.id,
                sub: c.sub,
                body: c.body.map(GatewayText::from),
            },
            WireRequest::GatewayBody(b) => IpcRequest::GatewayBody {
                text: b.text.into(),
                last: b.last,
            },
            WireRequest::WatchApprovals => IpcRequest::WatchApprovals,
            WireRequest::AnswerApproval(a) => IpcRequest::AnswerApproval {
                id: a.id,
                approve: a.approve,
            },
            WireRequest::StepIo(r) => IpcRequest::StepIo {
                turn: r.turn,
                step: r.step,
            },
        },
    )
}

/// Client side (CLI, contract tests, the reference for the Swift app).
pub fn encode_request(r: &IpcRequest) -> Result<Zeroizing<Vec<u8>>, IpcError> {
    let w = match r {
        IpcRequest::Hello { version } => WireRequest::Hello(WireHello { version: *version }),
        IpcRequest::Status => WireRequest::Status,
        IpcRequest::Subscribe => WireRequest::Subscribe,
        IpcRequest::Discover => WireRequest::Discover,
        IpcRequest::Login(l) => WireRequest::Login(WireLogin {
            address: l.address.clone(),
            username: l.username.clone(),
            password: WirePassword(
                l.password
                    .as_ref()
                    .map(|p| p.expose().to_owned())
                    .unwrap_or_default(),
            ),
            new_password: l
                .new_password
                .as_ref()
                .map(|p| WirePassword(p.expose().to_owned())),
        }),
        IpcRequest::Logout => WireRequest::Logout,
        IpcRequest::Reconnect => WireRequest::Reconnect,
        IpcRequest::SubscribeConversation => WireRequest::SubscribeConversation,
        IpcRequest::SendText { text, interrupt } => WireRequest::SendText(WireSendText {
            text: text.0.clone(),
            interrupt: *interrupt,
        }),
        IpcRequest::CaptureStart {
            gesture,
            mode,
            then,
        } => WireRequest::CaptureStart(WireCaptureStart {
            gesture: match gesture {
                CaptureGesture::Hold => WireGesture::Hold,
                _ => WireGesture::Toggle,
            },
            mode: mode_to_wire(*mode),
            then: then_to_wire(*then),
        }),
        IpcRequest::CaptureEnd { then } => WireRequest::CaptureEnd(WireCaptureEnd {
            then: then_to_wire(*then),
        }),
        IpcRequest::SetCaptureMode { mode } => WireRequest::SetCaptureMode(WireSetCaptureMode {
            mode: mode_to_wire(*mode),
        }),
        IpcRequest::CancelTurn => WireRequest::CancelTurn,
        IpcRequest::RequestMicPermission => WireRequest::RequestMicPermission,
        IpcRequest::ListConversations => WireRequest::ListConversations,
        IpcRequest::OpenConversation { id } => {
            WireRequest::OpenConversation(WireOpen { id: id.clone() })
        }
        IpcRequest::NewConversation { agent } => {
            WireRequest::NewConversation(WireNewConversation {
                agent: agent.clone(),
            })
        }
        IpcRequest::Withdraw { message_id } => WireRequest::Withdraw(WireWithdraw {
            message_id: message_id.clone(),
        }),
        IpcRequest::LoadOlder { before } => WireRequest::LoadOlder(WireLoadOlder {
            before: before.clone(),
        }),
        IpcRequest::SetNotifyDevice { on } => {
            WireRequest::SetNotifyDevice(WireSetNotifyDevice { on: *on })
        }
        IpcRequest::Listen {
            conversation,
            turn_id,
            history_id,
        } => WireRequest::Listen(WireListen {
            conversation: conversation.clone(),
            turn_id: turn_id.clone(),
            history_id: history_id.clone(),
        }),
        IpcRequest::StopListening => WireRequest::StopListening,
        IpcRequest::WatchSystemState { on } => {
            WireRequest::WatchSystemState(WireWatchSystemState { on: *on })
        }
        IpcRequest::WatchActivity { on } => {
            WireRequest::WatchActivity(WireWatchActivity { on: *on })
        }
        IpcRequest::ListVocabulary { kind } => WireRequest::ListVocabulary(WireListVocabulary {
            kind: vocab_kind_to_wire(*kind),
        }),
        IpcRequest::AddVocabularyTerm { term } => WireRequest::AddVocabularyTerm(WireAddTerm {
            term: term.0.clone(),
        }),
        IpcRequest::AddVocabularyRule { from, to } => WireRequest::AddVocabularyRule(WireAddRule {
            from: from.0.clone(),
            to: to.0.clone(),
        }),
        IpcRequest::DeleteVocabulary { kind, id } => {
            WireRequest::DeleteVocabulary(WireDeleteVocabulary {
                kind: vocab_kind_to_wire(*kind),
                id: *id,
            })
        }
        IpcRequest::CreateGroup { name } => WireRequest::CreateGroup(WireGroupName {
            name: name.0.clone(),
        }),
        IpcRequest::MoveToGroup { id, group } => WireRequest::MoveToGroup(WireMoveToGroup {
            id: id.clone(),
            group: group.as_ref().map(|g| g.0.clone()),
        }),
        IpcRequest::RenameGroup { name, to } => WireRequest::RenameGroup(WireRenameGroup {
            name: name.0.clone(),
            to: to.0.clone(),
        }),
        IpcRequest::DeleteGroup { name } => WireRequest::DeleteGroup(WireGroupName {
            name: name.0.clone(),
        }),
        IpcRequest::AskGithubState {
            owner,
            repo,
            pull,
            number,
        } => WireRequest::AskGithubState(WireGithubLink {
            owner: owner.0.clone(),
            repo: repo.0.clone(),
            pull: *pull,
            number: *number,
        }),
        IpcRequest::WatchAlerts => WireRequest::WatchAlerts,
        IpcRequest::AlertShown { id } => WireRequest::AlertShown(WireAlertId { id: id.clone() }),
        IpcRequest::ListenAlert { id } => WireRequest::ListenAlert(WireAlertId { id: id.clone() }),
        IpcRequest::AlertSeen { id } => WireRequest::AlertSeen(WireAlertId { id: id.clone() }),
        IpcRequest::SnoozeAlert { id } => WireRequest::SnoozeAlert(WireAlertId { id: id.clone() }),
        IpcRequest::CancelAutomation { id } => {
            WireRequest::CancelAutomation(WireAlertId { id: id.clone() })
        }
        IpcRequest::ContinueOrder { id } => {
            WireRequest::ContinueOrder(WireAlertId { id: id.clone() })
        }
        IpcRequest::GatewayCall { op, id, sub, body } => {
            WireRequest::GatewayCall(WireGatewayCall {
                op: op_to_wire(*op),
                id: id.clone(),
                sub: sub.clone(),
                body: body
                    .as_ref()
                    .map(|b| WireGatewayText(b.as_str().to_owned())),
            })
        }
        IpcRequest::GatewayBody { text, last } => WireRequest::GatewayBody(WireGatewayBody {
            text: WireGatewayText(text.as_str().to_owned()),
            last: *last,
        }),
        IpcRequest::WatchApprovals => WireRequest::WatchApprovals,
        IpcRequest::AnswerApproval { id, approve } => {
            WireRequest::AnswerApproval(WireAnswerApproval {
                id: id.clone(),
                approve: *approve,
            })
        }
        IpcRequest::StepIo { turn, step } => WireRequest::StepIo(WireStepIoRequest {
            turn: turn.clone(),
            step: *step,
        }),
        _ => return Err(IpcError::Unsupported("request not in the wire vocabulary")),
    };
    // Pre-sized for the worst case (every byte escaped as `\uXXXX`): a reallocation would free
    // an unwiped copy of the password.
    let cap = match &w {
        WireRequest::Login(l) => {
            let new = l.new_password.as_ref().map_or(0, |p| p.0.len());
            (l.address.len() + l.username.len() + l.password.0.len() + new) * 6
        }
        WireRequest::GatewayCall(c) => {
            let ids = [&c.id, &c.sub].map(|i| i.as_ref().map_or(0, String::len));
            (ids[0] + ids[1] + c.body.as_ref().map_or(0, |b| b.0.len())) * 6
        }
        WireRequest::GatewayBody(b) => b.text.0.len() * 6,
        _ => 0,
    } + 256;
    let mut out = Zeroizing::new(Vec::with_capacity(cap));
    serde_json::to_writer(&mut *out, &w).map_err(|_| IpcError::Malformed)?;
    Ok(out)
}

// ---- responses ---------------------------------------------------------------------------

fn phase_to_wire(p: LinkPhase) -> WirePhase {
    match p {
        LinkPhase::NotPaired => WirePhase::NotPaired,
        LinkPhase::Connecting => WirePhase::Connecting,
        LinkPhase::Ready => WirePhase::Ready,
        LinkPhase::Reconnecting => WirePhase::Reconnecting,
        LinkPhase::Parked => WirePhase::Parked,
        // Stopping and any future phase.
        _ => WirePhase::Stopping,
    }
}

fn phase_from_wire(p: WirePhase) -> LinkPhase {
    match p {
        WirePhase::NotPaired => LinkPhase::NotPaired,
        WirePhase::Connecting => LinkPhase::Connecting,
        WirePhase::Ready => LinkPhase::Ready,
        WirePhase::Reconnecting => LinkPhase::Reconnecting,
        WirePhase::Parked => LinkPhase::Parked,
        WirePhase::Stopping => LinkPhase::Stopping,
    }
}

fn login_failure_to_wire(f: LoginFailure) -> WireLoginFailure {
    match f {
        LoginFailure::BadAddress => WireLoginFailure::BadAddress,
        LoginFailure::NeedsSecureAddress => WireLoginFailure::NeedsSecureAddress,
        LoginFailure::BadCredentialsInput => WireLoginFailure::BadCredentialsInput,
        LoginFailure::Unreachable => WireLoginFailure::Unreachable,
        LoginFailure::NotAGateway => WireLoginFailure::NotAGateway,
        LoginFailure::InvalidCredentials => WireLoginFailure::InvalidCredentials,
        LoginFailure::InsecureTransport => WireLoginFailure::InsecureTransport,
        LoginFailure::TooManyAttempts => WireLoginFailure::TooManyAttempts,
        LoginFailure::StorageFailed => WireLoginFailure::StorageFailed,
        LoginFailure::AlreadySignedIn => WireLoginFailure::AlreadySignedIn,
        LoginFailure::Busy => WireLoginFailure::Busy,
        LoginFailure::PasswordChangeRequired => WireLoginFailure::PasswordChangeRequired,
        LoginFailure::PasswordChangeOnDevice => WireLoginFailure::PasswordChangeOnDevice,
        LoginFailure::PasswordUnchanged => WireLoginFailure::PasswordUnchanged,
        // GatewayError and any future failure: "try again".
        _ => WireLoginFailure::GatewayError,
    }
}

fn login_failure_from_wire(f: WireLoginFailure) -> LoginFailure {
    match f {
        WireLoginFailure::BadAddress => LoginFailure::BadAddress,
        WireLoginFailure::NeedsSecureAddress => LoginFailure::NeedsSecureAddress,
        WireLoginFailure::BadCredentialsInput => LoginFailure::BadCredentialsInput,
        WireLoginFailure::Unreachable => LoginFailure::Unreachable,
        WireLoginFailure::NotAGateway => LoginFailure::NotAGateway,
        WireLoginFailure::InvalidCredentials => LoginFailure::InvalidCredentials,
        WireLoginFailure::InsecureTransport => LoginFailure::InsecureTransport,
        WireLoginFailure::TooManyAttempts => LoginFailure::TooManyAttempts,
        WireLoginFailure::GatewayError => LoginFailure::GatewayError,
        WireLoginFailure::StorageFailed => LoginFailure::StorageFailed,
        WireLoginFailure::AlreadySignedIn => LoginFailure::AlreadySignedIn,
        WireLoginFailure::Busy => LoginFailure::Busy,
        WireLoginFailure::PasswordChangeRequired => LoginFailure::PasswordChangeRequired,
        WireLoginFailure::PasswordChangeOnDevice => LoginFailure::PasswordChangeOnDevice,
        WireLoginFailure::PasswordUnchanged => LoginFailure::PasswordUnchanged,
    }
}

fn gateway_to_wire(g: GatewayInfo) -> WireGateway {
    WireGateway {
        address: g.address,
        name: g.name,
        version: g.version,
        client_name: g.client_name,
        user: g.user,
    }
}

fn gateway_from_wire(g: WireGateway) -> GatewayInfo {
    GatewayInfo::new(g.address, g.name, g.version, g.client_name).with_user(g.user)
}

fn service_to_wire(s: ServiceState) -> WireService {
    match s {
        ServiceState::Up => WireService::Up,
        ServiceState::Degraded => WireService::Degraded,
        ServiceState::Down => WireService::Down,
        ServiceState::Reconnecting => WireService::Reconnecting,
        _ => WireService::Unknown,
    }
}

fn service_from_wire(s: WireService) -> ServiceState {
    match s {
        WireService::Unknown => ServiceState::Unknown,
        WireService::Up => ServiceState::Up,
        WireService::Degraded => ServiceState::Degraded,
        WireService::Down => ServiceState::Down,
        WireService::Reconnecting => ServiceState::Reconnecting,
    }
}

fn system_state_to_wire(u: SystemStateUpdate) -> WireSystemState {
    let error = |e| WireSystemState {
        json: None,
        error: Some(e),
    };
    match u {
        SystemStateUpdate::State(json) => WireSystemState {
            json: Some(json),
            error: None,
        },
        SystemStateUpdate::Failed(SystemStateError::TooLarge) => {
            error(WireSystemStateError::TooLarge)
        }
        SystemStateUpdate::Failed(SystemStateError::Forbidden) => {
            error(WireSystemStateError::Forbidden)
        }
        // Unavailable and any future failure: "try again".
        _ => error(WireSystemStateError::Unavailable),
    }
}

fn system_state_from_wire(w: WireSystemState) -> SystemStateUpdate {
    match (w.json, w.error) {
        (Some(json), None) => SystemStateUpdate::State(json),
        (_, Some(WireSystemStateError::TooLarge)) => {
            SystemStateUpdate::Failed(SystemStateError::TooLarge)
        }
        (_, Some(WireSystemStateError::Forbidden)) => {
            SystemStateUpdate::Failed(SystemStateError::Forbidden)
        }
        _ => SystemStateUpdate::Failed(SystemStateError::Unavailable),
    }
}

/// A read that does not fit one frame (JSON in a JSON string grows with escaping) goes as
/// `too_large`: never cut, the app gets either the whole state or nothing.
fn encode_system_state(u: SystemStateUpdate) -> Result<Vec<u8>, IpcError> {
    let body = serde_json::to_vec(&WireResponse::SystemState(system_state_to_wire(u)))
        .map_err(|_| IpcError::Malformed)?;
    if body.len() <= MAX_FRAME_BYTES {
        return Ok(body);
    }
    let too_large = SystemStateUpdate::Failed(SystemStateError::TooLarge);
    serde_json::to_vec(&WireResponse::SystemState(system_state_to_wire(too_large)))
        .map_err(|_| IpcError::Malformed)
}

fn account_to_wire(a: AccountInfo) -> WireAccount {
    WireAccount {
        display_name: a.display_name,
        username: a.username,
        role: a.role,
        home: a.home,
        admin: a.admin,
        permissions: a.permissions,
    }
}

fn account_from_wire(a: WireAccount) -> AccountInfo {
    AccountInfo::new(a.display_name, a.username, a.role, a.home)
        .with_admin(a.admin)
        .with_permissions(a.permissions)
}

fn mic_to_wire(m: MicPermission) -> WireMic {
    match m {
        MicPermission::Granted => WireMic::Granted,
        MicPermission::Denied => WireMic::Denied,
        MicPermission::Restricted => WireMic::Restricted,
        MicPermission::Unknown => WireMic::Unknown,
        // NotDetermined and any future state: fail closed (the UI offers to ask).
        _ => WireMic::NotDetermined,
    }
}

fn mic_from_wire(m: WireMic) -> MicPermission {
    match m {
        WireMic::Granted => MicPermission::Granted,
        WireMic::Denied => MicPermission::Denied,
        WireMic::NotDetermined => MicPermission::NotDetermined,
        WireMic::Restricted => MicPermission::Restricted,
        WireMic::Unknown => MicPermission::Unknown,
    }
}

fn capture_refusal_to_wire(r: CaptureRefusal) -> WireCaptureRefusal {
    match r {
        CaptureRefusal::NotSubscribed => WireCaptureRefusal::NotSubscribed,
        CaptureRefusal::PermissionNotDetermined => WireCaptureRefusal::PermissionNotDetermined,
        CaptureRefusal::PermissionDenied => WireCaptureRefusal::PermissionDenied,
        CaptureRefusal::NoMicrophone => WireCaptureRefusal::NoMicrophone,
        CaptureRefusal::NotReady => WireCaptureRefusal::NotReady,
        CaptureRefusal::NoTranscriber => WireCaptureRefusal::NoTranscriber,
        _ => WireCaptureRefusal::Busy,
    }
}

fn capture_refusal_from_wire(r: WireCaptureRefusal) -> CaptureRefusal {
    match r {
        WireCaptureRefusal::NotSubscribed => CaptureRefusal::NotSubscribed,
        WireCaptureRefusal::PermissionNotDetermined => CaptureRefusal::PermissionNotDetermined,
        WireCaptureRefusal::PermissionDenied => CaptureRefusal::PermissionDenied,
        WireCaptureRefusal::NoMicrophone => CaptureRefusal::NoMicrophone,
        WireCaptureRefusal::NotReady => CaptureRefusal::NotReady,
        WireCaptureRefusal::NoTranscriber => CaptureRefusal::NoTranscriber,
        WireCaptureRefusal::Busy => CaptureRefusal::Busy,
    }
}

fn text_refusal_to_wire(r: TextRefusal) -> WireTextRefusal {
    match r {
        TextRefusal::Empty => WireTextRefusal::Empty,
        TextRefusal::TooLong => WireTextRefusal::TooLong,
        TextRefusal::Recording => WireTextRefusal::Recording,
        TextRefusal::MissingScope => WireTextRefusal::MissingScope,
        _ => WireTextRefusal::NotReady,
    }
}

fn text_refusal_from_wire(r: WireTextRefusal) -> TextRefusal {
    match r {
        WireTextRefusal::Empty => TextRefusal::Empty,
        WireTextRefusal::TooLong => TextRefusal::TooLong,
        WireTextRefusal::NotReady => TextRefusal::NotReady,
        WireTextRefusal::Recording => TextRefusal::Recording,
        WireTextRefusal::MissingScope => TextRefusal::MissingScope,
    }
}

fn action_refusal_to_wire(r: ActionRefusal) -> WireActionRefusal {
    match r {
        ActionRefusal::AgentNotAllowed => WireActionRefusal::AgentNotAllowed,
        ActionRefusal::Busy => WireActionRefusal::Busy,
        ActionRefusal::MissingScope => WireActionRefusal::MissingScope,
        ActionRefusal::NoHistoryId => WireActionRefusal::NoHistoryId,
        ActionRefusal::LimitReached => WireActionRefusal::LimitReached,
        ActionRefusal::NotWaiting => WireActionRefusal::NotWaiting,
        // NotReady and any future reason: "not now".
        _ => WireActionRefusal::NotReady,
    }
}

fn action_refusal_from_wire(r: WireActionRefusal) -> ActionRefusal {
    match r {
        WireActionRefusal::AgentNotAllowed => ActionRefusal::AgentNotAllowed,
        WireActionRefusal::NotReady => ActionRefusal::NotReady,
        WireActionRefusal::Busy => ActionRefusal::Busy,
        WireActionRefusal::MissingScope => ActionRefusal::MissingScope,
        WireActionRefusal::NoHistoryId => ActionRefusal::NoHistoryId,
        WireActionRefusal::LimitReached => ActionRefusal::LimitReached,
        WireActionRefusal::NotWaiting => ActionRefusal::NotWaiting,
    }
}

fn progress_to_wire(p: ProgressKind) -> WireProgress {
    match p {
        ProgressKind::Preparing => WireProgress::Preparing,
        ProgressKind::Thinking => WireProgress::Thinking,
        ProgressKind::Tool => WireProgress::Tool,
        _ => WireProgress::Working,
    }
}

fn progress_from_wire(p: WireProgress) -> ProgressKind {
    match p {
        WireProgress::Preparing => ProgressKind::Preparing,
        WireProgress::Thinking => ProgressKind::Thinking,
        WireProgress::Tool => ProgressKind::Tool,
        WireProgress::Working => ProgressKind::Working,
    }
}

fn step_to_wire(s: StepView) -> WireStep {
    WireStep {
        step: s.step,
        name: s.name,
        state: match s.state {
            StepState::Done => WireStepState::Done,
            StepState::Failed => WireStepState::Failed,
            _ => WireStepState::Running,
        },
        ms: s.ms,
        detail: s.detail,
        at: s.at,
        io: s.io,
    }
}

fn step_from_wire(s: WireStep) -> StepView {
    let mut v = StepView::default();
    v.step = s.step;
    v.name = s.name;
    v.state = match s.state {
        WireStepState::Running => StepState::Running,
        WireStepState::Done => StepState::Done,
        WireStepState::Failed => StepState::Failed,
    };
    v.ms = s.ms;
    v.detail = s.detail;
    v.at = s.at;
    v.io = s.io;
    v
}

fn turn_to_wire(t: TurnView) -> WireTurn {
    WireTurn {
        turn_id: t.turn_id,
        source: match t.source {
            TurnSource::Push => WireSource::Push,
            _ => WireSource::Mine,
        },
        by_name: t.by_name,
        by_self: t.by_self,
        reply: t.reply,
        progress: t.progress.map(progress_to_wire),
        tool: t.tool,
        outcome: t.outcome.map(|o| match o {
            TurnOutcome::Done => WireOutcome::Done,
            TurnOutcome::Cancelled => WireOutcome::Cancelled,
            TurnOutcome::Interrupted => WireOutcome::Interrupted,
            TurnOutcome::Replaced => WireOutcome::Replaced,
            TurnOutcome::Timeout => WireOutcome::Timeout,
            TurnOutcome::Closed => WireOutcome::Closed,
            _ => WireOutcome::Error,
        }),
        error_code: t.error_code,
        history_id: t.history_id,
        steps: t.steps.into_iter().map(step_to_wire).collect(),
        files: t
            .files
            .into_iter()
            .map(|f| WireReplyFile {
                message_id: f.message_id,
                index: f.index,
                name: f.name,
                mime: f.mime,
                size: f.size,
                width: f.width,
                height: f.height,
                error: f.error,
            })
            .collect(),
        files_left_out: t.files_left_out,
    }
}

fn turn_from_wire(t: WireTurn) -> TurnView {
    let mut v = TurnView::default();
    v.turn_id = t.turn_id;
    v.source = match t.source {
        WireSource::Mine => TurnSource::Mine,
        WireSource::Push => TurnSource::Push,
    };
    v.by_name = t.by_name;
    v.by_self = t.by_self;
    v.reply = t.reply;
    v.progress = t.progress.map(progress_from_wire);
    v.tool = t.tool;
    v.outcome = t.outcome.map(|o| match o {
        WireOutcome::Done => TurnOutcome::Done,
        WireOutcome::Cancelled => TurnOutcome::Cancelled,
        WireOutcome::Interrupted => TurnOutcome::Interrupted,
        WireOutcome::Replaced => TurnOutcome::Replaced,
        WireOutcome::Timeout => TurnOutcome::Timeout,
        WireOutcome::Error => TurnOutcome::Error,
        WireOutcome::Closed => TurnOutcome::Closed,
    });
    v.error_code = t.error_code;
    v.history_id = t.history_id;
    v.steps = t.steps.into_iter().map(step_from_wire).collect();
    v.files = t
        .files
        .into_iter()
        .map(|f| ReplyFileView {
            message_id: f.message_id,
            index: f.index,
            name: f.name,
            mime: f.mime,
            size: f.size,
            width: f.width,
            height: f.height,
            error: f.error,
        })
        .collect();
    v.files_left_out = t.files_left_out;
    v
}

fn entry_to_wire(e: ViewEntry) -> Option<WireEntry> {
    Some(match e {
        ViewEntry::Message(m) => WireEntry::Message(WireMessage {
            id: m.id,
            text: m.text,
            mine: m.mine,
            from_name: m.from_name,
            state: match m.state {
                MessageState::Pending => WireMessageState::Pending,
                MessageState::Past => WireMessageState::Past,
                MessageState::Failed => WireMessageState::Failed,
                // Delivered and any future state: it reached the gateway.
                _ => WireMessageState::Delivered,
            },
            error_code: m.error_code,
            history_id: m.history_id,
            attachments: m
                .attachments
                .into_iter()
                .map(|a| WireAttachment {
                    index: a.index,
                    name: a.name,
                    mime: a.mime,
                    size: a.size,
                    width: a.width,
                    height: a.height,
                })
                .collect(),
        }),
        ViewEntry::Turn(t) => WireEntry::Turn(turn_to_wire(t)),
        // A future kind of entry this wire version cannot carry.
        _ => return None,
    })
}

fn entry_from_wire(e: WireEntry) -> ViewEntry {
    match e {
        WireEntry::Message(m) => {
            let mut v = MessageView::default();
            v.id = m.id;
            v.text = m.text;
            v.mine = m.mine;
            v.from_name = m.from_name;
            v.state = match m.state {
                WireMessageState::Pending => MessageState::Pending,
                WireMessageState::Delivered => MessageState::Delivered,
                WireMessageState::Past => MessageState::Past,
                WireMessageState::Failed => MessageState::Failed,
            };
            v.error_code = m.error_code;
            v.history_id = m.history_id;
            v.attachments = m
                .attachments
                .into_iter()
                .map(|a| AttachmentView {
                    index: a.index,
                    name: a.name,
                    mime: a.mime,
                    size: a.size,
                    width: a.width,
                    height: a.height,
                })
                .collect();
            ViewEntry::Message(v)
        }
        WireEntry::Turn(t) => ViewEntry::Turn(turn_from_wire(t)),
    }
}

fn summary_to_wire(c: ConversationSummary) -> WireSummary {
    WireSummary {
        id: c.id,
        title: c.title,
        private: c.private,
        last_turn_at: c.last_turn_at,
        running: c.running,
        group: c.group,
        agent: c.agent,
        device: c.device,
        deleting: c.deleting,
    }
}

fn summary_from_wire(c: WireSummary) -> ConversationSummary {
    let mut s = ConversationSummary::default();
    s.id = c.id;
    s.title = c.title;
    s.private = c.private;
    s.last_turn_at = c.last_turn_at;
    s.running = c.running;
    s.group = c.group;
    s.agent = c.agent;
    s.device = c.device;
    s.deleting = c.deleting;
    s
}

fn incomplete_to_wire(r: IncompleteReason) -> WireIncompleteReason {
    match r {
        IncompleteReason::PhraseLost => WireIncompleteReason::PhraseLost,
        IncompleteReason::PhraseTruncated => WireIncompleteReason::PhraseTruncated,
        IncompleteReason::NoFinal => WireIncompleteReason::NoFinal,
        IncompleteReason::SpeechOff => WireIncompleteReason::SpeechOff,
        IncompleteReason::Replaced => WireIncompleteReason::Replaced,
        IncompleteReason::SttFailed => WireIncompleteReason::SttFailed,
        _ => WireIncompleteReason::Other,
    }
}

fn conversation_to_wire(c: ConversationView) -> WireConversation {
    WireConversation {
        id: c.id,
        activity: match c.activity {
            UserActivity::Idle => WireActivity::Idle,
            UserActivity::Transcribing => WireActivity::Transcribing,
            UserActivity::AwaitingReply => WireActivity::AwaitingReply,
            // Recording and any future activity: say the microphone may be on.
            _ => WireActivity::Recording,
        },
        live: c.live,
        draft: c.draft,
        entries: c.entries.into_iter().filter_map(entry_to_wire).collect(),
        state: list_state_to_wire(c.state),
        mic: mic_to_wire(c.mic),
        transcriber: service_to_wire(c.transcriber),
        notice: c.notice.map(|n| match n {
            Notice::Incomplete { reason, has_text } => WireNotice::Incomplete(WireIncomplete {
                reason: incomplete_to_wire(reason),
                has_text,
            }),
            Notice::SilenceCut => WireNotice::SilenceCut,
            _ => WireNotice::SafetyCut,
        }),
        read_only: c.read_only,
        agents: c.agents,
        default_agent: c.default_agent,
        notify_device: c.notify_device,
        has_older: c.has_older,
        older_from: c.older_from,
        listen: c.listen.map(listen_to_wire),
        learned: c.learned.map(|l| WireLearned {
            seq: l.seq,
            entries: l
                .entries
                .into_iter()
                .filter_map(vocab_entry_to_wire)
                .collect(),
        }),
    }
}

fn list_state_to_wire(s: ListState) -> WireListState {
    match s {
        ListState::Loading => WireListState::Loading,
        ListState::Failed => WireListState::Failed,
        ListState::Ready => WireListState::Ready,
    }
}

fn list_state_from_wire(s: WireListState) -> ListState {
    match s {
        WireListState::Loading => ListState::Loading,
        WireListState::Failed => ListState::Failed,
        WireListState::Ready => ListState::Ready,
    }
}

fn vocab_kind_to_wire(k: VocabularyKind) -> WireVocabularyKind {
    match k {
        VocabularyKind::Rule => WireVocabularyKind::Rule,
        _ => WireVocabularyKind::Term,
    }
}

fn vocab_kind_from_wire(k: WireVocabularyKind) -> VocabularyKind {
    match k {
        WireVocabularyKind::Term => VocabularyKind::Term,
        WireVocabularyKind::Rule => VocabularyKind::Rule,
    }
}

/// `None` for an entry kind this wire does not know.
fn vocab_entry_to_wire(e: VocabularyEntry) -> Option<WireVocabularyEntry> {
    Some(match e {
        VocabularyEntry::Term { id, term, learned } => WireVocabularyEntry {
            kind: WireVocabularyKind::Term,
            id,
            term: Some(term),
            from: None,
            to: None,
            learned,
        },
        VocabularyEntry::Rule {
            id,
            from,
            to,
            learned,
        } => WireVocabularyEntry {
            kind: WireVocabularyKind::Rule,
            id,
            term: None,
            from: Some(from),
            to: Some(to),
            learned,
        },
        _ => return None,
    })
}

/// `None` for an entry without what its kind needs (never produced by this agent).
fn vocab_entry_from_wire(e: WireVocabularyEntry) -> Option<VocabularyEntry> {
    Some(match e.kind {
        WireVocabularyKind::Term => VocabularyEntry::Term {
            id: e.id,
            term: e.term?,
            learned: e.learned,
        },
        WireVocabularyKind::Rule => VocabularyEntry::Rule {
            id: e.id,
            from: e.from?,
            to: e.to?,
            learned: e.learned,
        },
    })
}

fn vocab_failure_to_wire(f: VocabularyFailure) -> WireVocabularyFailure {
    match f {
        VocabularyFailure::Unsupported => WireVocabularyFailure::Unsupported,
        VocabularyFailure::PersonRequired => WireVocabularyFailure::PersonRequired,
        VocabularyFailure::TooManyWrites => WireVocabularyFailure::TooManyWrites,
        VocabularyFailure::Full => WireVocabularyFailure::Full,
        VocabularyFailure::Conflict => WireVocabularyFailure::Conflict,
        VocabularyFailure::Invalid => WireVocabularyFailure::Invalid,
        VocabularyFailure::MissingScope => WireVocabularyFailure::MissingScope,
        VocabularyFailure::Busy => WireVocabularyFailure::Busy,
        // NotReady and any future reason: the one that says "try again".
        _ => WireVocabularyFailure::NotReady,
    }
}

fn vocab_failure_from_wire(f: WireVocabularyFailure) -> VocabularyFailure {
    match f {
        WireVocabularyFailure::Unsupported => VocabularyFailure::Unsupported,
        WireVocabularyFailure::PersonRequired => VocabularyFailure::PersonRequired,
        WireVocabularyFailure::TooManyWrites => VocabularyFailure::TooManyWrites,
        WireVocabularyFailure::Full => VocabularyFailure::Full,
        WireVocabularyFailure::Conflict => VocabularyFailure::Conflict,
        WireVocabularyFailure::Invalid => VocabularyFailure::Invalid,
        WireVocabularyFailure::MissingScope => VocabularyFailure::MissingScope,
        WireVocabularyFailure::NotReady => VocabularyFailure::NotReady,
        WireVocabularyFailure::Busy => VocabularyFailure::Busy,
    }
}

/// Encodes a vocabulary list so the frame ALWAYS fits: the last rows go first (JSON escaping
/// can make a row up to 6x larger; the core already bounds rows and count).
fn encode_vocabulary_list(mut l: WireVocabularyList) -> Result<Vec<u8>, IpcError> {
    loop {
        let body = serde_json::to_vec(&WireResponse::VocabularyList(l.clone()))
            .map_err(|_| IpcError::Malformed)?;
        if body.len() <= MAX_FRAME_BYTES {
            return Ok(body);
        }
        if l.entries.pop().is_none() {
            return Err(IpcError::TooLarge {
                len: body.len(),
                max: MAX_FRAME_BYTES,
            });
        }
    }
}

fn listen_to_wire(l: ListenView) -> WireListenView {
    WireListenView {
        conversation: l.conversation,
        turn_id: l.turn_id,
        history_id: l.history_id,
        state: listen_state_to_wire(l.state),
    }
}

fn listen_state_to_wire(s: ListenState) -> WireListenState {
    match s {
        ListenState::Loading => WireListenState::Loading,
        ListenState::Playing => WireListenState::Playing,
        ListenState::Unavailable => WireListenState::Unavailable,
        ListenState::NoVoice => WireListenState::NoVoice,
        // Failed and any future state: the app offers to try again.
        _ => WireListenState::Failed,
    }
}

fn listen_state_from_wire(s: WireListenState) -> ListenState {
    match s {
        WireListenState::Loading => ListenState::Loading,
        WireListenState::Playing => ListenState::Playing,
        WireListenState::Unavailable => ListenState::Unavailable,
        WireListenState::NoVoice => ListenState::NoVoice,
        WireListenState::Failed => ListenState::Failed,
    }
}

fn listen_from_wire(l: WireListenView) -> ListenView {
    let state = listen_state_from_wire(l.state);
    ListenView::new(l.conversation, l.turn_id, l.history_id, state)
}

fn incomplete_from_wire(r: WireIncompleteReason) -> IncompleteReason {
    match r {
        WireIncompleteReason::PhraseLost => IncompleteReason::PhraseLost,
        WireIncompleteReason::PhraseTruncated => IncompleteReason::PhraseTruncated,
        WireIncompleteReason::NoFinal => IncompleteReason::NoFinal,
        WireIncompleteReason::SpeechOff => IncompleteReason::SpeechOff,
        WireIncompleteReason::Replaced => IncompleteReason::Replaced,
        WireIncompleteReason::SttFailed => IncompleteReason::SttFailed,
        WireIncompleteReason::Other => IncompleteReason::Other,
    }
}

fn conversation_from_wire(c: WireConversation) -> ConversationView {
    let mut v = ConversationView::default();
    v.id = c.id;
    v.activity = match c.activity {
        WireActivity::Idle => UserActivity::Idle,
        WireActivity::Recording => UserActivity::Recording,
        WireActivity::Transcribing => UserActivity::Transcribing,
        WireActivity::AwaitingReply => UserActivity::AwaitingReply,
    };
    v.live = c.live;
    v.draft = c.draft;
    v.entries = c.entries.into_iter().map(entry_from_wire).collect();
    v.state = list_state_from_wire(c.state);
    v.mic = mic_from_wire(c.mic);
    v.transcriber = service_from_wire(c.transcriber);
    v.notice = c.notice.map(|n| match n {
        WireNotice::Incomplete(i) => Notice::Incomplete {
            reason: incomplete_from_wire(i.reason),
            has_text: i.has_text,
        },
        WireNotice::SilenceCut => Notice::SilenceCut,
        WireNotice::SafetyCut => Notice::SafetyCut,
    });
    v.read_only = c.read_only;
    v.agents = c.agents;
    v.default_agent = c.default_agent;
    v.notify_device = c.notify_device;
    v.has_older = c.has_older;
    v.older_from = c.older_from;
    v.listen = c.listen.map(listen_from_wire);
    v.learned = c.learned.map(|l| {
        Box::new(LearnedView::new(
            l.seq,
            l.entries
                .into_iter()
                .filter_map(vocab_entry_from_wire)
                .collect(),
        ))
    });
    v
}

fn older_from_wire(p: WireOlderPage) -> OlderPage {
    let mut o = OlderPage::default();
    o.conversation = p.conversation;
    o.entries = p.entries.into_iter().map(entry_from_wire).collect();
    o.has_more = p.has_more;
    o.next = p.next;
    o
}

fn history_id(e: &WireEntry) -> Option<&String> {
    match e {
        WireEntry::Message(m) => m.history_id.as_ref(),
        WireEntry::Turn(t) => t.history_id.as_ref(),
    }
}

/// History, as the core's `Entry::is_history`: a past message or a turn without a run id.
fn is_history(e: &WireEntry) -> bool {
    match e {
        WireEntry::Message(m) => m.state == WireMessageState::Past,
        WireEntry::Turn(t) => t.turn_id.is_empty(),
    }
}

/// The oldest entries of `entries` were dropped to fit a frame: paging now starts before the
/// oldest history entry still there, as the core's `older_from` (none left, or it has no id:
/// unknown), so the app never skips what went nor pages back over what it has.
fn oldest_history_id(entries: &[WireEntry]) -> Option<String> {
    entries
        .iter()
        .find(|e| is_history(e))
        .and_then(history_id)
        .cloned()
}

/// The longest text of `entries` (a message's text or a turn's reply), if any is non-empty.
fn longest_text(entries: &mut [WireEntry]) -> Option<&mut String> {
    entries
        .iter_mut()
        .map(|e| match e {
            WireEntry::Message(m) => &mut m.text,
            WireEntry::Turn(t) => &mut t.reply,
        })
        .max_by_key(|s| s.len())
        .filter(|s| !s.is_empty())
}

/// Encodes an older page so the frame ALWAYS fits: the oldest entries go first (then
/// `has_more`, so the app can still ask for them), then the longest text is halved. Like the
/// view, lossy only in the extreme: the core bounds a page well below a frame. `next` always
/// follows the oldest entry sent, so the app goes on from there.
fn encode_older(mut p: WireOlderPage) -> Result<Vec<u8>, IpcError> {
    // Each entry is sized once (one comma each) and the oldest are dropped until the sum fits;
    // the loop below re-checks the whole frame.
    let sizes = p
        .entries
        .iter()
        .map(|e| serde_json::to_vec(e).map(|b| b.len() + 1))
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| IpcError::Malformed)?;
    let shell = WireOlderPage {
        conversation: p.conversation.clone(),
        entries: Vec::new(),
        has_more: true,
        next: p.next.clone(),
    };
    let mut total = serde_json::to_vec(&WireResponse::OlderPage(shell))
        .map_err(|_| IpcError::Malformed)?
        .len()
        + sizes.iter().sum::<usize>();
    let mut drop = 0;
    while p.entries.len() - drop > 1 && total > MAX_FRAME_BYTES {
        total -= sizes[drop];
        drop += 1;
    }
    if drop > 0 {
        p.entries.drain(..drop);
        p.has_more = true;
        p.next = oldest_history_id(&p.entries);
    }
    loop {
        let body = serde_json::to_vec(&WireResponse::OlderPage(p.clone()))
            .map_err(|_| IpcError::Malformed)?;
        if body.len() <= MAX_FRAME_BYTES {
            return Ok(body);
        }
        if p.entries.len() > 1 {
            p.entries.remove(0);
            p.has_more = true;
            p.next = oldest_history_id(&p.entries);
            continue;
        }
        if drop_older_steps(&mut p.entries) {
            continue;
        }
        if let Some(longest) = longest_text(&mut p.entries) {
            halve(longest);
            continue;
        }
        // Only gateway-controlled ids, names and codes left (defence in depth, as the view).
        if !p.entries.is_empty() {
            p.entries.clear();
            p.has_more = true;
            p.next = None;
        } else if !p.conversation.is_empty() {
            p.conversation.clear();
        } else {
            return Err(IpcError::TooLarge {
                len: body.len(),
                max: MAX_FRAME_BYTES,
            });
        }
    }
}

/// Drops the older half of the steps of the turn with the most (headers go before any text).
/// `false`: no steps left.
fn drop_older_steps(entries: &mut [WireEntry]) -> bool {
    let Some(steps) = entries
        .iter_mut()
        .filter_map(|e| match e {
            WireEntry::Turn(t) => Some(&mut t.steps),
            WireEntry::Message(_) => None,
        })
        .max_by_key(|s| s.len())
        .filter(|s| !s.is_empty())
    else {
        return false;
    };
    steps.drain(..steps.len().div_ceil(2));
    true
}

/// Leaves out (counted) the files of the oldest turn that has some: the last thing before the
/// entries themselves, once no text is left. `false`: no files left.
fn drop_older_files(entries: &mut [WireEntry]) -> bool {
    let Some(t) = entries.iter_mut().find_map(|e| match e {
        WireEntry::Turn(t) if !t.files.is_empty() => Some(t),
        _ => None,
    }) else {
        return false;
    };
    let n = u32::try_from(t.files.len()).unwrap_or(u32::MAX);
    t.files_left_out = t.files_left_out.saturating_add(n);
    t.files.clear();
    true
}

/// Halves `s` at a char boundary (never empty -> never loops on an empty string).
fn halve(s: &mut String) {
    let mut cut = s.len() / 2;
    while !s.is_char_boundary(cut) {
        cut -= 1;
    }
    s.truncate(cut);
}

/// Borrowing twin of `WireResponse::Conversation` (same tag attributes, same bytes): one push per
/// streamed token must not clone a view of up to 64 KiB just to serialize it.
#[derive(Serialize)]
#[serde(tag = "type", content = "data", rename_all = "snake_case")]
enum ConversationRef<'a> {
    Conversation(&'a WireConversation),
}

/// Encodes a conversation so the frame ALWAYS fits `MAX_FRAME_BYTES`, whatever the content
/// (JSON escaping can make text up to 6x larger): drops the oldest entries first, then halves the
/// longest text field. Lossy only in that extreme; the core keeps its own budget well below.
/// `c` is left as it was sent (cut, in that extreme).
fn encode_conversation(c: &mut WireConversation) -> Result<Vec<u8>, IpcError> {
    encode_conversation_cut(c).map(|(body, _)| body)
}

/// [`encode_conversation`], and whether it had to cut.
fn encode_conversation_cut(c: &mut WireConversation) -> Result<(Vec<u8>, bool), IpcError> {
    let mut cut = false;
    loop {
        let body = serde_json::to_vec(&ConversationRef::Conversation(c))
            .map_err(|_| IpcError::Malformed)?;
        if body.len() <= MAX_FRAME_BYTES {
            return Ok((body, cut));
        }
        cut = true;
        // The newest history entry never goes (texts are halved instead): it is the app's cursor,
        // and paging from the core's own `older_from` would skip what the frame left out.
        let last_history =
            c.entries.first().is_some_and(is_history) && !c.entries.iter().skip(1).any(is_history);
        if c.entries.len() > 1 && !last_history {
            if is_history(&c.entries.remove(0)) {
                // History left the view: it is older history now, and paging starts after it.
                c.has_older = true;
                c.older_from = oldest_history_id(&c.entries);
            }
            continue;
        }
        // The step headers go before any text (the core keeps them to half the text budget).
        if drop_older_steps(&mut c.entries) {
            continue;
        }
        let mut fields: Vec<&mut String> = vec![&mut c.live];
        if let Some(d) = c.draft.as_mut() {
            fields.push(d);
        }
        for e in &mut c.entries {
            fields.push(match e {
                WireEntry::Message(m) => &mut m.text,
                WireEntry::Turn(t) => &mut t.reply,
            });
        }
        if let Some(longest) = fields
            .into_iter()
            .max_by_key(|s| s.len())
            .filter(|s| !s.is_empty())
        {
            halve(longest);
            continue;
        }
        if drop_older_files(&mut c.entries) {
            continue;
        }
        // Only gateway-controlled ids, names and codes left: drop them rather than fail the push
        // forever (the core bounds them, so this is defence in depth).
        if !c.entries.is_empty() {
            c.entries.clear();
            c.older_from = None;
        } else if !c.agents.is_empty() || c.default_agent.is_some() {
            c.agents.clear();
            c.default_agent = None;
        } else if c.learned.is_some() {
            c.learned = None;
        } else if c.id.is_some() {
            c.id = None;
        } else {
            return Err(IpcError::TooLarge {
                len: body.len(),
                max: MAX_FRAME_BYTES,
            });
        }
    }
}

// ---- incremental conversation (v23) -------------------------------------------------------

/// Borrowing twin of `WireResponse::ConversationPatch` (same bytes).
#[derive(Serialize)]
#[serde(tag = "type", content = "data", rename_all = "snake_case")]
enum PatchRef<'a> {
    ConversationPatch(&'a WireConversationPatch),
}

/// Server side of one connection (v23): encodes responses like [`encode_response`], but a
/// conversation goes whole only when it must (the first one, after `conversation_subscribed`,
/// another `id` or `state`, nothing left in common, a patch too large for a frame) and otherwise
/// as a [`WireConversationPatch`] against what THIS connection was last sent (cut included), so a
/// slow reader that skipped versions of the watch still gets an exact patch: the reader always
/// holds what `decode_response(encode_response(v))` would give, cut included. Keeps one copy of
/// the last view sent (at most one frame of it). The frames must reach the peer in order and none may
/// be lost: a failed or late write closes the connection (the core does), and a new one starts
/// with a whole view.
#[derive(Debug, Default)]
pub struct ResponseEncoder {
    sent: Option<WireConversation>,
    /// `sent` was cut to fit a frame: the next view is cut the same way before it is compared.
    cut: bool,
    /// Upper bound of the length of `sent` as a whole frame (exact after a whole view).
    sent_len: usize,
    seq: u32,
}

impl ResponseEncoder {
    /// Wiped on drop like [`encode_response`]: a `GatewayPart` may carry a device key or a
    /// pairing code (v24).
    pub fn encode(&mut self, r: IpcResponse) -> Result<Zeroizing<Vec<u8>>, IpcError> {
        match r {
            IpcResponse::Conversation(v) => self
                .conversation(conversation_to_wire(v))
                .map(Zeroizing::new),
            IpcResponse::ConversationSubscribed => {
                // Answers a (re)subscription: the next view goes whole.
                self.sent = None;
                encode_response(IpcResponse::ConversationSubscribed)
            }
            other => encode_response(other),
        }
    }

    fn conversation(&mut self, mut new: WireConversation) -> Result<Vec<u8>, IpcError> {
        // While views do not fit a frame, the reader has them cut: patch cut against cut (the
        // whole encode then costs what it cost before v23, only in that extreme).
        let mut whole = None;
        if self.cut {
            whole = Some(encode_conversation_cut(&mut new)?);
        }
        if let Some(old) = self.sent.take() {
            let mut patch = self.patch(&old, &new)?;
            // `sent_len + patch` bounds the length of the whole view from above. Only when the
            // bound passes a frame, measure it: if it no longer fits, the reader must get it cut,
            // exactly as a whole view would show it.
            if whole.is_none()
                && patch
                    .as_ref()
                    .is_some_and(|(body, _)| self.sent_len + body.len() > MAX_FRAME_BYTES)
            {
                let w = encode_conversation_cut(&mut new)?;
                if w.1 {
                    patch = self.patch(&old, &new)?;
                }
                whole = Some(w);
            }
            if let Some((body, seq)) = patch {
                self.seq = seq;
                // Out of the extreme as soon as a view fits again.
                self.cut = whole.as_ref().is_some_and(|(_, cut)| *cut);
                self.sent_len = match &whole {
                    Some((w, _)) => w.len(),
                    None => self.sent_len + body.len(),
                };
                self.sent = Some(new);
                return Ok(body);
            }
        }
        let (body, cut) = match whole {
            Some(w) => w,
            None => encode_conversation_cut(&mut new)?,
        };
        self.seq = 0;
        self.cut = cut;
        self.sent_len = body.len();
        self.sent = Some(new);
        Ok(body)
    }

    /// The patch from `old` to `new` and its seq, if there is one and it fits a frame.
    fn patch(
        &self,
        old: &WireConversation,
        new: &WireConversation,
    ) -> Result<Option<(Vec<u8>, u32)>, IpcError> {
        let Some(p) = conversation_patch(old, new, self.seq.wrapping_add(1)) else {
            return Ok(None);
        };
        let body = serde_json::to_vec(&PatchRef::ConversationPatch(&p))
            .map_err(|_| IpcError::Malformed)?;
        Ok((body.len() <= MAX_FRAME_BYTES).then_some((body, p.seq)))
    }
}

/// Client side of one connection (v23): like [`decode_response`], and applies each
/// `conversation_patch` to the last view, answering the whole `IpcResponse::Conversation`. A
/// patch that does not apply exactly is `Malformed` and leaves no view until the next whole one
/// (re-subscribe to get it).
#[derive(Debug, Default)]
pub struct ResponseDecoder {
    view: Option<WireConversation>,
    seq: u32,
}

impl ResponseDecoder {
    pub fn decode(&mut self, body: &[u8]) -> Result<IpcResponse, IpcError> {
        match serde_json::from_slice::<WireResponse>(body).map_err(|_| IpcError::Malformed)? {
            WireResponse::Conversation(c) => {
                self.seq = 0;
                self.view = Some(c.clone());
                Ok(IpcResponse::Conversation(conversation_from_wire(c)))
            }
            WireResponse::ConversationPatch(p) => {
                let Some(mut view) = self.view.take() else {
                    return Err(IpcError::Malformed);
                };
                let seq = p.seq;
                apply_conversation_patch(&mut view, self.seq, p)?;
                self.seq = seq;
                self.view = Some(view.clone());
                Ok(IpcResponse::Conversation(conversation_from_wire(view)))
            }
            WireResponse::ConversationSubscribed => {
                self.view = None;
                Ok(IpcResponse::ConversationSubscribed)
            }
            other => response_from_wire(other),
        }
    }
}

/// Applies `p` to `view`, the conversation after the frame numbered `seq`. All or nothing: on
/// `Err` (`Malformed`) `view` is untouched.
pub fn apply_conversation_patch(
    view: &mut WireConversation,
    seq: u32,
    p: WireConversationPatch,
) -> Result<(), IpcError> {
    let drop = usize::try_from(p.drop).map_err(|_| IpcError::Malformed)?;
    let keep = usize::try_from(p.keep).map_err(|_| IpcError::Malformed)?;
    let end = drop
        .checked_add(keep)
        .filter(|&e| e <= view.entries.len())
        .ok_or(IpcError::Malformed)?;
    let appendable = p.append.is_none()
        || (keep > 0 && matches!(view.entries.get(end - 1), Some(WireEntry::Turn(_))));
    let count = keep.checked_add(p.tail.len());
    if p.seq != seq.wrapping_add(1)
        || !appendable
        || count != usize::try_from(p.count).ok()
        || p.head.as_ref().is_some_and(|h| !h.entries.is_empty())
    {
        return Err(IpcError::Malformed);
    }
    view.entries.truncate(end);
    view.entries.drain(..drop);
    if let (Some(a), Some(WireEntry::Turn(t))) = (p.append, view.entries.last_mut()) {
        t.reply.push_str(&a);
    }
    view.entries.extend(p.tail);
    if let Some(mut head) = p.head {
        head.entries = std::mem::take(&mut view.entries);
        *view = head;
    }
    Ok(())
}

/// The patch from `old` to `new`, or `None` when `new` must go whole (another conversation,
/// its history (re)read, or nothing in common).
fn conversation_patch(
    old: &WireConversation,
    new: &WireConversation,
    seq: u32,
) -> Option<WireConversationPatch> {
    if old.id != new.id || old.state != new.state {
        return None;
    }
    let (o, n) = (&old.entries, &new.entries);
    // The core drops the oldest entries first and changes or adds only at the end: find where
    // the new ones start among the old ones, then how far they stay the same.
    let first = n.first()?;
    let drop = o
        .iter()
        .position(|e| e == first || grown(e, first).is_some())?;
    let mut keep = o[drop..].iter().zip(n).take_while(|(a, b)| a == b).count();
    let mut append = None;
    if let (Some(a), Some(b)) = (o.get(drop + keep), n.get(keep))
        && let Some(more) = grown(a, b)
    {
        append = Some(more.to_owned());
        keep += 1;
    }
    if keep == 0 {
        return None;
    }
    Some(WireConversationPatch {
        seq,
        head: (!same_head(old, new)).then(|| head_of(new)),
        drop: u32::try_from(drop).ok()?,
        keep: u32::try_from(keep).ok()?,
        append,
        tail: n[keep..].to_vec(),
        count: u32::try_from(n.len()).ok()?,
    })
}

/// What `b`'s reply adds to `a`'s when `b` is turn `a` with only a longer reply.
fn grown<'b>(a: &WireEntry, b: &'b WireEntry) -> Option<&'b str> {
    let (WireEntry::Turn(a), WireEntry::Turn(b)) = (a, b) else {
        return None;
    };
    let WireTurn {
        turn_id,
        source,
        by_name,
        by_self,
        reply,
        progress,
        tool,
        outcome,
        error_code,
        history_id,
        steps,
        files,
        files_left_out,
    } = a;
    let more = b
        .reply
        .strip_prefix(reply.as_str())
        .filter(|m| !m.is_empty())?;
    (*turn_id == b.turn_id
        && *source == b.source
        && *by_name == b.by_name
        && *by_self == b.by_self
        && *progress == b.progress
        && *tool == b.tool
        && *outcome == b.outcome
        && *error_code == b.error_code
        && *history_id == b.history_id
        && *steps == b.steps
        && *files == b.files
        && *files_left_out == b.files_left_out)
        .then_some(more)
}

/// Every field but `entries` is equal.
fn same_head(a: &WireConversation, b: &WireConversation) -> bool {
    let WireConversation {
        id,
        activity,
        live,
        draft,
        entries: _,
        state,
        mic,
        transcriber,
        notice,
        read_only,
        agents,
        default_agent,
        notify_device,
        has_older,
        older_from,
        listen,
        learned,
    } = a;
    *id == b.id
        && *activity == b.activity
        && *live == b.live
        && *draft == b.draft
        && *state == b.state
        && *mic == b.mic
        && *transcriber == b.transcriber
        && *notice == b.notice
        && *read_only == b.read_only
        && *agents == b.agents
        && *default_agent == b.default_agent
        && *notify_device == b.notify_device
        && *has_older == b.has_older
        && *older_from == b.older_from
        && *listen == b.listen
        && *learned == b.learned
}

/// `c` without its entries.
fn head_of(c: &WireConversation) -> WireConversation {
    let WireConversation {
        id,
        activity,
        live,
        draft,
        entries: _,
        state,
        mic,
        transcriber,
        notice,
        read_only,
        agents,
        default_agent,
        notify_device,
        has_older,
        older_from,
        listen,
        learned,
    } = c;
    WireConversation {
        id: id.clone(),
        activity: *activity,
        live: live.clone(),
        draft: draft.clone(),
        entries: Vec::new(),
        state: *state,
        mic: *mic,
        transcriber: *transcriber,
        notice: *notice,
        read_only: *read_only,
        agents: agents.clone(),
        default_agent: default_agent.clone(),
        notify_device: *notify_device,
        has_older: *has_older,
        older_from: older_from.clone(),
        listen: listen.clone(),
        learned: learned.clone(),
    }
}

/// Encodes the list so the frame ALWAYS fits: the last (oldest) conversations go first.
fn encode_list(mut c: WireConversations) -> Result<Vec<u8>, IpcError> {
    loop {
        let body = serde_json::to_vec(&WireResponse::Conversations(c.clone()))
            .map_err(|_| IpcError::Malformed)?;
        if body.len() <= MAX_FRAME_BYTES {
            return Ok(body);
        }
        if c.conversations.pop().is_none() {
            return Err(IpcError::TooLarge {
                len: body.len(),
                max: MAX_FRAME_BYTES,
            });
        }
    }
}

/// Encodes the catalogue so the frame always fits (it does by its bounds; this only guards a
/// change of them): the last groups go first.
fn encode_groups(mut g: WireConversationGroups) -> Result<Vec<u8>, IpcError> {
    loop {
        let body = serde_json::to_vec(&WireResponse::ConversationGroups(g.clone()))
            .map_err(|_| IpcError::Malformed)?;
        if body.len() <= MAX_FRAME_BYTES {
            return Ok(body);
        }
        if g.groups.as_mut().and_then(Vec::pop).is_none() {
            return Err(IpcError::TooLarge {
                len: body.len(),
                max: MAX_FRAME_BYTES,
            });
        }
    }
}

fn group_failure_to_wire(f: GroupFailure) -> WireGroupFailure {
    match f {
        GroupFailure::Invalid => WireGroupFailure::Invalid,
        GroupFailure::NotFound => WireGroupFailure::NotFound,
        GroupFailure::Exists => WireGroupFailure::Exists,
        GroupFailure::TooMany => WireGroupFailure::TooMany,
        GroupFailure::Forbidden => WireGroupFailure::Forbidden,
        GroupFailure::Unavailable => WireGroupFailure::Unavailable,
        // NotReady and any future reason: «try again».
        _ => WireGroupFailure::NotReady,
    }
}

fn group_failure_from_wire(f: WireGroupFailure) -> GroupFailure {
    match f {
        WireGroupFailure::Invalid => GroupFailure::Invalid,
        WireGroupFailure::NotFound => GroupFailure::NotFound,
        WireGroupFailure::Exists => GroupFailure::Exists,
        WireGroupFailure::TooMany => GroupFailure::TooMany,
        WireGroupFailure::Forbidden => GroupFailure::Forbidden,
        WireGroupFailure::Unavailable => GroupFailure::Unavailable,
        WireGroupFailure::NotReady => GroupFailure::NotReady,
    }
}

fn status_to_wire(s: StatusReport) -> WireStatus {
    WireStatus {
        link: s.link,
        phase: phase_to_wire(s.phase),
        gateway: s.gateway.map(|g| gateway_to_wire(*g)),
        sessions: s.sessions,
        turns_completed: s.turns_completed,
        boot_mode: s.boot_mode,
        peer_check: match s.peer_check {
            PeerCheck::SameSigner => WirePeerCheck::SameSigner,
            _ => WirePeerCheck::UidOnly,
        },
        transcriber: service_to_wire(s.transcriber),
        tts: service_to_wire(s.tts),
        read_only: s.read_only,
        account: s.account.map(|a| account_to_wire(*a)),
        orchestrator: service_to_wire(s.orchestrator),
        outages: s
            .outages
            .into_iter()
            .map(|o| WireOutage {
                at_ms: o.at_ms,
                secs: o.secs,
            })
            .collect(),
    }
}

fn status_from_wire(s: WireStatus) -> StatusReport {
    StatusReport::new(
        s.link,
        phase_from_wire(s.phase),
        s.gateway.map(gateway_from_wire),
        s.sessions,
        s.turns_completed,
        s.boot_mode,
        match s.peer_check {
            WirePeerCheck::SameSigner => PeerCheck::SameSigner,
            WirePeerCheck::UidOnly => PeerCheck::UidOnly,
        },
    )
    .with_voice(service_from_wire(s.transcriber), service_from_wire(s.tts))
    .with_read_only(s.read_only)
    .with_account(s.account.map(account_from_wire))
    .with_orchestrator(service_from_wire(s.orchestrator))
    .with_outages(
        s.outages
            .into_iter()
            .map(|o| Outage {
                at_ms: o.at_ms,
                secs: o.secs,
            })
            .collect(),
    )
}

fn approval_to_wire(a: ApprovalView) -> WireApproval {
    WireApproval {
        id: a.id,
        conversation: a.conversation,
        kind: match a.kind {
            ApprovalKind::Exec => WireApprovalKind::Exec,
            ApprovalKind::Plugin => WireApprovalKind::Plugin,
            _ => WireApprovalKind::Other,
        },
        title: a.title,
        summary: a.summary,
        risk: match a.risk {
            ApprovalRisk::Normal => WireApprovalRisk::Normal,
            // High and any future risk: the safe side.
            _ => WireApprovalRisk::High,
        },
        expires_at: a.expires_at,
        resolved: a.resolved.map(|r| WireApprovalResolution {
            decision: match r.decision {
                ApprovalDecision::Approved => WireApprovalDecision::Approved,
                ApprovalDecision::Denied => WireApprovalDecision::Denied,
                ApprovalDecision::Expired => WireApprovalDecision::Expired,
                _ => WireApprovalDecision::Resolved,
            },
            by: r.by,
        }),
        cut: a.cut,
    }
}

fn approval_from_wire(a: WireApproval) -> ApprovalView {
    let mut v = ApprovalView::default();
    v.id = a.id;
    v.conversation = a.conversation;
    v.kind = match a.kind {
        WireApprovalKind::Exec => ApprovalKind::Exec,
        WireApprovalKind::Plugin => ApprovalKind::Plugin,
        WireApprovalKind::Other => ApprovalKind::Other,
    };
    v.title = a.title;
    v.summary = a.summary;
    v.risk = match a.risk {
        WireApprovalRisk::Normal => ApprovalRisk::Normal,
        WireApprovalRisk::High => ApprovalRisk::High,
    };
    v.expires_at = a.expires_at;
    v.cut = a.cut;
    v.resolved = a.resolved.map(|r| {
        ApprovalResolution::new(
            match r.decision {
                WireApprovalDecision::Approved => ApprovalDecision::Approved,
                WireApprovalDecision::Denied => ApprovalDecision::Denied,
                WireApprovalDecision::Expired => ApprovalDecision::Expired,
                WireApprovalDecision::Resolved => ApprovalDecision::Resolved,
            },
            r.by,
        )
    });
    v
}

fn running_to_wire(t: RunningTurn) -> WireRunningTurn {
    WireRunningTurn {
        conversation: t.conversation,
        turn_id: t.turn_id,
        since_ms: t.since_ms,
        progress: t.progress.map(progress_to_wire),
        tool: t.tool,
        steps: t.steps.into_iter().map(step_to_wire).collect(),
        steps_left_out: t.steps_left_out,
    }
}

fn running_from_wire(w: WireRunningTurn) -> RunningTurn {
    let mut t = RunningTurn::default();
    t.conversation = w.conversation;
    t.turn_id = w.turn_id;
    t.since_ms = w.since_ms;
    t.progress = w.progress.map(progress_from_wire);
    t.tool = w.tool;
    t.steps = w.steps.into_iter().map(step_from_wire).collect();
    t.steps_left_out = w.steps_left_out;
    t
}

/// Encodes the running turns so the frame ALWAYS fits: the turns with most steps lose the oldest
/// half of them first; a turn (the oldest) goes only when no step is left.
fn encode_activity(turns: Vec<RunningTurn>) -> Result<Vec<u8>, IpcError> {
    let mut a = WireRunningTurns {
        turns: turns.into_iter().map(running_to_wire).collect(),
    };
    loop {
        let body = serde_json::to_vec(&WireResponse::Activity(a.clone()))
            .map_err(|_| IpcError::Malformed)?;
        if body.len() <= MAX_FRAME_BYTES {
            return Ok(body);
        }
        let most = a.turns.iter().map(|t| t.steps.len()).max().unwrap_or(0);
        if most > 0 {
            // All the long ones at once: a full set is encoded a few times, not hundreds.
            for t in &mut a.turns {
                let out = t.steps.len().saturating_sub(most / 2);
                t.steps.drain(..out);
                t.steps_left_out += u32::try_from(out).unwrap_or(u32::MAX);
            }
        } else if a.turns.is_empty() {
            return Err(IpcError::TooLarge {
                len: body.len(),
                max: MAX_FRAME_BYTES,
            });
        } else {
            a.turns.remove(0);
        }
    }
}

fn approvals_to_wire(v: ApprovalsView) -> WireApprovals {
    WireApprovals {
        items: v.items.into_iter().map(approval_to_wire).collect(),
        can_approve_high: v.can_approve_high,
    }
}

fn approvals_from_wire(w: WireApprovals) -> ApprovalsView {
    let mut v = ApprovalsView::default();
    v.items = w.items.into_iter().map(approval_from_wire).collect();
    v.can_approve_high = w.can_approve_high;
    v
}

fn outcome_to_wire(o: ApprovalOutcome) -> WireApprovalOutcome {
    match o {
        ApprovalOutcome::Done => WireApprovalOutcome::Done,
        ApprovalOutcome::AlreadyResolved => WireApprovalOutcome::AlreadyResolved,
        ApprovalOutcome::Gone => WireApprovalOutcome::Gone,
        ApprovalOutcome::Forbidden => WireApprovalOutcome::Forbidden,
        ApprovalOutcome::Retry => WireApprovalOutcome::Retry,
        _ => WireApprovalOutcome::NotReady,
    }
}

fn outcome_from_wire(o: WireApprovalOutcome) -> ApprovalOutcome {
    match o {
        WireApprovalOutcome::Done => ApprovalOutcome::Done,
        WireApprovalOutcome::AlreadyResolved => ApprovalOutcome::AlreadyResolved,
        WireApprovalOutcome::Gone => ApprovalOutcome::Gone,
        WireApprovalOutcome::Forbidden => ApprovalOutcome::Forbidden,
        WireApprovalOutcome::Retry => ApprovalOutcome::Retry,
        WireApprovalOutcome::NotReady => ApprovalOutcome::NotReady,
    }
}

/// Shortest text `encode_approvals` still halves («…» is 3 bytes, so it always shrinks).
const CUT_MIN_BYTES: usize = 8;

/// Encodes the approvals so the frame ALWAYS fits (`ports::ipc` documents the budget): resolved
/// items go first (they only show «Aprobado por …» for a moment), then the longest title or
/// summary is halved, gets «…» and its item `cut = true` (the app's signal, not the «…»); a
/// pending item is dropped (the newest) only when no text is left to cut.
fn encode_approvals(mut v: WireApprovals) -> Result<Vec<u8>, IpcError> {
    // shortcut: re-clones and re-serialises the view on every pass, cap title/summary at ingest in PR 2
    loop {
        let body = serde_json::to_vec(&WireResponse::Approvals(v.clone()))
            .map_err(|_| IpcError::Malformed)?;
        if body.len() <= MAX_FRAME_BYTES {
            return Ok(body);
        }
        if let Some(i) = v.items.iter().rposition(|a| a.resolved.is_some()) {
            v.items.remove(i);
            continue;
        }
        if let Some(a) = v
            .items
            .iter_mut()
            .filter(|a| a.title.len().max(a.summary.len()) > CUT_MIN_BYTES)
            .max_by_key(|a| a.title.len().max(a.summary.len()))
        {
            let s = if a.summary.len() >= a.title.len() {
                &mut a.summary
            } else {
                &mut a.title
            };
            halve(s);
            s.push('…');
            a.cut = true;
            continue;
        }
        if v.items.pop().is_none() {
            return Err(IpcError::TooLarge {
                len: body.len(),
                max: MAX_FRAME_BYTES,
            });
        }
    }
}

fn alert_kind_to_wire(k: AlertKind) -> WireAlertKind {
    match k {
        AlertKind::Timer => WireAlertKind::Timer,
        AlertKind::Order => WireAlertKind::Order,
        _ => WireAlertKind::Reminder,
    }
}

fn alert_kind_from_wire(k: WireAlertKind) -> AlertKind {
    match k {
        WireAlertKind::Timer => AlertKind::Timer,
        WireAlertKind::Reminder => AlertKind::Reminder,
        WireAlertKind::Order => AlertKind::Order,
    }
}

/// An outcome with no wire form is said as unknown: the alert still shows.
fn order_outcome_to_wire(o: OrderOutcome) -> Option<WireOrderOutcome> {
    Some(match o {
        OrderOutcome::Done => WireOrderOutcome::Done,
        OrderOutcome::Failed => WireOrderOutcome::Failed,
        OrderOutcome::Unconfirmed => WireOrderOutcome::Unconfirmed,
        OrderOutcome::Waiting => WireOrderOutcome::Waiting,
        OrderOutcome::Paused => WireOrderOutcome::Paused,
        OrderOutcome::Limit => WireOrderOutcome::Limit,
        _ => return None,
    })
}

fn order_outcome_from_wire(o: WireOrderOutcome) -> OrderOutcome {
    match o {
        WireOrderOutcome::Done => OrderOutcome::Done,
        WireOrderOutcome::Failed => OrderOutcome::Failed,
        WireOrderOutcome::Unconfirmed => OrderOutcome::Unconfirmed,
        WireOrderOutcome::Waiting => OrderOutcome::Waiting,
        WireOrderOutcome::Paused => OrderOutcome::Paused,
        WireOrderOutcome::Limit => OrderOutcome::Limit,
    }
}

fn alert_to_wire(a: AlertView) -> WireAlert {
    WireAlert {
        id: a.id,
        kind: alert_kind_to_wire(a.kind),
        text: a.text,
        due_ms: a.due_ms,
        late: a.late,
        ring: a.ring,
        ring_until_ms: a.ring_until_ms,
        home: a.home,
        conversation: a.conversation,
        voice: a.voice.map(listen_state_to_wire),
        outcome: a.outcome.and_then(order_outcome_to_wire),
        sticky: a.sticky,
    }
}

fn alert_from_wire(w: WireAlert) -> AlertView {
    let mut a = AlertView::default();
    a.id = w.id;
    a.kind = alert_kind_from_wire(w.kind);
    a.text = w.text;
    a.due_ms = w.due_ms;
    a.late = w.late;
    a.ring = w.ring;
    a.ring_until_ms = w.ring_until_ms;
    a.home = w.home;
    a.conversation = w.conversation;
    a.voice = w.voice.map(listen_state_from_wire);
    a.outcome = w.outcome.map(order_outcome_from_wire);
    a.sticky = w.sticky;
    a
}

fn automation_to_wire(a: AutomationView) -> WireAutomation {
    let day = |d: Weekday| match d {
        Weekday::Mon => WireWeekday::Mon,
        Weekday::Tue => WireWeekday::Tue,
        Weekday::Wed => WireWeekday::Wed,
        Weekday::Thu => WireWeekday::Thu,
        Weekday::Fri => WireWeekday::Fri,
        Weekday::Sat => WireWeekday::Sat,
        Weekday::Sun => WireWeekday::Sun,
    };
    WireAutomation {
        id: a.id,
        kind: alert_kind_to_wire(a.kind),
        text: a.text,
        next_ms: a.next_ms,
        duration_s: a.duration_s,
        days: a.days.into_iter().map(day).collect(),
        home: a.home,
    }
}

fn automation_from_wire(w: WireAutomation) -> AutomationView {
    let day = |d: WireWeekday| match d {
        WireWeekday::Mon => Weekday::Mon,
        WireWeekday::Tue => Weekday::Tue,
        WireWeekday::Wed => Weekday::Wed,
        WireWeekday::Thu => Weekday::Thu,
        WireWeekday::Fri => Weekday::Fri,
        WireWeekday::Sat => Weekday::Sat,
        WireWeekday::Sun => Weekday::Sun,
    };
    let mut a = AutomationView::default();
    a.id = w.id;
    a.kind = alert_kind_from_wire(w.kind);
    a.text = w.text;
    a.next_ms = w.next_ms;
    a.duration_s = w.duration_s;
    a.days = w.days.into_iter().map(day).collect();
    a.home = w.home;
    a
}

/// Encodes a list so the frame ALWAYS fits: the longest texts are halved («…») until it does; the
/// last item goes only when no text is left to cut (the core puts what matters first).
fn encode_items<T: Clone>(
    mut items: Option<Vec<T>>,
    text: impl Fn(&mut T) -> &mut Option<String>,
    wrap: impl Fn(Option<Vec<T>>) -> WireResponse,
) -> Result<Vec<u8>, IpcError> {
    loop {
        let body = serde_json::to_vec(&wrap(items.clone())).map_err(|_| IpcError::Malformed)?;
        if body.len() <= MAX_FRAME_BYTES {
            return Ok(body);
        }
        let mut texts: Vec<&mut String> = items
            .iter_mut()
            .flatten()
            .filter_map(|i| text(i).as_mut())
            .filter(|t| t.len() > CUT_MIN_BYTES)
            .collect();
        let longest = texts.iter().map(|t| t.len()).max().unwrap_or(0);
        // All the long ones at once: a full list is encoded a dozen times, not hundreds.
        texts.retain(|t| t.len() > longest / 2);
        if !texts.is_empty() {
            for t in texts {
                halve(t);
                t.push('…');
            }
        } else if items.as_mut().and_then(Vec::pop).is_none() {
            return Err(IpcError::TooLarge {
                len: body.len(),
                max: MAX_FRAME_BYTES,
            });
        }
    }
}

/// Server side: port response -> frame body.
/// One response as JSON, wiped on drop: a `GatewayPart` may carry a device key or pairing code.
pub fn encode_response(r: IpcResponse) -> Result<Zeroizing<Vec<u8>>, IpcError> {
    if let IpcResponse::GatewayPart { status, text, last } = r {
        // Pre-sized like `encode_request`; the core cuts parts so that they fit a frame.
        let cap = (text.as_str().len() * 6).min(MAX_FRAME_BYTES) + 256;
        let w = WireResponse::GatewayPart(WireGatewayPart {
            status,
            text: WireGatewayText(text.as_str().to_owned()),
            last,
        });
        let mut out = Zeroizing::new(Vec::with_capacity(cap));
        serde_json::to_writer(&mut *out, &w).map_err(|_| IpcError::Malformed)?;
        return Ok(out);
    }
    encode_plain(r).map(Zeroizing::new)
}

fn encode_plain(r: IpcResponse) -> Result<Vec<u8>, IpcError> {
    let w = match r {
        IpcResponse::Hello { version } => WireResponse::Hello(WireHello { version }),
        IpcResponse::Status(s) => WireResponse::Status(status_to_wire(s)),
        IpcResponse::Refused { reason } => WireResponse::Refused(WireRefused {
            reason: reason.to_owned(),
        }),
        IpcResponse::Subscribed => WireResponse::Subscribed,
        IpcResponse::Event(s) => WireResponse::Event(status_to_wire(s)),
        IpcResponse::Discovered(c) => WireResponse::Discovered(WireDiscovered {
            gateways: c
                .into_iter()
                .map(|c| WireCandidate {
                    address: c.address,
                    name: c.name,
                    version: c.version,
                })
                .collect(),
        }),
        IpcResponse::LoggedIn(g) => WireResponse::LoggedIn(gateway_to_wire(*g)),
        IpcResponse::LoginFailed(f) => WireResponse::LoginFailed(WireLoginFailed {
            reason: login_failure_to_wire(f),
        }),
        IpcResponse::LoggedOut { gateway_reached } => {
            WireResponse::LoggedOut(WireLoggedOut { gateway_reached })
        }
        IpcResponse::Reconnecting => WireResponse::Reconnecting,
        IpcResponse::ConversationSubscribed => WireResponse::ConversationSubscribed,
        IpcResponse::Conversation(c) => return encode_conversation(&mut conversation_to_wire(c)),
        IpcResponse::CaptureStarted => WireResponse::CaptureStarted,
        IpcResponse::CaptureRefused(r) => WireResponse::CaptureRefused(WireCaptureRefused {
            reason: capture_refusal_to_wire(r),
        }),
        IpcResponse::CaptureEnded => WireResponse::CaptureEnded,
        IpcResponse::CaptureModeSet => WireResponse::CaptureModeSet,
        IpcResponse::CaptureLevel(level) => WireResponse::CaptureLevel(WireCaptureLevel { level }),
        IpcResponse::Dictated(d) => WireResponse::Dictated(WireDictated {
            text: d.text,
            partial: d.partial,
            incomplete: d.incomplete.map(incomplete_to_wire),
        }),
        IpcResponse::TextAccepted => WireResponse::TextAccepted,
        IpcResponse::TextRefused(r) => WireResponse::TextRefused(WireTextRefused {
            reason: text_refusal_to_wire(r),
        }),
        IpcResponse::TurnCancelSent => WireResponse::TurnCancelSent,
        IpcResponse::TurnCancelNotReady => WireResponse::TurnCancelNotReady,
        IpcResponse::MicPermission(m) => WireResponse::MicPermission(WireMicPermission {
            state: mic_to_wire(m),
        }),
        IpcResponse::ListSubscribed => WireResponse::ListSubscribed,
        IpcResponse::Conversations(l) => {
            return encode_list(WireConversations {
                conversations: l.conversations.into_iter().map(summary_to_wire).collect(),
                state: list_state_to_wire(l.state),
            });
        }
        IpcResponse::ConversationOpened => WireResponse::ConversationOpened,
        IpcResponse::Withdrawn => WireResponse::Withdrawn,
        IpcResponse::OlderPage(p) => {
            let OlderPage {
                conversation,
                entries,
                has_more,
                next,
                ..
            } = *p;
            return encode_older(WireOlderPage {
                conversation,
                entries: entries.into_iter().filter_map(entry_to_wire).collect(),
                has_more,
                next,
            });
        }
        IpcResponse::NotifyDeviceSet => WireResponse::NotifyDeviceSet,
        IpcResponse::ActionRefused(r) => WireResponse::ActionRefused(WireActionRefused {
            reason: action_refusal_to_wire(r),
        }),
        IpcResponse::ListenStarted => WireResponse::ListenStarted,
        IpcResponse::ListenStopped => WireResponse::ListenStopped,
        IpcResponse::GatewayNext => WireResponse::GatewayNext,
        IpcResponse::SystemStateWatch { on } => {
            WireResponse::SystemStateWatch(WireWatchSystemState { on })
        }
        IpcResponse::SystemState(u) => return encode_system_state(u),
        IpcResponse::VocabularyList(l) => {
            return encode_vocabulary_list(WireVocabularyList {
                kind: vocab_kind_to_wire(l.kind),
                entries: l
                    .entries
                    .into_iter()
                    .filter_map(vocab_entry_to_wire)
                    .collect(),
            });
        }
        IpcResponse::VocabularyAdded(e) => match vocab_entry_to_wire(*e) {
            Some(e) => WireResponse::VocabularyAdded(e),
            None => WireResponse::Refused(WireRefused {
                reason: "unsupported response".to_owned(),
            }),
        },
        IpcResponse::VocabularyDeleted => WireResponse::VocabularyDeleted,
        IpcResponse::VocabularyRefused(f) => {
            WireResponse::VocabularyRefused(WireVocabularyRefused {
                reason: vocab_failure_to_wire(f),
            })
        }
        IpcResponse::ConversationGroups(g) => {
            return encode_groups(WireConversationGroups {
                groups: g.map(|g| g.0),
            });
        }
        IpcResponse::GroupDone => WireResponse::GroupDone,
        IpcResponse::GroupRefused(f) => WireResponse::GroupRefused(WireGroupRefused {
            reason: group_failure_to_wire(f),
        }),
        IpcResponse::GithubState(s) => WireResponse::GithubState(WireGithubStateIs {
            state: s.map(|s| match s {
                GithubState::Open => WireGithubState::Open,
                GithubState::Draft => WireGithubState::Draft,
                GithubState::Merged => WireGithubState::Merged,
                GithubState::Closed => WireGithubState::Closed,
            }),
        }),
        IpcResponse::AlertsSubscribed => WireResponse::AlertsSubscribed,
        IpcResponse::Alerts(v) => {
            return encode_items(
                v.map(|v| v.into_iter().map(alert_to_wire).collect()),
                |a: &mut WireAlert| &mut a.text,
                |alerts| WireResponse::Alerts(WireAlerts { alerts }),
            );
        }
        IpcResponse::Automations(v) => {
            return encode_items(
                v.map(|v| v.into_iter().map(automation_to_wire).collect()),
                |a: &mut WireAutomation| &mut a.text,
                |automations| WireResponse::Automations(WireAutomations { automations }),
            );
        }
        IpcResponse::AlertDone => WireResponse::AlertDone,
        IpcResponse::GatewayFailed(f) => WireResponse::GatewayFailed(WireGatewayFailed {
            reason: gateway_failure_to_wire(f),
        }),
        IpcResponse::ActivityWatch { on } => WireResponse::ActivityWatch(WireWatchActivity { on }),
        IpcResponse::Activity(t) => return encode_activity(t),
        IpcResponse::ApprovalsSubscribed => WireResponse::ApprovalsSubscribed,
        IpcResponse::Approvals(v) => return encode_approvals(approvals_to_wire(v)),
        IpcResponse::ApprovalAnswered(o) => WireResponse::ApprovalAnswered(WireApprovalAnswered {
            outcome: outcome_to_wire(o),
        }),
        IpcResponse::StepIo(io) => WireResponse::StepIo(match io {
            Some(io) => WireStepIo {
                turn: io.turn,
                step: io.step,
                found: true,
                detail: io.detail,
                input: io.input,
                output: io.output,
                cut: io.cut,
            },
            None => WireStepIo {
                turn: String::new(),
                step: 0,
                found: false,
                detail: None,
                input: None,
                output: None,
                cut: false,
            },
        }),
        _ => WireResponse::Refused(WireRefused {
            reason: "unsupported response".to_owned(),
        }),
    };
    serde_json::to_vec(&w).map_err(|_| IpcError::Malformed)
}

/// Client side: frame body -> port response. `Refused` loses its free-text reason (the port
/// type holds only static strings).
/// A `conversation_patch` is `Malformed` here: only a [`ResponseDecoder`] can apply it.
pub fn decode_response(body: &[u8]) -> Result<IpcResponse, IpcError> {
    response_from_wire(
        serde_json::from_slice::<WireResponse>(body).map_err(|_| IpcError::Malformed)?,
    )
}

fn response_from_wire(w: WireResponse) -> Result<IpcResponse, IpcError> {
    Ok(match w {
        WireResponse::Hello(h) => IpcResponse::Hello { version: h.version },
        WireResponse::Status(s) => IpcResponse::Status(status_from_wire(s)),
        WireResponse::Refused(_) => IpcResponse::Refused { reason: "refused" },
        WireResponse::Subscribed => IpcResponse::Subscribed,
        WireResponse::Event(s) => IpcResponse::Event(status_from_wire(s)),
        WireResponse::Discovered(d) => IpcResponse::Discovered(
            d.gateways
                .into_iter()
                .map(|c| GatewayCandidate::new(c.address, c.name, c.version))
                .collect(),
        ),
        WireResponse::LoggedIn(g) => IpcResponse::LoggedIn(Box::new(gateway_from_wire(g))),
        WireResponse::LoginFailed(f) => IpcResponse::LoginFailed(login_failure_from_wire(f.reason)),
        WireResponse::LoggedOut(o) => IpcResponse::LoggedOut {
            gateway_reached: o.gateway_reached,
        },
        WireResponse::Reconnecting => IpcResponse::Reconnecting,
        WireResponse::ConversationSubscribed => IpcResponse::ConversationSubscribed,
        WireResponse::Conversation(c) => IpcResponse::Conversation(conversation_from_wire(c)),
        WireResponse::ConversationPatch(_) => return Err(IpcError::Malformed),
        WireResponse::CaptureStarted => IpcResponse::CaptureStarted,
        WireResponse::CaptureRefused(r) => {
            IpcResponse::CaptureRefused(capture_refusal_from_wire(r.reason))
        }
        WireResponse::CaptureEnded => IpcResponse::CaptureEnded,
        WireResponse::CaptureModeSet => IpcResponse::CaptureModeSet,
        WireResponse::CaptureLevel(l) => IpcResponse::CaptureLevel(l.level),
        WireResponse::Dictated(d) => {
            let mut r = Dictation::new(d.text, d.partial);
            r.incomplete = d.incomplete.map(incomplete_from_wire);
            IpcResponse::Dictated(r)
        }
        WireResponse::TextAccepted => IpcResponse::TextAccepted,
        WireResponse::TextRefused(r) => IpcResponse::TextRefused(text_refusal_from_wire(r.reason)),
        WireResponse::TurnCancelSent => IpcResponse::TurnCancelSent,
        WireResponse::TurnCancelNotReady => IpcResponse::TurnCancelNotReady,
        WireResponse::MicPermission(m) => IpcResponse::MicPermission(mic_from_wire(m.state)),
        WireResponse::ListSubscribed => IpcResponse::ListSubscribed,
        WireResponse::Conversations(l) => {
            let mut list = ConversationList::default();
            list.conversations = l.conversations.into_iter().map(summary_from_wire).collect();
            list.state = list_state_from_wire(l.state);
            IpcResponse::Conversations(list)
        }
        WireResponse::ConversationOpened => IpcResponse::ConversationOpened,
        WireResponse::Withdrawn => IpcResponse::Withdrawn,
        WireResponse::OlderPage(p) => IpcResponse::OlderPage(Box::new(older_from_wire(p))),
        WireResponse::NotifyDeviceSet => IpcResponse::NotifyDeviceSet,
        WireResponse::ActionRefused(r) => {
            IpcResponse::ActionRefused(action_refusal_from_wire(r.reason))
        }
        WireResponse::ListenStarted => IpcResponse::ListenStarted,
        WireResponse::ListenStopped => IpcResponse::ListenStopped,
        WireResponse::GatewayNext => IpcResponse::GatewayNext,
        WireResponse::SystemStateWatch(w) => IpcResponse::SystemStateWatch { on: w.on },
        WireResponse::SystemState(s) => IpcResponse::SystemState(system_state_from_wire(s)),
        WireResponse::VocabularyList(l) => {
            IpcResponse::VocabularyList(Box::new(VocabularyList::new(
                vocab_kind_from_wire(l.kind),
                l.entries
                    .into_iter()
                    .filter_map(vocab_entry_from_wire)
                    .collect(),
            )))
        }
        WireResponse::VocabularyAdded(e) => match vocab_entry_from_wire(e) {
            Some(e) => IpcResponse::VocabularyAdded(Box::new(e)),
            None => return Err(IpcError::Malformed),
        },
        WireResponse::VocabularyDeleted => IpcResponse::VocabularyDeleted,
        WireResponse::VocabularyRefused(r) => {
            IpcResponse::VocabularyRefused(vocab_failure_from_wire(r.reason))
        }
        WireResponse::ConversationGroups(g) => {
            IpcResponse::ConversationGroups(g.groups.map(GroupNames))
        }
        WireResponse::GroupDone => IpcResponse::GroupDone,
        WireResponse::GroupRefused(r) => {
            IpcResponse::GroupRefused(group_failure_from_wire(r.reason))
        }
        WireResponse::GithubState(s) => IpcResponse::GithubState(s.state.map(|s| match s {
            WireGithubState::Open => GithubState::Open,
            WireGithubState::Draft => GithubState::Draft,
            WireGithubState::Merged => GithubState::Merged,
            WireGithubState::Closed => GithubState::Closed,
        })),
        WireResponse::AlertsSubscribed => IpcResponse::AlertsSubscribed,
        WireResponse::Alerts(v) => IpcResponse::Alerts(
            v.alerts
                .map(|v| v.into_iter().map(alert_from_wire).collect()),
        ),
        WireResponse::Automations(v) => IpcResponse::Automations(
            v.automations
                .map(|v| v.into_iter().map(automation_from_wire).collect()),
        ),
        WireResponse::AlertDone => IpcResponse::AlertDone,
        WireResponse::GatewayPart(p) => IpcResponse::GatewayPart {
            status: p.status,
            text: p.text.into(),
            last: p.last,
        },
        WireResponse::GatewayFailed(f) => {
            IpcResponse::GatewayFailed(gateway_failure_from_wire(f.reason))
        }
        WireResponse::ActivityWatch(w) => IpcResponse::ActivityWatch { on: w.on },
        WireResponse::Activity(a) => {
            IpcResponse::Activity(a.turns.into_iter().map(running_from_wire).collect())
        }
        WireResponse::ApprovalsSubscribed => IpcResponse::ApprovalsSubscribed,
        WireResponse::Approvals(v) => IpcResponse::Approvals(approvals_from_wire(v)),
        WireResponse::ApprovalAnswered(a) => {
            IpcResponse::ApprovalAnswered(outcome_from_wire(a.outcome))
        }
        WireResponse::StepIo(w) => IpcResponse::StepIo(w.found.then(|| {
            let mut io = StepIo::default();
            io.turn = w.turn;
            io.step = w.step;
            io.detail = w.detail;
            io.input = w.input;
            io.output = w.output;
            io.cut = w.cut;
            io
        })),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use fogar_ports::ipc::{
        ACTIVITY_STEPS_MAX, ACTIVITY_TURNS_MAX, ALERT_TEXT_MAX_BYTES, ALERTS_MAX,
        APPROVAL_SUMMARY_MAX_BYTES, APPROVAL_TITLE_MAX_BYTES, APPROVALS_MAX, AUTOMATIONS_MAX,
        STEP_DETAIL_VIEW_MAX_BYTES,
    };

    fn report() -> StatusReport {
        StatusReport::new(
            "ready".into(),
            LinkPhase::Ready,
            Some(
                GatewayInfo::new(
                    "http://green-house:8004".into(),
                    "green-house".into(),
                    "1.29.0".into(),
                    "Mac de Sito".into(),
                )
                .with_user("Sito".into()),
            ),
            3,
            7,
            "normal".into(),
            PeerCheck::SameSigner,
        )
        .with_voice(ServiceState::Up, ServiceState::Down)
    }

    /// v9: the account and the orchestrator.
    fn report_v9() -> StatusReport {
        report()
            .with_account(Some(
                AccountInfo::new(
                    "Sito".into(),
                    "sito".into(),
                    "owner".into(),
                    "green-house".into(),
                )
                .with_admin(true)
                .with_permissions(vec!["house.view".into(), "people".into()]),
            ))
            .with_orchestrator(ServiceState::Reconnecting)
            .with_outages(vec![Outage {
                at_ms: 1_766_700_600_000,
                secs: 240,
            }])
    }

    fn v12_requests() -> Vec<IpcRequest> {
        vec![
            IpcRequest::ListVocabulary {
                kind: VocabularyKind::Term,
            },
            IpcRequest::ListVocabulary {
                kind: VocabularyKind::Rule,
            },
            IpcRequest::AddVocabularyTerm {
                term: UserText("main".into()),
            },
            IpcRequest::AddVocabularyRule {
                from: UserText("mina".into()),
                to: UserText("main".into()),
            },
            IpcRequest::DeleteVocabulary {
                kind: VocabularyKind::Term,
                id: 7,
            },
            IpcRequest::DeleteVocabulary {
                kind: VocabularyKind::Rule,
                id: 9,
            },
        ]
    }

    fn learned_entries() -> Vec<VocabularyEntry> {
        vec![
            VocabularyEntry::Term {
                id: 7,
                term: "main".into(),
                learned: true,
            },
            VocabularyEntry::Rule {
                id: 9,
                from: "mina".into(),
                to: "main".into(),
                learned: true,
            },
        ]
    }

    fn v10_responses() -> Vec<IpcResponse> {
        let mut manual = learned_entries();
        for e in &mut manual {
            match e {
                VocabularyEntry::Term { learned, .. } | VocabularyEntry::Rule { learned, .. } => {
                    *learned = false;
                }
                _ => {}
            }
        }
        vec![
            IpcResponse::VocabularyList(Box::new(VocabularyList::new(
                VocabularyKind::Term,
                manual.iter().take(1).cloned().collect(),
            ))),
            IpcResponse::VocabularyList(Box::new(VocabularyList::new(
                VocabularyKind::Rule,
                manual.iter().skip(1).cloned().collect(),
            ))),
            IpcResponse::VocabularyList(Box::new(VocabularyList::new(
                VocabularyKind::Term,
                Vec::new(),
            ))),
            IpcResponse::VocabularyAdded(Box::new(manual[0].clone())),
            IpcResponse::VocabularyAdded(Box::new(manual[1].clone())),
            IpcResponse::VocabularyDeleted,
        ]
        .into_iter()
        .chain(
            [
                VocabularyFailure::Unsupported,
                VocabularyFailure::PersonRequired,
                VocabularyFailure::TooManyWrites,
                VocabularyFailure::Full,
                VocabularyFailure::Conflict,
                VocabularyFailure::Invalid,
                VocabularyFailure::MissingScope,
                VocabularyFailure::NotReady,
                VocabularyFailure::Busy,
            ]
            .map(IpcResponse::VocabularyRefused),
        )
        .collect()
    }

    fn v9_requests() -> Vec<IpcRequest> {
        vec![
            IpcRequest::WatchSystemState { on: true },
            IpcRequest::WatchSystemState { on: false },
        ]
    }

    fn running() -> Vec<RunningTurn> {
        let mut s = StepView::default();
        s.step = 3;
        s.name = Some("exec".into());
        s.state = StepState::Done;
        s.ms = Some(1840);
        s.detail = Some("cargo \"test\"".into());
        let mut a = RunningTurn::default();
        a.conversation = "c-1".into();
        a.turn_id = "t-1".into();
        a.since_ms = Some(1_798_221_600_000);
        a.progress = Some(ProgressKind::Tool);
        a.tool = Some("exec".into());
        a.steps = vec![s];
        a.steps_left_out = 2;
        let mut b = RunningTurn::default();
        b.conversation = "c-2".into();
        b.turn_id = "t-2".into();
        vec![a, b]
    }

    #[test]
    fn the_activity_crosses_the_wire() {
        for (on, json) in [
            (true, r#"{"type":"watch_activity","data":{"on":true}}"#),
            (false, r#"{"type":"watch_activity","data":{"on":false}}"#),
        ] {
            let req = IpcRequest::WatchActivity { on };
            let body = encode_request(&req).unwrap();
            assert_eq!(std::str::from_utf8(&body).unwrap(), json);
            assert_eq!(decode_request(&body).unwrap(), req);
        }
        for (resp, json) in [
            (
                IpcResponse::ActivityWatch { on: true },
                r#"{"type":"activity_watch","data":{"on":true}}"#,
            ),
            (
                IpcResponse::Activity(running()),
                r#"{"type":"activity","data":{"turns":[{"conversation":"c-1","turn_id":"t-1","since_ms":1798221600000,"progress":"tool","tool":"exec","steps":[{"step":3,"name":"exec","state":"done","ms":1840,"detail":"cargo \"test\"","at":0,"io":false}],"steps_left_out":2},{"conversation":"c-2","turn_id":"t-2","since_ms":null,"progress":null,"tool":null,"steps":[],"steps_left_out":0}]}}"#,
            ),
            (
                IpcResponse::Activity(Vec::new()),
                r#"{"type":"activity","data":{"turns":[]}}"#,
            ),
        ] {
            let body = encode_plain(resp.clone()).unwrap();
            assert_eq!(String::from_utf8(body.clone()).unwrap(), json);
            assert_eq!(decode_response(&body).unwrap(), resp);
        }
        for bad in [
            &br#"{"type":"watch_activity"}"#[..],
            br#"{"type":"watch_activity","data":{}}"#,
            br#"{"type":"watch_activity","data":{"on":true,"every_ms":1}}"#,
        ] {
            assert!(decode_request(bad).is_err());
        }
    }

    /// At every cap, with text that escapes to twice its size: every turn is there, with its
    /// newest steps, and what was left out is counted.
    #[test]
    fn a_full_activity_fits_a_frame() {
        let turns: Vec<_> = (0..ACTIVITY_TURNS_MAX)
            .map(|n| {
                let mut t = RunningTurn::default();
                t.conversation = format!("{n:0>128}");
                t.turn_id = "t".repeat(128);
                t.steps = (1..=ACTIVITY_STEPS_MAX as u32)
                    .map(|n| {
                        let mut s = StepView::default();
                        s.step = n;
                        s.name = Some("n".repeat(64));
                        s.detail = Some("\"".repeat(STEP_DETAIL_VIEW_MAX_BYTES));
                        s
                    })
                    .collect();
                t
            })
            .collect();
        let body = encode_plain(IpcResponse::Activity(turns)).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES);
        let IpcResponse::Activity(back) = decode_response(&body).unwrap() else {
            panic!("not the activity");
        };
        assert_eq!(back.len(), ACTIVITY_TURNS_MAX);
        for t in &back {
            assert_eq!(t.steps.last().unwrap().step, ACTIVITY_STEPS_MAX as u32);
            assert_eq!(
                t.steps.len() + t.steps_left_out as usize,
                ACTIVITY_STEPS_MAX
            );
        }
    }

    fn v10_requests() -> Vec<IpcRequest> {
        vec![
            IpcRequest::WatchApprovals,
            IpcRequest::AnswerApproval {
                id: "9f2c".into(),
                approve: true,
            },
            IpcRequest::AnswerApproval {
                id: "41ab".into(),
                approve: false,
            },
            IpcRequest::StepIo {
                turn: "t-3".into(),
                step: 2,
            },
        ]
    }

    /// v10: one pending exec, one resolved plugin.
    fn approvals() -> ApprovalsView {
        let mut exec = ApprovalView::default();
        exec.id = "9f2c".into();
        exec.conversation = "c-1".into();
        exec.kind = ApprovalKind::Exec;
        exec.title = "Ejecutar un comando".into();
        exec.summary = "ls -la \"/tmp\"".into();
        exec.risk = ApprovalRisk::High;
        exec.expires_at = Some("2026-12-15T18:02:00+00:00".into());
        let mut plugin = ApprovalView::default();
        plugin.id = "41ab".into();
        plugin.conversation = "c-7".into();
        plugin.kind = ApprovalKind::Plugin;
        plugin.title = "Enviar el correo".into();
        plugin.risk = ApprovalRisk::Normal;
        plugin.resolved = Some(ApprovalResolution::new(
            ApprovalDecision::Approved,
            Some("Sito".into()),
        ));
        let mut v = ApprovalsView::default();
        v.items = vec![exec, plugin];
        v.can_approve_high = Some(true);
        v
    }

    fn step_io() -> StepIo {
        let mut io = StepIo::default();
        io.turn = "t-3".into();
        io.step = 1;
        io.detail = Some("ls -la".into());
        io.input = Some("ls -la\n\tcd /".into());
        io.output = None;
        io.cut = true;
        io
    }

    fn conversation() -> ConversationView {
        let mut m = MessageView::default();
        m.id = "r-1".into();
        m.text = "¿qué tiempo hace?".into();
        m.from_name = Some("Cocina".into());
        m.state = MessageState::Pending;
        m.attachments = vec![AttachmentView {
            index: 1,
            name: "foto.jpg".into(),
            mime: "image/jpeg".into(),
            size: 1200,
            width: Some(4),
            height: None,
        }];
        let mut t = TurnView::default();
        t.turn_id = "t-3".into();
        t.by_name = Some("Cocina".into());
        t.reply = "Soleado.".into();
        t.progress = Some(ProgressKind::Tool);
        t.tool = Some("ha_call_service".into());
        let mut st = StepView::default();
        st.step = 1;
        st.name = Some("exec".into());
        st.state = StepState::Failed;
        st.ms = Some(2310);
        st.detail = Some("ls -la".into());
        st.at = 3;
        st.io = true;
        t.steps = vec![st, StepView::default()];
        t.files = vec![
            ReplyFileView {
                message_id: Some("a-7".into()),
                index: Some(0),
                name: "informe.pdf".into(),
                mime: "application/pdf".into(),
                size: 193,
                width: None,
                height: None,
                error: None,
            },
            ReplyFileView {
                name: "plano.png".into(),
                error: Some("attachment_pending".into()),
                ..ReplyFileView::default()
            },
        ];
        t.files_left_out = 2;
        let mut push = TurnView::default();
        push.turn_id = "t-4".into();
        push.source = TurnSource::Push;
        push.reply = "Recuerda la cita.".into();
        push.outcome = Some(TurnOutcome::Error);
        push.error_code = Some("TURN_ERROR".into());
        let mut failed = MessageView::default();
        failed.text = "otra".into();
        failed.mine = true;
        failed.state = MessageState::Failed;
        failed.error_code = Some("missing_scope".into());
        let mut c = ConversationView::default();
        c.id = Some("0b9d".into());
        c.activity = UserActivity::Recording;
        c.live = "pon la".into();
        c.draft = Some("borrador".into());
        c.entries = vec![
            ViewEntry::Message(m),
            ViewEntry::Turn(t),
            ViewEntry::Turn(push),
            ViewEntry::Message(failed),
        ];
        c.mic = MicPermission::Granted;
        c.transcriber = ServiceState::Degraded;
        c.notice = Some(Notice::SilenceCut);
        c.read_only = true;
        c.agents = vec!["main".into(), "cocina".into()];
        c.default_agent = Some("main".into());
        c.notify_device = Some(true);
        c.has_older = true;
        c.older_from = Some("h-9".into());
        c.listen = Some(ListenView::new(
            "0b9d".into(),
            Some("t-3".into()),
            None,
            ListenState::Playing,
        ));
        c.learned = Some(Box::new(LearnedView::new(3, learned_entries())));
        c
    }

    fn v8_requests() -> Vec<IpcRequest> {
        vec![
            IpcRequest::Listen {
                conversation: "0b9d".into(),
                turn_id: Some("t-3".into()),
                history_id: None,
            },
            IpcRequest::Listen {
                conversation: "0b9d".into(),
                turn_id: None,
                history_id: Some("h-8".into()),
            },
            IpcRequest::StopListening,
        ]
    }

    fn older() -> OlderPage {
        let mut m = MessageView::default();
        m.text = "¿y ayer?".into();
        m.mine = true;
        m.state = MessageState::Past;
        m.history_id = Some("h-7".into());
        let mut t = TurnView::default();
        t.reply = "Llovió.".into();
        t.outcome = Some(TurnOutcome::Done);
        t.history_id = Some("h-8".into());
        let mut p = OlderPage::default();
        p.conversation = "0b9d".into();
        p.entries = vec![ViewEntry::Message(m), ViewEntry::Turn(t)];
        p.has_more = true;
        p.next = Some("h-7".into());
        p
    }

    fn v7_requests() -> Vec<IpcRequest> {
        vec![
            IpcRequest::SendText {
                text: UserText("ya".into()),
                interrupt: true,
            },
            IpcRequest::NewConversation {
                agent: Some("cocina".into()),
            },
            IpcRequest::Withdraw {
                message_id: "run-7".into(),
            },
            IpcRequest::LoadOlder {
                before: Some("h-7".into()),
            },
            IpcRequest::SetNotifyDevice { on: true },
            IpcRequest::SetNotifyDevice { on: false },
        ]
    }

    fn list() -> ConversationList {
        let mut a = ConversationSummary::default();
        a.id = "0b9d".into();
        a.title = Some("La serie".into());
        a.last_turn_at = Some("2026-11-27T10:00:00Z".into());
        a.running = true;
        a.group = Some("Casa / 2026".into());
        a.agent = Some("main".into());
        a.device = Some("Tele del salón".into());
        a.deleting = true;
        let mut b = ConversationSummary::default();
        b.id = "c-2".into();
        b.private = true;
        list_of(vec![a, b], ListState::Ready)
    }

    fn list_of(conversations: Vec<ConversationSummary>, state: ListState) -> ConversationList {
        let mut l = ConversationList::default();
        l.conversations = conversations;
        l.state = state;
        l
    }

    fn v20_requests() -> Vec<IpcRequest> {
        let id = || "a-1".to_owned();
        vec![
            IpcRequest::WatchAlerts,
            IpcRequest::AlertShown { id: id() },
            IpcRequest::ListenAlert { id: id() },
            IpcRequest::AlertSeen { id: id() },
            IpcRequest::SnoozeAlert { id: id() },
            IpcRequest::CancelAutomation { id: id() },
            IpcRequest::ContinueOrder { id: id() },
        ]
    }

    /// v22: one alert for each way an order ends, all different on the wire.
    fn orders() -> Vec<AlertView> {
        let all = [
            None,
            Some(OrderOutcome::Done),
            Some(OrderOutcome::Failed),
            Some(OrderOutcome::Unconfirmed),
            Some(OrderOutcome::Waiting),
            Some(OrderOutcome::Paused),
            Some(OrderOutcome::Limit),
        ];
        let order = |outcome| {
            let mut a = AlertView::default();
            a.kind = AlertKind::Order;
            a.outcome = outcome;
            a.sticky = outcome.is_none();
            a
        };
        all.map(order).into()
    }

    fn alert() -> AlertView {
        let mut a = AlertView::default();
        a.id = "a-1".into();
        a.kind = AlertKind::Timer;
        a.text = Some("la \"pasta\"".into());
        a.due_ms = 1_798_221_600_000;
        a.late = true;
        a.ring = true;
        a.ring_until_ms = Some(1_798_222_200_000);
        a.conversation = Some("0b9d".into());
        a.voice = Some(ListenState::Playing);
        a
    }

    fn automation() -> AutomationView {
        let mut a = AutomationView::default();
        a.id = "a-2".into();
        a.text = Some("Sacar la basura".into());
        a.next_ms = 1_798_221_600_000;
        a.days = vec![
            Weekday::Mon,
            Weekday::Tue,
            Weekday::Wed,
            Weekday::Thu,
            Weekday::Fri,
            Weekday::Sat,
            Weekday::Sun,
        ];
        a.home = true;
        a
    }

    fn v20_responses() -> Vec<IpcResponse> {
        let mut timer = AutomationView::default();
        timer.id = "a-3".into();
        timer.kind = AlertKind::Timer;
        timer.duration_s = Some(600);
        vec![
            IpcResponse::AlertsSubscribed,
            IpcResponse::Alerts(None),
            IpcResponse::Alerts(Some(vec![alert(), AlertView::default()])),
            IpcResponse::Automations(None),
            IpcResponse::Automations(Some(vec![timer, automation()])),
            IpcResponse::AlertDone,
            IpcResponse::ActionRefused(ActionRefusal::LimitReached),
            IpcResponse::ActionRefused(ActionRefusal::NotWaiting),
            IpcResponse::Alerts(Some(orders())),
        ]
    }

    /// v20: the most a view holds, in the texts that weigh most on the wire: one frame, nothing
    /// lost but the end of the longest texts.
    #[test]
    fn alerts_and_automations_always_fit_a_frame() {
        let nasty = "\u{1F600}\"\u{1}".repeat(ALERT_TEXT_MAX_BYTES / 6);
        let id = |i: usize| format!("{i:0>36}");
        let alerts: Vec<AlertView> = (0..ALERTS_MAX)
            .map(|i| {
                let mut a = alert();
                (a.id, a.text) = (id(i), Some(nasty.clone()));
                a.conversation = Some(id(i));
                a
            })
            .collect();
        let body = encode_response(IpcResponse::Alerts(Some(alerts))).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES, "{} B", body.len());
        let IpcResponse::Alerts(Some(back)) = decode_response(&body).unwrap() else {
            panic!()
        };
        assert_eq!(back.len(), ALERTS_MAX);
        assert!(back[0].text.as_ref().unwrap().ends_with('…'));

        let all: Vec<AutomationView> = (0..AUTOMATIONS_MAX)
            .map(|i| {
                let mut a = automation();
                (a.id, a.text) = (id(i), Some(nasty.clone()));
                a
            })
            .collect();
        let body = encode_response(IpcResponse::Automations(Some(all))).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES, "{} B", body.len());
        let IpcResponse::Automations(Some(back)) = decode_response(&body).unwrap() else {
            panic!()
        };
        assert_eq!(back.len(), AUTOMATIONS_MAX, "every one can be cancelled");
    }

    fn v15_requests() -> Vec<IpcRequest> {
        vec![
            IpcRequest::CreateGroup {
                name: UserText("Casa".into()),
            },
            IpcRequest::MoveToGroup {
                id: "0b9d".into(),
                group: Some(UserText("Casa".into())),
            },
            IpcRequest::MoveToGroup {
                id: "0b9d".into(),
                group: None,
            },
            IpcRequest::RenameGroup {
                name: UserText("Casa".into()),
                to: UserText("Hogar".into()),
            },
            IpcRequest::DeleteGroup {
                name: UserText("Hogar".into()),
            },
            IpcRequest::AskGithubState {
                owner: UserText("fogarhome".into()),
                repo: UserText("fogar-agent".into()),
                pull: true,
                number: 116,
            },
        ]
    }

    fn v15_responses() -> Vec<IpcResponse> {
        [
            IpcResponse::ConversationGroups(Some(GroupNames(vec![
                "Casa".into(),
                "Trabajo \"2026\"".into(),
            ]))),
            IpcResponse::ConversationGroups(Some(GroupNames::default())),
            IpcResponse::ConversationGroups(None),
            IpcResponse::GroupDone,
            IpcResponse::GithubState(None),
            IpcResponse::GithubState(Some(GithubState::Open)),
            IpcResponse::GithubState(Some(GithubState::Draft)),
            IpcResponse::GithubState(Some(GithubState::Merged)),
            IpcResponse::GithubState(Some(GithubState::Closed)),
        ]
        .into_iter()
        .chain(
            [
                GroupFailure::Invalid,
                GroupFailure::NotFound,
                GroupFailure::Exists,
                GroupFailure::TooMany,
                GroupFailure::Forbidden,
                GroupFailure::Unavailable,
                GroupFailure::NotReady,
            ]
            .map(IpcResponse::GroupRefused),
        )
        .collect()
    }

    fn v11_requests() -> Vec<IpcRequest> {
        vec![
            IpcRequest::CaptureStart {
                gesture: CaptureGesture::Hold,
                mode: CaptureMode::Auto { silence_ms: 1500 },
                then: CaptureThen::Deliver,
            },
            IpcRequest::CaptureStart {
                gesture: CaptureGesture::Hold,
                mode: CaptureMode::HandsFree,
                then: CaptureThen::Send,
            },
            IpcRequest::CaptureEnd {
                then: CaptureThen::Deliver,
            },
            IpcRequest::SetCaptureMode {
                mode: CaptureMode::Auto { silence_ms: 1000 },
            },
            IpcRequest::SetCaptureMode {
                mode: CaptureMode::Auto { silence_ms: 3000 },
            },
            IpcRequest::SetCaptureMode {
                mode: CaptureMode::HandsFree,
            },
            IpcRequest::SetCaptureMode {
                mode: CaptureMode::Hold,
            },
        ]
    }

    fn v4_requests() -> Vec<IpcRequest> {
        vec![
            IpcRequest::SubscribeConversation,
            IpcRequest::SendText {
                text: UserText("hola \"Fogar\"\n".into()),
                interrupt: false,
            },
            IpcRequest::CaptureStart {
                gesture: CaptureGesture::Hold,
                mode: CaptureMode::Hold,
                then: CaptureThen::Review,
            },
            IpcRequest::CaptureStart {
                gesture: CaptureGesture::Toggle,
                mode: CaptureMode::Hold,
                then: CaptureThen::Review,
            },
            IpcRequest::CaptureEnd {
                then: CaptureThen::Send,
            },
            IpcRequest::CaptureEnd {
                then: CaptureThen::Review,
            },
            IpcRequest::CaptureEnd {
                then: CaptureThen::Discard,
            },
            IpcRequest::CancelTurn,
            IpcRequest::RequestMicPermission,
            IpcRequest::ListConversations,
            IpcRequest::OpenConversation { id: "0b9d".into() },
            IpcRequest::NewConversation { agent: None },
        ]
    }

    #[test]
    fn framing_limits() {
        let mut b = vec![0, 0, 0, 2, b'{', b'}', 9];
        assert_eq!(
            take_frame(&mut b).unwrap().as_deref(),
            Some(&b"{}".to_vec())
        );
        assert_eq!(b, vec![9]);
        let mut big = (u32::try_from(MAX_FRAME_BYTES).unwrap() + 1)
            .to_be_bytes()
            .to_vec();
        assert!(matches!(
            take_frame(&mut big),
            Err(IpcError::TooLarge { .. })
        ));
        assert!(matches!(
            frame(&vec![0; MAX_FRAME_BYTES + 1]),
            Err(IpcError::TooLarge { .. })
        ));
        let f = frame(b"{}").unwrap();
        let mut half = f[..3].to_vec();
        assert_eq!(take_frame(&mut half).unwrap(), None);
        assert_eq!(half.len(), 3, "partial frames stay buffered");
    }

    #[test]
    fn requests_round_trip_and_the_vocabulary_is_closed() {
        for r in [
            IpcRequest::Hello { version: 2 },
            IpcRequest::Status,
            IpcRequest::Subscribe,
            IpcRequest::Discover,
            IpcRequest::Reconnect,
            IpcRequest::Login(Box::new(LoginForm {
                address: "https://casa".into(),
                username: "sito".into(),
                password: Password::parse(" con espacios \" y \\ "),
                new_password: Password::parse("la mía \" nueva"),
            })),
            IpcRequest::Logout,
        ]
        .into_iter()
        .chain(v4_requests())
        .chain(v7_requests())
        .chain(v8_requests())
        .chain(v9_requests())
        .chain(v10_requests())
        .chain(v11_requests())
        .chain(v12_requests())
        .chain(v15_requests())
        .chain(v20_requests())
        {
            assert_eq!(decode_request(&encode_request(&r).unwrap()).unwrap(), r);
        }
        // v10: closed too.
        for bad in [
            &br#"{"type":"watch_approvals","data":{}}"#[..],
            br#"{"type":"answer_approval"}"#,
            br#"{"type":"answer_approval","data":{"id":"a"}}"#,
            br#"{"type":"answer_approval","data":{"approve":true}}"#,
            br#"{"type":"answer_approval","data":{"id":"a","approve":"yes"}}"#,
            br#"{"type":"answer_approval","data":{"id":"a","approve":true,"risk":"normal"}}"#,
            br#"{"type":"answer_approval","data":{"id":"a","decision":"approve"}}"#,
        ] {
            assert!(
                decode_request(bad).is_err(),
                "{}",
                String::from_utf8_lossy(bad)
            );
        }
        // v20: closed too.
        for bad in [
            &br#"{"type":"watch_alerts","data":{}}"#[..],
            br#"{"type":"alert_shown"}"#,
            br#"{"type":"alert_seen","data":{}}"#,
            br#"{"type":"snooze_alert","data":{"id":"a","minutes":600}}"#,
            br#"{"type":"cancel_automation","data":{"id":7}}"#,
            br#"{"type":"continue_order","data":{"id":"a","approve":true}}"#,
        ] {
            assert!(
                decode_request(bad).is_err(),
                "{}",
                String::from_utf8_lossy(bad)
            );
        }
        // v9: closed too.
        for bad in [
            &br#"{"type":"watch_system_state"}"#[..],
            br#"{"type":"watch_system_state","data":{}}"#,
            br#"{"type":"watch_system_state","data":{"on":true,"every_ms":10}}"#,
        ] {
            assert!(
                decode_request(bad).is_err(),
                "{}",
                String::from_utf8_lossy(bad)
            );
        }
        assert_eq!(
            decode_request(br#"{"type":"status"}"#).unwrap(),
            IpcRequest::Status
        );
        // v7: `interrupt` absent is false; `agent` absent or null is the gateway's default.
        assert_eq!(
            decode_request(br#"{"type":"send_text","data":{"text":"x"}}"#).unwrap(),
            IpcRequest::SendText {
                text: UserText("x".into()),
                interrupt: false
            }
        );
        for none in [
            &br#"{"type":"new_conversation","data":{}}"#[..],
            br#"{"type":"new_conversation","data":{"agent":null}}"#,
        ] {
            assert_eq!(
                decode_request(none).unwrap(),
                IpcRequest::NewConversation { agent: None }
            );
        }
        // `before` absent (what the Swift app sends for nil) or null: from the view's start.
        for none in [
            &br#"{"type":"load_older","data":{}}"#[..],
            br#"{"type":"load_older","data":{"before":null}}"#,
        ] {
            assert_eq!(
                decode_request(none).unwrap(),
                IpcRequest::LoadOlder { before: None }
            );
        }
        // T1-L2: a v7 request with a body needs it, even when every field may be absent.
        for bare in [
            &br#"{"type":"new_conversation"}"#[..],
            br#"{"type":"load_older"}"#,
        ] {
            assert!(decode_request(bare).is_err());
        }
        // v4 vocabulary is closed too.
        for bad in [
            &br#"{"type":"send_text","data":{"text":"x","agent":"root"}}"#[..],
            br#"{"type":"send_text"}"#,
            br#"{"type":"capture_start","data":{"gesture":"wake_word"}}"#,
            br#"{"type":"capture_end","data":{"then":"upload"}}"#,
            br#"{"type":"capture_start"}"#,
            // v11: mode and then are required; the auto silence is bounded.
            br#"{"type":"capture_start","data":{"gesture":"hold"}}"#,
            br#"{"type":"capture_start","data":{"gesture":"hold","mode":{"type":"auto","data":{"silence_ms":999}},"then":"deliver"}}"#,
            br#"{"type":"capture_start","data":{"gesture":"hold","mode":{"type":"auto","data":{"silence_ms":3001}},"then":"deliver"}}"#,
            br#"{"type":"set_capture_mode","data":{"mode":{"type":"auto"}}}"#,
            br#"{"type":"set_capture_mode","data":{"mode":{"type":"push_to_talk"}}}"#,
            br#"{"type":"cancel_turn","data":{"turn_id":"t-1"}}"#,
            br#"{"type":"open_microphone"}"#,
            // v6: confirming a turn left the vocabulary; opening needs exactly an id.
            br#"{"type":"turn_visible","data":{"turn_id":"t-1"}}"#,
            br#"{"type":"open_conversation"}"#,
            br#"{"type":"open_conversation","data":{"id":"c","agent":"root"}}"#,
            // v7: closed too.
            br#"{"type":"new_conversation","data":{"agent":"main","model":"x"}}"#,
            br#"{"type":"send_text","data":{"text":"x","interrupt":"yes"}}"#,
            br#"{"type":"withdraw"}"#,
            br#"{"type":"withdraw","data":{"message_id":"m","all":true}}"#,
            br#"{"type":"load_older","data":{"before":"h-1","limit":500}}"#,
            br#"{"type":"set_notify_device"}"#,
            br#"{"type":"set_notify_device","data":{"on":true,"client_id":"x"}}"#,
        ] {
            assert!(
                decode_request(bad).is_err(),
                "{}",
                String::from_utf8_lossy(bad)
            );
        }
        assert!(decode_request(br#"{"type":"status","exec":"rm -rf"}"#).is_err());
        assert!(decode_request(br#"{"type":"run","data":{"cmd":"x"}}"#).is_err());
        assert!(decode_request(br#"{"type":"hello","data":{"version":2,"admin":true}}"#).is_err());
        // v5: pairing left the vocabulary (signing in replaced it).
        for gone in [
            &br#"{"type":"pair","data":{"address":"x","code":"482913"}}"#[..],
            br#"{"type":"unpair"}"#,
        ] {
            assert!(decode_request(gone).is_err());
        }
        for gone in [
            &br#"{"type":"paired","data":{"address":"a","name":"n","version":"v","client_name":"c","user":"u"}}"#[..],
            br#"{"type":"pair_failed","data":{"reason":"invalid_code"}}"#,
            br#"{"type":"unpaired"}"#,
        ] {
            assert!(decode_response(gone).is_err());
        }
    }

    #[test]
    fn responses_round_trip() {
        for r in [
            IpcResponse::Hello { version: 2 },
            IpcResponse::Status(report()),
            IpcResponse::Subscribed,
            IpcResponse::Event(report()),
            IpcResponse::Discovered(vec![GatewayCandidate::new(
                "http://127.0.0.1:8004".into(),
                "green-house".into(),
                "1.29.0".into(),
            )]),
            IpcResponse::LoggedIn(report().gateway.unwrap()),
            IpcResponse::LoggedOut {
                gateway_reached: true,
            },
            IpcResponse::LoggedOut {
                gateway_reached: false,
            },
            IpcResponse::Reconnecting,
            IpcResponse::ConversationSubscribed,
            IpcResponse::Conversation(conversation()),
            IpcResponse::Conversation(ConversationView::default()),
            IpcResponse::CaptureStarted,
            IpcResponse::CaptureEnded,
            IpcResponse::CaptureModeSet,
            IpcResponse::CaptureLevel(0),
            IpcResponse::CaptureLevel(255),
            IpcResponse::Dictated(Dictation::default()),
            IpcResponse::Dictated(Dictation::new("ñandú «hola»\n".into(), false)),
            IpcResponse::Dictated(incomplete("", IncompleteReason::Other)),
            IpcResponse::TextAccepted,
            IpcResponse::TurnCancelSent,
            IpcResponse::TurnCancelNotReady,
            IpcResponse::ListSubscribed,
            IpcResponse::Conversations(list()),
            IpcResponse::Conversations(list_of(Vec::new(), ListState::Loading)),
            IpcResponse::Conversations(list_of(Vec::new(), ListState::Failed)),
            IpcResponse::Conversations(list_of(Vec::new(), ListState::Ready)),
            IpcResponse::ConversationOpened,
            IpcResponse::Withdrawn,
            IpcResponse::NotifyDeviceSet,
            IpcResponse::OlderPage(Box::new(older())),
            IpcResponse::OlderPage(Box::default()),
            IpcResponse::ListenStarted,
            IpcResponse::ListenStopped,
            IpcResponse::GatewayNext,
            IpcResponse::Status(report_v9()),
            IpcResponse::Event(report_v9().with_orchestrator(ServiceState::Up)),
            IpcResponse::SystemStateWatch { on: true },
            IpcResponse::SystemStateWatch { on: false },
            IpcResponse::SystemState(SystemStateUpdate::State(r#"{"a":"\""}"#.into())),
            IpcResponse::SystemState(SystemStateUpdate::Failed(SystemStateError::TooLarge)),
            IpcResponse::SystemState(SystemStateUpdate::Failed(SystemStateError::Unavailable)),
            IpcResponse::SystemState(SystemStateUpdate::Failed(SystemStateError::Forbidden)),
            IpcResponse::ApprovalsSubscribed,
            IpcResponse::Approvals(approvals()),
            IpcResponse::Approvals(ApprovalsView::default()),
            IpcResponse::StepIo(None),
            IpcResponse::StepIo(Some(step_io())),
        ]
        .into_iter()
        .chain(v10_responses())
        .chain(v15_responses())
        .chain(v20_responses())
        .chain(
            [
                ApprovalOutcome::Done,
                ApprovalOutcome::AlreadyResolved,
                ApprovalOutcome::Gone,
                ApprovalOutcome::Forbidden,
                ApprovalOutcome::Retry,
                ApprovalOutcome::NotReady,
            ]
            .map(IpcResponse::ApprovalAnswered),
        )
        .chain(
            [
                ActionRefusal::AgentNotAllowed,
                ActionRefusal::NotReady,
                ActionRefusal::Busy,
                ActionRefusal::MissingScope,
                ActionRefusal::NoHistoryId,
            ]
            .map(IpcResponse::ActionRefused),
        )
        .chain(
            [
                CaptureRefusal::NotSubscribed,
                CaptureRefusal::PermissionNotDetermined,
                CaptureRefusal::PermissionDenied,
                CaptureRefusal::NoMicrophone,
                CaptureRefusal::NotReady,
                CaptureRefusal::NoTranscriber,
                CaptureRefusal::Busy,
            ]
            .map(IpcResponse::CaptureRefused),
        )
        .chain(
            [
                LoginFailure::BadAddress,
                LoginFailure::NeedsSecureAddress,
                LoginFailure::BadCredentialsInput,
                LoginFailure::Unreachable,
                LoginFailure::NotAGateway,
                LoginFailure::InvalidCredentials,
                LoginFailure::InsecureTransport,
                LoginFailure::TooManyAttempts,
                LoginFailure::GatewayError,
                LoginFailure::StorageFailed,
                LoginFailure::AlreadySignedIn,
                LoginFailure::Busy,
                LoginFailure::PasswordChangeRequired,
                LoginFailure::PasswordChangeOnDevice,
                LoginFailure::PasswordUnchanged,
            ]
            .map(IpcResponse::LoginFailed),
        )
        .chain(
            [
                TextRefusal::Empty,
                TextRefusal::TooLong,
                TextRefusal::NotReady,
                TextRefusal::Recording,
                TextRefusal::MissingScope,
            ]
            .map(IpcResponse::TextRefused),
        )
        .chain(
            [
                MicPermission::Granted,
                MicPermission::Denied,
                MicPermission::NotDetermined,
                MicPermission::Restricted,
                MicPermission::Unknown,
            ]
            .map(IpcResponse::MicPermission),
        ) {
            assert_eq!(
                decode_response(&encode_response(r.clone()).unwrap()).unwrap(),
                r
            );
        }
    }

    /// v9: a state that does not fit one frame goes as `too_large`, whole or nothing; one that
    /// fits only before escaping too.
    #[test]
    fn system_state_too_large_for_a_frame() {
        let fits = format!(r#"{{"s":"{}"}}"#, "a".repeat(MAX_FRAME_BYTES - 200));
        let body = encode_response(IpcResponse::SystemState(SystemStateUpdate::State(
            fits.clone(),
        )))
        .unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES);
        assert_eq!(
            decode_response(&body).unwrap(),
            IpcResponse::SystemState(SystemStateUpdate::State(fits))
        );
        // Under the frame as text, over it once its quotes are escaped.
        let escaped = format!(r#"{{"s":"{}"}}"#, "\\\"".repeat(MAX_FRAME_BYTES / 4));
        assert!(escaped.len() < MAX_FRAME_BYTES);
        for big in [escaped, "x".repeat(256 * 1024)] {
            let body = encode_response(IpcResponse::SystemState(SystemStateUpdate::State(big)));
            assert_eq!(
                decode_response(&body.unwrap()).unwrap(),
                IpcResponse::SystemState(SystemStateUpdate::Failed(SystemStateError::TooLarge))
            );
        }
    }

    fn incomplete(text: &str, reason: IncompleteReason) -> Dictation {
        let mut d = Dictation::new(text.into(), true);
        d.incomplete = Some(reason);
        d
    }

    /// v19: every reason crosses to the app and back, with what the box holds.
    #[test]
    fn every_incomplete_reason_crosses_the_wire() {
        for (reason, name) in [
            (IncompleteReason::PhraseLost, "phrase_lost"),
            (IncompleteReason::PhraseTruncated, "phrase_truncated"),
            (IncompleteReason::NoFinal, "no_final"),
            (IncompleteReason::SpeechOff, "speech_off"),
            (IncompleteReason::Replaced, "replaced"),
            (IncompleteReason::SttFailed, "stt_failed"),
            (IncompleteReason::Other, "other"),
        ] {
            for has_text in [true, false] {
                let mut c = ConversationView::default();
                c.notice = Some(Notice::Incomplete { reason, has_text });
                let w = conversation_to_wire(c.clone());
                assert_eq!(
                    serde_json::to_string(&w.notice).unwrap(),
                    format!(
                        r#"{{"type":"incomplete","data":{{"reason":"{name}","has_text":{has_text}}}}}"#
                    )
                );
                assert_eq!(conversation_from_wire(w), c);
            }
        }
    }

    /// A `Dictated` at its cap always fits one frame, and its `Debug` never shows the words.
    #[test]
    fn dictated_always_fits_a_frame_and_debug_hides_the_text() {
        // Worst escaping: every byte a control character, written `\u0001` (6 bytes).
        let worst = "\u{1}".repeat(fogar_ports::ipc::SEND_TEXT_MAX_BYTES);
        let body = encode_response(IpcResponse::Dictated(Dictation::new(worst, true))).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES, "{}", body.len());
        let d = Dictation::new("secreto".into(), false);
        assert!(!format!("{d:?}").contains("secreto"));
        let w = WireDictated {
            text: "secreto".into(),
            partial: false,
            incomplete: None,
        };
        assert!(!format!("{w:?}").contains("secreto"));
    }

    /// Whatever the content, a pushed conversation always fits one frame (an encode error would
    /// make the watch resend the same oversized view on every change and freeze the app).
    #[test]
    fn conversation_always_fits_a_frame() {
        let quotes = "\"".repeat(60 * 1024); // 2x when escaped
        let controls = "\u{1}".repeat(60 * 1024); // 6x when escaped
        let wide = "ñ".repeat(30 * 1024);
        let turn = |reply: &str| {
            let mut t = TurnView::default();
            t.reply = reply.to_owned();
            ViewEntry::Turn(t)
        };
        for text in [quotes, controls, wide] {
            // One huge reply (dropping old entries cannot help) ...
            let mut c = conversation();
            c.entries[2] = turn(&text);
            // ... and many big entries, plus big live/draft.
            let mut many = conversation();
            many.live = text.clone();
            many.draft = Some(text.clone());
            many.entries = (0..40).map(|_| turn(&text)).collect();
            for view in [c, many] {
                let body = encode_response(IpcResponse::Conversation(view)).unwrap();
                assert!(body.len() <= MAX_FRAME_BYTES, "{} B", body.len());
                assert!(frame(&body).is_ok());
                let IpcResponse::Conversation(back) = decode_response(&body).unwrap() else {
                    panic!("not a conversation")
                };
                assert!(!back.entries.is_empty(), "the newest entry survives");
            }
        }
        // History entries the frame cannot hold leave the view: they are older history, and
        // paging starts right before the oldest one still sent.
        let mut hist = conversation();
        hist.has_older = false;
        hist.entries = (0..40)
            .map(|i| {
                let mut t = TurnView::default();
                t.reply = format!("{i}{}", "\u{1}".repeat(1024));
                t.outcome = Some(TurnOutcome::Done);
                t.history_id = Some(format!("h{i}"));
                ViewEntry::Turn(t)
            })
            .collect();
        hist.older_from = Some("h0".into());
        let body = encode_response(IpcResponse::Conversation(hist)).unwrap();
        let IpcResponse::Conversation(back) = decode_response(&body).unwrap() else {
            panic!()
        };
        let ViewEntry::Turn(oldest) = &back.entries[0] else {
            panic!()
        };
        assert!(back.entries.len() < 40 && back.has_older);
        assert_eq!(back.older_from, oldest.history_id);
        // Gateway-controlled ids, names and codes (70 KB each) never block a push either.
        let huge = "\u{1}".repeat(70 * 1024);
        let mut ids = conversation();
        ids.id = Some(huge.clone());
        if let ViewEntry::Message(m) = &mut ids.entries[0] {
            m.id = huge.clone();
            m.from_name = Some(huge.clone());
        }
        ids.entries.truncate(1);
        let body = encode_response(IpcResponse::Conversation(ids)).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES);
        let IpcResponse::Conversation(back) = decode_response(&body).unwrap() else {
            panic!()
        };
        assert_eq!((back.id, back.entries.len()), (None, 0));
        // A view that fits is sent untouched.
        let small = conversation();
        let IpcResponse::Conversation(back) =
            decode_response(&encode_response(IpcResponse::Conversation(small.clone())).unwrap())
                .unwrap()
        else {
            panic!()
        };
        assert_eq!(back, small);
    }

    /// The borrowed encoding is byte for byte the owned `WireResponse::Conversation` one, for
    /// views that fit and for one that must be cut.
    #[test]
    fn conversation_encodes_like_the_owned_response() {
        let owned = |c: &WireConversation| {
            serde_json::to_vec(&WireResponse::Conversation(c.clone())).unwrap()
        };
        let mut steps = conversation();
        let mut t = TurnView::default();
        t.reply = "r\"ñ\u{1}".into();
        t.steps = (1..=3)
            .map(|n| {
                let mut s = StepView::default();
                s.step = n;
                s.name = Some(format!("step {n}"));
                s.detail = Some("d".into());
                s
            })
            .collect();
        steps.entries.push(ViewEntry::Turn(t));
        let mut big = conversation();
        big.live = "\u{1}".repeat(70 * 1024);
        for view in [ConversationView::default(), conversation(), steps, big] {
            let mut w = conversation_to_wire(view);
            let expected = owned(&w);
            assert_eq!(
                serde_json::to_vec(&ConversationRef::Conversation(&w)).unwrap(),
                expected
            );
            let body = encode_conversation(&mut w).unwrap();
            if expected.len() <= MAX_FRAME_BYTES {
                assert_eq!(body, expected);
            } else {
                // Cut: still exactly what the owned response of the cut view encodes to.
                let WireResponse::Conversation(cut) = serde_json::from_slice(&body).unwrap() else {
                    panic!("not a conversation")
                };
                assert!(body.len() <= MAX_FRAME_BYTES);
                assert_eq!(body, owned(&cut));
            }
        }
    }

    /// A turn with all its steps (`TURN_STEPS_MAX`) at the core's bounds fits one frame as is;
    /// steps the core never sends (huge or full of escapes) are cut by the encoder, never fail.
    #[test]
    fn a_turn_with_all_its_steps_fits_a_frame() {
        use fogar_ports::ipc::TURN_STEPS_MAX;
        let steps = |name: &str, detail: &str| -> Vec<StepView> {
            (1..=TURN_STEPS_MAX)
                .map(|n| {
                    let mut s = StepView::default();
                    s.step = u32::try_from(n).unwrap();
                    s.name = Some(name.to_owned());
                    s.state = StepState::Done;
                    s.ms = Some(u32::MAX);
                    s.detail = Some(detail.to_owned());
                    s.at = u32::MAX;
                    s.io = true;
                    s
                })
                .collect()
        };
        let mut t = TurnView::default();
        t.turn_id = "t".into();
        t.steps = steps(&"n".repeat(40), &"d".repeat(STEP_DETAIL_VIEW_MAX_BYTES));
        let mut c = ConversationView::default();
        c.entries = vec![ViewEntry::Turn(t)];
        let IpcResponse::Conversation(back) =
            decode_response(&encode_response(IpcResponse::Conversation(c.clone())).unwrap())
                .unwrap()
        else {
            panic!()
        };
        assert_eq!(back, c, "sent untouched");
        let mut t = TurnView::default();
        t.reply = "\u{1}".repeat(40 * 1024);
        t.steps = steps(&"n".repeat(128), &"\u{1}".repeat(4096));
        c.entries = vec![ViewEntry::Turn(t)];
        let body = encode_response(IpcResponse::Conversation(c)).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES, "{} B", body.len());
        let IpcResponse::Conversation(back) = decode_response(&body).unwrap() else {
            panic!()
        };
        assert_eq!(back.entries.len(), 1, "the turn survives");
        // Review M3/ML1: headers go before the reply, in the view and in an older page.
        let mut t = TurnView::default();
        t.reply = "r".repeat(20 * 1024);
        t.history_id = Some("h-1".into());
        t.steps = steps(
            &"n".repeat(128),
            &"\"".repeat(STEP_DETAIL_VIEW_MAX_BYTES * 4),
        );
        let mut page = OlderPage::default();
        page.entries = vec![ViewEntry::Turn(t.clone())];
        let mut c = ConversationView::default();
        c.entries = vec![ViewEntry::Turn(t)];
        let back = [
            decode_response(&encode_response(IpcResponse::Conversation(c)).unwrap()).unwrap(),
            decode_response(&encode_response(IpcResponse::OlderPage(Box::new(page))).unwrap())
                .unwrap(),
        ];
        for b in back {
            let entries = match b {
                IpcResponse::Conversation(c) => c.entries,
                IpcResponse::OlderPage(p) => p.entries,
                _ => panic!(),
            };
            let [ViewEntry::Turn(t)] = entries.as_slice() else {
                panic!("the turn survives")
            };
            assert_eq!(t.reply.len(), 20 * 1024, "the reply is whole");
            assert!(!t.steps.is_empty() && t.steps.len() < TURN_STEPS_MAX);
            assert_eq!(t.steps.last().map(|s| s.step), Some(200), "the newest stay");
        }
    }

    /// An older page always fits one frame too: the oldest entries go first (and `has_more`
    /// says so), then the longest text is halved; a page that fits is untouched.
    #[test]
    fn older_page_always_fits_a_frame() {
        let controls = "\u{1}".repeat(60 * 1024);
        let turn = |reply: &str| {
            let mut t = TurnView::default();
            t.reply = reply.to_owned();
            t.history_id = Some(format!("h{}", reply.len() % 1000));
            ViewEntry::Turn(t)
        };
        let mut many = older();
        many.has_more = false;
        many.next = None;
        many.entries = (0..40)
            .map(|i| {
                let mut e = turn(&format!("{i}{controls}"));
                if let ViewEntry::Turn(t) = &mut e {
                    t.history_id = Some(format!("h{i}"));
                }
                e
            })
            .collect();
        let mut one = older();
        one.has_more = false;
        one.next = None;
        one.entries = vec![turn(&controls)];
        for (page, newest) in [(many, "39"), (one, "")] {
            let body = encode_response(IpcResponse::OlderPage(Box::new(page))).unwrap();
            assert!(body.len() <= MAX_FRAME_BYTES, "{} B", body.len());
            let IpcResponse::OlderPage(back) = decode_response(&body).unwrap() else {
                panic!("not a page")
            };
            assert_eq!(back.conversation, "0b9d");
            let [.., ViewEntry::Turn(last)] = &back.entries[..] else {
                panic!("the newest entry survives")
            };
            assert!(last.reply.starts_with(newest));
            if back.entries.len() < 40 && newest == "39" {
                assert!(back.has_more, "dropped entries are still older history");
                // The app goes on right before the oldest entry it got: nothing skipped.
                let ViewEntry::Turn(oldest) = &back.entries[0] else {
                    panic!()
                };
                assert_eq!(back.next, oldest.history_id);
            }
        }
        let small = older();
        let IpcResponse::OlderPage(back) = decode_response(
            &encode_response(IpcResponse::OlderPage(Box::new(small.clone()))).unwrap(),
        )
        .unwrap() else {
            panic!()
        };
        assert_eq!(*back, small);
    }

    /// Trimming follows the core's `older_from`: history without an id (OpenClaw's `id: null`)
    /// still counts as history, and the cursor is the FIRST history entry's id, never a later
    /// one (that would page back over rows the app already has).
    #[test]
    fn trimming_never_skips_history_without_an_id() {
        let entries: Vec<ViewEntry> = (0..40)
            .map(|i| {
                let mut t = TurnView::default();
                t.reply = format!("{i}{}", "\u{1}".repeat(1024));
                t.outcome = Some(TurnOutcome::Done);
                t.history_id = (i == 39).then(|| "h39".to_owned());
                ViewEntry::Turn(t)
            })
            .collect();
        let mut hist = conversation();
        hist.has_older = false;
        hist.older_from = None;
        hist.entries = entries.clone();
        let body = encode_response(IpcResponse::Conversation(hist)).unwrap();
        let IpcResponse::Conversation(back) = decode_response(&body).unwrap() else {
            panic!()
        };
        assert!(back.entries.len() < 40);
        assert!(
            back.has_older,
            "id-less history that left is older history too"
        );
        assert_eq!(back.older_from, None, "the first history entry has no id");
        let mut page = older();
        page.has_more = false;
        page.next = None;
        page.entries = entries;
        let body = encode_response(IpcResponse::OlderPage(Box::new(page))).unwrap();
        let IpcResponse::OlderPage(back) = decode_response(&body).unwrap() else {
            panic!()
        };
        assert!(back.entries.len() < 40 && back.has_more);
        assert_eq!(back.next, None, "never past the id-less rows kept");
    }

    /// Replies whose files alone do not fit the frame, all live after one of history (so no entry
    /// may leave): the oldest files go, counted, and the newest stay.
    #[test]
    fn files_that_do_not_fit_are_left_out_and_counted() {
        let mut c = conversation();
        c.entries = (0..20)
            .map(|i| {
                let mut t = TurnView::default();
                t.turn_id = format!("t-{i}");
                t.history_id = (i == 0).then(|| "h0".to_owned());
                if i == 0 {
                    t.turn_id.clear();
                }
                t.outcome = Some(TurnOutcome::Done);
                t.files = (0..8)
                    .map(|n| ReplyFileView {
                        name: "\"".repeat(200),
                        mime: "\"".repeat(200),
                        message_id: Some("a".into()),
                        index: Some(n),
                        ..ReplyFileView::default()
                    })
                    .collect();
                ViewEntry::Turn(t)
            })
            .collect();
        let body = encode_response(IpcResponse::Conversation(c)).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES);
        let IpcResponse::Conversation(back) = decode_response(&body).unwrap() else {
            panic!()
        };
        assert_eq!(back.entries.len(), 20);
        let kept: Vec<(usize, u32)> = back
            .entries
            .iter()
            .map(|e| match e {
                ViewEntry::Turn(t) => (t.files.len(), t.files_left_out),
                other => panic!("{other:?}"),
            })
            .collect();
        assert!(kept.iter().all(|&(n, out)| n as u32 + out == 8), "{kept:?}");
        assert_eq!((kept[0], kept[19]), ((0, 8), (8, 0)));
    }

    /// Review M1 (PR 4c): live entries that escape big never push the newest history entry out
    /// of the frame (texts are halved instead), so the app always has the cursor the core has.
    #[test]
    fn the_newest_history_entry_stays_in_the_frame() {
        let mut c = conversation();
        let mut h = TurnView::default();
        h.reply = "antes".into();
        h.outcome = Some(TurnOutcome::Done);
        h.history_id = Some("h1".into());
        let live = |i: usize| {
            let mut t = TurnView::default();
            t.turn_id = format!("t-{i}");
            t.reply = "\"".repeat(8 * 1024); // 2x when escaped
            t.outcome = Some(TurnOutcome::Done);
            ViewEntry::Turn(t)
        };
        c.has_older = false;
        c.entries = std::iter::once(ViewEntry::Turn(h))
            .chain((0..6).map(live))
            .collect();
        c.older_from = Some("h1".into());
        let body = encode_response(IpcResponse::Conversation(c)).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES);
        let IpcResponse::Conversation(back) = decode_response(&body).unwrap() else {
            panic!()
        };
        assert_eq!(back.entries.len(), 7, "nothing dropped: texts halved");
        assert_eq!(back.older_from, Some("h1".into()));
    }

    /// The list too: 50 titles that escape 6x would be ~75 KiB; the oldest go until it fits.
    #[test]
    fn conversation_list_always_fits_a_frame() {
        let title = "\u{1}".repeat(256);
        let big: Vec<ConversationSummary> = (0..50)
            .map(|i| {
                let mut c = ConversationSummary::default();
                c.id = format!("{i:0>128}");
                c.title = Some(title.clone());
                c.agent = Some("a".repeat(64));
                c.device = Some(title[..128].into());
                c
            })
            .collect();
        let body = encode_response(IpcResponse::Conversations(list_of(
            big.clone(),
            ListState::Failed,
        )))
        .unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES, "{} B", body.len());
        let IpcResponse::Conversations(back) = decode_response(&body).unwrap() else {
            panic!()
        };
        assert_eq!(back.state, ListState::Failed);
        let back = back.conversations;
        assert!(!back.is_empty() && back.len() < 50);
        assert_eq!(back[..], big[..back.len()], "the newest kept, untouched");
    }

    /// v10: every kind, risk and decision crosses intact.
    #[test]
    fn approval_values_round_trip() {
        let decisions = [
            None,
            Some(ApprovalDecision::Approved),
            Some(ApprovalDecision::Denied),
            Some(ApprovalDecision::Expired),
            Some(ApprovalDecision::Resolved),
        ];
        for kind in [
            ApprovalKind::Exec,
            ApprovalKind::Plugin,
            ApprovalKind::Other,
        ] {
            for risk in [ApprovalRisk::Normal, ApprovalRisk::High] {
                for (i, d) in decisions.iter().enumerate() {
                    let mut a = ApprovalView::default();
                    a.id = format!("a{i}");
                    a.kind = kind;
                    a.risk = risk;
                    a.resolved = d.map(|d| ApprovalResolution::new(d, None));
                    a.cut = i % 2 == 1;
                    let mut v = ApprovalsView::default();
                    v.items = vec![a];
                    v.can_approve_high = if i % 2 == 0 { Some(false) } else { None };
                    let r = IpcResponse::Approvals(v);
                    assert_eq!(
                        decode_response(&encode_response(r.clone()).unwrap()).unwrap(),
                        r
                    );
                }
            }
        }
    }

    fn big_approval(i: usize, title: &str, summary: &str) -> ApprovalView {
        let mut a = ApprovalView::default();
        a.id = format!("{i:0>64}");
        a.conversation = format!("c{i:0>63}");
        a.kind = ApprovalKind::Exec;
        a.title = title.into();
        a.summary = summary.into();
        a.risk = ApprovalRisk::High;
        a.expires_at = Some("2026-12-15T18:02:00.123456+00:00".into());
        a
    }

    /// The budget in `ports::ipc`: 64 ASCII approvals at the gateway's limits (120 + 500
    /// characters, 64-byte ids) fit one frame untouched.
    #[test]
    fn sixty_four_ascii_approvals_fit_untouched() {
        let mut v = ApprovalsView::default();
        v.items = (0..APPROVALS_MAX)
            .map(|i| big_approval(i, &"t".repeat(120), &"s".repeat(500)))
            .collect();
        v.can_approve_high = Some(false);
        let body = encode_response(IpcResponse::Approvals(v.clone())).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES, "{} B", body.len());
        // Equal to the input, so every `cut` is still false.
        assert_eq!(decode_response(&body).unwrap(), IpcResponse::Approvals(v));
    }

    /// Worst case (4-byte characters, quotes and control characters that escape 6x, at the
    /// core's byte caps): still one frame, resolved items go first, every pending one is kept and
    /// an item whose text was cut says so in `cut`.
    #[test]
    fn approvals_always_fit_a_frame_and_keep_every_pending_one() {
        let nasty_title: String = "\u{1F600}\"\u{1}".repeat(APPROVAL_TITLE_MAX_BYTES / 6);
        let nasty_summary: String = "\u{1F600}\"\u{1}".repeat(APPROVAL_SUMMARY_MAX_BYTES / 6);
        let mut v = ApprovalsView::default();
        v.items = (0..APPROVALS_MAX)
            .map(|i| {
                let mut a = big_approval(i, &nasty_title, &nasty_summary);
                if i % 4 == 0 {
                    a.resolved = Some(ApprovalResolution::new(
                        ApprovalDecision::Denied,
                        Some("Sito".into()),
                    ));
                }
                a
            })
            .collect();
        let body = encode_response(IpcResponse::Approvals(v.clone())).unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES, "{} B", body.len());
        let IpcResponse::Approvals(back) = decode_response(&body).unwrap() else {
            panic!()
        };
        let pending: Vec<&String> = v
            .items
            .iter()
            .filter(|a| a.resolved.is_none())
            .map(|a| &a.id)
            .collect();
        let kept: Vec<&String> = back.items.iter().map(|a| &a.id).collect();
        assert_eq!(
            kept, pending,
            "resolved went first, every pending one stayed, in order"
        );
        for a in &back.items {
            assert!(a.title.len() <= nasty_title.len());
            assert!(a.cut, "every kept item was cut, and says so");
            assert!(a.summary.ends_with('…'));
        }
    }

    #[test]
    fn user_content_never_prints() {
        let secret = "mi cita con el médico";
        let r = IpcRequest::SendText {
            text: UserText(secret.into()),
            interrupt: true,
        };
        assert!(!format!("{r:?}").contains(secret));
        let mut p = older();
        if let ViewEntry::Message(m) = &mut p.entries[0] {
            m.text = secret.into();
        }
        let page = IpcResponse::OlderPage(Box::new(p.clone()));
        assert!(!format!("{page:?}").contains(secret));
        let w: WireResponse = serde_json::from_slice(&encode_response(page).unwrap()).unwrap();
        assert!(!format!("{w:?}").contains(secret));
        let mut c = conversation();
        c.live = secret.into();
        c.draft = Some(secret.into());
        if let ViewEntry::Message(m) = &mut c.entries[0] {
            m.text = secret.into();
            m.from_name = Some(secret.into());
        }
        if let ViewEntry::Turn(t) = &mut c.entries[1] {
            t.reply = secret.into();
            t.by_name = Some(secret.into());
        }
        let resp = IpcResponse::Conversation(c.clone());
        assert!(!format!("{resp:?}").contains(secret));
        assert!(!format!("{:?}", conversation_to_wire(c)).contains(secret));
        let mut l = list();
        l.conversations[0].title = Some(secret.into());
        assert!(!format!("{:?}", IpcResponse::Conversations(l.clone())).contains(secret));
        let w: Vec<WireSummary> = l.conversations.into_iter().map(summary_to_wire).collect();
        assert!(!format!("{w:?}").contains(secret));
        let w: WireRequest = serde_json::from_slice(&encode_request(&r).unwrap()).unwrap();
        assert!(!format!("{w:?}").contains(secret));
        // v10: an approval's title, summary and who answered.
        let mut v = approvals();
        v.items[0].title = secret.into();
        v.items[0].summary = secret.into();
        v.items[1].resolved = Some(ApprovalResolution::new(
            ApprovalDecision::Approved,
            Some(secret.into()),
        ));
        let resp = IpcResponse::Approvals(v.clone());
        assert!(!format!("{resp:?}").contains(secret));
        let w: WireResponse = serde_json::from_slice(&encode_response(resp).unwrap()).unwrap();
        assert!(!format!("{w:?}").contains(secret));
        assert!(!format!("{:?}", approvals_to_wire(v)).contains(secret));
    }

    /// Every list fits one frame whatever the texts (JSON escapes a control character to 6
    /// bytes): the last rows go first, the rest round-trips exactly.
    #[test]
    fn vocabulary_list_always_fits_a_frame() {
        let nasty = "\u{1}".repeat(60);
        let rows: Vec<VocabularyEntry> = (1..=200)
            .map(|id| VocabularyEntry::Rule {
                id,
                from: nasty.clone(),
                to: nasty.clone(),
                learned: id % 2 == 0,
            })
            .collect();
        let body = encode_response(IpcResponse::VocabularyList(Box::new(VocabularyList::new(
            VocabularyKind::Rule,
            rows.clone(),
        ))))
        .unwrap();
        assert!(body.len() <= MAX_FRAME_BYTES, "{}", body.len());
        let IpcResponse::VocabularyList(back) = decode_response(&body).unwrap() else {
            panic!("not a list")
        };
        assert!(back.entries.len() < rows.len() && !back.entries.is_empty());
        assert_eq!(back.entries[..], rows[..back.entries.len()]);
        // A normal list is whole.
        let few: Vec<VocabularyEntry> = rows.into_iter().take(3).collect();
        let body = encode_response(IpcResponse::VocabularyList(Box::new(VocabularyList::new(
            VocabularyKind::Rule,
            few.clone(),
        ))))
        .unwrap();
        let IpcResponse::VocabularyList(back) = decode_response(&body).unwrap() else {
            panic!("not a list")
        };
        assert_eq!(back.entries, few);
    }

    /// What the person typed or the gateway learned never shows in `Debug`, on either side.
    #[test]
    fn vocabulary_debug_prints_sizes_never_content() {
        let secret = "sentinelword";
        let e = || VocabularyEntry::Rule {
            id: 1,
            from: secret.into(),
            to: secret.into(),
            learned: true,
        };
        let mut c = ConversationView::default();
        c.learned = Some(Box::new(LearnedView::new(1, vec![e()])));
        let reqs = [
            IpcRequest::AddVocabularyTerm {
                term: UserText(secret.into()),
            },
            IpcRequest::AddVocabularyRule {
                from: UserText(secret.into()),
                to: UserText(secret.into()),
            },
        ];
        for r in &reqs {
            assert!(!format!("{r:?}").contains(secret));
            let w: WireRequest = serde_json::from_slice(&encode_request(r).unwrap()).unwrap();
            assert!(!format!("{w:?}").contains(secret));
        }
        for resp in [
            IpcResponse::VocabularyAdded(Box::new(e())),
            IpcResponse::VocabularyList(Box::new(VocabularyList::new(
                VocabularyKind::Rule,
                vec![e()],
            ))),
            IpcResponse::Conversation(c.clone()),
        ] {
            assert!(!format!("{resp:?}").contains(secret), "{resp:?}");
            let body = encode_response(resp).unwrap();
            let w: WireResponse = serde_json::from_slice(&body).unwrap();
            assert!(!format!("{w:?}").contains(secret), "{w:?}");
        }
        assert!(!format!("{:?}", conversation_to_wire(c)).contains(secret));
    }

    /// Golden JSON: this is what the Swift app parses. Changing it is an IPC_VERSION bump.
    #[test]
    fn golden_json() {
        let s = String::from_utf8(encode_plain(IpcResponse::Event(report())).unwrap()).unwrap();
        assert_eq!(
            s,
            r#"{"type":"event","data":{"link":"ready","phase":"ready","gateway":{"address":"http://green-house:8004","name":"green-house","version":"1.29.0","client_name":"Mac de Sito","user":"Sito"},"sessions":3,"turns_completed":7,"boot_mode":"normal","peer_check":"same_signer","transcriber":"up","tts":"down","read_only":false,"account":null,"orchestrator":"unknown","outages":[]}}"#
        );
        let s = String::from_utf8(encode_plain(IpcResponse::Conversation(conversation())).unwrap())
            .unwrap();
        assert_eq!(
            s,
            r#"{"type":"conversation","data":{"id":"0b9d","activity":"recording","live":"pon la","draft":"borrador","entries":[{"type":"message","data":{"id":"r-1","text":"¿qué tiempo hace?","mine":false,"from_name":"Cocina","state":"pending","error_code":null,"history_id":null,"attachments":[{"index":1,"name":"foto.jpg","mime":"image/jpeg","size":1200,"width":4,"height":null}]}},{"type":"turn","data":{"turn_id":"t-3","source":"mine","by_name":"Cocina","by_self":false,"reply":"Soleado.","progress":"tool","tool":"ha_call_service","outcome":null,"error_code":null,"history_id":null,"steps":[{"step":1,"name":"exec","state":"failed","ms":2310,"detail":"ls -la","at":3,"io":true},{"step":0,"name":null,"state":"running","ms":null,"detail":null,"at":0,"io":false}],"files":[{"message_id":"a-7","index":0,"name":"informe.pdf","mime":"application/pdf","size":193,"width":null,"height":null,"error":null},{"message_id":null,"index":null,"name":"plano.png","mime":"","size":0,"width":null,"height":null,"error":"attachment_pending"}],"files_left_out":2}},{"type":"turn","data":{"turn_id":"t-4","source":"push","by_name":null,"by_self":false,"reply":"Recuerda la cita.","progress":null,"tool":null,"outcome":"error","error_code":"TURN_ERROR","history_id":null,"steps":[],"files":[],"files_left_out":0}},{"type":"message","data":{"id":"","text":"otra","mine":true,"from_name":null,"state":"failed","error_code":"missing_scope","history_id":null,"attachments":[]}}],"state":"loading","mic":"granted","transcriber":"degraded","notice":{"type":"silence_cut"},"read_only":true,"agents":["main","cocina"],"default_agent":"main","notify_device":true,"has_older":true,"older_from":"h-9","listen":{"conversation":"0b9d","turn_id":"t-3","history_id":null,"state":"playing"},"learned":{"seq":3,"entries":[{"kind":"term","id":7,"term":"main","from":null,"to":null,"learned":true},{"kind":"rule","id":9,"term":null,"from":"mina","to":"main","learned":true}]}}}"#
        );
        for (resp, json) in [
            (
                IpcResponse::ConversationSubscribed,
                r#"{"type":"conversation_subscribed"}"#,
            ),
            (IpcResponse::CaptureStarted, r#"{"type":"capture_started"}"#),
            (
                IpcResponse::CaptureRefused(CaptureRefusal::PermissionNotDetermined),
                r#"{"type":"capture_refused","data":{"reason":"permission_not_determined"}}"#,
            ),
            (IpcResponse::CaptureEnded, r#"{"type":"capture_ended"}"#),
            (
                IpcResponse::CaptureModeSet,
                r#"{"type":"capture_mode_set"}"#,
            ),
            (
                IpcResponse::CaptureLevel(200),
                r#"{"type":"capture_level","data":{"level":200}}"#,
            ),
            (
                IpcResponse::Dictated(Dictation::new("hola \"Fogar\"".into(), true)),
                r#"{"type":"dictated","data":{"text":"hola \"Fogar\"","partial":true,"incomplete":null}}"#,
            ),
            (
                IpcResponse::Dictated(incomplete("hola", IncompleteReason::NoFinal)),
                r#"{"type":"dictated","data":{"text":"hola","partial":true,"incomplete":"no_final"}}"#,
            ),
            (IpcResponse::TextAccepted, r#"{"type":"text_accepted"}"#),
            (
                IpcResponse::TextRefused(TextRefusal::TooLong),
                r#"{"type":"text_refused","data":{"reason":"too_long"}}"#,
            ),
            (
                IpcResponse::TurnCancelSent,
                r#"{"type":"turn_cancel_sent"}"#,
            ),
            (
                IpcResponse::TurnCancelNotReady,
                r#"{"type":"turn_cancel_not_ready"}"#,
            ),
            (IpcResponse::ListSubscribed, r#"{"type":"list_subscribed"}"#),
            (
                IpcResponse::ConversationOpened,
                r#"{"type":"conversation_opened"}"#,
            ),
            (
                IpcResponse::Conversations(list()),
                r#"{"type":"conversations","data":{"conversations":[{"id":"0b9d","title":"La serie","private":false,"last_turn_at":"2026-11-27T10:00:00Z","running":true,"group":"Casa / 2026","agent":"main","device":"Tele del salón","deleting":true},{"id":"c-2","title":null,"private":true,"last_turn_at":null,"running":false,"group":null,"agent":null,"device":null,"deleting":false}],"state":"ready"}}"#,
            ),
            (
                IpcResponse::TextRefused(TextRefusal::MissingScope),
                r#"{"type":"text_refused","data":{"reason":"missing_scope"}}"#,
            ),
            (
                IpcResponse::MicPermission(MicPermission::NotDetermined),
                r#"{"type":"mic_permission","data":{"state":"not_determined"}}"#,
            ),
        ] {
            assert_eq!(
                String::from_utf8(encode_plain(resp).unwrap()).unwrap(),
                json
            );
        }
        for (req, json) in v4_requests().iter().zip([
            r#"{"type":"subscribe_conversation"}"#,
            r#"{"type":"send_text","data":{"text":"hola \"Fogar\"\n","interrupt":false}}"#,
            r#"{"type":"capture_start","data":{"gesture":"hold","mode":{"type":"hold"},"then":"review"}}"#,
            r#"{"type":"capture_start","data":{"gesture":"toggle","mode":{"type":"hold"},"then":"review"}}"#,
            r#"{"type":"capture_end","data":{"then":"send"}}"#,
            r#"{"type":"capture_end","data":{"then":"review"}}"#,
            r#"{"type":"capture_end","data":{"then":"discard"}}"#,
            r#"{"type":"cancel_turn"}"#,
            r#"{"type":"request_mic_permission"}"#,
            r#"{"type":"list_conversations"}"#,
            r#"{"type":"open_conversation","data":{"id":"0b9d"}}"#,
            r#"{"type":"new_conversation","data":{"agent":null}}"#,
        ]) {
            assert_eq!(
                std::str::from_utf8(&encode_request(req).unwrap()).unwrap(),
                json
            );
        }
        // v11: dictation from any app.
        for (req, json) in v11_requests().iter().zip([
            r#"{"type":"capture_start","data":{"gesture":"hold","mode":{"type":"auto","data":{"silence_ms":1500}},"then":"deliver"}}"#,
            r#"{"type":"capture_start","data":{"gesture":"hold","mode":{"type":"hands_free"},"then":"send"}}"#,
            r#"{"type":"capture_end","data":{"then":"deliver"}}"#,
            r#"{"type":"set_capture_mode","data":{"mode":{"type":"auto","data":{"silence_ms":1000}}}}"#,
            r#"{"type":"set_capture_mode","data":{"mode":{"type":"auto","data":{"silence_ms":3000}}}}"#,
            r#"{"type":"set_capture_mode","data":{"mode":{"type":"hands_free"}}}"#,
            r#"{"type":"set_capture_mode","data":{"mode":{"type":"hold"}}}"#,
        ]) {
            assert_eq!(
                std::str::from_utf8(&encode_request(req).unwrap()).unwrap(),
                json
            );
        }
        // v7: writing for real.
        for (req, json) in v7_requests().iter().zip([
            r#"{"type":"send_text","data":{"text":"ya","interrupt":true}}"#,
            r#"{"type":"new_conversation","data":{"agent":"cocina"}}"#,
            r#"{"type":"withdraw","data":{"message_id":"run-7"}}"#,
            r#"{"type":"load_older","data":{"before":"h-7"}}"#,
            r#"{"type":"set_notify_device","data":{"on":true}}"#,
            r#"{"type":"set_notify_device","data":{"on":false}}"#,
        ]) {
            assert_eq!(
                std::str::from_utf8(&encode_request(req).unwrap()).unwrap(),
                json
            );
        }
        // v9: the account, the orchestrator and the home's state.
        assert_eq!(
            String::from_utf8(encode_plain(IpcResponse::Event(report_v9())).unwrap()).unwrap(),
            r#"{"type":"event","data":{"link":"ready","phase":"ready","gateway":{"address":"http://green-house:8004","name":"green-house","version":"1.29.0","client_name":"Mac de Sito","user":"Sito"},"sessions":3,"turns_completed":7,"boot_mode":"normal","peer_check":"same_signer","transcriber":"up","tts":"down","read_only":false,"account":{"display_name":"Sito","username":"sito","role":"owner","home":"green-house","admin":true,"permissions":["house.view","people"]},"orchestrator":"reconnecting","outages":[{"at_ms":1766700600000,"secs":240}]}}"#
        );
        for (resp, json) in [
            (
                IpcResponse::SystemStateWatch { on: true },
                r#"{"type":"system_state_watch","data":{"on":true}}"#,
            ),
            (
                IpcResponse::SystemState(SystemStateUpdate::State(r#"{"gateway":{}}"#.into())),
                r#"{"type":"system_state","data":{"json":"{\"gateway\":{}}","error":null}}"#,
            ),
            (
                IpcResponse::SystemState(SystemStateUpdate::Failed(SystemStateError::Forbidden)),
                r#"{"type":"system_state","data":{"json":null,"error":"forbidden"}}"#,
            ),
            (
                IpcResponse::SystemState(SystemStateUpdate::Failed(SystemStateError::TooLarge)),
                r#"{"type":"system_state","data":{"json":null,"error":"too_large"}}"#,
            ),
        ] {
            assert_eq!(
                String::from_utf8(encode_plain(resp).unwrap()).unwrap(),
                json
            );
        }
        // v10: the approvals.
        for (resp, json) in [
            (
                IpcResponse::ApprovalsSubscribed,
                r#"{"type":"approvals_subscribed"}"#,
            ),
            (
                IpcResponse::Approvals(approvals()),
                r#"{"type":"approvals","data":{"items":[{"id":"9f2c","conversation":"c-1","kind":"exec","title":"Ejecutar un comando","summary":"ls -la \"/tmp\"","risk":"high","expires_at":"2026-12-15T18:02:00+00:00","resolved":null,"cut":false},{"id":"41ab","conversation":"c-7","kind":"plugin","title":"Enviar el correo","summary":"","risk":"normal","expires_at":null,"resolved":{"decision":"approved","by":"Sito"},"cut":false}],"can_approve_high":true}}"#,
            ),
            (
                IpcResponse::Approvals(ApprovalsView::default()),
                r#"{"type":"approvals","data":{"items":[],"can_approve_high":null}}"#,
            ),
            (
                IpcResponse::ApprovalAnswered(ApprovalOutcome::AlreadyResolved),
                r#"{"type":"approval_answered","data":{"outcome":"already_resolved"}}"#,
            ),
            (
                IpcResponse::ApprovalAnswered(ApprovalOutcome::NotReady),
                r#"{"type":"approval_answered","data":{"outcome":"not_ready"}}"#,
            ),
            (
                IpcResponse::StepIo(Some(step_io())),
                r#"{"type":"step_io","data":{"turn":"t-3","step":1,"found":true,"detail":"ls -la","input":"ls -la\n\tcd /","output":null,"cut":true}}"#,
            ),
            (
                IpcResponse::StepIo(None),
                r#"{"type":"step_io","data":{"turn":"","step":0,"found":false,"detail":null,"input":null,"output":null,"cut":false}}"#,
            ),
        ] {
            assert_eq!(
                String::from_utf8(encode_plain(resp).unwrap()).unwrap(),
                json
            );
        }
        for (req, json) in v10_requests().iter().zip([
            r#"{"type":"watch_approvals"}"#,
            r#"{"type":"answer_approval","data":{"id":"9f2c","approve":true}}"#,
            r#"{"type":"answer_approval","data":{"id":"41ab","approve":false}}"#,
        ]) {
            assert_eq!(
                std::str::from_utf8(&encode_request(req).unwrap()).unwrap(),
                json
            );
        }
        for (req, json) in v9_requests().iter().zip([
            r#"{"type":"watch_system_state","data":{"on":true}}"#,
            r#"{"type":"watch_system_state","data":{"on":false}}"#,
        ]) {
            assert_eq!(
                std::str::from_utf8(&encode_request(req).unwrap()).unwrap(),
                json
            );
        }
        // v20: timers, reminders and their alerts.
        for (req, json) in v20_requests().iter().zip([
            r#"{"type":"watch_alerts"}"#,
            r#"{"type":"alert_shown","data":{"id":"a-1"}}"#,
            r#"{"type":"listen_alert","data":{"id":"a-1"}}"#,
            r#"{"type":"alert_seen","data":{"id":"a-1"}}"#,
            r#"{"type":"snooze_alert","data":{"id":"a-1"}}"#,
            r#"{"type":"cancel_automation","data":{"id":"a-1"}}"#,
            r#"{"type":"continue_order","data":{"id":"a-1"}}"#,
        ]) {
            assert_eq!(
                std::str::from_utf8(&encode_request(req).unwrap()).unwrap(),
                json
            );
        }
        for (resp, json) in v20_responses().into_iter().zip([
            r#"{"type":"alerts_subscribed"}"#,
            r#"{"type":"alerts","data":{"alerts":null}}"#,
            r#"{"type":"alerts","data":{"alerts":[{"id":"a-1","kind":"timer","text":"la \"pasta\"","due_ms":1798221600000,"late":true,"ring":true,"ring_until_ms":1798222200000,"home":false,"conversation":"0b9d","voice":"playing","outcome":null,"sticky":false},{"id":"","kind":"reminder","text":null,"due_ms":0,"late":false,"ring":false,"ring_until_ms":null,"home":false,"conversation":null,"voice":null,"outcome":null,"sticky":false}]}}"#,
            r#"{"type":"automations","data":{"automations":null}}"#,
            r#"{"type":"automations","data":{"automations":[{"id":"a-3","kind":"timer","text":null,"next_ms":0,"duration_s":600,"days":[],"home":false},{"id":"a-2","kind":"reminder","text":"Sacar la basura","next_ms":1798221600000,"duration_s":null,"days":["mon","tue","wed","thu","fri","sat","sun"],"home":true}]}}"#,
            r#"{"type":"alert_done"}"#,
            r#"{"type":"action_refused","data":{"reason":"limit_reached"}}"#,
            r#"{"type":"action_refused","data":{"reason":"not_waiting"}}"#,
        ]) {
            let debug = format!("{resp:?}");
            assert!(!debug.contains("pasta") && !debug.contains("basura"));
            let body = encode_response(resp).unwrap();
            let wire: WireResponse = serde_json::from_slice(&body).unwrap();
            let debug = format!("{wire:?}");
            assert!(!debug.contains("pasta") && !debug.contains("basura"));
            assert_eq!(std::str::from_utf8(&body).unwrap(), json);
        }
        // v22: how an order ended.
        for (a, outcome) in orders().into_iter().zip([
            r#"null,"sticky":true"#,
            r#""done","sticky":false"#,
            r#""failed","sticky":false"#,
            r#""unconfirmed","sticky":false"#,
            r#""waiting","sticky":false"#,
            r#""paused","sticky":false"#,
            r#""limit","sticky":false"#,
        ]) {
            let body = encode_response(IpcResponse::Alerts(Some(vec![a]))).unwrap();
            assert_eq!(
                std::str::from_utf8(&body).unwrap(),
                format!(
                    r#"{{"type":"alerts","data":{{"alerts":[{{"id":"","kind":"order","text":null,"due_ms":0,"late":false,"ring":false,"ring_until_ms":null,"home":false,"conversation":null,"voice":null,"outcome":{outcome}}}]}}}}"#
                )
            );
        }
        // v15: the conversation groups.
        for (req, json) in v15_requests().iter().zip([
            r#"{"type":"create_group","data":{"name":"Casa"}}"#,
            r#"{"type":"move_to_group","data":{"id":"0b9d","group":"Casa"}}"#,
            r#"{"type":"move_to_group","data":{"id":"0b9d","group":null}}"#,
            r#"{"type":"rename_group","data":{"name":"Casa","to":"Hogar"}}"#,
            r#"{"type":"delete_group","data":{"name":"Hogar"}}"#,
            r#"{"type":"ask_github_state","data":{"owner":"fogarhome","repo":"fogar-agent","pull":true,"number":116}}"#,
        ]) {
            assert_eq!(
                std::str::from_utf8(&encode_request(req).unwrap()).unwrap(),
                json
            );
        }
        for (resp, json) in v15_responses().into_iter().zip([
            r#"{"type":"conversation_groups","data":{"groups":["Casa","Trabajo \"2026\""]}}"#,
            r#"{"type":"conversation_groups","data":{"groups":[]}}"#,
            r#"{"type":"conversation_groups","data":{"groups":null}}"#,
            r#"{"type":"group_done"}"#,
            r#"{"type":"github_state","data":{"state":null}}"#,
            r#"{"type":"github_state","data":{"state":"open"}}"#,
            r#"{"type":"github_state","data":{"state":"draft"}}"#,
            r#"{"type":"github_state","data":{"state":"merged"}}"#,
            r#"{"type":"github_state","data":{"state":"closed"}}"#,
            r#"{"type":"group_refused","data":{"reason":"invalid"}}"#,
            r#"{"type":"group_refused","data":{"reason":"not_found"}}"#,
            r#"{"type":"group_refused","data":{"reason":"exists"}}"#,
            r#"{"type":"group_refused","data":{"reason":"too_many"}}"#,
            r#"{"type":"group_refused","data":{"reason":"forbidden"}}"#,
            r#"{"type":"group_refused","data":{"reason":"unavailable"}}"#,
            r#"{"type":"group_refused","data":{"reason":"not_ready"}}"#,
        ]) {
            assert_eq!(
                String::from_utf8(encode_plain(resp).unwrap()).unwrap(),
                json
            );
        }
        // Swift leaves a nil group out: that is «out of any group», like `null`.
        assert_eq!(
            decode_request(br#"{"type":"move_to_group","data":{"id":"0b9d"}}"#).unwrap(),
            v15_requests()[2]
        );
        // A group name never shows in `Debug`.
        for r in [
            format!(
                "{:?}",
                IpcResponse::ConversationGroups(Some(GroupNames(vec!["sentinel".into()])))
            ),
            format!(
                "{:?}",
                IpcRequest::RenameGroup {
                    name: UserText("sentinel".into()),
                    to: UserText("sentinel".into())
                }
            ),
            format!("{:?}", IpcResponse::Conversations(list())),
            format!(
                "{:?}",
                decode_request(br#"{"type":"move_to_group","data":{"id":"c","group":"sentinel"}}"#)
                    .unwrap()
            ),
        ] {
            assert!(!r.contains("sentinel") && !r.contains("Casa"), "{r}");
        }
        // v12: the person's vocabulary.
        for (req, json) in v12_requests().iter().zip([
            r#"{"type":"list_vocabulary","data":{"kind":"term"}}"#,
            r#"{"type":"list_vocabulary","data":{"kind":"rule"}}"#,
            r#"{"type":"add_vocabulary_term","data":{"term":"main"}}"#,
            r#"{"type":"add_vocabulary_rule","data":{"from":"mina","to":"main"}}"#,
            r#"{"type":"delete_vocabulary","data":{"kind":"term","id":7}}"#,
            r#"{"type":"delete_vocabulary","data":{"kind":"rule","id":9}}"#,
        ]) {
            assert_eq!(
                std::str::from_utf8(&encode_request(req).unwrap()).unwrap(),
                json
            );
        }
        for (resp, json) in v10_responses().into_iter().zip([
            r#"{"type":"vocabulary_list","data":{"kind":"term","entries":[{"kind":"term","id":7,"term":"main","from":null,"to":null,"learned":false}]}}"#,
            r#"{"type":"vocabulary_list","data":{"kind":"rule","entries":[{"kind":"rule","id":9,"term":null,"from":"mina","to":"main","learned":false}]}}"#,
            r#"{"type":"vocabulary_list","data":{"kind":"term","entries":[]}}"#,
            r#"{"type":"vocabulary_added","data":{"kind":"term","id":7,"term":"main","from":null,"to":null,"learned":false}}"#,
            r#"{"type":"vocabulary_added","data":{"kind":"rule","id":9,"term":null,"from":"mina","to":"main","learned":false}}"#,
            r#"{"type":"vocabulary_deleted"}"#,
            r#"{"type":"vocabulary_refused","data":{"reason":"unsupported"}}"#,
            r#"{"type":"vocabulary_refused","data":{"reason":"person_required"}}"#,
            r#"{"type":"vocabulary_refused","data":{"reason":"too_many_writes"}}"#,
            r#"{"type":"vocabulary_refused","data":{"reason":"full"}}"#,
            r#"{"type":"vocabulary_refused","data":{"reason":"conflict"}}"#,
            r#"{"type":"vocabulary_refused","data":{"reason":"invalid"}}"#,
            r#"{"type":"vocabulary_refused","data":{"reason":"missing_scope"}}"#,
            r#"{"type":"vocabulary_refused","data":{"reason":"not_ready"}}"#,
            r#"{"type":"vocabulary_refused","data":{"reason":"busy"}}"#,
        ]) {
            assert_eq!(
                String::from_utf8(encode_plain(resp).unwrap()).unwrap(),
                json
            );
        }
        // v8: listening on demand.
        for (req, json) in v8_requests().iter().zip([
            r#"{"type":"listen","data":{"conversation":"0b9d","turn_id":"t-3","history_id":null}}"#,
            r#"{"type":"listen","data":{"conversation":"0b9d","turn_id":null,"history_id":"h-8"}}"#,
            r#"{"type":"stop_listening"}"#,
        ]) {
            assert_eq!(
                std::str::from_utf8(&encode_request(req).unwrap()).unwrap(),
                json
            );
        }
        // Absent ids are `null`.
        assert_eq!(
            decode_request(br#"{"type":"listen","data":{"conversation":"c","history_id":"h"}}"#)
                .unwrap(),
            IpcRequest::Listen {
                conversation: "c".into(),
                turn_id: None,
                history_id: Some("h".into()),
            }
        );
        for state in [
            ListenState::Loading,
            ListenState::Playing,
            ListenState::Unavailable,
            ListenState::NoVoice,
            ListenState::Failed,
        ] {
            let mut c = ConversationView::default();
            c.listen = Some(ListenView::new("c".into(), None, Some("h-8".into()), state));
            let back =
                decode_response(&encode_response(IpcResponse::Conversation(c.clone())).unwrap());
            assert_eq!(back.unwrap(), IpcResponse::Conversation(c));
        }
        // Another conversation than the open one (`id`): the listen is not tied to it.
        let mut c = ConversationView::default();
        c.id = Some("c-2".into());
        c.listen = Some(ListenView::new(
            "c-1".into(),
            None,
            Some("h-8".into()),
            ListenState::NoVoice,
        ));
        let s = String::from_utf8(encode_plain(IpcResponse::Conversation(c)).unwrap()).unwrap();
        assert!(
            s.ends_with(
                r#","listen":{"conversation":"c-1","turn_id":null,"history_id":"h-8","state":"no_voice"},"learned":null}}"#
            ),
            "{s}"
        );
        for (resp, json) in [
            (IpcResponse::ListenStarted, r#"{"type":"listen_started"}"#),
            (IpcResponse::ListenStopped, r#"{"type":"listen_stopped"}"#),
            (IpcResponse::GatewayNext, r#"{"type":"gateway_next"}"#),
            (IpcResponse::Withdrawn, r#"{"type":"withdrawn"}"#),
            (
                IpcResponse::NotifyDeviceSet,
                r#"{"type":"notify_device_set"}"#,
            ),
            (
                IpcResponse::OlderPage(Box::new(older())),
                r#"{"type":"older_page","data":{"conversation":"0b9d","entries":[{"type":"message","data":{"id":"","text":"¿y ayer?","mine":true,"from_name":null,"state":"past","error_code":null,"history_id":"h-7","attachments":[]}},{"type":"turn","data":{"turn_id":"","source":"mine","by_name":null,"by_self":false,"reply":"Llovió.","progress":null,"tool":null,"outcome":"done","error_code":null,"history_id":"h-8","steps":[],"files":[],"files_left_out":0}}],"has_more":true,"next":"h-7"}}"#,
            ),
            (
                IpcResponse::ActionRefused(ActionRefusal::AgentNotAllowed),
                r#"{"type":"action_refused","data":{"reason":"agent_not_allowed"}}"#,
            ),
            (
                IpcResponse::ActionRefused(ActionRefusal::NoHistoryId),
                r#"{"type":"action_refused","data":{"reason":"no_history_id"}}"#,
            ),
        ] {
            assert_eq!(
                String::from_utf8(encode_plain(resp).unwrap()).unwrap(),
                json
            );
        }
        let s = String::from_utf8(encode_plain(IpcResponse::Subscribed).unwrap()).unwrap();
        assert_eq!(s, r#"{"type":"subscribed"}"#);
        // v5: the account.
        let r = encode_request(&IpcRequest::Login(Box::new(LoginForm {
            address: "https://casa.ts.net".into(),
            username: "sito".into(),
            password: Password::parse("p\"w"),
            new_password: None,
        })))
        .unwrap();
        assert_eq!(
            std::str::from_utf8(&r).unwrap(),
            r#"{"type":"login","data":{"address":"https://casa.ts.net","username":"sito","password":"p\"w"}}"#
        );
        let r = encode_request(&IpcRequest::Logout).unwrap();
        assert_eq!(std::str::from_utf8(&r).unwrap(), r#"{"type":"logout"}"#);
        for (resp, json) in [
            (
                IpcResponse::LoggedIn(report().gateway.unwrap()),
                r#"{"type":"logged_in","data":{"address":"http://green-house:8004","name":"green-house","version":"1.29.0","client_name":"Mac de Sito","user":"Sito"}}"#,
            ),
            (
                IpcResponse::LoginFailed(LoginFailure::NeedsSecureAddress),
                r#"{"type":"login_failed","data":{"reason":"needs_secure_address"}}"#,
            ),
            (
                IpcResponse::LoggedOut {
                    gateway_reached: false,
                },
                r#"{"type":"logged_out","data":{"gateway_reached":false}}"#,
            ),
        ] {
            assert_eq!(
                String::from_utf8(encode_plain(resp).unwrap()).unwrap(),
                json
            );
        }
        let s = String::from_utf8(encode_plain(IpcResponse::Reconnecting).unwrap()).unwrap();
        assert_eq!(s, r#"{"type":"reconnecting"}"#);
        let r = encode_request(&IpcRequest::Reconnect).unwrap();
        assert_eq!(std::str::from_utf8(&r).unwrap(), r#"{"type":"reconnect"}"#);
    }

    /// v24: the app and the agent name the operations alike, bodies travel as text and nothing
    /// prints them.
    #[test]
    fn gateway_calls_cross_the_wire() {
        let names = [
            "me",
            "me_update",
            "my_devices",
            "my_device_delete",
            "my_password",
            "archived_conversations",
            "conversation_archive",
            "conversation_unarchive",
            "conversation_delete",
            "conversation_create",
            "message_send",
            "message_file",
            "users",
            "user_create",
            "user_update",
            "user_delete",
            "user_password",
            "user_agent_retry",
            "agent_models",
            "roles",
            "role_create",
            "role_update",
            "role_delete",
            "devices",
            "device",
            "device_create",
            "device_update",
            "device_delete",
            "device_rotate_key",
            "device_profiles",
            "device_profile_set",
            "device_profile_delete",
            "device_tool_set",
            "tool_families",
            "tool_family_set",
            "tool_calls",
            "pairings",
            "pairing_open",
            "pairing",
            "pairing_cancel",
            "home",
            "home_update",
            "voice",
            "voice_update",
            "voice_verify",
            "system_restart",
            "speech",
            "orchestrator",
            "orchestrator_reconnect",
            "orchestrator_agents",
            "isolation",
            "isolation_set",
            "plugin",
            "plugin_check",
            "plugin_install",
            "access",
            "conversation_agents",
            "house",
            "house_stream",
            "house_controls",
            "house_action",
            "house_policies",
            "house_policy_set",
            "house_policy_delete",
            "house_activity",
            "device_say",
            "home_terms",
            "home_term_add",
            "home_term_delete",
            "home_rules",
            "home_rule_add",
            "home_rule_delete",
            "sessions",
            "session",
        ];
        assert_eq!(names.len(), GATEWAY_OPS.len());
        for (op, name) in GATEWAY_OPS.iter().zip(names) {
            let req = IpcRequest::GatewayCall {
                op: *op,
                id: None,
                sub: None,
                body: None,
            };
            let json = format!(
                r#"{{"type":"gateway_call","data":{{"op":"{name}","id":null,"sub":null,"body":null}}}}"#
            );
            assert_eq!(encode_request(&req).unwrap().as_slice(), json.as_bytes());
            assert_eq!(decode_request(json.as_bytes()).unwrap(), req);
        }
        let req = IpcRequest::GatewayCall {
            op: GatewayOp::DeviceProfileSet,
            id: Some("d-1".into()),
            sub: Some("p-1".into()),
            body: Some(GatewayText::new(r#"{"new_password":"sentinel"}"#.into())),
        };
        let json = r#"{"type":"gateway_call","data":{"op":"device_profile_set","id":"d-1","sub":"p-1","body":"{\"new_password\":\"sentinel\"}"}}"#;
        let sent = encode_request(&req).unwrap();
        assert_eq!(std::str::from_utf8(&sent).unwrap(), json);
        assert!(sent.capacity() >= sent.len() + 200, "it was reallocated");
        assert_eq!(decode_request(json.as_bytes()).unwrap(), req);
        // Swift leaves a nil id and body out; a route is not an operation.
        assert_eq!(
            decode_request(br#"{"type":"gateway_call","data":{"op":"users"}}"#).unwrap(),
            IpcRequest::GatewayCall {
                op: GatewayOp::Users,
                id: None,
                sub: None,
                body: None
            }
        );
        for bad in ["login", "/home/users", "GET /home"] {
            let json = format!(r#"{{"type":"gateway_call","data":{{"op":"{bad}"}}}}"#);
            assert!(decode_request(json.as_bytes()).is_err(), "{bad}");
        }

        let body = IpcRequest::GatewayBody {
            text: GatewayText::new(r#"{"text":"sentinel"#.into()),
            last: false,
        };
        let json = r#"{"type":"gateway_body","data":{"text":"{\"text\":\"sentinel","last":false}}"#;
        assert_eq!(encode_request(&body).unwrap().as_slice(), json.as_bytes());
        assert_eq!(decode_request(json.as_bytes()).unwrap(), body);
        assert!(!format!("{body:?}").contains("sentinel"));

        let part = IpcResponse::GatewayPart {
            status: 201,
            text: GatewayText::new(r#"{"key":"sentinel"}"#.into()),
            last: true,
        };
        let json = r#"{"type":"gateway_part","data":{"status":201,"text":"{\"key\":\"sentinel\"}","last":true}}"#;
        let sent = encode_response(part.clone()).unwrap();
        assert_eq!(std::str::from_utf8(&sent).unwrap(), json);
        assert_eq!(decode_response(json.as_bytes()).unwrap(), part);
        for shown in [
            format!("{req:?}"),
            format!("{part:?}"),
            format!(
                "{:?}",
                serde_json::from_slice::<WireResponse>(&sent).unwrap()
            ),
        ] {
            assert!(!shown.contains("sentinel"), "{shown}");
        }
        for (f, name) in [
            (GatewayFailure::Offline, "offline"),
            (GatewayFailure::Timeout, "timeout"),
            (GatewayFailure::TooLarge, "too_large"),
            (GatewayFailure::Invalid, "invalid"),
            (GatewayFailure::Busy, "busy"),
            (GatewayFailure::Insecure, "insecure"),
        ] {
            let json = format!(r#"{{"type":"gateway_failed","data":{{"reason":"{name}"}}}}"#);
            let r = IpcResponse::GatewayFailed(f);
            assert_eq!(
                encode_response(r.clone()).unwrap().as_slice(),
                json.as_bytes()
            );
            assert_eq!(decode_response(json.as_bytes()).unwrap(), r);
        }
    }

    /// The reader's buffer grows once for a long frame, as soon as its length is known, so the
    /// rest arrives without reallocating (an unwiped copy of a password).
    #[test]
    fn a_long_frame_makes_room_once() {
        let whole = frame(&vec![b'x'; MAX_FRAME_BYTES]).unwrap();
        let mut buf = Vec::with_capacity(8);
        buf.extend_from_slice(&whole[..8]);
        assert!(take_frame(&mut buf).unwrap().is_none());
        assert_eq!(buf.as_slice(), &whole[..8]);
        let at = buf.as_ptr();
        assert!(buf.capacity() >= whole.len());
        for piece in whole[8..].chunks(1000) {
            assert!(take_frame(&mut buf).unwrap().is_none());
            buf.extend_from_slice(piece);
        }
        assert_eq!(buf.as_ptr(), at);
        assert_eq!(
            take_frame(&mut buf).unwrap().unwrap().len(),
            MAX_FRAME_BYTES
        );
    }

    #[test]
    fn wire_password_is_redacted_and_wiped() {
        let r = IpcRequest::Login(Box::new(LoginForm {
            address: "https://casa".into(),
            username: "sito".into(),
            password: Password::parse("hunter2 \"x\""),
            new_password: Password::parse("hunter2-nueva"),
        }));
        let body = encode_request(&r).unwrap();
        let w: WireRequest = serde_json::from_slice(&body).unwrap();
        assert!(!format!("{w:?}").contains("hunter2"));
        let p = WirePassword("hunter2".into());
        assert_eq!(format!("{p:?}"), "<redacted>");
        // Drop wipes it (observing freed memory would need `unsafe`).
        assert!(std::mem::needs_drop::<WirePassword>());
        // Empty or over-long passwords decode to `None`: the core answers BadCredentialsInput
        // without calling the gateway.
        let long = "a".repeat(fogar_ports::ipc::PASSWORD_MAX_BYTES + 1);
        for bad in ["", long.as_str()] {
            let json = format!(
                r#"{{"type":"login","data":{{"address":"x","username":"u","password":"{bad}"}}}}"#
            );
            assert!(matches!(
                decode_request(json.as_bytes()).unwrap(),
                IpcRequest::Login(l) if l.password.is_none()
            ));
            let json = format!(
                r#"{{"type":"login","data":{{"address":"x","username":"u","password":"p","new_password":"{bad}"}}}}"#
            );
            assert!(matches!(
                decode_request(json.as_bytes()).unwrap(),
                IpcRequest::Login(l) if l.password.is_none()
            ));
        }
    }
}

/// v23: the incremental conversation. The oracle everywhere: what a reader rebuilds is exactly
/// what the encoder last sent, and that is the core's view itself whenever a patch went (a whole
/// view may be cut to fit, byte for byte like `encode_response`).
#[cfg(test)]
mod patch_tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use fogar_ports::ipc::ProgressKind;

    /// Deterministic xorshift: no new dependency, the same sequence everywhere.
    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
        fn below(&mut self, n: usize) -> usize {
            usize::try_from(self.next() % (n as u64)).unwrap()
        }
    }

    /// Tokens that split what a person sees as one character (emoji with joiners, a combining
    /// accent) and that JSON must escape.
    const TOKENS: [&str; 12] = [
        "pal ",
        "ñ",
        "👨",
        "\u{200D}",
        "👩",
        "\u{200D}👧",
        "e",
        "\u{301}",
        "\"q\"\n",
        "\u{1}",
        "`código` ",
        "🇪🇸",
    ];

    fn running(v: &mut ConversationView) -> Option<&mut TurnView> {
        match v.entries.last_mut() {
            Some(ViewEntry::Turn(t)) if t.outcome.is_none() => Some(t),
            _ => None,
        }
    }

    fn new_turn(v: &mut ConversationView, n: usize) {
        let mut m = MessageView::default();
        m.text = format!("pregunta {n} 🙂");
        m.mine = true;
        v.entries.push(ViewEntry::Message(m));
        let mut t = TurnView::default();
        t.turn_id = format!("t-{n}");
        t.by_self = true;
        t.progress = Some(ProgressKind::Thinking);
        v.entries.push(ViewEntry::Turn(t));
    }

    /// A reply's file; without an index it is still on its way.
    fn file(message: &str, index: Option<u32>) -> ReplyFileView {
        ReplyFileView {
            message_id: Some(message.into()),
            index,
            name: "informe \"final\".pdf".into(),
            mime: "application/pdf".into(),
            size: 193,
            error: index.is_none().then(|| "attachment_pending".into()),
            ..ReplyFileView::default()
        }
    }

    /// One change of the kind the core makes; `huge` allows the ones that force a cut.
    fn mutate(v: &mut ConversationView, r: &mut Rng, n: usize, huge: bool) {
        match r.below(100) {
            0..=44 => match running(v) {
                Some(t) => {
                    t.progress = None;
                    t.reply.push_str(TOKENS[r.below(TOKENS.len())]);
                }
                None => new_turn(v, n),
            },
            45..=51 => new_turn(v, n),
            52..=57 => {
                if let Some(t) = running(v) {
                    let mut s = StepView::default();
                    s.step = u32::try_from(t.steps.len() + 1).unwrap();
                    s.name = Some("exec".into());
                    s.detail = Some("ls -la ñ".into());
                    s.at = u32::try_from(t.reply.encode_utf16().count()).unwrap();
                    t.steps.push(s);
                    t.progress = Some(ProgressKind::Tool);
                    t.tool = Some("exec".into());
                }
            }
            58..=61 => {
                if let Some(s) = running(v).and_then(|t| t.steps.last_mut()) {
                    s.state = StepState::Done;
                    s.ms = Some(120);
                    s.io = true;
                }
            }
            62..=66 => {
                if let Some(t) = running(v) {
                    t.outcome = Some(if r.below(2) == 0 {
                        TurnOutcome::Done
                    } else {
                        TurnOutcome::Cancelled
                    });
                    t.progress = None;
                    t.files = vec![file("a-1", None)];
                    t.files_left_out = 1;
                }
            }
            67..=72 => {
                // The core's bounds: the oldest go first.
                if v.entries.len() > 4 {
                    v.entries.remove(0);
                }
            }
            73..=78 => {
                v.live = TOKENS[r.below(TOKENS.len())].repeat(r.below(4));
                v.activity = if v.live.is_empty() {
                    UserActivity::Idle
                } else {
                    UserActivity::Recording
                };
            }
            79..=80 => v.notice = (r.below(2) == 0).then_some(Notice::SilenceCut),
            81..=82 => {
                // Another conversation opened mid-turn.
                v.id = Some(format!("c-{}", r.below(3)));
                v.entries.truncate(r.below(3));
            }
            83 => {
                // Its history read again: the file on its way came.
                v.state = ListState::Loading;
                for e in &mut v.entries {
                    if let ViewEntry::Turn(t) = e
                        && let Some(f) = t.files.first_mut()
                    {
                        *f = file("a-1", Some(0));
                    }
                }
            }
            84..=85 => v.state = ListState::Ready,
            86 => {
                // Signed out or another account: the core empties the view.
                *v = ConversationView::default();
            }
            87..=89 => {
                // A text shed in place (not a prefix of what was there).
                if let Some(ViewEntry::Turn(t)) = v.entries.first_mut() {
                    let cut = t.reply.chars().count() / 2;
                    t.reply = t.reply.chars().take(cut).collect();
                }
            }
            90 if huge => {
                // Escapes make it larger than a frame: the whole view is cut to fit.
                let mut m = MessageView::default();
                m.text = "\u{1}".repeat(12_000);
                v.entries.push(ViewEntry::Message(m));
            }
            92..=93 => {
                if let Some(t) = running(v) {
                    // A reply that is not a continuation (replaced): never appended.
                    t.reply = format!("otra {n}");
                }
            }
            _ => v.has_older = !v.has_older,
        }
        // The core's turn bound.
        while v.entries.len() > 2 * fogar_ports::ipc::CONVERSATION_MAX_TURNS {
            v.entries.remove(0);
        }
    }

    struct Reader {
        enc: ResponseEncoder,
        dec: ResponseDecoder,
        bytes: usize,
        patches: usize,
        wholes: usize,
    }

    impl Reader {
        fn new() -> Self {
            Self {
                enc: ResponseEncoder::default(),
                dec: ResponseDecoder::default(),
                bytes: 0,
                patches: 0,
                wholes: 0,
            }
        }

        fn resubscribe(&mut self) {
            let body = self
                .enc
                .encode(IpcResponse::ConversationSubscribed)
                .unwrap();
            assert!(matches!(
                self.dec.decode(&body).unwrap(),
                IpcResponse::ConversationSubscribed
            ));
        }

        /// Sends `v` and checks the reader's rebuild.
        fn push(&mut self, v: &ConversationView) {
            let body = self
                .enc
                .encode(IpcResponse::Conversation(v.clone()))
                .unwrap();
            assert!(body.len() <= MAX_FRAME_BYTES);
            self.bytes += body.len();
            let is_patch = matches!(
                serde_json::from_slice::<WireResponse>(&body).unwrap(),
                WireResponse::ConversationPatch(_)
            );
            let IpcResponse::Conversation(_) = self.dec.decode(&body).unwrap() else {
                panic!("not a conversation")
            };
            let sent = self.enc.sent.as_ref().unwrap();
            assert_eq!(
                self.dec.view.as_ref(),
                Some(sent),
                "the rebuild is what was sent"
            );
            // What a whole view would show at this moment, cut included (as v20 sent it).
            let expected = encode_response(IpcResponse::Conversation(v.clone())).unwrap();
            let WireResponse::Conversation(w) = serde_json::from_slice(&expected).unwrap() else {
                panic!("not a conversation")
            };
            assert_eq!(*sent, w, "the rebuild is the whole view");
            if is_patch {
                self.patches += 1;
            } else {
                self.wholes += 1;
                assert_eq!(body, expected);
            }
        }
    }

    /// C1/C2: random sequences of the core's changes, read by a reader that gets every view and
    /// by a slow one that only gets some (a watch skips versions), with re-subscriptions.
    #[test]
    fn patches_rebuild_every_view_for_fast_and_slow_readers() {
        for seed in 1..=8u64 {
            let mut r = Rng(0x9E37_79B9_7F4A_7C15 ^ seed);
            let mut v = ConversationView::default();
            v.id = Some("c-0".into());
            v.state = ListState::Ready;
            let (mut fast, mut slow) = (Reader::new(), Reader::new());
            for n in 0..1000 {
                mutate(&mut v, &mut r, n, seed <= 2);
                fast.push(&v);
                if r.below(5) == 0 {
                    slow.push(&v);
                }
                if r.below(200) == 0 {
                    fast.resubscribe();
                }
            }
            assert!(
                fast.patches > 5 * fast.wholes,
                "seed {seed}: mostly patches ({} patches, {} whole)",
                fast.patches,
                fast.wholes
            );
            assert!(slow.patches > 0, "seed {seed}");
        }
    }

    /// F1: a view that grows past a frame through patches reaches the reader cut, exactly as a
    /// whole view would show it, at every step on the way in and on the way out.
    #[test]
    fn a_view_crossing_the_frame_limit_is_cut_like_a_whole_one() {
        let mut v = ConversationView::default();
        v.id = Some("c-1".into());
        v.state = ListState::Ready;
        let mut n = 0;
        let mut reader = Reader::new();
        // Up to just under a frame, uncut.
        while encode_response(IpcResponse::Conversation(v.clone()))
            .unwrap()
            .len()
            < MAX_FRAME_BYTES - 3_000
        {
            new_turn(&mut v, n);
            if let Some(t) = running(&mut v) {
                t.progress = None;
                t.reply = "Código con \"comillas\" y\nlíneas. ".repeat(40);
                t.outcome = Some(TurnOutcome::Done);
            }
            n += 1;
        }
        new_turn(&mut v, n);
        reader.push(&v);
        let mut crossed = false;
        for i in 0..600 {
            if let Some(t) = running(&mut v) {
                t.progress = None;
                t.reply.push_str(TOKENS[i % TOKENS.len()]);
            }
            reader.push(&v);
            crossed |= reader.enc.cut;
        }
        assert!(crossed, "the stream went past a frame");
        assert!(reader.patches > 500, "{} patches", reader.patches);
        // Back under a frame: the oldest go, and the reader leaves the cut view.
        while reader.enc.cut {
            v.entries.remove(0);
            reader.push(&v);
        }
        if let Some(t) = running(&mut v) {
            t.reply.push_str("fin");
        }
        reader.push(&v);
        assert!(!reader.enc.cut);
    }

    fn long_open_conversation() -> ConversationView {
        let mut v = ConversationView::default();
        v.id = Some("c-1".into());
        v.state = ListState::Ready;
        for i in 0..20 {
            new_turn(&mut v, i);
            if let Some(t) = running(&mut v) {
                t.progress = None;
                t.reply = "Una respuesta larga con `código`, \"comillas\" y\nlíneas. ".repeat(30);
                t.outcome = Some(TurnOutcome::Done);
            }
        }
        new_turn(&mut v, 99);
        v
    }

    /// A streamed token costs a few bytes, not the whole view.
    #[test]
    fn a_token_is_sent_as_its_text() {
        let mut v = long_open_conversation();
        let mut enc = ResponseEncoder::default();
        let whole = enc.encode(IpcResponse::Conversation(v.clone())).unwrap();
        assert!(whole.len() > 40_000);
        running(&mut v).unwrap().progress = None;
        enc.encode(IpcResponse::Conversation(v.clone())).unwrap();
        running(&mut v).unwrap().reply.push_str("Vale, ");
        let body = enc.encode(IpcResponse::Conversation(v)).unwrap();
        assert!(body.len() < 200, "{} B", body.len());
        let WireResponse::ConversationPatch(p) = serde_json::from_slice(&body).unwrap() else {
            panic!("not a patch")
        };
        assert_eq!(
            (
                p.seq,
                p.drop,
                p.keep,
                p.append.as_deref(),
                p.tail.len(),
                p.head.is_none()
            ),
            (2, 0, 42, Some("Vale, "), 0, true)
        );
    }

    /// Whole again: after `conversation_subscribed`, for another conversation, when its history
    /// is read again, with nothing in common.
    #[test]
    fn the_view_goes_whole_when_in_doubt() {
        let whole = |body: &[u8]| {
            matches!(
                serde_json::from_slice::<WireResponse>(body).unwrap(),
                WireResponse::Conversation(_)
            )
        };
        let mut v = long_open_conversation();
        let mut enc = ResponseEncoder::default();
        assert!(whole(
            &enc.encode(IpcResponse::Conversation(v.clone())).unwrap()
        ));
        running(&mut v).unwrap().reply.push('a');
        assert!(!whole(
            &enc.encode(IpcResponse::Conversation(v.clone())).unwrap()
        ));
        enc.encode(IpcResponse::ConversationSubscribed).unwrap();
        assert!(whole(
            &enc.encode(IpcResponse::Conversation(v.clone())).unwrap()
        ));
        v.state = ListState::Loading;
        assert!(whole(
            &enc.encode(IpcResponse::Conversation(v.clone())).unwrap()
        ));
        v.state = ListState::Ready;
        assert!(whole(
            &enc.encode(IpcResponse::Conversation(v.clone())).unwrap()
        ));
        v.id = Some("c-2".into());
        assert!(whole(
            &enc.encode(IpcResponse::Conversation(v.clone())).unwrap()
        ));
        let mut other = ConversationView::default();
        other.id = v.id.clone();
        other.state = ListState::Ready;
        new_turn(&mut other, 77);
        assert!(whole(
            &enc.encode(IpcResponse::Conversation(other)).unwrap()
        ));
    }

    fn base() -> (WireConversation, WireConversationPatch) {
        base_of(long_open_conversation())
    }

    fn base_of(mut v: ConversationView) -> (WireConversation, WireConversationPatch) {
        running(&mut v).unwrap().progress = None;
        let mid = conversation_to_wire(v.clone());
        running(&mut v).unwrap().reply.push_str("ok");
        let p = conversation_patch(&mid, &conversation_to_wire(v), 2).unwrap();
        (mid, p)
    }

    /// C3: a patch that does not fit exactly is refused whole, and the view is left as it was.
    #[test]
    fn a_patch_that_does_not_fit_is_refused_and_changes_nothing() {
        let (view, good) = base();
        let mut ok = view.clone();
        apply_conversation_patch(&mut ok, 1, good.clone()).unwrap();
        type Spoil = Box<dyn Fn(&mut WireConversationPatch)>;
        let bad: [(u32, Spoil); 7] = [
            (0, Box::new(|_| {})),                // a gap: frame 1 was missed
            (1, Box::new(|p| p.count += 1)),      // count does not match
            (1, Box::new(|p| p.keep += 1)),       // past the end
            (1, Box::new(|p| p.drop = u32::MAX)), // overflow
            (1, Box::new(|p| p.keep -= 1)),       // append lands on the message
            (1, Box::new(|p| p.keep = 0)),        // append with nothing kept
            (1, Box::new(|p| p.head = Some(view_with_entries()))), // a head with entries
        ];
        for (i, (seq, spoil)) in bad.iter().enumerate() {
            let mut p = good.clone();
            spoil(&mut p);
            if i != 1 {
                // Each case fails its own check, not the count one.
                p.count = p.keep.wrapping_add(u32::try_from(p.tail.len()).unwrap());
            }
            let mut v = view.clone();
            assert!(
                apply_conversation_patch(&mut v, *seq, p).is_err(),
                "case {i}"
            );
            assert_eq!(v, view, "case {i}: untouched");
        }
    }

    fn view_with_entries() -> WireConversation {
        conversation_to_wire(long_open_conversation())
    }

    /// A reader that missed a frame never shows a patched view: it needs a whole one.
    #[test]
    fn a_reader_that_missed_a_frame_needs_a_whole_view() {
        let mut v = long_open_conversation();
        let mut enc = ResponseEncoder::default();
        let mut dec = ResponseDecoder::default();
        dec.decode(&enc.encode(IpcResponse::Conversation(v.clone())).unwrap())
            .unwrap();
        running(&mut v).unwrap().reply.push('a');
        let _lost = enc.encode(IpcResponse::Conversation(v.clone())).unwrap();
        running(&mut v).unwrap().reply.push('b');
        let next = enc.encode(IpcResponse::Conversation(v.clone())).unwrap();
        assert!(dec.decode(&next).is_err());
        running(&mut v).unwrap().reply.push('c');
        assert!(
            dec.decode(&enc.encode(IpcResponse::Conversation(v.clone())).unwrap())
                .is_err()
        );
        enc.encode(IpcResponse::ConversationSubscribed).unwrap();
        let IpcResponse::Conversation(back) = dec
            .decode(&enc.encode(IpcResponse::Conversation(v.clone())).unwrap())
            .unwrap()
        else {
            panic!("not a conversation")
        };
        assert_eq!(back, conversation_from_wire(conversation_to_wire(v)));
    }

    /// The vectors the Swift app replays (apps/macos/Tests/FogarWireTests/conversation-patches.json):
    /// short texts, every kind of change, re-subscriptions, and patches it must refuse. Regenerate
    /// with `FOGAR_WRITE_PATCH_VECTORS=1 cargo test -p fogar-host patch_vectors`.
    #[test]
    fn patch_vectors_are_current() {
        let mut r = Rng(0x5EED);
        let mut v = ConversationView::default();
        v.id = Some("c-0".into());
        v.state = ListState::Ready;
        let mut enc = ResponseEncoder::default();
        let mut frames = Vec::new();
        for n in 0..120 {
            if n % 41 == 40 {
                let body = enc.encode(IpcResponse::ConversationSubscribed).unwrap();
                frames.push(serde_json::json!({
                    "frame": serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
                    "view": serde_json::Value::Null,
                }));
            }
            mutate(&mut v, &mut r, n, false);
            // Small views keep the file small; the random test covers long ones.
            while v.entries.len() > 8 {
                v.entries.remove(0);
            }
            let body = enc.encode(IpcResponse::Conversation(v.clone())).unwrap();
            frames.push(serde_json::json!({
                "frame": serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
                "view": serde_json::to_value(enc.sent.as_ref().unwrap()).unwrap(),
            }));
        }
        let mut small = ConversationView::default();
        small.id = Some("c-9".into());
        small.state = ListState::Ready;
        new_turn(&mut small, 1);
        let (view, good) = base_of(small);
        let mut refused = Vec::new();
        for (seq, change) in [
            (0u32, "gap"),
            (1, "count"),
            (1, "keep_past_end"),
            (1, "append_on_message"),
            (1, "overflow"),
            (1, "keep_zero"),
            (1, "head_with_entries"),
        ] {
            let mut p = good.clone();
            match change {
                "count" => p.count += 1,
                "keep_past_end" => p.keep += 1,
                "append_on_message" => p.keep -= 1,
                "overflow" => p.drop = u32::MAX,
                "keep_zero" => p.keep = 0,
                "head_with_entries" => p.head = Some(view.clone()),
                _ => {}
            }
            if change != "count" {
                // Each case fails its own check, not the count one.
                p.count = p.keep + u32::try_from(p.tail.len()).unwrap();
            }
            assert!(apply_conversation_patch(&mut view.clone(), seq, p.clone()).is_err());
            refused.push(serde_json::json!({
                "case": change,
                "view": serde_json::to_value(&view).unwrap(),
                "seq": seq,
                "frame": serde_json::to_value(WireResponse::ConversationPatch(p)).unwrap(),
            }));
        }
        // One case per line: readable diffs, no pretty-printing bulk.
        let lines = |v: &[serde_json::Value]| {
            v.iter()
                .map(|x| serde_json::to_string(x).unwrap())
                .collect::<Vec<_>>()
                .join(",\n")
        };
        let text = format!(
            "{{\"frames\": [\n{}\n],\n\"refused\": [\n{}\n]}}\n",
            lines(&frames),
            lines(&refused)
        );
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../apps/macos/Tests/FogarWireTests/conversation-patches.json");
        if std::env::var_os("FOGAR_WRITE_PATCH_VECTORS").is_some() {
            std::fs::write(&path, &text).unwrap();
        }
        assert!(
            std::fs::read_to_string(&path).is_ok_and(|t| t == text),
            "stale: FOGAR_WRITE_PATCH_VECTORS=1 cargo test -p fogar-host patch_vectors"
        );
    }
}
