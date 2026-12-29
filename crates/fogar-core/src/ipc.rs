//! Local UI service over the IpcServer port (ADR-0002): version handshake, status, status
//! subscription, discovery and the account (login/logout). Connections live in a JoinSet drained
//! in the same loop and aborted on shutdown.
//!
//! Authorization (IPC-4): `Login`/`Logout` change where (and as whom) the user's voice goes and
//! `Reconnect` makes the agent spend the stored token on a new attempt after a park (any same-user process
//! could otherwise drive the reconnect loop spec §13 forbids), so they are
//! answered only for a `PeerCheck::SameSigner` peer, unless the composition root opted in to
//! `UidOnly` peers at compile time (`Config::pair_from_uid_only_peers`).
//!
//! The conversation requests (IPC v4) carry or reveal the user's content, so they are answered
//! ONLY for a `PeerCheck::SameSigner` peer: the development opt-in above never extends to them.
//! Typed text is validated here (empty, too long), then handed to the engine through the
//! bounded command queue (`queues::ENGINE_COMMANDS`: full => "busy" at once). Text is never
//! logged; counters only. The rest is read-only.
//!
//! `GatewayCall` (IPC v24) reads and changes the home with the person's account, so it has the
//! same rule and no opt-in either; see [`relay`].
//!
//! Capture (spec S2 «punto único de consentimiento»): this module is the ONLY place that can
//! build a [`UserAct`], the one `capture::Start` of S2, and it does so only for a `CaptureStart`
//! from a same-signer connection that is subscribed to the conversation. The take belongs to
//! that connection: it keeps the sending half of an owner channel, so the take ends (`Discard`)
//! the moment the connection closes or stops being subscribed.

mod relay;

use crate::{
    account::Account,
    agent::HealthProbe,
    alerts::resolve_ring,
    capture::{OPEN_DEADLINE, Outlet, Start},
    conversation::ID_MAX_BYTES,
    engine::{AlertAction, Command},
    groups,
    link::LinkView,
    queues::IPC_MAX_CONNS,
    stats::Stats,
    time::deadline,
    vocabulary,
};
use fogar_ports::{
    clock::Clock,
    gateway_http::{GatewayHttp, GithubRef},
    ipc::{
        ActionRefusal, AlertView, ApprovalOutcome, CaptureGesture, CaptureMode, CaptureRefusal,
        CaptureThen, Dictation, IPC_VERSION, IpcConn, IpcError, IpcRequest, IpcResponse, IpcServer,
        LoginForm, PeerCheck, SEND_TEXT_MAX_BYTES, ServiceState, StatusReport, SystemStateError,
        SystemStateUpdate, TextRefusal,
    },
    tailnet::TailnetPeers,
};
use std::{convert::Infallible, future::Future, sync::Arc, time::Duration};
use tokio::{
    sync::{mpsc, oneshot, watch},
    task::JoinSet,
};
use tokio_util::sync::CancellationToken;

/// The person pressed the microphone button in the signed app, on a connection that shows the
/// conversation. The field is private to this module: nothing else in the crate (in particular
/// nothing on the gateway path) can make one, so no take can open without it.
#[derive(Debug)]
pub(crate) struct UserAct {
    gesture: CaptureGesture,
    mode: CaptureMode,
    then: CaptureThen,
}

impl UserAct {
    pub(crate) fn gesture(&self) -> CaptureGesture {
        self.gesture
    }
    pub(crate) fn mode(&self) -> CaptureMode {
        self.mode
    }
    pub(crate) fn then(&self) -> CaptureThen {
        self.then
    }
    /// Unit tests of the gate only (compiled out of every real build).
    #[cfg(test)]
    pub(crate) fn for_test(gesture: CaptureGesture) -> Self {
        Self {
            gesture,
            mode: CaptureMode::Hold,
            then: CaptureThen::Review,
        }
    }
}

/// How long the connections get on a stop to tell their app that its take is gone.
const LAST_WORDS: Duration = Duration::from_millis(200);

/// Per-connection limits.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Limits {
    /// Each response write, including pushed `Event`s (a miss closes the connection).
    pub(crate) write_timeout: Duration,
    /// Waiting for the next complete request on an UNSUBSCRIBED connection; on expiry the
    /// connection is closed and its slot freed (review code#3/sec#5: `IPC_MAX_CONNS` silent
    /// clients would otherwise lock the service out forever).
    pub(crate) idle_timeout: Duration,
    /// IPC-4 development opt-in (compile-time at the composition root).
    pub(crate) pair_from_uid_only_peers: bool,
    /// How long `RequestMicPermission` waits for the person's answer to the system prompt.
    pub(crate) permission_wait: Duration,
    /// How long an action answered after a gateway call (withdraw, older page, notification
    /// device) is waited for: the engine's own `http_timeout` plus room to queue.
    pub(crate) rest_wait: Duration,
}

pub(crate) async fn run<C: Clock, S: IpcServer, H: GatewayHttp, T: TailnetPeers>(
    server: S,
    clock: Arc<C>,
    health: HealthProbe,
    limits: Limits,
    account: Account<C, H, T>,
    cmds: mpsc::Sender<Command>,
    ingress: CancellationToken,
) {
    let mut conns = JoinSet::new();
    // Accept failures back off exponentially (250 ms .. 30 s) so a broken listener cannot spin.
    let mut fail_delay = Duration::from_millis(250);
    loop {
        tokio::select! {
            biased;
            () = ingress.cancelled() => break,
            Some(_) = conns.join_next(), if !conns.is_empty() => {}
            r = server.accept(), if conns.len() < IPC_MAX_CONNS => match r {
                Ok((peer, conn)) => {
                    // Per connection, as verified by the adapter (gates Login/Logout, IPC-4).
                    let peer_check = peer.check();
                    fail_delay = Duration::from_millis(250);
                    Stats::inc(&health.stats.ipc_connections);
                    conns.spawn(serve(Conn {
                        conn,
                        clock: clock.clone(),
                        health: health.clone(),
                        limits,
                        account: account.clone(),
                        cmds: cmds.clone(),
                        peer_check,
                        cancel: ingress.child_token(),
                        level: None,
                        dictated: None,
                    }));
                }
                Err(_) => {
                    tokio::select! {
                        biased;
                        () = ingress.cancelled() => break,
                        () = clock.sleep(fail_delay) => {}
                    }
                    fail_delay = (fail_delay * 2).min(Duration::from_secs(30));
                }
            },
        }
    }
    let _ = deadline(&*clock, LAST_WORDS, async {
        while conns.join_next().await.is_some() {}
    })
    .await;
    conns.shutdown().await;
}

