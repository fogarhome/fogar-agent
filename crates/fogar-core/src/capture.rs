//! The single consent point of capture (spec S2, «Requisito duro: punto único de consentimiento
//! de captura»; sec#8 of the slice-0 review).
//!
//! **Structure, not discipline.**
//! - [`CaptureGate`] is the only owner of the microphone port: `AgentPorts` hands it the
//!   `AudioSource` and the engine keeps only the gate (archtest R11: no other file names the
//!   port; R13: no other file asks for the OS permission).
//! - Opening a take needs a [`Start`]. The only one in S2 is [`Start::UserAct`], whose
//!   [`UserAct`] only `ipc.rs` can build, from a `CaptureStart` of a same-signer connection
//!   subscribed to the conversation. No gateway message, reconnect, boot or timer has a way to
//!   make one.
//! - A take opens only when ALL hold at that moment ([`decide`]): a valid `Start`; capture
//!   supported and not backing off a failed open; permission `Granted` (`mic_permission()`,
//!   which never prompts; `Unknown` only on a platform without a permission model); link ready;
//!   transcriber alive; no other take and no device open/release in flight. Otherwise a
//!   [`CaptureRefusal`] says why.
//! - A take always closes on: the person's `CaptureEnd`; its connection closing or leaving the
//!   conversation (owner channel dropped => `Discard`); the silence cut and the safety cut
//!   (`Review`, never sent: «un corte automático nunca envía»); the device stream ending
//!   (`Review`); the link going down; the agent stopping. Closing = releasing the
//!   `ActiveCapture`.
//!
//! **Async device calls (issues #24, #31).** `AudioSource::open` and `ActiveCapture::close` are
//! futures that wait inside the adapter and never block the runtime (port contract). The gate
//! runs each as a task of its own `JoinSet`, at most [`queues::CAPTURE_JOBS`] opens at a time; the
//! engine task, the WebSocket, the heartbeat and the signals keep running meanwhile. An open is
//! bounded by [`OPEN_DEADLINE`] and a close by [`CLOSE_DEADLINE`] on the core side too: past it
//! the task is aborted, which drops the future (an abandoned open never leaves the device on, a
//! dropped handle stops without blocking). A late open result is released, never used. Failed
//! opens back off (`OPEN_BACKOFF_BASE` doubling up to `OPEN_BACKOFF_CAP`) before the device is
//! touched again.
//!
//! **Logging without content.** The core has no logger: every open, refusal (by reason) and cut
//! is counted in `Stats`; nothing about the audio or the transcript is kept here.

use crate::{config::Config, ipc::UserAct, queues, stats::Stats, time::sleep_until_opt, vad::rms};
use fogar_ports::{
    Support,
    audio::{
        ActiveCapture, AudioChunk, AudioError, AudioFormat, AudioSource, CLOSE_MAX, MicPermission,
        OPEN_MAX, OpenedCapture,
    },
    clock::{Clock, Mono},
    events::EventStream,
    ipc::{
        CAPTURE_LEVEL_HZ, CaptureGesture, CaptureMode, CaptureRefusal, CaptureThen, Dictation,
        Notice, ServiceState,
    },
};
use std::{convert::Infallible, sync::Arc, time::Duration};
use tokio::{
    sync::{oneshot, watch},
    task::{AbortHandle, JoinSet},
};

/// Core-side bound on one open (the adapter's own bound plus slack): past it the take is
/// refused and the open is aborted (its late result, if any, is released).
pub(crate) const OPEN_DEADLINE: Duration = OPEN_MAX.saturating_add(Duration::from_millis(500));
/// Core-side bound on one close (the adapter's own bound plus slack): past it the close is
/// aborted, which drops the handle (the device stops on its own, without blocking).
pub(crate) const CLOSE_DEADLINE: Duration = CLOSE_MAX.saturating_add(Duration::from_millis(500));
/// How long shutdown waits for the device closes before it aborts what is left (dropping a
/// handle or an open never blocks and never leaves the device on).
pub(crate) const RELEASE_WAIT_ON_STOP: Duration = Duration::from_millis(500);
const OPEN_BACKOFF_BASE: Duration = Duration::from_millis(500);
const OPEN_BACKOFF_CAP: Duration = Duration::from_secs(8);
/// Concurrent `RequestMicPermission` waiters on one pending prompt (one per IPC connection).
const PERMISSION_WAITERS: usize = queues::IPC_MAX_CONNS;
/// A chunk at or above this RMS (-40 dBFS) is voice, for an `Auto` take's silence.
// shortcut: a fixed level, GUESSED; calibrate it with the M2's microphone (a noisy room above it
// never ends by itself and falls back to the silence cut, which looks at the partials).
const VOICE_RMS: f32 = 0.01;
/// This much voice in a row means the person speaks (a key's click or a pop is shorter): only
/// then may silence end an `Auto` take. GUESSED, like the level.
const SPOKE_AFTER: Duration = Duration::from_millis(100);
/// The least time between two `CaptureLevel` of a take.
const LEVEL_EVERY: Duration = Duration::from_nanos(1_000_000_000 / CAPTURE_LEVEL_HZ as u64 + 1);

/// What may open a take. S2 has exactly one: the person's explicit act (S5 adds the wake word,
/// with its own condition).
#[derive(Debug)]
pub(crate) enum Start {
    UserAct(UserAct),
}

impl Start {
    fn gesture(&self) -> CaptureGesture {
        match self {
            Start::UserAct(a) => a.gesture(),
        }
    }
    fn mode(&self) -> CaptureMode {
        match self {
            Start::UserAct(a) => a.mode(),
        }
    }
    fn then(&self) -> CaptureThen {
        match self {
            Start::UserAct(a) => a.then(),
        }
    }
}

/// How a system take ended, for its owner: its one `Dictated`, or `None` (the words were sent to
/// Fogar instead). Dropped without a value = the take failed: the IPC delivers an empty one, so
/// no path of the engine can leave the owner without its answer.
pub(crate) type Dictated = oneshot::Sender<Option<Dictation>>;

/// What only the take's owner hears (S10): made by its IPC connection, one per take, so nothing
/// of a take can reach another connection or a later take.
#[derive(Debug)]
pub(crate) struct Outlet {
    pub(crate) level: watch::Sender<u8>,
    /// Held until the take's words are where they go; a value only for a system take (`then:
    /// Deliver`).
    pub(crate) dictated: Dictated,
}

/// What the gate needs from outside, read when the request arrives.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Readiness {
    /// A gateway session is `ready`.
    pub(crate) link_ready: bool,
    /// The transcriber as last heard (`ready.live_capabilities` + `status`).
    pub(crate) transcriber: ServiceState,
}

