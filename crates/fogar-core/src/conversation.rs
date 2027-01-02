//! The conversations as the agent knows them (S4 PR 4a): the [`Chat`] store, owned by the engine
//! task, and its projection into the bounded [`ConversationView`] the UI draws (spec S2,
//! Decision 3). Pure: every function mutates in place and says what changed, so the engine can
//! drive `watch::Sender::send_if_modified` without cloning.
//!
//! - **List** (`GET /conversations`): at most [`LIST_MAX`] items in the gateway's order. A
//!   `turn_start` of any conversation marks it running and moves it to the top; its `turn_end`
//!   clears the mark (Sito, 2026-11-27). `GET /conversations` has no running flag: the marks are
//!   the running turns kept for «Actividad» (`activity.rs`), bounded, and survive a refresh. An event of a conversation the list does not
//!   have asks for a refresh ([`Effect::refresh_list`]).
//! - **The open conversation**: `GET /conversations/{id}` (state + `as_of`), then
//!   `GET …/messages?limit=50` (history). Its events arriving meanwhile wait in a bounded
//!   [`Buffer`] (overflow: open again, [`Effect::reopen`]); after that only events with an SSE id
//!   `> as_of` apply. History ids are OpenClaw's and live `message` ids are run ids: they are
//!   never compared (gateway facts at 290efa0).
//! - **A turn finishing during the open** (GUESSED: the gateway promises no order between
//!   `turn_end` and `chat.history`): a turn whose `turn_end` arrived before the history reply is
//!   taken from history and its live copy (the state's `turn` or buffered events) is dropped; a
//!   turn that ends later stays live (the history fetched earlier lacks its reply). Likewise
//!   (GUESSED, one run at a time) a turn that STARTED before the history reply has its user
//!   message in history: the last delivered message before that `turn_start` is dropped. When its
//!   `turn_end` names a message (its own, or its files') that settles it: in this history or not.
//! - **The files of a reply** (`reply_attachments`) come in its `turn_end` and in the history, each
//!   with the message it is in. All of a message's are replaced at once, never paired; one on its
//!   way (`attachment_pending`) never replaces one that came. The engine reads the history again
//!   for those ([`Chat::files_waiting`]).
//! - **Creating with a message**: the gateway publishes the `message` before its `201`, so while
//!   a create is in flight the events of conversations nobody knows are kept (same bounds); the
//!   new conversation then opens live from its first event, without a re-fetch (it has no
//!   history yet). If that buffer overflowed it is opened like any other.
//! - Other conversations' events never keep text. A withdrawn message disappears (Sito).
//! - A message going `delivered` moves to the end: the gateway announces it right before that
//!   run's `turn_start` (`_open_run`), so each reply follows its own message.
//! - A text of mine whose post failed or got no answer stays as `Failed` (code `unknown` when
//!   it may have arrived); my own live `message` with the same text replaces it. Re-opening
//!   the same conversation keeps what is shown (failed texts included) until the history
//!   replaces it.
//!
//! Bounds: list ≤ [`LIST_MAX`]; open entries ≤ [`MAX_ENTRIES`] and ≤ `CONVERSATION_MAX_TEXT_BYTES`
//! of text (oldest first); buffers ≤ [`BUFFER_EVENTS`] / [`BUFFER_BYTES`]; gateway ids, codes and
//! names cut to [`ID_MAX_BYTES`], titles to [`TITLE_MAX_BYTES`]; names and titles lose control,
//! bidi and invisible characters (UI spoofing). `Debug` prints sizes, never text,
//! titles or names.

use fogar_ports::{
    audio::MicPermission,
    ipc::{
        ATTACHMENT_NAME_MAX_BYTES, ATTACHMENTS_MAX, AttachmentView, CONVERSATION_MAX_TEXT_BYTES,
        CONVERSATION_MAX_TURNS, ConversationList, ConversationSummary, ConversationView, ListState,
        MessageState, MessageView, Notice, OlderPage, ProgressKind, ReplyFileView, RunningTurn,
        TurnOutcome, TurnSource, TurnView, ViewEntry,
    },
};
use fogar_proto::{
    conversations::{Agents, Conversation, ConversationState, History, HistoryMessage, Role},
    events::{
        Attachment, ErrorEv, Event, MessageEv, MsgState, STEPS_MAX, TurnEndEv, TurnStartEv,
        TurnStepEv,
    },
    server::{ProgressPhase, TurnEndReason, TurnOrigin},
};
use std::collections::VecDeque;

use crate::{
    activity::Live,
    queues,
    steps::{self, StepEntry},
};

/// Longest gateway id, code or device name kept.
pub const ID_MAX_BYTES: usize = 128;
/// Longest conversation title kept in the list.
pub const TITLE_MAX_BYTES: usize = 256;
/// Conversations kept in the list.
pub const LIST_MAX: usize = 50;
/// Conversations left whose entries are kept, to show at once when opened again.
pub const RECENT_MAX: usize = 8;
/// Entries (messages + turns) of the open conversation: twenty exchanges.
pub const MAX_ENTRIES: usize = 2 * CONVERSATION_MAX_TURNS;
/// Events held while a conversation opens (or a create is in flight).
pub const BUFFER_EVENTS: usize = 256;
/// ... and their bytes (text + a fixed overhead per event).
pub const BUFFER_BYTES: usize = 64 * 1024;
/// History asked for when opening (PR 3 carry-over), and per older page.
pub const HISTORY_LIMIT: u16 = 50;

/// The next, smaller `limit` for an opening history that did not fit the read cap (#71: since
/// gateway 5.10.1 each reply carries its tool `steps`): 50 -> 10 -> 1 -> none (open without it).
pub fn smaller_history_limit(limit: u16) -> Option<u16> {
    match limit {
        11.. => Some(10),
        2..=10 => Some(1),
        _ => None,
    }
}
/// An older page's budget: each entry's text as escaped JSON plus [`OLDER_ENTRY_OVERHEAD`].
/// Well inside `MAX_FRAME_BYTES` (64 KiB), so the wire's own trim (which moves `next` along
/// with it) is only for the extreme.
pub const OLDER_PAGE_BYTES: usize = 48 * 1024;
/// What one page entry costs beyond its text (field names, state, its history id).
pub const OLDER_ENTRY_OVERHEAD: usize = 384;
// A quarter of the frame stays for the envelope and anything the overhead underestimates.
const _: () = assert!(OLDER_PAGE_BYTES <= fogar_ports::ipc::MAX_FRAME_BYTES * 3 / 4);
/// Agents kept from `GET /conversations/agents`, and the longest name (the gateway's
/// `AGENT_ID_PATTERN` allows 64).
pub const AGENTS_MAX: usize = 32;
pub const AGENT_MAX_BYTES: usize = 64;
/// The live line (a `transcription_partial`) as the view shows it.
pub const LIVE_MAX_BYTES: usize = 4 * 1024;

/// `s` cut to [`ID_MAX_BYTES`] at a char boundary (a gateway id as the store and the view keep
/// it; the playback gate follows turns by it).
pub(crate) fn bounded(s: &str) -> &str {
    cut(s, ID_MAX_BYTES)
}

/// `s` cut to `max` bytes at a char boundary.
pub(crate) fn cut(s: &str, max: usize) -> &str {
    if s.len() <= max {
        return s;
    }
    let mut n = max;
    while !s.is_char_boundary(n) {
        n -= 1;
    }
    &s[..n]
}

/// A gateway name or title as shown: no control, bidi or invisible characters, cut to `max`
/// bytes.
pub(crate) fn clean(s: &str, max: usize) -> String {
    if !s.chars().any(crate::discovery::spoofing) {
        return cut(s, max).to_owned();
    }
    let s: String = s
        .chars()
        .filter(|&c| !crate::discovery::spoofing(c))
        .collect();
    cut(&s, max).to_owned()
}

/// [`clean`]; `None` when nothing is left to show.
fn shown(s: &str, max: usize) -> Option<String> {
    Some(clean(s, max)).filter(|s| !s.trim().is_empty())
}

fn truncate(s: &mut String, max: usize) {
    let n = cut(s, max).len();
    s.truncate(n);
}

pub(crate) fn set<T: PartialEq>(slot: &mut T, v: T) -> bool {
    let changed = *slot != v;
    *slot = v;
    changed
}

/// [`set`] from a borrowed value: cloned into the slot's buffers only when it differs.
pub(crate) fn set_clone<T: PartialEq + Clone>(slot: &mut T, v: &T) -> bool {
    if slot == v {
        return false;
    }
    slot.clone_from(v);
    true
}

fn set_opt_str(slot: &mut Option<String>, v: Option<&str>) -> bool {
    if slot.as_deref() == v {
        return false;
    }
    *slot = v.map(str::to_owned);
    true
}

/// `slot` made `src` item by item: `write` updates one in place (`true` = changed), `new`
/// builds one. `true` = changed.
fn write_list<T, S>(
    slot: &mut Vec<T>,
    src: &[S],
    write: impl Fn(&S, &mut T) -> bool,
    new: impl Fn(&S) -> T,
) -> bool {
    let mut changed = slot.len() != src.len();
    slot.truncate(src.len());
    for (t, s) in slot.iter_mut().zip(src) {
        changed |= write(s, t);
    }
    let n = slot.len();
    slot.extend(src[n..].iter().map(new));
    changed
}

// ---- the store --------------------------------------------------------------------------

/// One conversation of the list. `Debug` hides the title (OpenClaw derives it from user text) and
/// the device's name (a person chose it).
#[derive(Clone, PartialEq, Eq, Default)]
pub struct ConvItem {
    pub id: String,
    pub title: Option<String>,
    /// Private to one person (`owner_user_id`), else the home's.
    pub private: bool,
    pub last_turn_at: Option<String>,
    /// A turn runs in it now (any device).
    pub running: bool,
    /// Its group, exactly as the gateway names it, when the agent shows that name
    /// (`groups::member`).
    pub group: Option<String>,
    /// The agent that answers in it, as [`set_agents`] names it.
    pub agent: Option<String>,
    /// The name of the device it was started from.
    pub device: Option<String>,
    /// Being deleted: it takes no message.
    pub deleting: bool,
}

impl std::fmt::Debug for ConvItem {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ConvItem")
            .field("id", &self.id)
            .field("title_bytes", &self.title.as_ref().map(String::len))
            .field("private", &self.private)
            .field("running", &self.running)
            .field("grouped", &self.group.is_some())
            .finish_non_exhaustive()
    }
}

/// Where a message is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MsgStatus {
    /// Waiting behind a running turn.
    Pending,
    /// Reached the agent.
    Delivered,
    /// From history.
    Past,
    /// Our `POST` failed (`MsgEntry::error_code` says why). With code `unknown` (no answer in
    /// time) it may have reached the gateway; any other code means it did not.
    Failed,
}

/// A person's message. `id` is the run id of a live message, empty for history and failures.
#[derive(Clone, PartialEq, Eq)]
pub struct MsgEntry {
    pub id: String,
    pub text: String,
    /// Sent by this device.
    pub mine: bool,
    /// The sending device's name (another device's message).
    pub from_name: Option<String>,
    pub status: MsgStatus,
    pub error_code: Option<String>,
    /// The history id (OpenClaw's) of a `Past` message: where an older page starts.
    pub hist_id: Option<String>,
    /// As the view shows them ([`attachments`]).
    pub attachments: Vec<AttachmentView>,
}

/// What a message carries, bounded and with names that are safe to show. One without its place
/// is left out: nobody could ask for it.
fn attachments(list: &[Attachment]) -> Vec<AttachmentView> {
    list.iter()
        .filter_map(|a| {
            Some(AttachmentView {
                index: a.index?,
                name: clean(&a.name, ATTACHMENT_NAME_MAX_BYTES),
                mime: clean(&a.mime, ATTACHMENT_NAME_MAX_BYTES),
                size: a.size.unwrap_or(0),
                width: a.width,
                height: a.height,
            })
        })
        .take(ATTACHMENTS_MAX)
        .collect()
}

/// What the attachments of a message cost a text budget: their texts and the JSON around them.
fn attachment_bytes(list: &[AttachmentView]) -> usize {
    list.iter()
        .map(|a| 96 + json_len(&a.name) + json_len(&a.mime))
        .sum()
}

/// A reply's file that is not there yet, one that did not come, and one nobody can ask for.
const FILE_PENDING: &str = "attachment_pending";
pub const FILE_NOT_DELIVERED: &str = "attachment_not_delivered";
const FILE_NOT_FOUND: &str = "attachment_not_found";

/// A history id kept only whole and usable in a path.
fn usable(id: &str) -> bool {
    bounded(id) == id && fogar_ports::gateway_http::PathId::new(id).is_some()
}

/// The shape of the gateway's codes: anything else is not shown, stored nor printed as one.
fn is_code(e: &str) -> bool {
    (1..=64).contains(&e.len())
        && e.bytes()
            .all(|b| matches!(b, b'a'..=b'z' | b'0'..=b'9' | b'_'))
}

/// The files of a reply, bounded and with names that are safe to show: of the history message
/// `message`, or of the ones they say. None is left out: one that cannot be asked for says so.
fn reply_files(list: &[Attachment], message: Option<&str>) -> Vec<ReplyFileView> {
    list.iter()
        .map(|a| {
            let id = message.or(a.message_id.as_deref()).filter(|i| usable(i));
            let error = a.error.as_deref();
            let error = error.map(|e| if is_code(e) { e } else { FILE_NOT_DELIVERED });
            let lost = a.index.is_none() || id.is_none();
            ReplyFileView {
                message_id: id.map(str::to_owned),
                index: a.index,
                name: clean(&a.name, ATTACHMENT_NAME_MAX_BYTES),
                mime: clean(&a.mime, ATTACHMENT_NAME_MAX_BYTES),
                size: a.size.unwrap_or(0),
                width: a.width,
                height: a.height,
                error: error.or(lost.then_some(FILE_NOT_FOUND)).map(str::to_owned),
            }
        })
        .collect()
}

/// A file of an event that is on its way.
pub fn on_its_way(a: &Attachment) -> bool {
    a.error.as_deref() == Some(FILE_PENDING)
}

fn is_pending(f: &ReplyFileView) -> bool {
    f.error.as_deref() == Some(FILE_PENDING)
}

/// The files of a turn the view shows, and how many it leaves out.
fn shown_files(files: &[ReplyFileView]) -> (&[ReplyFileView], u32) {
    let (shown, rest) = files.split_at(files.len().min(ATTACHMENTS_MAX));
    (shown, u32::try_from(rest.len()).unwrap_or(u32::MAX))
}

/// What the files of a turn cost a text budget: the ones the view shows, with the JSON around them.
fn files_bytes(files: &[ReplyFileView]) -> usize {
    let text = |s: &Option<String>| s.as_ref().map_or(0, |s| json_len(s));
    shown_files(files)
        .0
        .iter()
        .map(|f| 160 + json_len(&f.name) + json_len(&f.mime) + text(&f.message_id) + text(&f.error))
        .sum()
}

/// `new` in `files`: all the files of each message it brings, in the place of those it had. Ones
/// on their way never replace the ones that came. At most [`STEPS_MAX`]. `true` = changed.
fn put_files(files: &mut Vec<ReplyFileView>, mut new: Vec<ReplyFileView>) -> bool {
    let mut changed = false;
    while let Some(id) = new.first().map(|f| f.message_id.clone()) {
        let (group, rest): (Vec<_>, Vec<_>) = new.into_iter().partition(|f| f.message_id == id);
        new = rest;
        let had: Vec<_> = files.iter().filter(|f| f.message_id == id).collect();
        if had.iter().copied().eq(&group)
            || (group.iter().any(is_pending)
                && !had.is_empty()
                && !had.iter().any(|f| is_pending(f)))
        {
            continue;
        }
        let at = files
            .iter()
            .position(|f| f.message_id == id)
            .unwrap_or(files.len());
        files.retain(|f| f.message_id != id);
        files.splice(at..at, group);
        files.truncate(STEPS_MAX);
        changed = true;
    }
    changed
}

impl std::fmt::Debug for MsgEntry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("MsgEntry")
            .field("id", &self.id)
            .field("text_bytes", &self.text.len())
            .field("mine", &self.mine)
            .field("from_name_bytes", &self.from_name.as_ref().map(String::len))
            .field("status", &self.status)
            .field("error_code", &self.error_code)
            .field("attachments", &self.attachments)
            .finish()
    }
}

/// A turn of the agent. `turn_id` is empty for history.
#[derive(Clone, PartialEq, Eq)]
pub struct TurnEntry {
    pub turn_id: String,
    /// Started by a push (the agent spoke first), else by a person's message.
    pub push: bool,
    /// Who started it (a person's turn), as `turn_start.by` names them.
    pub by_name: Option<String>,
    pub by_self: bool,
    pub reply: String,
    pub progress: Option<ProgressKind>,
    pub tool: Option<String>,
    /// `None` while it runs.
    pub outcome: Option<TurnOutcome>,
    pub error_code: Option<String>,
    /// The history id of a reply from history.
    pub hist_id: Option<String>,
    /// Its steps (tool calls), at most `queues::TURN_STEPS` (`steps.rs`).
    pub steps: Vec<StepEntry>,
    /// Every file of the reply (at most `fogar_proto::events::STEPS_MAX`, as decoded): the view
    /// shows the first ones ([`shown_files`]).
    pub files: Vec<ReplyFileView>,
}

impl std::fmt::Debug for TurnEntry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TurnEntry")
            .field("turn_id", &self.turn_id)
            .field("push", &self.push)
            .field("by_name_bytes", &self.by_name.as_ref().map(String::len))
            .field("by_self", &self.by_self)
            .field("reply_bytes", &self.reply.len())
            .field("progress", &self.progress)
            .field("outcome", &self.outcome)
            .field("steps", &self.steps)
            .field("files", &self.files)
            .finish_non_exhaustive()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Entry {
    Msg(MsgEntry),
    Turn(TurnEntry),
}

impl Entry {
    /// What it costs the view's text budget: its text plus its files and step headers.
    fn text_len(&self) -> usize {
        match self {
            Entry::Msg(m) => m.text.len() + attachment_bytes(&m.attachments),
            Entry::Turn(t) => t.reply.len() + steps::shown(&t.steps).1 + files_bytes(&t.files),
        }
    }
    /// Its text, and what its steps and files leave of the text budget.
    fn text_mut(&mut self) -> (&mut String, usize) {
        match self {
            Entry::Msg(m) => {
                let a = attachment_bytes(&m.attachments);
                (&mut m.text, CONVERSATION_MAX_TEXT_BYTES.saturating_sub(a))
            }
            Entry::Turn(t) => {
                let s = steps::shown(&t.steps).1 + files_bytes(&t.files);
                (&mut t.reply, CONVERSATION_MAX_TEXT_BYTES.saturating_sub(s))
            }
        }
    }
}

/// Events held while their conversation opens. Overflow drops them all (memory is freed) and
/// the conversation is opened again.
#[derive(Clone, PartialEq, Eq, Default)]
pub struct Buffer {
    evs: Vec<(Option<u64>, Event)>,
    bytes: usize,
    overflowed: bool,
}

impl std::fmt::Debug for Buffer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Buffer")
            .field("events", &self.evs.len())
            .field("bytes", &self.bytes)
            .field("overflowed", &self.overflowed)
            .finish()
    }
}

/// Bytes an event holds (its texts plus a fixed overhead).
fn ev_bytes(ev: &Event) -> usize {
    64 + match ev {
        Event::Message(m) => {
            m.text.len()
                + m.from.name.as_ref().map_or(0, String::len)
                + files_ev_bytes(&m.attachments)
        }
        Event::TurnEnd(t) => files_ev_bytes(&t.attachments),
        Event::Token(t) => t.text.len(),
        Event::TurnStart(t) => {
            t.text.as_ref().map_or(0, String::len)
                + t.steps.iter().map(step_ev_bytes).sum::<usize>()
        }
        Event::TurnStep(s) => step_ev_bytes(s),
        _ => 0,
    }
}

fn files_ev_bytes(files: &[Attachment]) -> usize {
    let text = |s: &Option<String>| s.as_ref().map_or(0, String::len);
    files
        .iter()
        .map(|a| 96 + a.name.len() + a.mime.len() + text(&a.message_id) + text(&a.error))
        .sum()
}

/// Its texts and ids (the ids are not cut at ingest: a long one is charged what it holds).
fn step_ev_bytes(s: &TurnStepEv) -> usize {
    [&s.detail, &s.input, &s.output, &s.conversation]
        .into_iter()
        .map(|t| t.as_ref().map_or(0, String::len))
        .sum::<usize>()
        + s.turn_id.len()
}

