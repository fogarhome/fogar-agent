//! Engine acceptance (S4 PR 4a Task 4), paused time over the `/events` hub. In-crate: these
//! drive engine commands directly (the IPC side is `tests/conversation.rs`).
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::disallowed_methods)]

use super::*;
use crate::{
    Agent, HealthProbe, account,
    capture::CaptureGate,
    conversation::{Entry, MsgStatus},
    link::Api,
    queues::{self, ByteBudget},
    stats::LinkState,
};
use fogar_ports::{
    gateway::GatewayAddr,
    gateway_http::GatewayOp,
    ipc::{
        APPROVAL_SUMMARY_MAX_BYTES, APPROVAL_TITLE_MAX_BYTES, ApprovalRisk, CaptureGesture,
        GatewayText, IpcRequest, IpcResponse, ListState, MessageState, TurnOutcome, TurnSource,
        ViewEntry,
    },
};
use fogar_proto::events::decode_event;
use fogar_testkit::{
    EventsHub, FakeGatewayHttp, FakeGatewayLink, FakeIpc, FakeMic, FakeSpeaker, HttpRoutes,
    MemorySecretStore, MockConfig, Scope, TestClock, gateway::SeenRequest,
};
use std::convert::Infallible;
use std::time::Duration;

const GW: &str = "127.0.0.1:8004";

struct Rig {
    agent: Agent<TestClock>,
    health: HealthProbe,
    hub: EventsHub,
    routes: HttpRoutes,
    mic: FakeMic,
    speaker: FakeSpeaker,
}

fn rig_with(setup: impl FnOnce(&EventsHub, &HttpRoutes)) -> Rig {
    rig_on(None, setup)
}

fn rig_on(ipc: Option<FakeIpc>, setup: impl FnOnce(&EventsHub, &HttpRoutes)) -> Rig {
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    setup(&hub, &routes);
    // Signed in as the hub's own device (`notify_client_id` names it).
    let secrets = MemorySecretStore::default();
    let record = account::AccountRecord::new(
        GatewayAddr::parse(GW).unwrap(),
        "dev-mac".into(),
        "k".to_owned().into(),
    );
    account::store_for_test(&secrets, &record);
    let mic = FakeMic::healthy();
    let speaker = FakeSpeaker::healthy();
    let agent = crate::agent::start_for_test(
        FakeGatewayHttp::at(routes.clone(), GatewayAddr::parse(GW).unwrap()),
        Arc::new(secrets),
        mic.clone(),
        speaker.clone(),
        ipc,
    );
    Rig {
        health: agent.health(),
        agent,
        hub,
        routes,
        mic,
        speaker,
    }
}

fn rig() -> Rig {
    rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.seed_history("c-1", "user", "pon la serie");
        hub.seed_history("c-1", "assistant", "puesta");
    })
}

async fn eventually(what: &str, mut cond: impl FnMut() -> bool) {
    let r = tokio::time::timeout(Duration::from_secs(60), async {
        while !cond() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await;
    assert!(r.is_ok(), "never: {what}");
}

impl Rig {
    async fn ready(&mut self) {
        let mut h = self.health.clone();
        tokio::time::timeout(
            Duration::from_secs(60),
            h.wait_link(|v| matches!(v.state, LinkState::Ready { .. })),
        )
        .await
        .unwrap();
        // The fresh link's list (and `/auth/me`) settle.
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    async fn cmd<R>(&self, make: impl FnOnce(oneshot::Sender<R>) -> Command) -> Option<R> {
        let (tx, rx) = oneshot::channel();
        self.agent.cmds.send(make(tx)).await.unwrap();
        tokio::time::timeout(Duration::from_secs(30), rx)
            .await
            .unwrap()
            .ok()
    }
    async fn open(&self, id: &str) {
        self.cmd(|tx| Command::Open(id.into(), tx)).await.unwrap();
        let id = id.to_owned();
        let h = self.health.clone();
        eventually("open", || {
            h.chat()
                .open
                .as_ref()
                .is_some_and(|o| o.id == id && o.is_live())
        })
        .await;
    }
    /// Answered once the call is admitted; returns after it ran.
    async fn send(&self, text: &str) -> Option<Result<(), TextRefusal>> {
        let r = self
            .cmd(|tx| Command::SendText(text.into(), false, tx))
            .await;
        tokio::time::sleep(Duration::from_millis(1)).await;
        r
    }
    /// «Enviar ya».
    async fn send_now(&self, text: &str) -> Option<Result<(), TextRefusal>> {
        let r = self
            .cmd(|tx| Command::SendText(text.into(), true, tx))
            .await;
        tokio::time::sleep(Duration::from_millis(1)).await;
        r
    }
    async fn new_conv(&self, agent: Option<&str>) -> Option<Result<(), ActionRefusal>> {
        self.cmd(|tx| Command::New(agent.map(str::to_owned), tx))
            .await
    }
    async fn older(&self) -> Option<Result<Box<OlderPage>, ActionRefusal>> {
        self.older_before(None).await
    }
    async fn older_before(
        &self,
        before: Option<&str>,
    ) -> Option<Result<Box<OlderPage>, ActionRefusal>> {
        self.cmd(|tx| Command::LoadOlder(before.map(str::to_owned), tx))
            .await
    }
    async fn set_notify(&self, on: bool) -> Option<Result<(), ActionRefusal>> {
        self.cmd(|tx| Command::SetNotify(on, tx)).await
    }
    async fn withdraw(&self, id: &str) -> Option<Result<(), ActionRefusal>> {
        self.cmd(|tx| Command::Withdraw(id.into(), tx)).await
    }
    /// The run id of the shown message with `text`.
    fn msg_id(&self, text: &str) -> Option<String> {
        self.entries().iter().rev().find_map(|e| match e {
            Entry::Msg(m) if m.text == text && !m.id.is_empty() => Some(m.id.clone()),
            _ => None,
        })
    }
    async fn cancel(&self) -> Option<bool> {
        let r = self.cmd(Command::Cancel).await;
        tokio::time::sleep(Duration::from_millis(1)).await;
        r
    }
    fn entries(&self) -> Vec<Entry> {
        self.health
            .chat()
            .open
            .map(|o| o.entries)
            .unwrap_or_default()
    }
    /// `(message, reply)` pairs of the view.
    fn shown(&self) -> Vec<(String, String)> {
        crate::conversation::pairs(&self.health.conversation())
    }
    fn last_turn(&self) -> Option<fogar_ports::ipc::TurnView> {
        crate::conversation::last_turn(&self.health.conversation()).cloned()
    }
    fn calls(&self, method: &str, prefix: &str) -> Vec<SeenRequest> {
        self.routes
            .seen()
            .into_iter()
            .filter(|r| r.method == method && r.path.starts_with(prefix))
            .collect()
    }
    async fn stop(self) {
        assert!(self.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

fn pair(m: &str, r: &str) -> (String, String) {
    (m.to_owned(), r.to_owned())
}

#[tokio::test(start_paused = true)]
async fn list_open_and_create_without_agent() {
    let mut r = rig();
    r.ready().await;
    let chat = r.health.chat();
    assert_eq!(chat.list.len(), 1);
    assert_eq!(
        (chat.list[0].id.as_str(), chat.list[0].title.as_deref()),
        ("c-1", Some("Serie"))
    );
    assert_eq!(r.calls("GET", "/auth/me").len(), 1, "once per account");
    // Nothing open: the text creates a conversation (no agent: the gateway's default).
    assert_eq!(r.send("hola").await, Some(Ok(())));
    let creates = r.calls("POST", "/conversations");
    assert_eq!(creates.len(), 1);
    let body: serde_json::Value = serde_json::from_slice(&creates[0].body).unwrap();
    assert_eq!(body, serde_json::json!({"message": "hola"}));
    eventually("reply", || r.shown() == [pair("hola", "Hola mundo")]).await;
    let chat = r.health.chat();
    assert_eq!(chat.list[0].id, chat.open_id().unwrap(), "new one on top");
    assert_eq!(chat.list.len(), 2);
    // Opening another shows its history.
    r.open("c-1").await;
    assert_eq!(r.shown(), [pair("pon la serie", "puesta")]);
    assert_eq!(
        r.calls("GET", "/conversations/c-1/messages")[0].path,
        "/conversations/c-1/messages?limit=50"
    );
    // The next text goes to the open one.
    assert_eq!(r.send("otra").await, Some(Ok(())));
    assert_eq!(r.calls("POST", "/conversations/c-1/messages").len(), 1);
    eventually("second", || {
        r.shown() == [pair("pon la serie", "puesta"), pair("otra", "Hola mundo")]
    })
    .await;
    r.stop().await;
}

/// «Nueva»: nothing open, and a late state reply of the conversation it left never brings
/// that one back.
#[tokio::test(start_paused = true)]
async fn new_conversation_ignores_a_late_open() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "Serie");
        routes.set_delayed(
            "GET",
            "/conversations/c-1?messages=50",
            200,
            r#"{"id":"c-1","agent":"main","created_at":"x","turn":null,"pending":[],"as_of":0}"#,
            Duration::from_secs(3),
        );
    });
    r.ready().await;
    r.cmd(|tx| Command::Open("c-1".into(), tx)).await.unwrap();
    eventually("opening", || r.health.conversation().id.is_some()).await;
    r.new_conv(None).await.unwrap().unwrap();
    tokio::time::sleep(Duration::from_secs(30)).await;
    let v = r.health.conversation();
    assert_eq!((v.id, v.entries.len()), (None, 0));
    assert!(r.health.chat().open.is_none());
    r.stop().await;
}

/// A create that fails with nothing open is shown (failed), and «Nueva» clears it.
#[tokio::test(start_paused = true)]
async fn failed_create_is_shown() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "Serie");
        routes.set("POST", "/conversations", 500, "{}");
    });
    r.ready().await;
    assert_eq!(r.send("hola").await, Some(Ok(())));
    eventually("failed shown", || {
        matches!(r.health.conversation().entries.as_slice(),
            [ViewEntry::Message(m)] if m.text == "hola" && m.mine && m.state == MessageState::Failed)
    })
    .await;
    assert_eq!(r.health.conversation().id, None);
    r.new_conv(None).await.unwrap().unwrap();
    eventually("cleared", || r.health.conversation().entries.is_empty()).await;
    r.stop().await;
}

#[tokio::test(start_paused = true)]
async fn send_with_a_turn_running_is_pending_then_delivered() {
    let mut r = rig();
    r.hub.set_reply(&["a", "b", "c"], Duration::from_secs(2));
    r.ready().await;
    r.open("c-1").await;
    r.send("uno").await.unwrap().unwrap();
    eventually("turn runs", || r.health.chat().list[0].running).await;
    r.send("dos").await.unwrap().unwrap();
    let status = |r: &Rig| {
        r.entries().iter().rev().find_map(|e| match e {
            Entry::Msg(m) if m.text == "dos" => Some(m.status),
            _ => None,
        })
    };
    eventually("pending", || status(&r) == Some(MsgStatus::Pending)).await;
    eventually("delivered", || status(&r) == Some(MsgStatus::Delivered)).await;
    eventually("both replied", || {
        r.shown()[1..] == [pair("uno", "abc"), pair("dos", "abc")]
    })
    .await;
    assert!(!r.health.chat().list[0].running);
    r.stop().await;
}

#[tokio::test(start_paused = true)]
async fn other_device_message_shows_its_name() {
    let mut r = rig();
    r.ready().await;
    r.open("c-1").await;
    r.hub.other_device_send("c-1", "desde la cocina");
    eventually("shown", || r.shown().len() == 2).await;
    let Entry::Msg(m) = &r.entries()[2] else {
        panic!("{:?}", r.entries())
    };
    assert_eq!((m.mine, m.from_name.as_deref()), (false, Some("Cocina")));
    r.stop().await;
}

/// A `resync` (the gateway lost our place) fetches the list and the open conversation again; a
/// plain rotation fetches nothing.
#[tokio::test(start_paused = true)]
async fn resync_refetches() {
    let mut r = rig();
    r.ready().await;
    r.open("c-1").await;
    tokio::time::sleep(Duration::from_secs(60)).await; // rotations
    let before = (
        r.calls("GET", "/conversations").len(),
        r.calls("GET", "/auth/me").len(),
    );
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert_eq!(
        (
            r.calls("GET", "/conversations").len(),
            r.calls("GET", "/auth/me").len()
        ),
        before,
        "rotations fetch nothing"
    );
    // A whole turn the link misses, then the gateway forgets our place.
    r.hub.go_silent();
    r.hub.other_device_send("c-1", "perdido");
    tokio::time::sleep(Duration::from_secs(5)).await;
    r.hub.forget_buffer();
    eventually("resync", || r.health.snapshot().stats.events_resync == 1).await;
    eventually("refetched", || {
        r.calls("GET", "/conversations").len() >= before.0 + 3
            && r.health.chat().open.unwrap().is_live()
    })
    .await;
    assert_eq!(
        r.calls("GET", "/auth/me").len(),
        before.1,
        "not per attempt"
    );
    assert_eq!(r.shown()[1], pair("perdido", "Hola mundo"), "from history");
    r.stop().await;
}

/// Review focus 1: a conversation opened while its turn streams shows the message and the whole
/// reply once.
///
/// Known gap (GUESSED, gateway side): opened between a message going `delivered` and its turn
/// starting (the hub's 200 ms `first_token_after`), the message is in neither the state's
/// `pending` nor the history, so only its reply shows. Not covered here; reported.
#[tokio::test(start_paused = true)]
async fn open_during_live_events_loses_nothing() {
    for wait_ms in [250, 700, 1_300, 2_100, 4_000] {
        let mut r = rig();
        r.hub
            .set_reply(&["uno ", "dos ", "tres"], Duration::from_millis(500));
        r.ready().await;
        r.hub.other_device_send("c-1", "cuenta");
        tokio::time::sleep(Duration::from_millis(wait_ms)).await;
        r.open("c-1").await;
        eventually("done", || {
            r.last_turn().unwrap().outcome == Some(TurnOutcome::Done) && r.shown().len() == 2
        })
        .await;
        tokio::time::sleep(Duration::from_secs(5)).await;
        assert_eq!(
            r.shown(),
            [
                pair("pon la serie", "puesta"),
                pair("cuenta", "uno dos tres")
            ],
            "opened after {wait_ms} ms"
        );
        r.stop().await;
    }
}

#[tokio::test(start_paused = true)]
async fn stop_a_turn_started_elsewhere() {
    let mut r = rig();
    r.hub.set_reply(&["a", "b", "c"], Duration::from_secs(5));
    r.ready().await;
    r.open("c-1").await;
    r.hub.other_device_send("c-1", "larga");
    eventually("running", || {
        r.last_turn().unwrap().turn_id.starts_with("turn")
    })
    .await;
    let turn = r.last_turn().unwrap().turn_id;
    assert_eq!(r.cancel().await, Some(true));
    let calls = r.calls("POST", "/conversations/c-1/cancel");
    assert_eq!(calls.len(), 1);
    // 5.1: only that turn (a turn that just ended never takes the next message with it).
    let body: serde_json::Value = serde_json::from_slice(&calls[0].body).unwrap();
    assert_eq!(body, serde_json::json!({ "turn_id": turn }));
    eventually("cancelled", || {
        r.last_turn().unwrap().outcome == Some(TurnOutcome::Cancelled)
    })
    .await;
    assert!(!r.health.chat().list[0].running);
    r.stop().await;
}

/// Sito: a withdrawn message disappears (here: «stop» before its turn started withdraws it).
#[tokio::test(start_paused = true)]
async fn withdrawn_message_disappears() {
    let mut r = rig();
    r.ready().await;
    r.open("c-1").await;
    r.send("me arrepiento").await.unwrap().unwrap();
    eventually("shown", || r.shown().len() == 2).await;
    r.cancel().await.unwrap();
    // No turn running: no body, the gateway withdraws the head message.
    assert!(
        r.calls("POST", "/conversations/c-1/cancel")[0]
            .body
            .is_empty()
    );
    eventually("gone", || r.shown().len() == 1).await;
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert_eq!(r.shown(), [pair("pon la serie", "puesta")]);
    r.stop().await;
}

#[tokio::test(start_paused = true)]
async fn list_marks_running_and_moves_to_top() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "uno");
        hub.seed_conversation("c-2", "dos");
    });
    r.hub.set_reply(&["a"], Duration::from_secs(3));
    r.ready().await;
    let ids = |r: &Rig| -> Vec<(String, bool)> {
        r.health
            .chat()
            .list
            .into_iter()
            .map(|c| (c.id, c.running))
            .collect()
    };
    assert_eq!(ids(&r), [("c-2".into(), false), ("c-1".into(), false)]);
    r.hub.other_device_send("c-1", "hola");
    eventually("running on top", || {
        ids(&r) == [("c-1".into(), true), ("c-2".into(), false)]
    })
    .await;
    // The UI's list (its own watch) says the same.
    let ui: Vec<(String, bool)> = r
        .health
        .list
        .borrow()
        .conversations
        .iter()
        .map(|c| (c.id.clone(), c.running))
        .collect();
    assert_eq!(ui, ids(&r));
    eventually("ended", || ids(&r)[0] == ("c-1".into(), false)).await;
    // A conversation created elsewhere: the list is fetched once (debounced).
    let list_reads = |r: &Rig| {
        r.calls("GET", "/conversations")
            .iter()
            .filter(|c| c.path == "/conversations")
            .count()
    };
    let lists = list_reads(&r);
    let c3 = {
        let c = fogar_ports::gateway_http::HttpCall::CreateConversation;
        let http = FakeGatewayHttp::at(r.routes.clone(), GatewayAddr::parse(GW).unwrap());
        let body = br#"{"message":"desde otro"}"#.to_vec();
        let rep = http
            .request(
                &GatewayAddr::parse(GW).unwrap(),
                &c,
                Some(&"k".to_owned().into()),
                Some(body.into()),
            )
            .await
            .unwrap();
        serde_json::from_slice::<serde_json::Value>(&rep.body).unwrap()["id"]
            .as_str()
            .unwrap()
            .to_owned()
    };
    eventually("listed", || ids(&r).iter().any(|(id, _)| *id == c3)).await;
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert_eq!(list_reads(&r), lists + 1);
    r.stop().await;
}

#[tokio::test(start_paused = true)]
async fn view_stays_within_48_kib() {
    let mut r = rig();
    let big = "é".repeat(4000);
    r.hub.set_reply(&[&big, &big, &big], Duration::ZERO);
    r.ready().await;
    r.open("c-1").await;
    for i in 0..30 {
        r.hub.other_device_send("c-1", &format!("vez {i}"));
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    let v = r.health.conversation();
    assert!(v.entries.len() <= crate::conversation::MAX_ENTRIES);
    let shown = r.shown();
    let text: usize = shown.iter().map(|(m, t)| m.len() + t.len()).sum();
    assert!(
        text <= fogar_ports::ipc::CONVERSATION_MAX_TEXT_BYTES,
        "{text}"
    );
    assert_eq!(shown.last().unwrap().0, "vez 29");
    r.stop().await;
}

/// Review focus 6: push audio never reaches the speaker; the push text shows.
#[tokio::test(start_paused = true)]
async fn push_audio_never_plays() {
    let mut r = rig();
    r.hub.set_config(|c| c.audio_to_all = true);
    r.ready().await;
    r.open("c-1").await;
    r.hub.push("c-1", "recordatorio", true);
    eventually("shown", || r.shown().len() == 2).await;
    tokio::time::sleep(Duration::from_secs(10)).await;
    assert_eq!(r.shown()[1], pair("", "recordatorio"));
    assert_eq!(r.speaker.snapshot().opens, 0);
    assert_eq!(r.health.snapshot().stats.events_audio_dropped, 1);
    r.stop().await;
}

/// PR 3 carry-over: `403 missing_scope` on a write is posted once, shown as failed, and every
/// later write is refused without a call. The scope goes after `/auth/me` was read (the hub's
/// `/auth/me` reports the effective scopes, review M1: from the start it refuses up front).
#[tokio::test(start_paused = true)]
async fn missing_scope_on_send_is_refused_once() {
    let mut r = rig_with(|hub, _| hub.seed_conversation("c-1", "Serie"));
    r.ready().await;
    r.open("c-1").await;
    r.hub.missing_scope(Scope::Write);
    assert_eq!(r.send("hola").await, Some(Ok(())));
    eventually("failed", || {
        r.health.conversation().entries.last().is_some_and(|e| {
            matches!(e, ViewEntry::Message(m) if m.state == MessageState::Failed
                && m.error_code.as_deref() == Some("missing_scope"))
        })
    })
    .await;
    assert!(r.health.conversation().read_only);
    assert_eq!(r.send("otra").await, Some(Err(TextRefusal::MissingScope)));
    assert_eq!(r.cancel().await, Some(true));
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(r.calls("POST", "/conversations").len(), 1, "never retried");
    let s = r.health.snapshot().stats;
    assert_eq!(s.writes_missing_scope, 1);
    r.stop().await;
}

/// PR 3 carry-over: `/auth/me` without `conversations:write` refuses writes before any call.
#[tokio::test(start_paused = true)]
async fn auth_me_without_write_scope_refuses_sends() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "Serie");
        routes.set(
            "GET",
            "/auth/me",
            200,
            r#"{"user":{"id":"u","username":"s","display_name":"S","role":"member"},"scopes":["conversations:read"]}"#,
        );
    });
    r.ready().await;
    assert!(r.health.conversation().read_only);
    assert_eq!(r.send("hola").await, Some(Err(TextRefusal::MissingScope)));
    assert!(r.calls("POST", "/conversations").is_empty());
    r.stop().await;
}