struct Conn<K, C, H, T> {
    conn: K,
    clock: Arc<C>,
    health: HealthProbe,
    limits: Limits,
    account: Account<C, H, T>,
    cmds: mpsc::Sender<Command>,
    peer_check: PeerCheck,
    cancel: CancellationToken,
    /// The voice level of the take this connection opened (its sender goes with the microphone).
    level: Option<watch::Receiver<u8>>,
    /// This connection's take until its words are where they go (closed: they are).
    dictated: Option<Owed>,
}

/// The end of a take, for its owner. Only a system one (`true`) is owed a `Dictated`.
type Owed = (bool, oneshot::Receiver<Option<Dictation>>);

/// The `Dictated` of a take the engine dropped: a system one failed.
fn failed(system: bool) -> Option<Dictation> {
    system.then(|| Dictation::new(String::new(), true))
}

/// Waits for what is owed (nothing owed: for ever). Cancel-safe (a oneshot polled by `&mut`).
async fn next_dictated(slot: &mut Option<Owed>) -> Option<Dictation> {
    match slot {
        Some((system, rx)) => {
            let d = match rx.await {
                Ok(d) => d,
                Err(_) => failed(*system),
            };
            *slot = None;
            d
        }
        None => std::future::pending().await,
    }
}

/// The next level of the open take. `None`: the microphone closed (a last level is not sent).
async fn next_level(slot: &mut Option<watch::Receiver<u8>>) -> Option<u8> {
    match slot {
        Some(rx) => {
            if rx.changed().await.is_err() || rx.has_changed().is_err() {
                *slot = None;
                return None;
            }
            Some(*rx.borrow_and_update())
        }
        None => std::future::pending().await,
    }
}

fn report(health: &HealthProbe, v: &LinkView, peer_check: PeerCheck) -> StatusReport {
    let s = health.stats.snapshot();
    let (transcriber, read_only) = {
        let c = health.conversation.borrow();
        (c.transcriber, c.read_only)
    };
    let (account, orchestrator) = {
        let e = health.status.borrow();
        (e.account.clone(), e.orchestrator)
    };
    StatusReport::new(
        v.state.label().to_owned(),
        v.state.phase(),
        v.gateway.clone(),
        s.sessions_started,
        s.turns_completed,
        health.boot_mode.to_owned(),
        peer_check,
    )
    // No TTS is heard of over `/events` (PR 5 brings the voice back).
    .with_voice(transcriber, ServiceState::Unknown)
    .with_read_only(read_only)
    // Who is signed in is for the signed app only, like the conversation (IPC-4).
    .with_account(account.filter(|_| peer_check == PeerCheck::SameSigner))
    .with_orchestrator(orchestrator)
    .with_outages(v.outages.clone())
}

impl<K: IpcConn, C: Clock, H: GatewayHttp, T: TailnetPeers> Conn<K, C, H, T> {
    /// `false` = the write failed or missed `write_timeout`: close the connection.
    async fn send(&mut self, resp: IpcResponse) -> bool {
        matches!(
            deadline(
                &*self.clock,
                self.limits.write_timeout,
                self.conn.send(resp)
            )
            .await,
            Some(Ok(()))
        )
    }

    /// Pushes the `Dictated` this connection is owed, if it is ready: called before anything that
    /// may show the take ended (the engine answers it before it publishes that view).
    async fn push_dictated(&mut self) -> bool {
        use oneshot::error::TryRecvError;
        let Some((system, rx)) = &mut self.dictated else {
            return true;
        };
        let d = match rx.try_recv() {
            Err(TryRecvError::Empty) => return true,
            Ok(d) => d,
            Err(TryRecvError::Closed) => failed(*system),
        };
        self.dictated = None;
        match d {
            Some(d) => self.send(IpcResponse::Dictated(d)).await,
            None => true,
        }
    }

    fn may_pair(&self) -> bool {
        self.peer_check == PeerCheck::SameSigner || self.limits.pair_from_uid_only_peers
    }

    /// One group request, answered after the gateway did (`rest_wait`). The names were made
    /// into a request (trimmed, checked) by the caller; no answer in time is `NotReady`.
    async fn groups(&mut self, req: Option<groups::Request>) -> IpcResponse {
        use fogar_ports::ipc::GroupFailure as F;
        let Some(req) = req else {
            return IpcResponse::GroupRefused(F::Invalid);
        };
        let within = self.limits.rest_wait;
        match self.ask_within(within, |tx| Command::Groups(req, tx)).await {
            Some(Ok(())) => IpcResponse::GroupDone,
            Some(Err(why)) => IpcResponse::GroupRefused(why),
            None => IpcResponse::GroupRefused(F::NotReady),
        }
    }

    /// One vocabulary request, answered after the gateway did (`rest_wait`). A text over the
    /// gateway's limits is refused here, before the engine's queue (the one validation).
    /// No answer in time, a full queue or a reply dropped with its epoch is `NotReady`: the
    /// request had its own refusals, not the generic busy.
    async fn vocabulary(&mut self, req: vocabulary::Request) -> IpcResponse {
        if let Err(why) = req.validate() {
            Stats::inc(&self.health.stats.vocabulary_refused);
            return IpcResponse::VocabularyRefused(why);
        }
        let within = self.limits.rest_wait;
        match self
            .ask_within(within, |tx| Command::Vocabulary(req, tx))
            .await
        {
            Some(Ok(vocabulary::Reply::List(l))) => IpcResponse::VocabularyList(Box::new(l)),
            Some(Ok(vocabulary::Reply::Added(e))) => IpcResponse::VocabularyAdded(Box::new(e)),
            Some(Ok(vocabulary::Reply::Deleted)) => IpcResponse::VocabularyDeleted,
            Some(Err(why)) => IpcResponse::VocabularyRefused(why),
            None => IpcResponse::VocabularyRefused(fogar_ports::ipc::VocabularyFailure::NotReady),
        }
    }

