//! The events of `GET /events` (gateway 5.0, `client-protocol.md` §16 and §5 at 290efa0; JSON
//! exactly as built by `services/events.py`; approvals §20 at v5.17.0). Each SSE `data` is one JSON object: the WebSocket's
//! vocabulary plus `conversation` on every event.
//!
//! Tolerant reader: every field is optional and an oddly typed value takes its default, so a known
//! `type` never degrades to [`Event::Unknown`]; only text that is not a JSON object with a string
//! `type` does. `Debug` never shows message text, reply text or a sender's name.

use alloc::{string::String, vec::Vec};
use core::fmt;
use core::marker::PhantomData;
use serde::{
    Deserialize, Deserializer,
    de::{self, MapAccess, SeqAccess, Visitor, value::MapAccessDeserializer},
};

use crate::codec::Tag;
use crate::server::{
    FromJsonStr, Lenient, ProgressPhase, Redacted, TurnEndReason, TurnOrigin, drain_seq,
    lenient_bool, lenient_end_reason, lenient_opt_string, lenient_origin, lenient_other,
    lenient_phase, lenient_string, lenient_tool, lenient_u32, working,
};
use crate::vocabulary::{LearnedBody, VocabularyLearnedEv};

/// One `/events` event.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    /// The first event of every stream. On resume it carries no SSE id.
    Ready {
        protocol: Option<u32>,
        device_id: Option<String>,
    },
    /// The device's buffer no longer holds the `Last-Event-ID`: re-fetch what is open.
    Resync,
    Message(MessageEv),
    TurnStart(TurnStartEv),
    Token(TokenEv),
    TurnProgress(TurnProgressEv),
    /// §5 (gateway ≥ 5.9): one step (tool call) of a turn, or a change of one already seen.
    TurnStep(TurnStepEv),
    /// Only with `tool_calls_enabled`; payload (arguments, results) never decoded.
    ToolCall,
    Error(ErrorEv),
    TurnEnd(TurnEndEv),
    /// Push audio (base64 PCM, `/events?audio=1` or `speak`): payload never decoded.
    Audio,
    /// §20 (gateway ≥ 5.11): OpenClaw asks permission; belongs to no turn.
    ApprovalRequested(ApprovalEv),
    /// §20: that approval was closed (answered, expired, or settled in OpenClaw).
    ApprovalResolved(ApprovalResolvedEv),
    /// What the gateway learned of the person's vocabulary (G2): bounded and tolerant, `Debug`
    /// shows sizes only.
    VocabularyLearned(VocabularyLearnedEv),
    /// §14 (gateway ≥ 5.19): the conversation groups changed (here or in OpenClaw). No data:
    /// read `GET /conversations/groups` and `GET /conversations` again.
    ConversationGroups,
    /// §14 (gateway ≥ 5.39): a conversation left the list or came back: read it again.
    ConversationsChanged,
    /// §14 (gateway ≥ 5.41): deleted for good; its session closes with 4100.
    ConversationDeleted {
        id: String,
    },
    /// A timer or reminder went off. Its content is not kept: it is a hint to read
    /// `GET /notices` again, where `ring` and `late` are computed for this moment.
    Notice,
    /// Somebody marked that notice seen, here or on another device.
    NoticeSeen {
        id: String,
    },
    /// The timers and reminders changed: read `GET /automations` again.
    AutomationsChanged,
    Unknown,
}

