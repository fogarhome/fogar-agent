//! The thread that owns one open device (OS-free; the device code is the `body`).
//!
//! - [`spawn`] is async (issue #31): it awaits, without blocking the polling thread, at most a
//!   deadline for the body to report ready. If it gives up, or its future is DROPPED before the
//!   body is ready (the core abandoned the open), the body checks [`Ctx::starting`] right before
//!   starting the device, so the microphone is never switched on after `open` gave up.
//! - [`Worker::close`] signals stop and awaits the thread's end within [`JOIN_DEADLINE`].
//!   Dropping the [`Worker`] instead only signals stop and never blocks. A thread nobody waited
//!   for to the end (a drop, or a close past its deadline) is detached and counted.
//! - Every thread nobody waits for any more (abandoned open, including one hung in `play()`, or a
//!   detached worker) is ORPHANED: it counts as in flight for its direction until its [`Ctx`] is
//!   dropped (the thread really ends). While any is in flight, `open` fails at once with
//!   `DeviceBusy` (counted), so stuck threads and streams stay bounded to one per direction.

use super::dsp::COUNTERS;
use fogar_ports::audio::AudioError;
use std::{
    sync::{
        Arc,
        atomic::{AtomicU8, AtomicU32, Ordering},
        mpsc,
    },
    thread,
    time::Duration,
};
use tokio::sync::{mpsc as async_mpsc, oneshot};

/// Deadline for building and starting a stream.
pub(crate) const OPEN_DEADLINE: Duration = Duration::from_secs(5);
/// Deadline for the device thread to stop when its handle is dropped.
pub(crate) const JOIN_DEADLINE: Duration = Duration::from_secs(1);
// The port promises the open/close futures resolve within these bounds (issue #31).
const _: () = assert!(OPEN_DEADLINE.as_nanos() <= fogar_ports::audio::OPEN_MAX.as_nanos());
const _: () = assert!(JOIN_DEADLINE.as_nanos() <= fogar_ports::audio::CLOSE_MAX.as_nanos());

/// One per direction (input, output): abandoned builds still inside the OS.
#[derive(Debug)]
pub(crate) struct Direction {
    in_flight: AtomicU32,
}

impl Direction {
    pub(crate) const fn new() -> Self {
        Self {
            in_flight: AtomicU32::new(0),
        }
    }
    #[cfg(test)]
    fn in_flight(&self) -> u32 {
        self.in_flight.load(Ordering::Acquire)
    }
}

pub(crate) static INPUT: Direction = Direction::new();
pub(crate) static OUTPUT: Direction = Direction::new();

const RUNNING: u8 = 0;
const BUILT: u8 = 1;
const STARTING: u8 = 2;
const ABANDONED: u8 = 3;

/// Ownership of a device thread: someone still waits for it, nobody does, or it ended.
const OWNED: u8 = 0;
const ORPHANED: u8 = 1;
const FINISHED: u8 = 2;

/// Owner side: give up on the thread. Counted BEFORE the swap, so the thread can never
/// decrement first; undone at once if the thread already finished.
fn orphan(owner: &AtomicU8, dir: &Direction) {
    dir.in_flight.fetch_add(1, Ordering::AcqRel);
    if owner
        .compare_exchange(OWNED, ORPHANED, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        dir.in_flight.fetch_sub(1, Ordering::AcqRel);
    }
}

/// What the device thread gets: the phase protocol, the ready channel and the stop signal.
pub(crate) struct Ctx<R> {
    phase: Arc<AtomicU8>,
    owner: Arc<AtomicU8>,
    dir: &'static Direction,
    /// Capacity 1, one message at most: `try_send` never blocks the device thread.
    ready: async_mpsc::Sender<Result<R, AudioError>>,
    /// Disconnected (or a message) = the handle was dropped: stop.
    pub(crate) stop: mpsc::Receiver<()>,
    /// Dropped when the thread ends: tells the `Worker` it can join without blocking.
    _done: oneshot::Sender<()>,
}

