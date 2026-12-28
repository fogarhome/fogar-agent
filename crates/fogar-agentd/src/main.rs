//! fogar-agentd: composition root. Builds the platform adapters (the only `cfg(target_os)` wiring
//! in the workspace besides adapter crates), installs the crash hook and the crash-loop breaker,
//! runs the engine on a dedicated runtime thread, and performs the ordered SIGTERM shutdown.
//!
//! Usage:
//!   fogar-agentd run [--gateway ws://127.0.0.1:8004/ws/stream] [--agent NAME] [--state-dir DIR]
//!                    [--keepalive-secs N] [--no-ipc]
//!   fogar-agentd store-key [--state-dir DIR]      (reads a gateway device token from stdin)
//!
//! Signing in normally happens from the app over the IPC (the account lives in the secret
//! store). `store-key` + `run --gateway` is the slice-0 development path: at start the stored
//! token becomes the account for that address, unless one exists already.
#![forbid(unsafe_code)] // OS calls go through adapters or rustix's safe wrappers (review sec#7)

// IPC-4: the uid-only pairing opt-in must never reach an optimized (release) build.
#[cfg(all(feature = "dev-uid-pairing", not(debug_assertions)))]
compile_error!("the dev-uid-pairing feature is for development builds only");
// Signing in over loopback hands the password to whoever listens on 127.0.0.1 (another user).
#[cfg(all(feature = "dev-login-over-loopback", not(debug_assertions)))]
compile_error!("the dev-login-over-loopback feature is for development builds only");

mod cli;
mod crash;
#[cfg(any(target_os = "macos", test))]
mod instance;
mod ledger;
mod logfile;
mod state_dir;
mod status_log;

std::cfg_select! {
    target_os = "linux" => {
        mod platform_linux;
        use platform_linux as platform;
    }
    target_os = "macos" => {
        mod platform_macos;
        use platform_macos as platform;
    }
    _ => {
        compile_error!("fogar-agentd has no platform adapters for this OS yet (roadmap S8)");
    }
}

use fogar_core::{Agent, AgentPorts, LinkState, crashloop};
use fogar_host::{HttpConfig, HttpGateway, PrngRandom, TokioClock, WsConfig, WsGatewayLink};
use fogar_ports::{
    gateway::{GatewayAddr, Scheme},
    power::WorkClass,
    secrets::{SecretKey, SecretString},
};
use logfile::log;
use std::{
    io::Read,
    process::ExitCode,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

/// Below launchd's ExitTimeOut (fogar-longrun-reliability: aim < 5 s).
const SHUTDOWN_BUDGET: Duration = Duration::from_secs(4);
/// Uptime after which this boot counts as stable for the crash-loop breaker.
const STABLE_AFTER: Duration = Duration::from_secs(600);
/// At most `STATUS_LOG_BURST` link status lines per `STATUS_LOG_WINDOW` on stderr.
const STATUS_LOG_WINDOW: Duration = Duration::from_secs(60);
const STATUS_LOG_BURST: u32 = 20;
/// At most `FAIL_LOG_BURST` failed-call lines per `STATUS_LOG_WINDOW` (their own budget).
const FAIL_LOG_BURST: u32 = 5;
/// The OS-thread watchdog aborts if the runtime heartbeat is older than this.
const WATCHDOG_STALE: Duration = Duration::from_secs(60);

fn main() -> ExitCode {
    // Before anything holds the client key (review sec#7).
    if let Err(e) = state_dir::disable_core_dumps() {
        log!("could not disable core dumps: {e}");
    }
    let cmd = match cli::parse(std::env::args().skip(1)) {
        Ok(c) => c,
        Err(msg) => {
            log!("{msg}\n{}", cli::USAGE);
            return ExitCode::from(64);
        }
    };
    match cmd {
        cli::Command::StoreKey { state_dir } => match private_state_dir(state_dir) {
            Ok(dir) => store_key(&dir),
            Err(code) => code,
        },
        cli::Command::Run(opts) => run(opts),
    }
}

/// The code of the newest message of mine that failed in the open conversation, or `-` (a list or
/// history call failed). Never its text.
fn failed_code(health: &fogar_core::HealthProbe) -> String {
    health
        .conversation()
        .entries
        .iter()
        .rev()
        .find_map(|e| match e {
            fogar_ports::ipc::ViewEntry::Message(m)
                if m.mine && m.state == fogar_ports::ipc::MessageState::Failed =>
            {
                Some(m.error_code.clone().unwrap_or_default())
            }
            _ => None,
        })
        // A gateway code: kept to a short token, so it can never forge a line.
        .map_or_else(
            || "-".to_owned(),
            |c| {
                c.chars()
                    .filter(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '_' | '-' | '.'))
                    .take(40)
                    .collect()
            },
        )
}

