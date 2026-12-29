//! Latency and CPU of the paths a person notices, end to end on the real adapters: the agent on
//! its own current_thread runtime thread (as in fogar-agentd), `HttpGateway` against the Rust mock
//! (`MockGateway` + `EventsHub`) on 127.0.0.1, and the signed in-memory `FakeIpc` (the real socket
//! accepts conversations only from the signed app). Every message the app gets is also encoded and
//! decoded with the wire format (`ipc_wire`) on the test side, timed apart. Not a gate (ignored): a
//! before/after measurement on one machine, NOT an M2 energy figure.
//!
//! `cargo test --release -p fogar-agentd --test perf_paths -- --ignored --nocapture --test-threads 1`
//! Prints one `PERF {json}` line per metric.
#![cfg(target_os = "linux")] // /proc for the thread's CPU
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::print_stdout)]

mod common;
use common::{fast_config, login_ok};
use fogar_core::{Agent, AgentPorts, crashloop::BootMode};
use fogar_host::{HttpConfig, HttpGateway, TokioClock, WsConfig, WsGatewayLink};
use fogar_ports::ipc::{
    ConversationView, IpcRequest, IpcResponse, LoginForm, Password, UserText, ViewEntry,
};
use fogar_testkit::{
    EventsHub, FakeIpc, FakeIpcClient, FakeMic, FakeSpeaker, MemorySecretStore, MockConfig,
    MockGateway, SeededRandom,
};
use std::{
    path::PathBuf,
    sync::Arc,
    time::{Duration, Instant},
};

/// Nanoseconds the thread `tid` of this process has run (scheduler accounting) and its
/// voluntary context switches (about one per wakeup).
fn thread_cpu(tid: &str) -> (u64, u64) {
    let sched = std::fs::read_to_string(format!("/proc/self/task/{tid}/schedstat")).unwrap();
    let ns = sched.split_whitespace().next().unwrap().parse().unwrap();
    let status = std::fs::read_to_string(format!("/proc/self/task/{tid}/status")).unwrap();
    let vol = status
        .lines()
        .find_map(|l| l.strip_prefix("voluntary_ctxt_switches:"))
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    (ns, vol)
}

fn perf(name: &str, value: f64, unit: &str) {
    println!("PERF {{\"metric\":\"{name}\",\"value\":{value:.3},\"unit\":\"{unit}\"}}");
}

fn median(mut v: Vec<f64>) -> f64 {
    v.sort_by(f64::total_cmp);
    v[v.len() / 2]
}

struct TempDir(PathBuf);
impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The agent on its own thread and runtime, like fogar-agentd. Dropping it stops it.
struct AgentThread {
    tid: String,
    ipc: FakeIpc,
    stop: Option<tokio::sync::oneshot::Sender<()>>,
    join: Option<std::thread::JoinHandle<()>>,
    _dir: TempDir,
}

