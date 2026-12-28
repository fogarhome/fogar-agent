//! The turn running in each conversation, open or not (IPC v24, «Actividad»): what `/events` says
//! of it, without its texts. Pure: [`crate::conversation::Chat`] keeps one [`Live`] per running
//! conversation (`queues::ACTIVITY_TURNS`) and the engine paces what the app is told.
//!
//! - Only headers: tool names, states, durations and the short `detail` the step list already
//!   shows. A step's input and output and the reply are never kept here.
//! - `since_ms` is the agent's own clock at the `turn_start` it saw. A turn known by a later event
//!   or by a conversation's state has none: it is not invented.
//!   shortcut: a `turn_start` replayed after a cut of the stream (≤ 2 min, the gateway's buffer) is
//!   dated when it arrives; the gateway sends no time. Use its time if it ever does.

use crate::{
    queues,
    steps::{self, StepEntry},
};
use fogar_ports::ipc::{ProgressKind, RunningTurn, StepState};
use fogar_proto::events::TurnStepEv;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Live {
    pub(crate) conversation: String,
    pub(crate) turn_id: String,
    since_ms: Option<u64>,
    progress: Option<ProgressKind>,
    tool: Option<String>,
    /// In start order, at most `queues::ACTIVITY_STEPS`.
    steps: Vec<StepEntry>,
    /// Steps left out for room, and the highest number among them (its updates are ignored).
    left_out: u32,
    left_out_to: u32,
    /// The SSE id of its latest event: a state read before it says nothing new.
    pub(crate) last: u64,
    /// Another turn of this conversation that ended while this one was held: a state read before
    /// may still have it running.
    pub(crate) ended: Option<String>,
}

impl Live {
    pub(crate) fn new(conversation: &str, turn_id: &str, since_ms: Option<u64>, last: u64) -> Self {
        Self {
            conversation: conversation.to_owned(),
            turn_id: turn_id.to_owned(),
            since_ms,
            progress: None,
            tool: None,
            steps: Vec::new(),
            left_out: 0,
            left_out_to: 0,
            last,
            ended: None,
        }
    }

    /// Its `turn_start`, seen after something else of it. `true` = changed.
    pub(crate) fn started(&mut self, now_ms: u64) -> bool {
        let new = self.since_ms.is_none();
        self.since_ms.get_or_insert(now_ms);
        new
    }

    /// `true` = changed.
    pub(crate) fn set_progress(&mut self, p: Option<ProgressKind>, tool: Option<&str>) -> bool {
        if self.progress == p && self.tool.as_deref() == tool {
            return false;
        }
        self.progress = p;
        self.tool = tool.map(str::to_owned);
        true
    }

    /// A `turn_step`. `true` = changed.
    pub(crate) fn step(&mut self, s: &TurnStepEv) -> bool {
        let known = |n| self.steps.iter().any(|x| x.step == n);
        if s.step.is_some_and(|n| n <= self.left_out_to && !known(n)) {
            return false;
        }
        let header = TurnStepEv {
            turn_id: String::new(),
            conversation: None,
            step: s.step,
            name: s.name.clone(),
            state: s.state,
            ms: s.ms,
            detail: s.detail.clone(),
            input: None,
            output: None,
        };
        if !steps::apply(&mut self.steps, &header, "") {
            return false;
        }
        self.steps.sort_by_key(|s| s.step);
        while self.steps.len() > queues::ACTIVITY_STEPS {
            // What still runs is the last to go.
            let i = self
                .steps
                .iter()
                .position(|s| s.state != StepState::Running);
            let gone = self.steps.remove(i.unwrap_or(0));
            self.left_out += 1;
            self.left_out_to = self.left_out_to.max(gone.step);
        }
        true
    }

    /// The steps of a state of this same turn. A step only goes from running to finished, so
    /// whichever says finished is the later one. `true` = changed.
    pub(crate) fn merge(&mut self, snapshot: &[TurnStepEv]) -> bool {
        let (mut changed, mut ended) = (false, false);
        for s in snapshot {
            let old = self.steps.iter().find(|x| Some(x.step) == s.step);
            let newer = old.is_none_or(|x| {
                x.state == StepState::Running && s.state != fogar_proto::events::StepState::Running
            });
            ended |= newer && old.is_some();
            changed |= newer && self.step(s);
        }
        if ended {
            // The end of a step was missed: what it was doing then is over.
            self.set_progress(None, None);
        }
        changed
    }

    pub(crate) fn view(&self) -> RunningTurn {
        let mut v = RunningTurn::default();
        v.conversation = self.conversation.clone();
        v.turn_id = self.turn_id.clone();
        v.since_ms = self.since_ms;
        v.progress = self.progress;
        v.tool = self.tool.clone();
        v.steps = self.steps.iter().map(StepEntry::view).collect();
        v.steps_left_out = self.left_out;
        v
    }
}