/// Review L5: a command the IPC abandoned (its reply dropped, as after an engine stall) is
/// never run late.
#[tokio::test(start_paused = true)]
async fn abandoned_command_is_not_run_late() {
    let mut r = rig();
    r.ready().await;
    r.open("c-1").await;
    let (tx, rx) = oneshot::channel();
    drop(rx);
    r.agent
        .cmds
        .send(Command::SendText("tarde".into(), false, tx))
        .await
        .unwrap();
    let (tx, rx) = oneshot::channel();
    drop(rx);
    r.agent.cmds.send(Command::Cancel(tx)).await.unwrap();
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert!(r.calls("POST", "/conversations").is_empty());
    r.stop().await;
}

/// S4 PR 5b: with the link up the transcriber is up and a take opens (one dictation), then
/// discarding it closes the microphone.
#[tokio::test(start_paused = true)]
async fn a_take_opens_once_the_link_is_up() {
    let mut r = rig();
    r.ready().await;
    let (_owner, owner) = oneshot::channel::<Infallible>();
    let start = Start::UserAct(crate::ipc::UserAct::for_test(CaptureGesture::Toggle));
    let got = r
        .cmd(|reply| Command::CaptureStart {
            start,
            owner,
            outlet: Outlet {
                level: tokio::sync::watch::channel(0).0,
                dictated: oneshot::channel().0,
            },
            reply,
        })
        .await;
    assert_eq!(got, Some(Ok(())));
    assert_eq!(r.mic.opens(), 1);
    assert_eq!(r.health.conversation().transcriber, ServiceState::Up);
    assert_eq!(r.health.snapshot().stats.dictations_started, 1);
    let ended = r
        .cmd(|reply| Command::CaptureEnd(CaptureThen::Discard, reply))
        .await;
    assert_eq!(ended, Some(()));
    eventually("the microphone closes", || !r.mic.is_open()).await;
    r.stop().await;
}

// ---- Task 4 review ----------------------------------------------------------------------

/// Texts of the open conversation, messages and replies in order.
fn order(r: &Rig) -> Vec<String> {
    r.entries()
        .into_iter()
        .map(|e| match e {
            Entry::Msg(m) => m.text,
            Entry::Turn(t) => t.reply,
        })
        .collect()
}

/// A failed (or unknown) entry of mine, with its code.
fn failed(r: &Rig) -> Vec<(String, Option<String>)> {
    r.entries()
        .into_iter()
        .filter_map(|e| match e {
            Entry::Msg(m) if m.status == MsgStatus::Failed => Some((m.text, m.error_code)),
            _ => None,
        })
        .collect()
}

/// Review H1: two texts typed during a reply; each reply shows right after its own message.
#[tokio::test(start_paused = true)]
async fn texts_typed_during_a_reply_each_get_theirs_next() {
    let mut r = rig();
    r.hub.set_reply(&["a", "b", "c"], Duration::from_secs(1));
    r.ready().await;
    r.open("c-1").await;
    r.send("uno").await.unwrap().unwrap();
    eventually("running", || r.health.chat().list[0].running).await;
    r.send("dos").await.unwrap().unwrap();
    r.send("tres").await.unwrap().unwrap();
    eventually("three replies", || {
        order(&r)[2..] == ["uno", "abc", "dos", "abc", "tres", "abc"]
    })
    .await;
    r.stop().await;
}

/// Review M1: a `turn_end` the link never saw (the gateway forgot our place) leaves no
/// «running» mark after the resync.
#[tokio::test(start_paused = true)]
async fn resync_forgets_running_marks() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "uno");
        hub.seed_conversation("c-2", "dos");
    });
    r.hub.set_reply(&["a", "b", "c"], Duration::from_secs(3));
    r.ready().await;
    r.hub.other_device_send("c-2", "larga");
    eventually("running", || r.health.chat().list[0].running).await;
    r.hub.go_silent();
    tokio::time::sleep(Duration::from_secs(15)).await; // the turn ends unseen
    r.hub.forget_buffer();
    eventually("resync", || r.health.snapshot().stats.events_resync == 1).await;
    eventually("no stale mark", || {
        r.health.chat().list.iter().all(|c| !c.running)
    })
    .await;
    r.stop().await;
}

/// Review M2a: a post with no answer within our deadline may have arrived: «unknown», not
/// «not sent».
#[tokio::test(start_paused = true)]
async fn a_post_past_the_deadline_is_unknown() {
    let mut r = rig();
    r.routes.set_delayed(
        "POST",
        "/conversations/c-1/messages",
        202,
        r#"{"message_id":"run-x"}"#,
        Duration::from_secs(60),
    );
    r.ready().await;
    r.open("c-1").await;
    r.send("hola").await.unwrap().unwrap();
    eventually("failed", || !failed(&r).is_empty()).await;
    assert_eq!(failed(&r), [("hola".into(), Some("unknown".into()))]);
    r.stop().await;
}

/// Review M2b: a failure shows only in the conversation it was posted to.
#[tokio::test(start_paused = true)]
async fn a_failed_post_shows_only_in_its_conversation() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "uno");
        hub.seed_conversation("c-2", "dos");
        // Fails only after the other conversation is open (a real race).
        routes.set_delayed(
            "POST",
            "/conversations/c-1/messages",
            500,
            "{}",
            Duration::from_secs(1),
        );
    });
    r.ready().await;
    r.open("c-1").await;
    r.cmd(|tx| Command::SendText("hola".into(), false, tx))
        .await
        .unwrap()
        .unwrap();
    // Another one opened before the answer is handled.
    r.cmd(|tx| Command::Open("c-2".into(), tx)).await.unwrap();
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert_eq!(r.health.chat().open_id(), Some("c-2"));
    assert!(failed(&r).is_empty(), "{:?}", r.entries());
    assert!(r.health.snapshot().stats.rest_failures >= 1);
    r.stop().await;
}

/// Review M2c and M4: a resync of the open conversation keeps a failed text, and what was
/// shown stays until the history replaces it.
#[tokio::test(start_paused = true)]
async fn a_resync_keeps_the_screen_and_a_failed_text() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "uno");
        hub.seed_conversation("c-2", "dos");
        hub.seed_history("c-1", "user", "pon la serie");
        hub.seed_history("c-1", "assistant", "puesta");
        routes.set("POST", "/conversations/c-1/messages", 500, "{}");
        // The re-open's history is slow: the screen must not go blank meanwhile.
    });
    r.ready().await;
    r.open("c-1").await;
    r.send("no salió").await.unwrap().unwrap();
    eventually("failed", || !failed(&r).is_empty()).await;
    r.routes.set_delayed(
        "GET",
        "/conversations/c-1/messages?limit=50",
        200,
        r#"{"conversation_id":"c-1","messages":[{"id":"h1","role":"user","text":"pon la serie"},{"id":"h2","role":"assistant","text":"puesta"}],"has_more":false}"#,
        Duration::from_secs(3),
    );
    r.hub.drop_streams();
    r.hub.other_device_send("c-2", "missed");
    r.hub.forget_buffer();
    eventually("resync", || r.health.snapshot().stats.events_resync == 1).await;
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(!r.health.chat().open.unwrap().is_live(), "still loading");
    assert_eq!(order(&r), ["pon la serie", "puesta", "no salió"], "kept");
    eventually("live", || r.health.chat().open.unwrap().is_live()).await;
    assert_eq!(order(&r), ["pon la serie", "puesta", "no salió"]);
    r.stop().await;
}

/// Review L5: an unlisted conversation that keeps streaming asks for the list at most once
/// per 30 s.
#[tokio::test(start_paused = true)]
async fn an_unlisted_conversation_refreshes_the_list_rarely() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-9", "fuera");
        routes.set("GET", "/conversations", 200, "[]");
    });
    r.hub.set_reply(&["a"; 30], Duration::from_secs(3));
    r.ready().await;
    let before = r.calls("GET", "/conversations").len();
    r.hub.other_device_send("c-9", "habla");
    tokio::time::sleep(Duration::from_secs(91)).await;
    let n = r.calls("GET", "/conversations").len() - before;
    assert!((2..=4).contains(&n), "{n} list calls in 91 s");
    r.stop().await;
}

/// Review L9: a scope granted later (seen on `/auth/me` at a resync) lets texts through again.
#[tokio::test(start_paused = true)]
async fn a_granted_scope_is_seen_at_the_next_resync() {
    const READ_ONLY: &str = r#"{"user":{"id":"u","username":"s","display_name":"S","role":"member"},"scopes":["conversations:read"]}"#;
    const WRITE: &str = r#"{"user":{"id":"u","username":"s","display_name":"S","role":"member"},"scopes":["conversations:read","conversations:write"]}"#;
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "Serie");
        hub.seed_conversation("c-2", "otra");
        routes.set("GET", "/auth/me", 200, READ_ONLY);
    });
    r.ready().await;
    r.open("c-1").await;
    assert_eq!(r.send("hola").await, Some(Err(TextRefusal::MissingScope)));
    r.routes.set("GET", "/auth/me", 200, WRITE);
    r.hub.drop_streams();
    r.hub.other_device_send("c-2", "missed");
    r.hub.forget_buffer();
    eventually("resync", || r.health.snapshot().stats.events_resync == 1).await;
    eventually("me again", || r.calls("GET", "/auth/me").len() == 2).await;
    tokio::time::sleep(Duration::from_millis(10)).await;
    assert_eq!(r.send("hola").await, Some(Ok(())));
    r.stop().await;
}

/// The engine over the hub's routes, fed link events by hand (to bump the account epoch).
struct Alone {
    in_tx: mpsc::Sender<Inbound>,
    cmd_tx: mpsc::Sender<Command>,
    chat: watch::Receiver<Chat>,
    /// The list as the app is told it.
    list: watch::Receiver<ConversationList>,
    conv: watch::Receiver<ConversationView>,
    /// What the engine asks of the link (`/events?audio=1`).
    audio: watch::Receiver<Option<String>>,
    /// The account and OpenClaw (IPC v9).
    status: watch::Receiver<EngineStatus>,
    /// The home's state reads (IPC v9).
    system: watch::Receiver<SystemStateFeed>,
    /// The running turns (IPC v24).
    activity: watch::Receiver<Vec<fogar_ports::ipc::RunningTurn>>,
    /// The approvals tray (IPC v10).
    approvals: watch::Receiver<ApprovalsView>,
    mic: FakeMic,
    speaker: FakeSpeaker,
    stats: Arc<Stats>,
    stop: CancellationToken,
    tasks: JoinSet<()>,
}

fn alone(routes: &HttpRoutes) -> Alone {
    let cfg = Arc::new(Config::default());
    let stats = Arc::new(Stats::default());
    let (in_tx, in_rx) = mpsc::channel(queues::INBOUND);
    let (cmd_tx, cmd_rx) = mpsc::channel::<Command>(queues::ENGINE_COMMANDS);
    let (conv_tx, conv) = watch::channel(ConversationView::default());
    let (chat_tx, chat) = watch::channel(Chat::default());
    let (list_tx, list) = watch::channel(ConversationList::default());
    let (audio_tx, audio) = watch::channel(None);
    let (status_tx, status) = watch::channel(EngineStatus::default());
    let (system_tx, system) = watch::channel((0, None));
    let (activity_tx, activity) = watch::channel(Vec::new());
    let (approvals_tx, approvals) = watch::channel(ApprovalsView::default());
    let engine = Engine {
        clock: Arc::new(TestClock::new()),
        cfg: cfg.clone(),
        stats: stats.clone(),
        http: Arc::new(FakeGatewayHttp::at(
            routes.clone(),
            GatewayAddr::parse(GW).unwrap(),
        )),
        // The dictation's key is `up()`'s token.
        link: Arc::new(FakeGatewayLink::new(MockConfig {
            client_key: "t".into(),
            ..MockConfig::default()
        })),
        app: Arc::new(crate::NoAppOpener),
        watching: watch::channel(0).1,
        activity_watching: watch::channel(1).1,
        me_owed: Arc::default(),
        in_rx,
        cmd_rx,
        conv: conv_tx,
        chat: chat_tx,
        list: list_tx,
        groups: watch::channel(None).0,
        audio: audio_tx,
        status: status_tx,
        system: system_tx,
        activity: activity_tx,
        approvals: approvals_tx,
        alerts: watch::channel(None).0,
        automations: watch::channel(None).0,
    };
    let mic = FakeMic::healthy();
    let speaker = FakeSpeaker::healthy();
    let capture = CaptureGate::new(Arc::new(mic.clone()), &cfg, stats.clone());
    let playback = PlaybackGate::new(Arc::new(speaker.clone()), stats.clone());
    let stop = CancellationToken::new();
    let mut tasks = JoinSet::new();
    tasks.spawn(engine.run(capture, playback, stop.clone()));
    Alone {
        in_tx,
        cmd_tx,
        chat,
        list,
        conv,
        audio,
        status,
        system,
        activity,
        approvals,
        mic,
        speaker,
        stats,
        stop,
        tasks,
    }
}

fn up(resumed: bool) -> Inbound {
    Inbound::Up {
        api: Api {
            addr: GatewayAddr::parse(GW).unwrap(),
            token: "t".to_owned().into(),
            client_id: "dev-mac".into(),
        },
        resumed,
    }
}

fn fresh_up() -> Inbound {
    up(false)
}

impl Alone {
    async fn stop(mut self) {
        self.stop.cancel();
        while self.tasks.join_next().await.is_some() {}
    }
}

/// Review M2d and L6: a fresh link empties the store (nothing from before survives), and a
/// write answered after it is dropped and counted.
#[tokio::test(start_paused = true)]
async fn a_fresh_link_starts_empty_and_drops_late_writes() {
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    hub.seed_conversation("c-1", "Serie");
    routes.set_delayed("POST", "/conversations", 500, "{}", Duration::from_secs(5));
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(a.chat.borrow().list.len(), 1);
    let (tx, rx) = oneshot::channel();
    a.cmd_tx
        .send(Command::SendText("hola".into(), false, tx))
        .await
        .unwrap();
    assert_eq!(rx.await.unwrap(), Ok(()));
    // The list fails from now on: whatever is shown after the fresh link is new.
    routes.set("GET", "/conversations", 500, "{}");
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(a.chat.borrow().list.is_empty(), "the old list went");
    tokio::time::sleep(Duration::from_secs(10)).await;
    assert_eq!(a.stats.snapshot().rest_stale_writes, 1);
    assert!(
        a.chat.borrow().open.is_none(),
        "the late failure is not shown"
    );
    let mut v = ConversationView::default();
    v.state = ListState::Ready;
    assert!(
        !a.chat.borrow().render(&mut v),
        "nothing unsent shown either"
    );
    a.stop().await;
}

// ---- PR 4a final review -----------------------------------------------------------------

const READ_ONLY_ME: &str = r#"{"user":{"id":"u","username":"s","display_name":"S","role":"member"},"scopes":["conversations:read"]}"#;

/// Security M1: a flood of `resync` on a read-only account never runs more than one
/// `/auth/me` at a time (`queues`), even when the gateway never answers it.
#[tokio::test(start_paused = true)]
async fn a_resync_flood_runs_one_auth_me_at_a_time() {
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    hub.seed_conversation("c-1", "Serie");
    routes.set("GET", "/auth/me", 200, READ_ONLY_ME);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let me = || {
        routes
            .seen()
            .iter()
            .filter(|r| r.method == "GET" && r.path == "/auth/me")
            .count()
    };
    assert_eq!(me(), 1, "the fresh link's");
    routes.set_delayed(
        "GET",
        "/auth/me",
        200,
        READ_ONLY_ME,
        Duration::from_secs(3600),
    );
    for _ in 0..1000 {
        a.in_tx.send(Inbound::Resync).await.unwrap();
    }
    // Well within `http_timeout`: the first resync's call still runs.
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(me(), 2, "one in flight, the rest folded");
    a.stop().await;
}

/// Review M-2: a create that fails after the person opened another conversation is never
/// shown there (counted only); a send meanwhile is refused busy (the reply is dropped).
#[tokio::test(start_paused = true)]
async fn a_failed_create_never_shows_in_another_conversation() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "Serie");
        routes.set_delayed("POST", "/conversations", 500, "{}", Duration::from_secs(2));
    });
    r.ready().await;
    assert_eq!(r.send("hola").await, Some(Ok(())));
    assert_eq!(r.send("otra").await, None, "busy while the create runs");
    r.open("c-1").await;
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert_eq!(r.health.chat().open_id(), Some("c-1"));
    assert!(failed(&r).is_empty(), "{:?}", r.entries());
    assert!(r.health.snapshot().stats.rest_failures >= 1);
    assert_eq!(r.calls("POST", "/conversations").len(), 1);
    r.stop().await;
}

/// A create that succeeds opens the new conversation, unless the person asked for another (or
/// for «Nueva» again) meanwhile: that one stays, and the new one goes to the list.
#[tokio::test(start_paused = true)]
async fn a_created_conversation_opens_unless_another_was_asked_for() {
    for (asked, open) in [
        (None, Some("c-new")),
        (Some("c-1"), Some("c-1")),
        (Some(""), None),
    ] {
        let mut r = rig_with(|hub, routes| {
            hub.seed_conversation("c-1", "Serie");
            routes.set_delayed(
                "POST",
                "/conversations",
                201,
                r#"{"id":"c-new","agent":"main","created_at":"x","title":null}"#,
                Duration::from_secs(2),
            );
        });
        r.ready().await;
        assert_eq!(r.send("hola").await, Some(Ok(())));
        match asked {
            None => {}
            Some("") => r.new_conv(None).await.unwrap().unwrap(),
            Some(id) => r.open(id).await,
        }
        eventually("listed", || {
            r.health.chat().list.iter().any(|c| c.id == "c-new")
        })
        .await;
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert_eq!(r.health.chat().open_id(), open);
        assert_eq!(r.health.conversation().id.as_deref(), open);
        r.stop().await;
    }
}

/// Review L8: stop with a conversation open but no link is answered honestly (nothing was
/// sent), not as if it had been; with nothing open it is simply handled.
#[tokio::test(start_paused = true)]
async fn cancel_while_offline_says_so() {
    let routes = HttpRoutes::fogar();
    let a = alone(&routes);
    let ask = |make: fn(oneshot::Sender<bool>) -> Command| {
        let (tx, rx) = oneshot::channel();
        let cmd_tx = a.cmd_tx.clone();
        async move {
            cmd_tx.send(make(tx)).await.unwrap();
            rx.await.unwrap()
        }
    };
    assert!(ask(Command::Cancel).await, "nothing open: handled");
    let (tx, rx) = oneshot::channel();
    a.cmd_tx
        .send(Command::Open("c-1".into(), tx))
        .await
        .unwrap();
    rx.await.unwrap();
    assert!(!ask(Command::Cancel).await, "open, no link");
    assert!(routes.seen().is_empty(), "nothing was sent");
    a.stop().await;
}

// ---- the engine alone, fed directly (no link) --------------------------------------------

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        // xorshift64*
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    fn pick<'a, T>(&mut self, xs: &'a [T]) -> &'a T {
        &xs[(self.next() % xs.len() as u64) as usize]
    }
}

