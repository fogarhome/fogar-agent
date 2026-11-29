//! S4 PR 4a end-to-end: the chat over the REAL transport (`fogar_host::HttpGateway`: the login,
//! `GET /events` and the conversation REST calls) against the Rust mock (`MockGateway` +
//! `EventsHub`, one loopback port), driven the way the app drives it over IPC v6 (the in-memory
//! signed `FakeIpc`: the real socket's code-signing check cannot accept a test binary).
//! login -> the list -> send (creates a conversation) -> the reply -> another device writes ->
//! a slow reply is stopped. The hub rotates its stream every 2 s, so all of it also crosses
//! rotations. Real sockets, so real time.
//! PR 4b (IPC v7): `writing_for_real_against_the_mock_gateway`.
#![allow(clippy::unwrap_used, clippy::expect_used)]

mod common;
use common::*;
use fogar_ports::ipc::{
    ActionRefusal, ConversationView, IpcRequest, IpcResponse, MessageState, TurnOutcome,
    TurnSource, UserText, ViewEntry,
};
use fogar_testkit::{EventsHub, MockConfig, MockGateway};
use std::time::Duration;

fn text(t: &str) -> IpcRequest {
    IpcRequest::SendText {
        text: UserText(t.into()),
        interrupt: false,
    }
}

fn last_turn(v: &ConversationView) -> Option<(&str, Option<TurnOutcome>)> {
    v.entries.iter().rev().find_map(|e| match e {
        ViewEntry::Turn(t) => Some((t.reply.as_str(), t.outcome)),
        _ => None,
    })
}

/// The message with gateway id `id`: its text and state.
fn message<'a>(v: &'a ConversationView, id: &str) -> Option<(&'a str, MessageState)> {
    v.entries.iter().find_map(|e| match e {
        ViewEntry::Message(m) if m.id == id => Some((m.text.as_str(), m.state)),
        _ => None,
    })
}

/// The id of my message `text`, once the gateway announced it.
fn my_message_id(v: &ConversationView, text: &str) -> Option<String> {
    v.entries.iter().find_map(|e| match e {
        ViewEntry::Message(m) if m.mine && m.text == text && !m.id.is_empty() => Some(m.id.clone()),
        _ => None,
    })
}

fn texts(entries: &[ViewEntry]) -> Vec<&str> {
    entries
        .iter()
        .map(|e| match e {
            ViewEntry::Message(m) => m.text.as_str(),
            ViewEntry::Turn(t) => t.reply.as_str(),
            _ => "",
        })
        .collect()
}

