//! [`EventsHub`]: a stateful fake chat gateway for one device (5.0 client-protocol §5, §14 and
//! §16 at `SPEC_GATEWAY_COMMIT`). It answers `GET /events` (SSE), the conversation reads and the
//! chat writes, behind the same [`HttpRoutes`] as every other fake, so `FakeGatewayHttp`
//! (paused time) and `MockHttpServer` (real socket) serve the same behaviour.
//!
//! Followed literally from `events_routes.py` / `services/events.py` / `conversation_routes.py`:
//! `retry: 1000`; `ready` first (with the current id on a fresh stream, WITHOUT an id when the
//! stream resumes); a numbered ring of the last [`RING_MAX`] events; replay after
//! `Last-Event-ID`, or `resync` (with the current id, after `ready`) when the id is out of the
//! ring or not a number; `: ping` after `ping_every` without events; the stream ends at
//! `stream_for`; a subscriber whose queue overflows is cut (it resumes from the ring); `audio`
//! events carry no id and reach only `?audio=1` streams; ids only go up.
//!
//! Also literal: a quiet stream ends with one more `: ping` (the gateway's wait times out at the
//! deadline); a device with no stream for 120 s (`RESUME_S`) loses its buffer; `revoke` cuts the
//! open streams (`close_device`); the `message` is published before the 202 returns, and a
//! pending message is announced `delivered` when its run opens (`channel.py`).
//!
//! PR 4b, literal too (`channel.py`, `conversation_routes.py`, `auth_routes.py`,
//! `agent_policy.py`): a message is `pending` when a turn is open or a run waits ahead of it;
//! `interrupt` («enviar ahora») ends the open turn `interrupted` BEFORE the message is sent (or,
//! with no turn open, withdraws the head run that has not started: `cancel_head`), leaving the
//! queue as it is; `DELETE …/messages/{id}` withdraws any device's pending message; the agents
//! a device may use (`set_agents` roster and default, `set_allowed_agents`) with
//! `resolve_agent`'s two 422s; `GET`/`PATCH /auth/me` with the person's `notify_client_id`
//! (only this device is a valid choice: `422 invalid_notify_device`); a push's `audio` reaches
//! only the `?audio=1` streams of the notification device.
//! S4 PR 6, literal (5.1.1 `conversation_routes.py::message_speech`): `POST …/messages/{id}/speech`
//! needs `conversations:write`; the reply is looked up first (404 `message_not_found` unless it
//! is an assistant message of the history), then the TTS (503 `tts_unavailable` when
//! `HubConfig::tts` is off); 200 streams PCM16 LE mono 24 kHz, ending cleanly when done or when
//! the TTS drops mid-way (`speech_cut_after`). Here the voice is a tone of `speech_ms`, sent in
//! 100 ms pieces at playback pace, each piece an ODD number of bytes but the last (a sample
//! split across chunks, as a real socket may split it); `speech_stall_after` keeps the stream
//! open and silent (a stuck TTS whose 30 s cap has not fired).
//! G1/G2 (`feature/vocabulary`): `POST …/messages` takes the optional `dictation_id` (recorded in
//! order, `posted_dictation_ids`), `POST /conversations` does not (`extra="forbid"`: 422), `learn`
//! publishes `vocabulary_learned` and plants the rows, `/me/vocabulary*` is `vocab.rs`.
//! 5.1 (3f88571, `CancelTurn`, `MessageCreate`): `cancel {"turn_id"}` stops only that turn
//! (not the open one: `{"cancelled": false}`, and no `cancel_head`); a `POST …/messages` without
//! text nor files is `422 empty_message` (`""` in a create's `message` is still FastAPI's list).
//! Files in a reply (§5 and §16, `reply_attachments`): `HubConfig::reply_files` are what the agent
//! leaves in each turn, one list per message (the last one goes with the text, the others in
//! messages of their own before it). The turn's messages are in the history when its text ends;
//! its `turn_end` waits up to [`REPLY_FILE_WAIT`] for a late file, then says `attachment_pending`
//! (without `index`), as the history does until [`REPLY_FILE_LOST`]: from then on
//! `attachment_not_delivered`. A turn that was stopped names only what it had left.
//! Approvals (§20 at v5.17.0, literal from `api/approval_routes.py` / `services/approvals.py`):
//! a test adds one (`request_approval`, as OpenClaw would) and it is published as
//! `approval_requested`; at most [`APPROVALS_MAX`] pending and 8 per conversation (a further one
//! stays in OpenClaw: not created). `GET /approvals` and `GET /conversations/{id}/approvals`
//! (`conversations:read`) list the pending ones oldest first. `POST /approvals/{id}`
//! (`conversations:write`) checks, in this order: the strict body (422 `invalid_params` with
//! `field` and `error`), the id (404 `approval_not_found`; 409 `already_resolved` for one of the
//! last 256 closed), the risk (a `high` one needs `set_admin`: else 403 `missing_scope`), then a
//! scripted failure (`fail_answers`: 503 `audit_unavailable` only for a high one,
//! `orchestrator_unavailable` for any, which stays pending); then 200 `{"id", "decision"}` and
//! `approval_resolved` with `by` the person's display name. `close_approval` closes one as
//! OpenClaw or the expiry would (`by: "OpenClaw"` for an approval there, else `null`).
//! NOT modelled: several devices (one device id, `other_device_send` is a second sender),
//! private conversations and the home's notification device (`PATCH /home`: every conversation
//! uses the person's), `push_enabled`, tool calls and `turn_progress`, `speak`,
//! steering (`absorbed`), the 502/503 send errors, the title cache, OpenClaw without a roster.
//!
//! Keep an `EventsHub` handle alive while the routes are in use: the routes hold the hub weakly,
//! so once the last handle drops they answer 404 and the turn drivers stop.
//!
//! Everything is bounded: [`QUEUE_MAX`] events per stream, [`RING_MAX`] in the ring, 1000 history
//! messages per conversation. No task of its own except the per-conversation turn driver, which
//! lives in an owned `JoinSet` (aborted when the last hub handle drops).
//!
//! Anything the documents do not say is marked GUESSED below.

