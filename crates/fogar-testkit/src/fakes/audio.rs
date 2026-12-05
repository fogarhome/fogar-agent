use fogar_ports::{
    Support,
    audio::{
        ActiveCapture, ActivePlayback, AudioChunk, AudioError, AudioFormat, AudioFuture, AudioSink,
        AudioSinkCaps, AudioSource, AudioSourceCaps, MicPermission, OpenedCapture,
    },
    events::{EventSink, EventStream, Pushed, event_channel},
};
use std::{
    num::NonZeroUsize,
    sync::{Arc, Mutex},
    time::Duration,
};

/// How long the fake's device calls take (issue #31). Zero: they resolve on the first poll. The
/// wait is a tokio sleep, so paused-time tests move through it on their own; a future dropped
/// before it resolves leaves nothing open (the port's cancel-safety).
#[derive(Debug, Clone, Copy, Default)]
struct Delays {
    open: Duration,
    close: Duration,
}

async fn wait(d: Duration) {
    if !d.is_zero() {
        tokio::time::sleep(d).await;
    }
}

/// 20 ms at 16 kHz.
pub const CHUNK_SAMPLES: usize = 320;

/// `n` chunks of a 440 Hz tone at amplitude `amp` (a scripted "utterance").
pub fn tone_chunks(n: usize, amp: f32) -> Vec<AudioChunk> {
    let mut t = 0usize;
    (0..n)
        .map(|_| {
            let samples = (0..CHUNK_SAMPLES)
                .map(|_| {
                    t += 1;
                    amp * (t as f32 * 2.0 * std::f32::consts::PI * 440.0 / 16_000.0).sin()
                })
                .collect();
            AudioChunk { samples }
        })
        .collect()
}

pub fn silence_chunks(n: usize) -> Vec<AudioChunk> {
    (0..n)
        .map(|_| AudioChunk {
            samples: vec![0.0; CHUNK_SAMPLES],
        })
        .collect()
}

#[derive(Debug)]
struct MicState {
    sink: Option<EventSink<AudioChunk>>,
    /// `open` calls that passed the checks (the future was created), and the ones that resolved.
    open_calls: u32,
    opens: u32,
    /// `close` futures that resolved.
    closes: u32,
    /// Opens answer `DeviceBusy` (a device still stopping).
    busy: bool,
    permission: MicPermission,
    /// What "the person" answers when the OS prompts.
    answer: MicPermission,
    /// `request_mic_permission` calls, and how many of them showed a prompt.
    requests: u32,
    prompts: u32,
}

impl MicState {
    fn new(permission: MicPermission) -> Arc<Mutex<Self>> {
        Arc::new(Mutex::new(Self {
            sink: None,
            open_calls: 0,
            opens: 0,
            closes: 0,
            busy: false,
            permission,
            answer: MicPermission::Granted,
            requests: 0,
            prompts: 0,
        }))
    }
}

/// Fake microphone. The test pushes chunks as the OS callback would (never blocking; full =>
/// dropped and counted, exactly the port contract). Clones share state.
#[derive(Debug, Clone)]
pub struct FakeMic {
    caps: AudioSourceCaps,
    format: AudioFormat,
    delays: Delays,
    state: Arc<Mutex<MicState>>,
}