/// S4 PR 4b over the real transport against the mock, driven like the app over IPC v7: an older
/// page that joins the history on screen; «Nueva» with an agent of the list; «Quitar» another
/// device's pending message, and quietly one that already started; «Enviar ya» ends the running
/// turn `interrupted` and mine is answered; this Mac as the notification device (one planned
/// reopen with `?audio=1`, never a new session), a push's text shown and its audio dropped; an
/// agent the gateway no longer allows shown as a failed create (422), one never listed refused
/// without a call.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn writing_for_real_against_the_mock_gateway() {
    let gw = MockGateway::start(MockConfig::default()).await.unwrap();
    let hub = EventsHub::new();
    hub.install(&gw.routes());
    // The hub's device is this account (`login_ok`'s `client_id`): it may be the notification
    // device.
    hub.set_config(|c| c.device_id = "c-1".into());
    hub.set_agents(&["main", "cocina"], "main");
    hub.seed_conversation("c-old", "Larga");
    for i in 0..30 {
        hub.seed_history("c-old", "user", &format!("pregunta {i}"));
        hub.seed_history("c-old", "assistant", &format!("respuesta {i}"));
    }
    gw.routes()
        .set("POST", "/auth/login", 201, login_ok("key-1"));
    let baseline = alive_tasks();
    let (agent, _secrets, ipc) = start_agent_with(fast_config());
    let mut h = agent.health();
    let mut app = ipc.client().await;
    login(&mut app, &gw.addr().to_string(), "sito", "contraseña-1").await;
    ready(&mut h, 1).await;
    let mut chat = App::open(&ipc).await;
    chat.until(
        "the agents and the notification device",
        Duration::from_secs(10),
        |a| {
            a.view.agents == ["main", "cocina"]
                && a.view.default_agent.as_deref() == Some("main")
                && a.view.notify_device == Some(false)
        },
    )
    .await;

    // Older history: 60 messages, the view keeps the newest 40; the page has the 20 before them.
    assert_eq!(
        chat.ask(IpcRequest::OpenConversation { id: "c-old".into() })
            .await,
        IpcResponse::ConversationOpened
    );
    chat.until("its history, with older", Duration::from_secs(10), |a| {
        a.view.id.as_deref() == Some("c-old") && a.view.has_older && !a.view.entries.is_empty()
    })
    .await;
    let shown: Vec<String> = texts(&chat.view.entries)
        .into_iter()
        .map(str::to_owned)
        .collect();
    assert!(chat.view.older_from.is_some());
    let IpcResponse::OlderPage(page) = chat.ask(IpcRequest::LoadOlder { before: None }).await
    else {
        panic!("not a page");
    };
    assert_eq!(page.conversation, "c-old");
    let older = texts(&page.entries);
    assert_eq!(older.first(), Some(&"pregunta 0"), "{older:?}");
    assert_eq!(
        older.len() + shown.len(),
        60,
        "no gap, no repeat: {older:?} / {shown:?}"
    );
    assert!(older.iter().all(|t| !shown.iter().any(|s| s == t)));
    assert_eq!((page.has_more, page.next.as_deref()), (false, None));

    // «Nueva» with «cocina»: the text creates it and gets its slow reply.
    assert_eq!(
        chat.ask(IpcRequest::NewConversation {
            agent: Some("cocina".into())
        })
        .await,
        IpcResponse::ConversationOpened
    );
    hub.set_reply(&["uno ", "dos ", "tres"], Duration::from_millis(700));
    assert_eq!(chat.ask(text("hola")).await, IpcResponse::TextAccepted);
    chat.until("its turn runs", Duration::from_secs(10), |a| {
        a.view.id.is_some() && last_turn(&a.view).is_some_and(|(_, o)| o.is_none())
    })
    .await;
    let conv = chat.view.id.clone().unwrap();

    // Another device writes meanwhile: pending; «Quitar» makes it disappear.
    let other = hub.other_device_send(&conv, "¿y el tiempo?");
    chat.until(
        "pending from another device",
        Duration::from_secs(10),
        |a| message(&a.view, &other).is_some_and(|(_, s)| s == MessageState::Pending),
    )
    .await;
    assert_eq!(
        chat.ask(IpcRequest::Withdraw {
            message_id: other.clone()
        })
        .await,
        IpcResponse::Withdrawn
    );
    chat.until("withdrawn", Duration::from_secs(10), |a| {
        message(&a.view, &other).is_none()
    })
    .await;

    // «Enviar ya»: the running turn ends `interrupted`, then mine is delivered and answered.
    assert_eq!(
        chat.ask(IpcRequest::SendText {
            text: UserText("para ya".into()),
            interrupt: true,
        })
        .await,
        IpcResponse::TextAccepted
    );
    chat.until(
        "interrupted, then mine answered",
        Duration::from_secs(20),
        |a| {
            let interrupted = a.view.entries.iter().any(
                |e| matches!(e, ViewEntry::Turn(t) if t.outcome == Some(TurnOutcome::Interrupted)),
            );
            let mine = my_message_id(&a.view, "para ya")
                .and_then(|id| message(&a.view, &id))
                .is_some_and(|(_, s)| s == MessageState::Delivered);
            interrupted
                && mine
                && last_turn(&a.view) == Some(("uno dos tres", Some(TurnOutcome::Done)))
        },
    )
    .await;
    // «Quitar» of one that already started: quiet (`404 not_pending`), nothing changes.
    let started = my_message_id(&chat.view, "para ya").unwrap();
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

    // This Mac as the notification device: `/events` reopens with `?audio=1` (planned, invisible);
    // a push shows its text in the open conversation; its audio is dropped (S4b).
    let opens = hub.stream_opens();
    assert_eq!(
        chat.ask(IpcRequest::SetNotifyDevice { on: true }).await,
        IpcResponse::NotifyDeviceSet
    );
    chat.until("this Mac notifies", Duration::from_secs(10), |a| {
        a.view.notify_device == Some(true)
    })
    .await;
    assert_eq!(hub.notify_device().as_deref(), Some("c-1"));
    within(Duration::from_secs(10), async {
        while hub.stream_opens() == opens || h.snapshot().stats.stream_audio_switches == 0 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    hub.push(&conv, "Recuerda la lavadora", true);
    chat.until("the push", Duration::from_secs(10), |a| {
        a.view.entries.iter().any(|e| {
            matches!(e, ViewEntry::Turn(t) if t.source == TurnSource::Push
                && t.reply == "Recuerda la lavadora" && t.outcome == Some(TurnOutcome::Done))
        })
    })
    .await;
    within(Duration::from_secs(10), async {
        while h.snapshot().stats.events_audio_dropped == 0 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert_eq!(
        chat.ask(IpcRequest::SetNotifyDevice { on: false }).await,
        IpcResponse::NotifyDeviceSet
    );
    chat.until("not any more", Duration::from_secs(10), |a| {
        a.view.notify_device == Some(false)
    })
    .await;
    assert_eq!(hub.notify_device(), None);

    // An agent never listed: refused without a call. One the device lost after the list was
    // read: the gateway's 422 shows as the failed create, no retry.
    assert_eq!(
        chat.ask(IpcRequest::NewConversation {
            agent: Some("nadie".into())
        })
        .await,
        IpcResponse::ActionRefused(ActionRefusal::AgentNotAllowed)
    );
    hub.set_allowed_agents(Some(&["main"]));
    assert_eq!(
        chat.ask(IpcRequest::NewConversation {
            agent: Some("cocina".into())
        })
        .await,
        IpcResponse::ConversationOpened
    );
    assert_eq!(
        chat.ask(text("hola otra vez")).await,
        IpcResponse::TextAccepted
    );
    chat.until("the failed create", Duration::from_secs(10), |a| {
        a.view.id.is_none()
            && a.view.entries.iter().any(|e| {
                matches!(e, ViewEntry::Message(m) if m.state == MessageState::Failed
                    && m.error_code.as_deref() == Some("agent_not_permitted"))
            })
    })
    .await;

    let snap = h.snapshot();
    assert_eq!(
        snap.link,
        fogar_core::LinkState::Ready { session: 1 },
        "the notification switch reopened the stream, never a new session"
    );

    drop(chat);
    drop(app);
    assert!(agent.shutdown(Duration::from_secs(5)).await.clean);
    gw.shutdown().await;
    drop(hub);
    within(Duration::from_secs(5), async {
        while alive_tasks() > baseline {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn chat_over_events_against_the_mock_gateway() {
    let gw = MockGateway::start(MockConfig::default()).await.unwrap();
    let hub = EventsHub::new();
    hub.install(&gw.routes());
    hub.set_config(|c| c.stream_for = Duration::from_secs(2));
    hub.seed_conversation("c-1", "La serie");
    hub.seed_history("c-1", "user", "pon la serie");
    hub.seed_history("c-1", "assistant", "puesta");
    gw.routes()
        .set("POST", "/auth/login", 201, login_ok("key-1"));
    let baseline = alive_tasks();
    // Streams live 2 s here: only one older than `stable_stream` is a rotation (invisible),
    // a younger one is a real `Down` that would start a new session.
    let mut cfg = fast_config();
    cfg.stable_stream = Duration::from_secs(1);
    let (agent, _secrets, ipc) = start_agent_with(cfg);
    let mut h = agent.health();
    let mut app = ipc.client().await;
    login(&mut app, &gw.addr().to_string(), "sito", "contraseña-1").await;
    ready(&mut h, 1).await;

    // The list arrives on its own; nothing is open.
    let mut chat = App::open(&ipc).await;
    chat.until("the list", Duration::from_secs(10), |a| {
        a.list
            .iter()
            .any(|c| c.id == "c-1" && c.title.as_deref() == Some("La serie"))
    })
    .await;
    assert_eq!(chat.view.id, None);

    // Nothing open: the text creates a conversation; my message and the reply come by `/events`.
    assert_eq!(chat.ask(text("hola")).await, IpcResponse::TextAccepted);
    chat.until("the reply", Duration::from_secs(15), |a| {
        a.view.entries.iter().any(|e| {
            matches!(e, ViewEntry::Message(m) if m.mine && m.text == "hola" && m.state == MessageState::Delivered)
        }) && last_turn(&a.view) == Some(("Hola mundo", Some(TurnOutcome::Done)))
    })
    .await;
    let new = chat.view.id.clone().unwrap();
    chat.until("new one on top", Duration::from_secs(10), |a| {
        a.list.first().is_some_and(|c| c.id == new) && a.list.len() == 2
    })
    .await;

    // Opening the seeded one shows its history.
    assert_eq!(
        chat.ask(IpcRequest::OpenConversation { id: "c-1".into() })
            .await,
        IpcResponse::ConversationOpened
    );
    chat.until("its history", Duration::from_secs(10), |a| {
        a.view.id.as_deref() == Some("c-1")
            && a.view.entries.iter().any(|e| {
                matches!(e, ViewEntry::Message(m) if m.text == "pon la serie" && m.state == MessageState::Past)
            })
    })
    .await;

    // Another device writes: shown with its name, and the list marks it «en marcha».
    hub.set_reply(&["a", "b", "c", "d"], Duration::from_millis(700));
    hub.other_device_send("c-1", "¿y el tiempo?");
    chat.until("from another device, running", Duration::from_secs(10), |a| {
        a.view.entries.iter().any(|e| {
            matches!(e, ViewEntry::Message(m) if !m.mine && m.text == "¿y el tiempo?" && m.from_name.is_some())
        }) && a.list.first().is_some_and(|c| c.id == "c-1" && c.running)
    })
    .await;

    // Stop: the turn (started elsewhere) ends cancelled and the mark goes.
    chat.until("its turn runs", Duration::from_secs(10), |a| {
        last_turn(&a.view).is_some_and(|(_, o)| o.is_none())
    })
    .await;
    assert_eq!(
        chat.ask(IpcRequest::CancelTurn).await,
        IpcResponse::TurnCancelSent
    );
    chat.until("cancelled", Duration::from_secs(10), |a| {
        last_turn(&a.view).is_some_and(|(_, o)| o == Some(TurnOutcome::Cancelled))
            && a.list.iter().all(|c| !c.running)
    })
    .await;
    // Past two rotations, a text still gets its whole reply (spread over another rotation),
    // and the link stayed up all along (the first session).
    let opens = hub.stream_opens();
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert!(hub.stream_opens() >= opens + 2, "the stream rotated");
    assert_eq!(chat.ask(text("otra")).await, IpcResponse::TextAccepted);
    chat.until("a reply across a rotation", Duration::from_secs(15), |a| {
        last_turn(&a.view) == Some(("abcd", Some(TurnOutcome::Done)))
    })
    .await;
    let snap = h.snapshot();
    assert_eq!(
        snap.link,
        fogar_core::LinkState::Ready { session: 1 },
        "rotations, never a new session"
    );
    assert!(snap.stats.stream_rotations >= 2, "{:?}", snap.stats);

    drop(chat);
    drop(app);
    assert!(agent.shutdown(Duration::from_secs(5)).await.clean);
    gw.shutdown().await;
    drop(hub);
    within(Duration::from_secs(5), async {
        while alive_tasks() > baseline {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await;
}
