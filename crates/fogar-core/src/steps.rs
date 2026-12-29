//! The steps of a turn (IPC v13, gateway §5 `turn_step` and the history's `steps`): what the
//! agent did (tool calls), kept per turn of the open conversation and shown folded at their place
//! in the reply.
//!
//! - At most [`queues::TURN_STEPS`] per turn (the gateway's own limit); a further new step is
//!   dropped. A `turn_step` with a number already seen updates that step; its place (`at`) is the
//!   reply's length in UTF-16 units when the step was first seen (§5), and an update that brings
//!   no `detail`/`input`/`output` keeps the earlier ones (as the gateway's panel does).
//! - Texts are cut at ingest (decision D2): `input` and `output` to `STEP_IO_MAX_BYTES`, `detail`
//!   to `STEP_DETAIL_MAX_BYTES`. They are a command and what it printed: control, bidi and
//!   invisible characters (but `\n`, `\t`) are written out as `<U+XXXX>`, never dropped, and the
//!   step is marked `cut`. The view gets the header only (`detail` cut to
//!   `STEP_DETAIL_VIEW_MAX_BYTES`); the texts go to the app only on `StepIo`.
//! - Memory: the texts of the open conversation stay within [`queues::STEPS_TEXT_BYTES`]; past
//!   it the oldest steps lose them (the header stays, `io` turns false).
//! - Never logged, never written to disk: `Debug` prints sizes only.

use crate::{conversation, queues};
use fogar_ports::ipc::{
    STEP_DETAIL_MAX_BYTES, STEP_DETAIL_VIEW_MAX_BYTES, STEP_IO_MAX_BYTES, StepIo, StepState,
    StepView,
};
use fogar_proto::events::{self as ev, HistoryStep, TurnStepEv};
use std::fmt::Write as _;

/// One step as the store keeps it.
#[derive(Clone, PartialEq, Eq, Default)]
pub struct StepEntry {
    pub step: u32,
    pub name: Option<String>,
    pub state: StepState,
    pub ms: Option<u32>,
    pub detail: Option<String>,
    pub input: Option<String>,
    pub output: Option<String>,
    /// A text was cut or had hidden characters written out.
    pub cut: bool,
    /// UTF-16 offset into the turn's reply.
    pub at: u32,
}

impl std::fmt::Debug for StepEntry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StepEntry")
            .field("step", &self.step)
            .field("name", &self.name)
            .field("state", &self.state)
            .field("ms", &self.ms)
            .field("text_bytes", &self.text_bytes())
            .field("at", &self.at)
            .finish_non_exhaustive()
    }
}

/// The reply's length in UTF-16 units (JavaScript's `String.length`, Swift's `utf16.count`).
pub(crate) fn utf16_len(s: &str) -> u32 {
    u32::try_from(s.encode_utf16().count()).unwrap_or(u32::MAX)
}

/// `s` with every control, bidi or invisible character but `\n` and `\t` written out as
/// `<U+XXXX>`; `true` when there was one.
pub(crate) fn escaped(s: &str) -> (String, bool) {
    let hidden = |c: char| crate::discovery::spoofing(c) && !matches!(c, '\n' | '\t');
    if !s.chars().any(hidden) {
        return (s.to_owned(), false);
    }
    let mut out = String::with_capacity(s.len() + 16);
    for c in s.chars() {
        if hidden(c) {
            let _ = write!(out, "<U+{:04X}>", u32::from(c));
        } else {
            out.push(c);
        }
    }
    (out, true)
}

/// A gateway text as kept: escaped, then cut to `max` bytes. `true`: not the whole original.
fn kept(s: Option<&str>, max: usize) -> (Option<String>, bool) {
    let Some(s) = s.filter(|s| !s.is_empty()) else {
        return (None, false);
    };
    // Escaping can only grow it: cut first (at most 6x the bound is escaped), then cut again.
    let pre = conversation::cut(s, max);
    let (e, hidden) = escaped(pre);
    let out = conversation::cut(&e, max);
    let cut = hidden || pre.len() < s.len() || out.len() < e.len();
    (Some(out.to_owned()), cut)
}

fn state(s: ev::StepState) -> Option<StepState> {
    match s {
        ev::StepState::Running => Some(StepState::Running),
        ev::StepState::Done => Some(StepState::Done),
        ev::StepState::Failed => Some(StepState::Failed),
        ev::StepState::Other => None,
    }
}