/// Decodes one event's `data`. Two passes like [`crate::decode_server`]: the `type` first, then
/// only the known shapes; `audio` and `tool_call` are never parsed past their tag.
pub fn decode_event(data: &str) -> Event {
    fn body<'a, T: Deserialize<'a>>(data: &'a str) -> Option<T> {
        serde_json::from_str(data).ok()
    }
    let Some(tag) = body::<Tag<'_>>(data) else {
        return Event::Unknown;
    };
    let ev = match tag.ty.as_ref() {
        "ready" => body::<ReadyEv>(data).map(|r| Event::Ready {
            protocol: r.protocol,
            device_id: r.device_id,
        }),
        "resync" => Some(Event::Resync),
        "message" => body(data).map(Event::Message),
        "turn_start" => body(data).map(Event::TurnStart),
        "token" => body(data).map(Event::Token),
        "turn_progress" => body(data).map(Event::TurnProgress),
        "turn_step" => body(data).map(Event::TurnStep),
        "tool_call" => Some(Event::ToolCall),
        "error" => body(data).map(Event::Error),
        "turn_end" => body(data).map(Event::TurnEnd),
        "audio" => Some(Event::Audio),
        "approval_requested" => body(data).map(Event::ApprovalRequested),
        "approval_resolved" => body(data).map(Event::ApprovalResolved),
        "vocabulary_learned" => {
            body::<LearnedBody>(data).map(|b| Event::VocabularyLearned(b.into()))
        }
        "conversation_groups" => Some(Event::ConversationGroups),
        "conversation_archived" | "conversation_unarchived" => Some(Event::ConversationsChanged),
        // Without its id, the list still says it.
        "conversation_deleted" => Some(
            body::<DeletedEv>(data)
                .and_then(|e| e.conversation)
                .map_or(Event::ConversationsChanged, |id| {
                    Event::ConversationDeleted { id }
                }),
        ),
        "notice" => Some(Event::Notice),
        "notice_seen" => body::<IdEv>(data)
            .and_then(|e| e.id)
            .map(|id| Event::NoticeSeen { id }),
        "automations_changed" => Some(Event::AutomationsChanged),
        _ => None,
    };
    ev.unwrap_or(Event::Unknown)
}

#[derive(Deserialize)]
struct IdEv {
    #[serde(default, deserialize_with = "lenient_opt_string")]
    id: Option<String>,
}

#[derive(Deserialize)]
struct DeletedEv {
    #[serde(default, deserialize_with = "lenient_opt_string")]
    conversation: Option<String>,
}

#[derive(Deserialize)]
struct ReadyEv {
    #[serde(default, deserialize_with = "lenient_u32")]
    protocol: Option<u32>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    device_id: Option<String>,
}

/// A user message of a conversation and its state; sent again on every state change. `id` is the
/// OpenClaw run id (the `message_id` of `POST …/messages`), NOT the id of the same message in
/// `GET …/messages` history.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct MessageEv {
    #[serde(default, deserialize_with = "lenient_string")]
    pub id: String,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub conversation: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub text: String,
    #[serde(default, deserialize_with = "lenient_from")]
    pub from: MessageFrom,
    #[serde(default = "msg_other", deserialize_with = "lenient_state")]
    pub state: MsgState,
    /// What it carries (5.42), without its bytes.
    #[serde(default, deserialize_with = "lenient_steps")]
    pub attachments: Vec<Attachment>,
}

/// A file or a picture of a message (5.42, §16) or of a reply (`reply_attachments`). Its bytes
/// are asked apart, by `index`.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct Attachment {
    /// Only of a reply: the history message its bytes are asked with (a turn may leave files in
    /// several). In `turn_end` it is missing when the gateway did not get to know it.
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub message_id: Option<String>,
    /// `None`: not a number (in a reply, the file is pending), so its bytes cannot be asked for.
    #[serde(default, deserialize_with = "lenient_u32")]
    pub index: Option<u32>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub name: String,
    #[serde(default, deserialize_with = "lenient_string")]
    pub mime: String,
    #[serde(default, deserialize_with = "lenient_u32")]
    pub size: Option<u32>,
    /// Only of a picture, and not always.
    #[serde(default, deserialize_with = "lenient_u32")]
    pub width: Option<u32>,
    #[serde(default, deserialize_with = "lenient_u32")]
    pub height: Option<u32>,
    /// Only of a reply: why its bytes cannot be had (`attachment_pending`: not yet). An open list.
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub error: Option<String>,
}

impl fmt::Debug for Attachment {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Attachment")
            .field("index", &self.index)
            .field("name", &Redacted(self.name.len()))
            .field("size", &self.size)
            .field("error", &self.error.as_ref().map(|e| Redacted(e.len())))
            .finish_non_exhaustive()
    }
}

impl fmt::Debug for MessageEv {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MessageEv")
            .field("id", &self.id)
            .field("conversation", &self.conversation)
            .field("text", &Redacted(self.text.len()))
            .field("from", &self.from)
            .field("state", &self.state)
            .field("attachments", &self.attachments.len())
            .finish()
    }
}

/// `message.from`. `source` is `"device"` today; any other value is a generic origin.
#[derive(Clone, Default, PartialEq, Eq, Deserialize)]
pub struct MessageFrom {
    #[serde(default, deserialize_with = "lenient_string")]
    pub source: String,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub device_id: Option<String>,
    /// The sending device's name (`null` when the gateway has none).
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub name: Option<String>,
    /// Sent by this very device.
    #[serde(default, rename = "self", deserialize_with = "lenient_bool")]
    pub self_: bool,
}

