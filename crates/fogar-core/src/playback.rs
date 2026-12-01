//! The single output point (spec S2, «Punto único de salida de audio», Sito 2026-11-19).
//!
//! **Rule: Fogar never sounds without something visible on screen.** It binds the audio Fogar
//! plays on its own (notices, pushes). A reply the person asked to hear («Escuchar») plays to the
//! end whatever the window shows, and through a link drop (Sito 2026-12-01).
//! - [`PlaybackGate`] is the only owner of the speaker port: `AgentPorts` hands it the
//!   `AudioSink` and the engine keeps only the gate (archtest R12: no other file names the port).
//! - A turn's audio reaches the speaker only after the app confirms it is SHOWING that turn
//!   (IPC v5's `TurnVisible`; IPC v6 has no confirmation and nothing feeds the gate until PR 5,
//!   which decides how the app confirms). [`PlaybackGate::visible`] is that one entry.
//! - Until then the turn's audio waits in a bounded buffer of [`UNSEEN_MAX_SAMPLES`] (3 s at
//!   24 kHz, ~144 KB). If no confirmation arrives within [`VISIBLE_DEADLINE`] (2 s from the
//!   `turn_start`), or the buffer fills, the turn's audio is discarded (counted in
//!   `tts_turns_muted` / `tts_samples_muted`) and the turn stays text only (`TurnAudio::Muted`).
//!   A confirmation after that changes nothing: the turn stays muted. The device is not even
//!   opened for audio nobody confirmed.
//! - Without the app (nobody subscribed) nothing ever confirms, so nothing sounds.
//! - Barge-in / Cancel ([`PlaybackGate::stop`]) silences at once and discards what waits.
//!
//! **Async device calls (issues #24, #31).** `AudioSink::open` and `ActivePlayback::close` are
//! futures that wait inside the adapter and never block the runtime; each runs as a task of the
//! gate's own `JoinSet`. At most one open is in flight; past [`OPEN_DEADLINE`] it is aborted (the
//! adapter abandons it; a result that already arrived is released, never used), a close past
//! `capture::CLOSE_DEADLINE` is aborted too (the dropped handle stops on its own), and no open
//! starts while a close still runs.
//!
//! **A dead output recovers (issue #25).** Before writing, the gate asks `is_alive()`. A dead
//! playback is closed (a gate task), what waited for it is dropped (as after a failed open)
//! and a new one is opened (lazily, when there is audio to play) with backoff ([`OPEN_BACKOFF_BASE`] doubling up to [`OPEN_BACKOFF_CAP`]), without
//! waiting for `SessionDown`. `tts_frames_played` counts only frames a live output accepted (at
//! least one sample); everything else goes to `tts_samples_dropped`.
//!
//! **Energy.** The output is released [`IDLE_CLOSE`] after it drained with no turn open (spec
//! S2 B, engine), and while offline. The only timers: the turn's visibility deadline, the open
//! deadline, a drain check while audio is queued (at the estimated end of what is queued, never
//! more often than [`DRAIN_POLL_MIN`]) and the idle close.
//!
//! **No content kept.** Samples are held only while they wait (bounded); `Debug` shows sizes.

use crate::{capture::Releases, conversation, stats::Stats, time::sleep_until_opt};
use fogar_ports::{
    audio::{ActivePlayback, AudioError, AudioFormat, AudioSink, OPEN_MAX},
    clock::{Clock, Mono},
};

/// Whether a turn's reply was heard (IPC v5 showed it; v6 has no audio mark until PR 5).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TurnAudio {
    Played,
    /// Audio arrived but nobody confirmed the turn was on screen: text only.
    Muted,
}
use fogar_proto::audio::{TTS_RATE_HZ, TtsFrame};
use std::{sync::Arc, time::Duration};
use tokio::task::{AbortHandle, JoinSet};

/// How long a turn's audio may wait for `TurnVisible`, from its `turn_start` (spec S2).
// shortcut: no turn is followed until PR 5 (nothing feeds the gate in S4 PR 4a).
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) const VISIBLE_DEADLINE: Duration = Duration::from_secs(2);
/// Unconfirmed (or not yet writable) audio kept per turn: 3 s at 24 kHz (spec S2, ~144 KB).
pub(crate) const UNSEEN_MAX_SAMPLES: usize = 3 * TTS_RATE_HZ as usize;
/// The output closes this long after it drained with no turn open (energy; spec S2 B).
pub(crate) const IDLE_CLOSE: Duration = Duration::from_secs(2);
/// Core-side bound on one open (the adapter's own bound plus slack).
pub(crate) const OPEN_DEADLINE: Duration = OPEN_MAX.saturating_add(Duration::from_millis(500));
/// Shortest interval between two drain checks while audio is queued.
pub(crate) const DRAIN_POLL_MIN: Duration = Duration::from_millis(100);
/// How long shutdown waits for the device jobs before it aborts what is left (never blocks).
const RELEASE_WAIT_ON_STOP: Duration = Duration::from_millis(500);
const OPEN_BACKOFF_BASE: Duration = Duration::from_millis(500);
const OPEN_BACKOFF_CAP: Duration = Duration::from_secs(8);