impl Buffer {
    /// Holds `ev`, charged `n` bytes. `true` when this push overflowed it (the first time only).
    fn push(&mut self, id: Option<u64>, ev: Event, n: usize) -> bool {
        if self.overflowed {
            return false;
        }
        if self.evs.len() >= BUFFER_EVENTS || self.bytes + n > BUFFER_BYTES {
            self.evs = Vec::new();
            self.bytes = 0;
            self.overflowed = true;
            return true;
        }
        self.bytes += n;
        self.evs.push((id, ev));
        false
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Phase {
    /// `GET /conversations/{id}` in flight.
    State { buf: Buffer },
    /// `GET …/messages` in flight; the state arrived.
    History {
        as_of: u64,
        turn: Option<Box<TurnEntry>>,
        pending: Vec<MsgEntry>,
        buf: Buffer,
    },
    /// Events apply as they come (those with an id `<= as_of` are already included).
    Live { as_of: u64 },
}

/// The conversation on screen.
#[derive(Clone, PartialEq, Eq)]
pub struct OpenConv {
    pub id: String,
    /// Oldest first.
    pub entries: Vec<Entry>,
    phase: Phase,
    /// The last try to open it failed (another one follows); until its history comes.
    failed: bool,
    /// There is older history than the view shows (the gateway said so, or the view's bounds
    /// left history out). Paging itself is stateless: the app holds its cursor.
    has_older: bool,
}

impl std::fmt::Debug for OpenConv {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OpenConv")
            .field("id", &self.id)
            .field("entries", &self.entries)
            .field("phase", &self.phase)
            .field("failed", &self.failed)
            .field("has_older", &self.has_older)
            .finish()
    }
}

impl OpenConv {
    /// The state and history arrived: events apply live.
    pub fn is_live(&self) -> bool {
        matches!(self.phase, Phase::Live { .. })
    }
}

/// What an update asks of the engine.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Effect {
    /// The open conversation changed (publish the view).
    pub view: bool,
    /// The list changed.
    pub list: bool,
    /// An event named a conversation the list does not have.
    pub refresh_list: bool,
    /// The open buffer overflowed: open the conversation again.
    pub reopen: bool,
}

/// The store: the list, the open conversation, and what waits for a create.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Chat {
    pub list: Vec<ConvItem>,
    /// Whether `list` is what the gateway has (a failed read is not an empty list).
    pub list_state: ListState,
    pub open: Option<OpenConv>,
    /// What the conversations left last showed, newest last (≤ [`RECENT_MAX`]). Only in memory;
    /// a sign-out forgets it.
    recent: Vec<OpenConv>,
    /// The turn running in each conversation, newest last (≤ `queues::ACTIVITY_TURNS`).
    running: VecDeque<Live>,
    /// Moves whenever `running` does, so a token costs no comparison.
    activity_rev: u64,
    /// Events of unknown conversations while a `POST /conversations` is in flight.
    creating: Option<Buffer>,
    /// The list's ids when that create started (≤ `LIST_MAX`).
    known_at_create: Vec<String>,
    /// The text of a create that failed, shown while nothing is open (at most one entry).
    unsent: Vec<Entry>,
}

fn conv_of(ev: &Event) -> Option<&str> {
    match ev {
        Event::Message(m) => m.conversation.as_deref(),
        Event::TurnStart(t) => t.conversation.as_deref(),
        Event::Token(t) => t.conversation.as_deref(),
        Event::TurnProgress(p) => p.conversation.as_deref(),
        Event::TurnStep(s) => s.conversation.as_deref(),
        Event::Error(e) => e.conversation.as_deref(),
        Event::TurnEnd(t) => t.conversation.as_deref(),
        // Approvals never reach the store: the engine takes them first (PR 2); neither does what
        // the gateway learned of the vocabulary.
        Event::Ready { .. }
        | Event::Resync
        | Event::ToolCall
        | Event::Audio
        | Event::VocabularyLearned(_)
        | Event::ConversationGroups
        | Event::ConversationsChanged
        | Event::ConversationDeleted { .. }
        | Event::Notice
        | Event::NoticeSeen { .. }
        | Event::AutomationsChanged
        | Event::ApprovalRequested(_)
        | Event::ApprovalResolved(_)
        | Event::Unknown => None,
    }
}

fn turn_id_of(ev: &Event) -> Option<&str> {
    match ev {
        Event::TurnStart(t) => Some(&t.turn_id),
        Event::Token(t) => Some(&t.turn_id),
        Event::TurnProgress(p) => Some(&p.turn_id),
        Event::TurnStep(s) => Some(&s.turn_id),
        Event::Error(e) => e.turn_id.as_deref(),
        Event::TurnEnd(t) => Some(&t.turn_id),
        _ => None,
    }
}

fn msg_entry(m: &MessageEv) -> MsgEntry {
    MsgEntry {
        id: bounded(&m.id).to_owned(),
        text: m.text.clone(),
        mine: m.from.self_,
        from_name: m.from.name.as_deref().map(|n| clean(n, ID_MAX_BYTES)),
        status: match m.state {
            MsgState::Pending => MsgStatus::Pending,
            _ => MsgStatus::Delivered,
        },
        error_code: None,
        hist_id: None,
        attachments: attachments(&m.attachments),
    }
}

fn turn_entry(t: &TurnStartEv) -> TurnEntry {
    let reply = t.text.clone().unwrap_or_default();
    TurnEntry {
        steps: steps::from_snapshot(&t.steps, &reply),
        turn_id: bounded(&t.turn_id).to_owned(),
        push: t.origin == Some(TurnOrigin::Push),
        by_name: t.by.as_ref().map(|b| clean(&b.name, ID_MAX_BYTES)),
        by_self: t.by.as_ref().is_some_and(|b| b.self_),
        reply,
        progress: None,
        tool: None,
        outcome: None,
        error_code: None,
        hist_id: None,
        files: Vec::new(),
    }
}

/// A history message as the store keeps it (`None`: not a person's or the agent's).
fn hist_entry(m: HistoryMessage) -> Option<Entry> {
    let hist_id = m.id.as_deref().map(|i| bounded(i).to_owned());
    match m.role {
        Role::User => Some(Entry::Msg(MsgEntry {
            id: String::new(),
            text: m.text,
            mine: false,
            from_name: None,
            status: MsgStatus::Past,
            error_code: None,
            hist_id,
            attachments: attachments(&m.attachments),
        })),
        Role::Assistant => Some(Entry::Turn(TurnEntry {
            steps: steps::from_history(m.steps),
            turn_id: String::new(),
            push: false,
            by_name: None,
            by_self: false,
            reply: m.text,
            progress: None,
            tool: None,
            outcome: Some(TurnOutcome::Done),
            error_code: None,
            // The whole id: cut, it would name another message.
            files: reply_files(&m.attachments, m.id.as_deref()),
            hist_id,
        })),
        Role::Other => None,
    }
}

impl Entry {
    /// From history (not live, not a failed post of mine).
    fn is_history(&self) -> bool {
        match self {
            Entry::Msg(m) => m.status == MsgStatus::Past,
            Entry::Turn(t) => t.turn_id.is_empty(),
        }
    }
    fn hist_id(&self) -> Option<&str> {
        match self {
            Entry::Msg(m) => m.hist_id.as_deref(),
            Entry::Turn(t) => t.hist_id.as_deref(),
        }
    }
}

fn history_count(entries: &[Entry]) -> usize {
    entries.iter().filter(|e| e.is_history()).count()
}

/// The history id of the oldest history entry (history always comes first): older pages start
/// before it. `None` when it has none (live only, or OpenClaw's `id: null`).
fn older_from(entries: &[Entry]) -> Option<&str> {
    entries
        .iter()
        .find(|e| e.is_history())
        .and_then(Entry::hist_id)
}

/// Bytes `s` takes as a JSON string (serde_json's escaping), quotes included.
fn json_len(s: &str) -> usize {
    2 + s
        .chars()
        .map(|c| match c {
            '"' | '\\' | '\n' | '\r' | '\t' | '\u{8}' | '\u{c}' => 2,
            c if c < ' ' => 6,
            c => c.len_utf8(),
        })
        .sum::<usize>()
}

/// One older page (`LoadOlder`), cut by the agent itself to [`OLDER_PAGE_BYTES`] (each entry
/// charged its escaped text plus [`OLDER_ENTRY_OVERHEAD`]) so the frame rarely needs the
/// wire's own trim. The newest of the reply are kept; `has_more` is set when any was left out,
/// and then `next` is the history id of the oldest message SENT (`None`: it has none).
pub fn older_page(conv: &str, h: History) -> OlderPage {
    let mut msgs = h.messages;
    let mut has_more = h.has_more;
    let extra = msgs.len().saturating_sub(usize::from(HISTORY_LIMIT));
    msgs.drain(..extra);
    let (mut used, mut keep) = (0, 0);
    // shortcut: an older page's steps come without their texts (the agent keeps no pages, so
    // `StepIo` cannot serve them); serve them if people unfold old steps often.
    for m in &mut msgs {
        for st in &mut m.steps {
            st.input = None;
            st.output = None;
        }
    }
    for m in msgs.iter().rev() {
        let c = json_len(&m.text)
            + OLDER_ENTRY_OVERHEAD
            + older_steps_bytes(m)
            + match m.role {
                Role::Assistant => files_bytes(&reply_files(&m.attachments, m.id.as_deref())),
                _ => attachment_bytes(&attachments(&m.attachments)),
            };
        if keep > 0 && used + c > OLDER_PAGE_BYTES {
            break;
        }
        used += c;
        keep += 1;
    }
    let cut = msgs.len() - keep;
    msgs.drain(..cut);
    has_more |= extra + cut > 0;
    // A single message over the whole budget: its text is cut (6 bytes per char at worst).
    if used > OLDER_PAGE_BYTES
        && let Some(m) = msgs.first_mut()
    {
        truncate(
            &mut m.text,
            (OLDER_PAGE_BYTES - OLDER_ENTRY_OVERHEAD - 2) / 6,
        );
    }
    let mut page = OlderPage::default();
    page.next = msgs
        .first()
        .filter(|_| has_more)
        .and_then(|m| m.id.as_deref())
        .map(|i| bounded(i).to_owned());
    page.conversation = bounded(conv).to_owned();
    page.entries = msgs
        .into_iter()
        .filter_map(hist_entry)
        .map(|e| view_entry(&e))
        .collect();
    page.has_more = has_more;
    page
}

/// What a history message's step headers cost an older page.
fn older_steps_bytes(m: &HistoryMessage) -> usize {
    m.steps
        .iter()
        .take(crate::queues::TURN_STEPS)
        .map(|s| {
            96 + s.name.as_ref().map_or(0, String::len)
                + s.detail.as_ref().map_or(0, |d| {
                    json_len(d).min(6 * fogar_ports::ipc::STEP_DETAIL_VIEW_MAX_BYTES)
                })
        })
        .sum::<usize>()
        // The view shows at most this much of one turn's headers.
        .min(crate::queues::STEPS_VIEW_BYTES)
}

fn outcome(r: Option<TurnEndReason>) -> TurnOutcome {
    match r {
        None | Some(TurnEndReason::Done) => TurnOutcome::Done,
        Some(TurnEndReason::Error) => TurnOutcome::Error,
        Some(TurnEndReason::Cancelled) => TurnOutcome::Cancelled,
        Some(TurnEndReason::Interrupted) => TurnOutcome::Interrupted,
        Some(TurnEndReason::Replaced) => TurnOutcome::Replaced,
        Some(TurnEndReason::Timeout) => TurnOutcome::Timeout,
        Some(TurnEndReason::Closed) => TurnOutcome::Closed,
    }
}

fn progress(p: ProgressPhase) -> ProgressKind {
    match p {
        ProgressPhase::Preparing => ProgressKind::Preparing,
        ProgressPhase::Thinking => ProgressKind::Thinking,
        ProgressPhase::Tool => ProgressKind::Tool,
        ProgressPhase::Working => ProgressKind::Working,
    }
}

fn text_bytes(entries: &[Entry]) -> usize {
    entries.iter().map(Entry::text_len).sum()
}

/// Drops the oldest entries until both bounds hold; a single entry over the text bound is cut.
fn trim(entries: &mut Vec<Entry>) {
    let excess = entries.len().saturating_sub(MAX_ENTRIES);
    entries.drain(..excess);
    let mut total = text_bytes(entries);
    let mut drop = 0;
    while entries.len() - drop > 1 && total > CONVERSATION_MAX_TEXT_BYTES {
        total -= entries[drop].text_len();
        drop += 1;
    }
    entries.drain(..drop);
    if let Some(e) = entries.first_mut() {
        let (text, room) = e.text_mut();
        truncate(text, room);
    }
}

/// The step texts of the open conversation stay within `queues::STEPS_TEXT_BYTES`.
fn shed_step_texts(entries: &mut [Entry]) {
    steps::shed(entries.iter_mut().filter_map(|e| match e {
        Entry::Turn(t) => Some(&mut t.steps),
        Entry::Msg(_) => None,
    }));
}

/// The running turn with this id; never matches an empty id.
fn open_turn<'a>(entries: &'a mut [Entry], id: &str) -> Option<&'a mut TurnEntry> {
    if id.is_empty() {
        return None;
    }
    let id = bounded(id);
    entries.iter_mut().rev().find_map(|e| match e {
        Entry::Turn(t) if t.turn_id == id && t.outcome.is_none() => Some(t),
        _ => None,
    })
}

fn end(t: &mut TurnEntry, o: TurnOutcome) {
    t.outcome = Some(o);
    t.progress = None;
    t.tool = None;
}

/// OpenClaw's `steer` folds a waiting message into the running turn: the gateway announces it
/// `delivered` with that turn still open (`_absorb`) and the reply goes on inside the same turn.
/// History keeps it as reply, message, reply; so does the view: on the turn's next token or
/// progress after such a message, the part before it ends and the rest goes in a new row (same
/// `turn_id`) below the message. Only a delivered message splits: a pending one stays below.
/// `true` = split.
fn split_after_delivered(entries: &mut Vec<Entry>, id: &str) -> bool {
    if id.is_empty() {
        return false;
    }
    let id = bounded(id);
    let Some(i) = entries
        .iter()
        .rposition(|e| matches!(e, Entry::Turn(t) if t.turn_id == id && t.outcome.is_none()))
    else {
        return false;
    };
    let absorbed = entries[i + 1..]
        .iter()
        .any(|e| matches!(e, Entry::Msg(m) if m.status == MsgStatus::Delivered));
    if !absorbed {
        return false;
    }
    let Entry::Turn(t) = &mut entries[i] else {
        return false;
    };
    // Its steps so far go to the top of the rest (they happened before the text that follows),
    // where the next ones arrive: as the gateway's panel does.
    let mut moved = std::mem::take(&mut t.steps);
    for s in &mut moved {
        s.at = 0;
    }
    let rest = TurnEntry {
        steps: moved,
        turn_id: t.turn_id.clone(),
        push: t.push,
        by_name: t.by_name.clone(),
        by_self: t.by_self,
        reply: String::new(),
        progress: None,
        tool: None,
        outcome: None,
        error_code: None,
        hist_id: None,
        files: Vec::new(),
    };
    end(t, TurnOutcome::Done);
    entries.push(Entry::Turn(rest));
    true
}

/// A split part still empty when its turn ends or is replaced was no steer: the message was
/// delivered for a new run («Enviar ya», another device) and a late event of the old run split
/// it (review #55 M1, M1b). The empty part goes and the part before it is open again, so the
/// end, the replacement or the error lands on the row that has the text (and its `hist_id`).
/// Only a real split is undone: the part before ended `Done` by the split, without a history id,
/// with a delivered message between (N1). `id` `None`: whichever turn is open.
fn unsplit_empty(entries: &mut Vec<Entry>, id: Option<&str>) {
    let id = id.map(bounded);
    let Some(i) = entries.iter().rposition(|e| {
        matches!(e, Entry::Turn(t) if t.outcome.is_none() && !t.turn_id.is_empty()
            && t.reply.is_empty() && id.is_none_or(|id| t.turn_id == id))
    }) else {
        return;
    };
    let Entry::Turn(open) = &entries[i] else {
        return;
    };
    let id = open.turn_id.clone();
    let Some(j) = entries[..i]
        .iter()
        .rposition(|e| matches!(e, Entry::Turn(t) if t.turn_id == id))
    else {
        return;
    };
    let split = matches!(&entries[j], Entry::Turn(t)
        if t.outcome == Some(TurnOutcome::Done) && t.hist_id.is_none())
        && entries[j + 1..i]
            .iter()
            .any(|e| matches!(e, Entry::Msg(m) if m.status == MsgStatus::Delivered));
    if split {
        let gone = entries.remove(i);
        if let Entry::Turn(t) = &mut entries[j] {
            t.outcome = None;
            // The steps the split moved go back, after its text.
            if let Entry::Turn(g) = gone {
                let at = steps::utf16_len(&t.reply);
                t.steps.extend(g.steps.into_iter().map(|mut s| {
                    s.at = at;
                    s
                }));
            }
        }
    }
}

/// Applies one live event of the open conversation. `true` = changed.
fn apply(entries: &mut Vec<Entry>, ev: &Event) -> bool {
    // A token that splits nothing moves no step and adds no step text.
    let mut steps_same = false;
    let changed = match ev {
        Event::Message(m) => {
            let id = bounded(&m.id);
            let at = (!id.is_empty())
                .then(|| {
                    entries
                        .iter()
                        .position(|e| matches!(e, Entry::Msg(x) if x.id == id))
                })
                .flatten();
            match (at, m.state) {
                (Some(i), MsgState::Withdrawn) => {
                    entries.remove(i);
                    true
                }
                (None, MsgState::Withdrawn) => false,
                (Some(i), MsgState::Pending) => match &mut entries[i] {
                    Entry::Msg(x) => set(&mut x.status, MsgStatus::Pending),
                    Entry::Turn(_) => false,
                },
                (Some(i), MsgState::Delivered) => {
                    // The gateway announces `delivered` right before that run's `turn_start`
                    // (`_open_run`): the message moves to the end, so its reply follows it.
                    let mut e = entries.remove(i);
                    if let Entry::Msg(x) = &mut e {
                        x.status = MsgStatus::Delivered;
                    }
                    entries.push(e);
                    true
                }
                (Some(_), _) => false,
                (None, _) => {
                    // My own text whose post failed or timed out (it may have reached the
                    // gateway after all): the live message replaces it.
                    if m.from.self_
                        && let Some(i) = entries.iter().position(|e| {
                            matches!(e, Entry::Msg(x)
                                if x.status == MsgStatus::Failed && x.mine && x.text == m.text)
                        })
                    {
                        entries.remove(i);
                    }
                    entries.push(Entry::Msg(msg_entry(m)));
                    true
                }
            }
        }
        Event::TurnStart(ts) => {
            let id = bounded(&ts.turn_id);
            let known = entries
                .iter()
                .any(|e| matches!(e, Entry::Turn(t) if !id.is_empty() && t.turn_id == id));
            if known {
                return false;
            }
            unsplit_empty(entries, None);
            // One turn runs at a time: one left without its turn_end was replaced.
            for e in entries.iter_mut() {
                if let Entry::Turn(t) = e
                    && t.outcome.is_none()
                    && !t.turn_id.is_empty()
                {
                    end(t, TurnOutcome::Replaced);
                }
            }
            entries.push(Entry::Turn(turn_entry(ts)));
            true
        }
        Event::Token(tok) => {
            steps_same = !split_after_delivered(entries, &tok.turn_id);
            if open_turn(entries, &tok.turn_id).is_none() {
                if tok.turn_id.is_empty() {
                    return false;
                }
                // Joined mid-turn (the state came before its turn_start was kept).
                let mut t = turn_entry(&TurnStartEv {
                    turn_id: tok.turn_id.clone(),
                    conversation: None,
                    origin: None,
                    by: None,
                    text: None,
                    steps: Vec::new(),
                });
                t.push = false;
                entries.push(Entry::Turn(t));
            }
            match open_turn(entries, &tok.turn_id) {
                Some(t) => {
                    t.reply.push_str(&tok.text);
                    t.progress = None;
                    t.tool = None;
                    true
                }
                None => false,
            }
        }
        Event::TurnProgress(p) => {
            let split = split_after_delivered(entries, &p.turn_id);
            match open_turn(entries, &p.turn_id) {
                Some(t) => {
                    split
                        | set(&mut t.progress, Some(progress(p.phase)))
                        | set(&mut t.tool, p.tool.clone())
                }
                None => split,
            }
        }
        Event::TurnStep(s) => {
            let split = split_after_delivered(entries, &s.turn_id);
            let changed = match open_turn(entries, &s.turn_id) {
                Some(t) => steps::apply(&mut t.steps, s, &t.reply),
                None => false,
            };
            split | changed
        }
        Event::TurnEnd(te) => {
            unsplit_empty(entries, Some(&te.turn_id));
            turn_end(entries, te)
        }
        Event::Error(e) => {
            if let Some(id) = e.turn_id.as_deref() {
                unsplit_empty(entries, Some(id));
            }
            turn_error(entries, e)
        }
        _ => false,
    };
    if changed {
        trim(entries);
        // Every path that adds steps (a live turn_start's too) stays within the text budget.
        // The texts were already within it when the steps did not change (trim only drops).
        if !steps_same {
            shed_step_texts(entries);
        }
    }
    changed
}

