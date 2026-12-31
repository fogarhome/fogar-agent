//! S4 end-to-end (the file keeps its S1 name: CI runs it by name): the whole account lifecycle
//! over the REAL transport (`fogar_host::HttpGateway`: `/auth/*` and the `GET /events` link),
//! against two gateways:
//! - the Rust mock (`MockGateway` + `EventsHub`), which serves `/auth/*` and `/events` on one
//!   loopback port like the real one: always runs;
//! - the REAL fogar-gateway (Python) with its own fake OpenClaw and no STT/TTS (which answers a
//!   text, so the chat over `/events` is checked there too: send, reply, list, reopen), started by
//!   `real_gateway/launch.py` from the checkout in `FOGAR_GATEWAY_DIR` (skipped when unset; CI
//!   job `.github/workflows/e2e-gateway.yml` checks out the commit in `real_gateway/GATEWAY_REF`).
//!
//! Loopback is one of the addresses option B allows for a password over plain HTTP.
//! The app side of the IPC is the in-memory `FakeIpc` (the real socket's code-signing check
//! cannot accept a test binary). Real sockets, so real time, not paused time.
#![allow(clippy::unwrap_used, clippy::expect_used)]

mod common;
use common::*;
use fogar_core::LinkState;
use fogar_ports::{
    gateway_http::GatewayOp as Op,
    ipc::{
        AlertView, CaptureGesture, CaptureMode, CaptureRefusal, CaptureThen,
        GATEWAY_PART_MAX_BYTES, GatewayFailure, GatewayText, IpcRequest, IpcResponse, LinkPhase,
        ListenState, LoginFailure, MessageState, ServiceState, TurnOutcome, UserActivity, UserText,
        ViewEntry, VocabularyEntry, VocabularyFailure, VocabularyKind,
    },
    secrets::{ExposeSecret as _, SecretKey, SecretStore as _},
};
use fogar_testkit::{
    EventsHub, FakeIpc, FakeIpcClient, FakeMic, FakeSpeaker, Learn, MockConfig, MockGateway,
    ReplyFile, StreamStep, gateway::Planted, tone_chunks,
};
use std::{sync::atomic::Ordering, time::Duration};