/// Whether the app confirmed the current turn as visible.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Visible {
    /// Not yet; the audio waits (bounded) until `until`.
    // shortcut: built only by `follow`, idle until PR 5.
    #[cfg_attr(not(test), allow(dead_code))]
    Waiting { until: Mono },
    /// Confirmed in time: its audio plays.
    Seen,
    /// Not confirmed in time (or the buffer filled): its audio is discarded.
    Muted,
}

/// The turn whose audio the gate handles (the turn machine's current or last turn).
#[derive(Debug)]
struct TurnPlay {
    turn_seq: u16,
    /// The id as the view shows it (and the app confirms it).
    view_id: String,
    visible: Visible,
    /// The turn machine no longer has it (turn_end, cut, replaced by nothing).
    over: bool,
    /// The view was told this turn played / was muted (each at most once).
    marked: Option<TurnAudio>,
}

/// Result of a device job.
enum Job {
    Opened(Result<Box<dyn ActivePlayback>, AudioError>),
    Released,
}

struct OpenJob {
    job: AbortHandle,
    since: Mono,
    /// `false` once nobody waits for it (deadline passed, link down): released on arrival.
    wanted: bool,
}

/// The single owner of the speaker. Lives inside the engine task (no locks).
pub(crate) struct PlaybackGate {
    sink: Arc<dyn AudioSink>,
    stats: Arc<Stats>,
    format: AudioFormat,
    /// Device open/close tasks: one open at most, plus the closes.
    jobs: JoinSet<Job>,
    open_job: Option<OpenJob>,
    releasing: Releases,
    device: Option<Box<dyn ActivePlayback>>,
    failures: u32,
    retry_at: Option<Mono>,
    /// First `DeviceBusy` of the current wait for the output: the audio that waits is kept
    /// only until `OPEN_DEADLINE` after it (review N1 of #31).
    busy_since: Option<Mono>,
    turn: Option<TurnPlay>,
    /// Audio of `turn` not written yet (unconfirmed, or waiting for the device), with its frame
    /// boundaries. Both bounded by `UNSEEN_MAX_SAMPLES`.
    pending: Vec<i16>,
    pending_frames: Vec<usize>,
    /// Reused for TTS sample conversion: no allocation per frame after warm-up.
    scratch: Vec<i16>,
    speaking: bool,
    drain_at: Option<Mono>,
    idle_close_at: Option<Mono>,
}

impl std::fmt::Debug for PlaybackGate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PlaybackGate")
            .field("open", &self.device.is_some())
            .field("visible", &self.turn.as_ref().map(|t| t.visible))
            .field("pending_samples", &self.pending.len())
            .field("jobs", &self.jobs.len())
            .field("failures", &self.failures)
            .finish_non_exhaustive()
    }
}

fn samples_duration(n: usize) -> Duration {
    let n = u64::try_from(n).unwrap_or(u64::MAX);
    Duration::from_micros(n.saturating_mul(1_000_000) / u64::from(TTS_RATE_HZ))
}

/// Review F4 of #32: discarded audio is zeroed before the buffer is reused, so no TTS content
/// lingers in spare capacity.
fn wipe(v: &mut Vec<i16>) {
    v.fill(0);
    v.clear();
}

fn earliest(a: Option<Mono>, b: Option<Mono>) -> Option<Mono> {
    match (a, b) {
        (Some(x), Some(y)) => Some(if x <= y { x } else { y }),
        (x, None) => x,
        (None, y) => y,
    }
}

impl PlaybackGate {
    /// Takes the speaker port from the composition root. Touches nothing: no open.
    pub(crate) fn new(sink: Arc<dyn AudioSink>, stats: Arc<Stats>) -> Self {
        Self {
            sink,
            stats,
            format: AudioFormat::mono(TTS_RATE_HZ),
            jobs: JoinSet::new(),
            open_job: None,
            releasing: Releases::default(),
            device: None,
            failures: 0,
            retry_at: None,
            busy_since: None,
            turn: None,
            pending: Vec::new(),
            pending_frames: Vec::new(),
            scratch: Vec::new(),
            speaking: false,
            drain_at: None,
            idle_close_at: None,
        }
    }

    /// Audio is playing or about to (for barge-in: a new text or take cuts it).
    // shortcut: barge-in has nothing to cut in S4 PR 4a; Task 4 / PR 5 call it again.
    #[allow(dead_code)]
    pub(crate) fn playing(&self) -> bool {
        self.speaking
            || self.device.as_ref().is_some_and(|d| d.queued_samples() > 0)
            || (self.seen() && !self.pending.is_empty())
    }