/// The history row of the reply `id`.
fn history_row(entries: &[Entry], id: &str) -> Option<usize> {
    entries.iter().position(
        |e| matches!(e, Entry::Turn(t) if t.turn_id.is_empty() && t.hist_id.as_deref() == Some(id)),
    )
}

/// The files of `te` whose message is a history row go to it. The others come back, with the last
/// row of the history that `te` names.
fn files_to_history(
    entries: &mut [Entry],
    te: &TurnEndEv,
) -> (bool, Vec<ReplyFileView>, Option<usize>) {
    let mut last = te
        .message_id
        .as_deref()
        .and_then(|m| history_row(entries, m));
    let (mut changed, mut rest) = (false, Vec::new());
    let mut files = reply_files(&te.attachments, None);
    while let Some(id) = files.first().map(|f| f.message_id.clone()) {
        let (group, others): (Vec<_>, Vec<_>) = files.into_iter().partition(|f| f.message_id == id);
        files = others;
        let row = id.and_then(|id| history_row(entries, &id));
        match row.map(|i| (i, &mut entries[i])) {
            Some((i, Entry::Turn(t))) => {
                changed |= put_files(&mut t.files, group);
                last = last.max(Some(i));
            }
            _ => rest.extend(group),
        }
    }
    (changed, rest, last)
}

/// A turn ended: its row gets its outcome, its history id and its files. A history read while the
/// gateway waited for a file (up to 2 s) may have the reply already: then the live row goes.
fn turn_end(entries: &mut Vec<Entry>, te: &TurnEndEv) -> bool {
    let (changed, rest, past) = files_to_history(entries, te);
    let id = bounded(&te.turn_id);
    let live = entries
        .iter()
        .rposition(|e| matches!(e, Entry::Turn(t) if !id.is_empty() && t.turn_id == id));
    let reply = |i: usize| match &entries[i] {
        Entry::Turn(t) => t.reply.trim(),
        Entry::Msg(_) => "",
    };
    let twice = match (live, past) {
        (None, _) => true,
        (Some(_), None) => false,
        // Not one an `error` ended: that row says why.
        (Some(i), Some(p)) => {
            matches!(&entries[i], Entry::Turn(t) if t.outcome.is_none())
                && match &te.message_id {
                    Some(m) => history_row(entries, m).is_some(),
                    // Its text may be in another message than its file: any after the person's.
                    None => {
                        let said = |e: &Entry| e.is_history() && matches!(e, Entry::Msg(_));
                        let from = entries[..p].iter().rposition(said).map_or(0, |u| u + 1);
                        reply(i).is_empty()
                            || (from..i).any(|r| entries[r].is_history() && reply(r) == reply(i))
                    }
                }
        }
    };
    if twice {
        entries.retain(|e| !matches!(e, Entry::Turn(t) if !id.is_empty() && t.turn_id == id));
        return match past.and_then(|p| entries.get_mut(p)) {
            Some(Entry::Turn(t)) => {
                put_files(&mut t.files, rest) | set(&mut t.outcome, Some(outcome(te.reason)))
            }
            _ => false,
        } | changed
            | live.is_some();
    }
    let Some(Entry::Turn(t)) = live.and_then(|i| entries.get_mut(i)) else {
        return changed;
    };
    let ends = t.outcome.is_none();
    if ends {
        end(t, outcome(te.reason));
        // Gateway 5.1.2: the reply's history id. Only files: the message of the last one.
        t.hist_id = te
            .message_id
            .as_deref()
            .or_else(|| {
                let last = rest.last().filter(|_| t.reply.trim().is_empty())?;
                last.message_id.as_deref()
            })
            .filter(|m| usable(m))
            .map(str::to_owned);
    }
    put_files(&mut t.files, rest) | changed | ends
}

fn turn_error(entries: &mut [Entry], e: &ErrorEv) -> bool {
    match e.turn_id.as_deref().and_then(|id| open_turn(entries, id)) {
        Some(t) => {
            end(t, TurnOutcome::Error);
            // Over `/events` the code is always TURN_ERROR with the reason in `message`.
            let code = if e.message.is_empty() {
                &e.code
            } else {
                &e.message
            };
            t.error_code = Some(bounded(code).to_owned());
            true
        }
        None => false,
    }
}

impl Chat {
    /// The texts of one step of the open conversation (`IpcRequest::StepIo`): `turn` is a live
    /// turn id or a history id. `None` when it is not kept (or its texts were shed).
    pub fn step_io(&self, turn: &str, step: u32) -> Option<fogar_ports::ipc::StepIo> {
        if turn.is_empty() {
            return None;
        }
        let o = self.open.as_ref()?;
        o.entries.iter().find_map(|e| match e {
            Entry::Turn(t) if t.turn_id == turn || t.hist_id.as_deref() == Some(turn) => t
                .steps
                .iter()
                .find(|s| s.step == step && (s.input.is_some() || s.output.is_some()))
                .map(|s| s.io(turn)),
            _ => None,
        })
    }

    /// The id of the open conversation.
    pub fn open_id(&self) -> Option<&str> {
        self.open.as_ref().map(|o| o.id.as_str())
    }

    /// The id of the open conversation's running turn as `/events` (or its state) gave it, if
    /// one is running: the latest one when two overlap (a spoken turn's end can come late).
    /// `None` while opening or resyncing (the entries may be stale) and for an id [`bounded`]
    /// may have cut (it would name another turn).
    pub fn running_turn_id(&self) -> Option<&str> {
        self.open
            .as_ref()
            .filter(|o| o.is_live())?
            .entries
            .iter()
            .rev()
            .find_map(|e| match e {
                Entry::Turn(t) if !t.turn_id.is_empty() && t.outcome.is_none() => {
                    Some(t.turn_id.as_str())
                }
                _ => None,
            })
            // `cut` leaves at least `ID_MAX_BYTES - 3` bytes; a whole id that long is dropped
            // too (safe side: no body stops whatever runs).
            .filter(|id| id.len() < ID_MAX_BYTES - 3)
    }

    /// `id` is a live message of the open conversation (waiting, or already started: its
    /// «Quitar» is then a quiet no-op at the gateway). Never matches an empty id.
    pub fn has_live_msg(&self, id: &str) -> bool {
        !id.is_empty()
            && self.open.as_ref().is_some_and(|o| {
                o.entries.iter().any(|e| {
                    matches!(e, Entry::Msg(m) if m.id == id
                        && matches!(m.status, MsgStatus::Pending | MsgStatus::Delivered))
                })
            })
    }

    /// A finished reply of the open conversation `conv`, named as the view names it
    /// (`history_id` first, else the live `turn_id`): its live turn id (`None` once it is only
    /// history), its history id (`None` for a live one) and its text. `None`: not there, still running, empty, or not a reply.
    pub fn finished_reply(
        &self,
        conv: &str,
        turn_id: Option<&str>,
        history_id: Option<&str>,
    ) -> Option<(Option<String>, Option<String>, String)> {
        let o = self.open.as_ref().filter(|o| o.id == conv)?;
        // A turn split by a steered message: nothing to hear by its live id until its last part
        // ends (review #55 L2), never the first part alone.
        if history_id.is_none()
            && let Some(id) = turn_id.filter(|i| !i.is_empty())
            && o.entries.iter().rev().find_map(|e| match e {
                Entry::Turn(t) if t.turn_id == id => Some(t.outcome.is_none()),
                _ => None,
            }) == Some(true)
        {
            return None;
        }
        o.entries.iter().rev().find_map(|e| match e {
            Entry::Turn(t)
                if t.outcome.is_some()
                    // Only files: there is nothing to say.
                    && !t.reply.trim().is_empty()
                    && match (history_id, turn_id) {
                        (Some(h), _) => t.hist_id.as_deref() == Some(h),
                        (None, Some(id)) => !id.is_empty() && t.turn_id == id,
                        (None, None) => false,
                    } =>
            {
                let live = (!t.turn_id.is_empty()).then(|| t.turn_id.clone());
                Some((live, t.hist_id.clone(), t.reply.clone()))
            }
            _ => None,
        })
    }

    /// The open conversation's files on their way: whether there are some, and whether each says
    /// its message (else only a whole read of the conversation can bring them). `None`: it is not
    /// live, so what it shows is about to be replaced.
    pub fn files_waiting(&self) -> Option<(bool, bool)> {
        let o = self.open.as_ref().filter(|o| o.is_live())?;
        let mut waiting = o
            .entries
            .iter()
            .filter_map(|e| match e {
                Entry::Turn(t) => Some(&t.files),
                Entry::Msg(_) => None,
            })
            .flatten()
            .filter(|f| is_pending(f));
        let Some(first) = waiting.next() else {
            return Some((false, false));
        };
        let named = |f: &ReplyFileView| f.message_id.is_some();
        Some((true, named(first) && waiting.all(named)))
    }

    /// Whether `h` has every message of the open conversation with files on their way: of one it
    /// lacks, it does not say whether they came.
    pub fn has_awaited(&self, h: &History) -> bool {
        let entries = self.open.iter().flat_map(|o| &o.entries);
        let mut files = entries.flat_map(|e| match e {
            Entry::Turn(t) => t.files.as_slice(),
            Entry::Msg(_) => &[],
        });
        files.all(|f| !is_pending(f) || h.messages.iter().any(|m| m.id == f.message_id))
    }

    /// The history read again for the files on their way: each message that has some gets all of
    /// its files again (none, if the turn was stopped before they came). `true` = changed.
    pub fn on_files(&mut self, id: &str, h: &History) -> bool {
        let Some(o) = self
            .open
            .as_mut()
            .filter(|o| o.is_live() && o.id == bounded(id))
        else {
            return false;
        };
        let before = history_count(&o.entries);
        let mut changed = false;
        for m in h
            .messages
            .iter()
            .filter(|m| m.role == Role::Assistant && m.id.is_some())
        {
            for e in &mut o.entries {
                if let Entry::Turn(t) = e
                    && t.files
                        .iter()
                        .any(|f| is_pending(f) && f.message_id == m.id)
                {
                    let new = reply_files(&m.attachments, m.id.as_deref());
                    if new.is_empty() {
                        t.files.retain(|f| !(is_pending(f) && f.message_id == m.id));
                        changed = true;
                    } else {
                        changed |= put_files(&mut t.files, new);
                    }
                }
            }
        }
        if changed {
            trim(&mut o.entries);
            o.has_older |= history_count(&o.entries) < before;
        }
        changed
    }

    /// The files still on their way are not waited for any more: they say `code`.
    pub fn files_given_up(&mut self, code: &str) -> bool {
        let Some(o) = self.open.as_mut().filter(|o| o.is_live()) else {
            return false;
        };
        let mut changed = false;
        for e in &mut o.entries {
            if let Entry::Turn(t) = e {
                for f in t.files.iter_mut().filter(|f| is_pending(f)) {
                    f.error = Some(code.to_owned());
                    changed = true;
                }
            }
        }
        changed
    }

    /// Starts opening `id` (its state is asked next). What it last showed (the same one: a
    /// resync, a retry; or one of `recent`) is on screen until its history replaces it.
    pub fn open(&mut self, id: &str) -> bool {
        self.unsent.clear();
        let id = bounded(id);
        let phase = Phase::State {
            buf: Buffer::default(),
        };
        if self.open_id() != Some(id) {
            // Out before the one left goes in: with `recent` full, that one drops the oldest.
            let recent = self.recent.iter().position(|o| o.id == id);
            let recent = recent.map(|i| self.recent.remove(i));
            self.keep_recent();
            self.open = recent;
            if let Some(o) = &mut self.open {
                o.failed = false; // a new try
            }
        }
        match &mut self.open {
            Some(o) => o.phase = phase,
            None => {
                self.open = Some(OpenConv {
                    id: id.to_owned(),
                    entries: Vec::new(),
                    phase,
                    failed: false,
                    has_older: false,
                });
            }
        }
        true
    }

    /// The open conversation leaves the screen: its entries wait in `recent`, the newest last.
    fn keep_recent(&mut self) {
        if let Some(mut o) = self.open.take().filter(|o| !o.entries.is_empty()) {
            o.phase = Phase::State {
                buf: Buffer::default(), // no events held for one nobody reads
            };
            // One that may have arrived: its history would show it twice.
            o.entries.retain(
                |e| !matches!(e, Entry::Msg(m) if m.error_code.as_deref() == Some("unknown")),
            );
            if self.recent.len() >= RECENT_MAX {
                self.recent.remove(0);
            }
            self.recent.push(o);
        }
    }

    /// An open step failed and is tried again later. `true` = that changes what is shown.
    pub fn open_failed(&mut self) -> bool {
        self.open
            .as_mut()
            .filter(|o| !o.is_live())
            .is_some_and(|o| set(&mut o.failed, true))
    }

    /// Where older pages of the open conversation start (the view's `older_from`): `None` =
    /// nothing open (or still opening); else that history id and whether there is older history.
    pub fn older(&self) -> Option<(Option<&str>, bool)> {
        self.open
            .as_ref()
            .filter(|o| o.is_live())
            .map(|o| (older_from(&o.entries), o.has_older))
    }

    /// The open conversation still shows some history (with or without an id).
    pub fn shows_history(&self) -> bool {
        self.open
            .as_ref()
            .is_some_and(|o| o.entries.iter().any(Entry::is_history))
    }

    /// Moves whenever [`Chat::activity`] may have changed.
    pub fn activity_rev(&self) -> u64 {
        self.activity_rev
    }

    /// No turn runs anywhere.
    pub fn idle(&self) -> bool {
        self.running.is_empty()
    }

    /// Every running turn, the one that started last at the end.
    pub fn activity(&self) -> Vec<RunningTurn> {
        self.running.iter().map(Live::view).collect()
    }

    /// The conversations with a running turn and the SSE id of its latest event: after a resync
    /// each may be over, and `GET /conversations` does not say.
    pub fn running(&self) -> VecDeque<(String, u64)> {
        let id = |l: &Live| (l.conversation.clone(), l.last);
        self.running.iter().map(id).collect()
    }

    /// The state of a conversation of [`Chat::running`]. `true` = the list changed.
    pub fn on_check(&mut self, id: &str, st: &ConversationState) -> bool {
        // Not there any more: it ended meanwhile, and this state may be from before.
        self.live(id).is_some() && self.settle(id, st.as_of, st.turn.as_ref())
    }

    /// Nothing came of `id` since `last`: only its state can say whether it still runs.
    pub fn unsure(&self, id: &str, last: u64) -> bool {
        self.live(id).is_some_and(|i| self.running[i].last <= last)
    }

    /// Its state is refused (it is gone): forgotten, unless an event came after `last`.
    pub fn check_refused(&mut self, id: &str, last: u64) -> bool {
        self.unsure(id, last) && self.stop_running(id)
    }

    fn live(&self, id: &str) -> Option<usize> {
        self.running.iter().position(|l| l.conversation == id)
    }

    /// `true` = the list changed.
    fn start_running(&mut self, l: Live) -> bool {
        self.running.retain(|x| x.conversation != l.conversation);
        let gone = (self.running.len() >= queues::ACTIVITY_TURNS)
            .then(|| self.running.pop_front())
            .flatten();
        let id = l.conversation.clone();
        self.running.push_back(l);
        self.activity_rev += 1;
        // The list says it runs exactly when the activity has it.
        gone.is_some_and(|g| self.mark(&g.conversation, false)) | self.mark(&id, true)
    }

    fn stop_running(&mut self, id: &str) -> bool {
        if let Some(i) = self.live(id) {
            self.running.remove(i);
            self.activity_rev += 1;
        }
        self.mark(id, false)
    }

    /// The running turn of `id` as its state of `as_of` has it. `true` = the list changed.
    fn settle(&mut self, id: &str, as_of: u64, turn: Option<&TurnStartEv>) -> bool {
        let live = self.live(id);
        // One that ended since: then nothing runs, not even the one held (it came before).
        let turn = turn.filter(|t| {
            live.is_none_or(|i| self.running[i].ended.as_deref() != Some(bounded(&t.turn_id)))
        });
        match (live, turn) {
            (Some(i), Some(t)) if self.running[i].turn_id == bounded(&t.turn_id) => {
                self.activity_rev += u64::from(self.running[i].merge(&t.steps));
            }
            // An event the state does not have yet already said what runs.
            (Some(i), _) if self.running[i].last > as_of => {}
            (_, Some(t)) => {
                let mut l = Live::new(id, bounded(&t.turn_id), None, as_of);
                l.merge(&t.steps);
                return self.start_running(l);
            }
            (_, None) => return self.stop_running(id),
        }
        false
    }

    /// A turn event of `conv`, open or not. `true` = the list changed.
    fn track(&mut self, id: Option<u64>, conv: &str, ev: &Event, now_ms: u64) -> bool {
        let Some(turn) = turn_id_of(ev).map(bounded) else {
            return false;
        };
        let live = self.live(conv);
        let same = live.is_some_and(|i| self.running[i].turn_id == turn);
        let last = id.unwrap_or(0);
        let held = live.and_then(|i| self.running.get_mut(i));
        match (ev, held) {
            (Event::TurnStart(_), Some(l)) if same => {
                l.last = l.last.max(last);
                self.activity_rev += u64::from(l.started(now_ms));
                return self.raise(conv);
            }
            (Event::TurnStart(_), _) => {
                return self.start_running(Live::new(conv, turn, Some(now_ms), last))
                    | self.raise(conv);
            }
            // Of an older turn (its voice ends after the next one started), or of a newer one
            // whose start a resync lost.
            (Event::TurnEnd(_), Some(l)) if !same => {
                l.ended = Some(turn.to_owned());
                return false;
            }
            (Event::TurnEnd(_), _) => return self.stop_running(conv),
            // Late: that turn is over.
            (_, Some(l)) if l.ended.as_deref() == Some(turn) => return false,
            _ => {}
        }
        match ev {
            Event::Token(_) | Event::TurnProgress(_) | Event::TurnStep(_) => {}
            _ => return false,
        }
        // It started before the agent could see it (a resync, a first connection).
        let list = !same && self.start_running(Live::new(conv, turn, None, last));
        if let Some(l) = self.live(conv).and_then(|i| self.running.get_mut(i)) {
            l.last = l.last.max(last);
            let changed = match ev {
                Event::TurnProgress(p) => {
                    l.set_progress(Some(progress(p.phase)), p.tool.as_deref())
                }
                Event::TurnStep(s) => l.step(s),
                _ => l.set_progress(None, None),
            };
            self.activity_rev += u64::from(changed);
        }
        list
    }

    /// Nothing open any more (a new conversation, or this one is gone).
    pub fn close(&mut self) -> bool {
        let had_unsent = !self.unsent.is_empty();
        self.unsent.clear();
        let had_open = self.open.is_some();
        // One that never came may be gone: not kept.
        if self.open.as_ref().is_some_and(OpenConv::is_live) {
            self.keep_recent();
        }
        self.open = None;
        had_open || had_unsent
    }

    /// Deleted for good: nothing of it stays, on screen or kept.
    pub fn deleted(&mut self, id: &str) -> bool {
        let id = bounded(id);
        let closed = self.open_id() == Some(id) && self.close();
        self.stop_running(id);
        self.recent.retain(|o| o.id != id);
        let listed = self.list.len();
        self.list.retain(|c| c.id != id);
        closed || self.list.len() != listed
    }

    /// Signed out: forget everything.
    pub fn clear(&mut self) -> bool {
        let changed = !self.list.is_empty()
            || self.list_state != ListState::default()
            || self.open.is_some()
            || !self.recent.is_empty()
            || !self.unsent.is_empty();
        let activity_rev = self.activity_rev + u64::from(!self.running.is_empty());
        *self = Chat {
            activity_rev,
            ..Chat::default()
        };
        changed
    }

    /// The list's running mark of `id`. `true` = the list changed.
    fn mark(&mut self, id: &str, on: bool) -> bool {
        self.list
            .iter_mut()
            .find(|c| c.id == id)
            .is_some_and(|c| set(&mut c.running, on))
    }

    /// Moves `id` to the top of the list. `true` = it was not there.
    fn raise(&mut self, id: &str) -> bool {
        match self.list.iter().position(|c| c.id == id) {
            None | Some(0) => false,
            Some(i) => {
                self.list[..=i].rotate_right(1);
                true
            }
        }
    }

    /// The list asked for did not come. `true` = that changes what is shown.
    pub fn list_failed(&mut self) -> bool {
        // One that came stays as it is: what it shows is still true, if not the latest.
        let kept = self.list_state == ListState::Ready && !self.list.is_empty();
        !kept && set(&mut self.list_state, ListState::Failed)
    }