impl StepEntry {
    fn texts(
        &mut self,
        detail: Option<&str>,
        input: Option<&str>,
        output: Option<&str>,
        keep: bool,
    ) {
        for (slot, new, max) in [
            (&mut self.detail, detail, STEP_DETAIL_MAX_BYTES),
            (&mut self.input, input, STEP_IO_MAX_BYTES),
            (&mut self.output, output, STEP_IO_MAX_BYTES),
        ] {
            let (v, cut) = kept(new, max);
            if v.is_some() || !keep {
                *slot = v;
                self.cut |= cut;
            }
        }
    }

    /// A live `turn_step` (or one of a state's `turn.steps`) first seen when the reply was `at`
    /// long. `None`: no usable number or an unknown state (skipped, like the gateway's panel).
    fn live(s: &TurnStepEv, at: u32) -> Option<Self> {
        let mut e = Self {
            step: s.step.filter(|&n| n >= 1)?,
            name: s.name.clone(),
            state: state(s.state)?,
            ms: s.ms,
            at,
            ..Self::default()
        };
        e.texts(
            s.detail.as_deref(),
            s.input.as_deref(),
            s.output.as_deref(),
            false,
        );
        Some(e)
    }

    /// The bytes its texts hold (the memory budget).
    pub(crate) fn text_bytes(&self) -> usize {
        [&self.detail, &self.input, &self.output]
            .into_iter()
            .map(|t| t.as_ref().map_or(0, String::len))
            .sum()
    }

    /// What its header costs the view's text budget: the fields' JSON, the name and the short
    /// detail as escaped (written-out characters leave at most `"`, `\`, `\n`, `\t`: 2x).
    pub(crate) fn view_bytes(&self) -> usize {
        96 + self.name.as_ref().map_or(0, String::len)
            + 2 * self
                .detail
                .as_ref()
                .map_or(0, |d| d.len().min(STEP_DETAIL_VIEW_MAX_BYTES))
    }

    pub(crate) fn view(&self) -> StepView {
        let mut v = StepView::default();
        self.write_view(&mut v);
        v
    }

    /// Writes its header into `v`, touching only what differs (no allocation when nothing
    /// does). `true` = changed.
    pub(crate) fn write_view(&self, v: &mut StepView) -> bool {
        use conversation::{set, set_clone};
        let same_detail = match (&v.detail, &self.detail) {
            (None, None) => true,
            (Some(s), Some(d)) if d.len() <= STEP_DETAIL_VIEW_MAX_BYTES => s == d,
            (Some(s), Some(d)) => {
                s.strip_suffix('…')
                    == Some(conversation::cut(
                        d,
                        STEP_DETAIL_VIEW_MAX_BYTES - '…'.len_utf8(),
                    ))
            }
            _ => false,
        };
        if !same_detail {
            v.detail = self.detail.as_deref().map(short);
        }
        !same_detail
            | set(&mut v.step, self.step)
            | set_clone(&mut v.name, &self.name)
            | set(&mut v.state, self.state)
            | set(&mut v.ms, self.ms)
            | set(&mut v.at, self.at)
            | set(&mut v.io, self.input.is_some() || self.output.is_some())
    }

    pub(crate) fn io(&self, turn: &str) -> StepIo {
        let mut v = StepIo::default();
        v.turn = turn.to_owned();
        v.step = self.step;
        v.detail = self.detail.clone();
        v.input = self.input.clone();
        v.output = self.output.clone();
        v.cut = self.cut;
        v
    }

    /// Frees its texts but the short detail (the memory budget).
    fn shed(&mut self) {
        self.input = None;
        self.output = None;
        if let Some(d) = self.detail.as_mut()
            && d.len() > STEP_DETAIL_VIEW_MAX_BYTES
        {
            *d = short(d);
        }
    }
}

/// The headers the view shows: the newest within [`queues::STEPS_VIEW_BYTES`] (the reply keeps
/// the rest of the text budget), and what they cost.
pub(crate) fn shown(steps: &[StepEntry]) -> (&[StepEntry], usize) {
    let mut used = 0;
    let mut first = steps.len();
    for (i, s) in steps.iter().enumerate().rev() {
        let n = s.view_bytes();
        if used + n > queues::STEPS_VIEW_BYTES {
            break;
        }
        used += n;
        first = i;
    }
    (&steps[first..], used)
}