    /// For the view: the turn whose audio waits for `TurnVisible`.
    // shortcut: IPC v6 shows no playback state until PR 5.
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn awaiting_visible(&self) -> Option<&str> {
        self.turn
            .as_ref()
            .filter(|t| matches!(t.visible, Visible::Waiting { .. }))
            .map(|t| t.view_id.as_str())
    }

    /// The output accepted some audio of `view_id` (the current or last followed turn).
    pub(crate) fn played(&self, view_id: &str) -> bool {
        self.turn
            .as_ref()
            .is_some_and(|t| t.view_id == view_id && t.marked == Some(TurnAudio::Played))
    }

    fn seen(&self) -> bool {
        self.turn
            .as_ref()
            .is_some_and(|t| t.visible == Visible::Seen)
    }

    /// Follows the turn machine's current turn (`None` = no turn open). A new turn starts
    /// waiting for its confirmation now; whatever the previous one still had waiting is dropped.
    // shortcut: no turn is followed until PR 5 (nothing feeds the gate in S4 PR 4a).
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn follow(&mut self, turn: Option<(&str, u16)>, now: Mono) {
        // Review F1 of #32: a `turn_start` repeating the (id, seq) of a turn that already ended
        // (turn_end, Cancel, barge-in) is a NEW turn: it waits for its own confirmation.
        let same = match (turn, self.turn.as_ref()) {
            (Some((id, seq)), Some(t)) => {
                t.turn_seq == seq && t.view_id == conversation::bounded(id) && !t.over
            }
            _ => false,
        };
        match turn {
            Some(_) if same => {}
            Some((id, seq)) => {
                self.discard_pending();
                self.turn = Some(TurnPlay {
                    turn_seq: seq,
                    view_id: conversation::bounded(id).to_owned(),
                    visible: Visible::Waiting {
                        until: now.saturating_add(VISIBLE_DEADLINE),
                    },
                    over: false,
                    marked: None,
                });
            }
            None => {
                if let Some(t) = self.turn.as_mut() {
                    t.over = true;
                }
            }
        }
        self.rearm(now);
    }

    /// The app confirmed `view_id` is on screen. Only the current turn, only while it waits:
    /// a late or unknown confirmation changes nothing.
    // shortcut: IPC v6 has no visibility confirmation until PR 5.
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn visible(&mut self, view_id: &str, now: Mono) {
        let Some(t) = self.turn.as_mut() else {
            return;
        };
        if view_id.is_empty() || t.view_id != view_id {
            return;
        }
        if let Visible::Waiting { until } = t.visible {
            if now >= until {
                // The deadline passed and its timer has not run yet: late is late.
                self.mute(now, false);
                return;
            }
            t.visible = Visible::Seen;
            Stats::inc(&self.stats.tts_turns_seen);
            self.pump(now);
        }
        self.rearm(now);
    }

    /// Samples waiting to sound: queued in the device plus waiting in the gate. The engine
    /// reads a listened reply's stream only while this is low (backpressure on the stream).
    pub(crate) fn queued_samples(&self) -> usize {
        self.device
            .as_ref()
            .map_or(0, |d| d.queued_samples())
            .saturating_add(self.pending.len())
    }

    /// PCM16 little-endian samples (`pcm.len()` even; the caller carries an odd byte) of the
    /// turn `turn_seq` (S4 PR 6: a reply listened to on demand).
    pub(crate) fn on_pcm(&mut self, turn_seq: u16, pcm: &[u8], now: Mono) {
        self.scratch.clear();
        self.scratch.extend(pcm.chunks_exact(2).map(|s| {
            i16::from_le_bytes([
                s.first().copied().unwrap_or(0),
                s.get(1).copied().unwrap_or(0),
            ])
        }));
        let n = self.scratch.len();
        if n == 0 {
            return;
        }
        self.take_frame(turn_seq, n, now);
        wipe(&mut self.scratch);
        self.rearm(now);
    }

    /// One TTS frame of the current turn (the engine already checked its `turn_seq`).
    // shortcut: nothing feeds the gate in S4 PR 4a (no audio is played); PR 5 calls it again.
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn on_frame(&mut self, frame: &TtsFrame<'_>, now: Mono) {
        self.scratch.clear();
        self.scratch.extend(frame.samples());
        let n = self.scratch.len();
        // Review H2 of #32: an empty frame carries nothing and must not cost a boundary entry.
        if n == 0 {
            return;
        }
        self.take_frame(frame.turn_seq, n, now);
        wipe(&mut self.scratch);
        self.rearm(now);
    }

