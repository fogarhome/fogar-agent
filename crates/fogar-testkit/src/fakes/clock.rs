use fogar_ports::clock::{Clock, Mono, SuspendBehavior};
use std::{
    sync::atomic::{AtomicU64, Ordering},
    time::Duration,
};
use tokio::time::Instant;

/// Clock over tokio time: real time normally, virtual time under `start_paused = true`
/// (auto-advance when every task is idle), so days of timers run in milliseconds.
#[derive(Debug, Clone, Copy)]
pub struct TestClock {
    epoch: Instant,
    /// Wall time slept (`suspend`). Leaked (8 bytes per clock, tests only) so the clock stays
    /// `Copy`.
    slept_ms: &'static AtomicU64,
}

/// Wall time when a [`TestClock`] and the mock gateway start: 2026-12-25T18:00:00Z.
pub const WALL_BASE_MS: u64 = 1_798_221_600_000;

impl TestClock {
    /// Must be created inside a runtime when time is paused.
    pub fn new() -> Self {
        Self {
            epoch: Instant::now(),
            slept_ms: Box::leak(Box::default()),
        }
    }

    /// The machine slept `d`: wall time moves on, monotonic time (and every timer) does not.
    pub fn suspend(&self, d: Duration) {
        let ms = u64::try_from(d.as_millis()).unwrap_or(u64::MAX);
        self.slept_ms.fetch_add(ms, Ordering::Relaxed);
    }
}

impl Default for TestClock {
    fn default() -> Self {
        Self::new()
    }
}

impl Clock for TestClock {
    fn suspend_behavior(&self) -> SuspendBehavior {
        SuspendBehavior::Virtual
    }
    fn now(&self) -> Mono {
        Mono(Instant::now().saturating_duration_since(self.epoch))
    }
    fn unix_ms(&self) -> u64 {
        let ran = u64::try_from(self.now().0.as_millis()).unwrap_or(u64::MAX);
        WALL_BASE_MS + ran + self.slept_ms.load(Ordering::Relaxed)
    }
    async fn sleep(&self, d: Duration) {
        tokio::time::sleep(d).await;
    }
    async fn sleep_until(&self, deadline: Mono) {
        tokio::time::sleep_until(self.epoch + deadline.0).await;
    }
}