/// One line cut to `STEP_DETAIL_VIEW_MAX_BYTES` with «…» when it was longer.
fn short(d: &str) -> String {
    if d.len() <= STEP_DETAIL_VIEW_MAX_BYTES {
        return d.to_owned();
    }
    let mut s = conversation::cut(d, STEP_DETAIL_VIEW_MAX_BYTES - '…'.len_utf8()).to_owned();
    s.push('…');
    s
}

/// Applies a live `turn_step` to a turn's steps; `reply` is its text so far. `true` = changed.
pub(crate) fn apply(steps: &mut Vec<StepEntry>, s: &TurnStepEv, reply: &str) -> bool {
    let Some(n) = s.step.filter(|&n| n >= 1) else {
        return false;
    };
    if let Some(old) = steps.iter_mut().find(|x| x.step == n) {
        let Some(st) = state(s.state) else {
            return false;
        };
        let mut new = old.clone();
        new.name = s.name.clone();
        new.state = st;
        new.ms = s.ms;
        new.texts(
            s.detail.as_deref(),
            s.input.as_deref(),
            s.output.as_deref(),
            true,
        );
        let changed = *old != new;
        *old = new;
        return changed;
    }
    if steps.len() >= queues::TURN_STEPS {
        return false;
    }
    match StepEntry::live(s, utf16_len(reply)) {
        Some(e) => {
            steps.push(e);
            true
        }
        None => false,
    }
}

/// The steps of a state's running turn (`turn.steps`, no `at`): placed after the text it has so
/// far, as the gateway's panel does.
pub(crate) fn from_snapshot(list: &[TurnStepEv], reply: &str) -> Vec<StepEntry> {
    let mut steps = Vec::new();
    for s in list {
        apply(&mut steps, s, reply);
    }
    steps
}

/// A history reply's steps: `done`/`failed` only, numbered by position (from 1).
pub(crate) fn from_history(list: Vec<HistoryStep>) -> Vec<StepEntry> {
    list.into_iter()
        .take(queues::TURN_STEPS)
        .zip(1u32..)
        .filter_map(|(s, n)| {
            let st = state(s.state).filter(|st| *st != StepState::Running)?;
            let mut e = StepEntry {
                step: n,
                name: s.name,
                state: st,
                at: s.at,
                ..StepEntry::default()
            };
            e.texts(
                s.detail.as_deref(),
                s.input.as_deref(),
                s.output.as_deref(),
                false,
            );
            Some(e)
        })
        .collect()
}

/// A `turn_step` as the store takes it in (also into the open-conversation buffer): its texts
/// cut, so a long output never fills the buffer (it is charged what it keeps). One character
/// over each bound is left, so the ingest still sees the text was longer and marks it `cut`.
pub(crate) fn cut_event(s: &mut TurnStepEv) {
    for (t, max) in [
        (&mut s.detail, STEP_DETAIL_MAX_BYTES),
        (&mut s.input, STEP_IO_MAX_BYTES),
        (&mut s.output, STEP_IO_MAX_BYTES),
    ] {
        if let Some(v) = t.as_mut() {
            let n = conversation::cut(v, max + 4).len();
            v.truncate(n);
        }
    }
}

