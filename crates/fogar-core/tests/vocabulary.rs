//! Vocabulary learning, the agent's half (paused time, fakes + the `/events` hub + in-memory IPC +
//! the mock `/speech/dictation`; gateway G1/G2): the `dictation_id` of a take goes back with the
//! message made from its text (C1-C3), what the gateway learned reaches the app through the view
//! (C4's core half), the person's vocabulary is listed, added and deleted through the engine
//! (C5's core half), and none of it prints (C6).
#![allow(clippy::disallowed_methods)] // the harness drives tokio's paused clock directly
#![allow(clippy::unwrap_used)]

mod common;
use common::*;
use fogar_core::LinkState;
use fogar_ports::ipc::{
    CaptureGesture, CaptureMode, CaptureThen, ConversationView, IpcRequest, IpcResponse, Password,
    UserText, VocabularyEntry, VocabularyFailure, VocabularyKind,
};
use fogar_testkit::{FakeGatewayLink, FakeIpcClient, Learn, MockConfig, Scope, tone_chunks};
use std::time::Duration;

/// What the dictation mock stamps on its finals; a sentinel: nothing may print it.
const ID: &str = "d-SENTINEL-ID-7";
const TEXT: &str = "pon la serie";

fn with_id() -> MockConfig {
    MockConfig {
        dictation_id: Some(ID.into()),
        ..MockConfig::default()
    }
}

/// A rig with the app's IPC, the conversation `c1` seeded.
fn rig_with(mock: MockConfig) -> RigBuilder<FakeGatewayLink> {
    let mut b = RigBuilder::fake(mock);
    b.with_ipc = true;
    b.hub.seed_conversation("c1", "Casa");
    b
}

async fn tx(c: &mut FakeIpcClient, r: &IpcRequest) {
    c.send_half(r, true).await;
    c.send_half(r, false).await;
}

/// Sends `req` on a subscribed connection; its answer, skipping the pushed views.
async fn ask(c: &mut FakeIpcClient, req: IpcRequest) -> IpcResponse {
    within(Duration::from_secs(60), async {
        tx(c, &req).await;
        loop {
            match c.next().await {
                Some(IpcResponse::Conversation(_) | IpcResponse::CaptureLevel(_)) => {}
                Some(r) => return r,
                None => panic!("connection closed"),
            }
        }
    })
    .await
}

async fn until(
    sub: &mut FakeIpcClient,
    pred: impl Fn(&ConversationView) -> bool,
) -> ConversationView {
    within(Duration::from_secs(600), async {
        loop {
            match sub.next().await {
                Some(IpcResponse::Conversation(v)) if pred(&v) => return v,
                Some(IpcResponse::Conversation(_)) => {}
                other => panic!("{other:?}"),
            }
        }
    })
    .await
}

/// A connection subscribed to the conversation, with `c1` open.
async fn app_with_c1(rig: &Rig) -> FakeIpcClient {
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::SubscribeConversation).await,
        Some(IpcResponse::ConversationSubscribed)
    );
    assert!(matches!(c.next().await, Some(IpcResponse::Conversation(_))));
    assert_eq!(
        ask(&mut c, IpcRequest::OpenConversation { id: "c1".into() }).await,
        IpcResponse::ConversationOpened
    );
    until(&mut c, |v| v.id.as_deref() == Some("c1")).await;
    c
}

/// A take of one second ended with `then`; returns once the take is over (idle again).
async fn take(rig: &Rig, c: &mut FakeIpcClient, then: CaptureThen) {
    take_moving(rig, c, then, None).await;
}

