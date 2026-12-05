//! Audio ports: microphone (`AudioSource`) and speaker (`AudioSink`).
//!
//! Shape decisions (ADR-0006):
//! - The real-time side (OS audio callback, SPSC ring, resampling to 16 kHz mono) lives INSIDE the
//!   adapter. The core receives owned chunks of mono f32 through a bounded [`EventStream`]
//!   (`try_send`, drop-newest-and-count): the adapter never blocks its audio thread.
//! - The speaker takes PCM16 mono through a **non-blocking** `write` that accepts what fits in
//!   the adapter's own bounded buffer and reports the rest as dropped. The core never waits on
//!   the sink, so no polling and no timers are needed for playback.
//! - Dyn-compatible traits (the core holds `Arc<dyn AudioSource>`): device calls return an
//!   [`AudioFuture`] (a boxed `Send` future), everything else is cheap and synchronous.
//! - **Async open and close (issue #31, replaces the blocking budget of #24).** `open` (both
//!   ports) and `close` (both handles) are the only calls that wait on the OS audio stack, and
//!   the wait happens INSIDE the adapter: the returned future never blocks the thread that polls
//!   it, so the core awaits it on its `current_thread` runtime like any other I/O. Each future
//!   resolves within its bound ([`OPEN_MAX`] / [`CLOSE_MAX`]): an adapter gives up with an error
//!   (or abandons the stuck OS call on its own thread) rather than wait longer.
//! - **Cancel-safe open.** Dropping an `open` future before it resolves abandons the open: the
//!   device is never started, or is stopped at once if it already started, and nothing keeps
//!   listening. This is what lets the core give up an open nobody waits for (consent: a take
//!   abandoned while opening never records).
//! - **Close vs drop.** `close(self: Box<Self>)` stops the device and resolves once it is
//!   stopped, or at [`CLOSE_MAX`] if the OS call is stuck (the adapter then abandons it).
//!   Dropping a handle (or a `close` or `open` future) instead NEVER blocks: it only signals the
//!   device to stop, which then ends on its own. Until it has, a new `open` of that direction
//!   may fail with `DeviceBusy`: a transient answer, which the core treats as busy (no backoff
//!   for capture), never as a missing device.
//!
//! How Windows/Linux would do this: cpal over WASAPI / ALSA-PipeWire behind the same adapter
//! shape (OS thread + ring + chunker); permission is a no-op `Granted` on Linux and the
//! privacy toggle on Windows. No port change expected.

use crate::{Support, events::EventStream};
use std::{fmt, future::Future, num::NonZeroUsize, pin::Pin, time::Duration};

/// What the device calls return: a boxed future that never blocks the thread polling it.
pub type AudioFuture<T> = Pin<Box<dyn Future<Output = T> + Send + 'static>>;

/// Upper bound for an `AudioSource::open` / `AudioSink::open` future to resolve (the macOS
/// adapter's stream-start deadline).
pub const OPEN_MAX: Duration = Duration::from_secs(5);
/// Upper bound for an `ActiveCapture::close` / `ActivePlayback::close` future to resolve (the
/// macOS adapter's device-thread join deadline).
pub const CLOSE_MAX: Duration = Duration::from_secs(1);

/// The open result of a capture: its handle and its chunk stream.
pub type OpenedCapture = (Box<dyn ActiveCapture>, EventStream<AudioChunk>);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AudioFormat {
    pub sample_rate_hz: u32,
    pub channels: u16,
}

impl AudioFormat {
    pub const fn mono(sample_rate_hz: u32) -> Self {
        Self {
            sample_rate_hz,
            channels: 1,
        }
    }
}