impl FakeMic {
    /// 16 kHz mono, capture supported, permission granted.
    pub fn healthy() -> Self {
        let mut caps = AudioSourceCaps::NONE;
        caps.capture = Support::Native;
        caps.permission_query = Support::Native;
        caps.permission_request = Support::Native;
        Self {
            caps,
            format: AudioFormat::mono(16_000),
            delays: Delays::default(),
            state: MicState::new(MicPermission::Granted),
        }
    }
    /// No capture at all (e.g. a headless Linux box).
    pub fn minimal() -> Self {
        Self {
            caps: AudioSourceCaps::NONE,
            format: AudioFormat::mono(16_000),
            delays: Delays::default(),
            state: MicState::new(MicPermission::Unknown),
        }
    }
    pub fn denied() -> Self {
        Self::healthy().with_permission(MicPermission::Denied)
    }
    /// macOS before the first prompt. `request_mic_permission` prompts and the person answers
    /// `answer` (see [`FakeMic::answering`], default `Granted`).
    pub fn not_determined() -> Self {
        Self::healthy().with_permission(MicPermission::NotDetermined)
    }
    pub fn with_permission(self, p: MicPermission) -> Self {
        self.state.lock().unwrap().permission = p;
        self
    }
    /// What the person answers at the next prompt.
    pub fn answering(self, p: MicPermission) -> Self {
        self.state.lock().unwrap().answer = p;
        self
    }
    /// The person changes it in System Settings while the agent runs.
    pub fn set_permission(&self, p: MicPermission) {
        self.state.lock().unwrap().permission = p;
    }
    pub fn permission_requests(&self) -> u32 {
        self.state.lock().unwrap().requests
    }
    pub fn prompts(&self) -> u32 {
        self.state.lock().unwrap().prompts
    }
    pub fn with_format(mut self, f: AudioFormat) -> Self {
        self.format = f;
        self
    }
    /// Every `open` takes `d` (a slow CoreAudio start) before the device is on.
    pub fn with_open_delay(mut self, d: Duration) -> Self {
        self.delays.open = d;
        self
    }
    /// Every `close` takes `d` before it resolves (the device is off once it does).
    pub fn with_close_delay(mut self, d: Duration) -> Self {
        self.delays.close = d;
        self
    }
    /// `open` calls whose future was created (resolved, pending or abandoned).
    pub fn open_calls(&self) -> u32 {
        self.state.lock().unwrap().open_calls
    }
    /// While `true`, opens resolve to `DeviceBusy` (an abandoned device still stopping).
    pub fn set_busy(&self, busy: bool) {
        self.state.lock().unwrap().busy = busy;
    }
    /// `close` futures that resolved.
    pub fn closes(&self) -> u32 {
        self.state.lock().unwrap().closes
    }
    /// Pushes one chunk; `None` if no capture is open.
    pub fn push(&self, c: AudioChunk) -> Option<Pushed> {
        self.state.lock().unwrap().sink.as_ref().map(|s| s.push(c))
    }
    pub fn push_all(&self, cs: Vec<AudioChunk>) -> Vec<Option<Pushed>> {
        cs.into_iter().map(|c| self.push(c)).collect()
    }
    pub fn is_open(&self) -> bool {
        self.state
            .lock()
            .unwrap()
            .sink
            .as_ref()
            .is_some_and(|s| !s.is_closed())
    }
    pub fn opens(&self) -> u32 {
        self.state.lock().unwrap().opens
    }
    pub fn dropped(&self) -> u64 {
        self.state
            .lock()
            .unwrap()
            .sink
            .as_ref()
            .map_or(0, |s| s.dropped())
    }
}

#[derive(Debug)]
struct FakeCapture {
    format: AudioFormat,
    /// How long `close` takes.
    delay: Duration,
    state: Arc<Mutex<MicState>>,
}

impl ActiveCapture for FakeCapture {
    fn format(&self) -> AudioFormat {
        self.format
    }
    fn close(self: Box<Self>) -> AudioFuture<()> {
        Box::pin(async move {
            wait(self.delay).await;
            let state = self.state.clone();
            drop(self);
            if let Ok(mut st) = state.lock() {
                st.closes += 1;
            }
        })
    }
}

impl Drop for FakeCapture {
    fn drop(&mut self) {
        if let Ok(mut st) = self.state.lock() {
            st.sink = None;
        }
    }
}

impl AudioSource for FakeMic {
    fn capabilities(&self) -> AudioSourceCaps {
        self.caps
    }
    fn mic_permission(&self) -> MicPermission {
        self.state.lock().unwrap().permission
    }
    fn open(&self, capacity: NonZeroUsize) -> AudioFuture<Result<OpenedCapture, AudioError>> {
        if !self.caps.capture.is_available() {
            return Box::pin(std::future::ready(Err(AudioError::Unsupported("capture"))));
        }
        {
            // The permission is read at the call, before the future exists (port contract).
            let mut st = self.state.lock().unwrap();
            if !matches!(
                st.permission,
                MicPermission::Granted | MicPermission::Unknown
            ) {
                return Box::pin(std::future::ready(Err(AudioError::PermissionDenied)));
            }
            st.open_calls += 1;
        }
        let (format, delays, state) = (self.format, self.delays, self.state.clone());
        Box::pin(async move {
            // Dropped while waiting: the device was never switched on.
            wait(delays.open).await;
            let (tx, rx) = event_channel(capacity);
            let mut st = state.lock().unwrap();
            if st.busy {
                return Err(AudioError::DeviceBusy);
            }
            st.sink = Some(tx);
            st.opens += 1;
            drop(st);
            let capture: Box<dyn ActiveCapture> = Box::new(FakeCapture {
                format,
                delay: delays.close,
                state,
            });
            Ok((capture, rx))
        })
    }
    fn request_mic_permission(&self) -> Result<EventStream<MicPermission>, AudioError> {
        if !self.caps.permission_request.is_available() {
            return Err(AudioError::Unsupported("permission request"));
        }
        let mut st = self.state.lock().unwrap();
        st.requests += 1;
        if st.permission == MicPermission::NotDetermined {
            st.prompts += 1;
            st.permission = st.answer;
        }
        let (tx, rx) = event_channel(NonZeroUsize::MIN);
        tx.push(st.permission);
        Ok(rx)
    }
}