/// Random `/events` data, valid and not.
fn random_event_json(r: &mut Rng) -> String {
    let id = *r.pick(&["t-1", "t-2", "", "x"]);
    let text = *r.pick(&["", "pon la serie", "hola", "  "]);
    let conv = *r.pick(&["c-1", "c-2", ""]);
    match r.next() % 13 {
        10 => r#"{"type":"notice","id":"n-1","kind":"timer","ring":true}"#.into(),
        11 => r#"{"type":"notice_seen","id":"n-1"}"#.into(),
        12 => r#"{"type":"automations_changed"}"#.into(),
        0 => format!(
            r#"{{"type":"message","id":"m","conversation":"{conv}","text":"{text}","state":"delivered","from":{{"source":"device","self":false}}}}"#
        ),
        1 => format!(
            r#"{{"type":"turn_start","turn_id":"{id}","conversation":"{conv}","origin":"push"}}"#
        ),
        2 => format!(
            r#"{{"type":"token","turn_id":"{id}","conversation":"{conv}","text":"{text}"}}"#
        ),
        3 => format!(r#"{{"type":"turn_end","turn_id":"{id}","reason":"done"}}"#),
        4 => r#"{"type":"audio","turn_id":"t-1","data":"AAAA"}"#.into(),
        5 => r#"{"type":"error","code":"x","message":"y"}"#.into(),
        6 => r#"{"type":"ready","protocol":5}"#.into(),
        7 => r#"{"type":"start_recording","open_mic":true}"#.into(),
        8 => r#"not json at all {{{"#.into(),
        _ => r#"{"type":"resync"}"#.into(),
    }
}

/// «Cualquier secuencia aleatoria de mensajes del gateway … deja FakeMic::opens() == 0», over the
/// `/events` vocabulary: random events, link ups and downs, re-fetches, sign-outs, texts,
/// cancels, capture ends and permission requests never open the microphone nor sound the
/// speaker, and every byte charge is released.
#[tokio::test(start_paused = true)]
async fn no_gateway_sequence_opens_the_microphone_or_sounds() {
    for seed in 1..=48u64 {
        let mut r = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
        let clock = Arc::new(TestClock::new());
        let cfg = Arc::new(Config::default());
        let stats = Arc::new(Stats::default());
        let (in_tx, in_rx) = mpsc::channel(queues::INBOUND);
        let (cmd_tx, cmd_rx) = mpsc::channel::<Command>(queues::ENGINE_COMMANDS);
        let (conv_tx, _conv) = watch::channel(ConversationView::default());
        let (chat_tx, _chat) = watch::channel(Chat::default());
        let (list_tx, _list) = watch::channel(ConversationList::default());
        let engine = Engine {
            clock,
            cfg: cfg.clone(),
            stats: stats.clone(),
            http: Arc::new(crate::NoHttp),
            link: Arc::new(FakeGatewayLink::new(MockConfig::default())),
            app: Arc::new(crate::NoAppOpener),
            watching: watch::channel(0).1,
            activity_watching: watch::channel(0).1,
            me_owed: Arc::default(),
            in_rx,
            cmd_rx,
            conv: conv_tx,
            chat: chat_tx,
            list: list_tx,
            groups: watch::channel(None).0,
            audio: watch::channel(None).0,
            status: watch::channel(EngineStatus::default()).0,
            system: watch::channel((0, None)).0,
            activity: watch::channel(Vec::new()).0,
            approvals: watch::channel(ApprovalsView::default()).0,
            alerts: watch::channel(None).0,
            automations: watch::channel(None).0,
        };
        let mic = FakeMic::healthy();
        let speaker = FakeSpeaker::healthy();
        let capture = CaptureGate::new(Arc::new(mic.clone()), &cfg, stats.clone());
        let playback = PlaybackGate::new(Arc::new(speaker.clone()), stats);
        let stop = CancellationToken::new();
        let mut tasks = JoinSet::new();
        tasks.spawn(engine.run(capture, playback, stop.clone()));
        let budget = ByteBudget::new(1 << 20);
        let up = || up(false);
        let mut keep: Vec<Box<dyn std::any::Any>> = Vec::new();
        in_tx.send(up()).await.unwrap();
        for _ in 0..60 {
            match r.next() % 10 {
                0 => in_tx.send(up()).await.unwrap(),
                1 => in_tx.send(Inbound::Down).await.unwrap(),
                2 => in_tx.send(Inbound::Resync).await.unwrap(),
                3 => in_tx.send(Inbound::SignedOut).await.unwrap(),
                // The answers are kept (`keep`): a closed reply makes the engine skip it.
                4 => match r.next() % 5 {
                    0 => {
                        let (tx, rx) = oneshot::channel();
                        keep.push(Box::new(rx));
                        let _ = cmd_tx.try_send(Command::SendText("hola".into(), true, tx));
                    }
                    1 => {
                        let (tx, rx) = oneshot::channel();
                        keep.push(Box::new(rx));
                        let _ = cmd_tx.try_send(Command::Cancel(tx));
                    }
                    2 => {
                        let (tx, rx) = oneshot::channel();
                        keep.push(Box::new(rx));
                        let _ = cmd_tx.try_send(Command::CaptureEnd(CaptureThen::Send, tx));
                    }
                    3 => {
                        let (tx, rx) = oneshot::channel();
                        keep.push(Box::new(rx));
                        let _ = cmd_tx.try_send(Command::Open("c-1".into(), tx));
                    }
                    _ => {
                        let (tx, rx) = oneshot::channel();
                        cmd_tx
                            .send(Command::RequestMicPermission(tx))
                            .await
                            .unwrap();
                        let _ = tokio::time::timeout(Duration::from_secs(5), rx).await;
                    }
                },
                _ => {
                    let json = random_event_json(&mut r);
                    let charge = budget.try_charge(json.len()).unwrap();
                    let ev = Inbound::Event {
                        ev: decode_event(&json),
                        id: Some(r.next() % 100),
                        bytes: json.len(),
                        charge,
                    };
                    in_tx.send(ev).await.unwrap();
                }
            }
            if r.next().is_multiple_of(4) {
                tokio::time::sleep(Duration::from_millis(r.next() % 20_000)).await;
            }
            tokio::task::yield_now().await;
            assert_eq!(mic.opens(), 0, "seed {seed}");
        }
        tokio::time::sleep(Duration::from_secs(30)).await;
        assert_eq!(mic.opens(), 0, "seed {seed}");
        assert_eq!(speaker.snapshot().opens, 0, "seed {seed}");
        assert_eq!(budget.in_use(), 0, "seed {seed}: every charge released");
        stop.cancel();
        while tasks.join_next().await.is_some() {}
    }
}

// ---- PR 4b: writing for real -------------------------------------------------------------

/// The messages of the view with `text`.
fn msgs_with(r: &Rig, text: &str) -> usize {
    r.entries()
        .iter()
        .filter(|e| matches!(e, Entry::Msg(m) if m.text == text))
        .count()
}

/// Review focus 1: «Enviar ya» posts `interrupt: true`; the running turn ends `interrupted`, my
/// message is delivered once and answered.
#[tokio::test(start_paused = true)]
async fn send_now_interrupts_the_running_turn() {
    let mut r = rig();
    r.hub.set_reply(&["a", "b", "c"], Duration::from_secs(2));
    r.ready().await;
    r.open("c-1").await;
    r.send("uno").await.unwrap().unwrap();
    eventually("first turn runs", || {
        r.last_turn()
            .is_some_and(|t| t.outcome.is_none() && !t.reply.is_empty())
    })
    .await;
    assert_eq!(r.send_now("ya").await, Some(Ok(())));
    let posts = r.calls("POST", "/conversations/c-1/messages");
    let body: serde_json::Value = serde_json::from_slice(&posts[1].body).unwrap();
    assert_eq!(body, serde_json::json!({"text": "ya", "interrupt": true}));
    eventually("answered", || {
        r.last_turn()
            .is_some_and(|t| t.outcome == Some(TurnOutcome::Done) && t.reply == "abc")
    })
    .await;
    let outcomes: Vec<_> = r
        .health
        .conversation()
        .entries
        .iter()
        .filter_map(|e| match e {
            ViewEntry::Turn(t) if !t.turn_id.is_empty() => Some(t.outcome),
            _ => None,
        })
        .collect();
    assert_eq!(
        outcomes,
        [Some(TurnOutcome::Interrupted), Some(TurnOutcome::Done)]
    );
    assert_eq!((msgs_with(&r, "uno"), msgs_with(&r, "ya")), (1, 1));
    assert_eq!(r.shown().last().unwrap(), &pair("ya", "abc"));
    r.stop().await;
}

/// With nothing open the text creates a conversation: `interrupt` has nothing to cut.
#[tokio::test(start_paused = true)]
async fn send_now_with_nothing_open_creates() {
    let mut r = rig();
    r.ready().await;
    assert_eq!(r.send_now("hola").await, Some(Ok(())));
    let creates = r.calls("POST", "/conversations");
    assert_eq!(creates.len(), 1);
    let body: serde_json::Value = serde_json::from_slice(&creates[0].body).unwrap();
    assert_eq!(body, serde_json::json!({"message": "hola"}));
    eventually("reply", || r.shown() == [pair("hola", "Hola mundo")]).await;
    r.stop().await;
}

/// «Quitar» my pending message: `DELETE …/messages/{id}`, then its `withdrawn` event removes it.
#[tokio::test(start_paused = true)]
async fn withdraw_mine_disappears() {
    let mut r = rig();
    r.hub.set_reply(&["a", "b", "c"], Duration::from_secs(2));
    r.ready().await;
    r.open("c-1").await;
    r.send("uno").await.unwrap().unwrap();
    r.send("dos").await.unwrap().unwrap();
    eventually("pending", || r.msg_id("dos").is_some()).await;
    let id = r.msg_id("dos").unwrap();
    assert_eq!(r.withdraw(&id).await, Some(Ok(())));
    assert_eq!(
        r.calls("DELETE", "/conversations/c-1/messages")[0].path,
        format!("/conversations/c-1/messages/{id}")
    );
    eventually("gone", || msgs_with(&r, "dos") == 0).await;
    eventually("uno answered", || {
        r.shown().last() == Some(&pair("uno", "abc"))
    })
    .await;
    tokio::time::sleep(Duration::from_secs(10)).await;
    assert_eq!(msgs_with(&r, "dos"), 0, "never comes back");
    r.stop().await;
}

/// Only a live message of the open conversation is withdrawn: an id that is not one (another
/// conversation's, made up) is refused without a call.
#[tokio::test(start_paused = true)]
async fn withdraw_only_a_live_message_of_the_open_one() {
    let mut r = rig();
    r.hub.set_reply(&["a", "b", "c"], Duration::from_secs(2));
    r.ready().await;
    r.open("c-1").await;
    r.send("uno").await.unwrap().unwrap();
    r.send("dos").await.unwrap().unwrap();
    eventually("pending", || r.msg_id("dos").is_some()).await;
    assert_eq!(
        r.withdraw("run-otra").await,
        Some(Err(ActionRefusal::NotReady))
    );
    assert!(
        r.calls("DELETE", "/").is_empty(),
        "no call for an unknown id"
    );
    r.stop().await;
}

/// Another device's pending message can be withdrawn too.
#[tokio::test(start_paused = true)]
async fn withdraw_another_devices_pending() {
    let mut r = rig();
    r.hub.set_reply(&["a", "b", "c"], Duration::from_secs(2));
    r.ready().await;
    r.open("c-1").await;
    r.send("uno").await.unwrap().unwrap();
    let id = r.hub.other_device_send("c-1", "de la cocina");
    eventually("pending", || r.msg_id("de la cocina").is_some()).await;
    assert_eq!(r.withdraw(&id).await, Some(Ok(())));
    eventually("gone", || msgs_with(&r, "de la cocina") == 0).await;
    r.stop().await;
}

/// Review focus 2: a message that already started is a quiet no-op (`404 not_pending`):
/// answered as withdrawn, nothing shown as a failure, nothing removed. Bad ids and nothing open
/// are refused without a call.
#[tokio::test(start_paused = true)]
async fn withdraw_after_it_started_is_quiet() {
    let mut r = rig();
    r.hub.set_reply(&["a", "b", "c"], Duration::from_secs(2));
    r.ready().await;
    assert_eq!(
        r.withdraw("run-1").await,
        Some(Err(ActionRefusal::NotReady))
    );
    r.open("c-1").await;
    assert_eq!(r.withdraw("../x").await, Some(Err(ActionRefusal::NotReady)));
    assert!(r.calls("DELETE", "/").is_empty(), "no call for those");
    r.send("uno").await.unwrap().unwrap();
    eventually("started", || {
        r.last_turn().is_some_and(|t| !t.reply.is_empty())
    })
    .await;
    let id = r.msg_id("uno").unwrap();
    assert_eq!(r.withdraw(&id).await, Some(Ok(())));
    assert_eq!(r.calls("DELETE", "/").len(), 1);
    eventually("answered", || r.shown().last() == Some(&pair("uno", "abc"))).await;
    assert_eq!(msgs_with(&r, "uno"), 1);
    assert!(failed(&r).is_empty());
    // A conversation the gateway does not know: refused, not a quiet success.
    r.routes.set(
        "DELETE",
        &format!("/conversations/c-1/messages/{id}"),
        404,
        r#"{"detail":"Conversation not found"}"#,
    );
    assert_eq!(r.withdraw(&id).await, Some(Err(ActionRefusal::NotReady)));
    r.stop().await;
}

/// `GET /conversations/agents` on a fresh link and on a resync only: never per rotation. The
/// default is kept only when it is in the list.
#[tokio::test(start_paused = true)]
async fn agents_fetched_once_per_fresh_link_and_on_resync() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.set_agents(&["main", "casa"], "main");
    });
    r.ready().await;
    let v = r.health.conversation();
    assert_eq!(v.agents, ["main", "casa"]);
    assert_eq!(v.default_agent.as_deref(), Some("main"));
    let agents = |r: &Rig| r.calls("GET", "/conversations/agents").len();
    assert_eq!(agents(&r), 1);
    tokio::time::sleep(Duration::from_secs(120)).await; // rotations
    assert_eq!(agents(&r), 1, "rotations fetch nothing");
    r.hub.go_silent();
    r.hub.other_device_send("c-1", "perdido");
    tokio::time::sleep(Duration::from_secs(5)).await;
    r.hub.forget_buffer();
    eventually("resync", || r.health.snapshot().stats.events_resync == 1).await;
    eventually("refetched", || agents(&r) == 2).await;
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert_eq!(agents(&r), 2);
    r.stop().await;
}

/// «Nueva» with an agent of the list: the create carries it.
#[tokio::test(start_paused = true)]
async fn create_with_agent() {
    let mut r = rig_with(|hub, _| hub.set_agents(&["main", "casa"], "main"));
    r.ready().await;
    assert_eq!(r.new_conv(Some("casa")).await, Some(Ok(())));
    assert_eq!(r.send("hola").await, Some(Ok(())));
    let creates = r.calls("POST", "/conversations");
    let body: serde_json::Value = serde_json::from_slice(&creates[0].body).unwrap();
    assert_eq!(
        body,
        serde_json::json!({"agent": "casa", "message": "hola"})
    );
    eventually("reply", || r.shown() == [pair("hola", "Hola mundo")]).await;
    // The choice was for that one: the next «Nueva» without one uses the default.
    r.new_conv(None).await.unwrap().unwrap();
    r.send("otra").await.unwrap().unwrap();
    let creates = r.calls("POST", "/conversations");
    let body: serde_json::Value = serde_json::from_slice(&creates[1].body).unwrap();
    assert_eq!(body, serde_json::json!({"message": "otra"}));
    r.stop().await;
}

#[tokio::test(start_paused = true)]
async fn create_with_unknown_agent_is_refused_without_a_call() {
    let mut r = rig_with(|hub, _| hub.set_agents(&["main"], "main"));
    r.ready().await;
    assert_eq!(
        r.new_conv(Some("otro")).await,
        Some(Err(ActionRefusal::AgentNotAllowed))
    );
    assert!(r.calls("POST", "/").is_empty());
    r.stop().await;
}

/// Review focus 5: the gateway's `422 agent_not_permitted` shows on the failed create with that
/// code (no retry).
#[tokio::test(start_paused = true)]
async fn agent_not_permitted_is_shown() {
    let mut r = rig_with(|hub, _| {
        hub.set_agents(&["main", "casa"], "main");
        hub.set_allowed_agents(Some(&["casa"]));
    });
    r.ready().await;
    let v = r.health.conversation();
    assert_eq!(v.agents, ["casa"]);
    assert_eq!(v.default_agent, None);
    r.send("hola").await.unwrap().unwrap();
    eventually("failed", || {
        matches!(r.health.conversation().entries.as_slice(),
            [ViewEntry::Message(m)] if m.state == MessageState::Failed
                && m.error_code.as_deref() == Some("agent_not_permitted"))
    })
    .await;
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(r.calls("POST", "/conversations").len(), 1, "no retry");
    r.stop().await;
}

/// A deletion that fails in the end has no event: the list is asked again while one is going on,
/// and no more after.
#[tokio::test(start_paused = true)]
async fn a_deletion_that_fails_in_the_end_leaves_the_mark() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.set_deleting("c-1", true);
    });
    r.ready().await;
    let deleting = |r: &Rig| {
        let mut l = ConversationList::default();
        r.health.chat().render_list(&mut l);
        l.conversations.iter().any(|c| c.deleting)
    };
    eventually("marked", || deleting(&r)).await;
    r.hub.set_deleting("c-1", false);
    tokio::time::sleep(UNKNOWN_REFRESH_EVERY + Duration::from_secs(1)).await;
    assert!(!deleting(&r) && r.listed("c-1"));
    let reads = r.calls("GET", "/conversations").len();
    tokio::time::sleep(UNKNOWN_REFRESH_EVERY * 4).await;
    assert_eq!(r.calls("GET", "/conversations").len(), reads);
    r.stop().await;
}

/// A message the gateway keeps from OpenClaw shows its reason, in a chat or starting one; a code
/// without words of its own stays the general one. Neither is sent again.
#[tokio::test(start_paused = true)]
async fn a_refused_message_says_why() {
    for (code, shown) in [
        ("orchestrator_not_isolated", "orchestrator_not_isolated"),
        (
            "orchestrator_isolation_unknown",
            "orchestrator_isolation_unknown",
        ),
        ("command_not_permitted", "command_not_permitted"),
        ("guest_not_allowed", "guest_not_allowed"),
        ("orchestrator_error", "not_sent"),
    ] {
        for open in [true, false] {
            let mut r = rig_with(|hub, _| {
                hub.seed_conversation("c-1", "Serie");
                hub.fail_messages(Some(code));
            });
            r.ready().await;
            if open {
                r.open("c-1").await;
            }
            assert_eq!(r.send("hola").await, Some(Ok(())));
            eventually(code, || {
                r.health.conversation().entries.iter().any(|e| {
                    matches!(e, ViewEntry::Message(m) if m.error_code.as_deref() == Some(shown))
                })
            })
            .await;
            tokio::time::sleep(Duration::from_secs(30)).await;
            let path = if open {
                "/conversations/c-1/messages"
            } else {
                "/conversations"
            };
            assert_eq!(r.calls("POST", path).len(), 1, "no retry");
            r.stop().await;
        }
    }
}

/// The texts of a page, oldest first.
fn page_texts(p: &OlderPage) -> Vec<String> {
    p.entries
        .iter()
        .map(|e| match e {
            ViewEntry::Message(m) => m.text.clone(),
            ViewEntry::Turn(t) => t.reply.clone(),
            _ => String::new(),
        })
        .collect()
}

/// The history ids of a page or view's entries, oldest first.
fn history_ids(entries: &[ViewEntry]) -> Vec<Option<String>> {
    entries
        .iter()
        .map(|e| match e {
            ViewEntry::Message(m) => m.history_id.clone(),
            ViewEntry::Turn(t) => t.history_id.clone(),
            _ => None,
        })
        .collect()
}

/// Review M2 / final M-A: paging is stateless. Pages asked with the last page's `next` go on
/// where it stopped, never overlap, and end with `has_more: false` and no `next`; the view's
/// `older_from` is its oldest history entry. Asking from the view's start again (an app that
/// relaunched, or a re-read after a resync) gets the first page again: no gap, nothing kept.
#[tokio::test(start_paused = true)]
async fn older_pages_are_consecutive() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.seed_conversation("c-2", "Otra");
        for i in 0..130 {
            let role = if i % 2 == 0 { "user" } else { "assistant" };
            hub.seed_history("c-1", role, &format!("m{i:03}"));
        }
    });
    r.ready().await;
    r.open("c-1").await;
    let shown = r.health.conversation();
    assert!(shown.has_older);
    assert_eq!(shown.entries.len(), crate::conversation::MAX_ENTRIES);
    let ids = history_ids(&shown.entries);
    assert!(ids.iter().all(Option::is_some), "history entries carry ids");
    assert_eq!(shown.older_from, ids[0]);
    let first = 130 - shown.entries.len();
    let p1 = r.older().await.unwrap().unwrap();
    let want: Vec<String> = (first - 50..first).map(|i| format!("m{i:03}")).collect();
    assert_eq!((page_texts(&p1), p1.has_more), (want, true));
    assert_eq!(p1.conversation, "c-1");
    assert_eq!(p1.next, history_ids(&p1.entries)[0], "next = oldest sent");
    let p2 = r.older_before(p1.next.as_deref()).await.unwrap().unwrap();
    let want: Vec<String> = (0..first - 50).map(|i| format!("m{i:03}")).collect();
    assert_eq!((page_texts(&p2), p2.has_more, p2.next), (want, false, None));
    // The agent changed nothing: the view still says where paging starts.
    assert_eq!(r.health.conversation(), shown);
    // A relaunched app (nothing kept) starts again at the view's start: the same first page.
    let again = r.older().await.unwrap().unwrap();
    assert_eq!(page_texts(&again), page_texts(&p1));
    // A resync reads the history again: the view's start is where the first page ends.
    // An event elsewhere this link misses, then the gateway forgets our place.
    let reads = r.calls("GET", "/conversations/c-1/messages?").len();
    r.hub.go_silent();
    r.hub.other_device_send("c-2", "en otra");
    r.hub.forget_buffer();
    r.hub.drop_streams();
    eventually("re-read", || {
        r.calls("GET", "/conversations/c-1/messages?").len() > reads
            && r.health.chat().open.as_ref().is_some_and(|o| o.is_live())
    })
    .await;
    let view = r.health.conversation();
    let p = r
        .older_before(view.older_from.as_deref())
        .await
        .unwrap()
        .unwrap();
    let mut on_view = OlderPage::default();
    on_view.entries = view.entries;
    let mut texts = page_texts(&p);
    texts.extend(page_texts(&on_view));
    let all: Vec<String> = (first - 50..130).map(|i| format!("m{i:03}")).collect();
    assert_eq!(texts, all, "page then view: no gap, no repeat");
    r.stop().await;
}