/// Resolves and validates the state directory before anything touches it (review sec#1). A bad
/// state dir is a configuration error (EX_CONFIG), reported before the boot ledger exists, so it
/// is never counted as a crash.
fn private_state_dir(explicit: Option<std::path::PathBuf>) -> Result<std::path::PathBuf, ExitCode> {
    let Some(dir) = explicit.or_else(platform::default_state_dir) else {
        log!(
            "no state directory: HOME (or XDG_STATE_HOME) is unset or relative; \
             pass --state-dir DIR (there is no shared /tmp fallback)"
        );
        return Err(ExitCode::from(78));
    };
    if let Err(e) = state_dir::ensure_private_dir(&dir) {
        log!(
            "state directory {} is not a private directory owned by this user: {e}",
            dir.display()
        );
        return Err(ExitCode::from(78));
    }
    Ok(dir)
}

fn store_key(state_dir: &std::path::Path) -> ExitCode {
    // Zeroized on drop (review sec#7, SEC-2); the SecretString below zeroizes its own copy.
    let mut key = zeroize::Zeroizing::new(String::new());
    if std::io::stdin().read_to_string(&mut key).is_err() || key.trim().is_empty() {
        log!("expected a gateway device token on stdin");
        return ExitCode::from(64);
    }
    let store = match platform::secret_store(state_dir) {
        Ok(s) => s,
        Err(e) => {
            log!("secret store unavailable: {e}");
            return ExitCode::from(74);
        }
    };
    match store.put(
        SecretKey::GatewayClientKey,
        SecretString::from(key.trim().to_owned()),
    ) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            log!("could not store the key: {e}");
            ExitCode::from(74)
        }
    }
}

fn run(opts: cli::RunOpts) -> ExitCode {
    // Under launchd stderr goes nowhere: first of all, to the agent's own log file.
    if let Some(dir) = platform::log_dir()
        && let Err(e) = logfile::stderr_to(&dir)
    {
        log!(
            "no log file in {} ({e}); stderr stays as launchd gave it",
            dir.display()
        );
    }
    // Validate configuration before the boot ledger records a start: a usage error is not a crash.
    let gateway = match opts.gateway.as_deref().map(GatewayAddr::parse).transpose() {
        Ok(a) => a,
        Err(e) => {
            log!("{e}");
            return ExitCode::from(64);
        }
    };
    if let Some(gateway) = &gateway {
        if let Err(e) = WsConfig::check(gateway) {
            log!("{e}");
            return ExitCode::from(64);
        }
        // Review sec#3: clear text is never silent. Option B (NV-1): the link carries the
        // account token, so plain ws:// connects only to loopback or the tailnet (WireGuard
        // encrypts it); a LAN address is refused before any byte is sent.
        if gateway.scheme() == Scheme::Plain {
            log!(
                "WARNING: the gateway link is UNENCRYPTED ws:// (loopback/tailnet \
                 only; a LAN address is refused because the token would travel in clear, and a \
                 tailnet one unless Tailscale lists it as another machine of yours). Use \
                 wss:// for TLS (ADR-0006 item 4)."
            );
        }
    }
    let state_dir = match private_state_dir(opts.state_dir.clone()) {
        Ok(d) => d,
        Err(code) => return code,
    };
    crash::install_hook(&state_dir);
    let ledger = ledger::Ledger::new(&state_dir);

    // One runtime thread (current_thread: lowest idle cost, fogar-energy-budget). The main thread
    // only waits; on macOS it becomes the CFRunLoop thread when Apple frameworks need it (S2/S4).
    let rt_ledger = ledger.clone();
    let rt_thread = std::thread::Builder::new()
        .name("fogar-rt".into())
        .spawn(move || {
            let power = platform::power_policy();
            let _ = power.apply_process_baseline();
            let _ = power.apply_current_thread(WorkClass::Control);
            let rt = match tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                Ok(rt) => rt,
                Err(e) => {
                    log!("runtime: {e}");
                    return None;
                }
            };
            let stopped = rt.block_on(async move {
                // Review code#7b: the SIGTERM/SIGINT handlers are installed BEFORE this boot is
                // recorded as `start` (and before the platform adapters and the engine are
                // built), so any stop after the `start` line is an ordinary stop, not a crash.
                // A signal before this point kills the process before `start` is written, which
                // the breaker does not count either.
                let (stop, armed) = StopSignal::install();
                let boot = rt_ledger.begin_boot(&armed);
                log!("boot mode {}", boot.label());
                serve(opts, state_dir, gateway, boot, stop).await
            });
            // A stuck blocking task must not hold the exit (fogar-longrun shutdown step 4).
            rt.shutdown_timeout(Duration::from_secs(1));
            Some(stopped)
        });
    let stopped = match rt_thread {
        Ok(h) => h.join().ok().flatten(),
        Err(e) => {
            log!("cannot start runtime thread: {e}");
            None
        }
    };
    if let Some(r) = stopped.as_ref().and_then(|s| s.report).filter(|r| !r.clean) {
        log!("shutdown overran its budget (not a crash): {r:?}");
    }
    if records_clean(stopped.as_ref()) {
        ledger.mark_clean();
    }
    // Exit 0 even after an unclean stop: a non-zero exit after SIGTERM would make launchd/systemd
    // restart a process that was asked to stop. The ledger keeps the truth.
    ExitCode::SUCCESS
}