#[derive(Debug, Default)]
struct SpeakerState {
    /// Every accepted sample (when recording is on).
    pub played: Vec<i16>,
    pub accepted: u64,
    pub refused: u64,
    pub queued: usize,
    pub stops: u32,
    pub open_calls: u32,
    pub opens: u32,
    pub open_now: u32,
    pub closes: u32,
    /// Playbacks with an id (1-based open count) up to this one are dead (`kill`).
    killed_upto: u32,
    /// New playbacks open already dead (`set_open_dead`).
    open_dead: bool,
    /// Opens answer `DeviceBusy` (`set_busy`).
    busy: bool,
}

/// Fake speaker with a bounded buffer of `capacity` samples. Nothing "plays" by itself: the test
/// drains the buffer with [`FakeSpeaker::drain`] (no timers in the fake). [`FakeSpeaker::kill`]
/// simulates a fatal output error (issue #25): the open playback reports `is_alive() == false`,
/// accepts nothing and queues nothing; a playback opened afterwards is alive again, unless
/// [`FakeSpeaker::set_open_dead`] keeps the device broken.
#[derive(Debug, Clone)]
pub struct FakeSpeaker {
    caps: AudioSinkCaps,
    capacity: usize,
    record: bool,
    delays: Delays,
    state: Arc<Mutex<SpeakerState>>,
}