impl fmt::Debug for MessageFrom {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MessageFrom")
            .field("source", &self.source)
            .field("device_id", &self.device_id)
            .field("name", &self.name.as_ref().map(|n| Redacted(n.len())))
            .field("self_", &self.self_)
            .finish()
    }
}

/// `message.state`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MsgState {
    /// Waiting in OpenClaw's queue behind a running turn.
    Pending,
    /// Reached the agent (its turn starts, or it joined the running one).
    Delivered,
    /// Withdrawn, or stopped before it started.
    Withdrawn,
    /// Missing or a value this client does not know.
    Other,
}

impl FromJsonStr for MsgState {
    fn from_json_str<E: de::Error>(s: &str) -> Option<Self> {
        Some(
            MsgState::deserialize(de::value::StrDeserializer::<E>::new(s))
                .unwrap_or(MsgState::Other),
        )
    }
}

fn msg_other() -> MsgState {
    MsgState::Other
}

fn lenient_state<'de, D: Deserializer<'de>>(d: D) -> Result<MsgState, D::Error> {
    Ok(d.deserialize_any(Lenient::<MsgState>(PhantomData))?
        .unwrap_or(MsgState::Other))
}

/// `turn_start` (no `turn_seq` over SSE). `turn_id` is the conversation's turn id: the same on
/// every device and across reconnects. `text` is only present in the `turn` of
/// `GET /conversations/{id}` (what the running turn has said so far); over `/events` a mid-turn
/// join gets it as a `token` instead.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct TurnStartEv {
    #[serde(default, deserialize_with = "lenient_string")]
    pub turn_id: String,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub conversation: Option<String>,
    #[serde(default, deserialize_with = "lenient_origin")]
    pub origin: Option<TurnOrigin>,
    /// Who started it; `None` for a push.
    #[serde(default, deserialize_with = "lenient_obj")]
    pub by: Option<By>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub text: Option<String>,
    /// Only in the `turn` of `GET /conversations/{id}` (5.9): the `turn_step`s so far, as sent
    /// live (no `at`). At most [`STEPS_MAX`]; items that are not objects are skipped.
    #[serde(default, deserialize_with = "lenient_steps")]
    pub steps: Vec<TurnStepEv>,
}

impl fmt::Debug for TurnStartEv {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TurnStartEv")
            .field("turn_id", &self.turn_id)
            .field("conversation", &self.conversation)
            .field("origin", &self.origin)
            .field("by", &self.by)
            .field("text", &self.text.as_ref().map(|t| Redacted(t.len())))
            .field("steps", &self.steps.len())
            .finish()
    }
}

/// `turn_start.by`.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct By {
    #[serde(default, deserialize_with = "lenient_string")]
    pub device_id: String,
    #[serde(default, deserialize_with = "lenient_string")]
    pub name: String,
    #[serde(default, rename = "self", deserialize_with = "lenient_bool")]
    pub self_: bool,
}

impl fmt::Debug for By {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("By")
            .field("device_id", &self.device_id)
            .field("name", &Redacted(self.name.len()))
            .field("self_", &self.self_)
            .finish()
    }
}

/// Reply text in streaming order; concatenate per `turn_id`.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct TokenEv {
    #[serde(default, deserialize_with = "lenient_string")]
    pub turn_id: String,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub conversation: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    pub text: String,
}

impl fmt::Debug for TokenEv {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TokenEv")
            .field("turn_id", &self.turn_id)
            .field("conversation", &self.conversation)
            .field("text", &Redacted(self.text.len()))
            .finish()
    }
}

/// What the turn is doing now (§5 `turn_progress`); a `token` makes it stale.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct TurnProgressEv {
    #[serde(default, deserialize_with = "lenient_string")]
    pub turn_id: String,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub conversation: Option<String>,
    #[serde(default = "working", deserialize_with = "lenient_phase")]
    pub phase: ProgressPhase,
    #[serde(default, deserialize_with = "lenient_tool")]
    pub tool: Option<String>,
}

// --- turn steps (§5 `turn_step`, gateway 5.9/5.10) ---------------------------------------------

/// The gateway sends at most this many steps per turn (§5: «como mucho 200 pasos por turno»);
/// readers drop the rest.
pub const STEPS_MAX: usize = 200;