/// Review code#2: a stop asked for by a signal is an ordinary stop for the crash-loop breaker,
/// even if a shutdown phase overran its deadline (the overrun is reported, not counted as a
/// crash). Only a runtime thread that did not come back (panic, could not start) is unclean.
fn records_clean(stopped: Option<&Stopped>) -> bool {
    stopped.is_some()
}

/// Proof that the stop-signal handlers were installed; `Ledger::begin_boot` requires it, so the
/// boot cannot be recorded as `start` before them (review code#7b, round-2 F6: a test of the
/// order through the binary cannot see a microsecond window; the type system can).
pub(crate) struct SignalsArmed(());

#[cfg(test)]
impl SignalsArmed {
    pub(crate) fn for_tests() -> Self {
        Self(())
    }
}

/// How `serve` ended. It only ever returns after a stop signal; `report` is `None` when the
/// engine never started (SafeMode delay interrupted, adapters unavailable).
#[derive(Debug)]
struct Stopped {
    report: Option<fogar_core::ShutdownReport>,
}

async fn serve(
    opts: cli::RunOpts,
    state_dir: std::path::PathBuf,
    gateway: Option<GatewayAddr>,
    boot: crashloop::BootMode,
    mut stop: StopSignal,
) -> Stopped {
    let stopped = Stopped { report: None };
    if let crashloop::BootMode::SafeMode {
        delay,
        recent_crashes,
    } = boot
    {
        log!("{recent_crashes} recent crashes; safe mode, starting in {delay:?}");
        tokio::select! {
            () = stop.recv() => return stopped,
            () = tokio::time::sleep(delay) => {}
        }
    }
    let p = match platform::build(&state_dir, !opts.no_ipc) {
        Ok(p) => p,
        Err(e) => {
            // Stay alive degraded rather than exit (launchd would respawn in a loop).
            log!("platform adapters unavailable: {e}; waiting for SIGTERM");
            stop.recv().await;
            return stopped;
        }
    };
    if let Some(addr) = gateway
        && let Err(e) = fogar_core::account::adopt_stored_token(&*p.secrets, addr)
    {
        log!("could not adopt the stored token: {e}");
    }
    let clock = TokioClock::new();
    let mut cfg = fogar_core::Config {
        agent: opts.agent.clone(),
        // IPC-4: signing in from a peer checked by uid only (no code signature: Linux, ad-hoc
        // builds) is a development convenience behind an explicit Cargo feature, fixed at
        // compile time (not tied to debug-assertions, which a release profile could enable).
        pair_from_uid_only_peers: cfg!(feature = "dev-uid-pairing"),
        // A local gateway (127.0.0.1/localhost) for development, same compile-time rule.
        login_over_loopback: cfg!(feature = "dev-login-over-loopback"),
        ..fogar_core::Config::default()
    };
    if let Some(k) = opts.keepalive_secs {
        cfg.keepalive_after = (k > 0).then(|| Duration::from_secs(k));
    }
    let ports = AgentPorts {
        clock: Arc::new(clock),
        link: WsGatewayLink::new(WsConfig::default()),
        ipc: p.ipc,
        http: HttpGateway::new(HttpConfig::default()),
        tailnet: p.tailnet,
        app: p.app,
        secrets: p.secrets,
        random: Arc::new(PrngRandom::new()),
        audio_in: p.audio_in,
        audio_out: p.audio_out,
        probe: Some(p.probe),
    };
    let agent = Agent::start(ports, cfg, boot);
    let watchdog = Watchdog::spawn(agent.heartbeat(), clock.epoch_std(), state_dir.clone());
    let mut health = agent.health();
    let mut last = String::new();
    // The close at the previous state change: `not_paired` names its close only when it is new
    // (a revocation), never a stale one before a Logout.
    let mut prev_close = None;
    let mut limiter = status_log::LogLimiter::new(STATUS_LOG_WINDOW, STATUS_LOG_BURST);
    // Round-2 review F3: armed when a line is first suppressed; reports the count one window
    // later even if no further line is ever printed. Unarmed it costs no wakeups.
    let flush = tokio::time::sleep(STATUS_LOG_WINDOW);
    tokio::pin!(flush);
    let mut flush_armed = false;
    let stable = tokio::time::sleep(STABLE_AFTER);
    tokio::pin!(stable);
    let mut stable_done = false;
    // S4 PR 7: a send that never reached the gateway left no trace. Failed conversation REST
    // calls are logged with the newest failed message's code (never its text) when the
    // conversation view next changes, never by a timer: a failure that changes nothing shows up
    // late, counted. Their own limiter (review #56 #1): they never eat the link lines' burst,
    // and the ones held back are counted in the next line or at shutdown.
    let mut calls = agent.health();
    let mut rest_failures = calls.rest_failures();
    let mut conversation_live = true;
    let mut fail_limiter = status_log::LogLimiter::new(STATUS_LOG_WINDOW, FAIL_LOG_BURST);
    loop {
        tokio::select! {
            biased;
            () = stop.recv() => break,
            v = health.wait_link(|v| v.state.label() != last) => {
                last = v.state.label().to_owned();
                let fresh = v.last_close != std::mem::replace(&mut prev_close, v.last_close);
                let important = status_log::always_log(&v.state);
                match limiter.check(std::time::Instant::now(), important) {
                    status_log::Verdict::Suppress => {
                        if !flush_armed {
                            flush_armed = true;
                            flush.as_mut().reset(tokio::time::Instant::now() + STATUS_LOG_WINDOW);
                        }
                        continue;
                    }
                    status_log::Verdict::Print(Some(n)) => {
                        log!("({n} link status lines suppressed)");
                    }
                    status_log::Verdict::Print(None) => {}
                }
                match v.last_close {
                    Some((code, action)) if matches!(v.state, LinkState::Backoff { .. } | LinkState::Parked { .. })
                        || (fresh && v.state == LinkState::NotPaired) => {
                        log!("link {last} (last close {code} -> {action:?})");
                    }
                    _ => log!("link {last}"),
                }
            }
            live = calls.conversation_changed(), if conversation_live => {
                conversation_live = live;
                let now = calls.rest_failures();
                if now > rest_failures
                    && fail_limiter.check(std::time::Instant::now(), false)
                        != status_log::Verdict::Suppress
                {
                    let n = now - std::mem::replace(&mut rest_failures, now);
                    log!("{n} conversation call(s) failed ({})", failed_code(&calls));
                }
            }
            () = &mut flush, if flush_armed => {
                flush_armed = false;
                if let Some(n) = limiter.take_suppressed() {
                    log!("({n} link status lines suppressed)");
                }
            }
            () = &mut stable, if !stable_done => {
                stable_done = true;
                ledger::Ledger::new(&state_dir).mark_stable();
            }
        }
    }
    if let Some(n) = limiter.take_suppressed() {
        log!("({n} link status lines suppressed)");
    }
    if calls.rest_failures() > rest_failures {
        log!(
            "{} conversation call(s) failed",
            calls.rest_failures() - rest_failures
        );
    }
    log!("shutting down");
    let report = agent.shutdown(SHUTDOWN_BUDGET).await;
    watchdog.stop();
    log!("shutdown {report:?}");
    Stopped {
        report: Some(report),
    }
}