/// Final M-A: a page answered after the app gave up changes nothing in the agent: the next
/// ask for the same page gets the same page.
#[tokio::test(start_paused = true)]
async fn a_page_nobody_waits_for_changes_nothing() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        for i in 0..90 {
            hub.seed_history("c-1", "user", &format!("m{i:03}"));
        }
    });
    r.ready().await;
    r.open("c-1").await;
    let shown = r.health.conversation();
    let (tx, rx) = oneshot::channel();
    r.agent
        .cmds
        .send(Command::LoadOlder(None, tx))
        .await
        .unwrap();
    // The call is out; then the app gives up on it.
    eventually("asked", || {
        r.calls("GET", "/conversations/c-1/messages?")
            .iter()
            .any(|c| c.path.contains("before="))
    })
    .await;
    drop(rx);
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(r.health.conversation(), shown);
    let p = r.older().await.unwrap().unwrap();
    let want: Vec<String> = (0..50).map(|i| format!("m{i:03}")).collect();
    assert_eq!(page_texts(&p), want);
    r.stop().await;
}

/// T2-L1: history the view's bounds push out while live is older history: `has_older` turns on
/// and `older_from` follows the oldest history entry still shown.
#[tokio::test(start_paused = true)]
async fn history_pushed_out_is_older_history() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        for i in 0..30 {
            let role = if i % 2 == 0 { "user" } else { "assistant" };
            hub.seed_history("c-1", role, &format!("m{i:03}"));
        }
    });
    r.ready().await;
    r.open("c-1").await;
    let shown = r.health.conversation();
    assert!(!shown.has_older);
    let ids = history_ids(&shown.entries);
    for i in 0..6 {
        r.send(&format!("v{i}")).await.unwrap().unwrap();
        let mine = format!("v{i}");
        eventually("answered", || {
            r.shown()
                .last()
                .is_some_and(|(m, a)| *m == mine && !a.is_empty())
                && r.last_turn().is_some_and(|t| t.outcome.is_some())
        })
        .await;
    }
    let v = r.health.conversation();
    assert!(v.has_older, "history left the view");
    let now = history_ids(&v.entries);
    assert_eq!(v.older_from, now[0]);
    assert_eq!(v.older_from, ids[2], "two exchanges' worth went");
    r.stop().await;
}

/// The view's bounds pushed out ALL its history (a long session) and the app lost its cursor
/// (relaunched): asked from the view, the agent reads the conversation again (state + history)
/// and answers an empty page with `has_more`; the view read again pages back with no gap and
/// no repeat (the gateway's history is the truth).
#[tokio::test(start_paused = true)]
async fn all_history_pushed_out_reads_it_again() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        for i in 0..4 {
            hub.seed_history("c-1", "user", &format!("m{i:03}"));
        }
    });
    r.ready().await;
    r.open("c-1").await;
    for i in 0..22 {
        r.send(&format!("v{i:03}")).await.unwrap().unwrap();
        let mine = format!("v{i:03}");
        eventually("answered", || {
            r.shown()
                .last()
                .is_some_and(|(m, a)| *m == mine && !a.is_empty())
                && r.last_turn().is_some_and(|t| t.outcome.is_some())
        })
        .await;
    }
    let v = r.health.conversation();
    assert!(v.has_older);
    // Live replies carry their `turn_end` history id (gateway 5.1.2); no history entry is left.
    let past = v.entries.iter().any(|e| match e {
        ViewEntry::Message(m) => m.state == fogar_ports::ipc::MessageState::Past,
        ViewEntry::Turn(t) => t.turn_id.is_empty(),
        _ => false,
    });
    assert!(!past, "no history left");
    assert_eq!(v.older_from, None);
    let gets = r.calls("GET", "/conversations/c-1").len();
    let p = r.older().await.unwrap().unwrap();
    assert!(
        p.entries.is_empty() && p.has_more && p.next.is_none(),
        "{p:?}"
    );
    eventually("read again", || {
        r.health.conversation().older_from.is_some()
    })
    .await;
    assert!(r.calls("GET", "/conversations/c-1").len() > gets);
    // Messages by their text, Fogar's replies as one mark each: a lost or repeated reply shows.
    let mine = |es: &[ViewEntry]| -> Vec<String> {
        es.iter()
            .map(|e| match e {
                ViewEntry::Message(m) => m.text.clone(),
                _ => "turn".to_owned(),
            })
            .collect()
    };
    let v = r.health.conversation();
    let mut all = mine(&v.entries);
    let mut before = v.older_from.clone();
    let mut more = v.has_older;
    while more {
        let p = r.older_before(before.as_deref()).await.unwrap().unwrap();
        let mut page = mine(&p.entries);
        page.extend(all);
        all = page;
        more = p.has_more;
        before = p.next.clone();
    }
    let want: Vec<String> = (0..4)
        .map(|i| format!("m{i:03}"))
        .chain((0..22).flat_map(|i| [format!("v{i:03}"), "turn".to_owned()]))
        .collect();
    assert_eq!(all, want, "no gap, no repeat");
    // Re-review M: the re-read brought history back, so losing it again in the same open (a
    // second long stretch, another relaunch) is read again too, never `NoHistoryId`.
    for i in 22..44 {
        r.send(&format!("v{i:03}")).await.unwrap().unwrap();
        let mine = format!("v{i:03}");
        eventually("answered", || {
            r.shown()
                .last()
                .is_some_and(|(m, a)| *m == mine && !a.is_empty())
                && r.last_turn().is_some_and(|t| t.outcome.is_some())
        })
        .await;
    }
    assert_eq!(r.health.conversation().older_from, None);
    let p = r.older().await.unwrap().unwrap();
    assert!(p.has_more, "read again once more");
    r.stop().await;
}

/// Security review L2: a gateway whose history never comes back (empty, but `has_more`) gets
/// one re-read per open for a `LoadOlder` with no cursor, then `NoHistoryId`: the app's
/// automatic loads never loop into re-reads.
#[tokio::test(start_paused = true)]
async fn a_cursorless_re_read_happens_once_per_open() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        for i in 0..4 {
            hub.seed_history("c-1", "user", &format!("m{i:03}"));
        }
    });
    r.ready().await;
    r.open("c-1").await;
    for i in 0..22 {
        r.send(&format!("v{i:03}")).await.unwrap().unwrap();
        let mine = format!("v{i:03}");
        eventually("answered", || {
            r.shown()
                .last()
                .is_some_and(|(m, a)| *m == mine && !a.is_empty())
                && r.last_turn().is_some_and(|t| t.outcome.is_some())
        })
        .await;
    }
    // From now on the gateway's history is empty but says there is more.
    r.routes.set(
        "GET",
        "/conversations/c-1/messages?limit=50",
        200,
        r#"{"conversation_id":"c-1","messages":[],"has_more":true}"#,
    );
    let states = || r.calls("GET", "/conversations/c-1").len();
    let before = states();
    assert!(r.older().await.unwrap().unwrap().has_more);
    eventually("read again", || {
        states() > before && r.health.chat().open.as_ref().is_some_and(|o| o.is_live())
    })
    .await;
    let after = states();
    assert_eq!(r.older().await, Some(Err(ActionRefusal::NoHistoryId)));
    assert_eq!(states(), after, "no second re-read");
    r.stop().await;
}

/// Review focus 3 / M2: a page of big messages is cut by the engine to its own budget (so the
/// 64 KiB frame never needs the wire's trim), keeps `has_more`, and the next page goes on from
/// the oldest message it SENT.
#[tokio::test(start_paused = true)]
async fn older_page_fits_one_frame() {
    let big = |i: usize| format!("m{i:03} {}", "\"".repeat(2 * 1024));
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        for i in 0..60 {
            hub.seed_history("c-1", "user", &big(i));
        }
    });
    r.ready().await;
    r.open("c-1").await;
    let num = |t: &str| t[1..4].parse::<usize>().unwrap();
    let oldest_shown = match &r.health.conversation().entries[0] {
        ViewEntry::Message(m) => num(&m.text),
        e => panic!("{e:?}"),
    };
    let p1 = r.older().await.unwrap().unwrap();
    let cost: usize = page_texts(&p1)
        .iter()
        .map(|t| {
            serde_json::to_string(t).unwrap().len() + crate::conversation::OLDER_ENTRY_OVERHEAD
        })
        .sum();
    assert!(cost <= crate::conversation::OLDER_PAGE_BYTES, "{cost}");
    assert!(p1.has_more);
    let n1: Vec<usize> = page_texts(&p1).iter().map(|t| num(t)).collect();
    assert_eq!(
        *n1.last().unwrap(),
        oldest_shown - 1,
        "right before the view"
    );
    assert!(n1.windows(2).all(|w| w[1] == w[0] + 1));
    assert_eq!(p1.next, history_ids(&p1.entries)[0], "next = oldest sent");
    let p2 = r.older_before(p1.next.as_deref()).await.unwrap().unwrap();
    let n2: Vec<usize> = page_texts(&p2).iter().map(|t| num(t)).collect();
    assert_eq!(
        *n2.last().unwrap(),
        n1[0] - 1,
        "goes on from the oldest sent"
    );
    r.stop().await;
}

/// A cursor is a history id: none (OpenClaw gave `id: null`, or the conversation only lived
/// here) is refused `NoHistoryId`.
#[tokio::test(start_paused = true)]
async fn older_needs_a_history_id() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        for i in 0..60 {
            hub.seed_history_without_id("c-1", "user", &format!("m{i:03}"));
        }
    });
    r.ready().await;
    assert_eq!(
        r.older().await,
        Some(Err(ActionRefusal::NotReady)),
        "nothing open"
    );
    r.open("c-1").await;
    assert!(r.health.conversation().has_older);
    assert_eq!(r.older().await, Some(Err(ActionRefusal::NoHistoryId)));
    // Live only: created here, nothing fetched.
    r.new_conv(None).await.unwrap().unwrap();
    r.send("hola").await.unwrap().unwrap();
    eventually("created", || r.shown() == [pair("hola", "Hola mundo")]).await;
    assert_eq!(r.older().await, Some(Err(ActionRefusal::NoHistoryId)));
    assert!(
        r.calls("GET", "/conversations/c-1/messages?limit=50&")
            .is_empty()
    );
    r.stop().await;
}

/// `/events` requests, in order.
fn streams(r: &Rig) -> Vec<SeenRequest> {
    r.calls("GET", "/events")
}

/// Review focus 4: «Recibir avisos en este Mac» -> `PATCH /auth/me` naming this device; the
/// stream reopens with `?audio=1` and `Last-Event-ID` as a planned reconnect (no `Down`, the
/// session stays); off clears it and reopens without audio.
#[tokio::test(start_paused = true)]
async fn notify_device_reopens_with_audio() {
    let mut r = rig();
    r.ready().await;
    assert_eq!(r.health.conversation().notify_device, Some(false));
    assert_eq!(r.set_notify(true).await, Some(Ok(())));
    let patch = r.calls("PATCH", "/auth/me");
    let body: serde_json::Value = serde_json::from_slice(&patch[0].body).unwrap();
    assert_eq!(body, serde_json::json!({"notify_client_id": "dev-mac"}));
    assert_eq!(r.hub.notify_device().as_deref(), Some("dev-mac"));
    assert_eq!(r.health.conversation().notify_device, Some(true));
    eventually("reopened with audio", || {
        streams(&r).iter().any(|s| s.path == "/events?audio=1")
    })
    .await;
    let s = streams(&r);
    assert_eq!(s[0].path, "/events");
    assert_eq!(s[1].path, "/events?audio=1");
    assert!(s[1].last_event_id.is_some(), "resumes its place");
    let snap = r.health.snapshot();
    assert_eq!(
        (
            snap.stats.sessions_started,
            snap.stats.stream_audio_switches
        ),
        (1, 1),
        "planned, not a Down"
    );
    assert!(matches!(snap.link, LinkState::Ready { .. }));
    assert_eq!(r.set_notify(false).await, Some(Ok(())));
    let patch = r.calls("PATCH", "/auth/me");
    let body: serde_json::Value = serde_json::from_slice(&patch[1].body).unwrap();
    assert_eq!(body, serde_json::json!({"notify_client_id": null}));
    assert_eq!(r.hub.notify_device(), None);
    assert_eq!(r.health.conversation().notify_device, Some(false));
    eventually("reopened without", || {
        streams(&r).last().is_some_and(|s| s.path == "/events")
    })
    .await;
    let snap = r.health.snapshot();
    assert_eq!(
        (
            snap.stats.sessions_started,
            snap.stats.stream_audio_switches
        ),
        (1, 2)
    );
    r.stop().await;
}

/// T2-L2: a switch on a young stream waits until it lasted `stable_stream` (on/off/on never
/// churns streams), and counts once: as a switch, not also as a rotation.
#[tokio::test(start_paused = true)]
async fn audio_switch_waits_for_a_stable_stream_and_counts_once() {
    let mut r = rig();
    r.ready().await;
    let rotations = r.health.snapshot().stats.stream_rotations;
    assert_eq!(r.set_notify(true).await, Some(Ok(())));
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(streams(&r).len(), 1, "a young stream is not switched yet");
    eventually("reopened with audio", || {
        streams(&r).iter().any(|s| s.path == "/events?audio=1")
    })
    .await;
    let snap = r.health.snapshot();
    assert_eq!(
        (
            snap.stats.stream_audio_switches,
            snap.stats.stream_rotations
        ),
        (1, rotations),
        "counted once"
    );
    r.stop().await;
}

/// T2-L3: `NotifyDeviceSet` only when the PATCH reply names what was asked; otherwise refused,
/// and the view keeps what `/auth/me` said.
#[tokio::test(start_paused = true)]
async fn a_patch_reply_that_does_not_match_is_refused() {
    let mut r = rig_with(|_, routes| {
        let me = serde_json::json!({
            "user": {"id": "u-1", "username": "sito", "display_name": "Sito", "role": "member"},
            "scopes": ["conversations:read", "conversations:write"],
            "notify_client_id": "otro-mac",
        });
        routes.set("PATCH", "/auth/me", 200, me.to_string());
    });
    r.ready().await;
    assert_eq!(r.health.conversation().notify_device, Some(false));
    assert_eq!(r.set_notify(true).await, Some(Err(ActionRefusal::NotReady)));
    assert_eq!(r.health.conversation().notify_device, Some(false));
    r.stop().await;
}

fn me(device: Option<&str>) -> String {
    serde_json::json!({
        "user": {"id": "u-1", "username": "sito", "display_name": "Sito", "role": "member"},
        "scopes": ["conversations:read", "conversations:write"],
        "notify_client_id": device,
    })
    .to_string()
}

/// The relay's `me_update`: applied at once, over a `/auth/me` asked before it, and only for the
/// account (and its version) that asked.
#[tokio::test(start_paused = true)]
async fn what_the_relay_updated_counts_only_for_its_account() {
    let slow = Duration::from_secs(5);
    let mut r = rig_with(|_, routes| {
        routes.set_delayed("GET", "/auth/me", 200, me(None), slow);
    });
    r.ready().await;
    let signed_in = |token: &str| {
        let addr = GatewayAddr::parse(GW).unwrap();
        watch::channel(Some((addr, token.to_owned().into())))
    };
    let told = async |device, account| {
        let new = Box::new(serde_json::from_str(&me(device)).unwrap());
        r.cmd(|tx| Command::MeUpdated(new, account, tx)).await;
        r.health.conversation().notify_device
    };
    let (tx, rx) = signed_in("k");
    let (_other, stranger) = signed_in("k-2");
    assert_eq!(told(Some("dev-mac"), stranger).await, None);
    assert_eq!(told(Some("dev-mac"), rx.clone()).await, Some(true));
    // The answer on its way is from before: not used, and asked again.
    r.routes.set("GET", "/auth/me", 200, me(Some("dev-mac")));
    tokio::time::sleep(slow).await;
    assert_eq!(r.calls("GET", "/auth/me").len(), 2);
    assert_eq!(r.health.conversation().notify_device, Some(true));
    // The same account signed in again is another version.
    tx.send_modify(|_| ());
    assert_eq!(told(Some("otro-mac"), rx.clone()).await, Some(true));
    let mut seen = rx;
    seen.mark_unchanged();
    assert_eq!(told(Some("otro-mac"), seen).await, Some(false));
    r.stop().await;
}

/// The engine's queue is full when the answer comes: `/auth/me` is read once it has room.
#[tokio::test(start_paused = true)]
async fn an_update_the_engine_could_not_take_is_read_later() {
    let slow = Duration::from_secs(5);
    let ipc = FakeIpc::signed();
    let mut r = rig_on(Some(ipc.clone()), |_, routes| {
        routes.set_delayed("PATCH", "/auth/me", 200, me(Some("dev-mac")), slow);
    });
    r.ready().await;
    assert_eq!(r.health.conversation().notify_device, Some(false));
    r.routes.set("GET", "/auth/me", 200, me(Some("dev-mac")));
    let mut app = ipc.client().await;
    let t0 = tokio::time::Instant::now();
    let asked = tokio::spawn(async move {
        app.request(IpcRequest::GatewayCall {
            op: GatewayOp::MeUpdate,
            id: None,
            sub: None,
            body: Some(GatewayText::new("{}".into())),
        })
        .await
    });
    tokio::time::sleep_until(t0 + slow).await;
    // This task runs before the others of the same instant: the relay finds no room.
    while r
        .agent
        .cmds
        .try_send(Command::LoadOlder(None, oneshot::channel().0))
        .is_ok()
    {}
    let got = asked.await.unwrap();
    assert!(
        matches!(got, Some(IpcResponse::GatewayPart { status: 200, .. })),
        "{got:?}"
    );
    assert_eq!(r.health.snapshot().stats.engine_commands_busy, 1);
    tokio::time::sleep(Duration::from_millis(10)).await;
    assert_eq!(r.calls("GET", "/auth/me").len(), 2);
    assert_eq!(r.health.conversation().notify_device, Some(true));
    r.stop().await;
}

/// The old `/auth/me` comes back with the link down: asked again when the stream resumes.
#[tokio::test(start_paused = true)]
async fn a_me_that_could_not_be_asked_waits_for_the_link() {
    let slow = Duration::from_secs(5);
    let mut r = rig_with(|_, routes| {
        routes.set_delayed("GET", "/auth/me", 200, me(None), slow);
    });
    let t0 = tokio::time::Instant::now();
    r.ready().await;
    let (_tx, rx) = watch::channel(Some((
        GatewayAddr::parse(GW).unwrap(),
        "k".to_owned().into(),
    )));
    let new = Box::new(serde_json::from_str(&me(Some("dev-mac"))).unwrap());
    r.cmd(|tx| Command::MeUpdated(new, rx, tx)).await;
    r.routes.set("GET", "/auth/me", 200, me(Some("otro-mac")));
    tokio::time::sleep_until(t0 + slow - Duration::from_millis(50)).await;
    r.routes.set("GET", "/events?audio=1", 503, "");
    r.hub.drop_streams();
    tokio::time::sleep(Duration::from_millis(150)).await;
    let link = r.health.snapshot().link;
    assert!(!matches!(link, LinkState::Ready { .. }), "{link:?}");
    assert_eq!(r.calls("GET", "/auth/me").len(), 1);
    r.routes.unset("GET", "/events?audio=1");
    r.ready().await;
    assert_eq!(r.calls("GET", "/auth/me").len(), 2);
    assert_eq!(r.health.conversation().notify_device, Some(false));
    r.stop().await;
}