/// `turn_step`. CERTAIN (v5.17.0 §5, §12 table): `{turn_id, step, name|null, state, ms|null,
/// detail|null, input|null, output|null}`. A `step` already seen updates that step. `detail` is
/// one line (≤ 200 chars), `input` ≤ 4000 chars, `output` ≤ 8000 chars: the command and what it
/// printed, never logged (§5: «nada de esto va a un log»). `Debug` prints their sizes only.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct TurnStepEv {
    #[serde(default, deserialize_with = "lenient_string")]
    pub turn_id: String,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub conversation: Option<String>,
    /// From 1, in start order; `None` when absent or not a `u32` (readers skip `None` and 0).
    #[serde(default, deserialize_with = "lenient_u32")]
    pub step: Option<u32>,
    /// The tool's name, same rule as `turn_progress.tool`; `None` when not an identifier.
    #[serde(default, deserialize_with = "lenient_tool")]
    pub name: Option<String>,
    #[serde(default = "step_other", deserialize_with = "lenient_step_state")]
    pub state: StepState,
    /// Measured by the gateway; only with `done`/`failed`.
    #[serde(default, deserialize_with = "lenient_u32")]
    pub ms: Option<u32>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub detail: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub input: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub output: Option<String>,
}

impl fmt::Debug for TurnStepEv {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TurnStepEv")
            .field("turn_id", &self.turn_id)
            .field("conversation", &self.conversation)
            .field("step", &self.step)
            .field("name", &self.name)
            .field("state", &self.state)
            .field("ms", &self.ms)
            .field("detail", &self.detail.as_ref().map(|t| Redacted(t.len())))
            .field("input", &self.input.as_ref().map(|t| Redacted(t.len())))
            .field("output", &self.output.as_ref().map(|t| Redacted(t.len())))
            .finish()
    }
}

/// One item of a history reply's `steps` (§5, §16; 5.10.1): no number and no duration (the
/// orchestrator keeps none). `at`: where it happened, the reply's length before it in UTF-16
/// units (JavaScript's `String.length`); 0 when absent or not a `u32`. `Debug` prints sizes.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct HistoryStep {
    #[serde(default, deserialize_with = "lenient_tool")]
    pub name: Option<String>,
    #[serde(default = "step_other", deserialize_with = "lenient_step_state")]
    pub state: StepState,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub detail: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub input: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub output: Option<String>,
    #[serde(default, deserialize_with = "lenient_at")]
    pub at: u32,
}

impl fmt::Debug for HistoryStep {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("HistoryStep")
            .field("name", &self.name)
            .field("state", &self.state)
            .field("detail", &self.detail.as_ref().map(|t| Redacted(t.len())))
            .field("input", &self.input.as_ref().map(|t| Redacted(t.len())))
            .field("output", &self.output.as_ref().map(|t| Redacted(t.len())))
            .field("at", &self.at)
            .finish()
    }
}

/// `turn_step.state`; `Other` for a missing or new value (readers skip such a step, like the
/// gateway's own panel).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum StepState {
    Running,
    Done,
    Failed,
    Other,
}

impl FromJsonStr for StepState {
    fn from_json_str<E: de::Error>(s: &str) -> Option<Self> {
        Some(
            StepState::deserialize(de::value::StrDeserializer::<E>::new(s))
                .unwrap_or(StepState::Other),
        )
    }
}

fn step_other() -> StepState {
    StepState::Other
}

fn lenient_step_state<'de, D: Deserializer<'de>>(d: D) -> Result<StepState, D::Error> {
    Ok(d.deserialize_any(Lenient::<StepState>(PhantomData))?
        .unwrap_or(StepState::Other))
}

fn lenient_at<'de, D: Deserializer<'de>>(d: D) -> Result<u32, D::Error> {
    Ok(lenient_u32(d)?.unwrap_or(0))
}

/// A JSON array of objects as `Vec<T>`, at most [`STEPS_MAX`] (the rest is skipped without
/// allocating); anything that is not an array is empty, an item that is not an object is skipped.
struct LenientSteps<T>(PhantomData<T>);