/// Everything [`decide`] looks at. A plain value so the whole table is unit-tested.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Conditions {
    pub(crate) capture: Support,
    pub(crate) permission_query: Support,
    pub(crate) permission: MicPermission,
    /// A failed open is still backing off.
    pub(crate) backing_off: bool,
    pub(crate) ready: Readiness,
    /// A take is open or opening, or a device job is in flight.
    pub(crate) busy: bool,
}

/// The consent decision. Holding a `Start` is condition 1 (the type makes it impossible to ask
/// without one); the rest is checked here, in the order the person can act on.
pub(crate) fn decide(_start: &Start, c: Conditions) -> Result<(), CaptureRefusal> {
    if !c.capture.is_available() || c.backing_off {
        return Err(CaptureRefusal::NoMicrophone);
    }
    permission_allows(c.permission_query, c.permission)?;
    if !c.ready.link_ready {
        return Err(CaptureRefusal::NotReady);
    }
    if !matches!(
        c.ready.transcriber,
        ServiceState::Up | ServiceState::Degraded
    ) {
        return Err(CaptureRefusal::NoTranscriber);
    }
    if c.busy {
        return Err(CaptureRefusal::Busy);
    }
    Ok(())
}

/// Only `Granted`, or `Unknown` on a platform without a permission model, may touch the device.
fn permission_allows(query: Support, p: MicPermission) -> Result<(), CaptureRefusal> {
    match p {
        MicPermission::Granted => Ok(()),
        // No permission model at all (Linux): opening cannot make an OS prompt appear.
        MicPermission::Unknown if !query.is_available() => Ok(()),
        // Unknown on a platform that has a model fails closed, like NotDetermined.
        MicPermission::NotDetermined | MicPermission::Unknown => {
            Err(CaptureRefusal::PermissionNotDetermined)
        }
        _ => Err(CaptureRefusal::PermissionDenied),
    }
}

/// The device closes in flight of one audio gate, each with its core-side deadline
/// ([`CLOSE_DEADLINE`]). Shared by the capture and the playback gate.
#[derive(Debug, Default)]
/// Each entry: the close task, when it started, and whether it was already aborted (then it
/// only waits to be reaped and no longer has a deadline: `next` must not wake for it again).
pub(crate) struct Releases(Vec<(AbortHandle, Mono, bool)>);

impl Releases {
    pub(crate) fn push(&mut self, job: AbortHandle, now: Mono) {
        self.0.push((job, now, false));
    }
    /// A job finished: `true` if it was one of the closes (now forgotten).
    pub(crate) fn finished(&mut self, id: tokio::task::Id) -> bool {
        let Some(i) = self.0.iter().position(|(j, ..)| j.id() == id) else {
            return false;
        };
        self.0.swap_remove(i);
        true
    }
    pub(crate) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
    /// When the oldest close runs out of time.
    pub(crate) fn due(&self) -> Option<Mono> {
        self.0
            .iter()
            .filter(|(.., aborted)| !aborted)
            .map(|(_, since, _)| since.saturating_add(CLOSE_DEADLINE))
            .min()
    }
    /// Aborts every close past its deadline; each comes back from the `JoinSet` as cancelled
    /// (and is then [`Releases::finished`]).
    pub(crate) fn abort_due(&mut self, now: Mono) {
        for (job, since, aborted) in &mut self.0 {
            if !*aborted && now >= since.saturating_add(CLOSE_DEADLINE) {
                job.abort();
                *aborted = true;
            }
        }
    }
}

/// Why a take is being closed by something other than the person.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Cut {
    /// The connection that opened it closed or left the conversation.
    OwnerGone,
    /// The adapter ended the chunk stream (device lost, fatal error).
    DeviceEnded,
    /// Nothing new heard for `capture_silence_cut`.
    Silence,
    /// `capture_safety_cut` reached.
    Safety,
    /// The dictation could not keep up with the audio.
    Backlog,
    /// `CaptureMode::Auto` heard its silence ([`CaptureGate::on_chunk`]): the person's own end,
    /// not a cut with a notice.
    Auto,
}

impl Cut {
    /// What happens to the transcript of a take started with `asked`: an automatic cut never
    /// sends.
    pub(crate) fn then(self, asked: CaptureThen) -> CaptureThen {
        match self {
            Cut::OwnerGone => CaptureThen::Discard,
            Cut::Auto => asked,
            Cut::DeviceEnded | Cut::Silence | Cut::Safety | Cut::Backlog => {
                if asked == CaptureThen::Send {
                    CaptureThen::Review
                } else {
                    asked
                }
            }
        }
    }
    pub(crate) fn notice(self) -> Option<Notice> {
        match self {
            Cut::Silence => Some(Notice::SilenceCut),
            Cut::Safety => Some(Notice::SafetyCut),
            Cut::OwnerGone | Cut::DeviceEnded | Cut::Backlog | Cut::Auto => None,
        }
    }
}

pub(crate) type Reply = oneshot::Sender<Result<(), CaptureRefusal>>;
/// Receiving half of the take's owner channel (the IPC connection keeps the sender).
/// Never carries a value (review B1): only its closing matters.
pub(crate) type Owner = oneshot::Receiver<Infallible>;

/// What the engine must act on after [`CaptureGate::next`].
#[derive(Debug)]
pub(crate) enum GateEvent {
    /// The device is open and the take is now open: the engine starts the utterance, publishes
    /// the recording view and only THEN answers `reply` (issue #26).
    Opened {
        reply: Reply,
        then: CaptureThen,
        dictated: Dictated,
    },
    /// The open failed or timed out: answer the request.
    Refused { reply: Reply, why: CaptureRefusal },
    /// A capture chunk of the open take: streamed to its dictation.
    Chunk(AudioChunk),
    /// The take must close (the engine calls [`CaptureGate::close`]).
    Cut(Cut),
    /// The answer to an explicit permission request, for every waiter.
    Permission(MicPermission, Vec<oneshot::Sender<MicPermission>>),
    /// Internal bookkeeping only (a device job finished).
    Nothing,
}

/// A take the gate closed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Closed {
    pub(crate) duration: Duration,
    pub(crate) gesture: CaptureGesture,
}

/// Result of a device job.
enum Job {
    Opened(Result<OpenedCapture, AudioError>),
    Released,
}

/// The voice level of one take, latest only (a watch), at most [`CAPTURE_LEVEL_HZ`] a second.
/// Dropped with the open take, before anything else is said of its end.
struct Meter {
    tx: watch::Sender<u8>,
    /// The loudest chunk since the last one sent.
    peak: f32,
    sent_at: Option<Mono>,
}