/// The gap of T2: a fresh link's `/auth/me` or agents list that fails is asked once more after
/// a short delay; never more than that one retry.
#[tokio::test(start_paused = true)]
async fn a_failed_me_or_agents_is_retried_once() {
    let mut r = rig_with(|hub, routes| {
        hub.set_agents(&["main"], "main");
        routes.set("GET", "/auth/me", 503, "");
        routes.set("GET", "/conversations/agents", 503, "");
    });
    r.ready().await;
    let count = |r: &Rig| {
        (
            r.calls("GET", "/auth/me").len(),
            r.calls("GET", "/conversations/agents").len(),
        )
    };
    assert_eq!(count(&r), (1, 1));
    assert_eq!(r.health.conversation().notify_device, None);
    eventually("retried", || count(&r) == (2, 2)).await;
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(count(&r), (2, 2), "one retry, no loop");
    r.stop().await;

    // The retry that works fills the view.
    let mut r = rig_with(|_, routes| routes.set("GET", "/auth/me", 503, ""));
    r.ready().await;
    r.routes.set(
        "GET",
        "/auth/me",
        200,
        serde_json::json!({
            "user": {"id": "u-1", "username": "sito", "display_name": "Sito", "role": "member"},
            "scopes": ["conversations:read", "conversations:write"],
            "notify_client_id": "dev-mac",
        })
        .to_string(),
    );
    eventually("known", || {
        r.health.conversation().notify_device == Some(true)
    })
    .await;
    r.stop().await;
}

/// `GET /conversations` with one conversation (a scripted route hides the hub's own).
const ONE_LISTED: &str = r#"[{"id":"c-1","agent":"main","created_at":"2026-12-21T22:00:00Z"}]"#;

/// A list that fails after a fresh link (an agent restart, a sign-in) is asked again until it
/// comes: an empty one reads as «there are no conversations». Slower after the first retry.
#[tokio::test(start_paused = true)]
async fn a_failed_list_is_asked_again_until_it_comes() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "Serie");
        routes.set("GET", "/conversations", 503, "");
    });
    r.ready().await;
    let calls = |r: &Rig| {
        let all = r.calls("GET", "/conversations");
        all.iter().filter(|c| c.path == "/conversations").count()
    };
    assert_eq!(calls(&r), 1);
    tokio::time::sleep(FETCH_RETRY_AFTER).await;
    assert_eq!(calls(&r), 2, "soon");
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert!((4..=7).contains(&calls(&r)), "then slowly: {}", calls(&r));
    r.routes.set("GET", "/conversations", 200, ONE_LISTED);
    eventually("listed", || r.health.chat().list.len() == 1).await;
    let n = calls(&r);
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(calls(&r), n, "no more once it came");
    r.stop().await;

    // A refusal is an answer: asking again would not change it.
    let mut r = rig_with(|_, routes| {
        routes.set("GET", "/conversations", 403, r#"{"detail":"forbidden"}"#);
    });
    r.ready().await;
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(calls(&r), 1);
    r.stop().await;

    // Neither would a body over the cap.
    let mut r = rig_with(|_, routes| routes.set("GET", "/conversations", 200, too_big()));
    r.ready().await;
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(calls(&r), 1);
    r.stop().await;

    // One that cannot be read is asked again, slowly.
    let mut r = rig_with(|_, routes| routes.set("GET", "/conversations", 200, "{"));
    r.ready().await;
    tokio::time::sleep(FETCH_RETRY_AFTER).await;
    assert_eq!(calls(&r), 1);
    r.routes.set("GET", "/conversations", 200, ONE_LISTED);
    tokio::time::sleep(UNKNOWN_REFRESH_EVERY).await;
    assert_eq!(r.health.chat().list.len(), 1);
    r.stop().await;
}

/// A list lost with the link comes back with it: a resumed stream replays events, not the list.
#[tokio::test(start_paused = true)]
async fn a_list_lost_offline_is_asked_when_the_stream_resumes() {
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    hub.seed_conversation("c-1", "Serie");
    routes.set("GET", "/conversations", 503, "");
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    a.in_tx.send(Inbound::Down).await.unwrap();
    // The retry comes due offline, and must not be the last one.
    tokio::time::sleep(Duration::from_secs(60)).await;
    routes.set("GET", "/conversations", 200, ONE_LISTED);
    assert!(a.chat.borrow().list.is_empty());
    a.in_tx.send(up(true)).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(a.chat.borrow().list.len(), 1);
    a.stop().await;
}

/// Opened with the link down: it says it did not come (never «loading» for ever), and it opens
/// when the stream resumes, whatever step of another conversation was on its way.
#[tokio::test(start_paused = true)]
async fn a_conversation_opened_offline_opens_when_the_stream_resumes() {
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    hub.seed_conversation("c-1", "Serie");
    hub.seed_conversation("c-2", "Compra");
    routes.set_delayed(
        "GET",
        "/conversations/c-1?messages=50",
        200,
        "{}",
        Duration::from_secs(5),
    );
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    for (id, up) in [("c-1", true), ("c-2", false)] {
        if !up {
            a.in_tx.send(Inbound::Down).await.unwrap();
        }
        let (tx, rx) = oneshot::channel();
        a.cmd_tx.send(Command::Open(id.into(), tx)).await.unwrap();
        let _ = rx.await;
    }
    let state = || {
        let mut v = ConversationView::default();
        a.chat.borrow().render(&mut v);
        (v.id, v.state)
    };
    assert_eq!(state(), (Some("c-2".into()), ListState::Failed));
    a.in_tx.send(up(true)).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(state(), (Some("c-2".into()), ListState::Ready));
    a.stop().await;
}

/// What the app is told of the list: one that failed, was refused, is too large or cannot be read
/// is never «there are no conversations», and an empty one that did come is.
#[tokio::test(start_paused = true)]
async fn the_app_can_tell_no_conversations_from_no_list() {
    let shown = |r: &Rig| {
        let l = r.health.list.borrow();
        (l.state, l.conversations.len())
    };
    for (status, body) in [
        (503, Vec::new()),
        (403, br#"{"detail":"forbidden"}"#.to_vec()),
        (200, too_big()),
        (200, b"{".to_vec()),
    ] {
        let mut r = rig_with(|_, routes| routes.set("GET", "/conversations", status, body));
        assert_eq!(shown(&r), (ListState::Loading, 0));
        r.ready().await;
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(shown(&r), (ListState::Failed, 0), "{status}");
        r.stop().await;
    }

    let mut r = rig_with(|_, routes| routes.set("GET", "/conversations", 200, "[]"));
    r.ready().await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(shown(&r), (ListState::Ready, 0), "really none");
    r.stop().await;

    // The retry that brings an empty list says so, though no conversation changed.
    let mut r = rig_with(|_, routes| routes.set("GET", "/conversations", 503, ""));
    r.ready().await;
    r.routes.set("GET", "/conversations", 200, "[]");
    tokio::time::sleep(FETCH_RETRY_AFTER * 2).await;
    assert_eq!(shown(&r), (ListState::Ready, 0));
    r.stop().await;
}

/// A list asked for before a conversation was started here does not have it: another one is read,
/// so the app never says there are none beside the one just started.
#[tokio::test(start_paused = true)]
async fn a_list_older_than_a_create_is_read_again() {
    let mut r = rig_with(|_, routes| {
        let late = Duration::from_secs(5);
        routes.set_delayed("GET", "/conversations", 200, "[]", late);
    });
    r.ready().await;
    assert_eq!(r.send("hola").await, Some(Ok(())));
    eventually("created", || r.health.chat().list.len() == 1).await;
    let id = r.health.chat().list[0].id.clone();
    let listed = format!(r#"[{{"id":"{id}","agent":"main","created_at":"2026-12-22T10:00:00Z"}}]"#);
    r.routes.set("GET", "/conversations", 200, listed);
    tokio::time::sleep(Duration::from_secs(10)).await;
    let list = r.health.list.borrow().clone();
    assert_eq!(
        (list.state, list.conversations.len()),
        (ListState::Ready, 1)
    );
    r.stop().await;
}

/// Signed out, the list is unknown again, also when there was nothing in it.
#[tokio::test(start_paused = true)]
async fn signing_out_makes_the_list_unknown_again() {
    for status in [200, 503] {
        let routes = HttpRoutes::fogar();
        EventsHub::new().install(&routes);
        routes.set("GET", "/conversations", status, "[]");
        let a = alone(&routes);
        a.in_tx.send(fresh_up()).await.unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_ne!(a.list.borrow().state, ListState::Loading);
        a.in_tx.send(Inbound::SignedOut).await.unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(a.list.borrow().state, ListState::Loading);
        a.stop().await;
    }
}

/// Sito: signing out forgets what is shown, never the person's conversations: signed in again
/// (another token), they are all back, even when the first list fails.
#[tokio::test(start_paused = true)]
async fn signing_in_again_brings_the_conversations_back() {
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    hub.seed_conversation("c-1", "Serie");
    hub.seed_history("c-1", "user", "pon la serie");
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(a.chat.borrow().list.len(), 1);
    a.in_tx.send(Inbound::SignedOut).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(a.chat.borrow().list.is_empty(), "nothing left on show");
    routes.set("GET", "/conversations", 503, "");
    let mut again = fresh_up();
    if let Inbound::Up { api, .. } = &mut again {
        api.token = "t-2".to_owned().into();
    }
    a.in_tx.send(again).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    routes.set("GET", "/conversations", 200, ONE_LISTED);
    tokio::time::sleep(Duration::from_secs(10)).await;
    assert_eq!(a.chat.borrow().list.len(), 1, "the list is back");
    let (tx, rx) = oneshot::channel();
    let open = Command::Open("c-1".into(), tx);
    a.cmd_tx.send(open).await.unwrap();
    rx.await.unwrap();
    eventually("history", || !a.conv.borrow().entries.is_empty()).await;
    a.stop().await;
}

/// T2-L4: a `422 agent_not_*` ends the «Nueva» choice (the next create uses the default), and a
/// choice kept across a fresh link that the new agents list no longer has is refused like that
/// 422, without a call.
#[tokio::test(start_paused = true)]
async fn the_agent_choice_follows_the_gateway() {
    let mut r = rig_with(|hub, routes| {
        hub.set_agents(&["main", "casa"], "main");
        routes.set(
            "POST",
            "/conversations",
            422,
            r#"{"detail":"agent_not_available"}"#,
        );
    });
    r.ready().await;
    r.new_conv(Some("casa")).await.unwrap().unwrap();
    r.send("hola").await.unwrap().unwrap();
    eventually("failed", || {
        matches!(r.health.conversation().entries.as_slice(),
            [ViewEntry::Message(m)] if m.error_code.as_deref() == Some("agent_not_available"))
    })
    .await;
    r.send("otra").await.unwrap().unwrap();
    eventually("asked again", || {
        r.calls("POST", "/conversations").len() == 2
    })
    .await;
    let body: serde_json::Value =
        serde_json::from_slice(&r.calls("POST", "/conversations")[1].body).unwrap();
    assert_eq!(
        body,
        serde_json::json!({"message": "otra"}),
        "the choice went"
    );
    r.stop().await;

    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.set_agents(&["main", "casa"], "main");
    });
    r.ready().await;
    r.new_conv(Some("casa")).await.unwrap().unwrap();
    // The link starts over and «casa» is not offered any more.
    r.hub.set_agents(&["main"], "main");
    r.hub.go_silent();
    r.hub.other_device_send("c-1", "perdido");
    tokio::time::sleep(Duration::from_secs(5)).await;
    r.hub.forget_buffer();
    eventually("new list", || r.health.conversation().agents == ["main"]).await;
    r.send("hola").await.unwrap().unwrap();
    eventually("refused", || {
        matches!(r.health.conversation().entries.as_slice(),
            [ViewEntry::Message(m)] if m.error_code.as_deref() == Some("agent_not_available"))
    })
    .await;
    assert!(r.calls("POST", "/conversations").is_empty(), "no call");
    r.stop().await;
}

/// The development key has no client id: nothing to name, refused without a call.
#[tokio::test(start_paused = true)]
async fn notify_device_needs_a_client_id() {
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    let a = alone(&routes);
    let mut dev = up(false);
    if let Inbound::Up { api, .. } = &mut dev {
        api.client_id = String::new();
    }
    a.in_tx.send(dev).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    // T2-L8: unknown, not «no»: nothing can be switched on.
    assert_eq!(a.conv.borrow().notify_device, None);
    let (tx, rx) = oneshot::channel();
    a.cmd_tx.send(Command::SetNotify(true, tx)).await.unwrap();
    assert_eq!(rx.await.unwrap(), Err(ActionRefusal::NotReady));
    assert!(routes.seen().iter().all(|s| s.method != "PATCH"));
    a.stop().await;
}

/// Review focus 4: with this Mac as the notification device a push's text shows in its
/// conversation (and marks the list); its `audio` reaches the link and is dropped, never played.
#[tokio::test(start_paused = true)]
async fn push_text_shows_and_audio_never_plays() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "uno");
        hub.seed_conversation("c-2", "dos");
        hub.set_notify_device(Some("dev-mac"));
    });
    r.ready().await;
    eventually("audio stream", || {
        streams(&r).iter().any(|s| s.path == "/events?audio=1")
    })
    .await;
    assert_eq!(r.health.conversation().notify_device, Some(true));
    r.open("c-1").await;
    assert_eq!(r.health.chat().list[0].id, "c-2");
    r.hub.push("c-1", "recordatorio", true);
    eventually("shown", || {
        r.last_turn()
            .is_some_and(|t| t.source == TurnSource::Push && t.reply == "recordatorio")
    })
    .await;
    assert_eq!(
        r.health.chat().list[0].id,
        "c-1",
        "marked: moved to the top"
    );
    tokio::time::sleep(Duration::from_secs(10)).await;
    assert_eq!(r.health.snapshot().stats.events_audio_dropped, 1);
    assert_eq!(r.speaker.snapshot().opens, 0);
    assert_eq!(r.mic.opens(), 0);
    r.stop().await;
}

/// The 25 s rotation stays invisible with the notification device on: every reopen keeps
/// `?audio=1`, the session never changes, nothing is fetched again.
#[tokio::test(start_paused = true)]
async fn rotation_still_invisible_with_notify() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.set_notify_device(Some("dev-mac"));
    });
    r.ready().await;
    eventually("audio stream", || {
        streams(&r).iter().any(|s| s.path == "/events?audio=1")
    })
    .await;
    let count = |r: &Rig| {
        (
            r.calls("GET", "/auth/me").len(),
            r.calls("GET", "/conversations/agents").len(),
            r.routes
                .seen()
                .iter()
                .filter(|s| s.path == "/conversations")
                .count(),
        )
    };
    let before = count(&r);
    tokio::time::sleep(Duration::from_secs(600)).await;
    assert_eq!(count(&r), before, "rotations fetch nothing");
    let s = streams(&r);
    assert!(s.len() > 20, "{}", s.len());
    assert!(s[1..].iter().all(|s| s.path == "/events?audio=1"));
    let snap = r.health.snapshot();
    assert_eq!(snap.stats.sessions_started, 1);
    assert_eq!(snap.stats.stream_audio_switches, 1);
    assert!(matches!(snap.link, LinkState::Ready { .. }));
    r.stop().await;
}

/// A flood of `resync` asks for one state at a time (`queues`), and the newest round is done.
#[tokio::test(start_paused = true)]
async fn a_resync_flood_checks_one_running_turn_at_a_time() {
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    hub.seed_conversation("c-1", "Serie"); // its state has no turn
    let state =
        r#"{"id":"c-1","agent":"main","created_at":"x","turn":null,"pending":[],"as_of":1}"#;
    let path = "/conversations/c-1";
    routes.set_delayed("GET", path, 503, state, Duration::from_secs(2));
    let asked = || routes.seen().iter().filter(|r| r.path == path).count();
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    a.in_tx.send(running_turn()).await.unwrap();
    for _ in 0..100 {
        a.in_tx.send(Inbound::Resync).await.unwrap();
    }
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(asked(), 1, "one in flight");
    routes.set("GET", path, 200, state);
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert_eq!(asked(), 2, "the newest round");
    assert!(a.activity.borrow().is_empty());
    a.stop().await;
}

/// A state that never comes is asked ever more rarely and keeps nobody waiting; one that cannot be
/// read ends nothing.
#[tokio::test(start_paused = true)]
async fn a_state_that_never_comes_backs_off_alone() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/conversations/c-1", 503, "{}");
    routes.set("GET", "/conversations/c-2", 200, "{}");
    let over = r#"{"id":"c-3","agent":"main","created_at":"x","turn":null,"pending":[],"as_of":1}"#;
    routes.set("GET", "/conversations/c-3", 200, over);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    for c in ["c-1", "c-2", "c-3"] {
        a.in_tx.send(running_turn_of(c)).await.unwrap();
    }
    a.in_tx.send(Inbound::Resync).await.unwrap();
    tokio::time::sleep(Duration::from_secs(1)).await;
    let runs = |a: &Alone| -> Vec<String> {
        let turns = a.activity.borrow();
        turns.iter().map(|t| t.conversation.clone()).collect()
    };
    assert_eq!(runs(&a), ["c-1", "c-2"], "c-3 did not wait for the others");
    let asked = |p: &str| routes.seen().iter().filter(|r| r.path == p).count();
    tokio::time::sleep(Duration::from_secs(3600)).await;
    // 0, 15, 45, 105, 225, 465 s, then every 300 s.
    assert_eq!(asked("/conversations/c-1"), 16);
    assert_eq!(asked("/conversations/c-2"), 16);
    assert_eq!(asked("/conversations/c-3"), 1);
    assert_eq!(runs(&a), ["c-1", "c-2"]);
    a.stop().await;
}

fn running_turn() -> Inbound {
    running_turn_of("c-1")
}

/// A turn of `conv` starts.
fn running_turn_of(conv: &str) -> Inbound {
    let json = &format!(
        r#"{{"type":"turn_start","turn_id":"t-1","conversation":"{conv}","origin":"user"}}"#
    );
    Inbound::Event {
        ev: decode_event(json),
        id: Some(1),
        bytes: json.len(),
        charge: ByteBudget::new(1 << 20).try_charge(json.len()).unwrap(),
    }
}

/// Another account, even with no `SignedOut` in between, never sees what A had running; and it
/// does not wait for the pace of the pushes. The link down alone keeps it.
#[tokio::test(start_paused = true)]
async fn another_account_empties_the_activity_at_once() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    a.in_tx.send(running_turn()).await.unwrap();
    let soon = Duration::from_millis(20);
    tokio::time::sleep(soon).await;
    assert_eq!(a.activity.borrow().len(), 1);
    a.in_tx.send(Inbound::Down).await.unwrap();
    tokio::time::sleep(soon).await;
    assert_eq!(a.activity.borrow().len(), 1, "offline: the last known");
    let mut other = fresh_up();
    if let Inbound::Up { api, .. } = &mut other {
        api.token = "t-b".to_owned().into();
    }
    a.in_tx.send(other).await.unwrap();
    tokio::time::sleep(soon).await;
    assert!(a.activity.borrow().is_empty(), "well before 250 ms");
    a.stop().await;
}

/// Review (S4 PR 6, low): a fresh link of ANOTHER account stops the reply being listened to,
/// even with no `SignedOut` in between; a fresh link of the same account does not.
#[tokio::test(start_paused = true)]
async fn a_fresh_link_of_another_account_stops_the_listen() {
    use fogar_ports::ipc::ListenState;
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    hub.set_config(|c| c.speech_ms = 60_000);
    hub.seed_conversation("c-1", "Serie");
    let reply = hub.seed_history("c-1", "assistant", "puesta").unwrap();
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    let (tx, rx) = oneshot::channel();
    a.cmd_tx
        .send(Command::Open("c-1".into(), tx))
        .await
        .unwrap();
    rx.await.unwrap();
    eventually("history", || !a.conv.borrow().entries.is_empty()).await;
    let (_owner, owner) = oneshot::channel::<Infallible>();
    let (tx, rx) = oneshot::channel();
    let listen = Command::Listen {
        conversation: "c-1".into(),
        turn_id: None,
        history_id: Some(reply),
        owner,
        reply: tx,
    };
    a.cmd_tx.send(listen).await.unwrap();
    assert_eq!(rx.await.unwrap(), Ok(()));
    let state = |a: &Alone| a.conv.borrow().listen.as_ref().map(|l| l.state);
    eventually("playing", || state(&a) == Some(ListenState::Playing)).await;
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(
        state(&a),
        Some(ListenState::Playing),
        "same account: plays on"
    );
    let mut other = fresh_up();
    if let Inbound::Up { api, .. } = &mut other {
        api.token = "t-b".to_owned().into();
    }
    a.in_tx.send(other).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(state(&a), None, "account B never hears A's reply");
    a.stop().await;
}