impl AgentThread {
    fn start(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("fogar-perf-{}-{tag}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
        let ipc = FakeIpc::signed();
        let ipc2 = ipc.clone();
        let join = std::thread::Builder::new()
            .name("fogar-rt".into())
            .spawn(move || {
                let rt = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .unwrap();
                rt.block_on(async move {
                    let tid = std::fs::read_link("/proc/thread-self")
                        .unwrap()
                        .file_name()
                        .unwrap()
                        .to_string_lossy()
                        .into_owned();
                    let cfg = fast_config();
                    let ports = AgentPorts {
                        clock: Arc::new(TokioClock::new()),
                        link: WsGatewayLink::new(WsConfig::default()),
                        ipc: Some(ipc2),
                        http: HttpGateway::new(HttpConfig::default()),
                        tailnet: fogar_core::NoTailnet,
                        app: fogar_core::NoAppOpener,
                        secrets: Arc::new(MemorySecretStore::default()),
                        random: Arc::new(SeededRandom::new(11)),
                        audio_in: Arc::new(FakeMic::minimal()),
                        audio_out: Arc::new(FakeSpeaker::minimal()),
                        probe: None,
                    };
                    let agent = Agent::start(ports, cfg, BootMode::Normal);
                    ready_tx.send(tid).unwrap();
                    let _ = stop_rx.await;
                    agent.shutdown(Duration::from_secs(4)).await;
                });
            })
            .unwrap();
        let tid = ready_rx.recv().unwrap();
        Self {
            tid,
            ipc,
            stop: Some(stop_tx),
            join: Some(join),
            _dir: TempDir(dir),
        }
    }
}

impl Drop for AgentThread {
    fn drop(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
    }
}

/// The app: the latest view and list, plus pushes, wire bytes and the wire encode/decode time
/// (with the per-connection codec the socket adapters use: v23 patches).
struct App {
    c: FakeIpcClient,
    enc: fogar_host::ipc_wire::ResponseEncoder,
    dec: fogar_host::ipc_wire::ResponseDecoder,
    view: ConversationView,
    list_len: usize,
    pushes: usize,
    bytes: usize,
    wire_ns: u128,
}

impl App {
    async fn connect(a: &AgentThread) -> Self {
        let mut app = Self {
            c: a.ipc.client().await,
            enc: Default::default(),
            dec: Default::default(),
            view: ConversationView::default(),
            list_len: 0,
            pushes: 0,
            bytes: 0,
            wire_ns: 0,
        };
        let version = fogar_ports::ipc::IPC_VERSION;
        assert_eq!(
            app.ask(IpcRequest::Hello { version }).await,
            IpcResponse::Hello { version }
        );
        app
    }

    fn take(&mut self, r: IpcResponse) -> Option<IpcResponse> {
        let t = Instant::now();
        let body = self.enc.encode(r).unwrap();
        let r = self.dec.decode(&body).unwrap();
        self.wire_ns += t.elapsed().as_nanos();
        self.bytes += body.len();
        match r {
            IpcResponse::Conversation(v) => {
                self.pushes += 1;
                self.view = v;
            }
            IpcResponse::Conversations(l) => self.list_len = l.conversations.len(),
            IpcResponse::Event(_)
            | IpcResponse::CaptureLevel(_)
            | IpcResponse::ConversationGroups(_)
            | IpcResponse::Alerts(_)
            | IpcResponse::Automations(_) => {}
            other => return Some(other),
        }
        None
    }

    async fn ask(&mut self, r: IpcRequest) -> IpcResponse {
        let mut next = tokio::time::timeout(Duration::from_secs(20), self.c.request(r))
            .await
            .expect("timed out");
        loop {
            match next.map(|m| self.take(m)) {
                Some(Some(answer)) => return answer,
                Some(None) => {
                    next = tokio::time::timeout(Duration::from_secs(20), self.c.next())
                        .await
                        .expect("timed out")
                }
                None => panic!("the agent closed the connection"),
            }
        }
    }