impl Meter {
    fn heard(&mut self, rms: f32, now: Mono) {
        self.peak = self.peak.max(rms);
        if self
            .sent_at
            .is_some_and(|t| now < t.saturating_add(LEVEL_EVERY))
        {
            return;
        }
        self.sent_at = Some(now);
        let level = level(self.peak);
        self.peak = 0.0;
        self.tx.send_if_modified(|l| {
            let changed = *l != level;
            *l = level;
            changed
        });
    }
}

/// RMS to 0-255 over the 60 dB below full scale: speech moves in the middle of the range.
fn level(rms: f32) -> u8 {
    // The cast saturates (and `log10(0)` is -inf: 0).
    ((rms.log10() * 20.0 + 60.0) / 60.0 * 255.0) as u8
}

struct OpenTake {
    capture: Box<dyn ActiveCapture>,
    stream: EventStream<AudioChunk>,
    owner: Owner,
    gesture: CaptureGesture,
    /// The chat's take (it started with `Review`): the silence cut always applies.
    chat: bool,
    started: Mono,
    /// Last time something new was heard (open time until the first partial).
    heard_at: Mono,
    /// Last non-empty partial (only to tell a new one from a repeat).
    last_partial: String,
    mode: CaptureMode,
    /// The person said something ([`SPOKE_AFTER`] of voice, or a partial).
    spoke: bool,
    /// Voice heard in a row.
    voice: Duration,
    /// Audio without voice since the last voice or new partial. Measured in audio, not in time:
    /// a microphone that stalls or an engine that lags is not the person's silence.
    quiet: Duration,
    meter: Meter,
}

enum Take {
    Idle,
    Opening {
        owner: Owner,
        reply: Reply,
        start: Start,
        outlet: Outlet,
        since: Mono,
        /// `None` while a previous take's release still runs: the open starts when it ends
        /// (the device is never opened while it is still closing). The handle aborts the open
        /// when nobody waits for it any more (review B3; the adapter abandons it, issue #31).
        job: Option<AbortHandle>,
    },
    Open(Box<OpenTake>),
}

struct PermissionAsk {
    answer: EventStream<MicPermission>,
    waiters: Vec<oneshot::Sender<MicPermission>>,
}

/// What woke [`CaptureGate::next`]; handled after the `select!` releases its borrows.
enum Woke {
    Job(Result<(tokio::task::Id, Job), tokio::task::JoinError>),
    Chunk(Option<AudioChunk>),
    OwnerGone,
    Deadline,
    Permission(Option<MicPermission>),
}

/// The single owner of the microphone. Lives inside the engine task (no locks).
pub(crate) struct CaptureGate {
    mic: Arc<dyn AudioSource>,
    stats: Arc<Stats>,
    silence_cut: Duration,
    safety_cut: Duration,
    format: AudioFormat,
    /// Device open/close tasks (`queues::CAPTURE_JOBS`).
    jobs: JoinSet<Job>,
    /// Ids of the open jobs in flight (the current one, or a late one past its deadline).
    opens: Vec<tokio::task::Id>,
    /// Close jobs in flight.
    releasing: Releases,
    take: Take,
    open_failures: u32,
    retry_at: Option<Mono>,
    permission: Option<PermissionAsk>,
}

impl std::fmt::Debug for CaptureGate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let take = match &self.take {
            Take::Idle => "idle",
            Take::Opening { .. } => "opening",
            Take::Open(_) => "open",
        };
        f.debug_struct("CaptureGate")
            .field("take", &take)
            .field("jobs", &self.jobs.len())
            .field("open_failures", &self.open_failures)
            .finish_non_exhaustive()
    }
}

impl CaptureGate {
    /// Takes the microphone port from the composition root. Touches nothing: no open, no prompt.
    pub(crate) fn new(mic: Arc<dyn AudioSource>, cfg: &Config, stats: Arc<Stats>) -> Self {
        Self {
            mic,
            stats,
            silence_cut: cfg.capture_silence_cut,
            safety_cut: cfg.capture_safety_cut,
            format: AudioFormat::mono(cfg.upload_rate_hz),
            jobs: JoinSet::new(),
            opens: Vec::new(),
            releasing: Releases::default(),
            take: Take::Idle,
            open_failures: 0,
            retry_at: None,
            permission: None,
        }
    }

    /// The permission STATUS (never prompts), for the view.
    pub(crate) fn permission(&self) -> MicPermission {
        self.mic.mic_permission()
    }

    pub(crate) fn is_open(&self) -> bool {
        matches!(self.take, Take::Open(_))
    }

    /// A take is open or about to be (the person pressed and the device is opening).
    pub(crate) fn is_active(&self) -> bool {
        !matches!(self.take, Take::Idle)
    }

    fn busy(&self) -> bool {
        !matches!(self.take, Take::Idle) || self.opens.len() >= queues::CAPTURE_JOBS
    }

    /// The consent point. Decides, and on success starts the device open (a gate task); the
    /// answer comes later as [`GateEvent::Opened`] / [`GateEvent::Refused`]. On refusal `reply`
    /// is answered at once and nothing touches the device.
    pub(crate) fn start(
        &mut self,
        start: Start,
        ready: Readiness,
        owner: Owner,
        outlet: Outlet,
        reply: Reply,
        now: Mono,
    ) {
        let caps = self.mic.capabilities();
        let conditions = Conditions {
            capture: caps.capture,
            permission_query: caps.permission_query,
            permission: self.mic.mic_permission(),
            backing_off: self.retry_at.is_some_and(|t| now < t),
            ready,
            busy: self.busy(),
        };
        if let Err(why) = decide(&start, conditions) {
            self.count_refusal(why);
            let _ = reply.send(Err(why));
            return;
        }
        // Right after a take ended its release may still run: open once it is done.
        let job = self.releasing.is_empty().then(|| self.spawn_open());
        self.take = Take::Opening {
            owner,
            reply,
            start,
            outlet,
            since: now,
            job,
        };
    }

    fn spawn_open(&mut self) -> AbortHandle {
        // Called here (cheap; the permission is read now): only the wait runs in the task.
        let open = self.mic.open(queues::MIC_CHUNKS);
        Stats::inc(&self.stats.capture_audio_jobs);
        let handle = self.jobs.spawn(async move { Job::Opened(open.await) });
        self.opens.push(handle.id());
        handle
    }