use super::automations::{self, Automations, Planted};
use super::http::{HookReply, HttpRoutes, RouteHook, SeenRequest, StreamStep};
use super::vocab::{Call, Kind, Vocab};
use serde_json::{Value, json};
use std::{
    collections::VecDeque,
    sync::{
        Arc, Mutex, Weak,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::{
    sync::mpsc,
    task::JoinSet,
    time::{Instant, sleep, sleep_until},
};
use tokio_util::sync::CancellationToken;

/// Events a device keeps for resuming (`BUFFER_MAX`).
pub const RING_MAX: usize = 2000;
/// Pending events of one stream before its reader is cut (`QUEUE_MAX`).
pub const QUEUE_MAX: usize = 1000;
/// How long a device keeps its buffer after its last stream went (`RESUME_S`).
const RESUME: Duration = Duration::from_secs(120);
/// History kept per conversation (`chat.history` window).
const HISTORY_MAX: usize = 1000;
/// Pending approvals in the gateway (`MAX_PENDING`).
pub const APPROVALS_MAX: usize = 64;
/// Pending approvals per conversation (`MAX_PER_CONVERSATION`).
const APPROVALS_PER_CONVERSATION: usize = 8;
/// Closed approval ids remembered to answer 409 instead of 404 (`_RECENT`).
const APPROVALS_RECENT: usize = 256;

/// How long a `turn_end` waits for a file of its reply.
pub const REPLY_FILE_WAIT: Duration = Duration::from_secs(2);
/// From the reply to the moment a file that has not come is given up.
pub const REPLY_FILE_LOST: Duration = Duration::from_secs(10);

/// A file the agent leaves in a reply (`HubConfig::reply_files`).
#[derive(Debug, Clone, Default)]
pub struct ReplyFile {
    pub name: String,
    pub mime: String,
    pub data: Vec<u8>,
    /// OpenClaw has it this long after the reply (past [`REPLY_FILE_LOST`]: never).
    pub late: Duration,
    /// It cannot be had: the contract's code.
    pub error: Option<&'static str>,
}

impl ReplyFile {
    /// A PDF that is there at once.
    pub fn pdf(name: &str, data: &[u8]) -> Self {
        Self {
            name: name.into(),
            mime: "application/pdf".into(),
            data: data.into(),
            ..Self::default()
        }
    }

    pub fn late(self, late: Duration) -> Self {
        Self { late, ..self }
    }
}

/// Which scope a test takes away from the token.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Scope {
    /// `conversations:read`: `/events` and the reads.
    Read,
    /// `conversations:write`: sending, withdrawing, cancelling, creating.
    Write,
}

/// Hub knobs.
#[derive(Debug, Clone)]
pub struct HubConfig {
    /// No event for this long: `: ping` (gateway `KEEPALIVE_S`, 15 s).
    pub ping_every: Duration,
    /// A stream ends this long after it opened (`STREAM_MAX_S`, 25 s).
    pub stream_for: Duration,
    /// The scripted reply: one `token` per entry, `token_gap` before each.
    pub reply: Vec<String>,
    pub token_gap: Duration,
    /// The files of every reply, by message (see the module's text).
    pub reply_files: Vec<Vec<ReplyFile>>,
    /// `false`: a gateway without `reply_attachments`: a reply's files are nowhere.
    pub reply_attachments: bool,
    /// A pending file of a `turn_end` does not say its message.
    pub pending_without_message: bool,
    /// From a message queued (or the turn before ending) to its `turn_start`: the window in
    /// which "stop" withdraws the message instead of stopping a turn. GUESSED: the gateway's
    /// real delay is OpenClaw's; non-zero so the window exists.
    pub first_token_after: Duration,
    /// This device (`self` in `from`/`by` is relative to it).
    pub device_id: String,
    pub device_name: String,
    /// GUESSED misbehaviour switch: deliver `audio` events to streams that did not ask
    /// (`?audio=1`), to test that a client drops them.
    pub audio_to_all: bool,
    /// `/speech`: the TTS is on (`false`: 503 `tts_unavailable`).
    pub tts: bool,
    /// `/speech`: how long the voice of a reply lasts (a tone).
    pub speech_ms: u64,
    /// `/speech`: the TTS drops after this many 100 ms pieces (the body just ends).
    pub speech_cut_after: Option<usize>,
    /// `/speech`: after this many pieces the stream stays open and silent until the client goes.
    pub speech_stall_after: Option<usize>,
    /// Gateway 5.1.2: a `done` `turn_end` names its reply's history id (`message_id`). `false`:
    /// omitted, as when the reply reaches the history after the run's final.
    pub turn_end_message_id: bool,
    /// G1/G2: this gateway has `/me/vocabulary*` (`false`: 404 on every one, as before G1).
    pub vocabulary: bool,
    /// `GET /conversations/{id}?messages=N` brings the history too (`false`: the parameter is
    /// ignored, as before it).
    pub open_with_messages: bool,
    /// The device is a person's (`false`: a household device, 403 `person_required`).
    pub person: bool,
    /// `429 too_many_writes` once this many vocabulary writes were made (`None`: never).
    pub vocabulary_write_limit: Option<usize>,
    /// The conversation groups (5.18, §14); `false`: a gateway before them (404).
    pub groups: bool,
    /// `conversation_groups` on `/events` after each change (5.19); `false`: a 5.18 gateway.
    pub group_events: bool,
    /// Timers, reminders and notices; `false`: a gateway without them (404).
    pub automations: bool,
    /// Without them, a `GET` answers `200` with the panel's page: an older gateway that has one.
    pub panel_page: bool,
    /// Notices ring on this device (else on another, or nowhere).
    pub ring_here: bool,
}

/// `/speech` audio: 24 kHz mono PCM16 LE.
const SPEECH_RATE_HZ: usize = 24_000;
/// One `/speech` piece: 100 ms.
const SPEECH_PIECE: Duration = Duration::from_millis(100);

/// The voice of a reply in the mock: a 440 Hz tone of `ms`, as `(piece bytes, pause)` steps.
/// Every piece but the last has one byte more than its share, so samples straddle chunks.
fn speech_script(ms: u64, cut: Option<usize>, stall: Option<usize>) -> Vec<StreamStep> {
    let samples = SPEECH_RATE_HZ * usize::try_from(ms).unwrap_or(0) / 1000;
    let mut pcm = Vec::with_capacity(samples * 2);
    for i in 0..samples {
        let t = i as f32 / SPEECH_RATE_HZ as f32;
        let v = (t * 440.0 * std::f32::consts::TAU).sin() * 8000.0;
        pcm.extend_from_slice(&(v as i16).to_le_bytes());
    }
    let share = SPEECH_RATE_HZ / 10 * 2;
    let mut steps = Vec::new();
    let mut at = 0;
    let mut n = 0;
    while at < pcm.len() {
        if cut == Some(n) {
            return steps;
        }
        if stall == Some(n) {
            steps.push(StreamStep::HoldOpen);
            return steps;
        }
        let end = (at + share + 1).min(pcm.len());
        steps.push(StreamStep::Bytes(pcm[at..end].to_vec()));
        steps.push(StreamStep::Wait(SPEECH_PIECE));
        at = end;
        n += 1;
    }
    if stall.is_some_and(|s| s >= n) {
        steps.push(StreamStep::HoldOpen);
    }
    steps
}

impl HubConfig {
    /// `…/speech` of a reply or a notice.
    fn speech(&self) -> HookReply {
        if !self.tts {
            return detail(503, "tts_unavailable");
        }
        HookReply::Script {
            status: 200,
            steps: speech_script(
                self.speech_ms,
                self.speech_cut_after,
                self.speech_stall_after,
            ),
        }
    }
}

impl Default for HubConfig {
    fn default() -> Self {
        Self {
            ping_every: Duration::from_secs(15),
            stream_for: Duration::from_secs(25),
            reply: vec!["Hola".into(), " mundo".into()],
            token_gap: Duration::ZERO,
            reply_files: Vec::new(),
            reply_attachments: true,
            pending_without_message: false,
            first_token_after: Duration::from_millis(200),
            device_id: "dev-mac".into(),
            device_name: "Mac".into(),
            audio_to_all: false,
            tts: true,
            speech_ms: 1000,
            speech_cut_after: None,
            speech_stall_after: None,
            turn_end_message_id: true,
            vocabulary: true,
            open_with_messages: false,
            person: true,
            vocabulary_write_limit: None,
            groups: true,
            group_events: true,
            automations: true,
            panel_page: false,
            ring_here: true,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MsgState {
    Pending,
    Delivered,
    Withdrawn,
}

impl MsgState {
    fn as_str(self) -> &'static str {
        match self {
            MsgState::Pending => "pending",
            MsgState::Delivered => "delivered",
            MsgState::Withdrawn => "withdrawn",
        }
    }
}

#[derive(Debug, Clone)]
struct Msg {
    /// The run id (the `message` event's `id`, the `message_id` of the 202).
    id: String,
    text: String,
    device_id: String,
    device_name: String,
    state: MsgState,
    files: Vec<File>,
}

/// An attachment (5.42): its `attachments` item without the `index`, and its bytes.
#[derive(Debug, Clone)]
struct File {
    name: String,
    mime: String,
    data: Vec<u8>,
}

fn files_json(files: &[File]) -> Value {
    let one = |(i, f): (usize, &File)| json!({"index": i, "name": f.name, "mime": f.mime, "size": f.data.len()});
    files.iter().enumerate().map(one).collect()
}

/// The code a reply's file has `since` its message was there, if it cannot be had.
fn reply_file_error(f: &ReplyFile, since: Duration) -> Option<&'static str> {
    f.error.or_else(|| match since {
        s if s >= f.late && f.late < REPLY_FILE_LOST => None,
        s if s < REPLY_FILE_LOST => Some("attachment_pending"),
        _ => Some("attachment_not_delivered"),
    })
}

fn reply_files_json(m: &HistMsg) -> Vec<Value> {
    let one = |(i, f): (usize, &ReplyFile)| match reply_file_error(f, m.since.elapsed()) {
        None => json!({"index": i, "name": f.name, "mime": f.mime, "size": f.data.len()}),
        Some(e) => json!({
            "index": (e != "attachment_pending").then_some(i), "name": f.name,
            "mime": "application/octet-stream", "size": 0, "error": e,
        }),
    };
    m.reply_files.iter().enumerate().map(one).collect()
}

/// The answer of the bytes' route for a reply's file.
fn reply_file(m: &HistMsg, i: usize) -> HookReply {
    let Some(f) = m.reply_files.get(i) else {
        return detail(404, "attachment_not_found");
    };
    match reply_file_error(f, m.since.elapsed()) {
        None => HookReply::Plain {
            status: 200,
            body: f.data.clone(),
        },
        Some(e) => {
            let status = match e {
                "attachment_pending" => 409,
                "attachment_deleted" | "attachment_expired" => 410,
                "attachment_too_large" => 413,
                "attachment_not_allowed" => 422,
                "attachment_not_found" | "attachment_not_delivered" => 404,
                "orchestrator_error" => 502,
                _ => 503,
            };
            detail(status, e)
        }
    }
}

/// `MessageCreate.attachments`: base64 without line breaks or prefix, or the 422.
fn read_files(v: Option<&Value>) -> Result<Vec<File>, Box<HookReply>> {
    let bad = |i| {
        let code = json!({"detail": {"code": "invalid_attachment", "index": i}});
        Box::new(ok(422, &code))
    };
    let list = match v {
        None | Some(Value::Null) => return Ok(Vec::new()),
        Some(v) => v
            .as_array()
            .ok_or_else(|| Box::new(invalid("attachments")))?,
    };
    list.iter()
        .enumerate()
        .map(|(i, f)| {
            Ok(File {
                name: f["name"].as_str().ok_or_else(|| bad(i))?.to_owned(),
                mime: f["mime"].as_str().ok_or_else(|| bad(i))?.to_owned(),
                data: f["data"]
                    .as_str()
                    .and_then(unbase64)
                    .ok_or_else(|| bad(i))?,
            })
        })
        .collect()
}

/// Standard base64 with padding. `None`: not that.
pub(crate) fn unbase64(s: &str) -> Option<Vec<u8>> {
    let b = s.as_bytes();
    if !b.len().is_multiple_of(4) {
        return None;
    }
    let body = s.trim_end_matches('=');
    if b.len() - body.len() > 2 {
        return None;
    }
    let mut out = Vec::with_capacity(b.len() / 4 * 3);
    let (mut acc, mut bits) = (0u32, 0);
    for c in body.bytes() {
        let six = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        acc = acc << 6 | u32::from(six);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
            acc &= (1 << bits) - 1;
        }
    }
    Some(out)
}

#[derive(Debug)]
struct Turn {
    id: String,
    origin: &'static str,
    by: Option<(String, String)>,
    text: String,
    cancel: CancellationToken,
    /// Set before `cancel` fires: `cancelled`.
    reason: Option<&'static str>,
    /// The history ids of the messages it left, and the one with its text.
    left: Vec<String>,
    said: Option<String>,
}

#[derive(Debug)]
struct HistMsg {
    /// `None`: OpenClaw gave the message no id (the field is optional).
    id: Option<String>,
    role: &'static str,
    text: String,
    files: Vec<File>,
    /// The run id it was sent with: its files are asked for by either.
    run: Option<String>,
    /// The files of a reply, and since when it is there.
    reply_files: Vec<ReplyFile>,
    since: Instant,
}

#[derive(Debug)]
struct Conv {
    id: String,
    agent: String,
    /// `None`: OpenClaw has no title yet (a new conversation).
    title: Option<String>,
    /// Its OpenClaw `category` (5.18).
    group: Option<String>,
    /// Out of the list (5.39).
    archived: bool,
    /// Being deleted (5.41).
    deleting: bool,
    /// Ordering of the list: the last to talk goes first.
    talked_seq: u64,
    turn_count: u32,
    history: VecDeque<HistMsg>,
    queue: VecDeque<Msg>,
    turn: Option<Turn>,
    /// A driver task owns the queue (a turn runs or is about to).
    driver: bool,
}

#[derive(Debug)]
struct Sub {
    id: u64,
    tx: mpsc::Sender<String>,
    audio: bool,
    silent: Arc<AtomicBool>,
}

/// A pending approval (`services/approvals.py::Approval`, what `requested()` shows).
#[derive(Debug, Clone)]
struct Approval {
    id: String,
    conversation: String,
    kind: String,
    title: String,
    summary: String,
    risk: String,
    expires_at: String,
}

impl Approval {
    fn requested(&self) -> Value {
        json!({
            "type": "approval_requested",
            "id": self.id,
            "conversation": self.conversation,
            "kind": self.kind,
            "title": self.title,
            "summary": self.summary,
            "risk": self.risk,
            "expires_at": self.expires_at,
        })
    }
}

#[derive(Debug, Default)]
struct Auth {
    revoked: bool,
    no_read: bool,
    no_write: bool,
}

/// What `resolve_agent` reads: OpenClaw's roster, the device's `allowed_agents` (`None` = no
/// restriction) and the cascade's agent when none is asked for.
#[derive(Debug)]
struct Agents {
    roster: Vec<String>,
    allowed: Option<Vec<String>>,
    cascade: String,
}

impl Default for Agents {
    fn default() -> Self {
        Self {
            roster: vec!["main".into()],
            allowed: None,
            cascade: "main".into(),
        }
    }
}

impl Agents {
    fn permitted(&self, agent: &str) -> bool {
        self.allowed
            .as_ref()
            .is_none_or(|a| a.iter().any(|x| x == agent))
    }
}

/// `AGENT_ID_PATTERN` (`^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$`).
fn agent_id_ok(a: &str) -> bool {
    let mut cs = a.chars();
    cs.next().is_some_and(|c| c.is_ascii_alphanumeric())
        && a.len() <= 64
        && cs.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

#[derive(Debug)]
struct State {
    cfg: HubConfig,
    last_id: u64,
    ring: VecDeque<(u64, String)>,
    /// The newest id the ring no longer holds: a resume from below it is a `resync`.
    floor: u64,
    subs: Vec<Sub>,
    next_sub: u64,
    /// Since when no stream is open (`RESUME_S`).
    idle_since: Option<Instant>,
    convs: Vec<Conv>,
    counter: u64,
    auth: Auth,
    agents: Agents,
    /// The person's notification device (`memberships.notify_client_id`).
    notify: Option<String>,
    /// The person's vocabulary (`vocab.rs`).
    vocab: Vocab,
    /// The `dictation_id` of every message posted to `POST …/messages`, in order (`None`: the
    /// body had none).
    posted_dictation: Vec<Option<String>>,
    /// Pending approvals, oldest first (≤ `APPROVALS_MAX`).
    approvals: VecDeque<Approval>,
    /// The last closed approval ids (≤ `APPROVALS_RECENT`).
    resolved: VecDeque<String>,
    /// The person is an owner and this device holds `home:admin` (outside `Auth`: `restore`
    /// keeps it).
    admin: bool,
    /// `fail_answers`: the 503 code the next answers get.
    answer_failure: Option<&'static str>,
    /// `fail_messages`: the 502 code the next messages get.
    message_failure: Option<&'static str>,
    /// OpenClaw's group catalogue, in its order (≤ `GROUPS_CAP`).
    groups: Vec<String>,
    /// `/links/preview` answers: GitHub URL → state; any other URL is `204`.
    links: Vec<(String, &'static str)>,
    /// Timers, reminders and notices (`automations.rs`).
    automations: Automations,
    /// Its wall clock: `WALL_BASE_MS` at `born`, like `TestClock`, plus `wall_ahead`.
    born: Instant,
    wall_ahead: Duration,
}

/// The gateway's cap on the catalogue (`too_many_groups`).
const GROUPS_CAP: usize = 100;

/// `GroupNameBody` (5.18): trimmed, 1..=512 UTF-16 units, no control/format/separator
/// characters (this fake checks the controls and the bidi/zero-width ones).
fn group_name(v: &Value) -> Option<String> {
    let n = v.as_str()?.trim();
    let units = n.encode_utf16().count();
    let odd = n.chars().any(|c| {
        c.is_control() || matches!(c, '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2028}' | '\u{2029}' | '\u{2066}'..='\u{2069}')
    });
    ((1..=512).contains(&units) && !odd).then(|| n.to_owned())
}

/// A path segment as the gateway's router decodes it (`%XX` only).
fn percent_decode(s: &str) -> Option<String> {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' {
            let hex = std::str::from_utf8(b.get(i + 1..i + 3)?).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

#[derive(Debug)]
struct Shared {
    state: Mutex<State>,
    drivers: Mutex<JoinSet<()>>,
    opens: std::sync::atomic::AtomicUsize,
}

/// A handle to the hub; clones share it.
#[derive(Debug, Clone)]
pub struct EventsHub {
    shared: Arc<Shared>,
}

impl Default for EventsHub {
    fn default() -> Self {
        Self::new()
    }
}

fn sse(data: &Value, id: Option<u64>) -> String {
    let head = id.map_or_else(String::new, |i| format!("id: {i}\n"));
    format!("{head}data: {data}\n\n")
}

fn detail(status: u16, d: &str) -> HookReply {
    HookReply::Plain {
        status,
        body: json!({ "detail": d }).to_string().into_bytes(),
    }
}

fn ok(status: u16, v: &Value) -> HookReply {
    HookReply::Plain {
        status,
        body: v.to_string().into_bytes(),
    }
}

impl State {
    fn wall_ms(&self) -> u64 {
        let ran = self.born.elapsed() + self.wall_ahead;
        crate::fakes::WALL_BASE_MS + u64::try_from(ran.as_millis()).unwrap_or(0)
    }

    fn next_n(&mut self, prefix: &str) -> String {
        self.counter += 1;
        format!("{prefix}-{}", self.counter)
    }

    fn conv_ix(&self, id: &str) -> Option<usize> {
        self.convs.iter().position(|c| c.id == id)
    }

    /// Gives `data` the next id, keeps it in the ring and queues it to every stream. A stream
    /// whose queue is full is cut (it will resume from the ring).
    fn publish(&mut self, data: &Value) {
        // Ids only go up, not by one (the gateway's are µs clocks): 1, 2 or 3 at a time, so a
        // client cannot assume contiguity.
        self.last_id += 1 + self.last_id % 3;
        let id = self.last_id;
        let line = sse(data, Some(id));
        if self.ring.len() == RING_MAX
            && let Some((old, _)) = self.ring.pop_front()
        {
            self.floor = old;
        }
        self.ring.push_back((id, line.clone()));
        self.subs.retain(|s| s.tx.try_send(line.clone()).is_ok());
        self.note_idle();
    }

    /// Starts the `RESUME_S` clock when the last stream is gone.
    fn note_idle(&mut self) {
        if self.subs.is_empty() && self.idle_since.is_none() {
            self.idle_since = Some(Instant::now());
        }
    }

    /// Forgets the ring (`close_device`, `RESUME_S`): resuming from an earlier id is a `resync`.
    fn forget(&mut self) {
        self.ring.clear();
        self.floor = self.last_id;
    }

    /// No id, no ring (audio): only to the streams that asked for it, and only when this device
    /// is the notification device (§10). GUESSED: every `?audio=1` stream of it, not only the
    /// last one opened.
    fn publish_live(&mut self, data: &Value) {
        let line = sse(data, None);
        let all = self.cfg.audio_to_all;
        let notify = self.notify.as_deref() == Some(self.cfg.device_id.as_str());
        self.subs
            .retain(|s| !(s.audio && notify || all) || s.tx.try_send(line.clone()).is_ok());
    }

    fn msg_json(&self, m: &Msg, conv: &str) -> Value {
        json!({
            "type": "message",
            "id": m.id,
            "conversation": conv,
            "text": m.text,
            "attachments": files_json(&m.files),
            "from": {
                "source": "device",
                "device_id": m.device_id,
                "name": m.device_name,
                "self": m.device_id == self.cfg.device_id,
            },
            "state": m.state.as_str(),
        })
    }

    fn turn_json(&self, t: &Turn, conv: &str) -> Value {
        let by = t
            .by
            .as_ref()
            .map(|(d, n)| json!({ "device_id": d, "name": n, "self": *d == self.cfg.device_id }));
        json!({
            "type": "turn_start",
            "turn_id": t.id,
            "conversation": conv,
            "origin": t.origin,
            "by": by,
        })
    }

    fn conv_json(&self, c: &Conv) -> Value {
        json!({
            "id": c.id,
            "client_id": self.cfg.device_id,
            "client_name": self.cfg.device_name,
            "agent": c.agent,
            "kind": "created",
            "day": null,
            "created_at": "2026-11-27T09:00:00+00:00",
            // Set when a turn STARTS (`note_turn`); distinct and orderable (nanoseconds).
            "last_turn_at": (c.turn_count > 0)
                .then(|| format!("2026-11-27T10:00:00.{:09}+00:00", c.talked_seq)),
            "turn_count": c.turn_count,
            "title": c.title,
            "owner_user_id": null,
            "message_id": null,
            "group": c.group,
            "deleting": c.deleting,
        })
    }

    /// A groups change: `conversation_groups` (no data) when this gateway sends it.
    fn groups_changed(&mut self) {
        if self.cfg.group_events {
            self.publish(&json!({"type": "conversation_groups"}));
        }
    }

    fn new_conv(&mut self, id: String, agent: &str, title: Option<&str>) -> usize {
        self.counter += 1;
        let seq = self.counter;
        self.convs.push(Conv {
            id,
            agent: agent.into(),
            title: title.map(Into::into),
            group: None,
            archived: false,
            deleting: false,
            talked_seq: seq,
            turn_count: 0,
            history: VecDeque::new(),
            queue: VecDeque::new(),
            turn: None,
            driver: false,
        });
        self.convs.len() - 1
    }

    fn add_history(&mut self, ix: usize, role: &'static str, text: &str) -> String {
        let id = self.next_n("hist");
        self.push_history(ix, Some(id.clone()), role, text);
        id
    }

    fn push_history(&mut self, ix: usize, id: Option<String>, role: &'static str, text: &str) {
        let h = &mut self.convs[ix].history;
        if h.len() == HISTORY_MAX {
            h.pop_front();
        }
        h.push_back(HistMsg {
            id,
            role,
            text: text.into(),
            files: Vec::new(),
            run: None,
            reply_files: Vec::new(),
            since: Instant::now(),
        });
    }

    /// A message of the agent with files; its history id.
    fn add_reply(&mut self, ix: usize, text: &str, files: Vec<ReplyFile>) -> String {
        let id = self.add_history(ix, "assistant", text);
        if let Some(h) = self.convs[ix].history.back_mut() {
            h.reply_files = files;
        }
        id
    }

    /// The files the next reply leaves with its text, and in the messages before it.
    fn scripted_files(&self) -> (Vec<ReplyFile>, Vec<Vec<ReplyFile>>) {
        let mut all = match self.cfg.reply_attachments {
            true => self.cfg.reply_files.clone(),
            false => Vec::new(),
        };
        (all.pop().unwrap_or_default(), all)
    }

    /// The `turn_end` of `t`: the message with its text and the files it left.
    fn turn_end_json(&self, ix: usize, t: &Turn, reason: &str) -> Value {
        let c = &self.convs[ix];
        let mut ev = json!({
            "type": "turn_end", "turn_id": t.id, "conversation": c.id, "reason": reason,
        });
        if let Some(id) = t.said.as_ref().filter(|_| self.cfg.turn_end_message_id) {
            ev["message_id"] = json!(id);
        }
        let mut files = Vec::new();
        for m in &c.history {
            let Some(id) = m.id.as_ref().filter(|id| t.left.contains(id)) else {
                continue;
            };
            for mut f in reply_files_json(m) {
                let pending = f["error"] == "attachment_pending";
                // A stopped turn names only what it delivered.
                let came = !pending && f["error"] != "attachment_not_delivered";
                if !came && reason != "done" {
                    continue;
                }
                if !(pending && self.cfg.pending_without_message) {
                    f["message_id"] = json!(id);
                }
                files.push(f);
            }
        }
        if !files.is_empty() {
            ev["attachments"] = json!(files);
        }
        ev
    }

    /// Queues a message of `device`; `true` when a driver must be spawned for it.
    fn send(
        &mut self,
        ix: usize,
        device: (String, String),
        text: &str,
        files: Vec<File>,
    ) -> (String, bool) {
        let id = self.next_n("run");
        // `_chat_send`: pending behind an open turn or another unfinished run of its own.
        let c = &self.convs[ix];
        let state = if c.turn.is_some() || !c.queue.is_empty() {
            MsgState::Pending
        } else {
            MsgState::Delivered
        };
        let m = Msg {
            id: id.clone(),
            text: text.into(),
            device_id: device.0,
            device_name: device.1,
            state,
            files,
        };
        let conv_id = self.convs[ix].id.clone();
        let ev = self.msg_json(&m, &conv_id);
        let c = &mut self.convs[ix];
        c.queue.push_back(m);
        let spawn = !std::mem::replace(&mut c.driver, true);
        self.publish(&ev);
        (id, spawn)
    }

    /// `_interrupt` («enviar ahora»), before the message is sent: the open turn ends
    /// `interrupted` now (its driver sees the cancel and goes on with the queue); with no turn
    /// open, the head run that has not started is withdrawn (`cancel_head`). The rest of the
    /// queue stays as it is.
    fn interrupt(&mut self, ix: usize) {
        let conv_id = self.convs[ix].id.clone();
        if let Some(t) = self.convs[ix].turn.take() {
            t.cancel.cancel();
            let ev = self.turn_end_json(ix, &t, "interrupted");
            self.publish(&ev);
        } else if let Some(mut m) = self.convs[ix].queue.pop_front() {
            m.state = MsgState::Withdrawn;
            let ev = self.msg_json(&m, &conv_id);
            self.publish(&ev);
        }
    }

    /// The driver's step: takes the next message and opens its turn. `None`: queue empty.
    fn start_turn(&mut self, conv_id: &str) -> Option<(Vec<String>, Duration, CancellationToken)> {
        let ix = self.conv_ix(conv_id)?;
        let Some(mut m) = self.convs[ix].queue.pop_front() else {
            self.convs[ix].driver = false;
            return None;
        };
        if m.state == MsgState::Pending {
            // channel.py: a pending message becomes `delivered` when its run opens (announced).
            m.state = MsgState::Delivered;
            let ev = self.msg_json(&m, conv_id);
            self.publish(&ev);
        }
        let turn = Turn {
            id: self.next_n("turn"),
            origin: "user",
            by: Some((m.device_id.clone(), m.device_name.clone())),
            text: String::new(),
            cancel: CancellationToken::new(),
            reason: None,
            left: Vec::new(),
            said: None,
        };
        let ev = self.turn_json(&turn, conv_id);
        let cancel = turn.cancel.clone();
        // `note_turn` (conversations.py): the conversation talked when the turn STARTS.
        self.counter += 1;
        let n = self.counter;
        let c = &mut self.convs[ix];
        c.turn = Some(turn);
        c.turn_count += 1;
        c.talked_seq = n;
        self.add_history(ix, "user", &m.text);
        if let Some(h) = self.convs[ix].history.back_mut() {
            h.files = m.files.clone();
            h.run = Some(m.id.clone());
        }
        self.publish(&ev);
        for files in self.scripted_files().1 {
            let id = self.add_reply(ix, "", files);
            if let Some(t) = self.convs[ix].turn.as_mut() {
                t.left.push(id);
            }
        }
        Some((self.cfg.reply.clone(), self.cfg.token_gap, cancel))
    }

    fn token(&mut self, conv_id: &str, tok: &str) {
        let Some(ix) = self.conv_ix(conv_id) else {
            return;
        };
        let Some(t) = self.convs[ix].turn.as_mut() else {
            return;
        };
        t.text.push_str(tok);
        let ev = json!({"type": "token", "turn_id": t.id, "conversation": conv_id, "text": tok});
        self.publish(&ev);
    }

    /// The reply is whole: it is in the history. How long its `turn_end` waits for its files.
    fn finish_reply(&mut self, conv_id: &str) -> Duration {
        let Some(ix) = self.conv_ix(conv_id) else {
            return Duration::ZERO;
        };
        let Some(t) = self.convs[ix].turn.as_ref().filter(|t| t.reason.is_none()) else {
            return Duration::ZERO;
        };
        let (text, files) = (t.text.clone(), self.scripted_files().0);
        let alone = text.is_empty() && !files.is_empty();
        let id = self.add_reply(ix, &text, files);
        let c = &mut self.convs[ix];
        if let Some(t) = c.turn.as_mut() {
            t.said = (!alone).then(|| id.clone());
            t.left.push(id);
        }
        let left = c.turn.as_ref().map_or(&[][..], |t| &t.left);
        let rows = c
            .history
            .iter()
            .filter(|m| m.id.as_ref().is_some_and(|id| left.contains(id)));
        rows.flat_map(|m| {
            m.reply_files
                .iter()
                .map(|f| f.late.saturating_sub(m.since.elapsed()))
        })
        .max()
        .unwrap_or_default()
        .min(REPLY_FILE_WAIT)
    }

    /// Ends the turn (if an interrupt has not already); `true` when more messages are queued
    /// (the driver goes on).
    fn end_turn(&mut self, conv_id: &str) -> bool {
        let Some(ix) = self.conv_ix(conv_id) else {
            return false;
        };
        if let Some(t) = self.convs[ix].turn.take() {
            let ev = self.turn_end_json(ix, &t, t.reason.unwrap_or("done"));
            self.publish(&ev);
        }
        let more = !self.convs[ix].queue.is_empty();
        self.convs[ix].driver = more;
        more
    }
}

async fn drive(shared: Weak<Shared>, conv_id: String) {
    loop {
        let Some(s) = shared.upgrade() else { return };
        let lead = s.state.lock().unwrap().cfg.first_token_after;
        drop(s);
        // The window in which "stop" withdraws the message (no turn yet).
        sleep(lead).await;
        let step = {
            let Some(s) = shared.upgrade() else { return };
            s.state.lock().unwrap().start_turn(&conv_id)
        };
        let Some((reply, gap, cancel)) = step else {
            return;
        };
        for tok in reply {
            tokio::select! {
                () = cancel.cancelled() => break,
                () = sleep(gap) => {}
            }
            let Some(s) = shared.upgrade() else { return };
            s.state.lock().unwrap().token(&conv_id, &tok);
        }
        let Some(s) = shared.upgrade() else { return };
        let wait = s.state.lock().unwrap().finish_reply(&conv_id);
        if !wait.is_zero() {
            drop(s);
            tokio::select! {
                () = cancel.cancelled() => {}
                () = sleep(wait) => {}
            }
        }
        let Some(s) = shared.upgrade() else { return };
        // An idle conversation has no driver: a message sent now is `delivered`, not `pending`.
        if !s.state.lock().unwrap().end_turn(&conv_id) {
            return;
        }
    }
}

impl Shared {
    fn spawn_driver(self: &Arc<Self>, conv_id: &str) {
        let mut set = self.drivers.lock().unwrap();
        while set.try_join_next().is_some() {} // reap: the set stays small
        set.spawn(drive(Arc::downgrade(self), conv_id.to_owned()));
    }
}

/// One open `/events` response: bytes for the transport, `None` at the end of the stream.
/// Dropping it unsubscribes.
#[derive(Debug)]
pub(crate) struct LiveStream {
    shared: Weak<Shared>,
    sub_id: u64,
    head: VecDeque<String>,
    rx: mpsc::Receiver<String>,
    deadline: Instant,
    ping_every: Duration,
    stream_for: Duration,
    next_ping: Instant,
    silent: Arc<AtomicBool>,
    /// The deadline passed: the next call is the end.
    ended: bool,
}

impl LiveStream {
    /// The next bytes. Cancel-safe: the timers and the queue live in `self`, and `recv` loses
    /// nothing when dropped.
    pub(crate) async fn next(&mut self) -> Option<Vec<u8>> {
        loop {
            if let Some(h) = self.head.pop_front() {
                return Some(h.into_bytes());
            }
            if self.ended {
                return None;
            }
            // The deadline comes first: constant input cannot keep a stream open past it.
            tokio::select! {
                biased;
                () = sleep_until(self.deadline) => {
                    if self.silent.load(Ordering::SeqCst) {
                        self.deadline = Instant::now() + self.stream_for;
                        continue;
                    }
                    // The gateway's loop waits `min(left, 15 s)` and answers a timeout with
                    // `: ping`, so a quiet stream always ends with one more ping. With events
                    // waiting (no timeout in the gateway) it just ends.
                    self.ended = true;
                    return self.rx.is_empty().then(|| b": ping\n\n".to_vec());
                }
                item = self.rx.recv() => {
                    // `None`: dropped by the hub (`drop_streams`, overflow): the stream ends.
                    let line = item?;
                    if self.silent.load(Ordering::SeqCst) {
                        continue;
                    }
                    self.next_ping = Instant::now() + self.ping_every;
                    return Some(line.into_bytes());
                }
                () = sleep_until(self.next_ping) => {
                    self.next_ping = Instant::now() + self.ping_every;
                    if !self.silent.load(Ordering::SeqCst) {
                        return Some(": ping\n\n".into());
                    }
                }
            }
        }
    }
}

impl Drop for LiveStream {
    fn drop(&mut self) {
        if let Some(s) = self.shared.upgrade() {
            let mut st = s.state.lock().unwrap();
            st.subs.retain(|x| x.id != self.sub_id);
            st.note_idle();
        }
    }
}

impl EventsHub {
    pub fn new() -> Self {
        Self::with(HubConfig::default())
    }

    pub fn with(cfg: HubConfig) -> Self {
        let st = State {
            cfg,
            // The gateway bases ids on the clock; any start works, only "always up" matters.
            last_id: 1_000_000,
            ring: VecDeque::new(),
            floor: 1_000_000,
            subs: Vec::new(),
            next_sub: 0,
            idle_since: None,
            convs: Vec::new(),
            counter: 0,
            auth: Auth::default(),
            agents: Agents::default(),
            notify: None,
            vocab: Vocab::default(),
            posted_dictation: Vec::new(),
            approvals: VecDeque::new(),
            resolved: VecDeque::new(),
            admin: false,
            answer_failure: None,
            message_failure: None,
            groups: Vec::new(),
            links: Vec::new(),
            automations: Automations::default(),
            born: Instant::now(),
            wall_ahead: Duration::ZERO,
        };
        Self {
            shared: Arc::new(Shared {
                state: Mutex::new(st),
                drivers: Mutex::new(JoinSet::new()),
                opens: std::sync::atomic::AtomicUsize::new(0),
            }),
        }
    }

    /// Serves the hub from `routes` (scripted routes still win, so a test can override a path).
    pub fn install(&self, routes: &HttpRoutes) {
        routes.set_hook(Arc::new(Hook {
            shared: Arc::downgrade(&self.shared),
        }));
    }

    fn st(&self) -> std::sync::MutexGuard<'_, State> {
        self.shared.state.lock().unwrap()
    }

    // -- test controls --------------------------------------------------------------------

    pub fn set_config(&self, f: impl FnOnce(&mut HubConfig)) {
        f(&mut self.st().cfg);
    }

    /// The scripted reply: one `token` per entry, `gap` before each.
    pub fn set_reply(&self, tokens: &[&str], gap: Duration) {
        self.set_config(|c| {
            c.reply = tokens.iter().map(|t| (*t).to_owned()).collect();
            c.token_gap = gap;
        });
    }

    /// A conversation that already exists (no events).
    pub fn seed_conversation(&self, id: &str, title: &str) {
        self.st().new_conv(id.into(), "main", Some(title));
    }

    /// History the conversation already has (no events); its history id.
    pub fn seed_history(&self, conv: &str, role: &'static str, text: &str) -> Option<String> {
        let mut st = self.st();
        let ix = st.conv_ix(conv)?;
        Some(st.add_history(ix, role, text))
    }

    /// The history id of the newest message of `conv` (tests address `/speech` with it).
    pub fn last_history_id(&self, conv: &str) -> Option<String> {
        let st = self.st();
        let ix = st.conv_ix(conv)?;
        st.convs[ix].history.back().and_then(|m| m.id.clone())
    }

    /// A history message OpenClaw gave no id (`id: null`).
    pub fn seed_history_without_id(&self, conv: &str, role: &'static str, text: &str) {
        let mut st = self.st();
        if let Some(ix) = st.conv_ix(conv) {
            st.push_history(ix, None, role, text);
        }
    }

    /// Another device writes into `conv`; returns its `message_id`.
    pub fn other_device_send(&self, conv: &str, text: &str) -> String {
        let (id, spawn) = {
            let mut st = self.st();
            let ix = st.conv_ix(conv).expect("known conversation");
            st.send(ix, ("dev-other".into(), "Cocina".into()), text, Vec::new())
        };
        if spawn {
            self.shared.spawn_driver(conv);
        }
        id
    }

    /// The agent speaks first (a push): `turn_start` (origin `push`, `by: null`), one `token`,
    /// `turn_end`. With `audio`, one live `audio` event for `?audio=1` streams. No `message`
    /// (GUESSED: a push has none). Not queued behind a running turn (GUESSED).
    pub fn push(&self, conv: &str, text: &str, audio: bool) {
        let mut st = self.st();
        let ix = st.conv_ix(conv).expect("known conversation");
        let turn_id = st.next_n("turn");
        let mut turn = Turn {
            id: turn_id.clone(),
            origin: "push",
            by: None,
            text: text.into(),
            cancel: CancellationToken::new(),
            reason: None,
            left: Vec::new(),
            said: None,
        };
        let ev = st.turn_json(&turn, conv);
        st.counter += 1; // `note_turn` at the start
        let n = st.counter;
        let c = &mut st.convs[ix];
        c.turn_count += 1;
        c.talked_seq = n;
        st.publish(&ev);
        st.publish(
            &json!({"type": "token", "turn_id": turn_id, "conversation": conv, "text": text}),
        );
        if audio {
            // GUESSED payload: 3 zero bytes of PCM; the doc fixes the shape, not the size.
            st.publish_live(&json!({
                "type": "audio", "turn_id": turn_id, "conversation": conv, "data": "AAAA",
            }));
        }
        let files = st.scripted_files().0;
        let id = st.add_reply(ix, text, files);
        turn.left.push(id.clone());
        turn.said = Some(id);
        let ev = st.turn_end_json(ix, &turn, "done");
        st.publish(&ev);
    }

    /// Ends every open stream (the client sees a clean end; what follows is buffered).
    pub fn drop_streams(&self) {
        let mut st = self.st();
        st.subs.clear();
        st.note_idle();
    }

    /// The open streams send nothing at all (no event, no ping, no end) until they are dropped.
    /// New streams are healthy.
    pub fn go_silent(&self) {
        for s in &self.st().subs {
            s.silent.store(true, Ordering::SeqCst);
        }
    }

    /// Forgets the ring: a resume from any earlier id gets `resync`.
    pub fn forget_buffer(&self) {
        self.st().forget();
    }

    /// Every call answers `401 not_authenticated` until [`restore`](Self::restore).
    /// Like the gateway's `close_device`: the open streams are cut and the buffer is forgotten.
    pub fn revoke(&self) {
        let mut st = self.st();
        st.auth.revoked = true;
        st.subs.clear();
        st.forget();
        st.note_idle();
    }

    /// `403 missing_scope` for the calls that need `scope`.
    pub fn missing_scope(&self, scope: Scope) {
        match scope {
            Scope::Read => self.st().auth.no_read = true,
            Scope::Write => self.st().auth.no_write = true,
        }
    }

    /// Undoes `revoke` and `missing_scope`.
    pub fn restore(&self) {
        self.st().auth = Auth::default();
    }

    /// OpenClaw's agents (`gateway_info.agents`) and the cascade's one (used when none is asked).
    pub fn set_agents(&self, roster: &[&str], default: &str) {
        let a = &mut self.st().agents;
        a.roster = roster.iter().map(|x| (*x).to_owned()).collect();
        a.cascade = default.to_owned();
    }

    /// This device's `allowed_agents` (`None`: no restriction).
    pub fn set_allowed_agents(&self, allowed: Option<&[&str]>) {
        self.st().agents.allowed = allowed.map(|a| a.iter().map(|x| (*x).to_owned()).collect());
    }

    /// The person's notification device as chosen elsewhere (the web, another of their devices):
    /// no validation, no event (the gateway announces none).
    pub fn set_notify_device(&self, client_id: Option<&str>) {
        self.st().notify = client_id.map(str::to_owned);
    }

    /// The person's notification device now.
    pub fn notify_device(&self) -> Option<String> {
        self.st().notify.clone()
    }

    /// Streams currently open (the leak canary's probe).
    pub fn subscribers(&self) -> usize {
        self.st().subs.len()
    }

    /// `GET /events` requests accepted so far.
    pub fn stream_opens(&self) -> usize {
        self.shared.opens.load(Ordering::SeqCst)
    }

    /// The id of the last event (`as_of`).
    pub fn last_id(&self) -> u64 {
        self.st().last_id
    }

    /// OpenClaw asks permission in `conv` (`kind` `exec`/`plugin`, `risk` `normal`/`high`): kept
    /// and published as `approval_requested`. `None` (nothing created, nothing published) for an
    /// unknown conversation or when the gateway's limits are full.
    pub fn request_approval(
        &self,
        conv: &str,
        kind: &str,
        title: &str,
        summary: &str,
        risk: &str,
    ) -> Option<String> {
        let mut st = self.st();
        st.conv_ix(conv)?;
        let in_conv = st
            .approvals
            .iter()
            .filter(|a| a.conversation == conv)
            .count();
        if st.approvals.len() >= APPROVALS_MAX || in_conv >= APPROVALS_PER_CONVERSATION {
            return None;
        }
        let a = Approval {
            id: st.next_n("ap"),
            conversation: conv.into(),
            kind: kind.into(),
            title: title.into(),
            summary: summary.into(),
            risk: risk.into(),
            // GUESSED: any fixed time; the gateway sends `expired` itself, clients keep no timer.
            expires_at: "2026-12-15T18:02:00+00:00".into(),
        };
        let ev = a.requested();
        let id = a.id.clone();
        st.approvals.push_back(a);
        st.publish(&ev);
        Some(id)
    }

    /// Closes `id` as OpenClaw or the expiry would (`decision` `approved`, `denied`, `expired`,
    /// ...): `by` is `"OpenClaw"` for an approval there (`OPENCLAW_BY`), else `null`. `false` if
    /// it was not pending.
    pub fn close_approval(&self, id: &str, decision: &str) -> bool {
        let by = (decision == "approved").then_some("OpenClaw");
        self.st().close_approval(id, decision, by)
    }

    /// Pending approvals now.
    pub fn pending_approvals(&self) -> usize {
        self.st().approvals.len()
    }

    /// The person is an owner and this device holds `home:admin` (may approve high-risk ones;
    /// `/auth/me` shows it). Not undone by `restore`.
    pub fn set_admin(&self, admin: bool) {
        self.st().admin = admin;
    }

    /// OpenClaw's catalogue now (a change made elsewhere publishes nothing: see
    /// [`EventsHub::publish_raw`]).
    pub fn groups(&self) -> Vec<String> {
        self.st().groups.clone()
    }

    /// The catalogue as OpenClaw would have it after a change made in its own UI (no event).
    pub fn set_groups(&self, names: &[&str]) {
        self.st().groups = names.iter().map(|n| (*n).to_owned()).collect();
    }

    /// `/links/preview` answers `state` (open, draft, merged, closed) for this GitHub URL;
    /// `"unavailable"`: a 503.
    pub fn set_link_state(&self, url: &str, state: &'static str) {
        self.st().links.push((url.to_owned(), state));
    }

    /// Archived or brought back, with no event: publish it apart.
    pub fn set_archived(&self, conv: &str, archived: bool) {
        let mut st = self.st();
        if let Some(ix) = st.conv_ix(conv) {
            st.convs[ix].archived = archived;
        }
    }

    /// Being deleted, with no event (the gateway sends none until it is gone).
    pub fn set_deleting(&self, conv: &str, deleting: bool) {
        let mut st = self.st();
        if let Some(ix) = st.conv_ix(conv) {
            st.convs[ix].deleting = deleting;
        }
    }

    /// Gone for good, with its event.
    pub fn delete_conversation(&self, conv: &str) {
        self.st().convs.retain(|c| c.id != conv);
        self.publish_raw(&json!({"type": "conversation_deleted", "conversation": conv}));
    }

    /// A conversation's group now.
    pub fn group_of(&self, conv: &str) -> Option<String> {
        let st = self.st();
        st.conv_ix(conv).and_then(|ix| st.convs[ix].group.clone())
    }

    /// The next answers fail with 503 `code` (`audit_unavailable` or `orchestrator_unavailable`)
    /// until `None`.
    pub fn fail_answers(&self, code: Option<&'static str>) {
        self.st().answer_failure = code;
    }

    /// The next messages (posted or creating a conversation) are refused with 502 `code` (§9: one
    /// OpenClaw never gets, like `orchestrator_not_isolated`) until `None`.
    pub fn fail_messages(&self, code: Option<&'static str>) {
        self.st().message_failure = code;
    }

    /// The gateway learned these from the person's dictations: each becomes a `learned` row of
    /// `/me/vocabulary[/replacements]` and one `vocabulary_learned` event announces them all,
    /// Returns the row ids, in order.
    pub fn learn(&self, items: &[Learn<'_>]) -> Vec<u64> {
        let mut st = self.st();
        let mut ids = Vec::new();
        let mut learned = Vec::new();
        for item in items {
            match item {
                Learn::Term(t) => {
                    let id = st.vocab.learn(Kind::Term, t, "");
                    learned.push(json!({"kind": "term", "id": id, "term": t}));
                    ids.push(id);
                }
                Learn::Rule(from, to) => {
                    let id = st.vocab.learn(Kind::Rule, from, to);
                    learned.push(json!({"kind": "rule", "id": id, "from": from, "to": to}));
                    ids.push(id);
                }
            }
        }
        st.publish(&json!({"type": "vocabulary_learned", "learned": learned}));
        ids
    }

    /// Publishes any `vocabulary_learned` body as it is (odd ones included), without touching
    /// the vocabulary.
    pub fn publish_raw(&self, event: &Value) {
        self.st().publish(event);
    }

    /// The `dictation_id` of each message posted so far (`None`: it came without one).
    pub fn posted_dictation_ids(&self) -> Vec<Option<String>> {
        self.st().posted_dictation.clone()
    }

    // -- timers, reminders and notices ---------------------------------------------------

    /// A timer or reminder made on another device (publishes `automations_changed`); its id.
    pub fn add_automation(&self, p: &Planted<'_>) -> String {
        let mut st = self.st();
        let now = st.wall_ms();
        let id = st.automations.add(p, now);
        st.publish(&json!({ "type": "automations_changed" }));
        id
    }

    /// Its time came `ago` ago: `notice` and `automations_changed`; the notice's id.
    pub fn fire(&self, automation: &str, ago: Duration) -> Option<String> {
        let mut st = self.st();
        let (now, ring) = (st.wall_ms(), st.cfg.ring_here);
        let ago = u64::try_from(ago.as_millis()).ok()?;
        let id = st.automations.fire(automation, now, ago)?;
        let ev = st.automations.notice_event(&id, now, ring)?;
        st.publish(&ev);
        st.publish(&json!({ "type": "automations_changed" }));
        Some(id)
    }

    /// Publishes `notice` again for one that is still waiting (a repeated delivery).
    pub fn repeat_notice(&self, notice: &str) -> bool {
        let mut st = self.st();
        let (now, ring) = (st.wall_ms(), st.cfg.ring_here);
        let ev = st.automations.notice_event(notice, now, ring);
        ev.map(|ev| st.publish(&ev)).is_some()
    }

    /// Marked seen on another device (publishes `notice_seen`).
    pub fn see_elsewhere(&self, notice: &str) -> bool {
        let mut st = self.st();
        let ev = st.automations.see(notice);
        ev.map(|ev| st.publish(&ev)).is_some()
    }

    /// The active timers and reminders now.
    pub fn automation_ids(&self) -> Vec<String> {
        self.st().automations.active_ids()
    }

    /// The notices nobody has seen now.
    pub fn notice_ids(&self) -> Vec<String> {
        self.st().automations.notice_ids()
    }

    /// The gateway's wall clock moves on by `d` with no time passing (the client's machine slept:
    /// `TestClock::suspend`; or its clock is wrong).
    pub fn advance_wall(&self, d: Duration) {
        self.st().wall_ahead += d;
    }

    /// The row ids of the person's words (`terms`) or rules now.
    pub fn vocabulary_ids(&self, rules: bool) -> Vec<u64> {
        let k = if rules { Kind::Rule } else { Kind::Term };
        self.st().vocab.ids(k)
    }
}

/// One thing the gateway learned (`EventsHub::learn`).
#[derive(Debug, Clone, Copy)]
pub enum Learn<'a> {
    Term(&'a str),
    Rule(&'a str, &'a str),
}

#[derive(Debug)]
struct Hook {
    shared: Weak<Shared>,
}

enum Route<'a> {
    Events,
    ListApprovals,
    ConvApprovals(&'a str),
    Answer(&'a str),
    List,
    Agents,
    Create,
    Get(&'a str),
    Messages(&'a str),
    Post(&'a str),
    Withdraw(&'a str, &'a str),
    File(&'a str, &'a str, &'a str),
    Cancel(&'a str),
    Me,
    UpdateMe,
    Speech(&'a str, &'a str),
    Vocab(Call<'a>),
    Automations(automations::Call<'a>),
    NoticeSpeech(&'a str),
    ListGroups,
    CreateGroup,
    RenameGroup(&'a str),
    DeleteGroup(&'a str),
    SetGroup(&'a str),
    /// `GET /links/preview?url=…` (#517): the URL, still encoded.
    LinkPreview(String),
}

impl Route<'_> {
    fn needs_write(&self) -> bool {
        match self {
            Route::Vocab(c) => c.is_write(),
            Route::Automations(c) => c.is_write(),
            _ => matches!(
                self,
                Route::Create
                    | Route::Post(_)
                    | Route::Withdraw(..)
                    | Route::Cancel(_)
                    | Route::Speech(..)
                    | Route::NoticeSpeech(_)
                    | Route::Answer(_)
                    | Route::CreateGroup
                    | Route::RenameGroup(_)
                    | Route::DeleteGroup(_)
                    | Route::SetGroup(_)
            ),
        }
    }
    /// `current_caller` only: who you are, no scope.
    fn scope_free(&self) -> bool {
        matches!(self, Route::Me | Route::UpdateMe)
    }
}

/// Pydantic v2's lax `bool` (`MessageCreate.interrupt: bool`, not `StrictBool`): a bool, the
/// integers 0/1, or one of its strings (any case); anything else (null included) is not one.
fn lax_bool(v: &Value) -> Option<bool> {
    match v {
        Value::Bool(b) => Some(*b),
        Value::Number(n) => match n.as_f64() {
            Some(0.0) => Some(false),
            Some(1.0) => Some(true),
            _ => None,
        },
        Value::String(s) => match s.to_ascii_lowercase().as_str() {
            "0" | "off" | "f" | "false" | "n" | "no" => Some(false),
            "1" | "on" | "t" | "true" | "y" | "yes" => Some(true),
            _ => None,
        },
        _ => None,
    }
}

/// FastAPI's 422 for a body that breaks its model (`extra="forbid"`, a wrong type, a pattern):
/// a list, not a code. GUESSED: one entry, shaped like pydantic's.
fn invalid(field: &str) -> HookReply {
    ok(
        422,
        &json!({"detail": [{"type": "value_error", "loc": ["body", field], "msg": "invalid"}]}),
    )
}

/// The 422 unless the body is an object whose keys are all in `allowed` (`extra="forbid"`).
fn body_error(body: &Value, allowed: &[&str]) -> Option<HookReply> {
    match body.as_object() {
        None => Some(invalid("body")),
        Some(o) => o
            .keys()
            .find(|k| !allowed.contains(&k.as_str()))
            .map(|extra| invalid(extra)),
    }
}

impl State {
    /// §1: what this gateway does, by name and in order.
    fn features(&self) -> Vec<&'static str> {
        let mut f = vec![
            "attachments",
            "conversation_archive",
            "conversation_delete",
            "own_password",
        ];
        f.extend(self.cfg.reply_attachments.then_some("reply_attachments"));
        f
    }

    /// `GET /auth/me` (`_me`): the device's effective scopes, so a scope taken away
    /// (`missing_scope`) shows here as well as in the 403s. The undocumented `device` is left out
    /// (clients ignore it).
    fn me_json(&self) -> Value {
        let mut scopes = Vec::new();
        if !self.auth.no_read {
            scopes.push("conversations:read");
        }
        if !self.auth.no_write {
            scopes.push("conversations:write");
        }
        // 5.4: a member never gets `sensitive`/`manage`; an owner whose device holds
        // `home:admin` gets them all (`set_admin`).
        let (role, levels) = if self.admin {
            scopes.push("home:admin");
            ("owner", vec!["read", "operate", "sensitive", "manage"])
        } else {
            ("member", vec!["read", "operate"])
        };
        json!({
            "user": {"id": "u-1", "username": "sito", "display_name": "Sito", "role": role},
            "home": {"id": "h-1", "name": "Casa"},
            "scopes": scopes,
            "notify_client_id": self.notify,
            "levels": levels,
            "permissions": ["house.view", "chat"],
            "features": self.features(),
            "attachment_limits": {
                "image_bytes": 250_000, "image_side": 1200, "pdf_bytes": 5 << 20,
                "text_bytes": 256 << 10, "count": 4, "total_bytes": 6 << 20,
            },
        })
    }

    /// `create_conversation` -> `resolve_agent`: the agent the conversation gets, or the 422.
    fn resolve_agent(&self, body: &Value) -> Result<String, Box<HookReply>> {
        // `AgentName`: stripped, lower-cased, `AGENT_ID_PATTERN` (FastAPI 422 if not).
        let requested = match body.get("agent") {
            None | Some(Value::Null) => None,
            Some(Value::String(s)) => {
                let a = s.trim().to_lowercase();
                if !agent_id_ok(&a) {
                    return Err(Box::new(invalid("agent")));
                }
                Some(a)
            }
            Some(_) => return Err(Box::new(invalid("agent"))),
        };
        let a = &self.agents;
        let effective = requested.clone().unwrap_or_else(|| a.cascade.clone());
        if !a.permitted(&effective) {
            return Err(Box::new(detail(422, "agent_not_permitted")));
        }
        if requested.is_some() && !a.roster.contains(&effective) {
            return Err(Box::new(detail(422, "agent_not_available")));
        }
        Ok(effective)
    }
}

/// The approvals' error body (`approval_routes.py::_error`): `{"detail": {"code", ...}}`.
fn approval_error(status: u16, code: &str, extra: &[(&str, &str)]) -> HookReply {
    let mut d = json!({ "code": code });
    for (k, v) in extra {
        d[*k] = json!(v);
    }
    ok(status, &json!({ "detail": d }))
}

/// `_answer`: `{"decision": "approve" | "deny"}`, strict, or the 422.
fn approval_answer(raw: &[u8]) -> Result<&'static str, Box<HookReply>> {
    let bad = |field: &str, error: &str| {
        Box::new(approval_error(
            422,
            "invalid_params",
            &[("field", field), ("error", error)],
        ))
    };
    let Ok(Value::Object(body)) = serde_json::from_slice::<Value>(raw) else {
        return Err(bad("body", "type"));
    };
    if body.keys().any(|k| k != "decision") {
        return Err(bad("body", "unknown"));
    }
    match body.get("decision") {
        None | Some(Value::Null) => Err(bad("decision", "missing")),
        Some(Value::String(d)) if d == "approve" => Ok("approved"),
        Some(Value::String(d)) if d == "deny" => Ok("denied"),
        Some(_) => Err(bad("decision", "choice")),
    }
}

impl State {
    /// Closes a pending approval and publishes `approval_resolved`; remembers its id for 409s.
    fn close_approval(&mut self, id: &str, decision: &str, by: Option<&str>) -> bool {
        let Some(pos) = self.approvals.iter().position(|a| a.id == id) else {
            return false;
        };
        let Some(a) = self.approvals.remove(pos) else {
            return false;
        };
        if self.resolved.len() == APPROVALS_RECENT {
            self.resolved.pop_front();
        }
        self.resolved.push_back(a.id.clone());
        self.publish(&json!({
            "type": "approval_resolved",
            "id": a.id,
            "conversation": a.conversation,
            "decision": decision,
            "by": by,
        }));
        true
    }

    /// `POST /approvals/{id}`, in the gateway's order.
    fn answer_approval(&mut self, id: &str, raw: &[u8]) -> HookReply {
        let decision = match approval_answer(raw) {
            Ok(d) => d,
            Err(r) => return *r,
        };
        let Some(a) = self.approvals.iter().find(|a| a.id == id).cloned() else {
            if self.resolved.iter().any(|r| r == id) {
                return approval_error(409, "already_resolved", &[]);
            }
            return approval_error(404, "approval_not_found", &[]);
        };
        let high = a.risk == "high";
        if high && !self.admin {
            return detail(403, "missing_scope");
        }
        match self.answer_failure {
            Some("audit_unavailable") if !high => {}
            Some(code) => return approval_error(503, code, &[]),
            None => {}
        }
        self.close_approval(id, decision, Some("Sito"));
        ok(200, &json!({ "id": a.id, "decision": decision }))
    }
}

fn parse_query(q: &str, key: &str) -> Option<String> {
    q.split('&')
        .find_map(|kv| kv.split_once('=').filter(|(k, _)| *k == key))
        .map(|(_, v)| v.to_owned())
}

impl RouteHook for Hook {
    fn handle(&self, req: &SeenRequest) -> Option<HookReply> {
        let shared = self.shared.upgrade()?;
        let (path, query) = req.path.split_once('?').unwrap_or((&req.path, ""));
        let segs: Vec<&str> = path.trim_matches('/').split('/').collect();
        let route = match (req.method.as_str(), segs.as_slice()) {
            ("GET", ["events"]) => Route::Events,
            ("GET", ["approvals"]) => Route::ListApprovals,
            ("GET", ["conversations", id, "approvals"]) => Route::ConvApprovals(id),
            ("POST", ["approvals", id]) => Route::Answer(id),
            ("GET", ["conversations"]) => Route::List,
            ("GET", ["conversations", "groups"]) => Route::ListGroups,
            ("POST", ["conversations", "groups"]) => Route::CreateGroup,
            ("PATCH", ["conversations", "groups", name]) => Route::RenameGroup(name),
            ("DELETE", ["conversations", "groups", name]) => Route::DeleteGroup(name),
            ("PUT", ["conversations", id, "group"]) => Route::SetGroup(id),
            ("GET", ["links", "preview"]) => Route::LinkPreview(parse_query(query, "url")?),
            ("GET", ["conversations", "agents"]) => Route::Agents,
            ("POST", ["conversations"]) => Route::Create,
            ("GET", ["conversations", id]) => Route::Get(id),
            ("GET", ["conversations", id, "messages"]) => Route::Messages(id),
            ("POST", ["conversations", id, "messages"]) => Route::Post(id),
            ("DELETE", ["conversations", id, "messages", m]) => Route::Withdraw(id, m),
            ("GET", ["conversations", id, "messages", m, "attachments", i]) => {
                Route::File(id, m, i)
            }
            ("POST", ["conversations", id, "cancel"]) => Route::Cancel(id),
            ("POST", ["conversations", id, "messages", m, "speech"]) => Route::Speech(id, m),
            ("GET", ["automations"]) => Route::Automations(automations::Call::List),
            ("DELETE", ["automations", id]) => Route::Automations(automations::Call::Cancel(id)),
            ("POST", ["automations", id, "continue"]) => {
                Route::Automations(automations::Call::Continue(id))
            }
            ("GET", ["notices"]) => Route::Automations(automations::Call::Notices),
            ("POST", ["notices", id, "seen"]) => Route::Automations(automations::Call::Seen(id)),
            ("POST", ["notices", id, "snooze"]) => {
                Route::Automations(automations::Call::Snooze(id))
            }
            ("POST", ["notices", id, "speech"]) => Route::NoticeSpeech(id),
            ("GET", ["auth", "me"]) => Route::Me,
            ("PATCH", ["auth", "me"]) => Route::UpdateMe,
            ("GET", ["me", "vocabulary"]) => Route::Vocab(Call::List(Kind::Term)),
            ("POST", ["me", "vocabulary"]) => Route::Vocab(Call::Add(Kind::Term)),
            ("GET", ["me", "vocabulary", "replacements"]) => Route::Vocab(Call::List(Kind::Rule)),
            ("POST", ["me", "vocabulary", "replacements"]) => Route::Vocab(Call::Add(Kind::Rule)),
            ("DELETE", ["me", "vocabulary", "replacements", id]) => {
                Route::Vocab(Call::Delete(Kind::Rule, id))
            }
            ("DELETE", ["me", "vocabulary", id]) => Route::Vocab(Call::Delete(Kind::Term, id)),
            _ => return None,
        };
        let mut st = shared.state.lock().unwrap();
        // A gateway before G1 has no such path: 404 before anything asks who you are.
        if matches!(route, Route::Vocab(_)) && !st.cfg.vocabulary {
            return Some(detail(404, "Not Found"));
        }
        if matches!(route, Route::Automations(_) | Route::NoticeSpeech(_)) && !st.cfg.automations {
            if st.cfg.panel_page && req.method == "GET" {
                return Some(HookReply::Plain {
                    status: 200,
                    body: b"<!doctype html><title>Fogar</title>".to_vec(),
                });
            }
            return Some(detail(404, "Not Found"));
        }
        // A gateway before 5.18 has no group routes.
        if matches!(
            route,
            Route::ListGroups
                | Route::CreateGroup
                | Route::RenameGroup(_)
                | Route::DeleteGroup(_)
                | Route::SetGroup(_)
        ) && !st.cfg.groups
        {
            return Some(detail(404, "Not Found"));
        }
        // Order as the gateway's dependencies: who are you (401), then the scope (403).
        let bearer = req
            .authorization
            .as_deref()
            .and_then(|a| a.strip_prefix("Bearer "))
            .is_some_and(|t| !t.trim().is_empty());
        if !bearer || st.auth.revoked {
            return Some(detail(401, "not_authenticated"));
        }
        if !route.scope_free()
            && ((route.needs_write() && st.auth.no_write)
                || (!route.needs_write() && st.auth.no_read))
        {
            return Some(detail(403, "missing_scope"));
        }
        let me = (st.cfg.device_id.clone(), st.cfg.device_name.clone());
        let mut spawn = None;
        let reply = match route {
            Route::Events => {
                shared.opens.fetch_add(1, Ordering::SeqCst);
                let audio = matches!(parse_query(query, "audio").as_deref(), Some("1" | "true"));
                HookReply::Stream(open_stream(
                    &shared,
                    &mut st,
                    req.last_event_id.as_deref(),
                    audio,
                ))
            }
            Route::List => {
                let mut order: Vec<&Conv> = st.convs.iter().filter(|c| !c.archived).collect();
                order.sort_by_key(|c| std::cmp::Reverse(c.talked_seq));
                ok(
                    200,
                    &Value::Array(order.iter().map(|c| st.conv_json(c)).collect()),
                )
            }
            Route::Agents => {
                let a = &st.agents;
                let agents: Vec<&String> = a.roster.iter().filter(|x| a.permitted(x)).collect();
                let default = a.permitted(&a.cascade).then_some(&a.cascade);
                ok(200, &json!({"agents": agents, "default": default}))
            }
            Route::ListGroups => ok(200, &json!({ "groups": st.groups })),
            Route::LinkPreview(raw) => {
                let url = percent_decode(&raw).unwrap_or_default();
                match st.links.iter().find(|(u, _)| *u == url) {
                    Some((_, "unavailable")) => detail(503, "unavailable"),
                    Some((_, state)) => ok(
                        200,
                        &json!({"kind": "pr", "repo": "o/r", "number": 1, "title": "t", "state": state}),
                    ),
                    None => HookReply::Plain {
                        status: 204,
                        body: Vec::new(),
                    },
                }
            }
            Route::CreateGroup => {
                let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
                let Some(name) = group_name(&body["name"]) else {
                    return Some(detail(422, "invalid_group_name"));
                };
                if !st.groups.contains(&name) {
                    if st.groups.len() >= GROUPS_CAP {
                        return Some(detail(409, "too_many_groups"));
                    }
                    st.groups.push(name);
                    st.groups_changed();
                }
                ok(201, &json!({ "groups": st.groups }))
            }
            Route::RenameGroup(_) | Route::DeleteGroup(_) if !st.admin => {
                detail(403, "missing_scope")
            }
            Route::RenameGroup(raw) => {
                let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
                let (Some(name), Some(to)) = (percent_decode(raw), group_name(&body["name"]))
                else {
                    return Some(detail(422, "invalid_group_name"));
                };
                let Some(ix) = st.groups.iter().position(|g| *g == name) else {
                    return Some(detail(404, "group_not_found"));
                };
                if to != name && st.groups.contains(&to) {
                    return Some(detail(409, "group_exists"));
                }
                st.groups[ix] = to.clone();
                for c in &mut st.convs {
                    if c.group.as_deref() == Some(name.as_str()) {
                        c.group = Some(to.clone());
                    }
                }
                st.groups_changed();
                ok(200, &json!({ "groups": st.groups }))
            }
            Route::DeleteGroup(raw) => {
                let Some(name) = percent_decode(raw) else {
                    return Some(detail(422, "invalid_group_name"));
                };
                let Some(ix) = st.groups.iter().position(|g| *g == name) else {
                    return Some(detail(404, "group_not_found"));
                };
                st.groups.remove(ix);
                for c in &mut st.convs {
                    if c.group.as_deref() == Some(name.as_str()) {
                        c.group = None;
                    }
                }
                st.groups_changed();
                ok(200, &json!({ "groups": st.groups }))
            }
            Route::SetGroup(id) => {
                let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
                if let Some(r) = body_error(&body, &["group"]) {
                    return Some(r);
                }
                let group = match &body["group"] {
                    Value::Null if body.get("group").is_some() => None,
                    v => match group_name(v) {
                        Some(g) => Some(g),
                        None => return Some(detail(422, "invalid_group_name")),
                    },
                };
                let Some(ix) = st.conv_ix(id) else {
                    return Some(detail(404, "Conversation not found"));
                };
                // No message yet: no OpenClaw session to patch.
                if st.convs[ix].turn_count == 0 && st.convs[ix].history.is_empty() {
                    return Some(detail(502, "orchestrator_error"));
                }
                if let Some(g) = &group
                    && !st.groups.contains(g)
                {
                    if st.groups.len() >= GROUPS_CAP {
                        return Some(detail(409, "too_many_groups"));
                    }
                    st.groups.push(g.clone());
                }
                st.convs[ix].group = group.clone();
                st.groups_changed();
                ok(200, &json!({ "group": group }))
            }
            Route::Create => {
                let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
                if let Some(r) = body_error(&body, &["agent", "message"]) {
                    return Some(r);
                }
                // `min_length=1`: FastAPI's list, before the handler runs.
                if body["message"] == "" {
                    return Some(invalid("message"));
                }
                let agent = match st.resolve_agent(&body) {
                    Ok(a) => a,
                    Err(r) => return Some(*r),
                };
                if let (Some(code), Some(_)) = (st.message_failure, body["message"].as_str()) {
                    return Some(detail(502, code));
                }
                let id = st.next_n("c");
                let ix = st.new_conv(id.clone(), &agent, None);
                let mut v = st.conv_json(&st.convs[ix]);
                if let Some(text) = body["message"].as_str() {
                    if text.trim().is_empty() {
                        return Some(detail(422, "empty_message"));
                    }
                    let (mid, sp) = st.send(ix, me, text, Vec::new());
                    v["message_id"] = json!(mid);
                    spawn = sp.then_some(id);
                }
                ok(201, &v)
            }
            Route::Get(id) => match st.conv_ix(id) {
                None => detail(404, "Conversation not found"),
                Some(ix) => {
                    let c = &st.convs[ix];
                    let mut v = st.conv_json(c);
                    v["turn"] = c.turn.as_ref().map_or(Value::Null, |t| {
                        let mut j = st.turn_json(t, id);
                        j["text"] = json!(t.text);
                        // 5.9: the turn's `turn_step`s so far; the mock runs no tools.
                        j["steps"] = json!([]);
                        j
                    });
                    v["pending"] = Value::Array(
                        c.queue
                            .iter()
                            .filter(|m| m.state == MsgState::Pending)
                            .map(|m| st.msg_json(m, id))
                            .collect(),
                    );
                    v["as_of"] = json!(st.last_id);
                    if st.cfg.open_with_messages
                        && let Some(n) = parse_query(query, "messages")
                        && let HookReply::Plain { body, .. } = history(c, &format!("limit={n}"))
                    {
                        let h: Value = serde_json::from_slice(&body).unwrap_or(Value::Null);
                        v["messages"] = h["messages"].clone();
                        v["has_more"] = h["has_more"].clone();
                    }
                    ok(200, &v)
                }
            },
            Route::Messages(id) => match st.conv_ix(id) {
                None => detail(404, "Conversation not found"),
                Some(ix) => history(&st.convs[ix], query),
            },
            Route::Post(id) => {
                let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
                let Some(ix) = st.conv_ix(id) else {
                    return Some(detail(404, "Conversation not found"));
                };
                if st.convs[ix].deleting {
                    return Some(detail(409, "conversation_deleting"));
                }
                if let Some(code) = st.message_failure {
                    return Some(detail(502, code));
                }
                let takes = ["text", "interrupt", "speak", "dictation_id", "attachments"];
                if let Some(r) = body_error(&body, &takes) {
                    return Some(r);
                }
                // `MessageCreate.dictation_id`: a string of 1..=64 chars (an id the person does
                // not own just pairs nothing: the 202 is the same).
                let dictation_id = match body.get("dictation_id") {
                    None | Some(Value::Null) => None,
                    Some(Value::String(s)) if (1..=64).contains(&s.chars().count()) => {
                        Some(s.clone())
                    }
                    Some(_) => return Some(invalid("dictation_id")),
                };
                let interrupt = match body.get("interrupt").map(lax_bool) {
                    None => false,
                    Some(Some(b)) => b,
                    Some(None) => return Some(invalid("interrupt")),
                };
                let files = match read_files(body.get("attachments")) {
                    Ok(f) => f,
                    Err(r) => return Some(*r),
                };
                // With files the text may be missing or empty (5.42).
                match body["text"].as_str().or((!files.is_empty()).then_some("")) {
                    Some(t) if !files.is_empty() => {
                        if interrupt {
                            st.interrupt(ix);
                        }
                        let (mid, sp) = st.send(ix, me, t, files);
                        spawn = sp.then(|| id.to_owned());
                        ok(202, &json!({ "message_id": mid }))
                    }
                    None if !body["text"].is_null() => invalid("text"),
                    None => detail(422, "empty_message"),
                    Some(t) if t.trim().is_empty() => detail(422, "empty_message"),
                    Some(t) => {
                        if interrupt {
                            st.interrupt(ix);
                        }
                        st.posted_dictation.push(dictation_id);
                        let (mid, sp) = st.send(ix, me, t, Vec::new());
                        spawn = sp.then(|| id.to_owned());
                        ok(202, &json!({ "message_id": mid }))
                    }
                }
            }
            // By the history's id or the live message's, as the gateway.
            Route::File(id, mid, i) => {
                let Some(ix) = st.conv_ix(id) else {
                    return Some(detail(404, "Conversation not found"));
                };
                let c = &st.convs[ix];
                let live = c.queue.iter().filter(|m| m.id == mid).map(|m| &m.files);
                let mine = |m: &&HistMsg| [&m.id, &m.run].contains(&&Some(mid.to_owned()));
                let past = c.history.iter().filter(mine);
                if let Some(m) = past.clone().find(|m| m.role == "assistant") {
                    return Some(reply_file(m, i.parse().unwrap_or(usize::MAX)));
                }
                let mut files = live.chain(past.map(|m| &m.files));
                let i: usize = i.parse().unwrap_or(usize::MAX);
                match files.next().and_then(|f| f.get(i)) {
                    None => detail(404, "attachment_not_found"),
                    Some(f) => HookReply::Plain {
                        status: 200,
                        body: f.data.clone(),
                    },
                }
            }
            Route::Withdraw(id, mid) => {
                let Some(ix) = st.conv_ix(id) else {
                    return Some(detail(404, "Conversation not found"));
                };
                let q = &mut st.convs[ix].queue;
                let pos = q
                    .iter()
                    .position(|m| m.id == mid && m.state == MsgState::Pending);
                match pos.and_then(|p| q.remove(p)) {
                    None => detail(404, "not_pending"),
                    Some(mut m) => {
                        m.state = MsgState::Withdrawn;
                        let ev = st.msg_json(&m, id);
                        st.publish(&ev);
                        HookReply::Plain {
                            status: 204,
                            body: Vec::new(),
                        }
                    }
                }
            }
            Route::Cancel(id) => {
                let Some(ix) = st.conv_ix(id) else {
                    return Some(detail(404, "Conversation not found"));
                };
                // 5.1 `CancelTurn | None`: no body, or `{"turn_id"?}` (1..=64 chars).
                let only = if req.body.is_empty() {
                    None
                } else {
                    let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
                    if let Some(r) = body_error(&body, &["turn_id"]) {
                        return Some(r);
                    }
                    match body.get("turn_id") {
                        None | Some(Value::Null) => None,
                        Some(Value::String(s)) if (1..=64).contains(&s.chars().count()) => {
                            Some(s.clone())
                        }
                        Some(_) => return Some(invalid("turn_id")),
                    }
                };
                let c = &mut st.convs[ix];
                let cancelled = if let Some(want) = only {
                    // Only THAT turn: if it is no longer the open one, nothing stops (not even
                    // the next pending message).
                    match c.turn.as_mut() {
                        Some(t) if t.id == want => {
                            t.reason = Some("cancelled");
                            t.cancel.cancel();
                            true
                        }
                        _ => false,
                    }
                } else if let Some(t) = c.turn.as_mut() {
                    t.reason = Some("cancelled");
                    t.cancel.cancel();
                    true
                } else if let Some(mut m) = c.queue.pop_front() {
                    // channel.py `cancel_head`: with no turn open, the first run that has not
                    // started (pending OR delivered) is withdrawn; no turn events follow.
                    m.state = MsgState::Withdrawn;
                    let ev = st.msg_json(&m, id);
                    st.publish(&ev);
                    true
                } else {
                    false
                };
                ok(200, &json!({ "cancelled": cancelled }))
            }
            Route::Speech(id, mid) => {
                let Some(ix) = st.conv_ix(id) else {
                    return Some(detail(404, "Conversation not found"));
                };
                let mut past = st.convs[ix].history.iter();
                match past.find(|m| m.id.as_deref() == Some(mid) && m.role == "assistant") {
                    None => detail(404, "message_not_found"),
                    // Only files.
                    Some(m) if m.text.trim().is_empty() => detail(422, "empty_message"),
                    Some(_) => st.cfg.speech(),
                }
            }
            Route::NoticeSpeech(id) if st.automations.has_notice(id) => st.cfg.speech(),
            Route::NoticeSpeech(_) => detail(404, "notice_not_found"),
            Route::Automations(call) => {
                let (now, ring) = (st.wall_ms(), st.cfg.ring_here);
                let done = st.automations.handle(call, &req.body, now, ring);
                for ev in &done.events {
                    st.publish(ev);
                }
                done.reply
            }
            Route::Me => ok(200, &st.me_json()),
            Route::Vocab(call) => {
                let (person, limit) = (st.cfg.person, st.cfg.vocabulary_write_limit);
                st.vocab.handle(call, &req.body, person, limit)
            }
            Route::ListApprovals => ok(
                200,
                &Value::Array(st.approvals.iter().map(Approval::requested).collect()),
            ),
            Route::ConvApprovals(id) => match st.conv_ix(id) {
                None => detail(404, "Conversation not found"),
                Some(_) => ok(
                    200,
                    &Value::Array(
                        st.approvals
                            .iter()
                            .filter(|a| a.conversation == id)
                            .map(Approval::requested)
                            .collect(),
                    ),
                ),
            },
            Route::Answer(id) => st.answer_approval(id, &req.body),

            Route::UpdateMe => {
                let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
                if let Some(r) = body_error(&body, &["notify_client_id"]) {
                    return Some(r);
                }
                match body.get("notify_client_id") {
                    None => {} // absent: no change (`exclude_unset`)
                    Some(Value::Null) => st.notify = None,
                    Some(Value::String(s)) => {
                        // `NotifyClientId`: stripped, 1..=64.
                        let s = s.trim();
                        if s.is_empty() || s.chars().count() > 64 {
                            return Some(invalid("notify_client_id"));
                        }
                        // `personal_device_ok`: one of the person's active personal devices.
                        // GUESSED: this device is the only one modelled.
                        if s != st.cfg.device_id {
                            return Some(detail(422, "invalid_notify_device"));
                        }
                        st.notify = Some(s.to_owned());
                    }
                    Some(_) => return Some(invalid("notify_client_id")),
                }
                ok(200, &st.me_json())
            }
        };
        drop(st);
        if let Some(c) = spawn {
            shared.spawn_driver(&c);
        }
        Some(reply)
    }
}

fn history(c: &Conv, query: &str) -> HookReply {
    let limit = parse_query(query, "limit")
        .and_then(|l| l.parse::<usize>().ok())
        .unwrap_or(200)
        .clamp(1, HISTORY_MAX);
    let all: Vec<&HistMsg> = c.history.iter().collect();
    let (end, has_more_before) = match parse_query(query, "before") {
        None => (all.len(), false),
        Some(b) => match all.iter().position(|m| m.id.as_deref() == Some(b.as_str())) {
            None => return detail(404, "message_not_found"),
            Some(i) => (i, false),
        },
    };
    let start = end.saturating_sub(limit);
    let msgs: Vec<Value> = all[start..end]
        .iter()
        .map(|m| {
            // 5.10.1: an assistant reply carries its `steps` (none here), a user's `null`.
            let steps = if m.role == "assistant" {
                json!([])
            } else {
                Value::Null
            };
            let files = match (&m.files[..], reply_files_json(m)) {
                ([], reply) if reply.is_empty() => Value::Null,
                ([], reply) => json!(reply),
                (files, _) => files_json(files),
            };
            json!({"id": m.id, "role": m.role, "text": m.text, "timestamp": null, "steps": steps, "attachments": files})
        })
        .collect();
    ok(
        200,
        &json!({
            "conversation_id": c.id,
            "messages": msgs,
            "has_more": has_more_before || start > 0,
        }),
    )
}

/// `events_routes.py::stream`: registers without awaiting, so nothing is lost between the replay
/// and the queue.
fn open_stream(
    shared: &Arc<Shared>,
    st: &mut State,
    last_event_id: Option<&str>,
    audio: bool,
) -> LiveStream {
    // Garbage cannot be resumed: -1 is below any floor (resync).
    let resume = last_event_id.map(|v| v.trim().parse::<i128>().unwrap_or(-1));
    // `RESUME_S`: a device with no stream for that long is closed and loses its buffer.
    if st.subs.is_empty() && st.idle_since.is_some_and(|t| t.elapsed() > RESUME) {
        st.forget();
    }
    st.idle_since = None;
    let (tx, rx) = mpsc::channel(QUEUE_MAX);
    let silent = Arc::new(AtomicBool::new(false));
    st.next_sub += 1;
    let sub_id = st.next_sub;
    st.subs.push(Sub {
        id: sub_id,
        tx,
        audio,
        silent: silent.clone(),
    });
    let ready = json!({"type": "ready", "protocol": 5, "device_id": st.cfg.device_id});
    let mut head = VecDeque::from(["retry: 1000\n\n".to_owned()]);
    let replay = resume.filter(|r| *r >= i128::from(st.floor) && *r <= i128::from(st.last_id));
    match (resume, replay) {
        (Some(r), Some(_)) => {
            head.push_back(sse(&ready, None)); // resumed: no id
            head.extend(
                st.ring
                    .iter()
                    .filter(|(id, _)| i128::from(*id) > r)
                    .map(|(_, l)| l.clone()),
            );
        }
        (resume, _) => {
            head.push_back(sse(&ready, Some(st.last_id)));
            if resume.is_some() {
                head.push_back(sse(&json!({"type": "resync"}), Some(st.last_id)));
            }
        }
    }
    let now = Instant::now();
    LiveStream {
        shared: Arc::downgrade(shared),
        sub_id,
        head,
        rx,
        deadline: now + st.cfg.stream_for,
        ping_every: st.cfg.ping_every,
        stream_for: st.cfg.stream_for,
        next_ping: now + st.cfg.ping_every,
        silent,
        ended: false,
    }
}