    async fn until(&mut self, what: &str, mut ok: impl FnMut(&Self) -> bool) {
        let end = tokio::time::Instant::now() + Duration::from_secs(30);
        while !ok(self) {
            match tokio::time::timeout_at(end, self.c.next()).await {
                Ok(Some(m)) => {
                    if let Some(other) = self.take(m) {
                        panic!("unasked answer {other:?}");
                    }
                }
                Ok(None) => panic!("the agent closed the connection"),
                Err(_) => panic!("never: {what}"),
            }
        }
    }
}

fn reply_len(v: &ConversationView) -> Option<(usize, bool)> {
    v.entries.iter().rev().find_map(|e| match e {
        ViewEntry::Turn(t) => Some((t.reply.len(), t.outcome.is_some())),
        _ => None,
    })
}

const CONVERSATIONS: usize = fogar_core::conversation::LIST_MAX;
const HISTORY: usize = 60;

async fn gateway() -> (MockGateway, EventsHub) {
    let gw = MockGateway::start(MockConfig::default()).await.unwrap();
    let hub = EventsHub::new();
    hub.install(&gw.routes());
    hub.set_config(|c| c.device_id = "c-1".into());
    let long =
        "Una respuesta larga de ejemplo con varias frases, para que la vista pese como una real. "
            .repeat(4);
    for i in 0..CONVERSATIONS {
        let id = format!("c-{i}");
        hub.seed_conversation(&id, &format!("Conversación {i}"));
        if i < 10 {
            for j in 0..HISTORY / 2 {
                hub.seed_history(&id, "user", &format!("pregunta {j}"));
                hub.seed_history(&id, "assistant", &format!("{j} {long}"));
            }
        }
    }
    gw.routes()
        .set("POST", "/auth/login", 201, login_ok("key-1"));
    (gw, hub)
}

async fn login(app: &mut App, gw: &MockGateway) {
    let r = app
        .ask(IpcRequest::Login(Box::new(LoginForm {
            address: gw.addr().to_string(),
            username: "sito".into(),
            password: Password::parse("contraseña-1"),
            new_password: None,
        })))
        .await;
    assert!(matches!(r, IpcResponse::LoggedIn(_)), "{r:?}");
}

async fn wait_ready(app: &mut App) {
    loop {
        if let IpcResponse::Status(s) = app.ask(IpcRequest::Status).await
            && format!("{:?}", s.phase).starts_with("Ready")
        {
            return;
        }
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "measurement, not a gate"]
async fn perf_paths() {
    let (gw, hub) = gateway().await;

    // 1. Sign in -> link ready, 5 fresh agents.
    let mut logins = Vec::new();
    for i in 0..5 {
        let a = AgentThread::start(&format!("login{i}"));
        let mut app = App::connect(&a).await;
        let t = Instant::now();
        login(&mut app, &gw).await;
        wait_ready(&mut app).await;
        logins.push(t.elapsed().as_secs_f64() * 1e3);
    }
    perf("login_to_ready_median", median(logins), "ms");

    let a = AgentThread::start("main");
    let mut app = App::connect(&a).await;
    login(&mut app, &gw).await;
    wait_ready(&mut app).await;

    // 2. The list (as many conversations as it shows).
    let t = Instant::now();
    assert_eq!(
        app.ask(IpcRequest::SubscribeConversation).await,
        IpcResponse::ConversationSubscribed
    );
    assert_eq!(
        app.ask(IpcRequest::ListConversations).await,
        IpcResponse::ListSubscribed
    );
    app.until("the list", |a| a.list_len >= CONVERSATIONS).await;
    perf("list_50_first", t.elapsed().as_secs_f64() * 1e3, "ms");

    // 3. Opening conversations with 60 messages: 10 cold, then 20 among them (8 are cached).
    let mut cold = Vec::new();
    let mut warm = Vec::new();
    for k in 0..30 {
        let id = format!("c-{}", k % 10);
        let t = Instant::now();
        assert_eq!(
            app.ask(IpcRequest::OpenConversation { id: id.clone() })
                .await,
            IpcResponse::ConversationOpened
        );
        app.until("its history", |a| {
            a.view.id.as_deref() == Some(id.as_str())
                && a.view.entries.len() >= 40
                && format!("{:?}", a.view.state) == "Ready"
        })
        .await;
        let ms = t.elapsed().as_secs_f64() * 1e3;
        if k < 10 { cold.push(ms) } else { warm.push(ms) }
    }
    perf("open_60msg_cold_median", median(cold), "ms");
    perf("open_60msg_again_median", median(warm), "ms");

    // 4. A streamed reply of 400 tokens in a conversation with history (5 ms apart).
    let id = "c-3";
    assert_eq!(
        app.ask(IpcRequest::OpenConversation { id: id.into() })
            .await,
        IpcResponse::ConversationOpened
    );
    app.until("its history", |a| {
        a.view.id.as_deref() == Some(id) && a.view.entries.len() >= 40
    })
    .await;
    let tokens: Vec<String> = (0..400).map(|i| format!("pal{i} ")).collect();
    let toks: Vec<&str> = tokens.iter().map(String::as_str).collect();
    hub.set_reply(&toks, Duration::from_millis(5));
    let full: usize = tokens.iter().map(String::len).sum();
    let (ns0, vol0) = thread_cpu(&a.tid);
    let (p0, b0, w0) = (app.pushes, app.bytes, app.wire_ns);
    let t = Instant::now();
    assert_eq!(
        app.ask(IpcRequest::SendText {
            text: UserText("hola".into()),
            interrupt: false
        })
        .await,
        IpcResponse::TextAccepted
    );
    app.until("the first token", |a| {
        reply_len(&a.view).is_some_and(|(n, _)| n > 0)
    })
    .await;
    perf("send_to_first_token", t.elapsed().as_secs_f64() * 1e3, "ms");
    app.until("the whole reply", |a| {
        reply_len(&a.view).is_some_and(|(n, done)| n >= full && done)
    })
    .await;
    let stream_ms = t.elapsed().as_secs_f64() * 1e3;
    let (ns1, vol1) = thread_cpu(&a.tid);
    perf("send_to_reply_done_400tok", stream_ms, "ms");
    perf(
        "stream_agent_cpu_per_token",
        (ns1 - ns0) as f64 / 400.0 / 1e3,
        "us",
    );
    perf("stream_agent_wakeups", (vol1 - vol0) as f64, "count");
    perf("stream_pushes", (app.pushes - p0) as f64, "count");
    perf("stream_wire_bytes", (app.bytes - b0) as f64 / 1024.0, "KiB");
    perf(
        "stream_wire_encode_decode_per_push",
        (app.wire_ns - w0) as f64 / (app.pushes - p0).max(1) as f64 / 1e3,
        "us",
    );

    // 4b. The same reply in a new, empty conversation: what a token costs without the history.
    assert_eq!(
        app.ask(IpcRequest::NewConversation { agent: None }).await,
        IpcResponse::ConversationOpened
    );
    app.until("nothing open", |a| {
        a.view.id.is_none() && a.view.entries.is_empty()
    })
    .await;
    let (ns0, _) = thread_cpu(&a.tid);
    let (p0, b0) = (app.pushes, app.bytes);
    assert_eq!(
        app.ask(IpcRequest::SendText {
            text: UserText("hola".into()),
            interrupt: false
        })
        .await,
        IpcResponse::TextAccepted
    );
    app.until("the whole reply", |a| {
        reply_len(&a.view).is_some_and(|(n, done)| n >= full && done)
    })
    .await;
    let (ns1, _) = thread_cpu(&a.tid);
    perf(
        "new_stream_agent_cpu_per_token",
        (ns1 - ns0) as f64 / 400.0 / 1e3,
        "us",
    );
    perf("new_stream_pushes", (app.pushes - p0) as f64, "count");
    perf(
        "new_stream_wire_bytes",
        (app.bytes - b0) as f64 / 1024.0,
        "KiB",
    );

    // 5. Idle, signed in, conversation open and subscribed: 30 s.
    tokio::time::sleep(Duration::from_secs(2)).await;
    let (ns0, vol0) = thread_cpu(&a.tid);
    let b0 = app.bytes;
    let idle = Duration::from_secs(30);
    let _ = tokio::time::timeout(idle, async {
        loop {
            if let Some(m) = app.c.next().await {
                let _ = app.take(m);
            }
        }
    })
    .await;
    let (ns1, vol1) = thread_cpu(&a.tid);
    perf(
        "idle_agent_cpu",
        (ns1 - ns0) as f64 / idle.as_secs_f64() / 1e7,
        "pct",
    );
    perf(
        "idle_agent_wakeups_per_s",
        (vol1 - vol0) as f64 / idle.as_secs_f64(),
        "per_s",
    );
    perf("idle_wire_bytes", (app.bytes - b0) as f64, "B");
    drop(app);
    drop(a);
}