/// SIGTERM (launchd/systemd stop) or SIGINT (dev), registered eagerly by `install` (a lazily
/// polled `signal()` future would leave the default "terminate" action in place until the first
/// poll; review code#7b).
struct StopSignal {
    #[cfg(unix)]
    streams: Option<(tokio::signal::unix::Signal, tokio::signal::unix::Signal)>,
}

impl StopSignal {
    /// Must run inside the runtime.
    fn install() -> (Self, SignalsArmed) {
        #[cfg(unix)]
        let me = {
            use tokio::signal::unix::{SignalKind, signal};
            match (
                signal(SignalKind::terminate()),
                signal(SignalKind::interrupt()),
            ) {
                (Ok(t), Ok(i)) => Self {
                    streams: Some((t, i)),
                },
                (Err(e), _) | (_, Err(e)) => {
                    log!("cannot install signal handlers: {e}");
                    Self { streams: None }
                }
            }
        };
        #[cfg(not(unix))]
        let me = Self {};
        (me, SignalsArmed(()))
    }

    /// Cancel-safe: resolves on the next SIGTERM/SIGINT.
    async fn recv(&mut self) {
        #[cfg(unix)]
        {
            match self.streams.as_mut() {
                Some((term, int)) => {
                    tokio::select! {
                        _ = term.recv() => {}
                        _ = int.recv() => {}
                    }
                }
                None => std::future::pending().await,
            }
        }
        #[cfg(not(unix))]
        {
            let _ = tokio::signal::ctrl_c().await;
        }
    }
}