    fn count_refusal(&self, why: CaptureRefusal) {
        let s = &self.stats;
        Stats::inc(match why {
            CaptureRefusal::NotSubscribed => &s.captures_refused_unsubscribed,
            CaptureRefusal::PermissionNotDetermined | CaptureRefusal::PermissionDenied => {
                &s.captures_refused_permission
            }
            CaptureRefusal::NotReady | CaptureRefusal::NoTranscriber => {
                &s.captures_refused_not_ready
            }
            CaptureRefusal::Busy => &s.captures_refused_busy,
            _ => &s.captures_refused_unavailable,
        });
    }

    /// The person asked to allow the microphone (IPC `RequestMicPermission`, same-signer peers
    /// only). The ONLY call of the port's prompt in the agent (archtest R13). Never blocks: the
    /// answer arrives as [`GateEvent::Permission`].
    pub(crate) fn ask_permission(&mut self, reply: oneshot::Sender<MicPermission>) {
        if let Some(ask) = &mut self.permission {
            ask.waiters.retain(|w| !w.is_closed());
            if ask.waiters.len() < PERMISSION_WAITERS {
                ask.waiters.push(reply);
            } else {
                let _ = reply.send(self.mic.mic_permission());
            }
            return;
        }
        Stats::inc(&self.stats.mic_permission_requests);
        match self.mic.request_mic_permission() {
            Ok(answer) => {
                self.permission = Some(PermissionAsk {
                    answer,
                    waiters: vec![reply],
                })
            }
            Err(_) => {
                let _ = reply.send(self.mic.mic_permission());
            }
        }
    }

    /// A `transcription_partial` during the take. Only a non-empty partial that differs from the
    /// previous one counts as "heard something new" (GUESSED: whether the `fogar` transcriber
    /// repeats or empties partials in silence is not measured yet; repeats must not keep a
    /// forgotten take alive).
    pub(crate) fn on_partial(&mut self, text: &str, now: Mono) {
        if let Take::Open(t) = &mut self.take {
            let text = text.trim();
            if !text.is_empty() && text != t.last_partial {
                t.last_partial.clear();
                t.last_partial.push_str(text);
                t.heard_at = now;
                t.spoke = true;
                t.quiet = Duration::ZERO;
            }
        }
    }

    /// A chunk of the open take: its level for the owner. `true`: an `Auto` take heard its
    /// silence and must end.
    pub(crate) fn on_chunk(&mut self, samples: &[f32], now: Mono) -> bool {
        let Take::Open(t) = &mut self.take else {
            return false;
        };
        let rms = rms(samples);
        t.meter.heard(rms, now);
        let length = Duration::from_secs(samples.len() as u64) / self.format.sample_rate_hz.max(1);
        if rms >= VOICE_RMS {
            t.quiet = Duration::ZERO;
            t.voice = t.voice.saturating_add(length);
            t.spoke |= t.voice >= SPOKE_AFTER;
        } else {
            t.quiet = t.quiet.saturating_add(length);
            t.voice = Duration::ZERO;
        }
        match t.mode {
            CaptureMode::Auto { silence_ms } => {
                t.spoke && t.quiet >= Duration::from_millis(silence_ms.into())
            }
            _ => false,
        }
    }

    /// Only changes how an open take ends: never opens one (`false`). The silence cut of the new
    /// mode counts from now: the pause before it was allowed.
    pub(crate) fn set_mode(&mut self, mode: CaptureMode, now: Mono) -> bool {
        match &mut self.take {
            Take::Open(t) => {
                t.mode = mode;
                if !t.chat {
                    t.heard_at = now;
                }
                true
            }
            _ => false,
        }
    }

    /// Closes whatever take there is. An open take's device is closed (a gate task) and its
    /// duration returned. A take still opening is abandoned (`opening` answers its request; the
    /// open's late result is released).
    pub(crate) fn close(&mut self, now: Mono, opening: CaptureRefusal) -> Option<Closed> {
        match std::mem::replace(&mut self.take, Take::Idle) {
            Take::Idle => None,
            Take::Opening { reply, job, .. } => {
                // Abandoned before the device opened (review B2): counted, no backoff (a
                // failure of the device is not what happened); the open is aborted (a result
                // that already arrived is released when it comes back).
                if let Some(job) = job {
                    job.abort();
                }
                Stats::inc(&self.stats.captures_discarded);
                let _ = reply.send(Err(opening));
                None
            }
            Take::Open(t) => {
                let OpenTake {
                    capture,
                    stream,
                    gesture,
                    started,
                    ..
                } = *t;
                self.release(capture, stream, now);
                Some(Closed {
                    duration: now.saturating_since(started),
                    gesture,
                })
            }
        }
    }

    /// Closes a device handle (a gate task, bounded by [`CLOSE_DEADLINE`]). Never refused: a
    /// release must happen.
    fn release(
        &mut self,
        capture: Box<dyn ActiveCapture>,
        stream: EventStream<AudioChunk>,
        now: Mono,
    ) {
        drop(stream);
        Stats::inc(&self.stats.capture_audio_jobs);
        let close = capture.close();
        let job = self.jobs.spawn(async move {
            close.await;
            Job::Released
        });
        self.releasing.push(job, now);
    }

    /// Next instant the take must act by itself (open deadline, silence and safety cuts). One
    /// timer per take, derived from its state (the close deadlines are `Releases::due`).
    fn deadline(&self) -> Option<(Mono, Cut)> {
        match &self.take {
            Take::Idle => None,
            Take::Opening { since, .. } => Some((since.saturating_add(OPEN_DEADLINE), Cut::Safety)),
            Take::Open(t) => {
                let silence = t.heard_at.saturating_add(self.silence_cut);
                let safety = t.started.saturating_add(self.safety_cut);
                // Dictating with a held key or hands free, only the person ends it: a pause to
                // think is not an end (Sito, 2026-12-22). The safety cut stays.
                let pauses = !t.chat && !matches!(t.mode, CaptureMode::Auto { .. });
                Some(if pauses || safety <= silence {
                    (safety, Cut::Safety)
                } else {
                    (silence, Cut::Silence)
                })
            }
        }
    }