impl FakeSpeaker {
    /// Plenty of room (10 s at 24 kHz), records samples.
    pub fn healthy() -> Self {
        let mut caps = AudioSinkCaps::NONE;
        caps.playback = Support::Native;
        caps.health = Support::Native;
        Self {
            caps,
            capacity: 240_000,
            record: true,
            delays: Delays::default(),
            state: Arc::default(),
        }
    }
    pub fn minimal() -> Self {
        Self {
            caps: AudioSinkCaps::NONE,
            capacity: 0,
            record: false,
            delays: Delays::default(),
            state: Arc::default(),
        }
    }
    pub fn with_capacity(mut self, samples: usize) -> Self {
        self.capacity = samples;
        self
    }
    /// Every `open` takes `d` before the output is on.
    pub fn with_open_delay(mut self, d: Duration) -> Self {
        self.delays.open = d;
        self
    }
    /// Every `close` takes `d` before it resolves (the output is closed once it does).
    pub fn with_close_delay(mut self, d: Duration) -> Self {
        self.delays.close = d;
        self
    }
    /// Do not keep samples (long soaks).
    pub fn without_recording(mut self) -> Self {
        self.record = false;
        self
    }
    pub fn drain(&self) {
        self.state.lock().unwrap().queued = 0;
    }
    /// Fatal output error: every playback opened so far is dead for good (`is_alive()` false,
    /// `write` accepts 0, nothing queued). The next `open` returns a live playback.
    pub fn kill(&self) {
        let mut st = self.state.lock().unwrap();
        st.killed_upto = st.opens;
        st.queued = 0;
    }
    /// While `true`, opens resolve to `DeviceBusy` (an abandoned output still stopping).
    pub fn set_busy(&self, busy: bool) {
        self.state.lock().unwrap().busy = busy;
    }
    /// While `true`, every new playback opens dead (a device that stays broken: reopen backoff).
    pub fn set_open_dead(&self, dead: bool) {
        self.state.lock().unwrap().open_dead = dead;
    }
    pub fn snapshot(&self) -> SpeakerSnapshot {
        let st = self.state.lock().unwrap();
        SpeakerSnapshot {
            played: st.played.len(),
            accepted: st.accepted,
            refused: st.refused,
            queued: st.queued,
            stops: st.stops,
            open_calls: st.open_calls,
            opens: st.opens,
            open_now: st.open_now,
            closes: st.closes,
        }
    }
    pub fn played_samples(&self) -> Vec<i16> {
        self.state.lock().unwrap().played.clone()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SpeakerSnapshot {
    pub played: usize,
    pub accepted: u64,
    pub refused: u64,
    pub queued: usize,
    pub stops: u32,
    /// `open` calls whose future was created (resolved, pending or abandoned).
    pub open_calls: u32,
    pub opens: u32,
    pub open_now: u32,
    /// `close` futures that resolved.
    pub closes: u32,
}

#[derive(Debug)]
struct FakePlayback {
    /// 1-based open count at the time this playback was opened.
    id: u32,
    born_dead: bool,
    format: AudioFormat,
    capacity: usize,
    record: bool,
    /// How long `close` takes.
    close_delay: Duration,
    state: Arc<Mutex<SpeakerState>>,
}

impl ActivePlayback for FakePlayback {
    fn format(&self) -> AudioFormat {
        self.format
    }
    fn close(self: Box<Self>) -> AudioFuture<()> {
        Box::pin(async move {
            wait(self.close_delay).await;
            let state = self.state.clone();
            drop(self);
            if let Ok(mut st) = state.lock() {
                st.closes += 1;
            }
        })
    }
    fn write(&mut self, pcm: &[i16]) -> usize {
        let mut st = self.state.lock().unwrap();
        let room = if !self.owns_queue(&st) {
            0
        } else {
            self.capacity.saturating_sub(st.queued)
        };
        let n = pcm.len().min(room);
        st.queued += n;
        st.accepted += n as u64;
        st.refused += (pcm.len() - n) as u64;
        if self.record {
            st.played.extend_from_slice(&pcm[..n]);
        }
        n
    }
    fn stop(&mut self) {
        let mut st = self.state.lock().unwrap();
        if self.owns_queue(&st) {
            st.queued = 0;
        }
        st.stops += 1;
    }
    fn queued_samples(&self) -> usize {
        let st = self.state.lock().unwrap();
        if self.owns_queue(&st) { st.queued } else { 0 }
    }
    fn is_alive(&self) -> bool {
        !self.dead(&self.state.lock().unwrap())
    }
}

impl FakePlayback {
    fn dead(&self, st: &SpeakerState) -> bool {
        self.born_dead || self.id <= st.killed_upto
    }
    /// The shared queue belongs to the newest live playback only: an older or dead handle never
    /// reads, writes, stops or clears the queue of the one opened after it.
    fn owns_queue(&self, st: &SpeakerState) -> bool {
        self.id == st.opens && !self.dead(st)
    }
}

impl Drop for FakePlayback {
    fn drop(&mut self) {
        if let Ok(mut st) = self.state.lock() {
            st.open_now = st.open_now.saturating_sub(1);
            if self.owns_queue(&st) {
                st.queued = 0;
            }
        }
    }
}

impl AudioSink for FakeSpeaker {
    fn capabilities(&self) -> AudioSinkCaps {
        self.caps
    }
    fn open(
        &self,
        format: AudioFormat,
    ) -> AudioFuture<Result<Box<dyn ActivePlayback>, AudioError>> {
        if !self.caps.playback.is_available() {
            return Box::pin(std::future::ready(Err(AudioError::Unsupported("playback"))));
        }
        self.state.lock().unwrap().open_calls += 1;
        let (capacity, record, delays, state) =
            (self.capacity, self.record, self.delays, self.state.clone());
        Box::pin(async move {
            // Dropped while waiting: the output was never opened.
            wait(delays.open).await;
            let mut st = state.lock().unwrap();
            if st.busy {
                return Err(AudioError::DeviceBusy);
            }
            st.opens += 1;
            st.open_now += 1;
            st.queued = 0;
            let pb: Box<dyn ActivePlayback> = Box::new(FakePlayback {
                id: st.opens,
                born_dead: st.open_dead,
                format,
                capacity,
                record,
                close_delay: delays.close,
                state: state.clone(),
            });
            Ok(pb)
        })
    }
}