/// The thread really ends here (the body returned or consumed its `Ctx`): if it was orphaned,
/// it stops counting as in flight.
impl<R> Drop for Ctx<R> {
    fn drop(&mut self) {
        if self.owner.swap(FINISHED, Ordering::AcqRel) == ORPHANED {
            self.dir.in_flight.fetch_sub(1, Ordering::AcqRel);
        }
    }
}

impl<R> Ctx<R> {
    /// `false`: `open` gave up while the build was inside the OS.
    fn leave_running(&self, to: u8) -> bool {
        match self
            .phase
            .compare_exchange(RUNNING, to, Ordering::AcqRel, Ordering::Acquire)
        {
            Ok(_) => true,
            Err(seen) => {
                debug_assert_eq!(seen, ABANDONED, "only `open` moves the phase off RUNNING");
                false
            }
        }
    }

    /// The build failed: report it (if anyone still waits). Always call on the error path.
    pub(crate) fn fail(self, e: AudioError) {
        if self.leave_running(BUILT) {
            let _ = self.ready.try_send(Err(e));
        }
    }

    /// The stream is built, not started. `false`: `open` already gave up, drop the stream and
    /// return WITHOUT starting it.
    pub(crate) fn built(&self) -> bool {
        self.leave_running(BUILT)
    }

    /// Right before starting the device. `false`: abandoned meanwhile, do not start.
    pub(crate) fn starting(&self) -> bool {
        self.phase
            .compare_exchange(BUILT, STARTING, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
    }

    /// Starting the device failed (after [`Ctx::starting`]): report it to `open`.
    pub(crate) fn start_failed(self, e: AudioError) {
        let _ = self.ready.try_send(Err(e));
    }

    /// Device started: hand `r` to `open`. `false`: nobody waits any more, stop now.
    pub(crate) fn ready(&self, r: R) -> bool {
        self.ready.try_send(Ok(r)).is_ok()
    }
}

/// Owns the device thread. [`Worker::close`] stops the device and awaits the thread (within
/// [`JOIN_DEADLINE`]); dropping it only signals stop (never blocks).
#[derive(Debug)]
pub(crate) struct Worker {
    owner: Arc<AtomicU8>,
    dir: &'static Direction,
    stop: Option<mpsc::SyncSender<()>>,
    done: oneshot::Receiver<()>,
    thread: Option<thread::JoinHandle<()>>,
}

impl Worker {
    /// Signals stop and awaits the thread's end, at most [`JOIN_DEADLINE`]; past it the thread
    /// is detached (and counted) like on a drop. Never blocks the polling thread.
    pub(crate) async fn close(mut self) {
        drop(self.stop.take());
        let _ = tokio::time::timeout(JOIN_DEADLINE, &mut self.done).await;
        // `Drop` now lets the ended thread exit, or detaches one that did not stop in time.
    }

