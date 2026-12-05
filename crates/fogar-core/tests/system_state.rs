//! IPC v9 end to end over the fake IPC, in paused time: the account in the status, the home's
//! state watched by an administrator (on/off, pushed reads, OpenClaw in the status), refused to
//! a member and to an unsigned peer.
#![allow(clippy::disallowed_methods)] // the harness drives tokio's paused clock directly
#![allow(clippy::unwrap_used, clippy::expect_used)]

mod common;
use common::*;
use fogar_ports::ipc::{
    AccountInfo, ActionRefusal, IpcRequest, IpcResponse, ServiceState, StatusReport,
    SystemStateUpdate,
};
use fogar_testkit::{FakeIpcClient, MockConfig};
use std::time::Duration;

const OWNER_ME: &str = r#"{"user":{"id":"u","username":"sito","display_name":"Sito","role":"owner"},"home":{"id":"h","name":"green-house"},"scopes":["conversations:read","conversations:write","home:read","home:admin"]}"#;
const MEMBER_ME: &str = r#"{"user":{"id":"u","username":"ana","display_name":"Ana","role":"member"},"home":{"id":"h","name":"green-house"},"scopes":["conversations:read","conversations:write","home:read"]}"#;
const STATE: &str = r#"{"gateway":{"version":"5.2.1"},"services":{"orchestrator":{"state":"RECONNECTING","last_error":null}},"sessions":[]}"#;

fn reads(rig: &Rig) -> usize {
    rig.routes
        .seen()
        .iter()
        .filter(|r| r.method == "GET" && r.path == "/system/state")
        .count()
}

async fn rig(me: &str, signed: bool) -> Rig {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    b.signed_peer = signed;
    b.routes.set("GET", "/auth/me", 200, me);
    b.routes.set("GET", "/system/state", 200, STATE);
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    rig
}

/// Subscribes and waits for a status whose account says `admin`.
async fn subscribed(rig: &Rig) -> (FakeIpcClient, StatusReport) {
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::Subscribe).await,
        Some(IpcResponse::Subscribed)
    );
    loop {
        match c.next().await {
            Some(IpcResponse::Event(r)) if r.account.is_some() => return (c, r),
            Some(IpcResponse::Event(_)) => {}
            other => panic!("{other:?}"),
        }
    }
}

#[tokio::test(start_paused = true)]
async fn an_owner_sees_the_account_and_watches_the_state() {
    let rig = rig(OWNER_ME, true).await;
    let (mut c, status) = subscribed(&rig).await;
    let want = AccountInfo::new(
        "Sito".into(),
        "sito".into(),
        "owner".into(),
        "green-house".into(),
    )
    .with_admin(true);
    assert_eq!(status.account.as_deref(), Some(&want));
    assert_eq!(status.orchestrator, ServiceState::Unknown);
    assert_eq!(reads(&rig), 0);

    assert_eq!(
        c.request(IpcRequest::WatchSystemState { on: true }).await,
        Some(IpcResponse::SystemStateWatch { on: true })
    );
    // The read and OpenClaw in the status, in either order.
    let (mut state, mut orchestrator) = (None, None);
    while state.is_none() || orchestrator.is_none() {
        match c.next().await {
            Some(IpcResponse::SystemState(u)) => state = Some(u),
            Some(IpcResponse::Event(r)) if r.orchestrator != ServiceState::Unknown => {
                orchestrator = Some(r.orchestrator);
            }
            Some(IpcResponse::Event(_)) => {}
            other => panic!("{other:?}"),
        }
    }
    assert_eq!(state, Some(SystemStateUpdate::State(STATE.into())));
    assert_eq!(orchestrator, Some(ServiceState::Reconnecting));
    // Asking again while on changes nothing.
    assert_eq!(
        c.request(IpcRequest::WatchSystemState { on: true }).await,
        Some(IpcResponse::SystemStateWatch { on: true })
    );

    // Off: the answer, OpenClaw unknown again, and no more reads.
    let mut answered = false;
    c.send_half(&IpcRequest::WatchSystemState { on: false }, true)
        .await;
    c.send_half(&IpcRequest::WatchSystemState { on: false }, false)
        .await;
    tokio::time::sleep(Duration::from_secs(5)).await;
    let n = reads(&rig);
    let mut last = None;
    while let Ok(Some(r)) = tokio::time::timeout(Duration::from_secs(1), c.next()).await {
        match r {
            IpcResponse::SystemStateWatch { on: false } => answered = true,
            IpcResponse::Event(e) => last = Some(e.orchestrator),
            IpcResponse::SystemState(_) => assert!(!answered, "no push after off"),
            other => panic!("{other:?}"),
        }
    }
    assert!(answered);
    assert_eq!(last, Some(ServiceState::Unknown));
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(reads(&rig), n, "off: no more reads");
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// The reads end with the connection that asked: closing it is enough.
#[tokio::test(start_paused = true)]
async fn closing_the_connection_stops_the_reads() {
    let rig = rig(OWNER_ME, true).await;
    let (mut c, _) = subscribed(&rig).await;
    assert_eq!(
        c.request(IpcRequest::WatchSystemState { on: true }).await,
        Some(IpcResponse::SystemStateWatch { on: true })
    );
    eventually(Duration::from_secs(5), || reads(&rig) == 1).await;
    drop(c);
    tokio::time::sleep(Duration::from_secs(5)).await;
    let n = reads(&rig);
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(reads(&rig), n);
    assert_eq!(rig.health.snapshot().link.label(), "ready");
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Who is signed in is for the signed app only: an unsigned peer's status has no account,
/// whatever the engine knows (same rig, only the peer differs).
#[tokio::test(start_paused = true)]
async fn an_unsigned_peer_sees_no_account() {
    for (signed, known) in [(true, true), (false, false)] {
        let rig = rig(OWNER_ME, signed).await;
        tokio::time::sleep(Duration::from_secs(5)).await;
        let mut c = rig.ipc.as_ref().unwrap().client().await;
        let Some(IpcResponse::Status(s)) = c.request(IpcRequest::Status).await else {
            panic!("no status");
        };
        assert_eq!(s.account.is_some(), known, "signed: {signed}");
        assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
    }
}

#[tokio::test(start_paused = true)]
async fn a_member_and_an_unsigned_peer_are_refused() {
    let rig_member = rig(MEMBER_ME, true).await;
    let (mut c, status) = subscribed(&rig_member).await;
    assert!(!status.account.unwrap().admin);
    assert_eq!(
        c.request(IpcRequest::WatchSystemState { on: true }).await,
        Some(IpcResponse::ActionRefused(ActionRefusal::MissingScope))
    );
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(reads(&rig_member), 0);
    assert!(
        rig_member
            .agent
            .shutdown(Duration::from_secs(5))
            .await
            .clean
    );

    let rig_unsigned = rig(OWNER_ME, false).await;
    let mut c = rig_unsigned.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::WatchSystemState { on: true }).await,
        Some(IpcResponse::Refused {
            reason: "needs the signed Fogar app"
        })
    );
    assert_eq!(reads(&rig_unsigned), 0);
    assert!(
        rig_unsigned
            .agent
            .shutdown(Duration::from_secs(5))
            .await
            .clean
    );
}