    /// Waits for the next thing the engine must act on. Cancel-safe (a `select!` branch of the
    /// engine): every inner branch is (`JoinSet::join_next_with_id`, `EventStream::next`,
    /// polling a oneshot by `&mut`, a clock sleep).
    pub(crate) async fn next<C: Clock>(&mut self, clock: &C) -> GateEvent {
        let deadline = self.deadline();
        let wake_at = [deadline.map(|(at, _)| at), self.releasing.due()]
            .into_iter()
            .flatten()
            .min();
        let woke = {
            let (stream, owner) = match &mut self.take {
                Take::Idle => (None, None),
                Take::Opening { owner, .. } => (None, Some(owner)),
                Take::Open(t) => (Some(&mut t.stream), Some(&mut t.owner)),
            };
            let has_stream = stream.is_some();
            let has_owner = owner.is_some();
            let answer = self.permission.as_mut().map(|p| &mut p.answer);
            let has_answer = answer.is_some();
            let jobs = &mut self.jobs;
            tokio::select! {
                biased;
                Some(j) = jobs.join_next_with_id(), if !jobs.is_empty() => Woke::Job(j),
                _ = async { if let Some(o) = owner { let _ = o.await; } }, if has_owner => Woke::OwnerGone,
                () = sleep_until_opt(clock, wake_at), if wake_at.is_some() => Woke::Deadline,
                c = async { match stream { Some(s) => s.next().await, None => None } }, if has_stream => Woke::Chunk(c),
                p = async { match answer { Some(a) => a.next().await, None => None } }, if has_answer => Woke::Permission(p),
                // Nothing to wait for (no take, no job, no prompt): idle until the engine's
                // other branches win.
                else => std::future::pending().await,
            }
        };
        let now = clock.now();
        match woke {
            Woke::Job(j) => self.on_job(j, now),
            Woke::Chunk(Some(c)) => GateEvent::Chunk(c),
            Woke::Chunk(None) => GateEvent::Cut(Cut::DeviceEnded),
            Woke::OwnerGone => match std::mem::replace(&mut self.take, Take::Idle) {
                Take::Open(t) => {
                    self.take = Take::Open(t);
                    GateEvent::Cut(Cut::OwnerGone)
                }
                Take::Opening { job, .. } => {
                    // Nobody waits for this take any more (review B3): the open is aborted
                    // (issue #31: the adapter abandons it); a result that already arrived is
                    // released when it comes back.
                    if let Some(job) = job {
                        job.abort();
                    }
                    Stats::inc(&self.stats.captures_discarded);
                    GateEvent::Nothing
                }
                Take::Idle => GateEvent::Nothing,
            },
            Woke::Deadline => match (&self.take, deadline) {
                // A close out of time: aborted, it comes back as a finished job.
                _ if self.releasing.due().is_some_and(|t| now >= t)
                    && deadline.is_none_or(|(at, _)| now < at) =>
                {
                    self.releasing.abort_due(now);
                    GateEvent::Nothing
                }
                (_, Some((at, _))) if now < at => GateEvent::Nothing,
                (Take::Open(_), Some((_, cut))) => GateEvent::Cut(cut),
                (Take::Opening { .. }, _) => {
                    self.releasing.abort_due(now);
                    let Take::Opening { reply, job, .. } =
                        std::mem::replace(&mut self.take, Take::Idle)
                    else {
                        return GateEvent::Nothing;
                    };
                    // Review B2: back off only if the device was actually being opened (not
                    // while waiting for the previous release); counted either way. The open is
                    // aborted (the adapter abandons it; a late result is released).
                    if let Some(job) = job {
                        job.abort();
                        self.open_failed(now);
                    }
                    self.count_refusal(CaptureRefusal::NoMicrophone);
                    GateEvent::Refused {
                        reply,
                        why: CaptureRefusal::NoMicrophone,
                    }
                }
                _ => GateEvent::Nothing,
            },
            Woke::Permission(p) => {
                let waiters = self
                    .permission
                    .take()
                    .map(|a| a.waiters)
                    .unwrap_or_default();
                // The adapter dropped its end without answering: the status as it stands.
                let p = p.unwrap_or_else(|| self.mic.mic_permission());
                GateEvent::Permission(p, waiters)
            }
        }
    }

    fn open_failed(&mut self, now: Mono) {
        self.open_failures = self.open_failures.saturating_add(1);
        let factor = 1u32
            .checked_shl(self.open_failures.saturating_sub(1).min(16))
            .unwrap_or(u32::MAX);
        let delay = OPEN_BACKOFF_BASE
            .saturating_mul(factor)
            .min(OPEN_BACKOFF_CAP);
        self.retry_at = Some(now.saturating_add(delay));
    }

    fn on_job(
        &mut self,
        j: Result<(tokio::task::Id, Job), tokio::task::JoinError>,
        now: Mono,
    ) -> GateEvent {
        let id = match &j {
            Ok((id, _)) => *id,
            Err(e) => e.id(),
        };
        let was_open = self.opens.iter().position(|o| *o == id);
        let result = match (j, was_open) {
            (Ok((_, Job::Opened(r))), _) => r.map_err(Some),
            // A panicking adapter during an open: a failed open.
            (Err(_), Some(_)) => Err(None),
            // A close finished (or panicked, or was aborted past its deadline: the handle is
            // gone either way). A take waiting for it may open now.
            (Ok((_, Job::Released)), _) | (Err(_), None) => {
                self.releasing.finished(id);
                if !self.releasing.is_empty()
                    || !matches!(self.take, Take::Opening { job: None, .. })
                {
                    return GateEvent::Nothing;
                }
                // Review F3: the permission may have changed while waiting for the release.
                let caps = self.mic.capabilities();
                if let Err(why) =
                    permission_allows(caps.permission_query, self.mic.mic_permission())
                {
                    let Take::Opening { reply, .. } = std::mem::replace(&mut self.take, Take::Idle)
                    else {
                        return GateEvent::Nothing;
                    };
                    self.count_refusal(why);
                    return GateEvent::Refused { reply, why };
                }
                let handle = self.spawn_open();
                if let Take::Opening { job, .. } = &mut self.take {
                    *job = Some(handle);
                }
                return GateEvent::Nothing;
            }
        };
        if let Some(i) = was_open {
            self.opens.swap_remove(i);
        }
        let ours = matches!(&self.take, Take::Opening { job: Some(job), .. } if job.id() == id);
        if !ours {
            // A late open nobody waits for: release it at once, never use it.
            if let Ok((capture, stream)) = result {
                self.release(capture, stream, now);
            }
            return GateEvent::Nothing;
        }
        let Take::Opening {
            owner,
            reply,
            start,
            outlet,
            ..
        } = std::mem::replace(&mut self.take, Take::Idle)
        else {
            return GateEvent::Nothing;
        };
        let (capture, stream) = match result {
            Ok(opened) => opened,
            // The device is still stopping (e.g. the build of an open abandoned a moment ago):
            // transient, an honest `Busy` without backoff (review M2 of #31).
            Err(Some(AudioError::DeviceBusy)) => {
                self.count_refusal(CaptureRefusal::Busy);
                return GateEvent::Refused {
                    reply,
                    why: CaptureRefusal::Busy,
                };
            }
            Err(e) => {
                self.open_failed(now);
                let why = match e {
                    Some(AudioError::PermissionDenied) => CaptureRefusal::PermissionDenied,
                    _ => CaptureRefusal::NoMicrophone,
                };
                self.count_refusal(why);
                return GateEvent::Refused { reply, why };
            }
        };
        if capture.format() != self.format {
            // v1 uploads f32le 16 kHz mono only; the adapter must resample.
            self.release(capture, stream, now);
            self.open_failed(now);
            self.count_refusal(CaptureRefusal::NoMicrophone);
            return GateEvent::Refused {
                reply,
                why: CaptureRefusal::NoMicrophone,
            };
        }
        let mut owner = owner;
        let owner_gone = matches!(owner.try_recv(), Err(oneshot::error::TryRecvError::Closed));
        if reply.is_closed() || owner_gone {
            // The request was given up (and answered "busy"), or its connection left, while the
            // device opened: nobody would hear this take.
            self.release(capture, stream, now);
            Stats::inc(&self.stats.captures_discarded);
            return GateEvent::Nothing;
        }
        self.open_failures = 0;
        self.retry_at = None;
        Stats::inc(&self.stats.captures_opened);
        self.take = Take::Open(Box::new(OpenTake {
            capture,
            stream,
            owner,
            gesture: start.gesture(),
            chat: start.then() == CaptureThen::Review,
            started: now,
            heard_at: now,
            last_partial: String::new(),
            mode: start.mode(),
            spoke: false,
            voice: Duration::ZERO,
            quiet: Duration::ZERO,
            meter: Meter {
                tx: outlet.level,
                peak: 0.0,
                sent_at: None,
            },
        }));
        GateEvent::Opened {
            reply,
            then: start.then(),
            dictated: outlet.dictated,
        }
    }