/// Keeps the texts of the steps within [`queues::STEPS_TEXT_BYTES`]: the oldest lose them first
/// (`turns` oldest first).
pub(crate) fn shed<'a>(turns: impl DoubleEndedIterator<Item = &'a mut Vec<StepEntry>>) {
    let mut used = 0usize;
    for steps in turns.rev() {
        for s in steps.iter_mut().rev() {
            let n = s.text_bytes();
            if used + n > queues::STEPS_TEXT_BYTES {
                s.shed();
                // What it keeps (the short detail) still counts.
                used += s.text_bytes();
            } else {
                used += n;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn step(v: serde_json::Value) -> TurnStepEv {
        match fogar_proto::events::decode_event(&v.to_string()) {
            ev::Event::TurnStep(s) => s,
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn a_step_is_placed_once_and_updated_in_place() {
        let mut steps = Vec::new();
        let run = step(
            serde_json::json!({"type":"turn_step","turn_id":"t","step":1,
            "name":"exec","state":"running","detail":"ls","input":"ls -la"}),
        );
        // «añ» + an emoji: 2 + 2 UTF-16 units, 6 bytes.
        assert!(apply(&mut steps, &run, "añ😀"));
        assert_eq!(steps[0].at, 4);
        let done = step(
            serde_json::json!({"type":"turn_step","turn_id":"t","step":1,
            "name":"exec","state":"done","ms":20,"output":"total 0"}),
        );
        assert!(apply(&mut steps, &done, "añ😀 y más"));
        assert_eq!(steps.len(), 1);
        let s = &steps[0];
        assert_eq!((s.state, s.ms, s.at), (StepState::Done, Some(20), 4));
        // An update without texts keeps the earlier ones.
        assert_eq!(s.input.as_deref(), Some("ls -la"));
        assert_eq!(s.detail.as_deref(), Some("ls"));
        assert_eq!(s.output.as_deref(), Some("total 0"));
        assert!(
            !apply(&mut steps, &done, "otro"),
            "same again changes nothing"
        );
        // No number, number 0, unknown state: skipped.
        for v in [
            serde_json::json!({"type":"turn_step","turn_id":"t","state":"done"}),
            serde_json::json!({"type":"turn_step","turn_id":"t","step":0,"state":"done"}),
            serde_json::json!({"type":"turn_step","turn_id":"t","step":2,"state":"paused"}),
        ] {
            assert!(!apply(&mut steps, &step(v), ""));
        }
        assert_eq!(steps.len(), 1);
    }

    #[test]
    fn at_most_turn_steps_per_turn() {
        let mut steps = Vec::new();
        for n in 1..=queues::TURN_STEPS + 3 {
            apply(
                &mut steps,
                &step(
                    serde_json::json!({"type":"turn_step","turn_id":"t","step":n,"state":"running"}),
                ),
                "",
            );
        }
        assert_eq!(steps.len(), queues::TURN_STEPS);
        // A known one still updates when full.
        assert!(apply(
            &mut steps,
            &step(serde_json::json!({"type":"turn_step","turn_id":"t","step":1,"state":"done"})),
            ""
        ));
    }

    #[test]
    fn texts_are_cut_and_hidden_characters_written_out() {
        let long = "x".repeat(10_000);
        let s = step(
            serde_json::json!({"type":"turn_step","turn_id":"t","step":1,
            "state":"done","detail":"a\u{202E}b","input":long,"output":"é".repeat(5000)}),
        );
        let mut steps = Vec::new();
        apply(&mut steps, &s, "");
        let e = &steps[0];
        assert_eq!(e.detail.as_deref(), Some("a<U+202E>b"));
        assert_eq!(e.input.as_ref().map(String::len), Some(STEP_IO_MAX_BYTES));
        let out = e.output.as_deref().unwrap_or_default();
        assert!(out.len() <= STEP_IO_MAX_BYTES && out.chars().all(|c| c == 'é'));
        assert!(e.cut);
        // Line breaks and tabs stay; the clean short one is not cut.
        let ok = step(
            serde_json::json!({"type":"turn_step","turn_id":"t","step":2,
            "state":"done","input":"a\n\tb"}),
        );
        apply(&mut steps, &ok, "");
        assert_eq!(steps[1].input.as_deref(), Some("a\n\tb"));
        assert!(!steps[1].cut);
        // An escape sequence (ANSI) cannot recolour the app.
        let (e, hidden) = escaped("\u{1b}[31mrojo");
        assert_eq!((e.as_str(), hidden), ("<U+001B>[31mrojo", true));
    }

    #[test]
    fn the_view_has_the_header_only() {
        let s = step(
            serde_json::json!({"type":"turn_step","turn_id":"t","step":3,
            "name":"web_search","state":"done","ms":5,"detail":"d".repeat(300),"input":"q","output":"r"}),
        );
        let mut steps = Vec::new();
        apply(&mut steps, &s, "hola");
        let v = steps[0].view();
        assert_eq!((v.step, v.at, v.ms, v.io), (3, 4, Some(5), true));
        let d = v.detail.unwrap_or_default();
        assert!(d.len() <= STEP_DETAIL_VIEW_MAX_BYTES && d.ends_with('…'));
        let io = steps[0].io("t");
        assert_eq!(io.detail.as_ref().map(String::len), Some(300));
        assert_eq!(
            (io.input.as_deref(), io.output.as_deref()),
            (Some("q"), Some("r"))
        );
    }

    #[test]
    fn history_steps_keep_done_and_failed_only() {
        let h: Vec<HistoryStep> = serde_json::from_value(serde_json::json!([
            {"name":"a","state":"done","at":0,"input":"i"},
            {"name":"b","state":"running","at":3},
            {"name":"c","state":"failed","at":9,"output":"o"},
        ]))
        .unwrap_or_default();
        let s = from_history(h);
        let got: Vec<(u32, u32, StepState)> = s.iter().map(|s| (s.step, s.at, s.state)).collect();
        assert_eq!(got, [(1, 0, StepState::Done), (3, 9, StepState::Failed)]);
    }

    /// Review M2: a turn's headers never take more than their half of the text budget; the
    /// newest stay. Shed steps' short details still count (L1).
    #[test]
    fn the_view_shows_the_newest_headers_within_their_budget() {
        let steps: Vec<StepEntry> = (1..=200)
            .map(|n| StepEntry {
                step: n,
                name: Some("n".repeat(128)),
                detail: Some("\"".repeat(STEP_DETAIL_MAX_BYTES)),
                ..StepEntry::default()
            })
            .collect();
        let (seen, cost) = shown(&steps);
        assert!(
            cost <= queues::STEPS_VIEW_BYTES && !seen.is_empty(),
            "{cost}"
        );
        assert_eq!(seen.last().map(|s| s.step), Some(200));
        assert!(seen.len() < steps.len());
        let few = &steps[..3];
        assert_eq!(shown(few).0.len(), 3);

        let mut turns = [steps];
        for s in &mut turns[0] {
            s.input = Some("x".repeat(STEP_IO_MAX_BYTES));
            s.output = Some("x".repeat(STEP_IO_MAX_BYTES));
        }
        shed(turns.iter_mut());
        let total: usize = turns.iter().flatten().map(StepEntry::text_bytes).sum();
        assert!(
            total <= queues::STEPS_TEXT_BYTES + 200 * STEP_DETAIL_VIEW_MAX_BYTES,
            "{total}"
        );
        assert!(
            total > queues::STEPS_TEXT_BYTES,
            "the short details kept are counted"
        );
    }

    #[test]
    fn the_oldest_lose_their_texts_past_the_budget() {
        let big = "x".repeat(STEP_IO_MAX_BYTES);
        let per_turn = 50;
        let mut turns: Vec<Vec<StepEntry>> = (0..20)
            .map(|_| {
                (1..=per_turn)
                    .map(|n| StepEntry {
                        step: n,
                        input: Some(big.clone()),
                        output: Some(big.clone()),
                        ..StepEntry::default()
                    })
                    .collect()
            })
            .collect();
        shed(turns.iter_mut());
        let total: usize = turns.iter().flatten().map(StepEntry::text_bytes).sum();
        assert!(total <= queues::STEPS_TEXT_BYTES, "{total}");
        assert!(
            turns
                .last()
                .is_some_and(|t| t.iter().all(|s| s.input.is_some()))
        );
        assert!(turns[0][0].input.is_none() && !turns[0][0].view().io);
    }

    #[test]
    fn a_cut_event_is_still_marked_cut() {
        let mut s = step(
            serde_json::json!({"type":"turn_step","turn_id":"t","step":1,
            "state":"done","output":"é".repeat(STEP_IO_MAX_BYTES)}),
        );
        cut_event(&mut s);
        assert!(
            s.output
                .as_ref()
                .is_some_and(|o| o.len() > STEP_IO_MAX_BYTES && o.len() <= STEP_IO_MAX_BYTES + 4)
        );
        let mut steps = Vec::new();
        apply(&mut steps, &s, "");
        assert!(steps[0].cut);
        assert!(
            steps[0]
                .output
                .as_ref()
                .is_some_and(|o| o.len() <= STEP_IO_MAX_BYTES)
        );
    }

    #[test]
    fn debug_prints_sizes_never_texts() {
        let s = StepEntry {
            detail: Some("secreto1".into()),
            input: Some("secreto2".into()),
            output: Some("secreto3".into()),
            ..StepEntry::default()
        };
        let dbg = format!("{s:?} {:?} {:?}", s.view(), s.io("t"));
        assert!(!dbg.contains("secreto"), "{dbg}");
    }
}