    /// Never blocks, never joins: signals stop and lets the thread go. One that still holds its
    /// `Ctx` is detached and counted: it ends on its own once the OS call returns, and keeps
    /// the direction in flight until then. One whose `Ctx` is gone has made its last device
    /// call (bodies drop the stream before the `Ctx`) and only has to exit.
    fn let_go(&mut self) {
        drop(self.stop.take());
        let Some(t) = self.thread.take() else { return };
        if matches!(
            self.done.try_recv(),
            Err(oneshot::error::TryRecvError::Empty)
        ) {
            COUNTERS.threads_detached.fetch_add(1, Ordering::Relaxed);
            orphan(&self.owner, self.dir);
        }
        drop(t);
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.let_go();
    }
}

/// An open in progress. Dropped before [`Pending::keep`] (deadline, error, or the open future
/// itself dropped by its caller), it abandons the thread: the device is never started from now
/// on (checked in `built`/`starting`), and unless the thread already ended it is orphaned and
/// stays in flight until it ends, wherever it is stuck (build, `play()`, or about to report).
struct Pending {
    phase: Arc<AtomicU8>,
    worker: Option<Worker>,
}

impl Pending {
    fn keep(mut self) -> Option<Worker> {
        self.worker.take()
    }
}

impl Drop for Pending {
    fn drop(&mut self) {
        if let Some(w) = self.worker.take() {
            self.phase.swap(ABANDONED, Ordering::AcqRel);
            drop(w);
        }
    }
}

/// Spawns the device thread running `body` and awaits up to `deadline` for it to be ready.
/// Cancel-safe: dropping the future abandons the open (see [`Pending`]).
pub(crate) async fn spawn<R, F>(
    name: &str,
    dir: &'static Direction,
    deadline: Duration,
    body: F,
) -> Result<(Worker, R), AudioError>
where
    R: Send + 'static,
    F: FnOnce(Ctx<R>) + Send + 'static,
{
    if dir.in_flight.load(Ordering::Acquire) > 0 {
        COUNTERS
            .opens_refused_in_flight
            .fetch_add(1, Ordering::Relaxed);
        return Err(AudioError::DeviceBusy);
    }
    let phase = Arc::new(AtomicU8::new(RUNNING));
    let owner = Arc::new(AtomicU8::new(OWNED));
    let (ready_tx, mut ready_rx) = async_mpsc::channel(1);
    let (stop_tx, stop_rx) = mpsc::sync_channel(1);
    let (done_tx, done_rx) = oneshot::channel();
    let ctx = Ctx {
        phase: phase.clone(),
        owner: owner.clone(),
        dir,
        ready: ready_tx,
        stop: stop_rx,
        _done: done_tx,
    };
    let thread = thread::Builder::new()
        .name(name.into())
        .spawn(move || body(ctx))
        .map_err(|e| AudioError::Backend(Box::new(e)))?;
    let pending = Pending {
        phase,
        worker: Some(Worker {
            owner,
            dir,
            stop: Some(stop_tx),
            done: done_rx,
            thread: Some(thread),
        }),
    };
    // One deadline for the whole open, the wait for a failed thread included (port `OPEN_MAX`).
    let end = tokio::time::Instant::now() + deadline;
    let reported = tokio::time::timeout_at(end, ready_rx.recv()).await;
    let (err, worker) = match reported {
        Ok(Some(Ok(r))) => {
            let Some(worker) = pending.keep() else {
                return Err(AudioError::Backend("audio worker lost".into()));
            };
            return Ok((worker, r));
        }
        // `pending` drops: abandoned, never started.
        Err(_) => {
            return Err(AudioError::Backend(
                "opening the audio device timed out".into(),
            ));
        }
        // The thread reported (or ended) without a device: let it finish (bounded) so the
        // direction is free for the next open.
        Ok(Some(Err(e))) => (e, pending.keep()),
        Ok(None) => (
            AudioError::Backend("the audio thread ended unexpectedly".into()),
            pending.keep(),
        ),
    };
    if let Some(w) = worker {
        // Out of time: dropped instead (never blocks; detached if it had not ended).
        let _ = tokio::time::timeout_at(end, w.close()).await;
    }
    Err(err)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        sync::atomic::AtomicBool,
        time::{Duration as D, Instant},
    };

    const SHORT: D = D::from_millis(100);

    /// The in-flight mark clears only once the orphaned thread has really ended.
    async fn wait_in_flight(dir: &Direction, want: u32) {
        let t0 = Instant::now();
        while dir.in_flight() != want {
            assert!(
                t0.elapsed() < D::from_secs(5),
                "in_flight stuck at {}",
                dir.in_flight()
            );
            tokio::time::sleep(D::from_millis(5)).await;
        }
    }