    /// The frame in `scratch` (`n` > 0 samples) for `turn_seq`.
    fn take_frame(&mut self, turn_seq: u16, n: usize, now: Mono) {
        let Some(t) = self.turn.as_mut() else {
            Stats::add(&self.stats.tts_samples_dropped, n as u64);
            return;
        };
        if t.turn_seq != turn_seq {
            Stats::add(&self.stats.tts_samples_dropped, n as u64);
            return;
        }
        match t.visible {
            Visible::Muted => {
                Stats::add(&self.stats.tts_samples_muted, n as u64);
                self.mark_muted();
            }
            Visible::Waiting { until } => {
                if now >= until || self.pending.len().saturating_add(n) > UNSEEN_MAX_SAMPLES {
                    Stats::add(&self.stats.tts_samples_muted, n as u64);
                    self.mute(now, true);
                } else {
                    self.push_pending();
                }
            }
            Visible::Seen => {
                if self.pending.is_empty() && self.alive_device(now) {
                    let frame = std::mem::take(&mut self.scratch);
                    self.write(&frame, now);
                    self.scratch = frame;
                } else if self.pending.len().saturating_add(n) > UNSEEN_MAX_SAMPLES {
                    // The device is not ready and 3 s already wait for it.
                    Stats::add(&self.stats.tts_samples_dropped, n as u64);
                } else {
                    self.push_pending();
                    self.pump(now);
                }
            }
        }
    }

    /// Barge-in / Cancel / the gateway's stop: silence at once, discard what waits.
    pub(crate) fn stop(&mut self, now: Mono) {
        if let Some(d) = self.device.as_mut() {
            d.stop();
        }
        wipe(&mut self.pending);
        self.busy_since = None;
        self.pending_frames.clear();
        self.speaking = false;
        self.drain_at = None;
        self.rearm(now);
    }

    /// The session ended: silence, and release the output while offline (energy).
    pub(crate) fn link_down(&mut self, now: Mono) {
        self.stop(now);
        self.discard_pending();
        self.turn = None;
        if let Some(j) = self.open_job.as_mut() {
            // Nobody waits for it now: aborted (the adapter abandons it; a result that
            // already arrived is released).
            j.wanted = false;
            j.job.abort();
        }
        if let Some(d) = self.device.take() {
            self.release(d, now);
        }
        self.rearm(now);
    }

    fn push_pending(&mut self) {
        self.pending.extend_from_slice(&self.scratch);
        self.pending_frames.push(self.scratch.len());
    }

    /// Drops what waits (the turn is gone or replaced). Unconfirmed audio counts as muted.
    fn discard_pending(&mut self) {
        // Nothing waits for the output now: a later wait gets its own busy grace (review N4).
        self.busy_since = None;
        let n = self.pending.len() as u64;
        if n > 0 {
            match self.turn.as_ref().map(|t| t.visible) {
                Some(Visible::Waiting { .. }) => {
                    Stats::add(&self.stats.tts_samples_muted, n);
                    self.mark_muted();
                }
                _ => Stats::add(&self.stats.tts_samples_dropped, n),
            }
        }
        wipe(&mut self.pending);
        self.pending_frames.clear();
    }

    /// The current turn will never sound: its waiting audio is discarded.
    /// `dropped_frame`: the frame that caused it was discarded too (already counted).
    fn mute(&mut self, now: Mono, dropped_frame: bool) {
        let had_audio = dropped_frame || !self.pending.is_empty();
        Stats::add(&self.stats.tts_samples_muted, self.pending.len() as u64);
        wipe(&mut self.pending);
        self.pending_frames.clear();
        if let Some(t) = self.turn.as_mut() {
            t.visible = Visible::Muted;
        }
        if had_audio {
            self.mark_muted();
        }
        self.rearm(now);
    }

    fn mark_muted(&mut self) {
        if let Some(t) = self.turn.as_mut()
            && t.marked.is_none()
        {
            t.marked = Some(TurnAudio::Muted);
            Stats::inc(&self.stats.tts_turns_muted);
        }
    }

    fn mark_played(&mut self) {
        if let Some(t) = self.turn.as_mut()
            && t.marked.is_none()
        {
            t.marked = Some(TurnAudio::Played);
        }
    }

    /// `true` if an open device is alive. A dead one (issue #25) is closed (a gate task) and the
    /// next open backs off.
    fn alive_device(&mut self, now: Mono) -> bool {
        match self.device.as_ref().map(|d| d.is_alive()) {
            Some(true) => true,
            Some(false) => {
                Stats::inc(&self.stats.playback_dead);
                self.speaking = false;
                self.drain_at = None;
                if let Some(d) = self.device.take() {
                    self.release(d, now);
                }
                self.failures = self.failures.saturating_add(1);
                // Like a failed open: what waited will not play in time. Kept, it would hold a
                // listen's stream back (`listen::AHEAD`) for good while the device stays dead.
                self.drop_confirmed();
                false
            }
            None => false,
        }
    }