    /// Agent stop: closes any take and waits (bounded) for the device jobs, then aborts what is
    /// still running: a dropped open never leaves the device on and a dropped handle stops
    /// without blocking (port contract, issue #31).
    pub(crate) async fn shutdown<C: Clock>(&mut self, clock: &C) {
        self.close(clock.now(), CaptureRefusal::NotReady);
        self.permission = None;
        let jobs = &mut self.jobs;
        let drained = crate::time::deadline(clock, RELEASE_WAIT_ON_STOP, async {
            while let Some(j) = jobs.join_next().await {
                // A late open still closes its device.
                if let Ok(Job::Opened(Ok((capture, _stream)))) = j {
                    let close = capture.close();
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
    use fogar_ports::audio::MicPermission as P;
    use fogar_testkit::{FakeMic, TestClock};

    const READY: Readiness = Readiness {
        link_ready: true,
        transcriber: ServiceState::Up,
    };

    /// Nobody listens to it.
    fn outlet() -> Outlet {
        Outlet {
            level: watch::channel(0).0,
            dictated: oneshot::channel().0,
        }
    }

    fn act() -> Start {
        Start::UserAct(UserAct::for_test(CaptureGesture::Hold))
    }

    fn ok_conditions() -> Conditions {
        Conditions {
            capture: Support::Native,
            permission_query: Support::Native,
            permission: P::Granted,
            backing_off: false,
            ready: READY,
            busy: false,
        }
    }

    /// Spec S2: «tabla unitaria de apertura con todas las combinaciones de condiciones».
    #[test]
    fn decision_table_covers_every_combination() {
        use CaptureRefusal as R;
        let perms = [
            P::Granted,
            P::Denied,
            P::NotDetermined,
            P::Restricted,
            P::Unknown,
        ];
        let services = [
            ServiceState::Up,
            ServiceState::Degraded,
            ServiceState::Down,
            ServiceState::Unknown,
        ];
        let sup = [Support::Native, Support::Unsupported];
        let mut opened = 0;
        for capture in sup {
            for permission_query in sup {
                for permission in perms {
                    for backing_off in [false, true] {
                        for link_ready in [true, false] {
                            for transcriber in services {
                                for busy in [false, true] {
                                    let c = Conditions {
                                        capture,
                                        permission_query,
                                        permission,
                                        backing_off,
                                        ready: Readiness {
                                            link_ready,
                                            transcriber,
                                        },
                                        busy,
                                    };
                                    let perm_ok = permission == P::Granted
                                        || (permission == P::Unknown
                                            && permission_query == Support::Unsupported);
                                    let want = if capture == Support::Unsupported || backing_off {
                                        Err(R::NoMicrophone)
                                    } else if !perm_ok {
                                        Err(match permission {
                                            P::Denied | P::Restricted => R::PermissionDenied,
                                            _ => R::PermissionNotDetermined,
                                        })
                                    } else if !link_ready {
                                        Err(R::NotReady)
                                    } else if !matches!(
                                        transcriber,
                                        ServiceState::Up | ServiceState::Degraded
                                    ) {
                                        Err(R::NoTranscriber)
                                    } else if busy {
                                        Err(R::Busy)
                                    } else {
                                        Ok(())
                                    };
                                    assert_eq!(decide(&act(), c), want, "{c:?}");
                                    opened += usize::from(want.is_ok());
                                }
                            }
                        }
                    }
                }
            }
        }
        // Granted (2 query kinds) + Unknown without a model, x 2 live transcriber states.
        assert_eq!(opened, 6);
        assert_eq!(decide(&act(), ok_conditions()), Ok(()));
    }

    fn gate(mic: Arc<dyn AudioSource>) -> (CaptureGate, Arc<Stats>) {
        let stats = Arc::new(Stats::default());
        (
            CaptureGate::new(mic, &Config::default(), stats.clone()),
            stats,
        )
    }

    /// Starts a take whose owner stays alive (the returned sender) and returns its answer.
    async fn start(
        g: &mut CaptureGate,
        clock: &TestClock,
    ) -> (
        oneshot::Sender<Infallible>,
        oneshot::Receiver<Result<(), CaptureRefusal>>,
    ) {
        let (owner_tx, owner) = oneshot::channel();
        let (reply, answer) = oneshot::channel();
        g.start(act(), READY, owner, outlet(), reply, clock.now());
        (owner_tx, answer)
    }

    /// Issue #31: the open and the close are awaited as gate tasks, in paused time, while the
    /// gate (and the engine around it) keeps running.
    #[tokio::test(start_paused = true)]
    async fn open_and_close_are_awaited_as_gate_tasks() {
        let mic = FakeMic::healthy()
            .with_open_delay(Duration::from_secs(1))
            .with_close_delay(Duration::from_millis(200));
        let (mut g, stats) = gate(Arc::new(mic.clone()));
        let clock = TestClock::new();
        let t0 = clock.now();
        let (_owner, mut answer) = start(&mut g, &clock).await;
        tokio::task::yield_now().await;
        assert!(answer.try_recv().is_err(), "still opening");
        assert_eq!((mic.open_calls(), mic.opens()), (1, 0));
        match g.next(&clock).await {
            GateEvent::Opened { reply, .. } => reply.send(Ok(())).unwrap(),
            other => panic!("{other:?}"),
        }
        assert_eq!(clock.now().saturating_since(t0), Duration::from_secs(1));
        assert!(g.is_open() && mic.is_open());
        assert!(g.close(clock.now(), CaptureRefusal::Busy).is_some());
        assert!(matches!(g.next(&clock).await, GateEvent::Nothing), "closed");
        assert!(!mic.is_open());
        assert_eq!(mic.closes(), 1);
        assert_eq!(stats.snapshot().capture_audio_jobs, 2);
    }

    /// An open that outlives `OPEN_DEADLINE` is refused, backs off and is aborted: the device
    /// is never switched on (issue #31; before, its late handle had to be released).
    #[tokio::test(start_paused = true)]
    async fn a_late_open_is_refused_aborted_and_backs_off() {
        let mic = FakeMic::healthy().with_open_delay(OPEN_DEADLINE + Duration::from_secs(10));
        let (mut g, _) = gate(Arc::new(mic.clone()));
        let clock = TestClock::new();
        let (_owner, _answer) = start(&mut g, &clock).await;
        match g.next(&clock).await {
            GateEvent::Refused { why, .. } => assert_eq!(why, CaptureRefusal::NoMicrophone),
            other => panic!("{other:?}"),
        }
        let (_o, mut busy) = start(&mut g, &clock).await;
        assert_eq!(busy.try_recv().unwrap(), Err(CaptureRefusal::NoMicrophone));
        assert!(
            matches!(g.next(&clock).await, GateEvent::Nothing),
            "the aborted open"
        );
        assert_eq!((mic.open_calls(), mic.opens()), (1, 0));
        assert!(!mic.is_open() && !g.is_open() && !g.busy());
    }

    /// Issue #31: a close stuck past `CLOSE_DEADLINE` is aborted (its handle dropped, which
    /// never blocks), and the take waiting for it opens then instead of waiting for good.
    #[tokio::test(start_paused = true)]
    async fn a_stuck_close_is_aborted_and_the_next_take_opens() {
        let mic = FakeMic::healthy().with_close_delay(Duration::from_secs(3600));
        let (mut g, _) = gate(Arc::new(mic.clone()));
        let clock = TestClock::new();
        let (_o1, _a1) = start(&mut g, &clock).await;
        let GateEvent::Opened { reply, .. } = g.next(&clock).await else {
            panic!()
        };
        reply.send(Ok(())).unwrap();
        let t0 = clock.now();
        assert!(g.close(t0, CaptureRefusal::Busy).is_some());
        let (_o2, mut a2) = start(&mut g, &clock).await;
        assert!(a2.try_recv().is_err(), "waiting for the close");
        let mut wakes = 0;
        let opened = loop {
            match g.next(&clock).await {
                GateEvent::Nothing => wakes += 1,
                GateEvent::Opened { reply, .. } => break reply,
                other => panic!("{other:?}"),
            }
        };
        // Deadline (abort), the aborted close reaped: no spin on the aborted entry (review L1).
        assert!(wakes <= 2, "next() woke {wakes} times");
        opened.send(Ok(())).unwrap();
        assert_eq!(clock.now().saturating_since(t0), CLOSE_DEADLINE);
        assert_eq!((mic.opens(), mic.closes()), (2, 0));
        assert!(g.is_open() && mic.is_open());
    }

    #[tokio::test(start_paused = true)]
    async fn new_partials_keep_a_take_alive_and_repeats_do_not() {
        let mic = FakeMic::healthy();
        let (mut g, _) = gate(Arc::new(mic.clone()));
        let clock = TestClock::new();
        let (_owner, _answer) = start(&mut g, &clock).await;
        let GateEvent::Opened { reply, .. } = g.next(&clock).await else {
            panic!()
        };
        reply.send(Ok(())).unwrap();
        let t0 = clock.now();
        tokio::time::sleep(Duration::from_secs(4)).await;
        g.on_partial("pon", clock.now());
        tokio::time::sleep(Duration::from_secs(4)).await;
        g.on_partial("pon", clock.now()); // a repeat: nothing new
        g.on_partial("  ", clock.now()); // empty: nothing new
        match g.next(&clock).await {
            GateEvent::Cut(c) => assert_eq!(c, Cut::Silence),
            other => panic!("{other:?}"),
        }
        assert_eq!(
            clock.now().saturating_since(t0),
            Duration::from_secs(9),
            "5 s after the last NEW partial"
        );
        assert!(mic.is_open(), "the engine closes it");
        assert!(g.close(clock.now(), CaptureRefusal::Busy).is_some());
        assert!(
            matches!(g.next(&clock).await, GateEvent::Nothing),
            "the close job"
        );
        assert!(!mic.is_open(), "the device is released");
        assert!(!g.is_active() && !g.busy());
    }

    /// A new take right after the previous one ended waits for that release instead of being
    /// refused `Busy` (or opening the device while it still closes).
    #[tokio::test(start_paused = true)]
    async fn a_take_right_after_another_waits_for_the_release() {
        let mic = FakeMic::healthy();
        let (mut g, _) = gate(Arc::new(mic.clone()));
        let clock = TestClock::new();
        let (_o1, _a1) = start(&mut g, &clock).await;
        let GateEvent::Opened { reply, .. } = g.next(&clock).await else {
            panic!()
        };
        reply.send(Ok(())).unwrap();
        assert!(g.close(clock.now(), CaptureRefusal::Busy).is_some());
        let (_o2, mut a2) = start(&mut g, &clock).await;
        assert!(
            a2.try_recv().is_err(),
            "not refused: waiting for the release"
        );
        assert_eq!(mic.opens(), 1, "no open while the device closes");
        assert!(
            matches!(g.next(&clock).await, GateEvent::Nothing),
            "released"
        );
        match g.next(&clock).await {
            GateEvent::Opened { reply, .. } => reply.send(Ok(())).unwrap(),
            other => panic!("{other:?}"),
        }
        assert_eq!(mic.opens(), 2);
        assert!(g.is_open() && mic.is_open());
    }

    #[test]
    fn automatic_cuts_never_send() {
        // 5.0: the gateway's `degraded` no longer cuts; only the agent's own cuts remain.
        for cut in [
            Cut::Silence,
            Cut::Safety,
            Cut::DeviceEnded,
            Cut::Backlog,
            Cut::OwnerGone,
        ] {
            for asked in [CaptureThen::Send, CaptureThen::Review, CaptureThen::Deliver] {
                assert_ne!(cut.then(asked), CaptureThen::Send, "{cut:?}");
            }
        }
        assert_eq!(Cut::Auto.then(CaptureThen::Send), CaptureThen::Send);
    }

    /// The level: at most `CAPTURE_LEVEL_HZ` a second, the loudest since the last, 0 in silence.
    #[test]
    fn the_level_is_paced_and_keeps_the_peak() {
        assert_eq!((level(0.0), level(0.001), level(1.0)), (0, 0, 255));
        assert!(level(0.05) > level(0.01));
        assert_eq!(level(f32::INFINITY), 255);
        let (tx, mut rx) = watch::channel(0);
        let mut m = Meter {
            tx,
            peak: 0.0,
            sent_at: None,
        };
        let mut sent = Vec::new();
        for ms in 0..1000u64 {
            // One loud chunk between two sends is not lost.
            let rms = if ms == 10 {
                1.0
            } else {
                0.01 + ms as f32 / 1e5
            };
            m.heard(rms, Mono(Duration::from_millis(ms)));
            if rx.has_changed().unwrap() {
                sent.push(*rx.borrow_and_update());
            }
        }
        assert!(sent.len() <= CAPTURE_LEVEL_HZ as usize, "{}", sent.len());
        assert_eq!(sent[1], 255);
    }

    #[tokio::test(start_paused = true)]
    async fn a_capture_at_another_rate_is_refused_and_released() {
        let mic = FakeMic::healthy().with_format(AudioFormat::mono(48_000));
        let (mut g, _) = gate(Arc::new(mic.clone()));
        let clock = TestClock::new();
        let (_owner, _answer) = start(&mut g, &clock).await;
        match g.next(&clock).await {
            GateEvent::Refused { why, .. } => assert_eq!(why, CaptureRefusal::NoMicrophone),
            other => panic!("{other:?}"),
        }
        assert!(matches!(g.next(&clock).await, GateEvent::Nothing));
        assert!(!mic.is_open());
    }

    /// Review M2 of #31: an open answered `DeviceBusy` (the device of an abandoned open still
    /// stopping) is an honest `Busy`, with no backoff: the next press opens.
    #[tokio::test(start_paused = true)]
    async fn a_busy_device_is_refused_busy_without_backoff() {
        let mic = FakeMic::healthy();
        let (mut g, stats) = gate(Arc::new(mic.clone()));
        let clock = TestClock::new();
        mic.set_busy(true);
        let (_o1, _a1) = start(&mut g, &clock).await;
        match g.next(&clock).await {
            GateEvent::Refused { why, .. } => assert_eq!(why, CaptureRefusal::Busy),
            other => panic!("{other:?}"),
        }
        assert_eq!(stats.snapshot().captures_refused_busy, 1);
        mic.set_busy(false);
        let (_o2, _a2) = start(&mut g, &clock).await;
        assert!(matches!(g.next(&clock).await, GateEvent::Opened { .. }));
        assert!(mic.is_open());
    }

    /// The connection leaves while the open is still pending: the take is abandoned and the
    /// open aborted, so the device is never switched on (review B3, issue #31).
    #[tokio::test(start_paused = true)]
    async fn an_owner_gone_while_opening_never_records() {
        let mic = FakeMic::healthy().with_open_delay(Duration::from_secs(1));
        let (mut g, stats) = gate(Arc::new(mic.clone()));
        let clock = TestClock::new();
        let (owner, _answer) = start(&mut g, &clock).await;
        drop(owner);
        assert!(
            matches!(g.next(&clock).await, GateEvent::Nothing),
            "owner gone"
        );
        assert!(!g.is_active());
        assert_eq!(stats.snapshot().captures_discarded, 1);
        assert!(
            matches!(g.next(&clock).await, GateEvent::Nothing),
            "the aborted open"
        );
        assert_eq!((mic.open_calls(), mic.opens()), (1, 0), "never switched on");
        assert!(!mic.is_open() && !g.busy());
        assert_eq!(stats.snapshot().captures_opened, 0);
    }

    /// Branch pinned: the open already finished when the gate looks, and its connection is
    /// gone: the job branch wins (biased) and the handle is closed, never used.
    #[tokio::test(start_paused = true)]
    async fn an_open_finished_after_its_owner_left_is_released() {
        let mic = FakeMic::healthy();
        let (mut g, stats) = gate(Arc::new(mic.clone()));
        let clock = TestClock::new();
        let (owner, _answer) = start(&mut g, &clock).await;
        drop(owner);
        // Let the open task finish before the gate polls.
        while mic.opens() == 0 {
            tokio::task::yield_now().await;
        }
        assert!(
            matches!(g.next(&clock).await, GateEvent::Nothing),
            "open done"
        );
        assert!(
            matches!(g.next(&clock).await, GateEvent::Nothing),
            "released"
        );
        assert!(!mic.is_open());
        let s = stats.snapshot();
        assert_eq!((s.captures_opened, s.captures_discarded), (0, 1));
    }

    /// Review F3: the permission is read again when a start that waited for the previous
    /// release is about to touch the device.
    #[tokio::test(start_paused = true)]
    async fn a_start_waiting_for_the_release_rechecks_the_permission() {
        let mic = FakeMic::healthy();
        let (mut g, _) = gate(Arc::new(mic.clone()));
        let clock = TestClock::new();
        let (_o1, _a1) = start(&mut g, &clock).await;
        let GateEvent::Opened { reply, .. } = g.next(&clock).await else {
            panic!()
        };
        reply.send(Ok(())).unwrap();
        assert!(g.close(clock.now(), CaptureRefusal::Busy).is_some());
        let (_o2, _a2) = start(&mut g, &clock).await;
        mic.set_permission(P::Denied); // revoked in System Settings meanwhile
        match g.next(&clock).await {
            GateEvent::Refused { why, .. } => assert_eq!(why, CaptureRefusal::PermissionDenied),
            other => panic!("{other:?}"),
        }
        assert_eq!(mic.opens(), 1);
        assert!(!g.is_active());
    }
}