/// The same, asking for another conversation (`moving`) before it ends.
async fn take_moving(
    rig: &Rig,
    c: &mut FakeIpcClient,
    then: CaptureThen,
    moving: Option<IpcRequest>,
) {
    tx(
        c,
        &IpcRequest::CaptureStart {
            gesture: CaptureGesture::Toggle,
            mode: CaptureMode::Hold,
            then,
        },
    )
    .await;
    loop {
        match c.next().await {
            Some(IpcResponse::Conversation(_)) => {}
            Some(IpcResponse::CaptureStarted) => break,
            other => panic!("{other:?}"),
        }
    }
    for _ in 0..50 {
        rig.mic.push_all(tone_chunks(1, 0.3));
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    if let Some(req) = moving {
        assert_eq!(ask(c, req).await, IpcResponse::ConversationOpened);
    }
    assert_eq!(
        ask(c, IpcRequest::CaptureEnd { then }).await,
        IpcResponse::CaptureEnded
    );
    // The take is over when the activity is idle again (and a reviewed one has its draft).
    eventually(Duration::from_secs(60), || {
        let v = rig.health.conversation();
        v.activity == fogar_ports::ipc::UserActivity::Idle
            && (then != CaptureThen::Review || v.draft.is_some())
    })
    .await;
}

fn send(text: &str) -> IpcRequest {
    IpcRequest::SendText {
        text: UserText(text.into()),
        interrupt: false,
    }
}

/// The `dictation_id` of each message posted to `POST …/messages`, once `n` of them arrived.
async fn posted_ids(rig: &Rig, n: usize) -> Vec<Option<String>> {
    eventually(Duration::from_secs(30), || {
        rig.hub.posted_dictation_ids().len() >= n
    })
    .await;
    rig.hub.posted_dictation_ids()
}

fn some(id: &str) -> Option<String> {
    Some(id.to_owned())
}

// ---- C1, C2: the id goes back with the message of its take -----------------------------------

/// C1: a take ended with Review: the person edits the text and sends it; that message (and only
/// that one) carries the id.
#[tokio::test(start_paused = true)]
async fn a_reviewed_take_sends_its_dictation_id_once() {
    let mut rig = rig_with(with_id()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    take(&rig, &mut app, CaptureThen::Review).await;
    assert_eq!(rig.health.conversation().draft.as_deref(), Some(TEXT));

    assert_eq!(
        ask(&mut app, send("pon la serie de la noche")).await,
        IpcResponse::TextAccepted
    );
    assert_eq!(posted_ids(&rig, 1).await, [some(ID)]);
    // The next message is another thing: no id.
    assert_eq!(
        ask(&mut app, send("gracias")).await,
        IpcResponse::TextAccepted
    );
    assert_eq!(posted_ids(&rig, 2).await, [some(ID), None]);
    // The body is exactly what the gateway's model takes.
    let bodies: Vec<serde_json::Value> = rest(&rig.routes)
        .iter()
        .filter(|r| r.method == "POST" && r.path == "/conversations/c1/messages")
        .map(|r| serde_json::from_slice(&r.body).unwrap())
        .collect();
    assert_eq!(
        bodies,
        [
            serde_json::json!({"text": "pon la serie de la noche", "dictation_id": ID}),
            serde_json::json!({"text": "gracias"}),
        ]
    );
    assert_eq!(rig.health.snapshot().stats.dictation_ids_sent, 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// D-A9: a take sent as it was (`Send`) carries the id too (the gateway confirms the rules that
/// were applied and kept).
#[tokio::test(start_paused = true)]
async fn a_take_sent_as_it_was_carries_its_dictation_id() {
    let mut rig = rig_with(with_id()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    take(&rig, &mut app, CaptureThen::Send).await;
    assert_eq!(posted_ids(&rig, 1).await, [some(ID)]);
    // And only that one.
    assert_eq!(ask(&mut app, send("otra")).await, IpcResponse::TextAccepted);
    assert_eq!(posted_ids(&rig, 2).await, [some(ID), None]);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Where the messages went: the path and text of each `POST` that says something.
fn posts(rig: &Rig) -> Vec<(String, String)> {
    rest(&rig.routes)
        .iter()
        .filter(|r| r.method == "POST" && r.path.starts_with("/conversations"))
        .map(|r| {
            let v: serde_json::Value = serde_json::from_slice(&r.body).unwrap();
            let text = v.get("text").or_else(|| v.get("message")).unwrap();
            (r.path.clone(), text.as_str().unwrap().to_owned())
        })
        .collect()
}

fn open(id: &str) -> IpcRequest {
    IpcRequest::OpenConversation { id: id.into() }
}

/// What is dictated in a conversation is sent to it, even with another open (or «Nueva») by the
/// time its words come; the next message there is another thing.
#[tokio::test(start_paused = true)]
async fn a_take_is_sent_to_the_conversation_it_was_dictated_in() {
    for moving in [open("c2"), IpcRequest::NewConversation { agent: None }] {
        let b = rig_with(with_id());
        b.hub.seed_conversation("c2", "Otra");
        let mut rig = b.start();
        wait_ready(&mut rig.health).await;
        let mut app = app_with_c1(&rig).await;
        take_moving(&rig, &mut app, CaptureThen::Send, Some(moving)).await;
        assert_eq!(posted_ids(&rig, 1).await, [some(ID)]);
        let c1 = "/conversations/c1/messages".to_owned();
        assert_eq!(posts(&rig), [(c1, TEXT.to_owned())]);
        assert_ne!(rig.health.conversation().id.as_deref(), Some("c1"));
        assert_eq!(rig.health.conversation().draft, None);
        assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
    }
}

/// The same, and that message fails: shown nowhere, its words come back as the draft.
#[tokio::test(start_paused = true)]
async fn a_take_that_fails_out_of_sight_comes_back_as_the_draft() {
    let b = rig_with(with_id());
    b.hub.seed_conversation("c2", "Otra");
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    rig.routes
        .set("POST", "/conversations/c1/messages", 404, "{}");
    take_moving(&rig, &mut app, CaptureThen::Send, Some(open("c2"))).await;
    until(&mut app, |v| v.draft.as_deref() == Some(TEXT)).await;
    assert_eq!(rig.health.conversation().id.as_deref(), Some("c2"));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Dictated for a new conversation and another opened meanwhile: neither sent there nor lost, it
/// waits as a draft. And its id does not go with what is written in the other.
#[tokio::test(start_paused = true)]
async fn a_take_for_a_new_conversation_never_goes_to_another() {
    let mut rig = rig_with(with_id()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    let new = IpcRequest::NewConversation { agent: None };
    assert_eq!(ask(&mut app, new).await, IpcResponse::ConversationOpened);
    take_moving(&rig, &mut app, CaptureThen::Send, Some(open("c1"))).await;
    assert_eq!(rig.health.conversation().draft.as_deref(), Some(TEXT));
    assert_eq!(posts(&rig), []);
    assert_eq!(ask(&mut app, send("hola")).await, IpcResponse::TextAccepted);
    assert_eq!(posted_ids(&rig, 1).await, [None]);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// The first message creates the conversation while the next one is dictated: it goes on in it.
#[tokio::test(start_paused = true)]
async fn a_take_goes_on_in_the_conversation_just_created() {
    let mut rig = rig_with(with_id()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    let new = IpcRequest::NewConversation { agent: None };
    assert_eq!(ask(&mut app, new).await, IpcResponse::ConversationOpened);
    rig.routes.set_delayed(
        "POST",
        "/conversations",
        201,
        r#"{"id":"c-new","agent":"main","created_at":"x","title":null}"#,
        Duration::from_millis(500),
    );
    assert_eq!(ask(&mut app, send("hola")).await, IpcResponse::TextAccepted);
    take(&rig, &mut app, CaptureThen::Send).await;
    eventually(Duration::from_secs(5), || posts(&rig).len() == 2).await;
    assert_eq!(posts(&rig)[1].0, "/conversations/c-new/messages");
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// C2: a gateway that sends no id (before G2, ElevenLabs, a household device): the message goes
/// out exactly as before, without the field.
#[tokio::test(start_paused = true)]
async fn a_gateway_without_ids_gets_the_message_as_before() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    take(&rig, &mut app, CaptureThen::Review).await;
    assert_eq!(ask(&mut app, send("hola")).await, IpcResponse::TextAccepted);
    assert_eq!(posted_ids(&rig, 1).await, [None]);
    let post = rest(&rig.routes)
        .into_iter()
        .find(|r| r.method == "POST" && r.path == "/conversations/c1/messages")
        .unwrap();
    assert_eq!(post.body, br#"{"text":"hola"}"#);
    assert_eq!(rig.health.snapshot().stats.dictation_ids_sent, 0);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// A new conversation starts with `POST /conversations {message}`, which refuses an unknown
/// field: the id is not carried there, and not kept for a later message either.
#[tokio::test(start_paused = true)]
async fn a_new_conversation_never_carries_the_id() {
    let mut rig = RigBuilder::fake(with_id());
    rig.with_ipc = true;
    let mut rig = rig.start();
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::SubscribeConversation).await,
        Some(IpcResponse::ConversationSubscribed)
    );
    assert!(matches!(c.next().await, Some(IpcResponse::Conversation(_))));
    take(&rig, &mut c, CaptureThen::Review).await;
    assert_eq!(ask(&mut c, send("hola")).await, IpcResponse::TextAccepted);
    // The conversation was created and opens; its next message has no id to send.
    let v = until(&mut c, |v| v.id.is_some()).await;
    assert!(v.id.is_some());
    let creates: Vec<_> = rest(&rig.routes)
        .into_iter()
        .filter(|r| r.method == "POST" && r.path == "/conversations")
        .collect();
    assert_eq!(creates.len(), 1);
    assert!(!String::from_utf8_lossy(&creates[0].body).contains("dictation_id"));
    assert_eq!(ask(&mut c, send("otra")).await, IpcResponse::TextAccepted);
    assert_eq!(posted_ids(&rig, 1).await, [None]);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

// ---- C3: the id does not outlive what it belongs to -----------------------------------------

/// A new take: the id of the one before is gone, even when the new one is thrown away.
#[tokio::test(start_paused = true)]
async fn a_new_take_drops_the_old_id() {
    let mut rig = rig_with(with_id()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    take(&rig, &mut app, CaptureThen::Review).await;
    take(&rig, &mut app, CaptureThen::Discard).await;
    assert_eq!(
        ask(&mut app, send("a mano")).await,
        IpcResponse::TextAccepted
    );
    assert_eq!(posted_ids(&rig, 1).await, [None]);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// The draft of a take belongs to the conversation it was dictated in: switching to another
/// conversation (or starting a new one) and sending there carries no id, even coming back.
#[tokio::test(start_paused = true)]
async fn switching_conversation_drops_the_id() {
    for new_one in [false, true] {
        let b = rig_with(with_id());
        b.hub.seed_conversation("c2", "Cocina");
        let mut rig = b.start();
        wait_ready(&mut rig.health).await;
        let mut app = app_with_c1(&rig).await;
        take(&rig, &mut app, CaptureThen::Review).await;
        let away = if new_one {
            IpcRequest::NewConversation { agent: None }
        } else {
            IpcRequest::OpenConversation { id: "c2".into() }
        };
        assert_eq!(ask(&mut app, away).await, IpcResponse::ConversationOpened);
        assert_eq!(
            ask(&mut app, IpcRequest::OpenConversation { id: "c1".into() }).await,
            IpcResponse::ConversationOpened
        );
        until(&mut app, |v| v.id.as_deref() == Some("c1")).await;
        assert_eq!(ask(&mut app, send("hola")).await, IpcResponse::TextAccepted);
        assert_eq!(posted_ids(&rig, 1).await, [None], "new_one={new_one}");
        assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
    }
}

/// A draft left for more than the gateway's 10 minutes pairs nothing: not sent.
#[tokio::test(start_paused = true)]
async fn an_old_id_is_not_sent() {
    let mut rig = rig_with(with_id()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    take(&rig, &mut app, CaptureThen::Review).await;
    tokio::time::sleep(Duration::from_secs(11 * 60)).await;
    wait_ready(&mut rig.health).await;
    assert_eq!(
        ask(&mut app, send("tarde")).await,
        IpcResponse::TextAccepted
    );
    assert_eq!(posted_ids(&rig, 1).await, [None]);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

const LOGIN_OK: &str = r#"{"client_id":"c-9","token":"test-client-key","scopes":["conversations:read","conversations:write"],"user":{"id":"u-2","username":"ana","display_name":"Ana","role":"member"},"home":{"id":"home","name":"green-house"}}"#;

/// Signing out, and another account signing in: the old id is gone (nothing of it was kept).
#[tokio::test(start_paused = true)]
async fn a_sign_out_drops_the_id_for_the_next_account() {
    let b = rig_with(with_id());
    b.routes.set("POST", "/auth/login", 201, LOGIN_OK);
    b.routes.set("POST", "/auth/logout", 204, "");
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    take(&rig, &mut app, CaptureThen::Review).await;

    let mut p = rig.ipc.as_ref().unwrap().client().await;
    assert!(matches!(
        p.request(IpcRequest::Logout).await,
        Some(IpcResponse::LoggedOut { .. })
    ));
    wait_state(&mut rig.health, |v| v.state == LinkState::NotPaired).await;
    let login = IpcRequest::Login(Box::new(fogar_ports::ipc::LoginForm {
        address: "127.0.0.1:8004".into(),
        username: "ana".into(),
        password: Password::parse("hunter2-secreta"),
        new_password: None,
    }));
    assert!(matches!(
        p.request(login).await,
        Some(IpcResponse::LoggedIn(_))
    ));
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    assert_eq!(ask(&mut app, send("hola")).await, IpcResponse::TextAccepted);
    assert_eq!(posted_ids(&rig, 1).await, [None]);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

// ---- C4 (core half): what the gateway learned reaches the app --------------------------------

/// One `vocabulary_learned` with a word and a rule: the view carries both, numbered, with the
/// ids a «Deshacer» needs; it goes after a while; the next one is numbered again.
#[tokio::test(start_paused = true)]
async fn what_the_gateway_learned_reaches_the_app() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    assert!(rig.health.conversation().learned.is_none());

    let ids = rig
        .hub
        .learn(&[Learn::Term("main"), Learn::Rule("mina", "main")]);
    let v = until(&mut app, |v| v.learned.is_some()).await;
    let l = v.learned.unwrap();
    assert_eq!(l.seq, 1);
    assert_eq!(
        l.entries,
        vec![
            VocabularyEntry::Term {
                id: ids[0],
                term: "main".into(),
                learned: true
            },
            VocabularyEntry::Rule {
                id: ids[1],
                from: "mina".into(),
                to: "main".into(),
                learned: true
            },
        ]
    );
    assert_eq!(rig.health.snapshot().stats.vocabulary_learned_events, 1);

    // «Deshacer» of both: the two deletes with their ids (the engine's side of C4).
    for (kind, id) in [
        (VocabularyKind::Term, ids[0]),
        (VocabularyKind::Rule, ids[1]),
    ] {
        let r = ask(&mut app, IpcRequest::DeleteVocabulary { kind, id }).await;
        assert_eq!(r, IpcResponse::VocabularyDeleted);
    }
    assert!(rig.hub.vocabulary_ids(false).is_empty() && rig.hub.vocabulary_ids(true).is_empty());
    let deletes: Vec<String> = rest(&rig.routes)
        .into_iter()
        .filter(|r| r.method == "DELETE")
        .map(|r| r.path)
        .collect();
    assert_eq!(
        deletes,
        [
            format!("/me/vocabulary/{}", ids[0]),
            format!("/me/vocabulary/replacements/{}", ids[1])
        ]
    );

    // Everything in the notice was deleted: it is gone from the view.
    eventually(Duration::from_secs(60), || {
        rig.health.conversation().learned.is_none()
    })
    .await;

    // The next one is numbered again, and leaves the view on its own: an app that connects later
    // never shows an old one.
    rig.hub.learn(&[Learn::Term("fogar")]);
    let v = until(&mut app, |v| v.learned.is_some()).await;
    assert_eq!(v.learned.unwrap().seq, 2);
    let v = until(&mut app, |v| v.learned.is_none()).await;
    assert!(v.learned.is_none());
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// A row the person undid is dropped from the notice, so a later event that joins the notice does
/// not bring it back; a delete the gateway refused leaves it; a notice left empty goes.
#[tokio::test(start_paused = true)]
async fn an_undone_row_does_not_come_back_in_a_merged_notice() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    let a = rig.hub.learn(&[Learn::Term("uno")]);
    let b = rig
        .hub
        .learn(&[Learn::Term("dos"), Learn::Rule("tres", "cuatro")]);
    until(&mut app, |v| v.learned.as_ref().is_some_and(|l| l.seq == 2)).await;
    let held = |rig: &Rig<FakeGatewayLink>| -> Vec<(VocabularyKind, u64)> {
        rig.health
            .conversation()
            .learned
            .map_or_else(Vec::new, |l| {
                l.entries.iter().map(|e| (e.kind(), e.id())).collect()
            })
    };
    let del = |kind, id| IpcRequest::DeleteVocabulary { kind, id };

    // A refused delete changes nothing in the notice.
    rig.hub.set_config(|h| h.vocabulary_write_limit = Some(0));
    assert_eq!(
        ask(&mut app, del(VocabularyKind::Term, a[0])).await,
        IpcResponse::VocabularyRefused(VocabularyFailure::TooManyWrites)
    );
    rig.hub.set_config(|h| h.vocabulary_write_limit = None);
    assert_eq!(held(&rig).len(), 3);

    // «uno» is undone: gone from the notice, and a later event does not restore it.
    assert_eq!(
        ask(&mut app, del(VocabularyKind::Term, a[0])).await,
        IpcResponse::VocabularyDeleted
    );
    let c = rig.hub.learn(&[Learn::Term("cinco")]);
    until(&mut app, |v| v.learned.as_ref().is_some_and(|l| l.seq == 3)).await;
    assert_eq!(
        held(&rig),
        [
            (VocabularyKind::Term, b[0]),
            (VocabularyKind::Rule, b[1]),
            (VocabularyKind::Term, c[0])
        ]
    );
    // A row the notice does not hold (already gone for the gateway too) changes nothing.
    assert_eq!(
        ask(&mut app, del(VocabularyKind::Rule, 999)).await,
        IpcResponse::VocabularyDeleted
    );
    assert_eq!(held(&rig).len(), 3, "nothing else was dropped");

    // Everything undone: the notice goes at once.
    for (kind, id) in held(&rig) {
        assert_eq!(
            ask(&mut app, del(kind, id)).await,
            IpcResponse::VocabularyDeleted
        );
    }
    eventually(Duration::from_secs(60), || {
        rig.health.conversation().learned.is_none()
    })
    .await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// A `vocabulary_learned` while the notice is up adds to it (two events within one push interval
/// lose nothing) and restarts its 30 s.
#[tokio::test(start_paused = true)]
async fn a_second_learned_event_joins_the_notice_and_extends_it() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    let a = rig.hub.learn(&[Learn::Term("uno")]);
    let b = rig
        .hub
        .learn(&[Learn::Term("dos"), Learn::Rule("tres", "cuatro")]);
    let v = until(&mut app, |v| v.learned.as_ref().is_some_and(|l| l.seq == 2)).await;
    let ids: Vec<u64> = v.learned.unwrap().entries.iter().map(|e| e.id()).collect();
    assert_eq!(ids, [a[0], b[0], b[1]]);

    // 20 s later another one: the first notice would be gone at 30 s, this one keeps it up.
    tokio::time::sleep(Duration::from_secs(20)).await;
    let c = rig.hub.learn(&[Learn::Term("cinco")]);
    until(&mut app, |v| v.learned.as_ref().is_some_and(|l| l.seq == 3)).await;
    tokio::time::sleep(Duration::from_secs(20)).await;
    let l = rig.health.conversation().learned.unwrap();
    let ids: Vec<u64> = l.entries.iter().map(|e| e.id()).collect();
    assert_eq!(
        ids,
        [a[0], b[0], b[1], c[0]],
        "still up 40 s after the first"
    );
    until(&mut app, |v| v.learned.is_none()).await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// An event with nothing usable in it (a list of `retired` rules only, included), or a flood of
/// entries, shows nothing / a bounded notice; a sign-out takes what was shown away.
#[tokio::test(start_paused = true)]
async fn odd_learned_events_show_nothing_and_a_sign_out_clears() {
    let b = rig_with(MockConfig::default());
    b.routes.set("POST", "/auth/logout", 204, "");
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    for odd in [
        serde_json::json!({"type": "vocabulary_learned"}),
        serde_json::json!({"type": "vocabulary_learned", "learned": "x", "retired": 7}),
        serde_json::json!({"type": "vocabulary_learned", "learned": [], "retired": ["r12"]}),
        serde_json::json!({"type": "vocabulary_learned", "learned": [{"kind":"term","id":0,"term":"zero"}], "retired": []}),
    ] {
        rig.hub.publish_raw(&odd);
    }
    let many: Vec<String> = (0..50).map(|i| format!("w{i}")).collect();
    let items: Vec<Learn> = many.iter().map(|w| Learn::Term(w)).collect();
    rig.hub.learn(&items);
    let v = until(&mut app, |v| v.learned.is_some()).await;
    let l = v.learned.unwrap();
    assert_eq!(l.seq, 1, "the odd ones were not numbered");
    assert_eq!(l.entries.len(), 20, "a flood is bounded");
    assert_eq!(rig.health.snapshot().stats.vocabulary_learned_events, 1);

    let mut p = rig.ipc.as_ref().unwrap().client().await;
    assert!(matches!(
        p.request(IpcRequest::Logout).await,
        Some(IpcResponse::LoggedOut { .. })
    ));
    until(&mut app, |v| v.learned.is_none()).await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

// ---- C5 (core half): the person's list ---------------------------------------------------------

async fn vocab(c: &mut FakeIpcClient, r: IpcRequest) -> IpcResponse {
    within(Duration::from_secs(60), async {
        c.request(r).await.unwrap()
    })
    .await
}

fn terms(r: IpcResponse) -> Vec<(u64, String, bool)> {
    let IpcResponse::VocabularyList(l) = r else {
        panic!("{r:?}")
    };
    l.entries
        .into_iter()
        .map(|e| match e {
            VocabularyEntry::Term { id, term, learned } => (id, term, learned),
            other => panic!("{other:?}"),
        })
        .collect()
}

/// List, add, delete of words and rules, with the gateway's own answers.
#[tokio::test(start_paused = true)]
async fn the_list_adds_and_deletes_through_the_gateway() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let ids = rig.hub.learn(&[Learn::Term("main")]);
    let mut c = rig.ipc.as_ref().unwrap().client().await;

    let list = |kind| IpcRequest::ListVocabulary { kind };
    assert_eq!(
        terms(vocab(&mut c, list(VocabularyKind::Term)).await),
        [(ids[0], "main".to_owned(), true)]
    );
    // Add a word by hand (trimmed), twice: the second is the same row.
    let add = |t: &str| IpcRequest::AddVocabularyTerm {
        term: UserText(t.into()),
    };
    let IpcResponse::VocabularyAdded(a) = vocab(&mut c, add("  fogar ")).await else {
        panic!()
    };
    let VocabularyEntry::Term { id, term, learned } = *a else {
        panic!()
    };
    assert_eq!((term.as_str(), learned), ("fogar", false));
    let IpcResponse::VocabularyAdded(again) = vocab(&mut c, add("FOGAR")).await else {
        panic!()
    };
    assert_eq!(again.id(), id);
    assert_eq!(
        terms(vocab(&mut c, list(VocabularyKind::Term)).await).len(),
        2
    );
    // Rules: add, the same `from` with another `to` conflicts, list, delete.
    let rule = |f: &str, t: &str| IpcRequest::AddVocabularyRule {
        from: UserText(f.into()),
        to: UserText(t.into()),
    };
    let IpcResponse::VocabularyAdded(r) = vocab(&mut c, rule("mina", "main")).await else {
        panic!()
    };
    assert!(
        matches!(&*r, VocabularyEntry::Rule { from, to, .. } if (from.as_str(), to.as_str()) == ("mina", "main"))
    );
    assert_eq!(
        vocab(&mut c, rule("mina", "otra")).await,
        IpcResponse::VocabularyRefused(VocabularyFailure::Conflict)
    );
    let IpcResponse::VocabularyList(rules) = vocab(&mut c, list(VocabularyKind::Rule)).await else {
        panic!()
    };
    assert_eq!((rules.kind, rules.entries.len()), (VocabularyKind::Rule, 1));
    for (kind, id) in [(VocabularyKind::Term, id), (VocabularyKind::Rule, r.id())] {
        assert_eq!(
            vocab(&mut c, IpcRequest::DeleteVocabulary { kind, id }).await,
            IpcResponse::VocabularyDeleted
        );
    }
    // A row that is already gone is quiet.
    assert_eq!(
        vocab(
            &mut c,
            IpcRequest::DeleteVocabulary {
                kind: VocabularyKind::Term,
                id: 999
            }
        )
        .await,
        IpcResponse::VocabularyDeleted
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Texts the gateway could not take never leave the agent; the person at the cap; the answers a
/// gateway gives: none of this feature (404), a household device (403), too many writes (429),
/// a read-only account.
#[tokio::test(start_paused = true)]
async fn every_refusal_has_its_own_answer() {
    let rig = rig_with(MockConfig::default()).start();
    let mut rig = rig;
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    let calls = |rig: &Rig| {
        rest(&rig.routes)
            .iter()
            .filter(|r| r.path.starts_with("/me/vocabulary"))
            .count()
    };
    let add = |t: &str| IpcRequest::AddVocabularyTerm {
        term: UserText(t.into()),
    };
    let refused = |f| IpcResponse::VocabularyRefused(f);

    // Over the gateway's own limits: refused without a call.
    for bad in ["", "   ", &"x".repeat(41)] {
        assert_eq!(
            vocab(&mut c, add(bad)).await,
            refused(VocabularyFailure::Invalid)
        );
    }
    assert_eq!(
        vocab(
            &mut c,
            IpcRequest::AddVocabularyRule {
                from: UserText("a".into()),
                to: UserText("b".repeat(61))
            }
        )
        .await,
        refused(VocabularyFailure::Invalid)
    );
    assert_eq!(
        vocab(
            &mut c,
            IpcRequest::DeleteVocabulary {
                kind: VocabularyKind::Term,
                id: 0
            }
        )
        .await,
        refused(VocabularyFailure::Invalid)
    );
    assert_eq!(calls(&rig), 0);

    // At the cap (200 words the person typed), nothing may be forgotten: 409 vocabulary_full.
    for i in 0..200 {
        assert!(matches!(
            vocab(&mut c, add(&format!("w{i}"))).await,
            IpcResponse::VocabularyAdded(_)
        ));
    }
    assert_eq!(
        vocab(&mut c, add("uno-mas")).await,
        refused(VocabularyFailure::Full)
    );

    // A household device has no person.
    rig.hub.set_config(|h| h.person = false);
    assert_eq!(
        vocab(
            &mut c,
            IpcRequest::ListVocabulary {
                kind: VocabularyKind::Term
            }
        )
        .await,
        refused(VocabularyFailure::PersonRequired)
    );
    rig.hub.set_config(|h| h.person = true);

    // Too many writes in a minute: 429.
    rig.hub.set_config(|h| h.vocabulary_write_limit = Some(0));
    assert_eq!(
        vocab(&mut c, add("otra")).await,
        refused(VocabularyFailure::TooManyWrites)
    );
    rig.hub.set_config(|h| h.vocabulary_write_limit = None);

    // A gateway before vocabulary learning has no such path: 404.
    rig.hub.set_config(|h| h.vocabulary = false);
    for r in [
        IpcRequest::ListVocabulary {
            kind: VocabularyKind::Rule,
        },
        add("nada"),
    ] {
        assert_eq!(
            vocab(&mut c, r).await,
            refused(VocabularyFailure::Unsupported)
        );
    }
    rig.hub.set_config(|h| h.vocabulary = true);

    // A read-only account may list but not write: the first write finds out (403), the next
    // one is refused without a call.
    rig.hub.missing_scope(Scope::Write);
    let before = calls(&rig);
    let first = vocab(&mut c, add("sin-permiso")).await;
    assert_eq!(first, refused(VocabularyFailure::MissingScope));
    assert_eq!(vocab(&mut c, add("sin-permiso")).await, first);
    assert_eq!(calls(&rig), before + 1, "the second one needed no call");
    assert!(matches!(
        vocab(
            &mut c,
            IpcRequest::ListVocabulary {
                kind: VocabularyKind::Term
            }
        )
        .await,
        IpcResponse::VocabularyList(_)
    ));
    assert!(rig.health.snapshot().stats.vocabulary_refused >= 8);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// A list read is not a write: one at a time, but outside the cap of the REST writes, so a
/// slow list neither blocks a write nor gets blocked by one.
#[tokio::test(start_paused = true)]
async fn one_vocabulary_read_at_a_time_outside_the_write_cap() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    rig.routes
        .set_delayed("GET", "/me/vocabulary", 200, "[]", Duration::from_secs(5));
    let mut slow = rig.ipc.as_ref().unwrap().client().await;
    let mut other = rig.ipc.as_ref().unwrap().client().await;
    let list = IpcRequest::ListVocabulary {
        kind: VocabularyKind::Term,
    };
    tx(&mut slow, &list).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    // Another read (of either list) finds the first one in flight; a write is not held back.
    for kind in [VocabularyKind::Term, VocabularyKind::Rule] {
        assert_eq!(
            vocab(&mut other, IpcRequest::ListVocabulary { kind }).await,
            IpcResponse::VocabularyRefused(VocabularyFailure::Busy)
        );
    }
    assert!(matches!(
        vocab(
            &mut other,
            IpcRequest::AddVocabularyTerm {
                term: UserText("fogar".into())
            }
        )
        .await,
        IpcResponse::VocabularyAdded(_)
    ));
    // The slow one ends, and the slot is free again.
    assert!(matches!(
        within(Duration::from_secs(60), slow.next()).await,
        Some(IpcResponse::VocabularyList(_))
    ));
    rig.routes.set("GET", "/me/vocabulary", 200, "[]");
    assert!(matches!(
        vocab(&mut other, list).await,
        IpcResponse::VocabularyList(_)
    ));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// What the person is told (a row already gone, a conflict, a limit) is an answer, not a failed
/// REST call; a 5xx is.
#[tokio::test(start_paused = true)]
async fn the_gateways_answers_are_not_rest_failures() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    let rule = |f: &str, t: &str| IpcRequest::AddVocabularyRule {
        from: UserText(f.into()),
        to: UserText(t.into()),
    };
    let failures = |rig: &Rig| rig.health.snapshot().stats.rest_failures;
    let before = failures(&rig);
    vocab(&mut c, rule("mina", "main")).await;
    assert_eq!(
        vocab(&mut c, rule("mina", "otra")).await,
        IpcResponse::VocabularyRefused(VocabularyFailure::Conflict)
    );
    assert_eq!(
        vocab(
            &mut c,
            IpcRequest::DeleteVocabulary {
                kind: VocabularyKind::Term,
                id: 999
            }
        )
        .await,
        IpcResponse::VocabularyDeleted
    );
    rig.hub.set_config(|h| h.vocabulary_write_limit = Some(0));
    assert_eq!(
        vocab(&mut c, rule("a", "b")).await,
        IpcResponse::VocabularyRefused(VocabularyFailure::TooManyWrites)
    );
    assert_eq!(
        failures(&rig),
        before,
        "the person's answers are not failures"
    );
    rig.routes.set("POST", "/me/vocabulary", 500, "");
    assert_eq!(
        vocab(
            &mut c,
            IpcRequest::AddVocabularyTerm {
                term: UserText("x".into())
            }
        )
        .await,
        IpcResponse::VocabularyRefused(VocabularyFailure::NotReady)
    );
    assert_eq!(failures(&rig), before + 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// A request whose call is dropped (the account signs out meanwhile) is answered `NotReady`, not
/// the generic busy of the other requests.
#[tokio::test(start_paused = true)]
async fn a_dropped_vocabulary_call_is_not_ready_never_busy() {
    let b = rig_with(MockConfig::default());
    b.routes.set("POST", "/auth/logout", 204, "");
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    rig.routes
        .set_delayed("GET", "/me/vocabulary", 200, "[]", Duration::from_secs(5));
    let mut slow = rig.ipc.as_ref().unwrap().client().await;
    tx(
        &mut slow,
        &IpcRequest::ListVocabulary {
            kind: VocabularyKind::Term,
        },
    )
    .await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    let mut p = rig.ipc.as_ref().unwrap().client().await;
    assert!(matches!(
        p.request(IpcRequest::Logout).await,
        Some(IpcResponse::LoggedOut { .. })
    ));
    assert_eq!(
        within(Duration::from_secs(60), slow.next()).await,
        Some(IpcResponse::VocabularyRefused(VocabularyFailure::NotReady))
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Like every conversation request: only the signed app may read or change the person's words.
#[tokio::test(start_paused = true)]
async fn only_the_signed_app_may_ask() {
    let mut b = rig_with(MockConfig::default());
    b.signed_peer = false;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    for r in [
        IpcRequest::ListVocabulary {
            kind: VocabularyKind::Term,
        },
        IpcRequest::AddVocabularyTerm {
            term: UserText("x".into()),
        },
        IpcRequest::AddVocabularyRule {
            from: UserText("x".into()),
            to: UserText("y".into()),
        },
        IpcRequest::DeleteVocabulary {
            kind: VocabularyKind::Rule,
            id: 1,
        },
    ] {
        assert_eq!(
            vocab(&mut c, r).await,
            IpcResponse::Refused {
                reason: "needs the signed Fogar app"
            }
        );
    }
    assert!(rig.hub.posted_dictation_ids().is_empty());
    assert!(
        rest(&rig.routes)
            .iter()
            .all(|r| !r.path.starts_with("/me/vocabulary")),
        "nothing reached the gateway"
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

// ---- C6: nothing prints ------------------------------------------------------------------------

/// With sentinel words and a sentinel id flowing through every path, no `Debug` of what the
/// agent holds or exposes (health, stats, the view, the IPC answers) contains them.
#[tokio::test(start_paused = true)]
async fn no_text_and_no_id_in_debug_or_stats() {
    let mut rig = rig_with(with_id()).start();
    wait_ready(&mut rig.health).await;
    let mut app = app_with_c1(&rig).await;
    take(&rig, &mut app, CaptureThen::Review).await;
    rig.hub.learn(&[
        Learn::Term("sentinelword"),
        Learn::Rule("sentinelfrom", "sentinelto"),
    ]);
    until(&mut app, |v| v.learned.is_some()).await;
    let mut dumps = vec![
        format!("{:?}", rig.health.snapshot()),
        format!("{:?}", rig.health.conversation()),
    ];
    let r = ask(
        &mut app,
        IpcRequest::ListVocabulary {
            kind: VocabularyKind::Term,
        },
    )
    .await;
    dumps.push(format!("{r:?}"));
    let r = ask(
        &mut app,
        IpcRequest::AddVocabularyRule {
            from: UserText("sentinelfrom2".into()),
            to: UserText("sentinelto2".into()),
        },
    )
    .await;
    dumps.push(format!("{r:?}"));
    assert_eq!(
        ask(&mut app, send("sentinel texto")).await,
        IpcResponse::TextAccepted
    );
    assert_eq!(posted_ids(&rig, 1).await, [some(ID)]);
    dumps.push(format!("{:?}", rig.health.snapshot()));
    dumps.push(format!("{:?}", rig.health.conversation()));
    for d in &dumps {
        for secret in [
            "SENTINEL",
            "sentinelword",
            "sentinelfrom",
            "sentinelto",
            "sentinel texto",
        ] {
            assert!(!d.contains(secret), "{secret} in {d}");
        }
    }
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}