    /// `GET /conversations` (gateway order), the first [`LIST_MAX`] kept.
    pub fn set_list(&mut self, items: &[Conversation]) -> bool {
        let list: Vec<ConvItem> = items
            .iter()
            .take(LIST_MAX)
            .map(|c| ConvItem {
                id: bounded(&c.id).to_owned(),
                title: c.title.as_deref().map(|t| clean(t, TITLE_MAX_BYTES)),
                private: c.owner_user_id.is_some(),
                last_turn_at: c.last_turn_at.as_deref().map(|t| bounded(t).to_owned()),
                running: self.live(bounded(&c.id)).is_some(),
                group: crate::groups::member(c.group.as_deref()),
                agent: shown(&c.agent, AGENT_MAX_BYTES),
                device: shown(&c.client_name, ID_MAX_BYTES),
                deleting: c.deleting,
            })
            .collect();
        set(&mut self.list, list) | set(&mut self.list_state, ListState::Ready)
    }

    /// `GET /conversations/{id}` arrived for the conversation being opened. `false` = not
    /// awaited (stale).
    pub fn on_state(&mut self, id: &str, st: ConversationState) -> bool {
        let Some(open) = self.open.as_mut().filter(|o| o.id == bounded(id)) else {
            return false;
        };
        let Phase::State { buf } = &mut open.phase else {
            return false;
        };
        let mut buf = std::mem::take(buf);
        let as_of = st.as_of;
        buf.evs.retain(|(id, _)| id.is_none_or(|i| i > as_of));
        let ended: Vec<String> = buf
            .evs
            .iter()
            .filter_map(|(_, e)| match e {
                Event::TurnEnd(t) => Some(t.turn_id.clone()),
                _ => None,
            })
            .collect();
        let mut pending: Vec<MsgEntry> = st
            .pending
            .iter()
            .filter(|m| m.state == MsgState::Pending)
            .map(msg_entry)
            .collect();
        pending.drain(..pending.len().saturating_sub(MAX_ENTRIES));
        open.phase = Phase::History {
            as_of,
            turn: st.turn.as_ref().map(|t| Box::new(turn_entry(t))),
            pending,
            buf,
        };
        // A turn whose end came before this state is over.
        let turn = st.turn.as_ref().filter(|t| !ended.contains(&t.turn_id));
        let id = bounded(id);
        self.settle(id, as_of, turn);
        if self.live(id).is_some() {
            self.raise(id);
        }
        true
    }

    /// `GET …/messages` arrived: the conversation is shown and goes live. `false` = stale.
    pub fn on_history(&mut self, id: &str, h: History) -> bool {
        let Some(open) = self
            .open
            .as_mut()
            .filter(|o| o.id == bounded(id) && matches!(o.phase, Phase::History { .. }))
        else {
            return false;
        };
        let Phase::History {
            as_of,
            turn,
            pending,
            buf,
        } = std::mem::replace(&mut open.phase, Phase::Live { as_of: 0 })
        else {
            return false;
        };
        // Turns that ended before this reply: history has them (their reply included), unless
        // their end names a message it lacks, or only files: `turn_end` compares the texts then.
        let has = |t: &TurnEndEv| match &t.message_id {
            Some(id) => h.messages.iter().any(|m| m.id.as_ref() == Some(id)),
            None => t.attachments.is_empty(),
        };
        let ended: Vec<&str> = buf
            .evs
            .iter()
            .filter_map(|(_, e)| match e {
                Event::TurnEnd(t) if has(t) => Some(t.turn_id.as_str()),
                _ => None,
            })
            .collect();
        // Turns that started before it: history has their user message. GUESSED: one run at a
        // time, so it is the last delivered message before that turn_start.
        let mut delivered: Vec<&str> = Vec::new();
        let mut claimed: Vec<&str> = Vec::new();
        for (_, e) in &buf.evs {
            match e {
                Event::Message(m) if m.state == MsgState::Delivered => delivered.push(&m.id),
                Event::TurnStart(t) if t.origin != Some(TurnOrigin::Push) => {
                    claimed.extend(delivered.pop());
                }
                _ => {}
            }
        }
        let has_more = h.has_more;
        let mut entries: Vec<Entry> = h.messages.into_iter().filter_map(hist_entry).collect();
        let from_history = entries.len();
        entries.extend(
            turn.filter(|t| !ended.contains(&t.turn_id.as_str()))
                .map(|t| Entry::Turn(*t)),
        );
        entries.extend(
            pending
                .into_iter()
                .filter(|m| !claimed.contains(&m.id.as_str()))
                .map(Entry::Msg),
        );
        // My texts that never reached the gateway are in no history: they stay (a re-open of
        // the same conversation, a resync).
        entries.extend(
            open.entries
                .drain(..)
                .filter(|e| matches!(e, Entry::Msg(m) if m.status == MsgStatus::Failed)),
        );
        trim(&mut entries);
        shed_step_texts(&mut entries);
        for (_, e) in &buf.evs {
            let skip = match e {
                Event::Message(m) => claimed.contains(&m.id.as_str()),
                // Its files may be newer than the history's.
                Event::TurnEnd(_) => false,
                e => turn_id_of(e).is_some_and(|t| ended.contains(&t)),
            };
            if !skip {
                apply(&mut entries, e);
            }
        }
        // History the view's bounds left out is older history too.
        open.has_older = has_more || history_count(&entries) < from_history;
        open.entries = entries;
        open.failed = false;
        open.phase = Phase::Live { as_of };
        true
    }

    /// A `POST /conversations` is in flight: hold the events of conversations the list does not
    /// have now (also once a refresh lists the new one before the 201 arrives).
    pub fn begin_create(&mut self) {
        self.creating = Some(Buffer::default());
        self.known_at_create = self.list.iter().map(|c| c.id.clone()).collect();
    }

    /// The create failed: nothing to hold any more.
    pub fn create_failed(&mut self) {
        self.creating = None;
        self.known_at_create = Vec::new();
    }

    /// The `201` of our create: the new conversation goes to the top and, if `opens`, opens. With
    /// its early events intact it opens live at once (nothing to fetch); else `reopen` asks for a
    /// normal open.
    pub fn created(&mut self, c: &Conversation, opens: bool) -> Effect {
        let buf = self.creating.take().unwrap_or_default();
        self.known_at_create = Vec::new();
        let id = bounded(&c.id).to_owned();
        let mut list = vec![ConvItem {
            id: id.clone(),
            title: c.title.as_deref().map(|t| clean(t, TITLE_MAX_BYTES)),
            private: c.owner_user_id.is_some(),
            last_turn_at: c.last_turn_at.as_deref().map(|t| bounded(t).to_owned()),
            running: self.live(&id).is_some(),
            group: crate::groups::member(c.group.as_deref()),
            agent: shown(&c.agent, AGENT_MAX_BYTES),
            device: shown(&c.client_name, ID_MAX_BYTES),
            deleting: c.deleting,
        }];
        list.extend(self.list.drain(..).filter(|x| x.id != id));
        list.truncate(LIST_MAX);
        self.list = list;
        if !opens {
            return Effect {
                list: true,
                ..Effect::default()
            };
        }
        // A fresh start: nothing of whatever was open before.
        self.open = None;
        self.open(&id);
        if buf.overflowed {
            return Effect {
                view: true,
                list: true,
                reopen: true,
                ..Effect::default()
            };
        }
        let mut entries = Vec::new();
        for (_, e) in buf.evs.iter().filter(|(_, e)| conv_of(e) == Some(&c.id)) {
            apply(&mut entries, e);
        }
        if let Some(o) = self.open.as_mut() {
            o.entries = entries;
            o.phase = Phase::Live { as_of: 0 };
        }
        Effect {
            view: true,
            list: true,
            ..Effect::default()
        }
    }

    /// A post to `conv` failed: shown only while `conv` is the open conversation. `false` =
    /// another one is open (the caller counts it).
    /// An `unknown` outcome whose own `message` arrived after the send started (more live
    /// entries of mine with that text than `seen`, from [`Chat::own_sent`]) did reach the
    /// gateway: nothing to add. An earlier same text (a repeated «sí») does not count.
    pub fn send_failed_in(&mut self, conv: &str, text: &str, code: &str, seen: usize) -> bool {
        if self.open_id() != Some(bounded(conv)) {
            return false;
        }
        if code == "unknown" && self.own_sent(conv, text) > seen {
            return false;
        }
        self.send_failed(text, code)
    }

    /// How many live (arrived, not failed) messages of mine with `text` `conv` shows; 0 if it is
    /// not open. Taken when a send starts, for [`Chat::send_failed_in`].
    /// shortcut: a trim or a resync (history rows are not "mine") can lower the count, so an
    /// arrived repeat may still show as «Puede que se enviara» (errs toward showing, never
    /// hiding); store the matching ids at start if that ever matters.
    pub fn own_sent(&self, conv: &str, text: &str) -> usize {
        self.open
            .as_ref()
            .filter(|o| o.id == bounded(conv))
            .map_or(0, |o| {
                o.entries
                    .iter()
                    .filter(|e| matches!(e, Entry::Msg(m) if m.mine && !m.id.is_empty() && m.text == text))
                    .count()
            })
    }

    /// Our `POST` of `text` failed with `code`: shown as failed instead of vanishing. With
    /// nothing open (a create failed) it is the only thing shown, until something opens.
    pub fn send_failed(&mut self, text: &str, code: &str) -> bool {
        let failed = Entry::Msg(MsgEntry {
            id: String::new(),
            text: text.to_owned(),
            mine: true,
            from_name: None,
            status: MsgStatus::Failed,
            error_code: Some(bounded(code).to_owned()),
            hist_id: None,
            attachments: Vec::new(),
        });
        let entries = match self.open.as_mut() {
            Some(o) => &mut o.entries,
            None => {
                self.unsent.clear();
                &mut self.unsent
            }
        };
        entries.push(failed);
        trim(entries);
        true
    }

    /// Tests: one `/events` event (`id`: its SSE id), charged by its decoded texts.
    #[cfg(test)]
    pub fn on_event(&mut self, id: Option<u64>, ev: Event) -> Effect {
        let n = ev_bytes(&ev);
        self.on_event_sized(id, ev, n, 0)
    }

    /// One `/events` event whose SSE data was `bytes` long: a buffered event is charged that
    /// (at least), so the buffers really stay within [`BUFFER_BYTES`] of wire data. `now_ms`: this
    /// machine's date and time.
    pub fn on_event_sized(
        &mut self,
        id: Option<u64>,
        mut ev: Event,
        bytes: usize,
        now_ms: u64,
    ) -> Effect {
        // A step is held with its texts already cut (D2), and charged what it keeps: a long
        // output must not overflow the open buffer.
        let n = if let Event::TurnStep(s) = &mut ev {
            steps::cut_event(s);
            ev_bytes(&ev)
        } else {
            bytes.max(ev_bytes(&ev))
        };
        let mut fx = Effect::default();
        let Some(conv) = conv_of(&ev).map(|c| bounded(c).to_owned()) else {
            return fx;
        };
        fx.list = self.track(id, &conv, &ev, now_ms);
        let is_open = self.open_id() == Some(conv.as_str());
        let known = self.list.iter().any(|c| c.id == conv);
        fx.refresh_list = !known && !is_open;
        if let Some(o) = self.open.as_mut().filter(|_| is_open) {
            match &mut o.phase {
                Phase::State { buf } => fx.reopen = buf.push(id, ev, n),
                Phase::History { as_of, buf, .. } => {
                    if id.is_none_or(|i| i > *as_of) {
                        fx.reopen = buf.push(id, ev, n);
                    }
                }
                Phase::Live { as_of } => {
                    if id.is_none_or(|i| i > *as_of) {
                        let before = history_count(&o.entries);
                        fx.view = apply(&mut o.entries, &ev);
                        // The bounds pushed history out of the view: it is older history now.
                        if history_count(&o.entries) < before {
                            o.has_older = true;
                        }
                    }
                }
            }
        } else if let Some(buf) = self.creating.as_mut()
            && !self.known_at_create.contains(&conv)
        {
            buf.push(id, ev, n);
        }
        fx
    }

    /// The open conversation as the UI draws it (IPC v6): one view entry per store entry, in
    /// order (the store already holds the view's bounds). With nothing open, a create that
    /// failed shows its text. Compared while it is written: a token rewrites only its turn.
    pub fn render(&self, v: &mut ConversationView) -> bool {
        let entries: &[Entry] = match &self.open {
            Some(o) => &o.entries,
            None => self.unsent.as_slice(),
        };
        let older = self.open.as_ref().is_some_and(|o| o.has_older);
        let state = match &self.open {
            Some(o) if o.failed => ListState::Failed,
            Some(o) if !o.is_live() => ListState::Loading,
            _ => ListState::Ready,
        };
        let from = self.open.as_ref().and_then(|o| older_from(&o.entries));
        set_opt_str(&mut v.id, self.open.as_ref().map(|o| o.id.as_str()))
            | write_list(&mut v.entries, entries, write_entry, view_entry)
            | set(&mut v.state, state)
            | set(&mut v.has_older, older)
            | set_opt_str(&mut v.older_from, from)
    }

    /// Tests: [`Chat::render`] as it was, the view built whole and compared after.
    #[cfg(test)]
    fn render_rebuilt(&self, v: &mut ConversationView) -> bool {
        let entries: &[Entry] = match &self.open {
            Some(o) => &o.entries,
            None => self.unsent.as_slice(),
        };
        let out: Vec<ViewEntry> = entries.iter().map(view_entry).collect();
        let older = self.open.as_ref().is_some_and(|o| o.has_older);
        let state = match &self.open {
            Some(o) if o.failed => ListState::Failed,
            Some(o) if !o.is_live() => ListState::Loading,
            _ => ListState::Ready,
        };
        let from = self
            .open
            .as_ref()
            .and_then(|o| older_from(&o.entries))
            .map(str::to_owned);
        set(&mut v.id, self.open.as_ref().map(|o| o.id.clone()))
            | set(&mut v.entries, out)
            | set(&mut v.state, state)
            | set(&mut v.has_older, older)
            | set(&mut v.older_from, from)
    }

    /// The list as the UI draws it. Compared before it is built: a token never allocates here.
    pub fn render_list(&self, l: &mut ConversationList) -> bool {
        let same = l.state == self.list_state
            && l.conversations.len() == self.list.len()
            && l.conversations.iter().zip(&self.list).all(|(a, b)| {
                a.id == b.id
                    && a.title == b.title
                    && a.private == b.private
                    && a.last_turn_at == b.last_turn_at
                    && a.running == b.running
                    && a.group == b.group
                    && a.agent == b.agent
                    && a.device == b.device
                    && a.deleting == b.deleting
            });
        if same {
            return false;
        }
        l.state = self.list_state;
        l.conversations = self
            .list
            .iter()
            .map(|c| {
                let mut s = ConversationSummary::default();
                s.id = c.id.clone();
                s.title = c.title.clone();
                s.private = c.private;
                s.last_turn_at = c.last_turn_at.clone();
                s.running = c.running;
                s.group = c.group.clone();
                s.agent = c.agent.clone();
                s.device = c.device.clone();
                s.deleting = c.deleting;
                s
            })
            .collect();
        true
    }
}

fn view_entry(e: &Entry) -> ViewEntry {
    let mut v = match e {
        Entry::Msg(_) => ViewEntry::Message(MessageView::default()),
        Entry::Turn(_) => ViewEntry::Turn(TurnView::default()),
    };
    write_entry(e, &mut v);
    v
}

/// Writes `e` into `slot`, touching only what differs. `true` = changed.
fn write_entry(e: &Entry, slot: &mut ViewEntry) -> bool {
    match (e, slot) {
        (Entry::Msg(m), ViewEntry::Message(v)) => {
            let state = match m.status {
                MsgStatus::Pending => MessageState::Pending,
                MsgStatus::Delivered => MessageState::Delivered,
                MsgStatus::Past => MessageState::Past,
                MsgStatus::Failed => MessageState::Failed,
            };
            set_clone(&mut v.id, &m.id)
                | set_clone(&mut v.text, &m.text)
                | set(&mut v.mine, m.mine)
                | set_clone(&mut v.from_name, &m.from_name)
                | set(&mut v.state, state)
                | set_clone(&mut v.error_code, &m.error_code)
                | set_clone(&mut v.history_id, &m.hist_id)
                | set_clone(&mut v.attachments, &m.attachments)
        }
        (Entry::Turn(t), ViewEntry::Turn(v)) => {
            let source = if t.push {
                TurnSource::Push
            } else {
                TurnSource::Mine
            };
            set_clone(&mut v.turn_id, &t.turn_id)
                | set(&mut v.source, source)
                | set_clone(&mut v.by_name, &t.by_name)
                | set(&mut v.by_self, t.by_self)
                | set_clone(&mut v.reply, &t.reply)
                | set(&mut v.progress, t.progress)
                | set_clone(&mut v.tool, &t.tool)
                | set(&mut v.outcome, t.outcome)
                | set_clone(&mut v.error_code, &t.error_code)
                | set_clone(&mut v.history_id, &t.hist_id)
                | write_list(
                    &mut v.steps,
                    steps::shown(&t.steps).0,
                    StepEntry::write_view,
                    StepEntry::view,
                )
                | {
                    let (shown, left_out) = shown_files(&t.files);
                    let same = v.files == shown;
                    if !same {
                        v.files = shown.to_vec();
                    }
                    !same | set(&mut v.files_left_out, left_out)
                }
        }
        (e, slot) => {
            *slot = view_entry(e);
            true
        }
    }
}

/// Tests: `(message, reply)` pairs of the view, a person's turn joined to the message just
/// before it (as the app draws them next to each other).
#[cfg(test)]
pub(crate) fn pairs(v: &ConversationView) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::new();
    let mut joinable = false;
    for e in &v.entries {
        match e {
            ViewEntry::Message(m) => {
                out.push((m.text.clone(), String::new()));
                joinable = true;
            }
            ViewEntry::Turn(t) => {
                match out.last_mut() {
                    Some(last) if joinable && t.source != TurnSource::Push => {
                        last.1 = t.reply.clone();
                    }
                    _ => out.push((String::new(), t.reply.clone())),
                }
                joinable = false;
            }
            _ => {}
        }
    }
    out
}

/// Tests: the last turn of the view.
#[cfg(test)]
pub(crate) fn last_turn(v: &ConversationView) -> Option<&TurnView> {
    v.entries.iter().rev().find_map(|e| match e {
        ViewEntry::Turn(t) => Some(t),
        _ => None,
    })
}

// ---- the view's other fields ------------------------------------------------------------

/// `GET /conversations/agents` as the view shows it: at most [`AGENTS_MAX`] names, cleaned like
/// titles and cut to [`AGENT_MAX_BYTES`]; the default only when it is one of them. `None`:
/// unknown (signed out).
pub fn set_agents(v: &mut ConversationView, a: Option<&Agents>) -> bool {
    let mut agents: Vec<String> = Vec::new();
    for n in a.into_iter().flat_map(|a| &a.agents) {
        let n = clean(n, AGENT_MAX_BYTES);
        if agents.len() >= AGENTS_MAX {
            break;
        }
        if !n.is_empty() && !agents.contains(&n) {
            agents.push(n);
        }
    }
    let default = a
        .and_then(|a| a.default.as_deref())
        .map(|d| clean(d, AGENT_MAX_BYTES))
        .filter(|d| agents.contains(d));
    set(&mut v.agents, agents) | set(&mut v.default_agent, default)
}

pub fn set_notify(v: &mut ConversationView, n: Option<bool>) -> bool {
    set(&mut v.notify_device, n)
}

pub fn set_listen(v: &mut ConversationView, l: Option<fogar_ports::ipc::ListenView>) -> bool {
    set(&mut v.listen, l)
}

pub fn set_read_only(v: &mut ConversationView, r: bool) -> bool {
    set(&mut v.read_only, r)
}

pub fn set_mic(v: &mut ConversationView, m: MicPermission) -> bool {
    set(&mut v.mic, m)
}

pub fn set_activity(v: &mut ConversationView, a: fogar_ports::ipc::UserActivity) -> bool {
    set(&mut v.activity, a)
}

pub fn set_transcriber(v: &mut ConversationView, s: fogar_ports::ipc::ServiceState) -> bool {
    set(&mut v.transcriber, s)
}

/// A take opened: the live line starts empty, and the last notice and an old draft go (a new
/// action). Also when the account changes: they belong to whoever dictated them.
pub fn take_started(v: &mut ConversationView) -> bool {
    let changed = !v.live.is_empty() || v.notice.is_some() || v.draft.is_some();
    v.live.clear();
    v.notice = None;
    v.draft = None;
    changed
}

/// A `transcription_partial` while recording: the live line (bounded).
pub fn partial(v: &mut ConversationView, text: &str) -> bool {
    let text = cut(text, LIVE_MAX_BYTES);
    if v.live == text {
        return false;
    }
    v.live.clear();
    v.live.push_str(text);
    true
}