    #[tokio::test]
    async fn ready_then_close_joins() {
        static DIR: Direction = Direction::new();
        let stopped = Arc::new(AtomicBool::new(false));
        let s = stopped.clone();
        let (w, v) = spawn("t-ok", &DIR, SHORT, move |ctx: Ctx<u32>| {
            assert!(ctx.built() && ctx.starting());
            assert!(ctx.ready(7));
            let _ = ctx.stop.recv();
            s.store(true, Ordering::SeqCst);
        })
        .await
        .unwrap();
        assert_eq!(v, 7);
        w.close().await;
        assert!(
            stopped.load(Ordering::SeqCst),
            "close returned before the thread stopped"
        );
        assert_eq!(DIR.in_flight(), 0);
    }

    #[tokio::test]
    async fn build_error_is_returned_and_frees_the_direction() {
        static DIR: Direction = Direction::new();
        let r = spawn("t-err", &DIR, SHORT, |ctx: Ctx<()>| {
            ctx.fail(AudioError::NoDevice)
        })
        .await;
        assert!(matches!(r, Err(AudioError::NoDevice)));
        assert_eq!(DIR.in_flight(), 0);
    }

    /// The build blocks past the deadline: `open` fails, the next open is refused at once while
    /// the build is still in flight, the device is never started, and once the build returns
    /// opening works again.
    #[tokio::test]
    async fn abandoned_build_blocks_reopen_and_never_starts_the_device() {
        static DIR: Direction = Direction::new();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let started = Arc::new(AtomicBool::new(false));
        let st = started.clone();
        let (gone_tx, gone_rx) = mpsc::channel::<bool>();
        let r = spawn("t-slow", &DIR, SHORT, move |ctx: Ctx<()>| {
            let _ = release_rx.recv(); // "inside CoreAudio"
            let built = ctx.built();
            if built && ctx.starting() {
                st.store(true, Ordering::SeqCst);
            }
            let _ = gone_tx.send(built);
        })
        .await;
        assert!(matches!(r, Err(AudioError::Backend(_))));
        assert_eq!(DIR.in_flight(), 1);
        let refused_before = COUNTERS.opens_refused_in_flight.load(Ordering::Relaxed);
        let t0 = Instant::now();
        let again = spawn("t-again", &DIR, SHORT, |ctx: Ctx<()>| {
            let _ = ctx.ready(());
        })
        .await;
        assert!(matches!(again, Err(AudioError::DeviceBusy)));
        assert!(t0.elapsed() < SHORT, "refused at once");
        assert!(COUNTERS.opens_refused_in_flight.load(Ordering::Relaxed) > refused_before);
        release_tx.send(()).unwrap();
        assert_eq!(gone_rx.recv_timeout(D::from_secs(2)), Ok(false));
        assert!(
            !started.load(Ordering::SeqCst),
            "device started after open failed"
        );
        wait_in_flight(&DIR, 0).await;
        let ok = spawn("t-after", &DIR, SHORT, |ctx: Ctx<()>| {
            assert!(ctx.built() && ctx.starting());
            let _ = ctx.ready(());
            let _ = ctx.stop.recv();
        })
        .await;
        assert!(ok.is_ok());
    }

    /// Issue #31: the caller drops the open future while the build is inside the OS (the core
    /// abandoned the take): the device is never started and the thread stays in flight until
    /// it ends.
    #[tokio::test]
    async fn a_dropped_open_future_never_starts_the_device() {
        static DIR: Direction = Direction::new();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let (res_tx, res_rx) = mpsc::channel::<bool>();
        let open = spawn("t-cancel", &DIR, D::from_secs(5), move |ctx: Ctx<()>| {
            let _ = release_rx.recv();
            let _ = res_tx.send(ctx.built() && ctx.starting());
        });
        let t0 = Instant::now();
        assert!(
            tokio::time::timeout(SHORT, open).await.is_err(),
            "still opening"
        );
        assert!(t0.elapsed() < D::from_secs(1), "dropping the open blocked");
        assert_eq!(DIR.in_flight(), 1);
        release_tx.send(()).unwrap();
        assert_eq!(res_rx.recv_timeout(D::from_secs(2)), Ok(false));
        wait_in_flight(&DIR, 0).await;
    }