/// OS-thread watchdog over the runtime heartbeat (fogar-longrun "Watchdog"): if the runtime is
/// starved or deadlocked the heartbeat goes stale and this thread, outside tokio, aborts the
/// process after writing a crash record; the supervisor restarts it.
struct Watchdog {
    stop: Arc<AtomicBool>,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl Watchdog {
    fn spawn(
        hb: Arc<fogar_core::heartbeat::Heartbeat>,
        epoch: std::time::Instant,
        state_dir: std::path::PathBuf,
    ) -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let flag = stop.clone();
        let handle = std::thread::Builder::new()
            .name("fogar-watchdog".into())
            .spawn(move || {
                while !flag.load(Ordering::Acquire) {
                    std::thread::park_timeout(Duration::from_secs(10));
                    let now_ms = u64::try_from(epoch.elapsed().as_millis()).unwrap_or(u64::MAX);
                    if hb.age(now_ms)
                        > u64::try_from(WATCHDOG_STALE.as_millis()).unwrap_or(u64::MAX)
                        && !flag.load(Ordering::Acquire)
                    {
                        crash::write_record(
                            &state_dir,
                            "watchdog: runtime heartbeat stale; aborting",
                        );
                        std::process::abort();
                    }
                }
            })
            .ok();
        Self { stop, handle }
    }

    fn stop(mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(h) = self.handle.take() {
            h.thread().unpark();
            let _ = h.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Round-2 review F6: an overrun shutdown (report not clean) is still an ordinary stop.
    #[test]
    fn a_signal_stop_is_clean_for_the_ledger_even_if_shutdown_overran() {
        let overran = Stopped {
            report: Some(fogar_core::ShutdownReport {
                clean: false,
                ingress_ok: true,
                egress_ok: false,
                ops_ok: false,
                tasks_left: 3,
            }),
        };
        assert!(records_clean(Some(&overran)));
        assert!(records_clean(Some(&Stopped { report: None })));
        assert!(
            !records_clean(None),
            "a runtime thread that never came back is a crash"
        );
    }
}