/// The transcript of a take ended with `Review` goes to the text box (bounded to what
/// `SendText` accepts back).
pub fn draft(v: &mut ConversationView, text: &str) -> bool {
    let text = cut(text, fogar_ports::ipc::SEND_TEXT_MAX_BYTES);
    set(&mut v.draft, Some(text.to_owned()))
}

/// What the gateway just learned (`vocabulary_learned`): the view carries it. A notice still in
/// the view takes the new entries after its own (the newest
/// `VOCABULARY_LEARNED_MAX` stay), so two events within one push interval lose nothing.
pub fn learned(
    v: &mut ConversationView,
    seq: u64,
    entries: Vec<fogar_ports::ipc::VocabularyEntry>,
) -> bool {
    let mut all = v.learned.take().map_or_else(Vec::new, |l| l.entries);
    all.extend(entries);
    let over = all
        .len()
        .saturating_sub(fogar_ports::ipc::VOCABULARY_LEARNED_MAX);
    all.drain(..over);
    set(
        &mut v.learned,
        Some(Box::new(fogar_ports::ipc::LearnedView::new(seq, all))),
    )
}

/// The person deleted a row (or it was already gone): the notice no longer holds it, so a later
/// event that joins the notice cannot bring it back; an empty notice goes.
pub fn forget_learned(
    v: &mut ConversationView,
    kind: fogar_ports::ipc::VocabularyKind,
    id: u64,
) -> bool {
    let Some(l) = v.learned.as_mut() else {
        return false;
    };
    let before = l.entries.len();
    l.entries.retain(|e| (e.kind(), e.id()) != (kind, id));
    if l.entries.is_empty() {
        v.learned = None;
        return true;
    }
    l.entries.len() != before
}

/// The notice goes (it was shown long enough, or the account changed).
pub fn clear_learned(v: &mut ConversationView) -> bool {
    set(&mut v.learned, None)
}