// ---- property: nothing plays without a future `listen` ----------------------------------

#[derive(Debug, Clone)]
enum Step {
    Up(bool),
    Down,
    Resync,
    SignedOut,
    Ev(usize),
    Notify(bool),
    Send(bool),
    Withdraw,
    Older,
    New,
    Open,
    Wait(u64),
}

/// `/events` data: push turns with audio, other turns, messages, oddities.
const EVENTS: &[&str] = &[
    r#"{"type":"turn_start","turn_id":"p-1","conversation":"c-1","origin":"push","by":null}"#,
    r#"{"type":"token","turn_id":"p-1","conversation":"c-1","text":"aviso"}"#,
    r#"{"type":"audio","turn_id":"p-1","conversation":"c-1","data":"AAAA"}"#,
    r#"{"type":"turn_end","turn_id":"p-1","conversation":"c-1","reason":"done"}"#,
    r#"{"type":"turn_start","turn_id":"t-1","conversation":"c-1","origin":"user","by":{"device_id":"d","name":"Cocina","self":false}}"#,
    r#"{"type":"token","turn_id":"t-1","conversation":"c-1","text":"hola"}"#,
    r#"{"type":"audio","turn_id":"t-1","data":"AAAA"}"#,
    r#"{"type":"message","id":"run-1","conversation":"c-1","text":"x","state":"pending","from":{"source":"device","self":true}}"#,
    r#"{"type":"message","id":"run-1","conversation":"c-1","text":"x","state":"withdrawn","from":{"source":"device","self":true}}"#,
    r#"{"type":"error","code":"TURN_ERROR","message":"x","turn_id":"t-1","conversation":"c-1"}"#,
    r#"{"type":"start_recording","open_mic":true}"#,
    r#"not json {{"#,
];

fn step() -> impl proptest::strategy::Strategy<Value = Step> {
    use proptest::prelude::*;
    prop_oneof![
        1 => any::<bool>().prop_map(Step::Up),
        1 => Just(Step::Down),
        1 => Just(Step::Resync),
        1 => Just(Step::SignedOut),
        4 => (0..EVENTS.len()).prop_map(Step::Ev),
        2 => any::<bool>().prop_map(Step::Notify),
        1 => any::<bool>().prop_map(Step::Send),
        1 => Just(Step::Withdraw),
        1 => Just(Step::Older),
        1 => Just(Step::New),
        1 => Just(Step::Open),
        1 => (0..30_000u64).prop_map(Step::Wait),
    ]
}

/// Runs `steps` against the engine over a hub where this device is (or becomes) the
/// notification device; `true` when notify was on at some point.
async fn run_steps(steps: Vec<Step>) -> (bool, Alone) {
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    hub.seed_conversation("c-1", "Serie");
    hub.set_notify_device(Some("dev-mac"));
    let a = alone(&routes);
    let budget = ByteBudget::new(1 << 20);
    let mut was_on = false;
    // The answers are kept until the end: a closed reply makes the engine skip the command.
    let mut keep: Vec<Box<dyn std::any::Any>> = Vec::new();
    a.in_tx.send(up(false)).await.unwrap();
    for (n, s) in steps.into_iter().enumerate() {
        let ask = |cmd: Command| {
            let _ = a.cmd_tx.try_send(cmd);
        };
        fn reply<T: 'static>(keep: &mut Vec<Box<dyn std::any::Any>>) -> oneshot::Sender<T> {
            let (tx, rx) = oneshot::channel::<T>();
            keep.push(Box::new(rx));
            tx
        }
        match s {
            Step::Up(resumed) => a.in_tx.send(up(resumed)).await.unwrap(),
            Step::Down => a.in_tx.send(Inbound::Down).await.unwrap(),
            Step::Resync => a.in_tx.send(Inbound::Resync).await.unwrap(),
            Step::SignedOut => a.in_tx.send(Inbound::SignedOut).await.unwrap(),
            Step::Ev(i) => {
                let json = EVENTS[i];
                let charge = budget.try_charge(json.len()).unwrap();
                let ev = Inbound::Event {
                    ev: decode_event(json),
                    id: Some(2_000_000 + n as u64),
                    bytes: json.len(),
                    charge,
                };
                a.in_tx.send(ev).await.unwrap();
            }
            Step::Notify(on) => ask(Command::SetNotify(on, reply(&mut keep))),
            Step::Send(now) => ask(Command::SendText("hola".into(), now, reply(&mut keep))),
            Step::Withdraw => ask(Command::Withdraw("run-1".into(), reply(&mut keep))),
            Step::Older => ask(Command::LoadOlder(None, reply(&mut keep))),
            Step::New => ask(Command::New(None, reply(&mut keep))),
            Step::Open => ask(Command::Open("c-1".into(), reply(&mut keep))),
            Step::Wait(ms) => tokio::time::sleep(Duration::from_millis(ms)).await,
        }
        tokio::task::yield_now().await;
        was_on |= a.audio.borrow().is_some();
    }
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(budget.in_use(), 0, "every charge released");
    drop(keep);
    (was_on, a)
}

proptest::proptest! {
    #![proptest_config(proptest::prelude::ProptestConfig::with_cases(48))]
    /// Review focus 4 (property): no sequence of `/events` events (push turns and `audio`
    /// included, with the notification device on or off) and IPC commands other than a future
    /// `listen` makes the speaker play, nor opens the microphone.
    ///
    /// Covers (T2-L5): the engine fed directly (`Inbound` and `Command`s, no link task), the
    /// event kinds in `EVENTS` in any order and count, links up/down/resync/sign-out, and the
    /// commands Send, Withdraw, Older, New, Open, SetNotify, with paused time; its REST calls are
    /// answered by the mock hub (one conversation, this Mac as the notification device). Does NOT
    /// cover: the link's own SSE reading (the `audio` drop in `link.rs` is tested there and in
    /// `push_text_shows_and_audio_never_plays`), event bodies other than those fixtures,
    /// `CaptureStart` (never asked for, so takes are out of scope here), gateway failures or odd
    /// answers, or sequences longer than 60 steps.
    #[test]
    fn no_event_sequence_without_listen_plays(steps in proptest::collection::vec(step(), 1..60)) {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .start_paused(true)
            .build()
            .unwrap();
        rt.block_on(async {
            let (_was_on, a) = run_steps(steps).await;
            assert_eq!(a.speaker.snapshot().opens, 0);
            assert_eq!(a.mic.opens(), 0);
            a.stop().await;
        });
    }
}

/// Review M1: a device without the write scope is read-only from its `/auth/me` (no write is
/// even tried) and stays so after a resync.
#[tokio::test(start_paused = true)]
async fn read_only_from_auth_me_stays_after_a_resync() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.missing_scope(Scope::Write);
    });
    r.ready().await;
    assert!(r.health.conversation().read_only);
    r.open("c-1").await;
    assert_eq!(r.send("hola").await, Some(Err(TextRefusal::MissingScope)));
    r.hub.go_silent();
    r.hub.other_device_send("c-1", "perdido");
    tokio::time::sleep(Duration::from_secs(5)).await;
    r.hub.forget_buffer();
    eventually("resync", || r.health.snapshot().stats.events_resync == 1).await;
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert!(r.health.conversation().read_only);
    assert!(r.calls("POST", "/").is_empty());
    r.stop().await;
}

/// The property's runs do reach the notify-on state (it is not vacuous).
#[tokio::test(start_paused = true)]
async fn the_property_reaches_notify_on() {
    let (was_on, a) = run_steps(vec![
        Step::Wait(500),
        Step::Ev(2),
        Step::Ev(0),
        Step::Notify(false),
        Step::Wait(500),
    ])
    .await;
    assert!(was_on);
    // The commands do reach the engine (and the gateway): notify went off again.
    assert!(a.audio.borrow().is_none());
    assert_eq!(a.conv.borrow().notify_device, Some(false));
    assert_eq!(a.speaker.snapshot().opens, 0);
    a.stop().await;
}

// ---- IPC v9: the account, the home's state and OpenClaw ----------------------------------

const OWNER_ME: &str = r#"{"user":{"id":"u","username":"sito","display_name":"Sito","role":"owner"},"home":{"id":"h","name":"green-house"},"scopes":["conversations:read","conversations:write","home:read","home:admin"]}"#;
const MEMBER_ME: &str = r#"{"user":{"id":"u","username":"ana","display_name":"Ana","role":"member"},"home":{"id":"h","name":"green-house"},"scopes":["conversations:read","conversations:write","home:read"]}"#;
/// An admin whose device was not granted `home:admin` (an old login): not an administrator.
const ADMIN_NO_SCOPE_ME: &str = r#"{"user":{"id":"u","username":"sito","display_name":"Sito","role":"admin"},"home":null,"scopes":["conversations:write","home:read"]}"#;

fn state_json(orchestrator: &str) -> String {
    format!(
        r#"{{"gateway":{{"version":"5.2.1"}},"services":{{"orchestrator":{{"state":"{orchestrator}","last_error":null}}}},"sessions":[]}}"#
    )
}

fn reads(routes: &HttpRoutes) -> usize {
    routes
        .seen()
        .iter()
        .filter(|r| r.method == "GET" && r.path == "/system/state")
        .count()
}

impl Alone {
    /// `WatchSystemState { on: true }` of one connection: its answer and its owner.
    async fn watch(&self) -> (Result<(), ActionRefusal>, oneshot::Sender<Infallible>) {
        let (owner_tx, owner) = oneshot::channel();
        let (tx, rx) = oneshot::channel();
        self.cmd_tx
            .send(Command::WatchSystemState { owner, reply: tx })
            .await
            .unwrap();
        (rx.await.unwrap(), owner_tx)
    }
    fn last_read(&self) -> Option<SystemStateUpdate> {
        self.system.borrow().1.clone()
    }
    fn orchestrator(&self) -> ServiceState {
        self.status.borrow().orchestrator
    }
}

/// `/auth/me` says who is signed in; an owner with `home:admin` watches the home's state:
/// one read at a time (a slow gateway never gets two), each `SYSTEM_STATE_EVERY` after the
/// previous one ended; OpenClaw follows each read; when the last watcher goes the reads stop.
#[tokio::test(start_paused = true)]
async fn an_admin_watches_the_state_one_read_at_a_time() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/auth/me", 200, OWNER_ME);
    let slow = Duration::from_secs(3);
    routes.set_delayed("GET", "/system/state", 200, state_json("CONNECTED"), slow);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let want = AccountInfo::new(
        "Sito".into(),
        "sito".into(),
        "owner".into(),
        "green-house".into(),
    )
    .with_admin(true);
    assert_eq!(a.status.borrow().account, Some(want));
    assert_eq!(
        a.orchestrator(),
        ServiceState::Unknown,
        "nobody watches yet"
    );
    assert_eq!(reads(&routes), 0, "never read on its own");

    let (r, owner) = a.watch().await;
    assert_eq!(r, Ok(()));
    tokio::time::sleep(Duration::from_millis(10)).await;
    assert_eq!(reads(&routes), 1, "the first watcher reads at once");
    tokio::time::sleep(slow).await;
    assert_eq!(
        a.last_read(),
        Some(SystemStateUpdate::State(state_json("CONNECTED")))
    );
    assert_eq!(a.orchestrator(), ServiceState::Up);
    // Reads start at ~0, 5.5, 11, 16.5 s (3 s each + 2.5 s apart): never overlapping.
    let (r2, owner2) = a.watch().await;
    assert_eq!(r2, Ok(()), "a second connection joins the same reads");
    tokio::time::sleep(Duration::from_secs(17)).await;
    assert_eq!(reads(&routes), 4);

    for (state, want) in [
        ("RECONNECTING", ServiceState::Reconnecting),
        ("DEGRADED", ServiceState::Down),
        ("CONNECTED", ServiceState::Up),
        ("SOMETHING_NEW", ServiceState::Unknown),
    ] {
        routes.set("GET", "/system/state", 200, state_json(state));
        eventually(state, || a.orchestrator() == want).await;
    }

    drop((owner, owner2));
    tokio::time::sleep(Duration::from_secs(5)).await;
    let n = reads(&routes);
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(reads(&routes), n, "no watcher, no reads");
    assert_eq!(a.orchestrator(), ServiceState::Unknown);
    a.stop().await;
}

/// A member, or an admin without `home:admin` on this device, is not an administrator: the
/// watch is refused and the gateway is never asked. Before `/auth/me` answered: not ready.
#[tokio::test(start_paused = true)]
async fn only_an_administrator_may_watch() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/system/state", 200, state_json("CONNECTED"));
    let a = alone(&routes);
    assert_eq!(
        a.watch().await.0,
        Err(ActionRefusal::NotReady),
        "unknown yet"
    );
    for (me, role, home) in [
        (MEMBER_ME, "member", "green-house"),
        (ADMIN_NO_SCOPE_ME, "admin", ""),
    ] {
        routes.set("GET", "/auth/me", 200, me);
        a.in_tx.send(fresh_up()).await.unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        let acc = a.status.borrow().account.clone().unwrap();
        assert_eq!((acc.role.as_str(), acc.home.as_str()), (role, home));
        assert!(!acc.admin, "{role}");
        assert_eq!(
            a.watch().await.0,
            Err(ActionRefusal::MissingScope),
            "{role}"
        );
    }
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(reads(&routes), 0);
    a.stop().await;
}

/// `/auth/me` of a person with a role of the home's own: never `manage`, these permissions.
fn own_role_me(permissions: &str) -> String {
    format!(
        r#"{{"user":{{"id":"u","username":"ana","display_name":"Ana","role":"member"}},"home":null,"scopes":["conversations:write","home:read","home:admin"],"levels":["read","operate","sensitive"],"permissions":{permissions}}}"#
    )
}

