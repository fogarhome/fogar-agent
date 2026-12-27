//! The conversation over IPC: who may use it and what is refused, never touching the
//! microphone, and the v6 list / open / new requests end to end. The chat's details (pending,
//! other devices, resync, stop) are tested in-crate (`engine/tests.rs`).
#![allow(clippy::disallowed_methods)] // the harness drives tokio's paused clock directly
#![allow(clippy::unwrap_used)]

mod common;
use common::*;
use fogar_ports::ipc::{
    ActionRefusal, ApprovalDecision, ApprovalOutcome, CaptureGesture, CaptureMode, CaptureRefusal,
    CaptureThen, ConversationView, GROUP_NAME_MAX_BYTES, GroupFailure, IpcRequest, IpcResponse,
    SEND_TEXT_MAX_BYTES, ServiceState, TextRefusal, UserText,
};
use fogar_testkit::{FakeIpcClient, MemorySecretStore, MockConfig};
use std::{sync::Arc, time::Duration};

fn text(t: &str) -> IpcRequest {
    IpcRequest::SendText {
        text: UserText(t.to_owned()),
        interrupt: false,
    }
}

/// A connection subscribed to the conversation (its first view returned).
async fn subscribe(rig: &Rig) -> (FakeIpcClient, ConversationView) {
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::SubscribeConversation).await,
        Some(IpcResponse::ConversationSubscribed)
    );
    match c.next().await {
        Some(IpcResponse::Conversation(v)) => (c, v),
        other => panic!("{other:?}"),
    }
}

/// The answer to `r`, skipping the view pushes around it.
async fn answer(c: &mut FakeIpcClient, r: IpcRequest) -> Option<IpcResponse> {
    let mut a = c.request(r).await;
    while matches!(a, Some(IpcResponse::Conversation(_))) {
        a = c.next().await;
    }
    a
}

fn rig_with(mock: MockConfig) -> RigBuilder<fogar_testkit::FakeGatewayLink> {
    let mut b = RigBuilder::fake(mock);
    b.with_ipc = true;
    b
}

/// No write reached the gateway (a fresh link only reads: `/events`, the list, `/auth/me`).
fn nothing_sent(rig: &Rig) -> bool {
    rig.routes.seen().iter().all(|r| r.method == "GET")
}