/// Microphone permission as the OS reports it. Querying it must never prompt.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum MicPermission {
    Granted,
    Denied,
    /// Also the default: "not known yet" fails closed (`open` refuses it).
    #[default]
    NotDetermined,
    Restricted,
    /// ONLY for a platform with no permission model (Linux), where `open` may proceed. An
    /// adapter on a platform that has one (`permission_query` available) maps any status it
    /// cannot read to `NotDetermined`, never to `Unknown`: `Unknown` lets `open` touch the
    /// device, which on macOS would make the OS prompt behind the core's consent point.
    Unknown,
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum AudioError {
    #[error("not supported by this adapter: {0}")]
    Unsupported(&'static str),
    #[error("permission denied")]
    PermissionDenied,
    #[error("no device")]
    NoDevice,
    #[error("device busy")]
    DeviceBusy,
    #[error("format not supported: {0:?}")]
    FormatUnsupported(AudioFormat),
    #[error("audio backend failure")]
    Backend(#[source] Box<dyn std::error::Error + Send + Sync>),
}

/// One chunk of captured audio: mono f32 in [-1, 1] at the capture's `format().sample_rate_hz`.
#[derive(Clone, PartialEq)]
pub struct AudioChunk {
    pub samples: Vec<f32>,
}

/// Never print captured audio (fogar-secure-rust CAP/LOG): only its size.
impl fmt::Debug for AudioChunk {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "AudioChunk({} samples)", self.samples.len())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub struct AudioSourceCaps {
    pub capture: Support,
    pub permission_query: Support,
    /// The adapter can ask the OS for the microphone permission (macOS TCC prompt).
    pub permission_request: Support,
}

impl AudioSourceCaps {
    pub const NONE: Self = Self {
        capture: Support::Unsupported,
        permission_query: Support::Unsupported,
        permission_request: Support::Unsupported,
    };
}

/// A running capture. Closing or dropping it stops the device and ends the chunk stream (module
/// docs: `close` waits for the stop, a drop only signals it and never blocks).
pub trait ActiveCapture: Send + fmt::Debug + 'static {
    /// Format of the chunks delivered on the stream (mono). Stable for the capture's lifetime.
    fn format(&self) -> AudioFormat;
    /// Stops the device; resolves once it is stopped, within [`CLOSE_MAX`]. Never blocks.
    fn close(self: Box<Self>) -> AudioFuture<()>;
}

pub trait AudioSource: Send + Sync + 'static {
    /// Stable for the adapter's lifetime. Cheap.
    fn capabilities(&self) -> AudioSourceCaps;
    /// Never prompts. `Unknown` when the platform has no permission model.
    fn mic_permission(&self) -> MicPermission;
    /// Starts capture; the future resolves within [`OPEN_MAX`] and never blocks (module docs).
    /// Dropping it before it resolves abandons the open (the device never stays on). Chunks arrive on the returned bounded stream (`capacity` chunks). When the
    /// core lags, the adapter drops the newest chunk and counts it (`EventStream::dropped`).
    /// Errors: `Unsupported` if `capture` is Unsupported, `NoDevice`, ... and `PermissionDenied`
    /// whenever `mic_permission()` is `Denied`, `Restricted` or `NotDetermined`, WITHOUT touching
    /// the device: opening the device with an undecided permission would make the OS prompt on
    /// its own, bypassing the core's single consent point (spec S2). Only `Granted`, and
    /// `Unknown` on an adapter whose `permission_query` is Unsupported (no permission model),
    /// may open. The permission is read when `open` is CALLED, before the future exists. The
    /// adapter never prompts from its constructor, `capabilities()`,
    /// `mic_permission()` or anything but `request_mic_permission`.
    fn open(&self, capacity: NonZeroUsize) -> AudioFuture<Result<OpenedCapture, AudioError>>;
    /// Asks the OS for the microphone permission (may show the system prompt). Never blocks:
    /// exactly one `MicPermission` arrives on the returned stream, after which the adapter drops
    /// its end (the stream then yields `None`). When the permission is already decided it is
    /// delivered at once without prompting. Dropping the stream before the answer is safe.
    /// Only the core's capture gate (`fogar-core/src/capture.rs`) calls it, and only on the
    /// person's explicit `RequestMicPermission` (archtest R13; no other crate may call it).
    /// Errors: `Unsupported` when `permission_request` is Unsupported.
    fn request_mic_permission(&self) -> Result<EventStream<MicPermission>, AudioError> {
        Err(AudioError::Unsupported("permission request"))
    }
}

const _: Option<&dyn AudioSource> = None;
const _: Option<&dyn ActiveCapture> = None;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub struct AudioSinkCaps {
    pub playback: Support,
    /// `ActivePlayback::is_alive` reports the output's real health (issue #25). When
    /// Unsupported, `is_alive` is the default `true` and the core cannot detect a dead output.
    pub health: Support,
}

impl AudioSinkCaps {
    pub const NONE: Self = Self {
        playback: Support::Unsupported,
        health: Support::Unsupported,
    };
}

/// An open output stream. Closing or dropping it closes the device (release it when idle:
/// energy; module docs: `close` waits for the stop, a drop only signals it and never blocks).
pub trait ActivePlayback: Send + fmt::Debug + 'static {
    fn format(&self) -> AudioFormat;
    /// Closes the device; resolves once it is closed, within [`CLOSE_MAX`]. Never blocks.
    fn close(self: Box<Self>) -> AudioFuture<()>;
    /// Non-blocking. Queues as many samples as fit into the adapter's bounded buffer and returns
    /// how many were accepted; the caller counts the rest as dropped. Never waits.
    fn write(&mut self, pcm: &[i16]) -> usize;
    /// Barge-in: discard everything queued and go silent immediately.
    fn stop(&mut self);
    /// Samples queued but not yet played (used to decide when to close an idle device).
    fn queued_samples(&self) -> usize;
    /// Health (issue #25). `false` once this output will never play again (fatal device error,
    /// device gone, callbacks stopped): a dead playback accepts nothing (`write` returns 0) and
    /// reports nothing queued, and it does NOT recover by itself. The core then closes it and
    /// opens a new one with backoff. Once `false` it stays `false` for this
    /// handle. Cheap and non-blocking: the core may call it before every `write`.
    /// Default `true`, matching `AudioSinkCaps::health` = Unsupported.
    fn is_alive(&self) -> bool {
        true
    }
}

pub trait AudioSink: Send + Sync + 'static {
    fn capabilities(&self) -> AudioSinkCaps;
    /// Opens the output at `format` (slice 0 always asks for 24 kHz mono, the TTS format).
    /// The future resolves within [`OPEN_MAX`] and never blocks; dropping it before it
    /// resolves abandons the open (module docs). A fresh playback is alive (`is_alive()`).
    fn open(&self, format: AudioFormat)
    -> AudioFuture<Result<Box<dyn ActivePlayback>, AudioError>>;
}

const _: Option<&dyn AudioSink> = None;
const _: Option<&dyn ActivePlayback> = None;