/// The home's state is for whoever the gateway lets read it: `status` or `settings`, not the
/// administrator's level (which still decides the delicate approvals).
#[tokio::test(start_paused = true)]
async fn the_state_is_for_who_holds_its_permission() {
    let manager = |permissions: &str| {
        own_role_me(permissions).replace(r#""sensitive"]"#, r#""sensitive","manage"]"#)
    };
    for (me, admin, sees) in [
        (own_role_me(r#"["chat","status"]"#), false, true),
        (own_role_me(r#"["settings"]"#), false, true),
        (own_role_me(r#"["chat","people",7]"#), false, false),
        (own_role_me("[]"), false, false),
        (manager(r#"["people"]"#), true, false),
        // A gateway without permissions: the administrator, as ever.
        (manager("null"), true, true),
        (own_role_me("null"), false, false),
    ] {
        let routes = HttpRoutes::fogar();
        EventsHub::new().install(&routes);
        routes.set("GET", "/auth/me", 200, me.clone());
        routes.set("GET", "/system/state", 200, state_json("CONNECTED"));
        let a = alone(&routes);
        a.in_tx.send(fresh_up()).await.unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(a.status.borrow().account.as_ref().unwrap().admin, admin);
        let (r, _owner) = a.watch().await;
        let want = if sees {
            Ok(())
        } else {
            Err(ActionRefusal::MissingScope)
        };
        assert_eq!(r, want, "{me}");
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(reads(&routes), usize::from(sees), "{me}");
        a.stop().await;
    }
}

/// The permission goes while it is watched: the gateway cuts `/events`, the resync asks who one is
/// again, and the reads stop with nothing left on show.
#[tokio::test(start_paused = true)]
async fn a_permission_taken_away_stops_the_watch() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/auth/me", 200, own_role_me(r#"["status"]"#));
    // Slow, so that the stop comes from `/auth/me` and not from a refused read.
    let slow = Duration::from_secs(5);
    routes.set_delayed("GET", "/system/state", 200, state_json("CONNECTED"), slow);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let (r, owner) = a.watch().await;
    assert_eq!(r, Ok(()));
    eventually("read", || a.orchestrator() == ServiceState::Up).await;

    routes.set("GET", "/auth/me", 200, own_role_me(r#"["chat"]"#));
    a.in_tx.send(Inbound::Resync).await.unwrap();
    eventually("told", || {
        a.last_read() == Some(SystemStateUpdate::Failed(SystemStateError::Forbidden))
    })
    .await;
    assert!(owner.is_closed());
    assert_eq!(a.orchestrator(), ServiceState::Unknown);
    let n = reads(&routes);
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(reads(&routes), n, "no more reads");
    assert_eq!(a.watch().await.0, Err(ActionRefusal::MissingScope));
    a.stop().await;
}

/// 401/403 stop the reads for every watcher (told `Forbidden`); a 5xx or an odd body does not
/// (told `Unavailable`, read again).
#[tokio::test(start_paused = true)]
async fn forbidden_stops_the_reads_and_failures_do_not() {
    for status in [401, 403] {
        let routes = HttpRoutes::fogar();
        EventsHub::new().install(&routes);
        routes.set("GET", "/auth/me", 200, OWNER_ME);
        routes.set(
            "GET",
            "/system/state",
            status,
            r#"{"detail":"missing_scope"}"#,
        );
        let a = alone(&routes);
        a.in_tx.send(fresh_up()).await.unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        let (r, _owner) = a.watch().await;
        assert_eq!(r, Ok(()));
        eventually("forbidden", || {
            a.last_read() == Some(SystemStateUpdate::Failed(SystemStateError::Forbidden))
        })
        .await;
        tokio::time::sleep(Duration::from_secs(30)).await;
        assert_eq!(reads(&routes), 1, "{status}: stopped");
        assert_eq!(a.orchestrator(), ServiceState::Unknown);
        a.stop().await;
    }
    for (status, body) in [(500, "{}"), (200, "[1,2]"), (200, "not json")] {
        let routes = HttpRoutes::fogar();
        EventsHub::new().install(&routes);
        routes.set("GET", "/auth/me", 200, OWNER_ME);
        routes.set("GET", "/system/state", status, body);
        let a = alone(&routes);
        a.in_tx.send(fresh_up()).await.unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        let (r, _owner) = a.watch().await;
        assert_eq!(r, Ok(()));
        tokio::time::sleep(Duration::from_secs(6)).await;
        assert_eq!(
            a.last_read(),
            Some(SystemStateUpdate::Failed(SystemStateError::Unavailable)),
            "{status} {body}"
        );
        assert_eq!(reads(&routes), 3, "{status} {body}: read again");
        a.stop().await;
    }
}

/// Signing out stops the reads (watchers told `Forbidden`) and forgets the account; offline
/// the reads wait for the link (OpenClaw unknown meanwhile).
#[tokio::test(start_paused = true)]
async fn sign_out_and_offline_stop_the_reads() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/auth/me", 200, OWNER_ME);
    routes.set("GET", "/system/state", 200, state_json("RECONNECTING"));
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let (r, _owner) = a.watch().await;
    assert_eq!(r, Ok(()));
    eventually("reconnecting", || {
        a.orchestrator() == ServiceState::Reconnecting
    })
    .await;
    a.in_tx.send(Inbound::Down).await.unwrap();
    tokio::time::sleep(Duration::from_secs(10)).await;
    let offline = reads(&routes);
    assert_eq!(a.orchestrator(), ServiceState::Unknown, "offline");
    tokio::time::sleep(Duration::from_secs(10)).await;
    assert_eq!(reads(&routes), offline, "no read while offline");
    a.in_tx.send(up(true)).await.unwrap();
    eventually("back", || reads(&routes) > offline).await;

    a.in_tx.send(Inbound::SignedOut).await.unwrap();
    eventually("told", || {
        a.last_read() == Some(SystemStateUpdate::Failed(SystemStateError::Forbidden))
    })
    .await;
    assert_eq!(a.status.borrow().account, None);
    assert_eq!(a.orchestrator(), ServiceState::Unknown);
    let n = reads(&routes);
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(reads(&routes), n);
    assert_eq!(a.watch().await.0, Err(ActionRefusal::NotReady));
    a.stop().await;
}

/// A watch stopped while a read is still running (the account turned out not to be an
/// administrator) and asked again once it is: the running read is reused, never doubled.
#[tokio::test(start_paused = true)]
async fn a_watch_stopped_and_asked_again_does_not_double_the_running_read() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/auth/me", 200, OWNER_ME);
    routes.set_delayed(
        "GET",
        "/system/state",
        200,
        state_json("CONNECTED"),
        Duration::from_secs(10),
    );
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let (r, _first) = a.watch().await;
    assert_eq!(r, Ok(()));
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(reads(&routes), 1);

    // `PATCH /auth/me` says a member (the watch stops), then an administrator again.
    for (me, notify) in [(MEMBER_ME, true), (OWNER_ME, false)] {
        let me = if notify {
            format!(
                r#"{},"notify_client_id":"dev-mac"}}"#,
                me.trim_end_matches('}')
            )
        } else {
            me.to_owned()
        };
        routes.set("PATCH", "/auth/me", 200, me);
        let (tx, rx) = oneshot::channel();
        a.cmd_tx.send(Command::SetNotify(notify, tx)).await.unwrap();
        assert_eq!(rx.await.unwrap(), Ok(()));
    }
    assert_eq!(
        a.last_read(),
        Some(SystemStateUpdate::Failed(SystemStateError::Forbidden))
    );
    let (r, _second) = a.watch().await;
    assert_eq!(r, Ok(()));
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert_eq!(reads(&routes), 1, "the read in flight is the one");
    tokio::time::sleep(Duration::from_secs(6)).await;
    assert_eq!(
        a.last_read(),
        Some(SystemStateUpdate::State(state_json("CONNECTED"))),
        "its answer reaches the new watch"
    );
    a.stop().await;
}

/// A state over what fits one IPC frame is `TooLarge`, and it is read again after
/// `SYSTEM_STATE_TOO_LARGE_EVERY`, not every `SYSTEM_STATE_EVERY`.
#[tokio::test(start_paused = true)]
async fn a_state_too_large_for_a_frame_is_read_again_only_later() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/auth/me", 200, OWNER_ME);
    routes.set(
        "GET",
        "/system/state",
        200,
        vec![b' '; fogar_ports::gateway_http::SYSTEM_STATE_MAX_BODY_BYTES + 1],
    );
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let (r, _owner) = a.watch().await;
    assert_eq!(r, Ok(()));
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(
        a.last_read(),
        Some(SystemStateUpdate::Failed(SystemStateError::TooLarge))
    );
    assert_eq!(a.orchestrator(), ServiceState::Unknown);
    tokio::time::sleep(SYSTEM_STATE_TOO_LARGE_EVERY - Duration::from_secs(5)).await;
    assert_eq!(reads(&routes), 1, "spaced: nothing every 2.5 s");
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert_eq!(reads(&routes), 2, "and again after the long wait");
    a.stop().await;
}

/// 5.4: the gateway decides with `levels` (`manage` = administrator), whatever the role says;
/// without `levels` (a 5.3 gateway) the role + `home:admin` rule still applies.
#[test]
fn admin_is_what_the_gateway_levels_say() {
    let me = |json: &str| serde_json::from_str::<Me>(json).unwrap();
    let with = |base: &str, levels: &str| {
        let mut v: serde_json::Value = serde_json::from_str(base).unwrap();
        v["levels"] = serde_json::from_str(levels).unwrap();
        me(&v.to_string())
    };
    // `levels` wins over the role in both directions.
    assert!(!is_admin(&with(OWNER_ME, r#"["read","operate"]"#)));
    assert!(is_admin(&with(
        MEMBER_ME,
        r#"["read","operate","sensitive","manage"]"#
    )));
    // A level this client does not know grants nothing; `null` is a gateway before 5.4.
    assert!(!is_admin(&with(
        OWNER_ME,
        r#"["read","operate","godmode"]"#
    )));
    assert!(is_admin(&with(OWNER_ME, "null")));
    // An odd element keeps the rest of `/auth/me` and grants nothing; `[]` is «no admin».
    assert!(!is_admin(&with(
        OWNER_ME,
        r#"[1,{"manage":true},["manage"]]"#
    )));
    assert!(is_admin(&with(MEMBER_ME, r#"[1,"manage"]"#)));
    assert!(!is_admin(&with(OWNER_ME, "[]")));
    // No `levels` at all (5.3): the old rule.
    assert!(is_admin(&me(OWNER_ME)));
    assert!(!is_admin(&me(MEMBER_ME)));
    assert!(!is_admin(&me(ADMIN_NO_SCOPE_ME)));
}

/// #71: a body over the read cap (5.10.1 `steps`), as many times as the route is set.
fn too_big() -> Vec<u8> {
    vec![b' '; fogar_ports::gateway_http::MAX_LIST_BODY_BYTES + 1]
}

fn state_reads(r: &Rig) -> usize {
    r.calls("GET", "/conversations/c-1")
        .iter()
        .filter(|c| c.path == "/conversations/c-1?messages=50")
        .count()
}

fn history_paths(r: &Rig) -> Vec<String> {
    r.calls("GET", "/conversations/c-1/messages")
        .into_iter()
        .map(|c| c.path)
        .collect()
}

/// A gateway that brings the history with the state opens in ONE request; when both do not fit
/// together, in the steps of an older one.
#[tokio::test(start_paused = true)]
async fn a_conversation_opens_in_one_request() {
    let mut r = rig_with(|hub, _| {
        hub.set_config(|c| c.open_with_messages = true);
        hub.seed_conversation("c-1", "Serie");
        hub.seed_history("c-1", "user", "hola");
        hub.seed_history("c-1", "assistant", "Hola.");
    });
    r.ready().await;
    r.open("c-1").await;
    assert_eq!(r.shown(), [pair("hola", "Hola.")]);
    assert_eq!((state_reads(&r), history_paths(&r).len()), (1, 0));
    // Live from there on.
    r.send("otra").await.unwrap().unwrap();
    eventually("answered", || {
        r.shown()
            .last()
            .is_some_and(|(m, a)| m == "otra" && !a.is_empty())
    })
    .await;
    r.routes
        .set("GET", "/conversations/c-1?messages=50", 200, too_big());
    r.open("c-1").await;
    assert_eq!((state_reads(&r), history_paths(&r).len()), (2, 1));
    assert!(r.shown().len() >= 2);
    r.stop().await;
}

/// #71: a history page too large for the cap is asked again with fewer messages, never
/// re-opened every `REOPEN_AFTER`.
#[tokio::test(start_paused = true)]
async fn a_history_too_large_is_asked_again_with_fewer_messages() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "Serie");
        routes.set(
            "GET",
            "/conversations/c-1/messages?limit=50",
            200,
            too_big(),
        );
        routes.set(
            "GET",
            "/conversations/c-1/messages?limit=10",
            200,
            r#"{"conversation_id":"c-1","messages":[{"id":"m-1","role":"user","text":"pon la serie","timestamp":null,"steps":null},{"id":"m-2","role":"assistant","text":"puesta","timestamp":null,"steps":[]}],"has_more":true}"#,
        );
    });
    r.ready().await;
    r.open("c-1").await;
    assert_eq!(r.shown(), [pair("pon la serie", "puesta")]);
    assert_eq!(
        history_paths(&r),
        [
            "/conversations/c-1/messages?limit=50",
            "/conversations/c-1/messages?limit=10"
        ]
    );
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(state_reads(&r), 1, "not re-opened");
    assert_eq!(history_paths(&r).len(), 2);
    r.stop().await;
}

/// #71: when not even one message fits, the conversation opens without history (older pages
/// say there is more) instead of retrying forever.
#[tokio::test(start_paused = true)]
async fn a_history_that_never_fits_opens_without_history() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "Serie");
        for limit in [50, 10, 1] {
            let path = format!("/conversations/c-1/messages?limit={limit}");
            routes.set("GET", &path, 200, too_big());
        }
    });
    r.ready().await;
    r.open("c-1").await;
    assert!(r.shown().is_empty());
    assert_eq!(r.health.chat().older(), Some((None, true)));
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(history_paths(&r).len(), 3, "50, 10, 1 and no more");
    assert_eq!(state_reads(&r), 1, "not re-opened");
    r.stop().await;
}

/// #71: a state too large for the cap is read again only after `REOPEN_TOO_LARGE_AFTER`, not
/// every `REOPEN_AFTER`.
#[tokio::test(start_paused = true)]
async fn a_state_too_large_is_read_again_only_later() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "Serie");
        routes.set("GET", "/conversations/c-1", 200, too_big());
        routes.set("GET", "/conversations/c-1?messages=50", 200, too_big());
    });
    r.ready().await;
    r.cmd(|tx| Command::Open("c-1".into(), tx)).await.unwrap();
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(state_reads(&r), 1);
    let mut v = ConversationView::default();
    r.health.chat().render(&mut v);
    assert_eq!(v.state, ListState::Failed, "said, not shown as empty");
    tokio::time::sleep(REOPEN_TOO_LARGE_AFTER - Duration::from_secs(5)).await;
    assert_eq!(state_reads(&r), 1, "spaced: not every REOPEN_AFTER");
    tokio::time::sleep(Duration::from_secs(10)).await;
    assert_eq!(state_reads(&r), 2, "and again after the long wait");
    r.stop().await;
}

/// Review of #71: the very turn that makes the state too large overflows the opening's event
/// buffer; that overflow must not bring the next read forward.
#[tokio::test(start_paused = true)]
async fn an_overflow_while_waiting_does_not_read_the_state_early() {
    let mut r = rig_with(|hub, routes| {
        hub.seed_conversation("c-1", "Serie");
        routes.set("GET", "/conversations/c-1", 200, too_big());
        routes.set("GET", "/conversations/c-1?messages=50", 200, too_big());
    });
    r.ready().await;
    r.cmd(|tx| Command::Open("c-1".into(), tx)).await.unwrap();
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(state_reads(&r), 1);
    let long = "x".repeat(20_000);
    for _ in 0..4 {
        r.hub.push("c-1", &long, false);
    }
    tokio::time::sleep(Duration::from_secs(10)).await;
    assert_eq!(state_reads(&r), 1, "the overflow waits for the timer");
    tokio::time::sleep(REOPEN_TOO_LARGE_AFTER).await;
    assert_eq!(state_reads(&r), 2);
    r.stop().await;
}

// ---- Approvals tray (IPC v10, gateway §20) -------------------------------------------------

fn requested(id: &str, conv: &str, risk: &str) -> String {
    format!(
        r#"{{"type":"approval_requested","id":"{id}","conversation":"{conv}","kind":"exec","title":"Ejecutar","summary":"ls -la","risk":"{risk}","expires_at":"2026-12-16T18:00:00+00:00"}}"#
    )
}

fn resolved(id: &str, decision: &str, by: &str) -> String {
    format!(
        r#"{{"type":"approval_resolved","id":"{id}","conversation":"c-1","decision":"{decision}","by":{by}}}"#
    )
}

/// `GET /approvals` answering these (oldest first).
fn listed(ids: &[&str]) -> String {
    let items: Vec<String> = ids.iter().map(|i| requested(i, "c-1", "normal")).collect();
    format!("[{}]", items.join(","))
}

async fn ev(a: &Alone, budget: &ByteBudget, json: &str) {
    let charge = budget.try_charge(json.len()).unwrap();
    a.in_tx
        .send(Inbound::Event {
            ev: decode_event(json),
            id: None,
            bytes: json.len(),
            charge,
        })
        .await
        .unwrap();
}

/// `(id, closed)` of each item, in order.
fn tray(a: &Alone) -> Vec<(String, bool)> {
    a.approvals
        .borrow()
        .items
        .iter()
        .map(|i| (i.id.clone(), i.resolved.is_some()))
        .collect()
}

fn ids(v: &[(&str, bool)]) -> Vec<(String, bool)> {
    v.iter().map(|(i, c)| ((*i).to_owned(), *c)).collect()
}

fn approval_reads(routes: &HttpRoutes) -> usize {
    routes
        .seen()
        .iter()
        .filter(|r| r.method == "GET" && r.path == "/approvals")
        .count()
}

async fn answer(a: &Alone, id: &str, approve: bool) -> ApprovalOutcome {
    let (tx, rx) = oneshot::channel();
    a.cmd_tx
        .send(Command::AnswerApproval {
            id: id.into(),
            approve,
            reply: tx,
        })
        .await
        .unwrap();
    rx.await.unwrap()
}

/// A fresh link reads the tray; a resync REPLACES it (a restarted gateway has new ids).
#[tokio::test(start_paused = true)]
async fn approvals_are_read_on_a_fresh_link_and_replaced_on_resync() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/approvals", 200, listed(&["ap-1", "ap-2"]));
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(tray(&a), ids(&[("ap-1", false), ("ap-2", false)]));
    routes.set("GET", "/approvals", 200, listed(&["ap-3"]));
    a.in_tx.send(Inbound::Resync).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(tray(&a), ids(&[("ap-3", false)]));
    a.stop().await;
}

/// Events that come while a read is in flight are replayed on top of it: nothing is lost and
/// nothing closed comes back.
#[tokio::test(start_paused = true)]
async fn events_during_a_read_are_replayed_on_top_of_it() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    let budget = ByteBudget::new(1 << 20);
    routes.set_delayed(
        "GET",
        "/approvals",
        200,
        listed(&["ap-1"]),
        Duration::from_secs(2),
    );
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    ev(&a, &budget, &requested("ap-2", "c-2", "normal")).await;
    ev(&a, &budget, &resolved("ap-1", "denied", "null")).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(tray(&a), ids(&[("ap-2", false)]), "live meanwhile");
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(tray(&a), ids(&[("ap-1", true), ("ap-2", false)]));
    // The closed one leaves after its hold; then nothing is timed any more.
    tokio::time::sleep(approvals::RESOLVED_HOLD).await;
    assert_eq!(tray(&a), ids(&[("ap-2", false)]));
    a.stop().await;
}

/// A gateway before 5.16 answers 404: live events only, not asked again until a fresh link.
#[tokio::test(start_paused = true)]
async fn an_old_gateway_is_live_only() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    let budget = ByteBudget::new(1 << 20);
    routes.set("GET", "/approvals", 404, r#"{"detail":"Not Found"}"#);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    a.in_tx.send(Inbound::Resync).await.unwrap();
    ev(&a, &budget, &requested("ap-1", "c-1", "high")).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(approval_reads(&routes), 1);
    assert_eq!(tray(&a), ids(&[("ap-1", false)]));
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(approval_reads(&routes), 2, "a fresh link asks again");
    a.stop().await;
}

/// Ingest: an unusable id is dropped, texts are cut at a char boundary, a 65th pending one is
/// refused and counted, and a closed one makes room.
#[tokio::test(start_paused = true)]
async fn ingest_drops_bad_ids_cuts_texts_and_keeps_the_cap() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    let budget = ByteBudget::new(1 << 20);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    ev(&a, &budget, &requested("", "c-1", "normal")).await;
    ev(&a, &budget, &requested("a/b", "c-1", "normal")).await;
    let long = "é".repeat(2000);
    let big = format!(
        r#"{{"type":"approval_requested","id":"ap-big","conversation":"c-1","kind":"plugin","title":"{long}","summary":"{long}"}}"#
    );
    ev(&a, &budget, &big).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    {
        let v = a.approvals.borrow();
        assert_eq!(v.items.len(), 1, "only the usable id");
        let it = &v.items[0];
        assert!(it.title.len() <= APPROVAL_TITLE_MAX_BYTES && it.title.starts_with('é'));
        assert!(it.summary.len() <= APPROVAL_SUMMARY_MAX_BYTES);
        assert_eq!(it.risk, ApprovalRisk::High, "no risk: the safe side");
    }
    for n in 1..queues::APPROVALS {
        ev(&a, &budget, &requested(&format!("ap-{n}"), "c-1", "normal")).await;
    }
    ev(&a, &budget, &requested("ap-new", "c-1", "normal")).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(tray(&a).len(), queues::APPROVALS);
    assert_eq!(a.stats.snapshot().approvals_refused_full, 1);
    ev(&a, &budget, &resolved("ap-1", "expired", "null")).await;
    ev(&a, &budget, &requested("ap-new", "c-1", "normal")).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    let t = tray(&a);
    assert_eq!(t.len(), queues::APPROVALS);
    assert!(
        !t.iter().any(|(i, _)| i == "ap-1"),
        "the closed one made room"
    );
    assert_eq!(t.last(), Some(&("ap-new".to_owned(), false)));
    a.stop().await;
}

/// Review (PR 1 plan): an approval that comes while a conversation opens goes to the tray, not
/// the open's buffer: it is kept and the open is not redone.
#[tokio::test(start_paused = true)]
async fn an_approval_during_an_open_stays_without_a_reopen() {
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    hub.seed_conversation("c-1", "Serie");
    let budget = ByteBudget::new(1 << 20);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    routes.set_delayed(
        "GET",
        "/conversations/c-1?messages=50",
        200,
        r#"{"id":"c-1","title":"Serie","state":"idle","running":null,"as_of":999999}"#,
        Duration::from_secs(1),
    );
    let (tx, _rx) = oneshot::channel();
    a.cmd_tx
        .send(Command::Open("c-1".into(), tx))
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    ev(&a, &budget, &requested("ap-1", "c-1", "high")).await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(tray(&a), ids(&[("ap-1", false)]));
    let opens = routes
        .seen()
        .iter()
        .filter(|r| r.method == "GET" && r.path == "/conversations/c-1?messages=50")
        .count();
    assert_eq!(opens, 1, "no reopen");
    a.stop().await;
}

/// Answers: only an id pending in the tray is sent; each gateway reply has its outcome; a 403
/// (high risk) never makes the account read-only.
#[tokio::test(start_paused = true)]
async fn answers_map_every_reply() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set(
        "GET",
        "/approvals",
        200,
        listed(&["ap-1", "ap-2", "ap-3", "ap-4", "ap-5"]),
    );
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let posts = || routes.seen().iter().filter(|r| r.method == "POST").count();

    assert_eq!(answer(&a, "ap-9", true).await, ApprovalOutcome::Gone);
    assert_eq!(answer(&a, "../auth/me", true).await, ApprovalOutcome::Gone);
    assert_eq!(posts(), 0, "nothing sent for an id not in the tray");

    routes.set(
        "POST",
        "/approvals/ap-1",
        200,
        r#"{"id":"ap-1","decision":"approved"}"#,
    );
    assert_eq!(answer(&a, "ap-1", true).await, ApprovalOutcome::Done);
    assert_eq!(
        a.approvals.borrow().items[0]
            .resolved
            .as_ref()
            .map(|r| r.decision),
        Some(ApprovalDecision::Approved)
    );
    assert_eq!(
        answer(&a, "ap-1", true).await,
        ApprovalOutcome::Gone,
        "closed: not sent again"
    );

    routes.set(
        "POST",
        "/approvals/ap-2",
        403,
        r#"{"detail":"missing_scope"}"#,
    );
    assert_eq!(answer(&a, "ap-2", true).await, ApprovalOutcome::Forbidden);
    assert!(
        !a.conv.borrow().read_only,
        "an approval's 403 is not the account's"
    );

    routes.set(
        "POST",
        "/approvals/ap-3",
        503,
        r#"{"detail":{"code":"orchestrator_unavailable"}}"#,
    );
    assert_eq!(answer(&a, "ap-3", false).await, ApprovalOutcome::Retry);

    routes.set(
        "POST",
        "/approvals/ap-4",
        409,
        r#"{"detail":{"code":"already_resolved"}}"#,
    );
    assert_eq!(
        answer(&a, "ap-4", false).await,
        ApprovalOutcome::AlreadyResolved
    );

    routes.set(
        "POST",
        "/approvals/ap-5",
        404,
        r#"{"detail":{"code":"approval_not_found"}}"#,
    );
    assert_eq!(answer(&a, "ap-5", false).await, ApprovalOutcome::Gone);
    assert_eq!(
        tray(&a),
        ids(&[
            ("ap-1", true),
            ("ap-2", false),
            ("ap-3", false),
            ("ap-4", true)
        ])
    );
    let bodies: Vec<String> = routes
        .seen()
        .iter()
        .filter(|r| r.method == "POST")
        .map(|r| String::from_utf8_lossy(&r.body).into_owned())
        .collect();
    assert_eq!(bodies[0], r#"{"decision":"approve"}"#);
    assert_eq!(bodies[2], r#"{"decision":"deny"}"#);

    a.in_tx.send(Inbound::Down).await.unwrap();
    tokio::time::sleep(Duration::from_millis(10)).await;
    assert_eq!(answer(&a, "ap-2", true).await, ApprovalOutcome::NotReady);
    a.stop().await;
}

/// A sign-out empties the tray and forgets who may approve high-risk ones.
#[tokio::test(start_paused = true)]
async fn a_sign_out_empties_the_tray() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/approvals", 200, listed(&["ap-1"]));
    routes.set("GET", "/auth/me", 200, READ_ONLY_ME);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(tray(&a).len(), 1);
    assert_eq!(a.approvals.borrow().can_approve_high, Some(false));
    a.in_tx.send(Inbound::SignedOut).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(*a.approvals.borrow(), ApprovalsView::default());
    a.stop().await;
}