/// IPC-2: a plain status subscription (all a uid-only peer may have: `SubscribeConversation`
/// is refused to it, above) never carries the conversation, even while the conversation
/// changes.
#[tokio::test(start_paused = true)]
async fn status_subscriber_never_receives_the_conversation() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::Subscribe).await,
        Some(IpcResponse::Subscribed)
    );
    // The view changes: another connection's text creates and opens a conversation.
    let mut other = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        other.request(text("hola")).await,
        Some(IpcResponse::TextAccepted)
    );
    let until = tokio::time::Instant::now() + Duration::from_secs(10);
    while let Ok(Some(m)) = tokio::time::timeout_at(until, c.next()).await {
        assert!(
            matches!(m, IpcResponse::Event(_)),
            "a uid-only subscriber got {m:?}"
        );
    }
    assert!(
        !rig.health.conversation().entries.is_empty(),
        "the view did change"
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn uid_only_peers_are_refused_even_with_the_pairing_opt_in() {
    let mut b = rig_with(MockConfig::default());
    b.signed_peer = false;
    // The development opt-in for Login/Logout must NOT extend to the conversation.
    b.cfg.pair_from_uid_only_peers = true;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    for req in [
        IpcRequest::SubscribeConversation,
        text("hola"),
        IpcRequest::CancelTurn,
        IpcRequest::CaptureStart {
            gesture: CaptureGesture::Hold,
            mode: CaptureMode::Hold,
            then: CaptureThen::Review,
        },
        IpcRequest::CaptureEnd {
            then: CaptureThen::Send,
        },
        // v11: the same gate, before the stub's own refusals.
        IpcRequest::CaptureStart {
            gesture: CaptureGesture::Hold,
            mode: CaptureMode::Auto { silence_ms: 1500 },
            then: CaptureThen::Deliver,
        },
        IpcRequest::SetCaptureMode {
            mode: CaptureMode::HandsFree,
        },
        IpcRequest::RequestMicPermission,
        IpcRequest::ListConversations,
        IpcRequest::OpenConversation { id: "c-1".into() },
        IpcRequest::NewConversation { agent: None },
        // v7
        IpcRequest::SendText {
            text: UserText("ya".into()),
            interrupt: true,
        },
        IpcRequest::NewConversation {
            agent: Some("main".into()),
        },
        IpcRequest::Withdraw {
            message_id: "run-1".into(),
        },
        IpcRequest::LoadOlder { before: None },
        IpcRequest::SetNotifyDevice { on: true },
        // v10: approvals show commands and answering one lets it run.
        IpcRequest::WatchApprovals,
        IpcRequest::AnswerApproval {
            id: "a1".into(),
            approve: true,
        },
        // v13: a step's input and output are what the agent ran and what it printed.
        IpcRequest::StepIo {
            turn: "t-1".into(),
            step: 1,
        },
        // v15: groups are the household's shared order.
        IpcRequest::CreateGroup {
            name: UserText("Casa".into()),
        },
        IpcRequest::MoveToGroup {
            id: "c-1".into(),
            group: None,
        },
        IpcRequest::RenameGroup {
            name: UserText("Casa".into()),
            to: UserText("Hogar".into()),
        },
        IpcRequest::DeleteGroup {
            name: UserText("Casa".into()),
        },
        // v17: it spends the gateway's GitHub quota.
        IpcRequest::AskGithubState {
            owner: UserText("fogarhome".into()),
            repo: UserText("fogar-agent".into()),
            pull: true,
            number: 1,
        },
        // v20: the person's words, and they make sound.
        IpcRequest::WatchAlerts,
        IpcRequest::AlertShown { id: "n-1".into() },
        IpcRequest::ListenAlert { id: "n-1".into() },
        IpcRequest::AlertSeen { id: "n-1".into() },
        IpcRequest::SnoozeAlert { id: "n-1".into() },
        IpcRequest::CancelAutomation { id: "a-1".into() },
        IpcRequest::ContinueOrder { id: "n-1".into() },
    ] {
        assert_eq!(
            c.request(req).await,
            Some(IpcResponse::Refused {
                reason: "needs the signed Fogar app"
            })
        );
    }
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(nothing_sent(&rig));
    assert_eq!(rig.mic.opens(), 0);
    assert_eq!(rig.mic.permission_requests(), 0);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// v15: names the agent would not show are refused at the socket, before any call.
#[tokio::test(start_paused = true)]
async fn bad_group_names_never_reach_the_gateway() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    let bad = |n: &str| UserText(n.to_owned());
    for req in [
        IpcRequest::CreateGroup { name: bad("  ") },
        IpcRequest::CreateGroup {
            name: bad("a\u{202E}b"),
        },
        IpcRequest::CreateGroup {
            name: bad(&"x".repeat(GROUP_NAME_MAX_BYTES + 1)),
        },
        IpcRequest::MoveToGroup {
            id: "c-1".into(),
            group: Some(bad("..")),
        },
        IpcRequest::RenameGroup {
            name: bad("Casa\u{2066}"),
            to: bad("Hogar"),
        },
        IpcRequest::DeleteGroup { name: bad("") },
    ] {
        assert_eq!(
            c.request(req).await,
            Some(IpcResponse::GroupRefused(GroupFailure::Invalid))
        );
    }
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(nothing_sent(&rig));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// v17: parts the gateway would not take are no state, and never reach it.
#[tokio::test(start_paused = true)]
async fn bad_github_links_never_reach_the_gateway() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    let ask = |owner: &str, repo: &str, number| IpcRequest::AskGithubState {
        owner: UserText(owner.to_owned()),
        repo: UserText(repo.to_owned()),
        pull: true,
        number,
    };
    for req in [
        ask("a/b", "r", 1),
        ask("a", "r?x=1", 1),
        ask("a", "..", 1),
        ask("-a", "r", 1),
        ask("a", "r", 0),
    ] {
        assert_eq!(c.request(req).await, Some(IpcResponse::GithubState(None)));
    }
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(
        !rig.routes
            .seen()
            .iter()
            .any(|r| r.path.starts_with("/links"))
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn text_refusals_and_later_requests_never_touch_the_mic() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(text("  \n ")).await,
        Some(IpcResponse::TextRefused(TextRefusal::Empty))
    );
    let long = "a".repeat(SEND_TEXT_MAX_BYTES + 1);
    assert_eq!(
        c.request(text(&long)).await,
        Some(IpcResponse::TextRefused(TextRefusal::TooLong))
    );
    // 3b: a connection that does not show the conversation cannot open a take.
    assert_eq!(
        c.request(IpcRequest::CaptureStart {
            gesture: CaptureGesture::Toggle,
            mode: CaptureMode::Hold,
            then: CaptureThen::Review,
        })
        .await,
        Some(IpcResponse::CaptureRefused(CaptureRefusal::NotSubscribed))
    );
    // v6: an id no list could hold is refused before the engine.
    for id in [String::new(), "c".repeat(129)] {
        assert_eq!(
            c.request(IpcRequest::OpenConversation { id }).await,
            Some(IpcResponse::Refused {
                reason: "unknown conversation"
            })
        );
    }
    assert!(nothing_sent(&rig));
    assert_eq!((rig.mic.opens(), rig.mic.permission_requests()), (0, 0));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn text_is_refused_while_the_link_is_not_ready() {
    let mut b = rig_with(MockConfig::default());
    b.secrets = Arc::new(MemorySecretStore::default()); // not paired
    let mut rig = b.start();
    wait_state(&mut rig.health, |v| {
        v.state == fogar_core::LinkState::NotPaired
    })
    .await;
    let (mut sub, first) = subscribe(&rig).await;
    assert_eq!(
        (first.transcriber, first.id, first.read_only),
        (ServiceState::Unknown, None, false)
    );
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(text("hola")).await,
        Some(IpcResponse::TextRefused(TextRefusal::NotReady))
    );
    assert_eq!(
        c.request(IpcRequest::CancelTurn).await,
        Some(IpcResponse::TurnCancelSent)
    );
    // A subscribed connection is not closed for being idle.
    tokio::time::sleep(test_config().ipc_idle_timeout * 3).await;
    drop(c);
    let mut again = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        again.request(text("x")).await,
        Some(IpcResponse::TextRefused(TextRefusal::NotReady))
    );
    // The subscriber outlived 3 idle periods and still answers.
    let mut r = sub.request(IpcRequest::Status).await;
    while matches!(r, Some(IpcResponse::Conversation(_))) {
        r = sub.next().await;
    }
    assert!(matches!(r, Some(IpcResponse::Status(_))), "{r:?}");
    assert_eq!(rig.mic.opens(), 0);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// The next `Approvals` push (anything else fails the test).
async fn pushed(c: &mut FakeIpcClient) -> fogar_ports::ipc::ApprovalsView {
    match c.next().await {
        Some(IpcResponse::Approvals(v)) => v,
        other => panic!("{other:?}"),
    }
}

/// IPC v10 end to end over the fake gateway: a watcher sees an approval of a conversation that is
/// not open, approves it, and sees who did; a high-risk one is refused to a member.
#[tokio::test(start_paused = true)]
async fn approvals_over_ipc() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    rig.hub.seed_conversation("c-1", "Serie");
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::WatchApprovals).await,
        Some(IpcResponse::ApprovalsSubscribed)
    );
    assert!(pushed(&mut c).await.items.is_empty());
    let id = rig
        .hub
        .request_approval("c-1", "plugin", "Enviar correo", "a: ana", "normal")
        .unwrap();
    let v = pushed(&mut c).await;
    assert_eq!(v.items.len(), 1);
    assert_eq!(
        (v.items[0].id.as_str(), v.items[0].conversation.as_str()),
        (id.as_str(), "c-1")
    );
    assert_eq!(v.items[0].summary, "a: ana");

    let mut other = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        other
            .request(IpcRequest::AnswerApproval {
                id: id.clone(),
                approve: true,
            })
            .await,
        Some(IpcResponse::ApprovalAnswered(ApprovalOutcome::Done))
    );
    // Closed, then named by the gateway's event.
    let by = loop {
        match c.next().await {
            Some(IpcResponse::Approvals(v)) => {
                let r = v.items[0].resolved.clone().unwrap();
                assert_eq!(r.decision, ApprovalDecision::Approved);
                if r.by.is_some() {
                    break r.by;
                }
            }
            other => panic!("{other:?}"),
        }
    };
    assert_eq!(by.as_deref(), Some("Sito"));
    assert_eq!(rig.hub.pending_approvals(), 0);

    let high = rig
        .hub
        .request_approval("c-1", "exec", "Ejecutar", "rm -rf /tmp/x", "high")
        .unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(
        other
            .request(IpcRequest::AnswerApproval {
                id: high,
                approve: true,
            })
            .await,
        Some(IpcResponse::ApprovalAnswered(ApprovalOutcome::Forbidden))
    );
    assert_eq!(
        rig.hub.pending_approvals(),
        1,
        "still pending in the gateway"
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// IPC v6: the list is pushed on its own (a text that creates a conversation lists it), «Nueva»
/// leaves nothing open, and opening an id from the list shows it.
#[tokio::test(start_paused = true)]
async fn list_new_and_open_over_ipc() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut l = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        l.request(IpcRequest::ListConversations).await,
        Some(IpcResponse::ListSubscribed)
    );
    assert!(matches!(
        l.next().await,
        Some(IpcResponse::ConversationGroups(_))
    ));
    assert!(matches!(
        l.next().await,
        Some(IpcResponse::Conversations(_))
    ));
    let (mut c, _) = subscribe(&rig).await;
    /// The answer to `r`, skipping the view pushes around it.
    async fn ask(c: &mut FakeIpcClient, r: IpcRequest) -> Option<IpcResponse> {
        let mut a = c.request(r).await;
        while matches!(a, Some(IpcResponse::Conversation(_))) {
            a = c.next().await;
        }
        a
    }
    assert_eq!(
        ask(&mut c, text("hola")).await,
        Some(IpcResponse::TextAccepted)
    );
    let id = loop {
        match l.next().await {
            Some(IpcResponse::Conversations(list)) if !list.conversations.is_empty() => {
                break list.conversations[0].id.clone();
            }
            Some(IpcResponse::Conversations(_) | IpcResponse::ConversationGroups(_)) => {}
            other => panic!("{other:?}"),
        }
    };
    let until = tokio::time::Instant::now() + Duration::from_secs(10);
    while rig.health.conversation().id.as_deref() != Some(id.as_str()) {
        assert!(tokio::time::Instant::now() < until, "never opened");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(
        ask(&mut c, IpcRequest::NewConversation { agent: None }).await,
        Some(IpcResponse::ConversationOpened)
    );
    assert_eq!(rig.health.conversation().id, None);
    assert_eq!(
        ask(&mut c, IpcRequest::OpenConversation { id: id.clone() }).await,
        Some(IpcResponse::ConversationOpened)
    );
    let until = tokio::time::Instant::now() + Duration::from_secs(10);
    while rig.health.conversation().id.as_deref() != Some(id.as_str())
        || rig.health.conversation().entries.is_empty()
    {
        assert!(tokio::time::Instant::now() < until, "never shown again");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// IPC v7 end to end: the new actions are answered over the socket, and an answer that waits
/// for a slow gateway call (past `write_timeout`, within `http_timeout`) still arrives.
#[tokio::test(start_paused = true)]
async fn v7_actions_over_ipc() {
    let b = rig_with(MockConfig::default());
    // The hub's device is this account (`client-1`): it may be the notification device.
    b.hub.set_config(|c| c.device_id = "client-1".into());
    b.hub.seed_conversation("c-1", "Serie");
    b.hub.seed_history("c-1", "user", "hola");
    // Another device's message keeps a turn running: it is live, so it may be withdrawn.
    b.hub.set_reply(&["a"], Duration::from_secs(120));
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    let (mut c, _) = subscribe(&rig).await;
    assert_eq!(
        answer(
            &mut c,
            IpcRequest::NewConversation {
                agent: Some("nadie".into())
            }
        )
        .await,
        Some(IpcResponse::ActionRefused(ActionRefusal::AgentNotAllowed))
    );
    let withdraw = || IpcRequest::Withdraw {
        message_id: "run-1".into(),
    };
    assert_eq!(
        answer(&mut c, withdraw()).await,
        Some(IpcResponse::ActionRefused(ActionRefusal::NotReady))
    );
    assert_eq!(
        answer(&mut c, IpcRequest::LoadOlder { before: None }).await,
        Some(IpcResponse::ActionRefused(ActionRefusal::NotReady))
    );
    assert_eq!(
        answer(&mut c, IpcRequest::SetNotifyDevice { on: true }).await,
        Some(IpcResponse::NotifyDeviceSet)
    );
    assert_eq!(rig.health.conversation().notify_device, Some(true));
    assert_eq!(
        answer(&mut c, IpcRequest::OpenConversation { id: "c-1".into() }).await,
        Some(IpcResponse::ConversationOpened)
    );
    eventually(Duration::from_secs(10), || {
        rig.health.chat().open.is_some_and(|o| o.is_live())
    })
    .await;
    let run = rig.hub.other_device_send("c-1", "de la cocina");
    eventually(Duration::from_secs(10), || {
        rig.health.chat().has_live_msg(&run)
    })
    .await;
    rig.routes.set_delayed(
        "DELETE",
        &format!("/conversations/c-1/messages/{run}"),
        204,
        "",
        Duration::from_secs(8),
    );
    let t0 = tokio::time::Instant::now();
    assert_eq!(
        answer(&mut c, IpcRequest::Withdraw { message_id: run }).await,
        Some(IpcResponse::Withdrawn)
    );
    assert!(
        t0.elapsed() >= Duration::from_secs(8),
        "waited for the gateway"
    );
    match answer(&mut c, IpcRequest::LoadOlder { before: None }).await {
        Some(IpcResponse::OlderPage(p)) => {
            assert_eq!(
                (p.conversation.as_str(), p.entries.len(), p.has_more),
                ("c-1", 0, false)
            );
        }
        other => panic!("{other:?}"),
    }
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}