    /// Timed out after the build but before starting: never started, in flight until it ends.
    #[tokio::test]
    async fn abandoned_between_build_and_start_never_starts() {
        static DIR: Direction = Direction::new();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let (res_tx, res_rx) = mpsc::channel::<bool>();
        let r = spawn("t-mid", &DIR, SHORT, move |ctx: Ctx<()>| {
            assert!(ctx.built());
            let _ = release_rx.recv();
            let _ = res_tx.send(ctx.starting());
        })
        .await;
        assert!(r.is_err());
        assert_eq!(DIR.in_flight(), 1);
        release_tx.send(()).unwrap();
        assert_eq!(res_rx.recv_timeout(D::from_secs(2)), Ok(false));
        wait_in_flight(&DIR, 0).await;
    }

    /// Hung inside `play()` (phase STARTING) when `open` gives up: stays in flight, so no second
    /// stream can pile up, until it really ends.
    #[tokio::test]
    async fn a_hang_in_play_keeps_the_direction_in_flight() {
        static DIR: Direction = Direction::new();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let r = spawn("t-play", &DIR, SHORT, move |ctx: Ctx<()>| {
            assert!(ctx.built() && ctx.starting());
            let _ = release_rx.recv(); // "stuck in play()"
            let _ = ctx.ready(());
        })
        .await;
        assert!(r.is_err());
        assert_eq!(DIR.in_flight(), 1);
        assert!(matches!(
            spawn("t-2", &DIR, SHORT, |ctx: Ctx<()>| {
                let _ = ctx.ready(());
            })
            .await,
            Err(AudioError::DeviceBusy)
        ));
        release_tx.send(()).unwrap();
        wait_in_flight(&DIR, 0).await;
    }

    /// A close waits at most `JOIN_DEADLINE` for a thread that ignores stop, then detaches it
    /// (counted); it keeps the direction in flight until it ends.
    #[tokio::test]
    async fn a_thread_that_does_not_stop_is_detached_and_counted() {
        static DIR: Direction = Direction::new();
        let before = COUNTERS.threads_detached.load(Ordering::Relaxed);
        let (w, ()) = spawn("t-stuck", &DIR, SHORT, |ctx: Ctx<()>| {
            assert!(ctx.built() && ctx.starting());
            let _ = ctx.ready(());
            thread::sleep(D::from_millis(3_000)); // ignores stop
        })
        .await
        .unwrap();
        let t0 = Instant::now();
        w.close().await;
        let took = t0.elapsed();
        // Returns at the 1 s deadline, well before the thread's 3 s (loaded CI runners: margin).
        assert!(
            took >= JOIN_DEADLINE && took < D::from_millis(2_500),
            "{took:?}"
        );
        assert!(COUNTERS.threads_detached.load(Ordering::Relaxed) > before);
        assert_eq!(DIR.in_flight(), 1);
        assert!(matches!(
            spawn("t-3", &DIR, SHORT, |ctx: Ctx<()>| {
                let _ = ctx.ready(());
            })
            .await,
            Err(AudioError::DeviceBusy)
        ));
        wait_in_flight(&DIR, 0).await;
    }

    /// Issue #31: dropping a running worker never blocks; the thread stops on its own and the
    /// direction is free once it has.
    #[tokio::test]
    async fn dropping_a_worker_never_blocks() {
        static DIR: Direction = Direction::new();
        let (w, ()) = spawn("t-drop", &DIR, SHORT, |ctx: Ctx<()>| {
            assert!(ctx.built() && ctx.starting());
            let _ = ctx.ready(());
            let _ = ctx.stop.recv();
            thread::sleep(D::from_millis(200)); // a slow teardown
        })
        .await
        .unwrap();
        let t0 = Instant::now();
        drop(w);
        assert!(t0.elapsed() < D::from_millis(100), "the drop blocked");
        assert_eq!(DIR.in_flight(), 1);
        wait_in_flight(&DIR, 0).await;
    }
}