impl<'de, T: Deserialize<'de>> Visitor<'de> for LenientSteps<T> {
    type Value = Vec<T>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut a: A) -> Result<Self::Value, A::Error> {
        let mut v = Vec::new();
        while v.len() < STEPS_MAX {
            match a.next_element_seed(LenientObjSeed::<T>(PhantomData))? {
                Some(Some(t)) => v.push(t),
                Some(None) => {}
                None => return Ok(v),
            }
        }
        drain_seq(a)?;
        Ok(v)
    }
    fn visit_some<D: Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
        d.deserialize_any(self)
    }
    fn visit_map<A: MapAccess<'de>>(self, a: A) -> Result<Self::Value, A::Error> {
        crate::server::drain_map(a)?;
        Ok(Vec::new())
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        Ok(Vec::new())
    }
    lenient_other!(Vec::new());
}

struct LenientObjSeed<T>(PhantomData<T>);

impl<'de, T: Deserialize<'de>> de::DeserializeSeed<'de> for LenientObjSeed<T> {
    type Value = Option<T>;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
        d.deserialize_any(LenientObj(PhantomData))
    }
}

pub(crate) fn lenient_steps<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    d: D,
) -> Result<Vec<T>, D::Error> {
    d.deserialize_any(LenientSteps(PhantomData))
}

/// Over `/events` always `code: "TURN_ERROR"` with the reason in `message` (`events.py`).
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ErrorEv {
    #[serde(default, deserialize_with = "lenient_string")]
    pub code: String,
    #[serde(default, deserialize_with = "lenient_string")]
    pub message: String,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub turn_id: Option<String>,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub conversation: Option<String>,
}

/// Exactly one per `turn_start`. `reason`: an unknown value decodes as `Error` (§5: «treat any
/// other value as error»); `None` only when absent or not a string.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct TurnEndEv {
    #[serde(default, deserialize_with = "lenient_string")]
    pub turn_id: String,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub conversation: Option<String>,
    #[serde(default, deserialize_with = "lenient_end_reason")]
    pub reason: Option<TurnEndReason>,
    /// Gateway 5.1.2: the history id of the turn's assistant reply (`/speech` takes it). Absent
    /// when the reply reached the history after the run's final; never invented.
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub message_id: Option<String>,
    /// The files the agent delivered in this turn (`reply_attachments`); an older gateway sends
    /// none.
    #[serde(default, deserialize_with = "lenient_steps")]
    pub attachments: Vec<Attachment>,
}

// --- approvals (§20) ---------------------------------------------------------------------------

/// `approval_requested`, and each item of `GET /approvals` / `GET /conversations/{id}/approvals`
/// (same shape). CERTAIN (gateway v5.17.0 §12, §20, `services/approvals.py::requested`).
/// `title` (≤ 120 chars) and `summary` (≤ 500, the command of an `exec`) are plain text, never
/// markup. `expires_at` stays as sent (ISO 8601, e.g. `2026-12-15T18:02:00+00:00`): the gateway
/// sends `approval_resolved` `expired` itself, so a client needs no timer. `Debug` hides `title`
/// and `summary`.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct ApprovalEv {
    /// The gateway's id (≤ 64 chars); OpenClaw's never leaves the gateway.
    #[serde(default, deserialize_with = "lenient_string")]
    pub id: String,
    #[serde(default, deserialize_with = "lenient_string")]
    pub conversation: String,
    #[serde(default = "kind_other", deserialize_with = "lenient_kind")]
    pub kind: ApprovalKind,
    #[serde(default, deserialize_with = "lenient_string")]
    pub title: String,
    #[serde(default, deserialize_with = "lenient_string")]
    pub summary: String,
    #[serde(default = "risk_high", deserialize_with = "lenient_risk")]
    pub risk: ApprovalRisk,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub expires_at: Option<String>,
}

impl fmt::Debug for ApprovalEv {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ApprovalEv")
            .field("id", &self.id)
            .field("conversation", &self.conversation)
            .field("kind", &self.kind)
            .field("title", &Redacted(self.title.len()))
            .field("summary", &Redacted(self.summary.len()))
            .field("risk", &self.risk)
            .field("expires_at", &self.expires_at)
            .finish()
    }
}

/// `approval_resolved`. CERTAIN (v5.17.0 §12, `services/approvals.py`). `by`: who answered as the
/// others see it: a person's display name or a household device's name, `"OpenClaw"`
/// (`OPENCLAW_BY`) when approved in OpenClaw, `None` for a deny or expiry there, or the machine.
/// `Debug` hides `by`.
#[derive(Clone, PartialEq, Eq, Deserialize)]
pub struct ApprovalResolvedEv {
    #[serde(default, deserialize_with = "lenient_string")]
    pub id: String,
    #[serde(default, deserialize_with = "lenient_string")]
    pub conversation: String,
    #[serde(default = "decision_resolved", deserialize_with = "lenient_decision")]
    pub decision: ApprovalDecision,
    #[serde(default, deserialize_with = "lenient_opt_string")]
    pub by: Option<String>,
}