    /// Writes one frame to the (alive) device; counts what it refused.
    fn write(&mut self, pcm: &[i16], now: Mono) {
        let Some(d) = self.device.as_mut() else {
            Stats::add(&self.stats.tts_samples_dropped, pcm.len() as u64);
            return;
        };
        let accepted = d.write(pcm).min(pcm.len());
        Stats::add(
            &self.stats.tts_samples_dropped,
            (pcm.len() - accepted) as u64,
        );
        if accepted > 0 {
            let queued = d.queued_samples();
            Stats::inc(&self.stats.tts_frames_played);
            self.failures = 0;
            self.retry_at = None;
            self.speaking = true;
            self.mark_played();
            self.drain_at = Some(now.saturating_add(samples_duration(queued).max(DRAIN_POLL_MIN)));
        }
    }

    /// Writes what waits, if the turn is confirmed and the device is alive; otherwise makes
    /// sure an open is on its way.
    fn pump(&mut self, now: Mono) {
        if !self.seen() || self.pending.is_empty() {
            return;
        }
        if !self.alive_device(now) {
            self.ensure_open(now);
            return;
        }
        let pending = std::mem::take(&mut self.pending);
        let frames = std::mem::take(&mut self.pending_frames);
        let mut start = 0;
        for len in &frames {
            let end = start + len;
            if let Some(s) = pending.get(start..end) {
                self.write(s, now);
            }
            start = end;
        }
        self.pending = pending;
        wipe(&mut self.pending);
        self.pending_frames = frames;
        self.pending_frames.clear();
    }

    /// Starts an open if none runs, no release runs and the backoff allows it.
    fn ensure_open(&mut self, now: Mono) {
        if self.device.is_some() || self.open_job.is_some() || !self.releasing.is_empty() {
            return;
        }
        if self.retry_at.is_some_and(|t| now < t) {
            return;
        }
        if self.failures > 0 && self.retry_at.is_none() {
            // A dead output was just released: back off before touching the device again.
            self.retry_at = Some(now.saturating_add(self.backoff()));
            return;
        }
        if !self.sink.capabilities().playback.is_available() {
            self.drop_confirmed();
            return;
        }
        // Called here (cheap): only the wait runs in the task.
        let open = self.sink.open(self.format);
        Stats::inc(&self.stats.playback_audio_jobs);
        let job = self.jobs.spawn(async move { Job::Opened(open.await) });
        self.retry_at = None;
        self.open_job = Some(OpenJob {
            job,
            since: now,
            wanted: true,
        });
    }

    fn backoff(&self) -> Duration {
        let factor = 1u32
            .checked_shl(self.failures.saturating_sub(1).min(16))
            .unwrap_or(u32::MAX);
        OPEN_BACKOFF_BASE
            .saturating_mul(factor)
            .min(OPEN_BACKOFF_CAP)
    }

    fn open_failed(&mut self, now: Mono) {
        self.busy_since = None;
        self.backoff_busy(now);
        // What waited for this device will not play in time.
        self.drop_confirmed();
    }

    /// A failed open that keeps what waits (the device was only busy).
    fn backoff_busy(&mut self, now: Mono) {
        Stats::inc(&self.stats.playback_open_failures);
        self.failures = self.failures.saturating_add(1);
        self.retry_at = Some(now.saturating_add(self.backoff()));
    }

    /// Confirmed audio that waited for the device is lost (failed or late open, no output).
    /// Review H4 of #32: if the turn has not played anything, the view says it stayed text
    /// only (`Muted`), not just the counter.
    fn drop_confirmed(&mut self) {
        let n = self.pending.len();
        if n == 0 {
            return;
        }
        Stats::add(&self.stats.tts_samples_dropped, n as u64);
        wipe(&mut self.pending);
        self.pending_frames.clear();
        if let Some(t) = self.turn.as_mut()
            && t.marked.is_none()
        {
            t.marked = Some(TurnAudio::Muted);
            Stats::inc(&self.stats.tts_turns_unplayed);
        }
    }

    /// Closes a device handle (a gate task, bounded by `capture::CLOSE_DEADLINE`). Never
    /// refused: a release must happen.
    fn release(&mut self, d: Box<dyn ActivePlayback>, now: Mono) {
        Stats::inc(&self.stats.playback_audio_jobs);
        let close = d.close();
        let job = self.jobs.spawn(async move {
            close.await;
            Job::Released
        });
        self.releasing.push(job, now);
    }

    /// Open, and no confirmed turn needs it: nothing playing, nothing confirmed waiting, and
    /// no open turn that may play (review H3 of #32: a turn still waiting for its confirmation,
    /// or muted, does not keep the output open).
    fn idle(&self) -> bool {
        self.device.is_some()
            && !self.speaking
            && !(self.seen() && !self.pending.is_empty())
            && self
                .turn
                .as_ref()
                .is_none_or(|t| t.over || t.visible != Visible::Seen)
    }

    fn rearm(&mut self, now: Mono) {
        if self.idle() {
            if self.idle_close_at.is_none() {
                self.idle_close_at = Some(now.saturating_add(IDLE_CLOSE));
            }
        } else {
            self.idle_close_at = None;
        }
    }