    /// Seen, snooze, cancel or continue, answered after the gateway did.
    async fn alert(&mut self, action: AlertAction, id: String) -> IpcResponse {
        let within = self.limits.rest_wait;
        match self
            .ask_within(within, |tx| Command::Alert(action, id, tx))
            .await
        {
            Some(Ok(())) => IpcResponse::AlertDone,
            Some(Err(r)) => IpcResponse::ActionRefused(r),
            None => BUSY,
        }
    }

    /// The alerts to push: what rings, at this moment (the Mac may have slept since they were
    /// published).
    fn alerts_now(&self, alerts: Option<Vec<AlertView>>) -> IpcResponse {
        let mut alerts = alerts;
        resolve_ring(
            alerts.as_deref_mut().unwrap_or_default(),
            self.clock.unix_ms(),
        );
        IpcResponse::Alerts(alerts)
    }

    /// `&mut`: the future must stay `Send` without requiring `K: Sync`.
    async fn ask<R>(&mut self, make: impl FnOnce(oneshot::Sender<R>) -> Command) -> Option<R> {
        let timeout = self.limits.write_timeout;
        self.ask_within(timeout, make).await
    }

    async fn ask_within<R>(
        &mut self,
        timeout: Duration,
        make: impl FnOnce(oneshot::Sender<R>) -> Command,
    ) -> Option<R> {
        ask(&*self.clock, &self.cmds, timeout, &self.health.stats, make).await
    }
}

/// Hands a command to the engine and waits for its answer under `timeout`. `None` = busy: the
/// queue was full (never waited on) or the engine did not answer in time (the dropped reply
/// makes the engine skip the command).
async fn ask<C: Clock, R>(
    clock: &C,
    cmds: &mpsc::Sender<Command>,
    timeout: Duration,
    stats: &Stats,
    make: impl FnOnce(oneshot::Sender<R>) -> Command,
) -> Option<R> {
    let (tx, rx) = oneshot::channel();
    let answer = match cmds.try_send(make(tx)) {
        Ok(()) => deadline(clock, timeout, rx).await.and_then(Result::ok),
        Err(_) => None,
    };
    if answer.is_none() {
        Stats::inc(&stats.engine_commands_busy);
    }
    answer
}

/// What to push for the latest read of the home's state (a watch: only the last value is
/// seen). The engine drops the owner of every watcher BEFORE it publishes `Forbidden`, so a
/// closed owner means this watch was stopped, whatever a later read says (another account's
/// state must never reach this connection): it is told `Forbidden` and the owner is released.
fn system_push(
    owner: &mut Option<oneshot::Sender<Infallible>>,
    latest: Option<SystemStateUpdate>,
) -> Option<SystemStateUpdate> {
    let forbidden = SystemStateUpdate::Failed(SystemStateError::Forbidden);
    let latest = latest?;
    if latest == forbidden || owner.as_ref().is_some_and(oneshot::Sender::is_closed) {
        *owner = None;
        return Some(forbidden);
    }
    Some(latest)
}

/// The engine could not take the command now (full queue or no answer in time).
const BUSY: IpcResponse = IpcResponse::Refused {
    reason: "engine busy",
};

/// Local checks of a typed text before it reaches the engine (which adds `NotReady`).
fn check_text(text: &str) -> Result<(), TextRefusal> {
    if text.len() > SEND_TEXT_MAX_BYTES {
        Err(TextRefusal::TooLong)
    } else if text.trim().is_empty() {
        Err(TextRefusal::Empty)
    } else {
        Ok(())
    }
}

/// Runs a (bounded) operation unless shutdown starts first; `None` = shutdown.
async fn op<T>(cancel: &CancellationToken, f: impl Future<Output = T>) -> Option<T> {
    tokio::select! {
        biased;
        () = cancel.cancelled() => None,
        v = f => Some(v),
    }
}

/// Next request; with `idle = None` (subscribed) it waits as long as the peer stays.
/// `None` = idle deadline passed.
async fn recv_within<C: Clock, K: IpcConn>(
    clock: &C,
    conn: &mut K,
    idle: Option<Duration>,
) -> Option<Result<Option<IpcRequest>, IpcError>> {
    match idle {
        Some(d) => deadline(clock, d, conn.recv()).await,
        None => Some(conn.recv().await),
    }
}

/// Counts a connection that watches the alerts (or the running turns), while it lives.
struct Watching(watch::Sender<usize>);

impl Watching {
    fn new(count: &watch::Sender<usize>) -> Self {
        count.send_modify(|n| *n += 1);
        Self(count.clone())
    }
}

impl Drop for Watching {
    fn drop(&mut self) {
        self.0.send_modify(|n| *n -= 1);
    }
}

async fn serve<K: IpcConn, C: Clock, H: GatewayHttp, T: TailnetPeers>(mut c: Conn<K, C, H, T>) {
    serve_requests(&mut c).await;
    // The agent stops with a system take open: its owner still gets its one `Dictated` (best
    // effort, within `LAST_WORDS`).
    if c.cancel.is_cancelled() {
        if !c.push_dictated().await {
            return;
        }
        if let Some(gone) = c.dictated.take().and_then(|(system, _)| failed(system)) {
            c.send(IpcResponse::Dictated(gone)).await;
        }
    }
}