impl fmt::Debug for ApprovalResolvedEv {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ApprovalResolvedEv")
            .field("id", &self.id)
            .field("conversation", &self.conversation)
            .field("decision", &self.decision)
            .field("by", &self.by.as_ref().map(|b| Redacted(b.len())))
            .finish()
    }
}

/// `approval_requested.kind`: a command (`exec`) or a plugin action; `Other` for a missing or new
/// value.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ApprovalKind {
    Exec,
    Plugin,
    Other,
}

/// `approval_requested.risk`. Only an admin or owner with `home:admin` may approve `High` (every
/// `exec`). A missing or unknown value is `High`: the safe side.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ApprovalRisk {
    Normal,
    High,
}

/// `approval_resolved.decision` (and the `decision` of `POST /approvals/{id}`'s 200). `Resolved`:
/// settled another way, or a missing or unknown value.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ApprovalDecision {
    Approved,
    Denied,
    Expired,
    Resolved,
}

impl FromJsonStr for ApprovalKind {
    fn from_json_str<E: de::Error>(s: &str) -> Option<Self> {
        Some(
            ApprovalKind::deserialize(de::value::StrDeserializer::<E>::new(s))
                .unwrap_or(ApprovalKind::Other),
        )
    }
}

impl FromJsonStr for ApprovalRisk {
    fn from_json_str<E: de::Error>(s: &str) -> Option<Self> {
        Some(
            ApprovalRisk::deserialize(de::value::StrDeserializer::<E>::new(s))
                .unwrap_or(ApprovalRisk::High),
        )
    }
}

impl FromJsonStr for ApprovalDecision {
    fn from_json_str<E: de::Error>(s: &str) -> Option<Self> {
        Some(
            ApprovalDecision::deserialize(de::value::StrDeserializer::<E>::new(s))
                .unwrap_or(ApprovalDecision::Resolved),
        )
    }
}

fn kind_other() -> ApprovalKind {
    ApprovalKind::Other
}

fn risk_high() -> ApprovalRisk {
    ApprovalRisk::High
}

pub(crate) fn decision_resolved() -> ApprovalDecision {
    ApprovalDecision::Resolved
}

fn lenient_kind<'de, D: Deserializer<'de>>(d: D) -> Result<ApprovalKind, D::Error> {
    Ok(d.deserialize_any(Lenient::<ApprovalKind>(PhantomData))?
        .unwrap_or(ApprovalKind::Other))
}

fn lenient_risk<'de, D: Deserializer<'de>>(d: D) -> Result<ApprovalRisk, D::Error> {
    Ok(d.deserialize_any(Lenient::<ApprovalRisk>(PhantomData))?
        .unwrap_or(ApprovalRisk::High))
}

pub(crate) fn lenient_decision<'de, D: Deserializer<'de>>(
    d: D,
) -> Result<ApprovalDecision, D::Error> {
    Ok(d.deserialize_any(Lenient::<ApprovalDecision>(PhantomData))?
        .unwrap_or(ApprovalDecision::Resolved))
}

// --- a nested object that may be `null` or the wrong shape -----------------------------------

/// `Some(T)` for a JSON object (its fields as lenient as `T` makes them), `None` for anything else.
struct LenientObj<T>(PhantomData<T>);

impl<'de, T: Deserialize<'de>> Visitor<'de> for LenientObj<T> {
    type Value = Option<T>;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_map<A: MapAccess<'de>>(self, a: A) -> Result<Self::Value, A::Error> {
        T::deserialize(MapAccessDeserializer::new(a)).map(Some)
    }
    fn visit_some<D: Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
        d.deserialize_any(self)
    }
    fn visit_seq<A: SeqAccess<'de>>(self, a: A) -> Result<Self::Value, A::Error> {
        drain_seq(a)?;
        Ok(None)
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        Ok(None)
    }
    lenient_other!(None);
}

pub(crate) fn lenient_obj<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    d: D,
) -> Result<Option<T>, D::Error> {
    d.deserialize_any(LenientObj(PhantomData))
}

fn lenient_from<'de, D: Deserializer<'de>>(d: D) -> Result<MessageFrom, D::Error> {
    Ok(lenient_obj(d)?.unwrap_or_default())
}