    /// Next instant the gate must act by itself.
    fn deadline(&self) -> Option<Mono> {
        let visible = self.turn.as_ref().and_then(|t| match t.visible {
            Visible::Waiting { until } => Some(until),
            _ => None,
        });
        let open = self
            .open_job
            .as_ref()
            .filter(|j| j.wanted)
            .map(|j| j.since.saturating_add(OPEN_DEADLINE));
        // Review H1 of #32: not while a release runs (an open cannot start then, and the end
        // of the release pumps anyway): a past `retry_at` would make `next` spin.
        let retry = self.retry_at.filter(|_| {
            self.seen()
                && !self.pending.is_empty()
                && self.device.is_none()
                && self.open_job.is_none()
                && self.releasing.is_empty()
        });
        [
            visible,
            open,
            retry,
            self.drain_at,
            self.idle_close_at,
            self.releasing.due(),
        ]
        .into_iter()
        .fold(None, earliest)
    }

    /// Waits for the next thing the gate must do by itself, and does it. Cancel-safe (a
    /// `select!` branch of the engine): `JoinSet::join_next_with_id` and a clock sleep.
    pub(crate) async fn next<C: Clock>(&mut self, clock: &C) {
        let deadline = self.deadline();
        let job = {
            let jobs = &mut self.jobs;
            tokio::select! {
                biased;
                Some(j) = jobs.join_next_with_id(), if !jobs.is_empty() => Some(j),
                () = sleep_until_opt(clock, deadline), if deadline.is_some() => None,
                else => std::future::pending().await,
            }
        };
        let now = clock.now();
        match job {
            Some(j) => self.on_job(j, now),
            None => self.on_deadline(now),
        }
        self.rearm(now);
    }

    fn on_deadline(&mut self, now: Mono) {
        // A close out of time: aborted, it comes back as a finished job.
        self.releasing.abort_due(now);
        if let Some(Visible::Waiting { until }) = self.turn.as_ref().map(|t| t.visible)
            && now >= until
        {
            self.mute(now, false);
        }
        if let Some(j) = self.open_job.as_mut()
            && j.wanted
            && now >= j.since.saturating_add(OPEN_DEADLINE)
        {
            // Aborted: the adapter abandons it; a result that already arrived is released.
            j.wanted = false;
            j.job.abort();
            self.open_failed(now);
        }
        if self.drain_at.is_some_and(|t| now >= t) {
            let queued = self.device.as_ref().map_or(0, |d| d.queued_samples());
            if queued > 0 && self.alive_device(now) {
                self.drain_at =
                    Some(now.saturating_add(samples_duration(queued).max(DRAIN_POLL_MIN)));
            } else {
                self.speaking = false;
                self.drain_at = None;
            }
        }
        if self.idle_close_at.is_some_and(|t| now >= t) {
            self.idle_close_at = None;
            if self.idle()
                && let Some(d) = self.device.take()
            {
                Stats::inc(&self.stats.playback_idle_closes);
                self.release(d, now);
            }
        }
        if self.retry_at.is_some_and(|t| now >= t) {
            self.pump(now);
        }
    }

    fn on_job(&mut self, j: Result<(tokio::task::Id, Job), tokio::task::JoinError>, now: Mono) {
        let id = match &j {
            Ok((id, _)) => *id,
            Err(e) => e.id(),
        };
        let is_open = self.open_job.as_ref().is_some_and(|o| o.job.id() == id);
        if !is_open {
            // A close finished (or panicked, or was aborted past its deadline: the handle is
            // gone either way).
            self.releasing.finished(id);
            self.pump(now);
            return;
        }
        let wanted = self.open_job.take().is_some_and(|o| o.wanted);
        let result = match j {
            // The output is still stopping (e.g. an open abandoned a moment ago): transient.
            // Back off, but keep what waits for it (review M2 of #31); bounded by the turn's
            // own limits.
            Ok((_, Job::Opened(Err(AudioError::DeviceBusy))))
                if wanted
                    && now.saturating_since(*self.busy_since.get_or_insert(now))
                        < OPEN_DEADLINE =>
            {
                self.backoff_busy(now);
                return;
            }
            Ok((_, Job::Opened(r))) => r.ok(),
            // A panicking adapter during an open: a failed open.
            Ok((_, Job::Released)) | Err(_) => None,
        };
        match (wanted, result) {
            (false, Some(d)) => self.release(d, now),
            (false, None) => {}
            (true, None) => self.open_failed(now),
            (true, Some(d)) if d.format() != self.format => {
                // v1 TTS is PCM16 24 kHz mono only; the adapter must convert.
                self.release(d, now);
                self.open_failed(now);
            }
            (true, Some(d)) => {
                self.busy_since = None;
                Stats::inc(&self.stats.playback_opens);
                self.device = Some(d);
                self.pump(now);
            }
        }
    }