/// The take ended: no live line; `notice` says why when it was cut automatically.
pub fn take_ended(v: &mut ConversationView, notice: Option<Notice>) -> bool {
    let mut changed = !v.live.is_empty();
    v.live.clear();
    if notice.is_some() {
        changed |= set(&mut v.notice, notice);
    }
    changed
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use fogar_proto::events::decode_event;
    use serde_json::json;

    fn ev(v: serde_json::Value) -> Event {
        decode_event(&v.to_string())
    }
    fn msg(conv: &str, id: &str, text: &str, state: &str, self_: bool) -> Event {
        ev(
            json!({"type":"message","id":id,"conversation":conv,"text":text,"state":state,
            "from":{"source":"device","device_id":"d","name":"Cocina","self":self_}}),
        )
    }
    fn start(conv: &str, turn: &str) -> Event {
        ev(
            json!({"type":"turn_start","turn_id":turn,"conversation":conv,"origin":"user",
            "by":{"device_id":"d","name":"Cocina","self":false}}),
        )
    }
    fn push_start(conv: &str, turn: &str) -> Event {
        ev(
            json!({"type":"turn_start","turn_id":turn,"conversation":conv,"origin":"push","by":null}),
        )
    }
    fn token(conv: &str, turn: &str, text: &str) -> Event {
        ev(json!({"type":"token","turn_id":turn,"conversation":conv,"text":text}))
    }
    fn end_ev(conv: &str, turn: &str) -> Event {
        ev(json!({"type":"turn_end","turn_id":turn,"conversation":conv,"reason":"done"}))
    }
    fn conv(id: &str) -> Conversation {
        serde_json::from_value(json!({"id":id,"agent":"main","created_at":"x","title":"T"}))
            .unwrap()
    }
    fn state(
        id: &str,
        as_of: u64,
        turn: Option<(&str, &str)>,
        pending: &[(&str, &str)],
    ) -> ConversationState {
        let turn = turn.map(|(t, text)| {
            json!({"turn_id":t,"conversation":id,"origin":"user","by":null,"text":text})
        });
        let pending: Vec<_> = pending
            .iter()
            .map(|(m, text)| {
                json!({"id":m,"conversation":id,"text":text,"state":"pending",
                "from":{"source":"device","self":true}})
            })
            .collect();
        serde_json::from_value(json!({"id":id,"agent":"main","created_at":"x",
            "turn":turn,"pending":pending,"as_of":as_of}))
        .unwrap()
    }
    fn history(id: &str, msgs: &[(&str, &str)]) -> History {
        let messages: Vec<_> = msgs
            .iter()
            .map(|(role, text)| json!({"id":"h","role":role,"text":text}))
            .collect();
        serde_json::from_value(json!({"conversation_id":id,"messages":messages,"has_more":false}))
            .unwrap()
    }
    /// A reply's file as the gateway sends it: `None` in `error`, one that is there.
    fn file(message: Option<&str>, index: Option<u32>, error: Option<&str>) -> serde_json::Value {
        json!({"message_id":message,"index":index,"name":"i.pdf","mime":"application/pdf","size":9,
            "error":error})
    }
    fn end_with(turn: &str, message: Option<&str>, files: &[serde_json::Value]) -> Event {
        ev(
            json!({"type":"turn_end","turn_id":turn,"conversation":"c-1","reason":"done",
            "message_id":message,"attachments":files}),
        )
    }
    /// `(id, text, files)` of each reply.
    fn replies(msgs: &[(&str, &str, Vec<serde_json::Value>)]) -> History {
        let messages: Vec<_> = msgs
            .iter()
            .map(|(id, text, files)| json!({"id":id,"role":"assistant","text":text,"attachments":files}))
            .collect();
        serde_json::from_value(
            json!({"conversation_id":"c-1","messages":messages,"has_more":false}),
        )
        .unwrap()
    }
    /// Live, with that history and the turn `t-1` running.
    fn answering(text: &str, h: History) -> Chat {
        let mut c = Chat::default();
        c.open("c-1");
        assert!(c.on_state("c-1", state("c-1", 5, Some(("t-1", text)), &[])));
        assert!(c.on_history("c-1", h));
        c
    }
    /// `(turn_id, reply, [(message, error)])` of each turn shown.
    type Shown = Vec<(String, String, Vec<(Option<String>, Option<String>)>)>;
    fn shown_turns(c: &Chat) -> Shown {
        let entries = &c.open.as_ref().unwrap().entries;
        entries
            .iter()
            .filter_map(|e| match e {
                Entry::Turn(t) => Some((
                    t.turn_id.clone(),
                    t.reply.clone(),
                    t.files
                        .iter()
                        .map(|f| (f.message_id.clone(), f.error.clone()))
                        .collect(),
                )),
                Entry::Msg(_) => None,
            })
            .collect()
    }
    fn turn(id: &str, reply: &str, files: &[(Option<&str>, Option<&str>)]) -> Shown {
        let own = |s: &Option<&str>| s.map(str::to_owned);
        let files = files.iter().map(|(m, e)| (own(m), own(e))).collect();
        vec![(id.into(), reply.into(), files)]
    }

    /// One on its way never replaces one that came, whoever says it last; the rest are replaced
    /// whole, without pairing, and the other messages' stay.
    #[test]
    fn a_late_read_never_takes_a_file_that_came() {
        let pending = || file(Some("a1"), None, Some(FILE_PENDING));
        let mut c = answering("ya", replies(&[]));
        let end = [pending(), file(Some("a2"), Some(0), None)];
        assert!(c.on_event(Some(6), end_with("t-1", Some("a2"), &end)).view);
        assert_eq!(c.files_waiting(), Some((true, true)));
        let came = vec![file(None, Some(0), None), file(None, Some(1), None)];
        assert!(c.on_files("c-1", &replies(&[("a1", "", came), ("a2", "ya", vec![])])));
        let all = turn(
            "t-1",
            "ya",
            &[(Some("a1"), None), (Some("a1"), None), (Some("a2"), None)],
        );
        assert_eq!(shown_turns(&c), all);
        assert_eq!(c.files_waiting(), Some((false, false)));
        // An older answer, and the same `turn_end` again.
        assert!(!c.on_files("c-1", &replies(&[("a1", "", vec![pending()])])));
        assert!(!c.on_event(Some(7), end_with("t-1", Some("a2"), &end)).view);
        assert_eq!(shown_turns(&c), all);
        // Of another conversation.
        assert!(!c.on_files("c-2", &replies(&[("a2", "", vec![pending()])])));
    }

    /// The history came with the reply, still without its file, and then its `turn_end` with it.
    #[test]
    fn the_end_of_a_reply_the_history_has() {
        let pending = vec![file(None, None, Some(FILE_PENDING))];
        let here = [file(Some("a1"), Some(0), None)];
        for message in [Some("a1"), None] {
            let mut c = answering("ya", replies(&[("a1", "ya", pending.clone())]));
            assert_eq!(shown_turns(&c).len(), 2);
            c.on_event(Some(6), end_with("t-1", message, &here));
            assert_eq!(shown_turns(&c), turn("", "ya", &[(Some("a1"), None)]));
        }
        // Another text: the history has only the file, sent before the text. Nothing is lost.
        let mut c = answering("y el texto", replies(&[("a1", "", pending.clone())]));
        c.on_event(Some(6), end_with("t-1", None, &here));
        let mut both = turn("", "", &[(Some("a1"), None)]);
        both.extend(turn("t-1", "y el texto", &[]));
        assert_eq!(shown_turns(&c), both);
        // Its end came before the history did.
        for (id, rows) in [("a1", 1), ("a0", 2)] {
            let mut c = Chat::default();
            c.open("c-1");
            c.on_state("c-1", state("c-1", 5, Some(("t-1", "ya")), &[]));
            c.on_event(Some(6), end_with("t-1", Some("a1"), &here));
            c.on_history("c-1", replies(&[(id, "ya", vec![])]));
            let all = shown_turns(&c);
            assert_eq!(all.len(), rows, "in this history or not");
            assert_eq!(all[rows - 1].2, [(Some("a1".into()), None)]);
        }
    }

    /// An `error` closes the turn before its `turn_end`: what it had delivered still shows.
    #[test]
    fn a_failed_turn_keeps_its_files() {
        let mut c = answering("a medias", replies(&[]));
        c.on_event(
            Some(6),
            ev(
                json!({"type":"error","code":"TURN_ERROR","message":"timeout","turn_id":"t-1",
                "conversation":"c-1"}),
            ),
        );
        c.on_event(
            Some(7),
            end_with("t-1", None, &[file(Some("a1"), Some(0), None)]),
        );
        assert_eq!(
            shown_turns(&c),
            turn("t-1", "a medias", &[(Some("a1"), None)])
        );
    }

    /// What nobody could ask for says so, odd ids never reach a path, and a steered or trimmed
    /// turn's files never bring a row back.
    #[test]
    fn odd_files() {
        let mut c = answering("ya", replies(&[]));
        let odd = [
            file(Some("../x"), Some(0), None),
            file(None, Some(0), None),
            file(Some("a1"), None, None),
            file(Some("a1"), Some(1), Some("del_futuro")),
        ];
        c.on_event(Some(6), end_with("t-1", None, &odd));
        let lost = Some(FILE_NOT_FOUND);
        let want = [
            (None, lost),
            (None, lost),
            (Some("a1"), lost),
            (Some("a1"), Some("del_futuro")),
        ];
        assert_eq!(shown_turns(&c), turn("t-1", "ya", &want));
        assert_eq!(c.files_waiting(), Some((false, false)));
        assert!(!c.on_event(Some(7), end_with("t-9", None, &odd)).view);
        assert!(!c.on_event(Some(8), end_with("", None, &odd)).view);
        // A reply that is only a file has nothing to say.
        let mut c = answering("", replies(&[]));
        c.on_event(
            Some(6),
            end_with("t-1", None, &[file(Some("a1"), Some(0), None)]),
        );
        assert_eq!(c.finished_reply("c-1", Some("t-1"), None), None);
        assert!(c.files_waiting().is_some());
        c.open("c-1");
        assert_eq!(c.files_waiting(), None);
    }

    /// The same turn ending again and again, each time with files of other messages.
    #[test]
    fn a_turn_keeps_a_bounded_number_of_files() {
        let mut c = answering("ya", replies(&[]));
        for n in 0..50 {
            let ids: Vec<String> = (0..10).map(|i| format!("a{n}-{i}")).collect();
            let files: Vec<_> = ids.iter().map(|i| file(Some(i), Some(0), None)).collect();
            c.on_event(Some(6 + n), end_with("t-1", None, &files));
        }
        assert_eq!(shown_turns(&c)[0].2.len(), STEPS_MAX);
        assert_eq!(shown_turns(&c)[0].2[0].0.as_deref(), Some("a0-0"));
    }

    /// The history has the message and no file in it (the turn was stopped): nothing is coming.
    #[test]
    fn a_message_without_files_ends_the_wait() {
        let mut c = answering("ya", replies(&[]));
        let end = [
            file(Some("a1"), None, Some(FILE_PENDING)),
            file(Some("a2"), Some(0), None),
        ];
        c.on_event(Some(6), end_with("t-1", Some("a2"), &end));
        assert!(c.on_files("c-1", &replies(&[("a1", "", vec![])])));
        assert_eq!(shown_turns(&c), turn("t-1", "ya", &[(Some("a2"), None)]));
        assert_eq!(c.files_waiting(), Some((false, false)));
    }

    /// Its end came while the conversation opened and names no message, or only its files': the
    /// history does not say whether it has the rest, so nothing of the turn is lost.
    #[test]
    fn an_end_without_message_while_opening_loses_nothing() {
        let opening = |text: &str, end: &[serde_json::Value], h: History| {
            let mut c = Chat::default();
            c.open("c-1");
            c.on_state("c-1", state("c-1", 5, Some(("t-1", text)), &[]));
            c.on_event(Some(6), end_with("t-1", None, end));
            c.on_history("c-1", h);
            shown_turns(&c)
        };
        let pending = [file(None, None, Some(FILE_PENDING))];
        assert_eq!(
            opening("", &pending, replies(&[])),
            turn("t-1", "", &[(None, Some(FILE_PENDING))])
        );
        let here = [file(Some("a1"), Some(0), None)];
        let row = || replies(&[("a1", "", here.to_vec())]);
        let mut both = turn("", "", &[(Some("a1"), None)]);
        assert_eq!(opening("", &here, row()), both);
        both.extend(turn("t-1", "y el texto", &[]));
        assert_eq!(opening("y el texto", &here, row()), both);
        // The text is in another message of the same reply, not in the one with the file.
        let user = |id: &str| -> HistoryMessage {
            serde_json::from_value(json!({"id":id,"role":"user","text":"hazlo"})).unwrap()
        };
        let mut h = replies(&[
            ("z1", "Hecho", vec![]),
            ("a0", "", here.to_vec()),
            ("a1", "Hecho", vec![]),
        ]);
        h.messages[1].id = Some("a0".into());
        h.messages.insert(1, user("u1"));
        let texts = |shown: Shown| shown.into_iter().map(|t| t.1).collect::<Vec<_>>();
        let end = [file(Some("a0"), Some(0), None)];
        assert_eq!(
            texts(opening("Hecho", &end, h.clone())),
            ["Hecho", "", "Hecho"]
        );
        // The same text of an earlier reply is not this one's.
        h.messages.pop();
        let shown = opening("Hecho", &end, h);
        assert_eq!(shown.last().unwrap().0, "t-1");
        assert_eq!(texts(shown), ["Hecho", "", "Hecho"]);
    }

    /// The files that came pushed old messages out of the view: there is older history now.
    #[test]
    fn files_that_push_history_out_say_there_is_more() {
        let long = "x".repeat(CONVERSATION_MAX_TEXT_BYTES - 400);
        let mut c = answering("ya", replies(&[("a0", &long, vec![])]));
        c.on_event(
            Some(6),
            end_with(
                "t-1",
                Some("a1"),
                &[file(Some("a1"), None, Some(FILE_PENDING))],
            ),
        );
        assert!(!c.open.as_ref().unwrap().has_older);
        let came = (0..8).map(|i| file(None, Some(i), None)).collect();
        assert!(c.on_files("c-1", &replies(&[("a1", "ya", came)])));
        assert_eq!(shown_turns(&c).len(), 1);
        assert!(c.open.as_ref().unwrap().has_older);
    }

    /// An id too long to keep whole names another message once cut: it is never asked with.
    #[test]
    fn a_long_id_from_history_is_not_asked_for() {
        let long = "a".repeat(ID_MAX_BYTES + 1);
        let c = answering(
            "ya",
            replies(&[(&long, "", vec![file(None, Some(0), None)])]),
        );
        assert_eq!(shown_turns(&c)[0].2, [(None, Some(FILE_NOT_FOUND.into()))]);
    }

    /// What is not a code is not shown nor printed as one.
    #[test]
    fn an_odd_error_is_a_file_that_did_not_come() {
        let (max, over) = ("e".repeat(64), "e".repeat(65));
        for (said, want) in [
            ("del_futuro_2", "del_futuro_2"),
            (&max, &max),
            (&over, FILE_NOT_DELIVERED),
            ("", FILE_NOT_DELIVERED),
            ("Attachment", FILE_NOT_DELIVERED),
            ("/home/ana/i.pdf", FILE_NOT_DELIVERED),
            ("un\nerror", FILE_NOT_DELIVERED),
        ] {
            let c = answering(
                "ya",
                replies(&[("a1", "", vec![file(None, Some(0), Some(said))])]),
            );
            assert_eq!(shown_turns(&c)[0].2[0].1.as_deref(), Some(want), "{said:?}");
        }
    }

    /// The files count in the view's budget and in an older page's.
    #[test]
    fn files_count_in_the_budgets() {
        let long = |i: usize| {
            let f = json!({"index":i,"name":"\"".repeat(200),"mime":"m".repeat(200),"size":1});
            vec![f; 8]
        };
        let ids: Vec<String> = (0..40).map(|i| format!("a{i}")).collect();
        let rows: Vec<_> = ids
            .iter()
            .enumerate()
            .map(|(i, id)| (id.as_str(), "", long(i)))
            .collect();
        let c = answering("ya", replies(&rows));
        let o = c.open.as_ref().unwrap();
        assert!(o.has_older && o.entries.len() < 20, "{}", o.entries.len());
        assert!(text_bytes(&o.entries) <= CONVERSATION_MAX_TEXT_BYTES);
        let page = older_page("c-1", replies(&rows));
        assert!(page.has_more && page.entries.len() < 20);
        let ViewEntry::Turn(t) = page.entries.last().unwrap() else {
            panic!("not a turn")
        };
        assert_eq!((t.history_id.as_deref(), t.files.len()), (Some("a39"), 8));
    }
    /// `(mine, reply)` of every view turn.
    fn shown(c: &Chat) -> Vec<(String, String)> {
        let mut v = ConversationView::default();
        c.render(&mut v);
        pairs(&v)
    }
    /// The turns of the view, in order.
    fn turns(c: &Chat) -> Vec<TurnView> {
        let mut v = ConversationView::default();
        c.render(&mut v);
        v.entries
            .into_iter()
            .filter_map(|e| match e {
                ViewEntry::Turn(t) => Some(t),
                _ => None,
            })
            .collect()
    }
    fn pair(m: &str, r: &str) -> (String, String) {
        (m.to_owned(), r.to_owned())
    }
    /// `c-1` opened live with `msgs` of history at `as_of`.
    fn opened(as_of: u64, msgs: &[(&str, &str)]) -> Chat {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1")]);
        c.open("c-1");
        assert!(c.on_state("c-1", state("c-1", as_of, None, &[])));
        assert!(c.on_history("c-1", history("c-1", msgs)));
        c
    }

    /// The view in order: `m:text` for a message, `t:reply` (`…` while it runs) for a turn.
    fn rows(c: &Chat) -> Vec<String> {
        let mut v = ConversationView::default();
        c.render(&mut v);
        v.entries
            .iter()
            .map(|e| match e {
                ViewEntry::Message(m) => format!("m:{}", m.text),
                ViewEntry::Turn(t) => {
                    format!(
                        "t:{}{}",
                        t.reply,
                        if t.outcome.is_none() { "…" } else { "" }
                    )
                }
                _ => String::new(),
            })
            .collect()
    }

    /// S4 PR 7 (Sito's test): a message `steer` folds into the running turn sits where it was
    /// taken; the rest of the reply goes below it, as history will show it.
    #[test]
    fn a_steered_message_splits_the_running_turn() {
        let mut c = opened(10, &[]);
        c.on_event(
            Some(11),
            msg("c-1", "r-1", "diez puntos", "delivered", true),
        );
        c.on_event(Some(12), start("c-1", "t-1"));
        c.on_event(Some(13), token("c-1", "t-1", "uno, dos"));
        c.on_event(
            Some(14),
            msg("c-1", "r-2", "¿el más útil?", "pending", true),
        );
        // A pending one waits below the running reply: no split.
        c.on_event(Some(15), token("c-1", "t-1", ", tres"));
        assert_eq!(
            rows(&c),
            ["m:diez puntos", "t:uno, dos, tres…", "m:¿el más útil?"]
        );
        c.on_event(
            Some(16),
            msg("c-1", "r-2", "¿el más útil?", "delivered", true),
        );
        let progress = ev(
            json!({"type":"turn_progress","turn_id":"t-1","conversation":"c-1","phase":"thinking"}),
        );
        assert!(
            c.on_event(Some(17), progress).view,
            "the split alone is a change"
        );
        c.on_event(Some(18), token("c-1", "t-1", "el uno"));
        c.on_event(Some(19), end_ev("c-1", "t-1"));
        assert_eq!(
            rows(&c),
            [
                "m:diez puntos",
                "t:uno, dos, tres",
                "m:¿el más útil?",
                "t:el uno"
            ]
        );
        // «Escuchar» by the live id names the last part (`turn_end.message_id` is its reply).
        let (_, _, text) = c.finished_reply("c-1", Some("t-1"), None).unwrap();
        assert_eq!(text, "el uno");
    }

    fn step(conv: &str, turn: &str, n: u32, state: &str) -> Event {
        ev(
            json!({"type":"turn_step","turn_id":turn,"conversation":conv,"step":n,
            "name":"exec","state":state,"detail":"ls","input":"ls -la","output":null}),
        )
    }
    /// `(step, at, state)` of each turn's steps in the view.
    fn steps_shown(c: &Chat) -> Vec<Vec<(u32, u32, fogar_ports::ipc::StepState)>> {
        turns(c)
            .iter()
            .map(|t| t.steps.iter().map(|s| (s.step, s.at, s.state)).collect())
            .collect()
    }

    /// Live steps sit where the reply was when they first came (UTF-16), updates keep that place;
    /// a steer moves the steps so far to the top of the rest (as the gateway's panel does), and
    /// an undone split gives them back after the text.
    #[test]
    fn steps_follow_the_reply_and_its_splits() {
        use fogar_ports::ipc::StepState::{Done, Running};
        let mut c = opened(10, &[]);
        c.on_event(Some(11), msg("c-1", "r-1", "hola", "delivered", true));
        c.on_event(Some(12), start("c-1", "t-1"));
        assert!(c.on_event(Some(13), step("c-1", "t-1", 1, "running")).view);
        c.on_event(Some(14), token("c-1", "t-1", "año 😀"));
        assert!(c.on_event(Some(15), step("c-1", "t-1", 1, "done")).view);
        c.on_event(Some(16), step("c-1", "t-1", 2, "running"));
        assert_eq!(steps_shown(&c), [vec![(1, 0, Done), (2, 6, Running)]]);
        // A steer: the steps so far go to the rest, at its top; a new one comes there.
        c.on_event(Some(17), msg("c-1", "r-2", "y más", "delivered", true));
        c.on_event(Some(18), step("c-1", "t-1", 2, "done"));
        c.on_event(Some(19), token("c-1", "t-1", "sí"));
        c.on_event(Some(20), step("c-1", "t-1", 3, "running"));
        assert_eq!(
            steps_shown(&c),
            [vec![], vec![(1, 0, Done), (2, 0, Done), (3, 2, Running)]]
        );
        // The turn ends with a step still running: it stays running (the app shows it unfinished).
        c.on_event(Some(21), end_ev("c-1", "t-1"));
        assert_eq!(steps_shown(&c)[1][2].2, Running);
        // A late step of an ended turn changes nothing.
        assert!(!c.on_event(Some(22), step("c-1", "t-1", 4, "running")).view);

        // An empty split undone (a late event of a replaced run): its steps go back after the text.
        let mut c = opened(10, &[]);
        c.on_event(Some(11), start("c-1", "t-1"));
        c.on_event(Some(12), token("c-1", "t-1", "abc"));
        c.on_event(Some(13), msg("c-1", "r-1", "otra", "delivered", true));
        c.on_event(Some(14), step("c-1", "t-1", 1, "running"));
        assert_eq!(steps_shown(&c), [vec![], vec![(1, 0, Running)]]);
        c.on_event(Some(15), start("c-1", "t-2"));
        assert_eq!(steps_shown(&c), [vec![(1, 3, Running)], vec![]]);
    }

    /// Review F1/M2/M1: a live `turn_start` full of heavy steps stays within the text budget, its
    /// headers within theirs, and the reply keeps its half of the view.
    #[test]
    fn heavy_steps_never_eat_the_reply_or_the_budget() {
        let mut c = opened(10, &[]);
        let full = "\u{1}".repeat(fogar_ports::ipc::STEP_IO_MAX_BYTES);
        let steps: Vec<_> = (1..=200)
            .map(|n| {
                json!({"type":"turn_step","turn_id":"t-1","step":n,"name":"n".repeat(128),
                "state":"done","detail":"d".repeat(600),"input":full,"output":full})
            })
            .collect();
        c.on_event(
            Some(11),
            ev(
                json!({"type":"turn_start","turn_id":"t-1","conversation":"c-1",
                "origin":"user","by":null,"steps":steps}),
            ),
        );
        let reply = "r".repeat(CONVERSATION_MAX_TEXT_BYTES / 2 - 64);
        c.on_event(Some(12), token("c-1", "t-1", &reply));
        let o = c.open.as_ref().unwrap();
        let held: usize = o
            .entries
            .iter()
            .filter_map(|e| match e {
                Entry::Turn(t) => Some(t.steps.iter().map(StepEntry::text_bytes).sum::<usize>()),
                Entry::Msg(_) => None,
            })
            .sum();
        let shed_details = crate::queues::TURN_STEPS * fogar_ports::ipc::STEP_DETAIL_VIEW_MAX_BYTES;
        assert!(
            held <= crate::queues::STEPS_TEXT_BYTES + shed_details,
            "{held}"
        );
        let t = &turns(&c)[0];
        assert_eq!(
            t.reply.len(),
            reply.len(),
            "the reply is never cut for headers"
        );
        assert_eq!(t.steps.last().map(|s| s.step), Some(200));
        // A long id is charged what it holds (the buffer stays bounded while opening).
        let long = ev(
            json!({"type":"turn_step","turn_id":"t".repeat(100_000),"conversation":"c-1",
            "step":1,"state":"running"}),
        );
        assert!(ev_bytes(&long) > 100_000);
    }

    /// A state's running turn brings its steps (no `at`): placed after the text it has; a step
    /// marks its conversation running like a token.
    #[test]
    fn snapshot_steps_go_after_the_text_and_steps_mark_running() {
        use fogar_ports::ipc::StepState::Done;
        let mut c = Chat::default();
        c.set_list(&[conv("c-1"), conv("c-2")]);
        c.open("c-1");
        let st: ConversationState = serde_json::from_value(json!({"id":"c-1","agent":"main",
            "created_at":"x","as_of":5,"pending":[],
            "turn":{"turn_id":"t-1","text":"Lo que lleva","steps":[
                {"type":"turn_step","turn_id":"t-1","step":1,"name":"web_search","state":"done","ms":1800},
                {"type":"turn_step","turn_id":"t-1","step":1,"state":"done","ms":1800}]}}))
        .unwrap();
        assert!(c.on_state("c-1", st));
        assert!(c.on_history("c-1", history("c-1", &[])));
        assert_eq!(steps_shown(&c), [vec![(1, 12, Done)]]);
        assert!(c.on_event(Some(6), step("c-2", "t-9", 1, "running")).list);
    }

    /// The queue's own path (and «Enviar ya»): the message is delivered right before its own
    /// turn; the turn before it gets no empty second part.
    #[test]
    fn a_message_delivered_for_its_own_turn_does_not_split() {
        let mut c = opened(10, &[]);
        c.on_event(Some(11), msg("c-1", "r-1", "uno", "delivered", true));
        c.on_event(Some(12), start("c-1", "t-1"));
        c.on_event(Some(13), token("c-1", "t-1", "a"));
        c.on_event(Some(14), msg("c-1", "r-2", "dos", "pending", true));
        c.on_event(Some(15), end_ev("c-1", "t-1"));
        c.on_event(Some(16), msg("c-1", "r-2", "dos", "delivered", true));
        c.on_event(Some(17), start("c-1", "t-2"));
        c.on_event(Some(18), token("c-1", "t-2", "b"));
        assert_eq!(rows(&c), ["m:uno", "t:a", "m:dos", "t:b…"]);
        // «Enviar ya»: delivered while t-2 still runs, then t-2 is replaced by t-3.
        c.on_event(Some(19), msg("c-1", "r-3", "tres", "delivered", true));
        c.on_event(Some(20), start("c-1", "t-3"));
        c.on_event(Some(21), token("c-1", "t-3", "c"));
        let o = rows(&c);
        assert_eq!(o[4..], ["m:tres", "t:c…"]);
        assert_eq!(o.len(), 6, "no empty part: {o:?}");
    }

    /// Review #55 M1: «Enviar ya» while a late event of the old run arrives after the new
    /// message's `delivered` and before its own `turn_start`: no empty part stays behind, and the
    /// old turn is the replaced one. L2: no reply to hear by the live id while a part runs.
    #[test]
    fn a_late_event_of_the_replaced_turn_leaves_no_empty_part() {
        let mut c = opened(10, &[]);
        c.on_event(Some(11), msg("c-1", "r-1", "uno", "delivered", true));
        c.on_event(Some(12), start("c-1", "t-1"));
        c.on_event(Some(13), token("c-1", "t-1", "a"));
        c.on_event(Some(14), msg("c-1", "r-2", "dos", "delivered", true));
        let late = ev(
            json!({"type":"turn_progress","turn_id":"t-1","conversation":"c-1","phase":"thinking"}),
        );
        c.on_event(Some(15), late);
        assert!(
            c.finished_reply("c-1", Some("t-1"), None).is_none(),
            "its last part runs"
        );
        c.on_event(Some(16), start("c-1", "t-2"));
        c.on_event(Some(17), token("c-1", "t-2", "b"));
        assert_eq!(rows(&c), ["m:uno", "t:a", "m:dos", "t:b…"]);
        assert_eq!(turns(&c)[0].outcome, Some(TurnOutcome::Replaced));
    }

    /// Review #55 M1b: the old run's own `turn_end` comes after the late event and before the
    /// new turn: it ends the row with the text, and no empty row is left.
    #[test]
    fn the_old_turns_end_after_a_late_event_lands_on_its_text() {
        let mut c = opened(10, &[]);
        c.on_event(Some(11), msg("c-1", "r-1", "uno", "delivered", true));
        c.on_event(Some(12), start("c-1", "t-1"));
        c.on_event(Some(13), token("c-1", "t-1", "a"));
        c.on_event(Some(14), msg("c-1", "r-2", "dos", "delivered", true));
        let late = ev(
            json!({"type":"turn_progress","turn_id":"t-1","conversation":"c-1","phase":"thinking"}),
        );
        c.on_event(Some(15), late);
        let end = ev(
            json!({"type":"turn_end","turn_id":"t-1","conversation":"c-1",
            "reason":"interrupted","message_id":"h-1"}),
        );
        c.on_event(Some(16), end);
        c.on_event(Some(17), start("c-1", "t-2"));
        assert_eq!(rows(&c), ["m:uno", "t:a", "m:dos", "t:…"]);
        let t = &turns(&c)[0];
        assert_eq!(t.outcome, Some(TurnOutcome::Interrupted));
        assert_eq!(t.history_id.as_deref(), Some("h-1"));
    }

    #[test]
    fn history_pairs_messages_with_replies() {
        let c = opened(10, &[("user", "hola"), ("assistant", "qué tal")]);
        assert_eq!(shown(&c), [pair("hola", "qué tal")]);
        assert!(c.open.as_ref().unwrap().is_live());
    }

    /// Review focus 1: events up to `as_of` are already in the state; they never apply twice.
    #[test]
    fn events_up_to_as_of_are_dropped() {
        let mut c = opened(10, &[("user", "hola"), ("assistant", "qué tal")]);
        for id in [9, 10] {
            let fx = c.on_event(Some(id), msg("c-1", "r-1", "viejo", "delivered", false));
            assert!(!fx.view, "{id}");
        }
        let fx = c.on_event(Some(11), msg("c-1", "r-2", "nuevo", "delivered", false));
        assert!(fx.view);
        assert_eq!(shown(&c)[1], pair("nuevo", ""));
        // The same filter while opening: buffered events up to `as_of` go.
        let mut c = Chat::default();
        c.open("c-1");
        c.on_event(Some(5), msg("c-1", "r-1", "viejo", "delivered", false));
        c.on_event(Some(12), msg("c-1", "r-2", "nuevo", "pending", false));
        c.on_state("c-1", state("c-1", 10, None, &[]));
        c.on_event(Some(9), msg("c-1", "r-3", "viejo", "delivered", false));
        c.on_history("c-1", history("c-1", &[]));
        assert_eq!(shown(&c), [pair("nuevo", "")]);
    }

    /// Review focus 1: everything that arrives while the state and the history are in flight is
    /// shown once, in order, after them.
    #[test]
    fn open_during_live_events_loses_nothing() {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1")]);
        c.open("c-1");
        // A turn runs; a second message waits behind it.
        c.on_event(Some(21), token("c-1", "t-1", " mundo"));
        c.on_state(
            "c-1",
            state("c-1", 20, Some(("t-1", "Hola")), &[("r-2", "otra")]),
        );
        c.on_event(Some(22), token("c-1", "t-1", "!"));
        // The history (fetched after the state) has t-1's message, not its reply.
        c.on_history("c-1", history("c-1", &[("user", "uno")]));
        assert_eq!(shown(&c), [pair("uno", "Hola mundo!"), pair("otra", "")]);
        c.on_event(Some(23), end_ev("c-1", "t-1"));
        c.on_event(Some(24), msg("c-1", "r-2", "otra", "delivered", true));
        c.on_event(Some(25), start("c-1", "t-2"));
        c.on_event(Some(26), token("c-1", "t-2", "vale"));
        assert_eq!(
            shown(&c),
            [pair("uno", "Hola mundo!"), pair("otra", "vale")]
        );
        let t = turns(&c);
        assert_eq!(t[0].outcome, Some(TurnOutcome::Done));
        assert_eq!((t[1].turn_id.as_str(), t[1].outcome), ("t-2", None));
    }

    /// The rule for a turn ending while the conversation opens (GUESSED order): ended before
    /// the history reply -> history's copy; ended after -> the live copy. Never both.
    #[test]
    fn turn_finishing_during_open_is_shown_once() {
        // (a) The running turn of the state ends before the history reply.
        let mut c = Chat::default();
        c.open("c-1");
        c.on_state("c-1", state("c-1", 20, Some(("t-1", "Hola")), &[]));
        c.on_event(Some(21), token("c-1", "t-1", " mundo"));
        c.on_event(Some(22), end_ev("c-1", "t-1"));
        c.on_history(
            "c-1",
            history("c-1", &[("user", "uno"), ("assistant", "Hola mundo")]),
        );
        assert_eq!(shown(&c), [pair("uno", "Hola mundo")]);
        // (b) A whole turn (message, start, reply, end) inside the window.
        let mut c = Chat::default();
        c.open("c-1");
        c.on_state("c-1", state("c-1", 20, None, &[]));
        c.on_event(Some(21), msg("c-1", "r-1", "dos", "delivered", false));
        c.on_event(Some(22), start("c-1", "t-2"));
        c.on_event(Some(23), token("c-1", "t-2", "ok"));
        c.on_event(Some(24), end_ev("c-1", "t-2"));
        c.on_history(
            "c-1",
            history("c-1", &[("user", "dos"), ("assistant", "ok")]),
        );
        assert_eq!(shown(&c), [pair("dos", "ok")]);
        // (c) It ends after the history reply: the live copy, once.
        let mut c = Chat::default();
        c.open("c-1");
        c.on_state("c-1", state("c-1", 20, Some(("t-1", "Ho")), &[]));
        c.on_history("c-1", history("c-1", &[("user", "uno")]));
        c.on_event(Some(21), token("c-1", "t-1", "la"));
        c.on_event(Some(22), end_ev("c-1", "t-1"));
        assert_eq!(shown(&c), [pair("uno", "Hola")]);
        // (d) Started (not ended) before the history reply: its message comes from history.
        let mut c = Chat::default();
        c.open("c-1");
        c.on_state("c-1", state("c-1", 20, None, &[("r-1", "dos")]));
        c.on_event(Some(21), msg("c-1", "r-1", "dos", "delivered", true));
        c.on_event(Some(22), start("c-1", "t-2"));
        c.on_history("c-1", history("c-1", &[("user", "dos")]));
        c.on_event(Some(23), token("c-1", "t-2", "ok"));
        assert_eq!(shown(&c), [pair("dos", "ok")]);
    }

    #[test]
    fn stale_or_unawaited_replies_change_nothing() {
        let mut c = Chat::default();
        assert!(!c.on_state("c-1", state("c-1", 1, None, &[])));
        c.open("c-2");
        assert!(!c.on_state("c-1", state("c-1", 1, None, &[])));
        assert!(!c.on_history("c-2", history("c-2", &[])), "state first");
        assert!(c.on_state("c-2", state("c-2", 1, None, &[])));
        assert!(!c.on_state("c-2", state("c-2", 1, None, &[])), "once");
    }

    #[test]
    fn open_buffer_overflow_asks_to_reopen_once() {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1")]);
        c.open("c-1");
        let mut reopen = 0;
        for i in 0..(BUFFER_EVENTS as u64 + 10) {
            reopen += usize::from(c.on_event(Some(i), token("c-1", "t", "x")).reopen);
        }
        assert_eq!(reopen, 1);
        let big = "x".repeat(BUFFER_BYTES);
        c.open("c-1");
        assert!(c.on_event(Some(1), token("c-1", "t", &big)).reopen);
    }

    #[test]
    fn other_device_message_shows_its_name() {
        let mut c = opened(1, &[]);
        c.on_event(
            Some(2),
            msg("c-1", "r-1", "pon la serie", "delivered", false),
        );
        let Entry::Msg(m) = &c.open.as_ref().unwrap().entries[0] else {
            panic!()
        };
        assert_eq!((m.mine, m.from_name.as_deref()), (false, Some("Cocina")));
        c.on_event(Some(3), msg("c-1", "r-2", "mío", "delivered", true));
        let Entry::Msg(m) = &c.open.as_ref().unwrap().entries[1] else {
            panic!()
        };
        assert!(m.mine);
    }

    #[test]
    fn pending_then_delivered_then_withdrawn_disappears() {
        let mut c = opened(1, &[]);
        c.on_event(Some(2), start("c-1", "t-1"));
        c.on_event(Some(3), msg("c-1", "r-1", "espera", "pending", true));
        let status = |c: &Chat| match &c.open.as_ref().unwrap().entries[1] {
            Entry::Msg(m) => m.status,
            Entry::Turn(_) => panic!(),
        };
        assert_eq!(status(&c), MsgStatus::Pending);
        c.on_event(Some(4), msg("c-1", "r-1", "espera", "delivered", true));
        assert_eq!(status(&c), MsgStatus::Delivered);
        c.on_event(Some(5), msg("c-1", "r-2", "otra", "pending", false));
        // Withdrawn by whoever: gone from the view.
        assert!(
            c.on_event(Some(6), msg("c-1", "r-2", "otra", "withdrawn", false))
                .view
        );
        assert_eq!(c.open.as_ref().unwrap().entries.len(), 2);
        assert!(
            !c.on_event(Some(7), msg("c-1", "r-9", "x", "withdrawn", false))
                .view
        );
    }

    /// Each chat says its agent and the device it began on, cleaned and cut; the list goes out
    /// again when one of them changes, and `Debug` never shows the device's name.
    #[test]
    fn the_list_names_the_agent_and_the_device() {
        let named = |agent: &str, device: &str| {
            let mut c = conv("c-1");
            c.agent = agent.into();
            c.client_name = device.into();
            c
        };
        let mut c = Chat::default();
        let mut l = ConversationList::default();
        let mut show = |c: &mut Chat, of: Conversation| {
            c.set_list(&[of]);
            let pushed = c.render_list(&mut l);
            let s = l.conversations[0].clone();
            assert!(!format!("{:?} {s:?}", c.list[0]).contains("Tele"));
            (pushed, s.agent, s.device)
        };
        let some = |s: &str| Some(s.to_owned());
        let want = (true, some("main"), some("Tele del salón"));
        assert_eq!(show(&mut c, named("main", "Tele\u{202e} del salón")), want);
        assert!(!show(&mut c, named("main", "Tele del salón")).0, "the same");
        assert!(show(&mut c, named("casa", "Tele del salón")).0);
        // A gateway that does not say the device.
        assert_eq!(show(&mut c, named("casa", "")), (true, some("casa"), None));
        let (_, agent, device) = show(&mut c, named(&"a".repeat(999), &"ñ".repeat(999)));
        assert_eq!(agent.unwrap().len(), AGENT_MAX_BYTES);
        assert_eq!(device.unwrap().len(), ID_MAX_BYTES);
        c.created(&named("main", "Mac"), false);
        assert!(c.render_list(&mut l));
        assert_eq!(l.conversations[0].device, some("Mac"));
    }

    /// Sito: a conversation where any device talks shows running and moves to the top; the
    /// marks survive a refresh of the list; events of other conversations keep no text.
    #[test]
    fn list_marks_running_and_moves_to_top() {
        let mut c = Chat::default();
        assert!(c.set_list(&[conv("c-1"), conv("c-2"), conv("c-3")]));
        let fx = c.on_event(Some(1), start("c-3", "t-1"));
        assert!(fx.list && !fx.view && !fx.refresh_list);
        let ids: Vec<_> = c.list.iter().map(|i| (i.id.as_str(), i.running)).collect();
        assert_eq!(ids, [("c-3", true), ("c-1", false), ("c-2", false)]);
        c.set_list(&[conv("c-1"), conv("c-3"), conv("c-2")]);
        assert!(c.list[1].running, "kept across a refresh");
        assert!(c.on_event(Some(2), end_ev("c-3", "t-1")).list);
        assert!(c.list.iter().all(|i| !i.running));
        // Unknown conversation: refresh; nothing is kept.
        let fx = c.on_event(Some(3), msg("c-9", "r", "secreto", "delivered", false));
        assert!(fx.refresh_list && !fx.view);
        assert!(!format!("{c:?}").contains("secreto"));
        // At most LIST_MAX items.
        let many: Vec<_> = (0..80).map(|i| conv(&format!("c-{i}"))).collect();
        c.set_list(&many);
        assert_eq!(c.list.len(), LIST_MAX);
    }

    /// Creating with a message: its `message` arrives before the 201; the conversation opens
    /// live with it (matched by id, no local echo).
    #[test]
    fn created_conversation_opens_with_its_early_events() {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1")]);
        c.begin_create();
        c.on_event(Some(5), msg("c-new", "r-1", "hola", "delivered", true));
        c.on_event(Some(6), token("c-1", "t-x", "otro"));
        let fx = c.created(&conv("c-new"), true);
        assert!(fx.view && fx.list && !fx.reopen);
        assert_eq!(c.list[0].id, "c-new");
        assert_eq!(c.open_id(), Some("c-new"));
        c.on_event(Some(7), start("c-new", "t-1"));
        c.on_event(Some(8), token("c-new", "t-1", "buenas"));
        assert_eq!(shown(&c), [pair("hola", "buenas")]);
        // Overflowed while creating: a normal open.
        let mut c = Chat::default();
        c.begin_create();
        for i in 0..(BUFFER_EVENTS as u64 + 1) {
            c.on_event(Some(i), token("c-new", "t", "x"));
        }
        let fx = c.created(&conv("c-new"), true);
        assert!(fx.reopen);
        assert!(!c.open.as_ref().unwrap().is_live());
    }

    #[test]
    fn push_turns_and_errors() {
        let mut c = opened(1, &[]);
        c.on_event(Some(2), push_start("c-1", "t-1"));
        c.on_event(Some(3), token("c-1", "t-1", "recordatorio"));
        c.on_event(Some(4), end_ev("c-1", "t-1"));
        c.on_event(Some(5), msg("c-1", "r-1", "hola", "delivered", true));
        c.on_event(Some(6), start("c-1", "t-2"));
        c.on_event(
            Some(7),
            ev(
                json!({"type":"error","code":"TURN_ERROR","message":"orchestrator_unavailable",
                "turn_id":"t-2","conversation":"c-1"}),
            ),
        );
        let t = turns(&c);
        assert_eq!(t[0].source, TurnSource::Push);
        assert_eq!(t[0].reply, "recordatorio");
        assert_eq!(
            (t[1].by_name.as_deref(), t[1].by_self),
            (Some("Cocina"), false)
        );
        assert_eq!(
            (t[1].outcome, t[1].error_code.as_deref()),
            (Some(TurnOutcome::Error), Some("orchestrator_unavailable"))
        );
        assert_eq!(shown(&c)[1], pair("hola", ""));
        assert!(c.send_failed("no salió", "missing_scope"));
        let mut v = ConversationView::default();
        c.render(&mut v);
        assert!(matches!(v.entries.last(), Some(ViewEntry::Message(m))
            if m.state == MessageState::Failed && m.mine
                && m.error_code.as_deref() == Some("missing_scope")));
        assert_eq!(v.id.as_deref(), Some("c-1"));
    }

    /// A create that failed shows its text while nothing is open; opening clears it.
    #[test]
    fn failed_create_shows_while_nothing_is_open() {
        let mut c = Chat::default();
        c.begin_create();
        c.create_failed();
        assert!(c.send_failed("hola", "not_sent"));
        let mut v = ConversationView::default();
        assert!(c.render(&mut v));
        assert_eq!((v.id.as_deref(), shown(&c)), (None, vec![pair("hola", "")]));
        assert!(c.close());
        assert!(shown(&c).is_empty());
        c.send_failed("otra", "not_sent");
        c.open("c-1");
        assert!(shown(&c).is_empty());
    }

    /// The list for the UI changes only when the list does (a token never rebuilds it).
    #[test]
    fn list_render_only_on_change() {
        let mut c = opened(1, &[]);
        let mut l = ConversationList::default();
        assert!(c.render_list(&mut l));
        let shown = &l.conversations;
        assert_eq!(
            (shown.len(), shown[0].id.as_str(), shown[0].running),
            (1, "c-1", false)
        );
        assert!(!c.render_list(&mut l));
        c.on_event(Some(2), start("c-1", "t-1"));
        assert!(c.render_list(&mut l));
        assert!(l.conversations[0].running);
        c.on_event(Some(3), token("c-1", "t-1", "x"));
        assert!(!c.render_list(&mut l));
    }

    /// A refresh that fails does not take back a list that came; an empty one is in doubt (what
    /// asks for a refresh is mostly a conversation the list does not have).
    #[test]
    fn a_failed_refresh_keeps_the_list_that_came() {
        let state = |c: &Chat| {
            let mut l = ConversationList::default();
            c.render_list(&mut l);
            l.state
        };
        let mut c = opened(1, &[]);
        assert_eq!(state(&c), ListState::Ready);
        assert!(!c.list_failed());
        assert_eq!(state(&c), ListState::Ready);
        c.set_list(&[]);
        assert!(c.list_failed());
        assert_eq!(state(&c), ListState::Failed);
        assert!(!c.list_failed(), "once");
    }

    /// Review focus 5: the view stays within 48 KiB (and 20 turns) whatever arrives.
    #[test]
    fn view_stays_within_48_kib() {
        let mut c = opened(1, &[]);
        let chunk = "é".repeat(3000);
        for i in 0..200u64 {
            let t = format!("t-{i}");
            c.on_event(
                Some(10 * i + 2),
                msg("c-1", &format!("r-{i}"), &chunk, "delivered", true),
            );
            c.on_event(Some(10 * i + 3), start("c-1", &t));
            for k in 0..4 {
                c.on_event(Some(10 * i + 4 + k), token("c-1", &t, &chunk));
            }
            let o = c.open.as_ref().unwrap();
            assert!(o.entries.len() <= MAX_ENTRIES);
            assert!(text_bytes(&o.entries) <= CONVERSATION_MAX_TEXT_BYTES);
        }
        let mut v = ConversationView::default();
        c.render(&mut v);
        let text = |v: &ConversationView| -> usize {
            pairs(v).iter().map(|(m, r)| m.len() + r.len()).sum()
        };
        assert!(v.entries.len() <= MAX_ENTRIES);
        assert!(text(&v) <= CONVERSATION_MAX_TEXT_BYTES);
        // One reply alone over the bound is cut at a char boundary.
        let mut c = opened(1, &[]);
        c.on_event(Some(2), push_start("c-1", "t"));
        for i in 0..40 {
            c.on_event(Some(3 + i), token("c-1", "t", &chunk));
        }
        c.render(&mut v);
        assert_eq!(v.entries.len(), 1);
        assert!(text(&v) <= CONVERSATION_MAX_TEXT_BYTES);
        assert!(turns(&c)[0].reply.chars().all(|ch| ch == 'é'));
    }

    #[test]
    fn debug_prints_sizes_never_content() {
        let mut c = opened(1, &[("user", "mi PIN es 4321")]);
        c.on_event(Some(2), push_start("c-1", "t-1"));
        c.on_event(Some(3), token("c-1", "t-1", "secreto 9876"));
        c.on_event(Some(4), msg("c-1", "r", "clave 5555", "pending", false));
        c.set_list(&[serde_json::from_value(
            json!({"id":"c-1","agent":"main","created_at":"x","title":"título 7777"}),
        )
        .unwrap()]);
        let d = format!("{c:?}");
        for secret in ["4321", "9876", "5555", "7777", "Cocina"] {
            assert!(!d.contains(secret), "{secret}: {d}");
        }
    }

    #[test]
    fn clear_forgets_everything() {
        let mut c = opened(1, &[("user", "x")]);
        assert!(c.clear());
        assert_eq!(c, Chat::default());
        assert!(!c.clear());
    }

    /// Texts in the order of the view (messages and replies).
    fn order(c: &Chat) -> Vec<String> {
        c.open
            .as_ref()
            .unwrap()
            .entries
            .iter()
            .map(|e| match e {
                Entry::Msg(m) => m.text.clone(),
                Entry::Turn(t) => t.reply.clone(),
            })
            .collect()
    }

    /// Review H1: the gateway announces `delivered` right before that run's `turn_start`, so a
    /// message moves to the end when delivered and each reply follows its own message.
    #[test]
    fn each_reply_follows_its_own_message() {
        // Two texts typed during a reply.
        let mut c = opened(1, &[]);
        c.on_event(Some(2), msg("c-1", "r-1", "uno", "delivered", true));
        c.on_event(Some(3), start("c-1", "t-1"));
        c.on_event(Some(4), msg("c-1", "r-2", "dos", "pending", true));
        c.on_event(Some(5), msg("c-1", "r-3", "tres", "pending", true));
        c.on_event(Some(6), token("c-1", "t-1", "R1"));
        c.on_event(Some(7), end_ev("c-1", "t-1"));
        c.on_event(Some(8), msg("c-1", "r-2", "dos", "delivered", true));
        c.on_event(Some(9), start("c-1", "t-2"));
        c.on_event(Some(10), token("c-1", "t-2", "R2"));
        c.on_event(Some(11), end_ev("c-1", "t-2"));
        c.on_event(Some(12), msg("c-1", "r-3", "tres", "delivered", true));
        c.on_event(Some(13), start("c-1", "t-3"));
        c.on_event(Some(14), token("c-1", "t-3", "R3"));
        assert_eq!(order(&c), ["uno", "R1", "dos", "R2", "tres", "R3"]);
        // A message pending before the turn_start of an earlier queued run.
        let mut c = opened(1, &[]);
        c.on_event(Some(2), msg("c-1", "r-1", "uno", "delivered", true));
        c.on_event(Some(3), msg("c-1", "r-2", "dos", "pending", true));
        c.on_event(Some(4), start("c-1", "t-1"));
        c.on_event(Some(5), token("c-1", "t-1", "R1"));
        c.on_event(Some(6), end_ev("c-1", "t-1"));
        c.on_event(Some(7), msg("c-1", "r-2", "dos", "delivered", true));
        c.on_event(Some(8), start("c-1", "t-2"));
        c.on_event(Some(9), token("c-1", "t-2", "R2"));
        assert_eq!(order(&c), ["uno", "R1", "dos", "R2"]);
    }

    /// Review M2a: a send whose outcome is unknown, then its own `message`: one entry, live.
    #[test]
    fn own_message_replaces_its_failed_entry() {
        let mut c = opened(1, &[]);
        c.send_failed("hola", "unknown");
        c.send_failed("otra", "not_sent");
        c.on_event(Some(2), msg("c-1", "r-1", "hola", "delivered", true));
        assert_eq!(order(&c), ["otra", "hola"]);
        let Entry::Msg(m) = &c.open.as_ref().unwrap().entries[1] else {
            panic!()
        };
        assert_eq!((m.status, m.id.as_str()), (MsgStatus::Delivered, "r-1"));
        // Another device's same text replaces nothing.
        c.on_event(Some(3), msg("c-1", "r-2", "otra", "delivered", false));
        assert_eq!(order(&c), ["otra", "hola", "otra"]);
    }

    /// Review M4 and M2c: opening the same conversation again keeps what is shown until the
    /// history replaces it, and a failed text survives the re-open.
    #[test]
    fn reopening_keeps_the_screen_and_failed_texts() {
        let mut c = opened(1, &[("user", "uno"), ("assistant", "R1")]);
        c.send_failed("no salió", "not_sent");
        c.open("c-1");
        assert_eq!(order(&c), ["uno", "R1", "no salió"], "kept while loading");
        c.on_state("c-1", state("c-1", 5, None, &[]));
        assert_eq!(order(&c), ["uno", "R1", "no salió"]);
        c.on_history(
            "c-1",
            history(
                "c-1",
                &[("user", "uno"), ("assistant", "R1"), ("user", "dos")],
            ),
        );
        assert_eq!(order(&c), ["uno", "R1", "dos", "no salió"]);
        // Another conversation starts empty.
        c.open("c-2");
        assert!(order(&c).is_empty());
    }

    fn state_and_rows(c: &Chat) -> (ListState, usize) {
        let mut v = ConversationView::default();
        c.render(&mut v);
        (v.state, v.entries.len())
    }

    /// A conversation being read is not an empty one, and one that failed says so until it comes.
    #[test]
    fn the_view_says_whether_the_history_came() {
        let mut c = Chat::default();
        assert_eq!(state_and_rows(&c), (ListState::Ready, 0), "nothing open");
        c.open("c-1");
        assert_eq!(state_and_rows(&c), (ListState::Loading, 0));
        assert!(c.open_failed());
        assert!(!c.open_failed(), "already said");
        c.open("c-1");
        assert_eq!(
            state_and_rows(&c).0,
            ListState::Failed,
            "a retry does not blink"
        );
        c.on_state("c-1", state("c-1", 1, None, &[]));
        c.on_history("c-1", history("c-1", &[]));
        assert_eq!(state_and_rows(&c), (ListState::Ready, 0));
        assert!(!c.open_failed(), "a live one did not fail");
        c.open("c-2");
        assert_eq!(state_and_rows(&c).0, ListState::Loading);
    }

    /// Back to a conversation: what it showed is there at once, and its history replaces it.
    #[test]
    fn a_conversation_left_shows_at_once_when_opened_again() {
        let mut c = opened(1, &[("user", "uno"), ("assistant", "R1")]);
        c.open("c-2");
        assert!(order(&c).is_empty());
        c.open("c-1");
        assert_eq!(order(&c), ["uno", "R1"]);
        assert_eq!(state_and_rows(&c).0, ListState::Loading);
        c.on_state("c-1", state("c-1", 5, None, &[]));
        c.on_history("c-1", history("c-1", &[("user", "dos")]));
        assert_eq!(order(&c), ["dos"]);
        // Its older history is still known meanwhile: the app's paging goes on from there.
        c.open.as_mut().unwrap().has_older = true;
        c.open("c-2");
        c.open("c-1");
        assert!(c.open.as_ref().unwrap().has_older);
        c.on_state("c-1", state("c-1", 6, None, &[]));
        c.on_history("c-1", history("c-1", &[("user", "dos")]));
        // A text that surely did not go is kept; one that may have gone is not.
        c.send_failed("no salió", "not_sent");
        c.send_failed("quizá", "unknown");
        c.open("c-2");
        c.open("c-1");
        assert_eq!(order(&c), ["dos", "no salió"]);
        c = opened(6, &[("user", "dos")]);
        // «Nueva» keeps it too.
        c.close();
        c.open("c-1");
        assert_eq!(order(&c), ["dos"]);
        // Gone at the gateway (its open failed for good): not kept.
        c.close();
        c.open("c-1");
        assert!(order(&c).is_empty());
    }

    /// Deleted for good: neither open nor among the last ones left does anything of it stay.
    #[test]
    fn a_deleted_conversation_leaves_nothing_behind() {
        for left in [false, true] {
            let mut c = opened(5, &[("user", "secreto")]);
            if left {
                c.open("c-2");
            }
            c.on_event(Some(6), start("c-1", "t-1"));
            assert!(c.live("c-1").is_some());
            c.deleted("c-1");
            assert!(c.live("c-1").is_none());
            assert_eq!(c.open_id(), left.then_some("c-2"));
            c.open("c-1");
            assert!(order(&c).is_empty(), "left {left}");
        }
    }

    #[test]
    fn recent_conversations_are_bounded_and_forgotten_on_sign_out() {
        let mut c = opened(1, &[("user", "x")]);
        for i in 0..2 * RECENT_MAX {
            let id = format!("n-{i}");
            c.open(&id);
            c.on_state(&id, state(&id, 1, None, &[]));
            c.on_history(&id, history(&id, &[("user", "x")]));
        }
        assert_eq!(c.recent.len(), RECENT_MAX);
        // The oldest one kept is still there when it is the one opened.
        c.open(&format!("n-{}", RECENT_MAX - 1));
        assert_eq!(order(&c), ["x"]);
        assert_eq!(c.recent.len(), RECENT_MAX);
        c.open("c-1");
        assert!(order(&c).is_empty(), "the oldest went");
        c.close();
        assert!(c.clear());
        assert_eq!(c, Chat::default());
    }

    /// Review M2b: a failure is shown only in the conversation it was sent to.
    #[test]
    fn a_failed_send_shows_only_in_its_conversation() {
        let mut c = opened(1, &[]);
        assert!(!c.send_failed_in("c-2", "hola", "not_sent", 0));
        assert!(order(&c).is_empty());
        assert!(c.send_failed_in("c-1", "hola", "not_sent", 0));
        assert_eq!(order(&c), ["hola"]);
    }

    fn state_of(as_of: u64, turn: serde_json::Value) -> ConversationState {
        serde_json::from_value(json!({"id":"c","agent":"main","created_at":"x","turn":turn,
            "pending":[],"as_of":as_of}))
        .unwrap()
    }

    /// What «Actividad» shows: `(conversation, turn, since, steps)`.
    fn activity(c: &Chat) -> Vec<(String, String, Option<u64>, usize)> {
        c.activity()
            .into_iter()
            .map(|t| (t.conversation, t.turn_id, t.since_ms, t.steps.len()))
            .collect()
    }

    fn running(
        conv: &str,
        turn: &str,
        since: Option<u64>,
        n: usize,
    ) -> (String, String, Option<u64>, usize) {
        (conv.into(), turn.into(), since, n)
    }

    /// Two at once, one of them open: both are followed, dated only when seen to start, and an
    /// old turn's late end does not take the new one away.
    #[test]
    fn every_running_turn_is_followed() {
        let mut c = opened(1, &[]);
        c.on_event_sized(Some(2), start("c-1", "t-1"), 9, 1_000);
        c.on_event_sized(Some(3), start("c-2", "t-2"), 9, 2_000);
        c.on_event_sized(Some(4), step("c-2", "t-2", 1, "running"), 9, 3_000);
        // Joined half way: no date.
        c.on_event_sized(Some(5), step("c-3", "t-3", 4, "done"), 9, 4_000);
        assert_eq!(
            activity(&c),
            [
                running("c-1", "t-1", Some(1_000), 0),
                running("c-2", "t-2", Some(2_000), 1),
                running("c-3", "t-3", None, 1)
            ]
        );
        assert!(!format!("{:?}{c:?}", c.activity()).contains("\"ls\""));
        let s = &c.activity()[1].steps[0];
        assert_eq!(s.detail.as_deref(), Some("ls"));
        assert_eq!((s.at, s.io), (0, false));
        // Tokens move nothing once the progress is gone.
        let rev = c.activity_rev();
        c.on_event(Some(6), token("c-2", "t-2", "x"));
        c.on_event(Some(7), token("c-2", "t-2", "y"));
        assert_eq!(c.activity_rev(), rev);
        c.on_event_sized(Some(8), start("c-2", "t-4"), 9, 5_000);
        c.on_event(Some(9), end_ev("c-2", "t-2"));
        assert_eq!(activity(&c)[2], running("c-2", "t-4", Some(5_000), 0));
        c.on_event(Some(10), end_ev("c-2", "t-4"));
        assert_eq!(activity(&c).len(), 2);
        let rev = c.activity_rev();
        c.clear();
        assert!(c.activity().is_empty() && c.activity_rev() != rev);
    }

    #[test]
    fn the_activity_is_bounded() {
        let mut c = Chat::default();
        c.on_event(Some(1), start("c-1", "t-1"));
        c.on_event(Some(2), step("c-1", "t-1", 1, "running"));
        for n in 2..=queues::ACTIVITY_STEPS + 3 {
            c.on_event(Some(3), step("c-1", "t-1", n as u32, "done"));
        }
        c.on_event(Some(4), step("c-1", "t-1", 2, "failed")); // left out: not back
        let t = &c.activity()[0];
        let kept: Vec<_> = t.steps.iter().map(|s| s.step).collect();
        assert_eq!(
            (t.steps.len(), t.steps_left_out),
            (queues::ACTIVITY_STEPS, 3)
        );
        assert_eq!(kept[..2], [1, 5], "the one that still runs stays");
        for n in 0..queues::ACTIVITY_TURNS {
            c.on_event(Some(5), start(&format!("d-{n}"), "t"));
        }
        assert_eq!(c.activity().len(), queues::ACTIVITY_TURNS);
        assert_eq!(c.activity()[0].conversation, "d-0");
    }

    /// A state read says what a resync lost; one older than the events already applied never
    /// brings a finished turn back.
    #[test]
    fn a_state_settles_what_still_runs() {
        let mut c = Chat::default();
        for (n, t) in ["t-1", "t-2", "t-3", "t-4"].into_iter().enumerate() {
            let conv = format!("c-{}", n + 1);
            c.on_event_sized(Some(1), start(&conv, t), 9, 1_000);
        }
        c.on_event(Some(2), step("c-1", "t-1", 1, "running"));
        let t1 = json!({"type":"turn_start","turn_id":"t-1","steps":[
            {"type":"turn_step","turn_id":"t-1","step":1,"name":"exec","state":"done","ms":9},
            {"type":"turn_step","turn_id":"t-1","step":2,"name":"exec","state":"running"}]});
        // Steps from before the agent looked say nothing of what it does now; a missed end does.
        let tool = |c: &Chat| c.activity()[0].tool.clone();
        c.on_event(
            Some(3),
            ev(
                json!({"type":"turn_progress","turn_id":"t-1","conversation":"c-1",
                "phase":"tool","tool":"exec"}),
            ),
        );
        let earlier = json!({"type":"turn_start","turn_id":"t-1","steps":[
            {"type":"turn_step","turn_id":"t-1","step":2,"name":"exec","state":"running"}]});
        c.on_check("c-1", &state_of(4, earlier));
        assert_eq!(tool(&c).as_deref(), Some("exec"));
        c.on_check("c-1", &state_of(50, t1));
        assert_eq!(tool(&c), None);
        c.on_check("c-2", &state_of(50, json!(null)));
        c.on_event(Some(60), end_ev("c-3", "t-3"));
        c.on_check(
            "c-3",
            &state_of(50, json!({"type":"turn_start","turn_id":"t-3"})),
        );
        c.on_event(Some(61), step("c-4", "t-4", 1, "done"));
        c.on_check("c-4", &state_of(50, json!(null)));
        assert_eq!(
            activity(&c),
            [
                running("c-1", "t-1", Some(1_000), 2),
                running("c-4", "t-4", Some(1_000), 1)
            ]
        );
        assert_eq!(
            c.activity()[0].steps[0].state,
            fogar_ports::ipc::StepState::Done
        );
        c.check_refused("c-4", 1); // an event came since
        c.check_refused("c-1", 3);
        assert_eq!(activity(&c).len(), 1);
    }

    /// The resync lost the end of t-1 and the start of t-2, and t-2's end came before the state
    /// that still has it running: neither runs, and no late event brings t-2 back.
    #[test]
    fn a_turn_that_ended_during_the_check_is_no_ghost() {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1")]);
        c.on_event(Some(1), start("c-1", "t-1"));
        c.on_event(Some(20), end_ev("c-1", "t-2"));
        c.on_event(Some(21), step("c-1", "t-2", 1, "done"));
        assert_eq!(c.activity()[0].turn_id, "t-1");
        let t2 = json!({"type":"turn_start","turn_id":"t-2"});
        c.on_check("c-1", &state_of(15, t2));
        assert!(c.activity().is_empty() && !c.list[0].running);
        // An older turn's end does not take away the one that started after the state.
        c.on_event(Some(30), start("c-1", "t-4"));
        c.on_event(Some(31), end_ev("c-1", "t-3"));
        let t3 = json!({"type":"turn_start","turn_id":"t-3"});
        c.on_check("c-1", &state_of(29, t3));
        assert_eq!(c.activity()[0].turn_id, "t-4");
    }

    /// Something of the turn came first: its start still dates it, once.
    #[test]
    fn a_late_start_dates_the_turn() {
        let mut c = Chat::default();
        c.on_event_sized(Some(1), step("c-1", "t-1", 1, "running"), 9, 1_000);
        let rev = c.activity_rev();
        c.on_event_sized(Some(2), start("c-1", "t-1"), 9, 2_000);
        c.on_event_sized(Some(3), start("c-1", "t-1"), 9, 3_000);
        assert_eq!(activity(&c), [running("c-1", "t-1", Some(2_000), 1)]);
        assert_eq!(c.activity_rev(), rev + 1);
    }

    /// Opening: the end that came before the (older) state wins.
    #[test]
    fn an_older_state_does_not_bring_back_a_finished_turn() {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1")]);
        c.open("c-1");
        c.on_event(Some(8), start("c-1", "t-1"));
        c.on_event(Some(9), end_ev("c-1", "t-1"));
        c.on_state(
            "c-1",
            state_of(8, json!({"type":"turn_start","turn_id":"t-1"})),
        );
        assert!(c.activity().is_empty() && !c.list[0].running);
    }

    /// Review M1: `GET /conversations` has no running flag; a mark goes once its state says so.
    #[test]
    fn running_marks_can_be_forgotten() {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1"), conv("c-2")]);
        c.on_event(Some(1), start("c-2", "t-1"));
        assert!(c.list[0].running);
        assert_eq!(c.running(), [("c-2".to_owned(), 1)]);
        assert!(c.on_check("c-2", &state_of(5, json!(null))));
        assert!(c.list.iter().all(|i| !i.running));
        c.set_list(&[conv("c-2"), conv("c-1")]);
        assert!(
            c.list.iter().all(|i| !i.running),
            "not back after a refresh"
        );
        assert!(c.running().is_empty());
    }

    /// Review L1: a created conversation that the list learnt about before the 201 still gets
    /// its early events.
    #[test]
    fn created_conversation_listed_early_keeps_its_events() {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1")]);
        c.begin_create();
        c.on_event(Some(5), msg("c-new", "r-1", "hola", "delivered", true));
        c.set_list(&[conv("c-new"), conv("c-1")]); // the debounced refresh lands first
        c.on_event(Some(6), start("c-new", "t-1"));
        c.created(&conv("c-new"), true);
        c.on_event(Some(7), token("c-new", "t-1", "buenas"));
        assert_eq!(order(&c), ["hola", "buenas"]);
        let Entry::Turn(t) = &c.open.as_ref().unwrap().entries[1] else {
            panic!()
        };
        assert_eq!(
            t.by_name.as_deref(),
            Some("Cocina"),
            "its turn_start was kept"
        );
    }

    /// PR 4a review M-1: a send that timed out (`unknown`) whose own `message` already arrived
    /// is not shown twice; a send that surely failed still is.
    #[test]
    fn an_unknown_send_that_arrived_is_not_doubled() {
        let mut c = opened(1, &[]);
        let seen = c.own_sent("c-1", "hola");
        c.on_event(Some(2), msg("c-1", "r-1", "hola", "delivered", true));
        assert!(!c.send_failed_in("c-1", "hola", "unknown", seen));
        assert_eq!(order(&c), ["hola"]);
        assert!(c.send_failed_in("c-1", "otra", "unknown", 0), "not arrived");
        assert!(c.send_failed_in("c-1", "hola", "not_sent", 1));
        assert_eq!(order(&c), ["hola", "otra", "hola"]);
    }

    /// PR 4a review (last round): a lost repeat of a short reply is shown as failed even though
    /// the same text was sent (and arrived) earlier.
    #[test]
    fn a_lost_repeat_of_an_earlier_text_is_shown_failed() {
        let mut c = opened(1, &[]);
        c.on_event(Some(2), msg("c-1", "r-1", "sí", "delivered", true));
        let seen = c.own_sent("c-1", "sí");
        assert_eq!(seen, 1);
        assert!(c.send_failed_in("c-1", "sí", "unknown", seen));
        assert_eq!(order(&c), ["sí", "sí"]);
        // A repeat that did arrive (one more than when it started) is not doubled.
        let mut c = opened(1, &[]);
        c.on_event(Some(2), msg("c-1", "r-1", "sí", "delivered", true));
        let seen = c.own_sent("c-1", "sí");
        c.on_event(Some(3), msg("c-1", "r-2", "sí", "delivered", true));
        assert!(!c.send_failed_in("c-1", "sí", "unknown", seen));
        assert_eq!(order(&c), ["sí", "sí"]);
    }

    /// PR 4a security L1: gateway names and titles lose control, bidi and invisible characters
    /// (UI spoofing) and keep their byte caps; ids are untouched.
    #[test]
    fn names_and_titles_are_cleaned() {
        let dirty = "Coc\u{202E}ina\nfalsa\u{200B}";
        let mut c = Chat::default();
        let item: Conversation = serde_json::from_value(
            json!({"id":"c-1","agent":"main","created_at":"x","title":dirty}),
        )
        .unwrap();
        c.set_list(std::slice::from_ref(&item));
        assert_eq!(c.list[0].title.as_deref(), Some("Cocinafalsa"));
        c.begin_create();
        c.created(&item, true);
        assert_eq!(c.list[0].title.as_deref(), Some("Cocinafalsa"));
        c.on_event(
            Some(1),
            ev(
                json!({"type":"message","id":"r-1","conversation":"c-1","text":"x","state":"delivered",
                "from":{"source":"device","device_id":"d","name":dirty,"self":false}}),
            ),
        );
        c.on_event(
            Some(2),
            ev(
                json!({"type":"turn_start","turn_id":"t-1","conversation":"c-1","origin":"user",
                "by":{"device_id":"d","name":dirty,"self":false}}),
            ),
        );
        let entries = &c.open.as_ref().unwrap().entries;
        assert!(
            matches!(&entries[0], Entry::Msg(m) if m.from_name.as_deref() == Some("Cocinafalsa"))
        );
        assert!(
            matches!(&entries[1], Entry::Turn(t) if t.by_name.as_deref() == Some("Cocinafalsa"))
        );
        // Byte caps hold after cleaning.
        let long: Conversation = serde_json::from_value(
            json!({"id":"c-2","agent":"main","created_at":"x","title":"ñ".repeat(400)}),
        )
        .unwrap();
        c.set_list(&[long]);
        assert!(c.list[0].title.as_ref().unwrap().len() <= TITLE_MAX_BYTES);
    }

    /// PR 4a review L: after a resync forgot the marks, a token or progress of a turn still
    /// running marks its conversation again, without moving it.
    #[test]
    fn a_streaming_turn_is_marked_again_after_a_resync() {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1"), conv("c-2"), conv("c-3")]);
        c.on_event(Some(1), start("c-3", "t-1"));
        c.on_event(Some(2), start("c-2", "t-2"));
        c.check_refused("c-3", 1);
        c.check_refused("c-2", 2);
        let fx = c.on_event(Some(3), token("c-3", "t-1", "x"));
        assert!(fx.list);
        let progress = ev(
            json!({"type":"turn_progress","turn_id":"t-2","conversation":"c-2","phase":"thinking"}),
        );
        assert!(c.on_event(Some(4), progress).list);
        let ids: Vec<_> = c.list.iter().map(|i| (i.id.as_str(), i.running)).collect();
        assert_eq!(ids, [("c-2", true), ("c-3", true), ("c-1", false)]);
        assert!(!c.on_event(Some(5), token("c-3", "t-1", "y")).list, "once");
    }

    /// PR 5c review: Stop names the running turn only while the view is live; during a
    /// resync the entries may be stale, so Stop sends no body (stop whatever runs).
    #[test]
    fn the_running_turn_id_is_given_only_while_live() {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1")]);
        c.open("c-1");
        c.on_state("c-1", state("c-1", 5, Some(("t-1", "hola")), &[]));
        c.on_history("c-1", history("c-1", &[]));
        assert_eq!(c.running_turn_id(), Some("t-1"));
        c.open("c-1"); // resync: the entries stay on screen
        assert_eq!(c.running_turn_id(), None);
        // An id the store may have cut is never sent (it would name another turn).
        // 2- and 3-byte chars: the cut ends at 128 or 126 bytes, under the gateway's 64 chars.
        for long in ["ñ".repeat(ID_MAX_BYTES), "€".repeat(50)] {
            let mut c = Chat::default();
            c.set_list(&[conv("c-1")]);
            c.open("c-1");
            c.on_state("c-1", state("c-1", 5, Some((&long, "hola")), &[]));
            c.on_history("c-1", history("c-1", &[]));
            assert!(c.open_id().is_some() && c.running_turn_id().is_none());
        }
    }

    /// Review L4: the open buffer is charged by the SSE data length.
    #[test]
    fn open_buffer_counts_the_wire_bytes() {
        let mut c = Chat::default();
        c.set_list(&[conv("c-1")]);
        c.open("c-1");
        let small = token("c-1", "t", "x");
        let mut reopen = false;
        for i in 0..20 {
            reopen |= c.on_event_sized(Some(i), small.clone(), 8 * 1024, 0).reopen;
        }
        assert!(reopen, "20 x 8 KiB of data overflow 64 KiB");
    }

    /// S4 PR 5b: the take's own fields of the view (live line, draft, transcriber).
    #[test]
    fn the_take_fields_of_the_view() {
        use fogar_ports::ipc::{SEND_TEXT_MAX_BYTES, ServiceState};
        let mut v = ConversationView::default();
        v.notice = Some(Notice::SafetyCut);
        v.draft = Some("antes".into());
        assert!(take_started(&mut v), "a new action clears the notice");
        assert_eq!((v.notice, v.draft.as_deref()), (None, None));
        assert!(!take_started(&mut v));

        assert!(partial(&mut v, "pon la"));
        assert!(!partial(&mut v, "pon la"), "a repeat changes nothing");
        let long = "é".repeat(LIVE_MAX_BYTES);
        assert!(partial(&mut v, &long));
        assert!(v.live.len() <= LIVE_MAX_BYTES && long.starts_with(&v.live));
        assert!(take_ended(&mut v, None));
        assert!(v.live.is_empty());

        let long = "é".repeat(SEND_TEXT_MAX_BYTES);
        assert!(draft(&mut v, &long));
        let d = v.draft.as_deref().unwrap();
        assert!(d.len() <= SEND_TEXT_MAX_BYTES && long.starts_with(d));
        assert!(draft(&mut v, "pon la serie"));
        assert!(!draft(&mut v, "pon la serie"));

        assert!(set_transcriber(&mut v, ServiceState::Up));
        assert!(!set_transcriber(&mut v, ServiceState::Up));
        assert_eq!(v.transcriber, ServiceState::Up);
    }

    /// Gateway 5.1.2: `turn_end.message_id` names the live reply's history id; one too long to
    /// keep whole or unusable in a path is never kept (Listen falls back to the history).
    #[test]
    fn turn_end_names_the_reply_history_id_when_usable() {
        let long = "m".repeat(ID_MAX_BYTES + 1);
        for (n, (mid, want)) in [
            (json!("m-7"), Some("m-7")),
            (json!(null), None),
            (json!("a/b"), None),
            (json!(long), None),
        ]
        .into_iter()
        .enumerate()
        {
            let mut c = opened(10, &[]);
            let t = format!("t-{n}");
            c.on_event(Some(11), start("c-1", &t));
            c.on_event(Some(12), token("c-1", &t, "hola"));
            c.on_event(
                Some(13),
                ev(json!({"type":"turn_end","turn_id":t,"conversation":"c-1","message_id":mid})),
            );
            assert_eq!(turns(&c)[0].history_id.as_deref(), want, "{mid}");
        }
    }

    /// One step of [`render_matches_the_rebuilt_view`]: `(kind, n)`.
    fn churn(c: &mut Chat, ids: &mut (u32, u32), conv: &mut &'static str, kind: u8, n: u16) {
        let cv = *conv;
        let turn = format!("t-{}", ids.0);
        let n = usize::from(n);
        let step_ev = |turn: &str, k: usize, state: &str, big: bool| {
            let io = big.then(|| "i".repeat(fogar_ports::ipc::STEP_IO_MAX_BYTES));
            json!({"type":"turn_step","turn_id":turn,"conversation":cv,"step":k,
                "name":"exec","state":state,"detail":"d".repeat(k * 37 % 200),
                "input":io,"output":io})
        };
        match kind % 14 {
            0..=3 => {
                // Tokens, now and then big enough to push the text budget.
                let len = if n % 7 == 0 { n * 8 } else { n % 64 + 1 };
                c.on_event(None, token(cv, &turn, &"x".repeat(len)));
            }
            4 => {
                ids.0 += 1;
                c.on_event(None, start(cv, &format!("t-{}", ids.0)));
            }
            5 => {
                ids.0 += 1;
                c.on_event(None, push_start(cv, &format!("t-{}", ids.0)));
            }
            6 => {
                // A turn arriving with many heavy steps: the step texts go over their budget.
                ids.0 += 1;
                let steps: Vec<_> = (1..=n % 200 + 1)
                    .map(|k| step_ev("", k, "done", true))
                    .collect();
                c.on_event(
                    None,
                    ev(json!({"type":"turn_start","turn_id":format!("t-{}", ids.0),
                        "conversation":cv,"origin":"user","by":null,"steps":steps})),
                );
            }
            7 => {
                let state = if n % 2 == 0 { "running" } else { "done" };
                c.on_event(None, ev(step_ev(&turn, n % 8 + 1, state, n % 3 == 0)));
            }
            8 => {
                ids.1 += 1;
                let state = ["pending", "delivered"][n % 2];
                let id = format!("r-{}", ids.1);
                c.on_event(
                    None,
                    msg(cv, &id, &"m".repeat(n % 300 + 1), state, n % 3 == 0),
                );
            }
            9 => {
                // An earlier message delivered (a steer when a turn runs) or withdrawn.
                let id = format!("r-{}", n as u32 % ids.1.max(1) + 1);
                let state = ["delivered", "withdrawn"][n % 2];
                c.on_event(None, msg(cv, &id, "m", state, true));
            }
            10 => {
                let p = ev(
                    json!({"type":"turn_progress","turn_id":turn,"conversation":cv,
                    "phase":"tool","tool":"exec"}),
                );
                c.on_event(None, p);
            }
            11 if n % 2 == 0 => {
                c.on_event(None, end_ev(cv, &turn));
            }
            11 => {
                let e = ev(json!({"type":"error","code":"TURN_ERROR","message":"x",
                    "turn_id":turn,"conversation":cv}));
                c.on_event(None, e);
            }
            12 => {
                c.send_failed(&"f".repeat(n % 100 + 1), "unknown");
            }
            _ => {
                // Another conversation opens; its history comes, fails or is still on its way.
                *conv = if cv == "c-1" { "c-2" } else { "c-1" };
                c.open(conv);
                match n % 3 {
                    0 => {
                        let turn = (n % 2 == 0).then_some(("t-x", "a medias"));
                        c.on_state(conv, state(conv, 0, turn, &[("p-1", "espera")]));
                        let text = "h".repeat(n % 4000 + 1);
                        let msgs: Vec<(&str, &str)> = (0..n % 50)
                            .map(|i| (["user", "assistant"][i % 2], text.as_str()))
                            .collect();
                        c.on_history(conv, history(conv, &msgs));
                    }
                    1 => {
                        c.open_failed();
                    }
                    _ => {}
                }
            }
        }
    }

    proptest::proptest! {
        #![proptest_config(proptest::prelude::ProptestConfig::with_cases(64))]
        /// The view written in place equals the view built whole, with the same `changed`, after
        /// any sequence of history, tokens, steps, messages, budget trims and switches; and a token
        /// that skips shedding leaves nothing to shed.
        #[test]
        fn render_matches_the_rebuilt_view(
            ops in proptest::collection::vec((0u8..14, 0u16..u16::MAX), 1..120)
        ) {
            let mut c = opened(0, &[("user", "hola"), ("assistant", "qué tal")]);
            let (mut new, mut old) = (ConversationView::default(), ConversationView::default());
            let (mut ids, mut conv) = ((0, 0), "c-1");
            for (kind, n) in ops {
                churn(&mut c, &mut ids, &mut conv, kind, n);
                let changed = c.render(&mut new);
                proptest::prop_assert_eq!(changed, c.render_rebuilt(&mut old));
                proptest::prop_assert!(new == old);
                if let Some(o) = &c.open {
                    let mut shed = o.entries.clone();
                    shed_step_texts(&mut shed);
                    proptest::prop_assert!(shed == o.entries);
                }
                // Rendering again changes nothing.
                proptest::prop_assert!(!c.render(&mut new));
            }
        }
    }
}