async fn serve_requests<K: IpcConn, C: Clock, H: GatewayHttp, T: TailnetPeers>(
    c: &mut Conn<K, C, H, T>,
) {
    let mut view = c.health.view.clone();
    let mut conv = c.health.conversation.clone();
    let mut list = c.health.list.clone();
    let mut groups = c.health.groups.clone();
    let mut engine_status = c.health.status.clone();
    let mut system = c.health.system.clone();
    let mut activity = c.health.activity.clone();
    // This connection watches the running turns (v24): the last set it was sent.
    let mut activity_watch: Option<(Watching, Vec<fogar_ports::ipc::RunningTurn>)> = None;
    let mut approvals = c.health.approvals.clone();
    // This connection watches the approvals tray (v10).
    let mut approvals_watch = false;
    let mut alerts = c.health.alerts.clone();
    let mut automations = c.health.automations.clone();
    // This connection watches the alerts and the timers (v20).
    let mut alerts_watch: Option<Watching> = None;
    // Sending half of this connection's watch of the home's state (v9): dropping it (off, the
    // connection closes, a `Forbidden` read) takes this connection out of the reads.
    let mut system_owner: Option<oneshot::Sender<Infallible>> = None;
    let mut subscribed = false;
    let mut conv_subscribed = false;
    let mut list_subscribed = false;
    // A peer that said another version is told ours, then refused (it must not guess).
    let mut version_ok = true;
    let mut last_pushed: Option<StatusReport> = None;
    // Sending half of the owner channel of the take this connection opened: dropping it (the
    // connection closes, or stops being subscribed) ends that take with `Discard`.
    let mut take_owner: Option<oneshot::Sender<Infallible>> = None;
    // The listen this connection asked for stops when the connection goes (or asks again).
    // Held only for its drop (`_`: never read).
    let mut _listen_owner: Option<oneshot::Sender<Infallible>> = None;
    // A request read while this connection waited for its `CaptureStart` or `GatewayCall` answer
    // (review F1: that wait also watches for the peer leaving); served next.
    let mut pipelined: Option<IpcRequest> = None;
    loop {
        let req = if let Some(r) = pipelined.take() {
            r
        } else {
            tokio::select! {
                biased;
                () = c.cancel.cancelled() => return,
                // One per take: it cannot starve the requests.
                d = next_dictated(&mut c.dictated) => {
                    if let Some(d) = d
                        && !c.send(IpcResponse::Dictated(d)).await
                    {
                        return;
                    }
                    continue;
                }
                // Requests BEFORE pushes (review M2): a dense token stream must never starve a
                // CancelTurn/SendText on a subscribed connection.
                r = recv_within(&*c.clock, &mut c.conn, (!subscribed && !conv_subscribed && !list_subscribed && activity_watch.is_none() && !approvals_watch && alerts_watch.is_none()).then_some(c.limits.idle_timeout)) => match r {
                    Some(Ok(Some(req))) => req,
                    // Idle, peer gone or a bad frame: close the connection (dropping it).
                    None | Some(Ok(None) | Err(_)) => return,
                },
                r = view.changed(), if subscribed => {
                    if r.is_err() {
                        return;
                    }
                    let rep = report(&c.health, &view.borrow_and_update(), c.peer_check);
                    if last_pushed.as_ref() == Some(&rep) {
                        continue;
                    }
                    if !c.send(IpcResponse::Event(rep.clone())).await {
                        return;
                    }
                    last_pushed = Some(rep);
                    continue;
                }
                // The conversation, and the voice state inside the status report.
                r = conv.changed(), if subscribed || conv_subscribed => {
                    if r.is_err() {
                        return;
                    }
                    let (latest, voice) = {
                        let v = conv.borrow_and_update();
                        // Status only: mark seen, no copy of the view.
                        (conv_subscribed.then(|| v.clone()), (v.transcriber, v.read_only))
                    };
                    if let Some(latest) = latest
                        && !(c.push_dictated().await
                            && c.send(IpcResponse::Conversation(latest)).await)
                    {
                        return;
                    }
                    // Only a change of what the status shows rebuilds it (tokens never do).
                    let pushed_voice = last_pushed.as_ref().map(|r| (r.transcriber, r.read_only));
                    if subscribed && pushed_voice != Some(voice) {
                        let rep = report(&c.health, &view.borrow(), c.peer_check);
                        if last_pushed.as_ref() != Some(&rep) {
                            if !c.send(IpcResponse::Event(rep.clone())).await {
                                return;
                            }
                            last_pushed = Some(rep);
                        }
                    }
                    continue;
                }
                // The account and OpenClaw inside the status report (v9).
                r = engine_status.changed(), if subscribed => {
                    if r.is_err() {
                        return;
                    }
                    engine_status.borrow_and_update();
                    let rep = report(&c.health, &view.borrow(), c.peer_check);
                    if last_pushed.as_ref() != Some(&rep) {
                        if !c.send(IpcResponse::Event(rep.clone())).await {
                            return;
                        }
                        last_pushed = Some(rep);
                    }
                    continue;
                }
                // Each read of the home's state, while this connection watches it.
                r = system.changed(), if system_owner.is_some() => {
                    if r.is_err() {
                        return;
                    }
                    let latest = system.borrow_and_update().1.clone();
                    let Some(update) = system_push(&mut system_owner, latest) else { continue };
                    if !c.send(IpcResponse::SystemState(update)).await {
                        return;
                    }
                    continue;
                }
                l = next_level(&mut c.level) => {
                    if let Some(l) = l
                        && !c.send(IpcResponse::CaptureLevel(l)).await
                    {
                        return;
                    }
                    continue;
                }
                // The running turns, while this connection watches them (the engine paces them).
                r = activity.changed(), if activity_watch.is_some() => {
                    if r.is_err() {
                        return;
                    }
                    let latest = activity.borrow_and_update().clone();
                    match &mut activity_watch {
                        Some((_, sent)) if *sent != latest => sent.clone_from(&latest),
                        _ => continue,
                    }
                    if !c.send(IpcResponse::Activity(latest)).await {
                        return;
                    }
                    continue;
                }
                // The approvals tray, while this connection watches it.
                r = approvals.changed(), if approvals_watch => {
                    if r.is_err() {
                        return;
                    }
                    let latest = approvals.borrow_and_update().clone();
                    if !c.send(IpcResponse::Approvals(latest)).await {
                        return;
                    }
                    continue;
                }
                // The alerts and the timers, while this connection watches them.
                r = alerts.changed(), if alerts_watch.is_some() => {
                    if r.is_err() {
                        return;
                    }
                    let latest = alerts.borrow_and_update().clone();
                    let latest = c.alerts_now(latest);
                    if !c.send(latest).await {
                        return;
                    }
                    continue;
                }
                r = automations.changed(), if alerts_watch.is_some() => {
                    if r.is_err() {
                        return;
                    }
                    let latest = automations.borrow_and_update().clone();
                    if !c.send(IpcResponse::Automations(latest)).await {
                        return;
                    }
                    continue;
                }
                // The list (its own watch: tokens never wake this branch).
                r = list.changed(), if list_subscribed => {
                    if r.is_err() {
                        return;
                    }
                    let latest = list.borrow_and_update().clone();
                    if !c.send(IpcResponse::Conversations(latest)).await {
                        return;
                    }
                    continue;
                }
                // The group catalogue rides on the list subscription (v15).
                r = groups.changed(), if list_subscribed => {
                    if r.is_err() {
                        return;
                    }
                    let latest = groups.borrow_and_update().clone();
                    if !c.send(IpcResponse::ConversationGroups(latest)).await {
                        return;
                    }
                    continue;
                }
            }
        };
        let resp = match req {
            IpcRequest::Hello { version } => {
                version_ok &= version == IPC_VERSION;
                // A peer speaking another version gets no more pushes either.
                subscribed &= version_ok;
                conv_subscribed &= version_ok;
                list_subscribed &= version_ok;
                alerts_watch = alerts_watch.filter(|_| version_ok);
                if !conv_subscribed && alerts_watch.is_none() {
                    _listen_owner = None;
                }
                if !conv_subscribed {
                    take_owner = None;
                    c.level = None;
                    c.dictated = None;
                }
                if !version_ok {
                    system_owner = None;
                    activity_watch = None;
                    approvals_watch = false;
                }
                IpcResponse::Hello {
                    version: IPC_VERSION,
                }
            }
            _ if !version_ok => IpcResponse::Refused {
                reason: "ipc version mismatch",
            },
            IpcRequest::Status => {
                IpcResponse::Status(report(&c.health, &view.borrow(), c.peer_check))
            }
            IpcRequest::Subscribe => {
                if !c.send(IpcResponse::Subscribed).await {
                    return;
                }
                let rep = report(&c.health, &view.borrow_and_update(), c.peer_check);
                subscribed = true;
                last_pushed = Some(rep.clone());
                IpcResponse::Event(rep)
            }
            IpcRequest::SubscribeConversation
            | IpcRequest::SendText { .. }
            | IpcRequest::CancelTurn
            | IpcRequest::CaptureStart { .. }
            | IpcRequest::CaptureEnd { .. }
            | IpcRequest::SetCaptureMode { .. }
            | IpcRequest::RequestMicPermission
            | IpcRequest::ListConversations
            | IpcRequest::OpenConversation { .. }
            | IpcRequest::NewConversation { .. }
            | IpcRequest::Withdraw { .. }
            | IpcRequest::LoadOlder { .. }
            | IpcRequest::SetNotifyDevice { .. }
            | IpcRequest::Listen { .. }
            | IpcRequest::StopListening
            | IpcRequest::WatchSystemState { .. }
            | IpcRequest::WatchActivity { .. }
            | IpcRequest::WatchApprovals
            | IpcRequest::AnswerApproval { .. }
            | IpcRequest::StepIo { .. }
            | IpcRequest::ListVocabulary { .. }
            | IpcRequest::AddVocabularyTerm { .. }
            | IpcRequest::AddVocabularyRule { .. }
            | IpcRequest::DeleteVocabulary { .. }
            | IpcRequest::CreateGroup { .. }
            | IpcRequest::MoveToGroup { .. }
            | IpcRequest::RenameGroup { .. }
            | IpcRequest::DeleteGroup { .. }
            | IpcRequest::AskGithubState { .. }
            | IpcRequest::WatchAlerts
            | IpcRequest::AlertShown { .. }
            | IpcRequest::ListenAlert { .. }
            | IpcRequest::AlertSeen { .. }
            | IpcRequest::SnoozeAlert { .. }
            | IpcRequest::CancelAutomation { .. }
            | IpcRequest::ContinueOrder { .. }
            | IpcRequest::GatewayCall { .. }
                if c.peer_check != PeerCheck::SameSigner =>
            {
                IpcResponse::Refused {
                    reason: "needs the signed Fogar app",
                }
            }
            IpcRequest::SubscribeConversation => {
                if !c.send(IpcResponse::ConversationSubscribed).await {
                    return;
                }
                conv_subscribed = true;
                let latest = conv.borrow_and_update().clone();
                if !c.push_dictated().await {
                    return;
                }
                IpcResponse::Conversation(latest)
            }
            // `TextAccepted` / `TurnCancelSent` mean "accepted by the agent", NOT "delivered to
            // the gateway": the conversation view carries the real outcome (an uplink failure
            // ends the turn there as `Error` / `Interrupted`).
            IpcRequest::SetNotifyDevice { on } => {
                let within = c.limits.rest_wait;
                match c.ask_within(within, |tx| Command::SetNotify(on, tx)).await {
                    Some(Ok(())) => IpcResponse::NotifyDeviceSet,
                    Some(Err(r)) => IpcResponse::ActionRefused(r),
                    None => BUSY,
                }
            }
            IpcRequest::LoadOlder { before } => {
                let within = c.limits.rest_wait;
                match c
                    .ask_within(within, |tx| Command::LoadOlder(before, tx))
                    .await
                {
                    Some(Ok(page)) => IpcResponse::OlderPage(page),
                    Some(Err(r)) => IpcResponse::ActionRefused(r),
                    None => BUSY,
                }
            }
            // Sound only for the app that shows the conversation.
            IpcRequest::Listen { .. } if !conv_subscribed => {
                IpcResponse::ActionRefused(ActionRefusal::NotReady)
            }
            IpcRequest::Listen {
                conversation,
                turn_id,
                history_id,
            } => {
                let (owner_tx, owner) = oneshot::channel::<Infallible>();
                // Swapped only once accepted: a refused Listen leaves the one playing alone.
                match c
                    .ask(|reply| Command::Listen {
                        conversation,
                        turn_id,
                        history_id,
                        owner,
                        reply,
                    })
                    .await
                {
                    Some(Ok(())) => {
                        _listen_owner = Some(owner_tx);
                        IpcResponse::ListenStarted
                    }
                    Some(Err(r)) => IpcResponse::ActionRefused(r),
                    None => BUSY,
                }
            }
            IpcRequest::StopListening => match c.ask(Command::StopListening).await {
                Some(()) => IpcResponse::ListenStopped,
                None => BUSY,
            },
            // The person's vocabulary: one gateway call each, answered after it (like the older
            // page); a text over the gateway's limits is refused here without asking the engine.
            IpcRequest::ListVocabulary { kind } => {
                c.vocabulary(vocabulary::Request::List(kind)).await
            }
            IpcRequest::AddVocabularyTerm { term } => {
                c.vocabulary(vocabulary::Request::AddTerm(term.0)).await
            }
            IpcRequest::AddVocabularyRule { from, to } => {
                let req = vocabulary::Request::AddRule {
                    from: from.0,
                    to: to.0,
                };
                c.vocabulary(req).await
            }
            IpcRequest::DeleteVocabulary { kind, id } => {
                c.vocabulary(vocabulary::Request::Delete { kind, id }).await
            }
            // Conversation groups (v15): a name is trimmed and checked here (`groups::typed`);
            // one the gateway could not take is refused without asking the engine.
            IpcRequest::CreateGroup { name } => {
                c.groups(groups::typed(&name.0).map(groups::Request::Create))
                    .await
            }
            IpcRequest::MoveToGroup { id, group } => {
                let req = match group {
                    _ if id.is_empty() || id.len() > ID_MAX_BYTES => None,
                    None => Some(groups::Request::Move { id, group: None }),
                    Some(g) => {
                        groups::typed(&g.0).map(|g| groups::Request::Move { id, group: Some(g) })
                    }
                };
                c.groups(req).await
            }
            // The current name names an existing group: exactly as the list gave it.
            IpcRequest::RenameGroup { name, to } => {
                let req = groups::shown(&name.0)
                    .then_some(name.0)
                    .zip(groups::typed(&to.0))
                    .map(|(name, to)| groups::Request::Rename { name, to });
                c.groups(req).await
            }
            IpcRequest::DeleteGroup { name } => {
                let req = groups::shown(&name.0).then_some(groups::Request::Delete(name.0));
                c.groups(req).await
            }
            // A GitHub link's state (v17): parts the gateway would not take ask nothing.
            IpcRequest::AskGithubState {
                owner,
                repo,
                pull,
                number,
            } => {
                let state = match GithubRef::new(&owner.0, &repo.0, pull, number) {
                    Some(link) => {
                        let within = c.limits.rest_wait;
                        c.ask_within(within, |tx| Command::GithubState(link, tx))
                            .await
                            .flatten()
                    }
                    None => None,
                };
                IpcResponse::GithubState(state)
            }
            IpcRequest::WatchSystemState { on: false } => {
                system_owner = None;
                IpcResponse::SystemStateWatch { on: false }
            }
            // Already watching: nothing to ask.
            IpcRequest::WatchSystemState { on: true }
                if system_owner.as_ref().is_some_and(|o| !o.is_closed()) =>
            {
                IpcResponse::SystemStateWatch { on: true }
            }
            IpcRequest::WatchSystemState { on: true } => {
                let (owner_tx, owner) = oneshot::channel::<Infallible>();
                // Only reads from now on (a `Forbidden` of before must not stop this watch);
                // marked before asking, so the first read is never missed.
                system.borrow_and_update();
                match c
                    .ask(|reply| Command::WatchSystemState { owner, reply })
                    .await
                {
                    Some(Ok(())) => {
                        system_owner = Some(owner_tx);
                        IpcResponse::SystemStateWatch { on: true }
                    }
                    Some(Err(r)) => IpcResponse::ActionRefused(r),
                    None => BUSY,
                }
            }
            IpcRequest::Withdraw { message_id } => {
                let within = c.limits.rest_wait;
                match c
                    .ask_within(within, |tx| Command::Withdraw(message_id, tx))
                    .await
                {
                    Some(Ok(())) => IpcResponse::Withdrawn,
                    Some(Err(r)) => IpcResponse::ActionRefused(r),
                    None => BUSY,
                }
            }
            IpcRequest::SendText { text, interrupt } => match check_text(&text.0) {
                Err(r) => IpcResponse::TextRefused(r),
                Ok(()) => match c.ask(|tx| Command::SendText(text.0, interrupt, tx)).await {
                    Some(Ok(())) => IpcResponse::TextAccepted,
                    Some(Err(r)) => IpcResponse::TextRefused(r),
                    None => BUSY,
                },
            },
            IpcRequest::CancelTurn => match c.ask(Command::Cancel).await {
                Some(true) => IpcResponse::TurnCancelSent,
                Some(false) => IpcResponse::TurnCancelNotReady,
                None => BUSY,
            },
            IpcRequest::ListConversations => {
                if !c.send(IpcResponse::ListSubscribed).await {
                    return;
                }
                list_subscribed = true;
                let catalogue = groups.borrow_and_update().clone();
                if !c.send(IpcResponse::ConversationGroups(catalogue)).await {
                    return;
                }
                IpcResponse::Conversations(list.borrow_and_update().clone())
            }
            // Never an id the list could hold (the engine checks the path shape too).
            IpcRequest::OpenConversation { id } if id.is_empty() || id.len() > ID_MAX_BYTES => {
                IpcResponse::Refused {
                    reason: "unknown conversation",
                }
            }
            IpcRequest::OpenConversation { id } => {
                match c.ask(|reply| Command::Open(id, reply)).await {
                    Some(()) => IpcResponse::ConversationOpened,
                    None => BUSY,
                }
            }
            IpcRequest::NewConversation { agent } => {
                match c.ask(|reply| Command::New(agent, reply)).await {
                    Some(Ok(())) => IpcResponse::ConversationOpened,
                    Some(Err(r)) => IpcResponse::ActionRefused(r),
                    None => BUSY,
                }
            }
            IpcRequest::Discover => match op(&c.cancel, c.account.discover(c.may_pair())).await {
                Some(found) => IpcResponse::Discovered(found),
                None => return,
            },
            IpcRequest::Login(_) | IpcRequest::Logout | IpcRequest::Reconnect if !c.may_pair() => {
                IpcResponse::Refused {
                    reason: "needs the signed Fogar app",
                }
            }
            IpcRequest::Login(form) => {
                let LoginForm {
                    address,
                    username,
                    password,
                    new_password,
                } = *form;
                let login = c.account.login(
                    &address,
                    &username,
                    password.as_ref(),
                    new_password.as_ref(),
                );
                match op(&c.cancel, login).await {
                    Some(Ok(info)) => IpcResponse::LoggedIn(Box::new(info)),
                    Some(Err(f)) => IpcResponse::LoginFailed(f),
                    None => return,
                }
            }
            IpcRequest::Logout => match op(&c.cancel, c.account.logout()).await {
                Some(Ok(gateway_reached)) => IpcResponse::LoggedOut { gateway_reached },
                Some(Err(_)) => IpcResponse::Refused {
                    reason: "could not delete the account",
                },
                None => return,
            },
            // Checked against the published state: the link only listens while parked for such a
            // reason, and discards a request it saw before parking.
            IpcRequest::Reconnect if view.borrow().state.user_may_reconnect() => {
                c.account.reconnect.send_replace(());
                IpcResponse::Reconnecting
            }
            IpcRequest::Reconnect => IpcResponse::Refused {
                reason: "nothing to reconnect",
            },
            IpcRequest::CaptureStart { .. } if !conv_subscribed => {
                Stats::inc(&c.health.stats.captures_refused_unsubscribed);
                IpcResponse::CaptureRefused(CaptureRefusal::NotSubscribed)
            }
            // This connection's own take is still open: never drop its owner (that would end it).
            IpcRequest::CaptureStart { .. }
                if take_owner.as_ref().is_some_and(|o| !o.is_closed()) =>
            {
                Stats::inc(&c.health.stats.captures_refused_busy);
                IpcResponse::CaptureRefused(CaptureRefusal::Busy)
            }
            IpcRequest::CaptureStart {
                gesture,
                mode,
                then,
            } => {
                let (owner_tx, owner) = oneshot::channel::<Infallible>();
                take_owner = Some(owner_tx);
                let start = Start::UserAct(UserAct {
                    gesture,
                    mode,
                    then,
                });
                let (level_tx, level) = watch::channel(0);
                let (dictated_tx, dictated) = oneshot::channel();
                let outlet = Outlet {
                    level: level_tx,
                    dictated: dictated_tx,
                };
                // The engine answers after the device opened (async in the adapter, bounded).
                let within = c.limits.write_timeout + OPEN_DEADLINE;
                let answer = {
                    let answer = ask(&*c.clock, &c.cmds, within, &c.health.stats, |reply| {
                        Command::CaptureStart {
                            start,
                            owner,
                            outlet,
                            reply,
                        }
                    });
                    tokio::pin!(answer);
                    // Review F1: while the device opens, the app may leave. Then the owner is
                    // dropped at once, so the take never streams audio for nobody.
                    loop {
                        tokio::select! {
                            biased;
                            () = c.cancel.cancelled() => return,
                            a = &mut answer => break a,
                            r = c.conn.recv(), if pipelined.is_none() => match r {
                                Ok(Some(req)) => pipelined = Some(req),
                                Ok(None) | Err(_) => return,
                            },
                        }
                    }
                };
                match answer {
                    Some(Ok(())) => {
                        // A take opens only once the one before was answered: its `Dictated`
                        // goes first.
                        if !c.push_dictated().await {
                            return;
                        }
                        c.level = Some(level);
                        c.dictated = Some((then == CaptureThen::Deliver, dictated));
                        IpcResponse::CaptureStarted
                    }
                    Some(Err(r)) => IpcResponse::CaptureRefused(r),
                    None => BUSY,
                }
            }
            // Review M1: only the connection whose take is open can end it.
            IpcRequest::CaptureEnd { then }
                if take_owner.as_ref().is_some_and(|o| !o.is_closed()) =>
            {
                match c.ask(|reply| Command::CaptureEnd(then, reply)).await {
                    Some(()) => IpcResponse::CaptureEnded,
                    None => BUSY,
                }
            }
            // The core ended it (`Auto`) or the person did, and its words are on their way: they
            // can still be thrown away.
            IpcRequest::CaptureEnd {
                then: CaptureThen::Discard,
            } if c.dictated.is_some() => {
                match c
                    .ask(|reply| Command::CaptureEnd(CaptureThen::Discard, reply))
                    .await
                {
                    Some(()) => IpcResponse::CaptureEnded,
                    None => BUSY,
                }
            }
            // This connection's take already ended (an automatic cut, its own earlier end):
            // ending stays idempotent, and touches nothing.
            IpcRequest::CaptureEnd { .. } if take_owner.is_some() => IpcResponse::CaptureEnded,
            // Never had a take: it cannot end someone else's.
            IpcRequest::CaptureEnd { .. } => IpcResponse::Refused {
                reason: "no take on this connection",
            },
            // Only the connection whose take is open changes it; it never opens one.
            IpcRequest::SetCaptureMode { mode } => {
                let own = take_owner.as_ref().is_some_and(|o| !o.is_closed());
                let set = if own {
                    c.ask(|reply| Command::SetCaptureMode(mode, reply)).await
                } else {
                    Some(false)
                };
                match set {
                    Some(true) => IpcResponse::CaptureModeSet,
                    Some(false) => IpcResponse::Refused {
                        reason: "no take on this connection",
                    },
                    None => BUSY,
                }
            }
            IpcRequest::WatchActivity { on } => {
                activity_watch = None;
                if on {
                    if !c.send(IpcResponse::ActivityWatch { on }).await {
                        return;
                    }
                    // From the store: with nobody watching, the engine's view is an old one.
                    let watching = Watching::new(&c.account.activity_watching);
                    activity.mark_unchanged();
                    let turns = c.health.chat.borrow().activity();
                    activity_watch = Some((watching, turns.clone()));
                    IpcResponse::Activity(turns)
                } else {
                    IpcResponse::ActivityWatch { on }
                }
            }
            IpcRequest::WatchApprovals => {
                if !c.send(IpcResponse::ApprovalsSubscribed).await {
                    return;
                }
                approvals_watch = true;
                IpcResponse::Approvals(approvals.borrow_and_update().clone())
            }
            IpcRequest::WatchAlerts => {
                if !c.send(IpcResponse::AlertsSubscribed).await {
                    return;
                }
                if alerts_watch.is_none() {
                    alerts_watch = Some(Watching::new(&c.account.watching));
                }
                let latest = alerts.borrow_and_update().clone();
                let latest = c.alerts_now(latest);
                if !c.send(latest).await {
                    return;
                }
                IpcResponse::Automations(automations.borrow_and_update().clone())
            }
            // Like `Listen`: only what the app of this connection can be showing.
            IpcRequest::AlertShown { .. } if alerts_watch.is_none() => IpcResponse::AlertDone,
            IpcRequest::ListenAlert { .. } if alerts_watch.is_none() => {
                IpcResponse::ActionRefused(ActionRefusal::NotReady)
            }
            IpcRequest::AlertShown { id } => {
                let (owner_tx, owner) = oneshot::channel::<Infallible>();
                match c
                    .ask(|reply| Command::AlertShown { id, owner, reply })
                    .await
                {
                    Some(started) => {
                        // Only if it sounds: else what this connection listens to would stop.
                        if started {
                            _listen_owner = Some(owner_tx);
                        }
                        IpcResponse::AlertDone
                    }
                    None => BUSY,
                }
            }
            IpcRequest::ListenAlert { id } => {
                let (owner_tx, owner) = oneshot::channel::<Infallible>();
                match c
                    .ask(|reply| Command::ListenAlert { id, owner, reply })
                    .await
                {
                    Some(Ok(())) => {
                        _listen_owner = Some(owner_tx);
                        IpcResponse::ListenStarted
                    }
                    Some(Err(r)) => IpcResponse::ActionRefused(r),
                    None => BUSY,
                }
            }
            IpcRequest::AlertSeen { id } => c.alert(AlertAction::Seen, id).await,
            IpcRequest::SnoozeAlert { id } => c.alert(AlertAction::Snooze, id).await,
            IpcRequest::CancelAutomation { id } => c.alert(AlertAction::Cancel, id).await,
            IpcRequest::ContinueOrder { id } => c.alert(AlertAction::Continue, id).await,
            // Answered after the gateway did (or `NotReady` when the engine could not in time).
            IpcRequest::AnswerApproval { id, approve } => {
                let within = c.limits.rest_wait;
                let answer = c
                    .ask_within(within, |reply| Command::AnswerApproval {
                        id,
                        approve,
                        reply,
                    })
                    .await;
                IpcResponse::ApprovalAnswered(answer.unwrap_or(ApprovalOutcome::NotReady))
            }
            // Read straight from the store (no engine round trip): what it keeps, or `None`.
            IpcRequest::StepIo { turn, step } => {
                IpcResponse::StepIo(c.health.chat.borrow().step_io(&turn, step))
            }
            IpcRequest::GatewayCall { op, id, sub, body } => {
                match c
                    .gateway_call(op, (id.as_deref(), sub.as_deref()), body, &mut pipelined)
                    .await
                {
                    Some(last) => last,
                    None => return,
                }
            }
            // Of a call already answered (it could not go on).
            IpcRequest::GatewayBody { .. } => continue,
            IpcRequest::RequestMicPermission => {
                let within = c.limits.permission_wait;
                match c.ask_within(within, Command::RequestMicPermission).await {
                    Some(p) => IpcResponse::MicPermission(p),
                    // Not answered in time: the status as it stands (never a guess).
                    None => IpcResponse::MicPermission(conv.borrow().mic),
                }
            }
            _ => IpcResponse::Refused {
                reason: "unsupported request",
            },
        };
        if !c.send(resp).await {
            return;
        }
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::disallowed_methods)]
    use super::*;
    use crate::queues::ENGINE_COMMANDS;
    use fogar_testkit::TestClock;

    /// `queues`: a full engine queue is answered "busy" at once, without waiting.
    #[tokio::test(start_paused = true)]
    async fn full_command_queue_is_busy_at_once() {
        let (tx, mut rx) = mpsc::channel(ENGINE_COMMANDS);
        let (clock, stats) = (TestClock::new(), Stats::default());
        let mut parked = Vec::new();
        for _ in 0..ENGINE_COMMANDS {
            let (r, keep) = oneshot::channel::<bool>();
            tx.try_send(Command::Cancel(r)).unwrap();
            parked.push(keep);
        }
        let t0 = tokio::time::Instant::now();
        let got = ask(&clock, &tx, Duration::from_secs(5), &stats, Command::Cancel).await;
        assert_eq!((got, t0.elapsed()), (None, Duration::ZERO));
        assert_eq!(stats.snapshot().engine_commands_busy, 1);
        // Room again, but nobody answers: busy after the deadline, and the reply is abandoned
        // so the engine skips the command instead of running it late.
        drop(rx.recv().await);
        let got = ask(&clock, &tx, Duration::from_secs(5), &stats, Command::Cancel).await;
        assert_eq!(got, None);
        assert_eq!(t0.elapsed(), Duration::from_secs(5));
        let mut last = None;
        while let Ok(c) = rx.try_recv() {
            last = Some(c);
        }
        assert!(matches!(last, Some(Command::Cancel(r)) if r.is_closed()));
    }

    /// A `Forbidden` and a newer read that arrive while the connection is busy coalesce into the
    /// newer one: the stopped watch (its owner dropped by the engine) still gets `Forbidden`,
    /// never the other account's state, and sends nothing more.
    #[test]
    fn a_stopped_system_watch_is_told_forbidden_not_the_next_state() {
        let state = || Some(SystemStateUpdate::State("{}".into()));
        let forbidden = Some(SystemStateUpdate::Failed(SystemStateError::Forbidden));
        let (tx, rx) = oneshot::channel::<Infallible>();
        let mut owner = Some(tx);
        assert_eq!(system_push(&mut owner, state()), state(), "watching");
        assert!(owner.is_some());
        drop(rx); // the engine stopped the watch...
        assert_eq!(system_push(&mut owner, state()), forbidden); // ...and a new read came
        assert!(owner.is_none(), "released");
        assert_eq!(system_push(&mut owner, None), None);
    }

    #[test]
    fn typed_text_checks() {
        let max = "a".repeat(SEND_TEXT_MAX_BYTES);
        for (text, want) in [
            ("hola", Ok(())),
            ("", Err(TextRefusal::Empty)),
            (" \n\t ", Err(TextRefusal::Empty)),
            (max.as_str(), Ok(())),
        ] {
            assert_eq!(check_text(text), want, "{text:?}");
        }
        let over = format!("{max}a");
        assert_eq!(check_text(&over), Err(TextRefusal::TooLong));
    }
}