/// signed out -> login -> ready -> stream lost -> ready again -> revoked (401) -> account deleted
/// once, signed out, no retry -> login again with a new token -> ready -> logout (gateway told
/// with the token, account deleted) -> signed out. The chat link is `GET /events` (S4 PR 4a):
/// the mock serves it from `EventsHub` on the same port.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn login_lifecycle_against_the_mock_gateway() {
    let gw = MockGateway::start(MockConfig::default()).await.unwrap();
    let hub = EventsHub::new();
    hub.install(&gw.routes());
    gw.routes()
        .set("POST", "/auth/login", 201, login_ok("key-1"));
    gw.routes().set("POST", "/auth/logout", 204, "");
    let baseline = alive_tasks();
    let (agent, secrets, ipc) = start_agent();
    let mut h = agent.health();
    within(
        Duration::from_secs(10),
        h.wait_link(|v| v.state == LinkState::NotPaired),
    )
    .await;
    let mut app = ipc.client().await;
    assert_eq!(phase(&mut app).await, LinkPhase::NotPaired);

    // Sign in over HTTP, then the link comes up over `/events` with the token it handed out.
    let info = login(&mut app, &gw.addr().to_string(), " sito ", "contraseña-1").await;
    assert_eq!((info.user.as_str(), info.name.as_str()), ("Sito", "mock"));
    ready(&mut h, 1).await;
    let seen = gw.routes().seen();
    let post = seen.iter().find(|r| r.method == "POST").unwrap();
    assert_eq!(post.path, "/auth/login");
    assert_eq!(post.authorization, None);
    let body = String::from_utf8_lossy(&post.body);
    assert!(
        body.contains(r#""username":"sito","password":"contraseña-1""#),
        "{body}"
    );
    let events = seen.iter().find(|r| r.path == "/events").unwrap();
    assert_eq!(events.authorization.as_deref(), Some("Bearer key-1"));
    assert_eq!(events.accept.as_deref(), Some("text/event-stream"));
    assert_eq!(hub.subscribers(), 1);

    // The stream dies (silent): reconnects by itself, resuming, and keeps the token.
    hub.go_silent();
    within(
        Duration::from_secs(60),
        h.wait_link(|v| v.state == LinkState::Ready { session: 2 }),
    )
    .await;
    assert_eq!(secrets.account_deletes.load(Ordering::SeqCst), 0);
    // The read timeout outlasted the IPC idle close: the app reconnects.
    let mut app = ipc.client().await;
    let resumed = gw
        .routes()
        .seen()
        .into_iter()
        .rfind(|r| r.path == "/events");
    assert!(resumed.unwrap().last_event_id.is_some());

    // The device is removed (web or admin): 401, the account is deleted once, no retry.
    gw.routes()
        .set("POST", "/auth/login", 201, login_ok("key-2"));
    hub.revoke();
    within(
        Duration::from_secs(10),
        h.wait_link(|v| v.state == LinkState::NotPaired),
    )
    .await;
    assert_eq!(phase(&mut app).await, LinkPhase::NotPaired);
    let opens = hub.stream_opens();
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(hub.stream_opens(), opens, "no reconnect after revocation");
    assert_eq!(secrets.account_deletes.load(Ordering::SeqCst), 1);
    assert!(!secrets.inner.contains(SecretKey::GatewayAccount));

    // Signing in again works and the link comes up with the new token, on a fresh stream.
    hub.restore();
    login(&mut app, &gw.addr().to_string(), "sito", "contraseña-1").await;
    ready(&mut h, 3).await;
    let fresh = gw
        .routes()
        .seen()
        .into_iter()
        .rfind(|r| r.path == "/events");
    let fresh = fresh.unwrap();
    assert_eq!(
        (fresh.authorization.as_deref(), fresh.last_event_id),
        (Some("Bearer key-2"), None)
    );

    // Logout: the gateway hears it with the token, the account is gone, no reconnect.
    assert!(logout(&mut app).await);
    let out = gw
        .routes()
        .seen()
        .into_iter()
        .rfind(|r| r.path == "/auth/logout")
        .unwrap();
    assert_eq!(out.authorization.as_deref(), Some("Bearer key-2"));
    assert_eq!(secrets.account_deletes.load(Ordering::SeqCst), 2);
    within(
        Duration::from_secs(10),
        h.wait_link(|v| v.state == LinkState::NotPaired),
    )
    .await;
    let opens = hub.stream_opens();
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(hub.stream_opens(), opens, "no reconnect after logout");
    // (The mock notices a closed socket only at its next write: no subscriber check here.)

    drop(app);
    assert!(agent.shutdown(Duration::from_secs(5)).await.clean);
    // The mock's per-stream tasks only end at their next write: stop the mock first, then
    // nothing of the agent may be left.
    gw.shutdown().await;
    drop(hub);
    within(Duration::from_secs(5), async {
        while alive_tasks() > baseline {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await;
}

/// S4 PR 5b, dictation end to end on the real adapters (WebSocket link, HTTP) against the mock:
/// a take goes over `/speech/dictation` (no query, never the token in the URL: the token only in
/// the first frame), ends with Send, and its transcript is posted like a typed text.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn dictation_against_the_mock_gateway() {
    let cfg = MockConfig {
        client_key: "key-1".into(),
        ..MockConfig::default()
    };
    let gw = MockGateway::start(cfg).await.unwrap();
    let hub = EventsHub::new();
    hub.install(&gw.routes());
    gw.routes()
        .set("POST", "/auth/login", 201, login_ok("key-1"));
    let mic = FakeMic::healthy();
    let (agent, _secrets, ipc) = start_agent_dictating(mic.clone());
    let mut h = agent.health();
    let mut app = ipc.client().await;
    login(&mut app, &gw.addr().to_string(), "sito", "contraseña-1").await;
    ready(&mut h, 1).await;
    let mut chat = App::open(&ipc).await;
    chat.until("the transcriber", Duration::from_secs(10), |a| {
        a.view.transcriber == ServiceState::Up
    })
    .await;
    assert_eq!(
        chat.ask(IpcRequest::CaptureStart {
            gesture: CaptureGesture::Toggle,
            mode: CaptureMode::Hold,
            then: CaptureThen::Review,
        })
        .await,
        IpcResponse::CaptureStarted
    );
    within(Duration::from_secs(5), async {
        while !mic.is_open() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await;
    mic.push_all(tone_chunks(25, 0.3)); // half a second of speech
    tokio::time::sleep(Duration::from_millis(800)).await;
    assert_eq!(
        chat.ask(IpcRequest::CaptureEnd {
            then: CaptureThen::Send
        })
        .await,
        IpcResponse::CaptureEnded
    );
    chat.until("the dictated text, sent", Duration::from_secs(30), |a| {
        a.view
            .entries
            .iter()
            .any(|e| matches!(e, ViewEntry::Message(m) if m.mine && m.text == "pon la serie"))
    })
    .await;
    let targets = gw.request_targets();
    assert!(
        targets.iter().any(|t| t == "/speech/dictation"),
        "{targets:?}"
    );
    assert!(
        targets
            .iter()
            .all(|t| !t.contains('?') && !t.contains("key-1")),
        "{targets:?}"
    );
    assert!(gw.log().audio_frames > 0, "the take streamed audio");
    drop(chat);
    drop(app);
    assert!(agent.shutdown(Duration::from_secs(5)).await.clean);
    gw.shutdown().await;
}

/// Vocabulary learning (A1, C7) end to end on the real adapters against the mock: a take ended
/// with Send posts its text WITH the `dictation_id` the dictation's final carried (over the real
/// WebSocket and HTTP), what the gateway then learns arrives in the view through `/events`, and
/// the person's list is read, added to and deleted from over HTTP (`/me/vocabulary*`); a gateway
/// without the routes (404) says so. Nothing of it is kept in the account store.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn vocabulary_against_the_mock_gateway() {
    let cfg = MockConfig {
        client_key: "key-1".into(),
        dictation_id: Some("d-E2E-SENTINEL-1".into()),
        ..MockConfig::default()
    };
    let gw = MockGateway::start(cfg).await.unwrap();
    let hub = EventsHub::new();
    hub.install(&gw.routes());
    hub.seed_conversation("c-1", "Casa");
    gw.routes()
        .set("POST", "/auth/login", 201, login_ok("key-1"));
    let mic = FakeMic::healthy();
    let (agent, secrets, ipc) = start_agent_dictating(mic.clone());
    let mut h = agent.health();
    let mut app = ipc.client().await;
    login(&mut app, &gw.addr().to_string(), "sito", "contraseña-1").await;
    ready(&mut h, 1).await;
    let mut chat = App::open(&ipc).await;
    chat.until("the transcriber", Duration::from_secs(10), |a| {
        a.view.transcriber == ServiceState::Up
    })
    .await;
    assert_eq!(
        chat.ask(IpcRequest::OpenConversation { id: "c-1".into() })
            .await,
        IpcResponse::ConversationOpened
    );
    chat.until("c-1 open", Duration::from_secs(10), |a| {
        a.view.id.as_deref() == Some("c-1")
    })
    .await;

    // A take sent as it was: the message carries the id of its dictation.
    assert_eq!(
        chat.ask(IpcRequest::CaptureStart {
            gesture: CaptureGesture::Toggle,
            mode: CaptureMode::Hold,
            then: CaptureThen::Send,
        })
        .await,
        IpcResponse::CaptureStarted
    );
    within(Duration::from_secs(5), async {
        while !mic.is_open() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await;
    mic.push_all(tone_chunks(25, 0.3));
    tokio::time::sleep(Duration::from_millis(800)).await;
    assert_eq!(
        chat.ask(IpcRequest::CaptureEnd {
            then: CaptureThen::Send
        })
        .await,
        IpcResponse::CaptureEnded
    );
    within(Duration::from_secs(30), async {
        while hub.posted_dictation_ids().is_empty() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert_eq!(
        hub.posted_dictation_ids(),
        [Some("d-E2E-SENTINEL-1".to_owned())]
    );

    // What the gateway learns reaches the view, with the ids a «Deshacer» needs.
    let ids = hub.learn(&[Learn::Term("main"), Learn::Rule("mina", "main")]);
    chat.until("the learned notice", Duration::from_secs(10), |a| {
        a.view.learned.is_some()
    })
    .await;
    let l = chat.view.learned.clone().unwrap();
    assert_eq!(l.entries.len(), 2);
    assert!(
        matches!(&l.entries[0], VocabularyEntry::Term { id, term, learned: true } if *id == ids[0] && term == "main")
    );
    assert!(
        matches!(&l.entries[1], VocabularyEntry::Rule { id, from, to, learned: true } if *id == ids[1] && from == "mina" && to == "main")
    );

    // The list over HTTP: the learned word, one added by hand, then both deleted.
    let IpcResponse::VocabularyList(list) = chat
        .ask(IpcRequest::ListVocabulary {
            kind: VocabularyKind::Term,
        })
        .await
    else {
        panic!("not a list")
    };
    assert_eq!(list.entries, [l.entries[0].clone()]);
    let IpcResponse::VocabularyAdded(added) = chat
        .ask(IpcRequest::AddVocabularyTerm {
            term: UserText("fogar".into()),
        })
        .await
    else {
        panic!("not added")
    };
    assert!(
        matches!(&*added, VocabularyEntry::Term { term, learned: false, .. } if term == "fogar")
    );
    for (kind, id) in [
        (VocabularyKind::Term, ids[0]),
        (VocabularyKind::Rule, ids[1]),
        (VocabularyKind::Term, added.id()),
    ] {
        assert_eq!(
            chat.ask(IpcRequest::DeleteVocabulary { kind, id }).await,
            IpcResponse::VocabularyDeleted
        );
    }
    assert!(hub.vocabulary_ids(false).is_empty() && hub.vocabulary_ids(true).is_empty());
    // A gateway before G1 has no such path.
    hub.set_config(|c| c.vocabulary = false);
    assert_eq!(
        chat.ask(IpcRequest::ListVocabulary {
            kind: VocabularyKind::Rule
        })
        .await,
        IpcResponse::VocabularyRefused(VocabularyFailure::Unsupported)
    );

    // Nothing of the take or the vocabulary is kept: the account store holds the account only.
    let account = secrets
        .inner
        .get(SecretKey::GatewayAccount)
        .unwrap()
        .unwrap();
    let kept = account.expose_secret().to_owned();
    for word in ["SENTINEL", "main", "mina", "fogar", "pon la serie"] {
        assert!(!kept.contains(word), "{word} in the stored account");
    }
    drop(chat);
    drop(app);
    assert!(agent.shutdown(Duration::from_secs(5)).await.clean);
    gw.shutdown().await;
}

/// S4 PR 6, «Escuchar» end to end on the real HTTP adapter against the mock: a reply from the
/// history plays through the single output point only when asked (PCM16 over a chunked
/// `/speech` body with samples split across chunks), then the view goes idle; without TTS the
/// view says no voice.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn listen_against_the_mock_gateway() {
    let cfg = MockConfig {
        client_key: "key-1".into(),
        ..MockConfig::default()
    };
    let gw = MockGateway::start(cfg).await.unwrap();
    let hub = EventsHub::new();
    hub.install(&gw.routes());
    hub.seed_conversation("c-1", "Serie");
    hub.seed_history("c-1", "user", "hola");
    let reply = hub.seed_history("c-1", "assistant", "Hola, Sito.").unwrap();
    hub.set_config(|c| c.speech_ms = 500);
    gw.routes()
        .set("POST", "/auth/login", 201, login_ok("key-1"));
    let speaker = FakeSpeaker::healthy();
    let (agent, _secrets, ipc) = start_agent_listening(speaker.clone());
    let mut h = agent.health();
    let mut app = ipc.client().await;
    login(&mut app, &gw.addr().to_string(), "sito", "contraseña-1").await;
    ready(&mut h, 1).await;
    let mut chat = App::open(&ipc).await;
    assert_eq!(
        chat.ask(IpcRequest::OpenConversation { id: "c-1".into() })
            .await,
        IpcResponse::ConversationOpened
    );
    chat.until("the reply from history", Duration::from_secs(10), |a| {
        a.view.entries.iter().any(
            |e| matches!(e, ViewEntry::Turn(t) if t.history_id.as_deref() == Some(reply.as_str())),
        )
    })
    .await;
    assert!(
        speaker.played_samples().is_empty(),
        "nothing sounds unasked"
    );
    let listen = IpcRequest::Listen {
        conversation: "c-1".into(),
        turn_id: None,
        history_id: Some(reply.clone()),
    };
    assert_eq!(chat.ask(listen.clone()).await, IpcResponse::ListenStarted);
    chat.until("playing", Duration::from_secs(10), |a| {
        a.view.listen.as_ref().map(|l| l.state) == Some(ListenState::Playing)
    })
    .await;
    within(Duration::from_secs(10), async {
        while speaker.played_samples().len() < 12_000 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert_eq!(
        speaker.played_samples().len(),
        12_000,
        "half a second, whole samples"
    );
    speaker.drain();
    chat.until("idle again", Duration::from_secs(10), |a| {
        a.view.listen.is_none()
    })
    .await;
    hub.set_config(|c| c.tts = false);
    assert_eq!(chat.ask(listen).await, IpcResponse::ListenStarted);
    chat.until("no voice", Duration::from_secs(10), |a| {
        a.view.listen.as_ref().map(|l| l.state) == Some(ListenState::NoVoice)
    })
    .await;
    drop(chat);
    drop(app);
    assert!(agent.shutdown(Duration::from_secs(5)).await.clean);
    gw.shutdown().await;
}

/// IPC v20 end to end on the real HTTP adapter and clock against the mock (whose own clock says
/// another day): a timer goes off, its alert comes with this Mac's times, sounds once it is on
/// screen, and is snoozed in one call.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_alert_against_the_mock_gateway() {
    let cfg = MockConfig {
        client_key: "key-1".into(),
        ..MockConfig::default()
    };
    let gw = MockGateway::start(cfg).await.unwrap();
    let hub = EventsHub::new();
    hub.install(&gw.routes());
    hub.set_config(|c| c.speech_ms = 500);
    gw.routes()
        .set("POST", "/auth/login", 201, login_ok("key-1"));
    let speaker = FakeSpeaker::healthy();
    let (agent, _secrets, ipc) = start_agent_listening(speaker.clone());
    let mut h = agent.health();
    let mut login_app = ipc.client().await;
    login(
        &mut login_app,
        &gw.addr().to_string(),
        "sito",
        "contraseña-1",
    )
    .await;
    ready(&mut h, 1).await;
    let mut app = ipc.client().await;
    let wait = Duration::from_secs(10);
    assert_eq!(
        within(wait, app.request(IpcRequest::WatchAlerts)).await,
        Some(IpcResponse::AlertsSubscribed)
    );
    let timer = hub.add_automation(&Planted {
        text: Some("pasta"),
        in_s: 60,
        ..Planted::default()
    });
    let id = hub.fire(&timer, Duration::ZERO).unwrap();
    let alert = within(wait, async {
        loop {
            if let Some(IpcResponse::Alerts(Some(l))) = app.next().await
                && let Some(a) = l.into_iter().find(|a| a.id == id)
            {
                return a;
            }
        }
    })
    .await;
    assert!(alert.ring && !alert.late);
    assert_eq!(alert.text.as_deref(), Some("pasta"));
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    assert!(alert.due_ms.abs_diff(now) < 15_000, "on this Mac's clock");
    assert!(speaker.played_samples().is_empty(), "not on screen yet");

    /// The answer to `r`, past the pushes.
    async fn ask(app: &mut FakeIpcClient, r: IpcRequest) -> IpcResponse {
        let mut next = app.request(r).await;
        while let Some(IpcResponse::Alerts(_) | IpcResponse::Automations(_)) = next {
            next = app.next().await;
        }
        next.expect("the agent closed the connection")
    }
    let shown = IpcRequest::AlertShown { id: id.clone() };
    let done = within(wait, ask(&mut app, shown)).await;
    assert_eq!(done, IpcResponse::AlertDone);
    within(wait, async {
        while speaker.played_samples().len() < 12_000 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    let snooze = IpcRequest::SnoozeAlert { id: id.clone() };
    let done = within(wait, ask(&mut app, snooze)).await;
    assert_eq!(done, IpcResponse::AlertDone);
    assert!(hub.notice_ids().is_empty());
    assert_eq!(hub.automation_ids().len(), 1, "again in ten minutes");
    drop((app, login_app));
    assert!(agent.shutdown(Duration::from_secs(5)).await.clean);
    gw.shutdown().await;
}

/// The one each person of the real gateway chooses instead of the one they were given.
const CHOSEN_PASSWORD: &str = "inventada-2";

/// The real gateway, driven over `launch.py`'s line protocol. Dropping it closes stdin, which
/// stops the gateway and its fakes.
struct RealGateway {
    child: tokio::process::Child,
    stdin: tokio::process::ChildStdin,
    out: tokio::io::Lines<tokio::io::BufReader<tokio::process::ChildStdout>>,
    addr: String,
}

impl RealGateway {
    /// `None` when `FOGAR_GATEWAY_DIR` is unset.
    async fn start() -> Option<Self> {
        use tokio::io::AsyncBufReadExt as _;
        let dir = std::env::var_os("FOGAR_GATEWAY_DIR")?;
        let launch =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/real_gateway/launch.py");
        let mut child = tokio::process::Command::new("uv")
            .args(["run", "--locked", "python"])
            .arg(launch)
            .current_dir(&dir)
            .env("PYTHONPATH", &dir)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .expect("uv (https://docs.astral.sh/uv/) runs the gateway");
        let stdin = child.stdin.take().unwrap();
        let out = tokio::io::BufReader::new(child.stdout.take().unwrap()).lines();
        let mut gw = Self {
            child,
            stdin,
            out,
            addr: String::new(),
        };
        let port = gw.line("ready", Duration::from_secs(180)).await;
        gw.addr = format!("127.0.0.1:{port}");
        Some(gw)
    }

    /// Next stdout line, which must start with `word`; returns the rest.
    async fn line(&mut self, word: &str, d: Duration) -> String {
        let l = within(d, self.out.next_line())
            .await
            .unwrap()
            .expect("launcher exited");
        let rest = l
            .strip_prefix(word)
            .unwrap_or_else(|| panic!("expected {word}, got {l:?}"));
        rest.trim().to_owned()
    }

    async fn cmd(&mut self, cmd: &str, reply: &str, d: Duration) -> String {
        use tokio::io::AsyncWriteExt as _;
        self.stdin
            .write_all(format!("{cmd}\n").as_bytes())
            .await
            .unwrap();
        self.stdin.flush().await.unwrap();
        self.line(reply, d).await
    }

    async fn stop(self) {
        let Self {
            mut child, stdin, ..
        } = self;
        drop(stdin);
        within(Duration::from_secs(30), child.wait()).await.unwrap();
    }
}

fn my_message(
    v: &fogar_ports::ipc::ConversationView,
    text: &str,
) -> Option<(String, MessageState)> {
    v.entries.iter().find_map(|e| match e {
        ViewEntry::Message(m) if m.mine && m.text == text && !m.id.is_empty() => {
            Some((m.id.clone(), m.state))
        }
        _ => None,
    })
}

fn last_turn(v: &fogar_ports::ipc::ConversationView) -> Option<(&str, Option<TurnOutcome>)> {
    v.entries.iter().rev().find_map(|e| match e {
        ViewEntry::Turn(t) => Some((t.reply.as_str(), t.outcome)),
        _ => None,
    })
}

fn send(text: &str, interrupt: bool) -> IpcRequest {
    IpcRequest::SendText {
        text: UserText(text.into()),
        interrupt,
    }
}

/// S4 PR 4b against the real gateway (290efa0) and its fake OpenClaw: the device's agents, «Nueva»
/// with the default one; in the fake's queue mode a text sent during a held turn is `pending`,
/// «Quitar» withdraws it (`DELETE …/messages/{id}` → 204 → `message(withdrawn)`); «Enviar ya»
/// aborts the held run (`interrupted`) and is answered; «Quitar» of a message that already
/// started is quiet (404 `not_pending`); this Mac as the notification device and back
/// (`PATCH /auth/me`); an older page (`GET …/messages?before=`).
async fn writing_for_real(chat: &mut App, gw: &mut RealGateway) {
    let long = Duration::from_secs(30);
    chat.until("the agents and the notification device", long, |a| {
        a.view.agents.iter().any(|x| x == "main")
            && a.view.default_agent.as_deref() == Some("main")
            && a.view.notify_device == Some(false)
    })
    .await;
    assert_eq!(
        chat.ask(IpcRequest::NewConversation {
            agent: Some("main".into())
        })
        .await,
        IpcResponse::ConversationOpened
    );
    gw.cmd("queue on", "queue on", Duration::from_secs(10))
        .await;
    assert_eq!(
        chat.ask(send("hold", false)).await,
        IpcResponse::TextAccepted
    );
    chat.until("the held turn runs", long, |a| {
        a.view.id.is_some() && last_turn(&a.view).is_some_and(|(_, o)| o.is_none())
    })
    .await;
    let conv = chat.view.id.clone().unwrap();

    // Sent during the turn: pending; «Quitar» makes it disappear.
    assert_eq!(
        chat.ask(send("luego", false)).await,
        IpcResponse::TextAccepted
    );
    chat.until("pending", long, |a| {
        my_message(&a.view, "luego").is_some_and(|(_, s)| s == MessageState::Pending)
    })
    .await;
    let (pending, _) = my_message(&chat.view, "luego").unwrap();
    assert_eq!(
        chat.ask(IpcRequest::Withdraw {
            message_id: pending
        })
        .await,
        IpcResponse::Withdrawn
    );
    chat.until("withdrawn", long, |a| {
        my_message(&a.view, "luego").is_none()
    })
    .await;

    // «Enviar ya»: the held run is aborted (`interrupted`), then mine runs and is answered.
    assert_eq!(chat.ask(send("ya", true)).await, IpcResponse::TextAccepted);
    chat.until("interrupted, then mine answered", long, |a| {
        let interrupted = a.view.entries.iter().any(
            |e| matches!(e, ViewEntry::Turn(t) if t.outcome == Some(TurnOutcome::Interrupted)),
        );
        let mine = my_message(&a.view, "ya").is_some_and(|(_, s)| s == MessageState::Delivered);
        interrupted && mine && last_turn(&a.view) == Some(("reply-ya", Some(TurnOutcome::Done)))
    })
    .await;
    gw.cmd("queue off", "queue off", Duration::from_secs(10))
        .await;
    // Already started: quiet, nothing changes.
    let (started, _) = my_message(&chat.view, "ya").unwrap();
    let before = chat.view.entries.clone();
    assert_eq!(
        chat.ask(IpcRequest::Withdraw {
            message_id: started
        })
        .await,
        IpcResponse::Withdrawn
    );
    chat.settle(Duration::from_secs(2)).await;
    assert_eq!(chat.view.entries, before);

    // This Mac as the notification device, and back.
    assert_eq!(
        chat.ask(IpcRequest::SetNotifyDevice { on: true }).await,
        IpcResponse::NotifyDeviceSet
    );
    chat.until("this Mac notifies", long, |a| {
        a.view.notify_device == Some(true)
    })
    .await;
    assert_eq!(
        chat.ask(IpcRequest::SetNotifyDevice { on: false }).await,
        IpcResponse::NotifyDeviceSet
    );
    chat.until("not any more", long, |a| {
        a.view.notify_device == Some(false)
    })
    .await;

    // Final review M-B: more history than the view (40 entries) AND than one 50-row page, so
    // paging really goes on from a page's `next`.
    const SENT: usize = 50;
    for i in 0..SENT {
        let t = format!("m{i:02}");
        assert_eq!(chat.ask(send(&t, false)).await, IpcResponse::TextAccepted);
        let reply = format!("reply-{t}");
        chat.until("its reply", long, |a| {
            last_turn(&a.view) == Some((reply.as_str(), Some(TurnOutcome::Done)))
        })
        .await;
    }
    assert_eq!(
        chat.ask(IpcRequest::NewConversation { agent: None }).await,
        IpcResponse::ConversationOpened
    );
    assert_eq!(
        chat.ask(IpcRequest::OpenConversation { id: conv.clone() })
            .await,
        IpcResponse::ConversationOpened
    );
    chat.until("its history, with older", long, |a| {
        a.view.id.as_deref() == Some(conv.as_str())
            && a.view.has_older
            && a.view.older_from.is_some()
            && a.view.entries.iter().any(|e| {
                matches!(e, ViewEntry::Message(m) if m.text == "m49" && m.state == MessageState::Past)
            })
    })
    .await;
    // The person's numbered texts, oldest first (the fake's replies may repeat, so only these
    // are compared).
    let mine = |entries: &[ViewEntry]| -> Vec<String> {
        entries
            .iter()
            .filter_map(|e| match e {
                ViewEntry::Message(m)
                    if m.text.len() == 3
                        && m.text.starts_with('m')
                        && m.text[1..].parse::<u8>().is_ok() =>
                {
                    Some(m.text.clone())
                }
                _ => None,
            })
            .collect()
    };
    let shown = mine(&chat.view.entries);
    let mut pages = Vec::new();
    let mut before = None;
    loop {
        let IpcResponse::OlderPage(page) = chat.ask(IpcRequest::LoadOlder { before }).await else {
            panic!("not a page");
        };
        assert_eq!(page.conversation, conv);
        assert!(!page.entries.is_empty());
        // `next` exactly when there is more.
        assert_eq!(page.has_more, page.next.is_some(), "{:?}", page.next);
        before = page.next.clone();
        pages.push(page);
        if before.is_none() {
            break;
        }
        assert!(pages.len() < 5, "paging never ends");
    }
    assert!(pages.len() >= 2, "more than one page: {}", pages.len());
    assert!(
        pages
            .last()
            .unwrap()
            .entries
            .iter()
            .any(|e| matches!(e, ViewEntry::Message(m) if m.text == "hold")),
        "the oldest message is on the last page"
    );
    // Oldest page first, then the view: every text sent, once, in order.
    let mut all: Vec<String> = pages.iter().rev().flat_map(|p| mine(&p.entries)).collect();
    let paged = all.clone();
    assert!(
        paged.iter().all(|t| !shown.contains(t)),
        "pages and view share nothing"
    );
    all.extend(shown);
    let want: Vec<String> = (0..SENT).map(|i| format!("m{i:02}")).collect();
    assert_eq!(all, want, "no gap, no repeat");

    // S4 PR 6: «Escuchar» a reply from history. This gateway runs without TTS: the reply is
    // found (the lookup comes first), then 503 `tts_unavailable`.
    let reply = chat
        .view
        .entries
        .iter()
        .rev()
        .find_map(|e| match e {
            ViewEntry::Turn(t) if t.outcome.is_some() => t.history_id.clone(),
            _ => None,
        })
        .expect("a reply from history");
    let listen = |history_id: &str| IpcRequest::Listen {
        conversation: conv.clone(),
        turn_id: None,
        history_id: Some(history_id.to_owned()),
    };
    assert_eq!(chat.ask(listen(&reply)).await, IpcResponse::ListenStarted);
    chat.until("no voice", long, |a| {
        a.view.listen.as_ref().map(|l| l.state) == Some(ListenState::NoVoice)
    })
    .await;
    assert_eq!(
        chat.ask(IpcRequest::StopListening).await,
        IpcResponse::ListenStopped
    );
}

/// The alert that says `text`, if it is listed.
fn alert<'a>(app: &'a App, text: &str) -> Option<&'a AlertView> {
    let mut all = app.alerts.iter().flatten();
    all.find(|a| a.text.as_deref() == Some(text))
}

/// IPC v20 against the real gateway: reminders another device of the person creates ring here, its
/// notification device. Leaves one that goes off during the next `restart`. `false`: this gateway
/// has none of it, and nothing shows.
async fn alerts_for_real(app: &mut App, gw: &mut RealGateway) -> bool {
    let (long, short) = (Duration::from_secs(30), Duration::from_secs(10));
    assert_eq!(
        app.ask(IpcRequest::WatchAlerts).await,
        IpcResponse::AlertsSubscribed
    );
    let other = format!("other {CHOSEN_PASSWORD}");
    if gw.cmd(&other, "other", short).await == "no" {
        app.settle(Duration::from_secs(1)).await;
        assert_eq!((&app.alerts, &app.automations), (&None, &None));
        return false;
    }
    app.until("both lists, empty", long, |a| {
        a.alerts.as_ref().is_some_and(Vec::is_empty)
            && a.automations.as_ref().is_some_and(Vec::is_empty)
    })
    .await;
    assert_eq!(
        app.ask(IpcRequest::SetNotifyDevice { on: true }).await,
        IpcResponse::NotifyDeviceSet
    );

    // It rings here; «Hecho» is for every device.
    gw.cmd("plant 1 uno", "planted", short).await;
    app.until("it rings", long, |a| alert(a, "uno").is_some())
        .await;
    let one = alert(app, "uno").unwrap().clone();
    assert!(one.ring && !one.late, "{one:?}");
    assert_eq!(
        app.ask(IpcRequest::AlertSeen { id: one.id }).await,
        IpcResponse::AlertDone
    );
    app.until("seen", long, |a| alert(a, "uno").is_none()).await;
    assert_eq!(gw.cmd("left", "left", short).await, "0 0");

    // Snoozed: gone, and one like it in ten minutes. Cancelling that empties the list.
    // (The one that went off may stay in the list for a moment: hence its length.)
    gw.cmd("plant 1 dos", "planted", short).await;
    app.until("the second", long, |a| alert(a, "dos").is_some())
        .await;
    let id = alert(app, "dos").unwrap().id.clone();
    assert_eq!(
        app.ask(IpcRequest::SnoozeAlert { id }).await,
        IpcResponse::AlertDone
    );
    app.until("again in ten minutes", long, |a| {
        alert(a, "dos").is_none()
            && matches!(a.automations.as_deref(), Some([t]) if t.duration_s == Some(600))
    })
    .await;
    assert_eq!(gw.cmd("left", "left", short).await, "1 0");
    let again = app.automations.as_ref().unwrap()[0].clone();
    assert_eq!(again.text.as_deref(), Some("dos"));
    assert_eq!(
        app.ask(IpcRequest::CancelAutomation { id: again.id }).await,
        IpcResponse::AlertDone
    );
    app.until("cancelled", long, |a| {
        a.automations.as_ref().is_some_and(Vec::is_empty)
    })
    .await;
    assert_eq!(gw.cmd("left", "left", short).await, "0 0");

    // Seen on the other device: gone here.
    gw.cmd("plant 1 tres", "planted", short).await;
    app.until("the third", long, |a| alert(a, "tres").is_some())
        .await;
    let id = alert(app, "tres").unwrap().id.clone();
    gw.cmd(&format!("seen {id}"), "seen", short).await;
    app.until("seen elsewhere", long, |a| alert(a, "tres").is_none())
        .await;

    // Longer than the gateway takes to stop (15 s at most).
    gw.cmd("plant 20 cuatro", "planted", short).await;
    app.until(
        "listed",
        long,
        |a| matches!(a.automations.as_deref(), Some([t]) if t.text.as_deref() == Some("cuatro")),
    )
    .await;
    true
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn pairing_lifecycle_against_the_real_gateway() {
    let Some(mut gw) = RealGateway::start().await else {
        eprintln!("FOGAR_GATEWAY_DIR not set: real-gateway E2E skipped");
        return;
    };
    let baseline = alive_tasks();
    let (agent, secrets, ipc) = start_agent_dictating(FakeMic::healthy());
    let mut h = agent.health();
    within(
        Duration::from_secs(10),
        h.wait_link(|v| v.state == LinkState::NotPaired),
    )
    .await;
    let mut app = ipc.client().await;

    // A member the admin created; sign in over plain HTTP to loopback, then the session comes up.
    let creds = gw.cmd("user", "user", Duration::from_secs(10)).await;
    let (user, given) = creds.split_once(' ').unwrap();
    let password = CHOSEN_PASSWORD;
    let info = first_login(&mut app, &gw.addr, user, given, password).await;
    assert_eq!(info.user, "Sito");
    assert!(!info.name.is_empty(), "the home's name: {info:?}");
    ready(&mut h, 1).await;

    // S4 PR 4a, the chat over `/events`: with nothing open a text creates a conversation; its
    // `message` and the turn the gateway's fake OpenClaw answers (`ok`: one delta and a final)
    // arrive over the stream; the list shows it; «Nueva», then opening it again shows its
    // history (`GET /conversations/{id}` + `…/messages`).
    let mut chat = App::open(&ipc).await;
    assert_eq!(
        chat.ask(IpcRequest::SendText {
            text: fogar_ports::ipc::UserText("ok".into()),
            interrupt: false,
        })
        .await,
        IpcResponse::TextAccepted
    );
    chat.until("the reply", Duration::from_secs(30), |a| {
        let mine = a.view.entries.iter().any(|e| {
            matches!(e, ViewEntry::Message(m) if m.mine && m.text == "ok" && m.state == MessageState::Delivered)
        });
        let done = a.view.entries.iter().any(|e| {
            matches!(e, ViewEntry::Turn(t) if t.outcome == Some(TurnOutcome::Done) && !t.reply.is_empty())
        });
        mine && done
    })
    .await;
    let id = chat.view.id.clone().expect("the new conversation is open");
    chat.until("listed, not running", Duration::from_secs(30), |a| {
        a.list.iter().any(|c| c.id == id && !c.running)
    })
    .await;
    assert_eq!(
        chat.ask(IpcRequest::NewConversation { agent: None }).await,
        IpcResponse::ConversationOpened
    );
    chat.until("nothing open", Duration::from_secs(10), |a| {
        a.view.id.is_none() && a.view.entries.is_empty()
    })
    .await;
    assert_eq!(
        chat.ask(IpcRequest::OpenConversation { id: id.clone() })
            .await,
        IpcResponse::ConversationOpened
    );
    chat.until("its history", Duration::from_secs(30), |a| {
        a.view.id.as_deref() == Some(id.as_str())
            && a.view.entries.iter().any(|e| {
                matches!(e, ViewEntry::Message(m) if m.text == "ok" && m.state == MessageState::Past)
            })
            && a.view.entries.iter().any(|e| matches!(e, ViewEntry::Turn(t) if !t.reply.is_empty()))
    })
    .await;
    assert_eq!(
        h.snapshot().stats.rest_failures,
        0,
        "also without `/notices`"
    );
    writing_for_real(&mut chat, &mut gw).await;
    // S4 PR 5b: the CI gateway has no STT (`STT_PROVIDER=off`): a take opens, the dictation
    // handshake gets 4901 (not 4000/4003: the handshake itself is right), the take ends, the
    // transcriber shows down, and the next take is refused until the cooldown ends.
    assert_eq!(
        chat.ask(IpcRequest::CaptureStart {
            gesture: CaptureGesture::Toggle,
            mode: CaptureMode::Hold,
            then: CaptureThen::Review,
        })
        .await,
        IpcResponse::CaptureStarted
    );
    chat.until("no transcriber", Duration::from_secs(30), |a| {
        a.view.transcriber == ServiceState::Down && a.view.activity == UserActivity::Idle
    })
    .await;
    assert_eq!(
        chat.ask(IpcRequest::CaptureStart {
            gesture: CaptureGesture::Toggle,
            mode: CaptureMode::Hold,
            then: CaptureThen::Review,
        })
        .await,
        IpcResponse::CaptureRefused(CaptureRefusal::NoTranscriber)
    );
    assert!(
        matches!(h.snapshot().link, LinkState::Ready { session: 1 }),
        "the notification switch reopened `/events`, never a new session"
    );
    drop(chat);
    let mut alerts = App::open(&ipc).await;
    let has_alerts = alerts_for_real(&mut alerts, &mut gw).await;

    // Restart: the `/events` stream ends; the link reconnects by itself once the gateway is
    // back, same token.
    gw.cmd("restart", "restarted", Duration::from_secs(180))
        .await;
    within(
        Duration::from_secs(30),
        h.wait_link(|v| matches!(v.state, LinkState::Ready { session } if session > 1)),
    )
    .await;
    assert_eq!(secrets.account_deletes.load(Ordering::SeqCst), 0);

    if has_alerts {
        // It went off while the gateway was down: there once, and only once.
        alerts
            .until("the one of the restart", Duration::from_secs(30), |a| {
                alert(a, "cuatro").is_some() && a.automations.as_ref().is_some_and(Vec::is_empty)
            })
            .await;
        alerts.settle(Duration::from_secs(2)).await;
        let all = alerts.alerts.as_deref().unwrap();
        assert!(matches!(all, [a] if a.ring), "{all:?}");
        let left = gw.cmd("left", "left", Duration::from_secs(10)).await;
        assert_eq!(left, "0 1");
        eprintln!("alerts E2E: ran against this gateway");
    } else {
        alerts.settle(Duration::from_secs(2)).await;
        assert_eq!((&alerts.alerts, &alerts.automations), (&None, &None));
        eprintln!("alerts E2E: this gateway has none, and nothing showed");
    }
    drop(alerts);
    // The first connection was quiet for too long: the agent closed it.
    app = ipc.client().await;

    // The admin removes the device: the stream is cut, the reopen gets 401, the account is
    // deleted once, no retry.
    gw.cmd("revoke", "revoked", Duration::from_secs(10)).await;
    let v = within(
        Duration::from_secs(10),
        h.wait_link(|v| v.state == LinkState::NotPaired),
    )
    .await;
    assert_eq!(v.last_close.map(|c| c.0), Some(401));
    let attempts = h.snapshot().stats.connect_attempts;
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(phase(&mut app).await, LinkPhase::NotPaired);
    assert_eq!(
        h.snapshot().stats.connect_attempts,
        attempts,
        "no reconnect after revocation"
    );
    assert_eq!(secrets.account_deletes.load(Ordering::SeqCst), 1);

    // Signing in again works (since 5.27 it is the same device).
    login(&mut app, &gw.addr, user, password).await;
    within(
        Duration::from_secs(10),
        h.wait_link(|v| matches!(v.state, LinkState::Ready { .. })),
    )
    .await;

    // Logout: the gateway accepts the token (204) and retires the device; the account is gone.
    // The gateway also closes the live session (4200), which may delete the account first.
    assert!(logout(&mut app).await, "the gateway answered the logout");
    assert!(!secrets.inner.contains(SecretKey::GatewayAccount));
    within(
        Duration::from_secs(10),
        h.wait_link(|v| v.state == LinkState::NotPaired),
    )
    .await;
    assert_eq!(
        gw.cmd("devices", "devices", Duration::from_secs(10)).await,
        "0"
    );

    // An administrator, for what the app's own screens ask (IPC v24).
    let creds = gw.cmd("admin", "admin", Duration::from_secs(10)).await;
    let (user, given) = creds.split_once(' ').unwrap();
    let mut app = ipc.client().await;
    first_login(&mut app, &gw.addr, user, given, CHOSEN_PASSWORD).await;
    within(
        Duration::from_secs(10),
        h.wait_link(|v| matches!(v.state, LinkState::Ready { .. })),
    )
    .await;
    screens_for_real(&ipc).await;
    assert!(logout(&mut app).await, "the gateway answered the logout");
    // Nor can the one who left sign in: with a right password it would ask for a new one.
    let mut app = ipc.client().await;
    let left = try_login(&mut app, &gw.addr, "berta", "inventada-1", None).await;
    assert_eq!(
        left,
        Some(IpcResponse::LoginFailed(LoginFailure::InvalidCredentials))
    );

    drop(app);
    assert!(agent.shutdown(Duration::from_secs(5)).await.clean);
    within(Duration::from_secs(5), async {
        while alive_tasks() != baseline {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await;
    gw.stop().await;
}

/// The relay against the real gateway: people read, an invented one created and deleted, a refusal
/// with its body, the home's vocabulary, the sessions, and the house's record and stream.
async fn screens_for_real(ipc: &FakeIpc) {
    let (status, me) = relay(ipc, Op::Me, None, None).await.unwrap();
    assert_eq!(status, 200);
    assert!(me.contains("\"home:control\""), "{me}");
    // Before 5.33 only the Home Assistant bridge could speak through a device, never a person.
    let speaks = me.contains("\"house.announce\"");
    assert_eq!(me.contains("\"home:announce\""), speaks, "{me}");
    let after = |json: &str, key: &str| {
        let rest = json.split(key).nth(1).unwrap_or_else(|| panic!("{json}"));
        rest.split(['"', ',', '}']).next().unwrap().to_owned()
    };
    let home = after(&me, "\"home\":{\"id\":\"");
    let home = home.as_str();

    let people = || async {
        let (status, body) = relay(ipc, Op::Users, None, None).await.unwrap();
        assert_eq!(status, 200, "{body}");
        body
    };
    assert!(!people().await.contains("berta"));
    let berta = r#"{"username":"berta","display_name":"Berta","password":"inventada-1","role":"member","allowed_agents":null}"#;
    let (status, made) = relay(ipc, Op::UserCreate, None, Some(berta)).await.unwrap();
    assert_eq!(status, 201, "{made}");
    let id = made.split("\"id\":\"").nth(1).unwrap();
    let id = id.split('"').next().unwrap();
    assert!(people().await.contains("berta"));
    let (status, twice) = relay(ipc, Op::UserCreate, None, Some(berta)).await.unwrap();
    assert!((400..500).contains(&status), "{status}");
    assert!(twice.contains("\"detail\""), "{twice}");
    let (status, gone) = relay(ipc, Op::UserDelete, Some(id), None).await.unwrap();
    assert_eq!((status, gone.as_str()), (204, ""));
    // She is out at once; the list keeps her for a while, in case the home takes it back.
    let list: serde_json::Value = serde_json::from_str(&people().await).unwrap();
    let list = list.as_array().unwrap();
    let berta = list.iter().find(|p| p["id"] == id).unwrap();
    assert_eq!(berta["is_active"], false, "{berta}");
    assert!(berta["purge_at"].is_string(), "{berta}");

    // The voice's configuration carries the `etag` its write asks for.
    let (status, voice) = relay(ipc, Op::Voice, None, None).await.unwrap();
    assert_eq!(status, 200, "{voice}");
    assert!(voice.contains("\"etag\""), "{voice}");

    for (list, add, delete, body) in [
        (
            Op::HomeTerms,
            Op::HomeTermAdd,
            Op::HomeTermDelete,
            r#"{"term":"Fogarín"}"#,
        ),
        (
            Op::HomeRules,
            Op::HomeRuleAdd,
            Op::HomeRuleDelete,
            r#"{"from":"fogarin","to":"Fogarín"}"#,
        ),
    ] {
        let (status, row) = relay(ipc, add, Some(home), Some(body)).await.unwrap();
        assert_eq!(status, 201, "{row}");
        let (status, rows) = relay(ipc, list, Some(home), None).await.unwrap();
        assert!(status == 200 && rows.contains("Fogarín"), "{rows}");
        let mut app = ipc.client().await;
        let gone = app
            .request(IpcRequest::GatewayCall {
                op: delete,
                id: Some(home.into()),
                sub: Some(after(&row, "\"id\":")),
                body: None,
            })
            .await;
        assert!(
            matches!(gone, Some(IpcResponse::GatewayPart { status: 204, .. })),
            "{gone:?}"
        );
        let (_, rows) = relay(ipc, list, Some(home), None).await.unwrap();
        assert_eq!(rows, "[]");
    }
    let (status, sessions) = relay(ipc, Op::Sessions, None, None).await.unwrap();
    assert_eq!(status, 200, "{sessions}");
    let (status, done) = relay(ipc, Op::HouseActivity, None, None).await.unwrap();
    assert_eq!((status, done.as_str()), (200, r#"{"actions":[]}"#));
    // No Home Assistant and no such device here: the refusals of who may do it.
    for (op, id, body, code) in [
        (
            Op::HousePolicyDelete,
            "lock.entrada",
            None,
            "entity_not_found",
        ),
        (
            Op::HousePolicySet,
            "lock.entrada",
            Some(r#"{"mode":"blocked"}"#),
            "ha_unavailable",
        ),
        (
            Op::DeviceSay,
            "d-9",
            Some(r#"{"text":"hola"}"#),
            if speaks {
                "device_not_found"
            } else {
                "missing_scope"
            },
        ),
        // No voice session was opened here.
        (Op::Session, "s-9", None, "Session not found"),
    ] {
        let (status, body) = relay(ipc, op, Some(id), body).await.unwrap();
        assert!(body.contains(code), "{op:?} {status} {body}");
    }

    let mut house = ipc.client().await;
    let first = house
        .request(gateway_call(Op::HouseStream, None, None))
        .await;
    let Some(IpcResponse::GatewayPart {
        status,
        text,
        last: false,
    }) = first
    else {
        panic!("{first:?}");
    };
    assert_eq!(status, 200);
    assert!(text.as_str().starts_with("retry:"), "{}", text.as_str());
}

/// The relay over real sockets: a read, a write, an error with its body, a body of many frames,
/// the deadline, a message with a file and that file, and the house's stream ended by each side.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn screens_against_the_mock_gateway() {
    let gw = MockGateway::start(MockConfig::default()).await.unwrap();
    let hub = EventsHub::new();
    let routes = gw.routes();
    hub.install(&routes);
    routes.set("POST", "/auth/login", 201, login_ok("key-1"));
    let mut cfg = fast_config();
    cfg.http_timeout = Duration::from_secs(2);
    let (agent, _secrets, ipc) = start_agent_with(cfg);
    let mut h = agent.health();
    let ask = |op, id, body| relay(&ipc, op, id, body);
    assert_eq!(
        ask(Op::Users, None, None).await,
        Err(GatewayFailure::Offline)
    );
    let mut app = ipc.client().await;
    login(&mut app, &gw.addr().to_string(), "sito", "contraseña-1").await;
    ready(&mut h, 1).await;

    let big = format!("[\"{}\"]", "ñ\\n🔥".repeat(30_000));
    routes.set("GET", "/home/devices", 200, big.clone());
    assert!(ask(Op::Devices, None, None).await == Ok((200, big)));

    routes.set("PUT", "/home/users/u-9/password", 204, "");
    let body = r#"{"new_password":"inventada-2"}"#;
    assert_eq!(
        ask(Op::UserPassword, Some("u-9"), Some(body)).await,
        Ok((204, String::new()))
    );
    let sent = routes.seen().pop().unwrap();
    assert_eq!(
        (
            sent.method.as_str(),
            sent.path.as_str(),
            sent.body.as_slice()
        ),
        ("PUT", "/home/users/u-9/password", body.as_bytes())
    );
    assert_eq!(sent.authorization.as_deref(), Some("Bearer key-1"));

    let no = r#"{"detail":{"code":"last_owner"}}"#;
    routes.set("DELETE", "/home/users/u-1", 409, no);
    assert_eq!(
        ask(Op::UserDelete, Some("u-1"), None).await,
        Ok((409, no.into()))
    );

    routes.set_delayed("GET", "/home", 200, "{}", Duration::from_secs(30));
    assert_eq!(
        ask(Op::Home, None, None).await,
        Err(GatewayFailure::Timeout)
    );

    // A file: up in parts, each when asked for, and back the same.
    hub.seed_conversation("c-9", "Nueve");
    hub.set_config(|c| c.reply_files = vec![vec![ReplyFile::pdf("a.pdf", b"%PDF-a")]]);
    let data = "QUJD".repeat(256 * 1024);
    let json = format!(
        r#"{{"text":"mira","attachments":[{{"name":"a.txt","mime":"text/plain","data":"{data}"}}]}}"#
    );
    let mut up = ipc.client().await;
    let wait = Duration::from_secs(20);
    let mut next = within(
        wait,
        up.request(gateway_call(Op::MessageSend, Some("c-9"), None)),
    )
    .await;
    let mut parts = json.as_bytes().chunks(GATEWAY_PART_MAX_BYTES).peekable();
    while let Some(b) = parts.next() {
        assert_eq!(next, Some(IpcResponse::GatewayNext));
        let body = IpcRequest::GatewayBody {
            text: GatewayText::new(std::str::from_utf8(b).unwrap().into()),
            last: parts.peek().is_none(),
        };
        next = within(wait, up.request(body)).await;
    }
    let Some(IpcResponse::GatewayPart { status, text, last }) = next else {
        panic!("{next:?}");
    };
    assert_eq!((status, last), (202, true), "{}", text.as_str());
    let sent = routes.seen().into_iter().rfind(|r| r.method == "POST");
    assert!(sent.unwrap().body == json.as_bytes(), "not the same body");
    let id = text.as_str().split('"').nth(3).unwrap();
    let fetch = async |sub: String| {
        let mut get = gateway_call(Op::MessageFile, Some("c-9"), None);
        if let IpcRequest::GatewayCall { sub: to, .. } = &mut get {
            *to = Some(sub);
        }
        let mut down = ipc.client().await;
        let mut next = within(wait, down.request(get)).await;
        let mut back = String::new();
        while let Some(IpcResponse::GatewayPart { status, text, last }) = next {
            assert_eq!(status, 200, "{}", text.as_str());
            back.push_str(text.as_str());
            if last {
                break;
            }
            next = within(wait, down.next()).await;
        }
        back
    };
    assert!(fetch(format!("{id}/0")).await == data, "not the same file");

    // And the one the agent leaves in its reply: the conversation says how to ask for it.
    let open = IpcRequest::OpenConversation { id: "c-9".into() };
    assert_eq!(
        within(wait, app.request(open)).await,
        Some(IpcResponse::ConversationOpened)
    );
    let left = within(wait, async {
        loop {
            let entries = h.conversation().entries;
            let found = entries.into_iter().find_map(|e| match e {
                ViewEntry::Turn(t) => t.files.into_iter().next(),
                _ => None,
            });
            match found {
                Some(f) => break f,
                None => tokio::time::sleep(Duration::from_millis(10)).await,
            }
        }
    })
    .await;
    assert_eq!((left.name.as_str(), left.size), ("a.pdf", 6));
    let sub = format!("{}/{}", left.message_id.unwrap(), left.index.unwrap());
    assert_eq!(fetch(sub).await, "JVBERi1h");

    // The gateway ends it.
    let sse = |s: &str| StreamStep::Bytes(s.as_bytes().to_vec());
    routes.set_stream(
        "GET",
        "/home/ha/stream",
        200,
        vec![sse("event: status\n\n"), sse("event: snapshot\n\n")],
    );
    assert_eq!(
        ask(Op::HouseStream, None, None).await,
        Ok((200, "event: status\n\nevent: snapshot\n\n".into()))
    );
    let sent = routes.seen().pop().unwrap();
    assert_eq!(sent.accept.as_deref(), Some("text/event-stream"));

    // The app ends it: the socket to the gateway closes.
    routes.set_stream(
        "GET",
        "/home/ha/stream",
        200,
        vec![sse(": ping\n\n"), StreamStep::HoldOpen],
    );
    let mut house = ipc.client().await;
    let first = house
        .request(gateway_call(Op::HouseStream, None, None))
        .await;
    assert!(
        matches!(first, Some(IpcResponse::GatewayPart { last: false, .. })),
        "{first:?}"
    );
    let before = routes.disconnects();
    drop(house);
    within(Duration::from_secs(2), async {
        while routes.disconnects() == before {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await;
    drop(app);
    assert!(agent.shutdown(Duration::from_secs(5)).await.clean);
}