/// Security review F1/F3: an `exec` command never hides a character (bidi, zero-width, control)
/// and is marked `cut` when escaped or cut; line breaks stay as they are; the title is cleaned.
#[tokio::test(start_paused = true)]
async fn hidden_characters_are_shown_escaped_and_marked() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    let budget = ByteBudget::new(1 << 20);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let json = r#"{"type":"approval_requested","id":"ap-1","conversation":"c-1","kind":"exec","title":"Ejecutar\u202e","summary":"rm -rf ~ #\u202eflesym\nls\u200b","risk":"high"}"#;
    ev(&a, &budget, json).await;
    let plain = r#"{"type":"approval_requested","id":"ap-2","conversation":"c-1","kind":"exec","title":"Ejecutar","summary":"ls -la\ncd /tmp","risk":"high"}"#;
    ev(&a, &budget, plain).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    let v = a.approvals.borrow();
    assert_eq!(v.items[0].summary, "rm -rf ~ #<U+202E>flesym\nls<U+200B>");
    assert_eq!(v.items[0].title, "Ejecutar");
    assert!(v.items[0].cut, "escaped: never approved from the tray");
    assert_eq!(v.items[1].summary, "ls -la\ncd /tmp");
    assert!(!v.items[1].cut);
    drop(v);
    a.stop().await;
}

/// Code review M1: a failed read on a fresh link is tried once more, so a restarted gateway's
/// forgotten ids do not stay pending until some later resync.
#[tokio::test(start_paused = true)]
async fn a_failed_read_is_tried_once_more() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/approvals", 200, listed(&["ap-old"]));
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(tray(&a), ids(&[("ap-old", false)]));
    // The gateway restarts: the fresh link's read fails, then works.
    routes.set("GET", "/approvals", 503, r#"{"detail":"starting"}"#);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(tray(&a), ids(&[("ap-old", false)]), "kept while unknown");
    routes.set("GET", "/approvals", 200, listed(&["ap-new"]));
    tokio::time::sleep(FETCH_RETRY_AFTER).await;
    assert_eq!(tray(&a), ids(&[("ap-new", false)]));
    assert_eq!(approval_reads(&routes), 3);
    // A proxy's 404 page is a failure, not an old gateway.
    routes.set("GET", "/approvals", 404, "<html>not found</html>");
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(FETCH_RETRY_AFTER + Duration::from_secs(1)).await;
    assert_eq!(
        approval_reads(&routes),
        5,
        "tried again: not marked unsupported"
    );
    a.stop().await;
}

const ADMIN_ME: &str = r#"{"user":{"id":"u","username":"s","display_name":"S","role":"owner"},"scopes":["conversations:read","conversations:write","home:admin"]}"#;

/// An administrator may approve high-risk ones (interface only); another account's fresh link
/// empties the tray.
#[tokio::test(start_paused = true)]
async fn an_admin_may_approve_high_and_another_account_starts_empty() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    routes.set("GET", "/approvals", 200, listed(&["ap-1"]));
    routes.set("GET", "/auth/me", 200, ADMIN_ME);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(a.approvals.borrow().can_approve_high, Some(true));
    assert_eq!(tray(&a).len(), 1);
    // Another account (its read fails, so nothing of the first one may show).
    routes.set("GET", "/approvals", 500, "{}");
    a.in_tx
        .send(Inbound::Up {
            api: Api {
                addr: GatewayAddr::parse(GW).unwrap(),
                token: "otro".to_owned().into(),
                client_id: "dev-mac".into(),
            },
            resumed: false,
        })
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(tray(&a).is_empty(), "nothing of the other account");
    a.stop().await;
}

/// Each refused one is counted once, even when it is replayed on top of a read.
#[tokio::test(start_paused = true)]
async fn a_refused_one_is_counted_once() {
    let routes = HttpRoutes::fogar();
    EventsHub::new().install(&routes);
    let budget = ByteBudget::new(1 << 20);
    let full: Vec<String> = (0..queues::APPROVALS).map(|n| format!("ap-{n}")).collect();
    let full: Vec<&str> = full.iter().map(String::as_str).collect();
    routes.set_delayed(
        "GET",
        "/approvals",
        200,
        listed(&full),
        Duration::from_secs(2),
    );
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(tray(&a).len(), queues::APPROVALS);
    a.in_tx.send(Inbound::Resync).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    ev(&a, &budget, &requested("ap-extra", "c-1", "normal")).await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(a.stats.snapshot().approvals_refused_full, 1);
    a.stop().await;
}

// ---- Turn steps (IPC v13, gateway §5 `turn_step`) ------------------------------------------

fn step_ev(turn: &str, n: usize, state: &str, output: &str) -> String {
    serde_json::json!({"type":"turn_step","turn_id":turn,"conversation":"c-1","step":n,
        "name":"exec","state":state,"ms":null,"detail":"ls secreto-d","input":"ls -la secreto-i",
        "output":output})
    .to_string()
}

/// Steps arriving while the conversation opens, then live: at most `TURN_STEPS` per turn, texts
/// cut to `STEP_IO_MAX_BYTES` (D2), the view with headers only, the texts served by `step_io`
/// (also for a reply from history), and no text in any `Debug` (nothing can reach a log).
#[tokio::test(start_paused = true)]
async fn turn_steps_are_capped_cut_and_never_in_debug() {
    use fogar_ports::ipc::{STEP_IO_MAX_BYTES, StepState};
    let routes = HttpRoutes::fogar();
    let hub = EventsHub::new();
    hub.install(&routes);
    hub.seed_conversation("c-1", "Serie");
    routes.set(
        "GET",
        "/conversations/c-1/messages?limit=50",
        200,
        r#"{"conversation_id":"c-1","has_more":false,"messages":[
            {"id":"h-1","role":"user","text":"lista","steps":null},
            {"id":"h-2","role":"assistant","text":"Hecho.","steps":[{"name":"exec","state":"done","detail":"ls","input":"ls secreto-h","output":"a b","at":0}]}]}"#,
    );
    routes.set_delayed(
        "GET",
        "/conversations/c-1?messages=50",
        200,
        r#"{"id":"c-1","agent":"main","created_at":"x","turn":null,"pending":[],"as_of":0}"#,
        Duration::from_secs(1),
    );
    let budget = ByteBudget::new(4 << 20);
    let a = alone(&routes);
    a.in_tx.send(fresh_up()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let (tx, _rx) = oneshot::channel();
    a.cmd_tx
        .send(Command::Open("c-1".into(), tx))
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    // While it opens: a turn and a step with a long output (buffered already cut).
    let long = format!("secreto-o{}", "x".repeat(7990));
    ev(
        &a,
        &budget,
        r#"{"type":"turn_start","turn_id":"t-9","conversation":"c-1","origin":"user"}"#,
    )
    .await;
    ev(&a, &budget, &step_ev("t-9", 1, "running", &long)).await;
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(a.chat.borrow().open.as_ref().is_some_and(|o| o.is_live()));
    // Live: more than the cap.
    for n in 1..=queues::TURN_STEPS + 5 {
        ev(&a, &budget, &step_ev("t-9", n, "done", &long)).await;
    }
    tokio::time::sleep(Duration::from_millis(100)).await;
    {
        let chat = a.chat.borrow();
        let o = chat.open.as_ref().unwrap();
        let Some(Entry::Turn(t)) = o
            .entries
            .iter()
            .find(|e| matches!(e, Entry::Turn(t) if t.turn_id == "t-9"))
        else {
            panic!("no live turn");
        };
        assert_eq!(t.steps.len(), queues::TURN_STEPS);
        assert!(t.steps.iter().all(|s| s.state == StepState::Done));
        let kept: usize = o
            .entries
            .iter()
            .filter_map(|e| match e {
                Entry::Turn(t) => Some(t.steps.iter().map(|s| s.text_bytes()).sum::<usize>()),
                Entry::Msg(_) => None,
            })
            .sum();
        assert!(kept <= queues::STEPS_TEXT_BYTES, "{kept}");
    }
    let view = a.conv.borrow().clone();
    let steps: Vec<_> = view
        .entries
        .iter()
        .filter_map(|e| match e {
            ViewEntry::Turn(t) => Some(t.steps.len()),
            _ => None,
        })
        .collect();
    // The live turn's newest headers within `STEPS_VIEW_BYTES` (124 B each: 198 of 200).
    assert_eq!(steps, [1, 198], "history's and the live turn's");
    // The newest step keeps its texts, cut; the oldest were shed by the budget.
    let chat = a.chat.borrow().clone();
    let io = chat.step_io("t-9", 200).unwrap();
    assert_eq!(io.output.as_ref().map(String::len), Some(STEP_IO_MAX_BYTES));
    assert!(io.cut && io.input.as_deref() == Some("ls -la secreto-i"));
    assert!(chat.step_io("t-9", 1).is_some(), "within the budget");
    assert_eq!(chat.step_io("t-9", 999), None);
    assert_eq!(chat.step_io("", 1), None);
    let hist = chat.step_io("h-2", 1).unwrap();
    assert_eq!(hist.input.as_deref(), Some("ls secreto-h"));
    for dbg in [
        format!("{chat:?}"),
        format!("{view:?}"),
        format!("{io:?} {hist:?}"),
        format!("{:?}", decode_event(&step_ev("t-9", 1, "done", &long))),
    ] {
        assert!(!dbg.contains("secreto"), "{dbg}");
    }
    a.stop().await;
}

// ---- conversation groups (IPC v15, gateway 5.18/5.19 §14) ---------------------------------

impl Rig {
    async fn group(&self, req: crate::groups::Request) -> Option<crate::groups::Answer> {
        self.cmd(|tx| Command::Groups(req, tx)).await
    }
    fn catalogue(&self) -> Option<Vec<String>> {
        self.health.groups.borrow().clone().map(|g| g.0)
    }
    fn listed(&self, id: &str) -> bool {
        let mut l = ConversationList::default();
        self.health.chat().render_list(&mut l);
        l.conversations.iter().any(|c| c.id == id)
    }
    fn group_in_list(&self, id: &str) -> Option<String> {
        let mut l = ConversationList::default();
        self.health.chat().render_list(&mut l);
        l.conversations
            .into_iter()
            .find(|c| c.id == id)
            .and_then(|c| c.group)
    }
}

/// The catalogue and each conversation's group arrive with the fresh link; a move, a create
/// and the gateway's event are read back; a name with `/`, `%`, spaces and accents goes
/// through the path intact.
#[tokio::test(start_paused = true)]
async fn groups_are_read_moved_and_followed() {
    use crate::groups::Request as G;
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.seed_history("c-1", "user", "hola");
        hub.set_groups(&["Casa"]);
    });
    r.ready().await;
    assert_eq!(r.catalogue(), Some(vec!["Casa".to_owned()]));
    let odd = "Trabajo/2026 %?é 🔥";
    assert_eq!(r.group(G::Create(odd.into())).await, Some(Ok(())));
    eventually("created", || r.catalogue().is_some_and(|g| g.len() == 2)).await;
    let mv = G::Move {
        id: "c-1".into(),
        group: Some(odd.into()),
    };
    assert_eq!(r.group(mv).await, Some(Ok(())));
    assert_eq!(r.hub.group_of("c-1").as_deref(), Some(odd));
    eventually("moved", || r.group_in_list("c-1").as_deref() == Some(odd)).await;
    // Renamed in OpenClaw's own UI: only the event says so.
    r.hub.set_admin(true);
    r.hub.set_groups(&["Casa", "Otro"]);
    r.hub
        .publish_raw(&serde_json::json!({"type": "conversation_groups"}));
    eventually("event", || {
        r.catalogue() == Some(vec!["Casa".to_owned(), "Otro".to_owned()])
    })
    .await;
    let out = G::Move {
        id: "c-1".into(),
        group: None,
    };
    assert_eq!(r.group(out).await, Some(Ok(())));
    eventually("ungrouped", || r.group_in_list("c-1").is_none()).await;
    r.stop().await;
}

/// Archived or brought back anywhere: only the event says so, and the list is read again.
#[tokio::test(start_paused = true)]
async fn an_archived_conversation_leaves_the_list() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.seed_conversation("c-2", "Nueva");
    });
    r.ready().await;
    eventually("listed", || r.listed("c-1")).await;
    for (archived, ev) in [
        (true, "conversation_archived"),
        (false, "conversation_unarchived"),
    ] {
        r.hub.set_archived("c-1", archived);
        r.hub
            .publish_raw(&serde_json::json!({"type": ev, "conversation": "c-1"}));
        eventually(ev, || r.listed("c-1") != archived).await;
        assert!(r.listed("c-2"));
    }
    r.stop().await;
}

/// Deleted anywhere: it leaves the list and, open here, the screen. Meanwhile it takes no message.
#[tokio::test(start_paused = true)]
async fn a_deleted_conversation_leaves_the_list_and_the_screen() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.seed_conversation("c-2", "Nueva");
        hub.set_deleting("c-1", true);
    });
    r.ready().await;
    eventually("listed", || r.listed("c-1") && r.listed("c-2")).await;
    let deleting = |r: &Rig, id: &str| {
        let mut l = ConversationList::default();
        r.health.chat().render_list(&mut l);
        l.conversations.iter().any(|c| c.id == id && c.deleting)
    };
    assert!(deleting(&r, "c-1") && !deleting(&r, "c-2"));
    r.open("c-2").await;
    r.open("c-1").await;
    assert_eq!(r.send("tarde").await, Some(Ok(())));
    eventually("refused", || {
        r.health.conversation().entries.iter().any(|e| {
            matches!(e, ViewEntry::Message(m) if m.error_code.as_deref() == Some("conversation_deleting"))
        })
    })
    .await;
    // Another one: the open chat stays.
    r.hub.delete_conversation("c-2");
    eventually("left the list", || !r.listed("c-2")).await;
    assert_eq!(r.health.conversation().id.as_deref(), Some("c-1"));
    r.hub.delete_conversation("c-1");
    eventually("closed", || r.health.conversation().id.is_none()).await;
    eventually("empty", || !r.listed("c-1")).await;
    r.stop().await;
}

/// Renaming and deleting ask `manage`: a member's 403 is that request's answer, and the chat
/// stays writable. Errors read as their own failures.
#[tokio::test(start_paused = true)]
async fn a_refused_rename_leaves_the_chat_writable() {
    use crate::groups::Request as G;
    use fogar_ports::ipc::GroupFailure as F;
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.seed_conversation("c-2", "Nueva");
        hub.set_groups(&["Casa", "Otro"]);
    });
    r.ready().await;
    let rename = |to: &str| G::Rename {
        name: "Casa".into(),
        to: to.into(),
    };
    assert_eq!(r.group(rename("Hogar")).await, Some(Err(F::Forbidden)));
    assert_eq!(
        r.group(G::Delete("Casa".into())).await,
        Some(Err(F::Forbidden))
    );
    assert!(!r.health.conversation().read_only);
    r.open("c-1").await;
    assert_eq!(r.send("sigo escribiendo").await, Some(Ok(())));
    r.hub.set_admin(true);
    assert_eq!(r.group(rename("Otro")).await, Some(Err(F::Exists)));
    assert_eq!(
        r.group(G::Delete("Nada".into())).await,
        Some(Err(F::NotFound))
    );
    // A conversation with no message yet has no OpenClaw session.
    let mv = G::Move {
        id: "c-2".into(),
        group: Some("Casa".into()),
    };
    assert_eq!(r.group(mv).await, Some(Err(F::Unavailable)));
    assert_eq!(r.group(rename("Hogar")).await, Some(Ok(())));
    eventually("renamed", || {
        r.catalogue() == Some(vec!["Hogar".to_owned(), "Otro".to_owned()])
    })
    .await;
    assert_eq!(r.group(G::Delete("Hogar".into())).await, Some(Ok(())));
    eventually("deleted", || r.catalogue() == Some(vec!["Otro".to_owned()])).await;
    r.stop().await;
}

/// A gateway before 5.18 has no groups (404): hidden. One that stops answering keeps the
/// catalogue it had. Without the 5.19 event, a reconnect reads both lists again.
#[tokio::test(start_paused = true)]
async fn old_gateways_hide_groups_and_reconnects_read_them_again() {
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.set_config(|c| c.groups = false);
    });
    r.ready().await;
    assert_eq!(r.catalogue(), None);
    r.hub.set_config(|c| {
        c.groups = true;
        c.group_events = false;
    });
    r.hub.set_groups(&["Casa"]);
    r.hub.drop_streams();
    eventually("read on reconnect", || {
        r.catalogue() == Some(vec!["Casa".to_owned()])
    })
    .await;
    let list_reads = |r: &Rig| {
        r.calls("GET", "/conversations")
            .iter()
            .filter(|c| c.path == "/conversations")
            .count()
    };
    let lists = list_reads(&r);
    r.routes.set(
        "GET",
        "/conversations/groups",
        503,
        r#"{"detail":"orchestrator_unavailable"}"#,
    );
    r.hub.set_groups(&[]);
    r.hub.drop_streams();
    eventually("list read on resume", || list_reads(&r) > lists).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(r.catalogue(), Some(vec!["Casa".to_owned()]), "kept");
    // No event on a quiet home: one more read after the failed one.
    r.routes.set(
        "GET",
        "/conversations/groups",
        200,
        r#"{"groups":["Otro"]}"#,
    );
    tokio::time::sleep(Duration::from_secs(6)).await;
    eventually("retried", || r.catalogue() == Some(vec!["Otro".to_owned()])).await;
    // A gateway that stops serving them (404): hidden, not kept.
    r.routes.set(
        "GET",
        "/conversations/groups",
        404,
        r#"{"detail":"Not Found"}"#,
    );
    r.hub
        .publish_raw(&serde_json::json!({"type": "conversation_groups"}));
    eventually("hidden on 404", || r.catalogue().is_none()).await;
    r.stop().await;
}

/// With no `conversation_groups` event, a write still shows: the agent reads both lists after
/// it. Signing out clears the catalogue (another account's must never show).
#[tokio::test(start_paused = true)]
async fn writes_show_without_the_event_and_sign_out_clears() {
    use crate::groups::Request as G;
    let mut r = rig_with(|hub, _| {
        hub.seed_conversation("c-1", "Serie");
        hub.seed_history("c-1", "user", "hola");
        hub.set_groups(&["Casa"]);
        hub.set_config(|c| c.group_events = false);
    });
    r.ready().await;
    assert_eq!(r.group(G::Create("Nuevo".into())).await, Some(Ok(())));
    eventually("created", || {
        r.catalogue() == Some(vec!["Casa".to_owned(), "Nuevo".to_owned()])
    })
    .await;
    let mv = G::Move {
        id: "c-1".into(),
        group: Some("Casa".into()),
    };
    assert_eq!(r.group(mv).await, Some(Ok(())));
    eventually("moved", || {
        r.group_in_list("c-1").as_deref() == Some("Casa")
    })
    .await;
    r.hub.revoke();
    r.hub.drop_streams();
    eventually("cleared", || r.catalogue().is_none()).await;
    r.stop().await;
}

/// v17: a GitHub link's state is the gateway's `/links/preview`; no preview (204) or a 503 is no
/// state, never a REST failure, and the next read still goes out.
#[tokio::test(start_paused = true)]
async fn a_github_link_state_comes_from_the_gateway() {
    use fogar_ports::{gateway_http::GithubRef, ipc::GithubState};
    let url = |n: u32| format!("https://github.com/fogarhome/fogar-agent/pull/{n}");
    let mut r = rig_with(|hub, _| {
        hub.set_link_state(&url(116), "merged");
        hub.set_link_state(&url(117), "draft");
        hub.set_link_state(&url(118), "unavailable");
    });
    r.ready().await;
    let ask = |n| {
        let link = GithubRef::new("fogarhome", "fogar-agent", true, n).unwrap();
        r.cmd(move |tx| Command::GithubState(link, tx))
    };
    let failures = r.health.snapshot().stats.rest_failures;
    assert_eq!(ask(116).await, Some(Some(GithubState::Merged)));
    assert_eq!(ask(119).await, Some(None)); // 204
    assert_eq!(ask(118).await, Some(None)); // 503
    assert_eq!(ask(117).await, Some(Some(GithubState::Draft)));
    assert_eq!(r.health.snapshot().stats.rest_failures, failures);
    r.stop().await;
}

/// Permissions as the gateway says them: none from an older one, odd or endless ones left out.
#[test]
fn permissions_are_read_leniently_and_bounded() {
    let read = |permissions: serde_json::Value| {
        let mut me: serde_json::Value = serde_json::from_str(OWNER_ME).unwrap();
        me["permissions"] = permissions;
        account_info(&serde_json::from_value(me).unwrap()).permissions
    };
    let me: Me = serde_json::from_str(OWNER_ME).unwrap();
    assert!(account_info(&me).permissions.is_empty());
    assert!(read(serde_json::Value::Null).is_empty());
    let odd = serde_json::json!(["people", 7, null, "", "x".repeat(65), "chat"]);
    assert_eq!(read(odd), ["people", "chat"]);
    let many: Vec<String> = (0..500).map(|i| format!("p{i}")).collect();
    assert_eq!(read(serde_json::json!(many)).len(), PERMISSIONS_MAX);
}