    /// Agent stop: silence, release the output and wait (bounded) for the device jobs, then
    /// abort what still runs (a dropped open or handle never blocks and never leaves the
    /// output open: port contract, issue #31).
    pub(crate) async fn shutdown<C: Clock>(&mut self, clock: &C) {
        self.link_down(clock.now());
        let jobs = &mut self.jobs;
        let drained = crate::time::deadline(clock, RELEASE_WAIT_ON_STOP, async {
            while let Some(j) = jobs.join_next().await {
                // A late open still closes its device.
                if let Ok(Job::Opened(Ok(d))) = j {
                    let close = d.close();
                    jobs.spawn(async move {
                        close.await;
                        Job::Released
                    });
                }
            }
        })
        .await;
        if drained.is_none() {
            self.jobs.abort_all();
        }
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used, clippy::disallowed_methods)]
    use super::*;
    use crate::capture::CLOSE_DEADLINE;
    use fogar_ports::{
        Support,
        audio::{AudioFuture, AudioSinkCaps},
    };
    use fogar_testkit::{FakeSpeaker, TestClock};

    fn frame(seq: u16, n: usize) -> Vec<u8> {
        let mut b = Vec::new();
        fogar_proto::audio::encode_tts_frame(seq, &vec![3i16; n], &mut b);
        b
    }

    /// A gate following turn `t-1`, already confirmed visible, with one 480-sample frame waiting.
    fn confirmed_frame(spk: FakeSpeaker, clock: &TestClock) -> (PlaybackGate, Arc<Stats>) {
        let stats = Arc::new(Stats::default());
        let mut g = PlaybackGate::new(Arc::new(spk), stats.clone());
        g.follow(Some(("t-1", 1)), clock.now());
        g.visible("t-1", clock.now());
        let buf = frame(1, 480);
        g.on_frame(&fogar_proto::parse_tts_frame(&buf).unwrap(), clock.now());
        (g, stats)
    }

    /// Issue #31: the output's open and close are awaited as gate tasks, in paused time; the
    /// confirmed frame waits for the open and then plays.
    #[tokio::test(start_paused = true)]
    async fn open_and_close_are_awaited_as_gate_tasks() {
        let spk = FakeSpeaker::healthy()
            .with_open_delay(Duration::from_secs(1))
            .with_close_delay(Duration::from_millis(200));
        let clock = TestClock::new();
        let t0 = clock.now();
        let (mut g, stats) = confirmed_frame(spk.clone(), &clock);
        tokio::task::yield_now().await;
        let snap = spk.snapshot();
        assert_eq!((snap.open_calls, snap.opens, snap.played), (1, 0, 0));
        g.next(&clock).await;
        assert_eq!(clock.now().saturating_since(t0), Duration::from_secs(1));
        assert_eq!(spk.snapshot().played, 480, "the waiting frame played");
        g.link_down(clock.now());
        g.next(&clock).await;
        let snap = spk.snapshot();
        assert_eq!((snap.closes, snap.open_now), (1, 0));
        let s = stats.snapshot();
        assert_eq!((s.playback_audio_jobs, s.playback_opens), (2, 1));
    }

    /// An open that outlives `OPEN_DEADLINE` fails, backs off and is aborted: the output is
    /// never opened (issue #31; before, its late handle had to be released).
    #[tokio::test(start_paused = true)]
    async fn a_late_open_fails_and_is_aborted() {
        let spk = FakeSpeaker::healthy().with_open_delay(OPEN_DEADLINE + Duration::from_secs(10));
        let clock = TestClock::new();
        let (mut g, stats) = confirmed_frame(spk.clone(), &clock);
        g.next(&clock).await;
        let s = stats.snapshot();
        assert_eq!((s.playback_open_failures, s.tts_samples_dropped), (1, 480));
        // The aborted open comes back; nothing else is due.
        tokio::time::timeout(Duration::from_secs(1), g.next(&clock))
            .await
            .expect("the aborted open came back");
        let snap = spk.snapshot();
        assert_eq!((snap.open_calls, snap.opens, snap.open_now), (1, 0, 0));
        assert_eq!(stats.snapshot().playback_opens, 0, "never used");
    }

    /// Review M2 of #31: an output still stopping (`DeviceBusy`) backs off but keeps the
    /// confirmed audio waiting, which plays once the device opens.
    #[tokio::test(start_paused = true)]
    async fn a_busy_output_keeps_the_waiting_audio() {
        let spk = FakeSpeaker::healthy();
        spk.set_busy(true);
        let clock = TestClock::new();
        let (mut g, stats) = confirmed_frame(spk.clone(), &clock);
        g.next(&clock).await;
        let s = stats.snapshot();
        assert_eq!((s.playback_open_failures, s.tts_samples_dropped), (1, 0));
        spk.set_busy(false);
        while spk.snapshot().played == 0 {
            g.next(&clock).await;
        }
        assert_eq!(spk.snapshot().played, 480, "the waiting frame played");
    }

    /// Review N1 of #31: a `DeviceBusy` that never clears keeps the waiting audio only for
    /// `OPEN_DEADLINE`; then it is dropped like after a failed open (a listen can end).
    #[tokio::test(start_paused = true)]
    async fn a_busy_output_that_never_clears_drops_the_waiting_audio() {
        let spk = FakeSpeaker::healthy();
        spk.set_busy(true);
        let clock = TestClock::new();
        let t0 = clock.now();
        let (mut g, stats) = confirmed_frame(spk.clone(), &clock);
        while stats.snapshot().tts_samples_dropped == 0 {
            g.next(&clock).await;
        }
        assert!(clock.now().saturating_since(t0) >= OPEN_DEADLINE);
        assert!(clock.now().saturating_since(t0) < OPEN_DEADLINE * 3);
        assert!(!g.playing(), "nothing waits any more");
        assert_eq!(spk.snapshot().opens, 0);
    }

    /// A speaker whose playbacks have the wrong format and whose close never resolves by
    /// itself (a stuck CoreAudio teardown).
    #[derive(Debug)]
    struct StuckCloseSpeaker;

    #[derive(Debug)]
    struct WrongFormat;

    impl ActivePlayback for WrongFormat {
        fn format(&self) -> AudioFormat {
            AudioFormat::mono(48_000)
        }
        fn close(self: Box<Self>) -> AudioFuture<()> {
            Box::pin(std::future::pending())
        }
        fn write(&mut self, pcm: &[i16]) -> usize {
            pcm.len()
        }
        fn stop(&mut self) {}
        fn queued_samples(&self) -> usize {
            0
        }
    }

    impl AudioSink for StuckCloseSpeaker {
        fn capabilities(&self) -> AudioSinkCaps {
            let mut c = AudioSinkCaps::NONE;
            c.playback = Support::Native;
            c
        }
        fn open(
            &self,
            _format: AudioFormat,
        ) -> AudioFuture<Result<Box<dyn ActivePlayback>, AudioError>> {
            let pb: Box<dyn ActivePlayback> = Box::new(WrongFormat);
            Box::pin(std::future::ready(Ok(pb)))
        }
    }

    /// Review H1 of #32: confirmed audio waiting while a stuck close runs must not make `next`
    /// spin once the backoff has passed; issue #31: past `CLOSE_DEADLINE` the close is aborted
    /// and the gate tries the device again.
    #[tokio::test(start_paused = true)]
    async fn a_stuck_close_with_audio_waiting_does_not_spin_and_is_aborted() {
        let stats = Arc::new(Stats::default());
        let mut g = PlaybackGate::new(Arc::new(StuckCloseSpeaker), stats.clone());
        let clock = TestClock::new();
        g.follow(Some(("t-1", 1)), clock.now());
        g.visible("t-1", clock.now());
        let buf = frame(1, 480);
        let f = fogar_proto::parse_tts_frame(&buf).unwrap();
        g.on_frame(&f, clock.now());
        // The open comes back with the wrong format: closed (stuck), backoff 0.5 s.
        g.next(&clock).await;
        let t0 = clock.now();
        assert_eq!(stats.snapshot().playback_open_failures, 1);
        // More confirmed audio arrives while the close is stuck.
        g.on_frame(&f, clock.now());
        let mut turns = 0u32;
        let _ = tokio::time::timeout(CLOSE_DEADLINE - Duration::from_millis(1), async {
            loop {
                g.next(&clock).await;
                turns += 1;
            }
        })
        .await;
        assert_eq!(turns, 0, "next() woke {turns} times during the stuck close");
        assert_eq!(stats.snapshot().playback_audio_jobs, 2, "no reopen yet");
        // Past the deadline: aborted, then the device is tried again (and fails again).
        while stats.snapshot().playback_audio_jobs < 3 {
            g.next(&clock).await;
        }
        assert!(clock.now().saturating_since(t0) >= CLOSE_DEADLINE);
    }

    /// Review H2 of #32: empty frames cost nothing (no boundary entries, no mute).
    #[test]
    fn empty_frames_are_ignored() {
        let mut g = PlaybackGate::new(
            Arc::new(fogar_testkit::FakeSpeaker::healthy()),
            Arc::new(Stats::default()),
        );
        let now = Mono(Duration::ZERO);
        g.follow(Some(("t-1", 1)), now);
        let empty = [fogar_proto::audio::TTS_MAGIC, 0, 1];
        let odd = [fogar_proto::audio::TTS_MAGIC, 0, 1, 7];
        for _ in 0..100_000 {
            g.on_frame(&fogar_proto::parse_tts_frame(&empty).unwrap(), now);
            g.on_frame(&fogar_proto::parse_tts_frame(&odd).unwrap(), now);
        }
        assert!(g.pending_frames.is_empty() && g.pending.is_empty());
        assert_eq!(
            g.awaiting_visible(),
            Some("t-1"),
            "still waiting, not muted"
        );
    }
}
