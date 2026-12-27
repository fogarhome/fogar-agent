//! The relay (IPC v24, `GatewayCall`): the signed app asks one operation of the gateway and gets
//! its own answer, in parts that fit a frame.
#![allow(clippy::unwrap_used, clippy::expect_used)]
#![allow(clippy::disallowed_methods)] // the harness drives tokio's paused clock directly

mod common;
use common::*;
use fogar_core::queues::RELAY_IN_FLIGHT;
use fogar_ports::{
    gateway_http::{GatewayOp as Op, MAX_LIST_BODY_BYTES},
    ipc::{GATEWAY_PART_MAX_BYTES, GatewayFailure as F, GatewayText, IpcRequest, IpcResponse},
    secrets::{SecretKey, SecretStore},
};
use fogar_testkit::{FakeIpcClient, MockConfig, StreamStep};
use std::time::Duration;
use tokio::time::Instant;

async fn rig() -> Rig {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    rig
}

fn call(op: Op, id: Option<&str>, body: Option<&str>) -> IpcRequest {
    IpcRequest::GatewayCall {
        op,
        id: id.map(Into::into),
        body: body.map(|b| GatewayText::new(b.into())),
    }
}

async fn app(rig: &Rig) -> FakeIpcClient {
    rig.ipc.as_ref().unwrap().client().await
}

/// The parts joined until `last`, as the app does; `Err` when it failed (what came is discarded).
async fn answer(c: &mut FakeIpcClient) -> Result<(u16, String), F> {
    let (mut joined, mut first) = (String::new(), None);
    loop {
        match c.next().await.expect("the agent closed the connection") {
            IpcResponse::GatewayPart { status, text, last } => {
                assert!(text.as_str().len() <= GATEWAY_PART_MAX_BYTES);
                assert_eq!(*first.get_or_insert(status), status);
                joined.push_str(text.as_str());
                if last {
                    return Ok((status, joined));
                }
            }
            IpcResponse::GatewayFailed(f) => return Err(f),
            other => panic!("{other:?}"),
        }
    }
}

async fn ask(rig: &Rig, req: IpcRequest) -> Result<(u16, String), F> {
    let mut c = app(rig).await;
    c.send_half(&req, true).await;
    c.send_half(&req, false).await;
    answer(&mut c).await
}

async fn send(c: &mut FakeIpcClient, req: IpcRequest) {
    c.send_half(&req, true).await;
    c.send_half(&req, false).await;
}

fn seen(rig: &Rig, method: &str, path: &str) -> usize {
    let seen = rig.routes.seen();
    seen.iter()
        .filter(|r| r.method == method && r.path == path)
        .count()
}

#[tokio::test(start_paused = true)]
async fn reads_writes_and_errors_come_back_as_the_gateway_said_them() {
    let rig = rig().await;
    rig.routes.set("GET", "/home/users", 200, r#"{"users":[]}"#);
    assert_eq!(
        ask(&rig, call(Op::Users, None, None)).await,
        Ok((200, r#"{"users":[]}"#.into()))
    );

    rig.routes
        .set("POST", "/home/users", 201, r#"{"id":"u-9"}"#);
    let body = r#"{"username":"ana","password":"sentinel"}"#;
    assert_eq!(
        ask(&rig, call(Op::UserCreate, None, Some(body))).await,
        Ok((201, r#"{"id":"u-9"}"#.into()))
    );
    let sent = rig.routes.seen().pop().unwrap();
    assert_eq!(
        (sent.path.as_str(), sent.body.as_slice()),
        ("/home/users", body.as_bytes())
    );
    assert_eq!(
        sent.authorization.as_deref(),
        Some(format!("Bearer {}", MockConfig::default().client_key).as_str())
    );

    rig.routes.set("DELETE", "/home/users/u-9", 204, "");
    assert_eq!(
        ask(&rig, call(Op::UserDelete, Some("u-9"), None)).await,
        Ok((204, String::new()))
    );

    let taken = r#"{"detail":{"code":"username_taken"}}"#;
    rig.routes.set("POST", "/home/users", 409, taken);
    assert_eq!(
        ask(&rig, call(Op::UserCreate, None, Some(body))).await,
        Ok((409, taken.into()))
    );

    let voice = call(Op::VoiceUpdate, Some("ab12"), Some("{}"));
    rig.routes.set("PUT", "/system/config/voice", 200, "{}");
    assert_eq!(ask(&rig, voice).await, Ok((200, "{}".into())));
    let sent = rig.routes.seen().pop().unwrap();
    assert_eq!(sent.if_match.as_deref(), Some("\"ab12\""));
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn a_body_larger_than_a_frame_comes_in_parts() {
    let rig = rig().await;
    let mut body = "\"é🔥\\".repeat(MAX_LIST_BODY_BYTES / 8);
    body.truncate(MAX_LIST_BODY_BYTES);
    rig.routes.set("GET", "/home/devices", 200, body.clone());
    let got = ask(&rig, call(Op::Devices, None, None)).await;
    assert!(got == Ok((200, body.clone())), "not the same body");
    body.push(' ');
    rig.routes.set("GET", "/home/devices", 200, body);
    assert_eq!(
        ask(&rig, call(Op::Devices, None, None)).await,
        Err(F::TooLarge)
    );
}

/// Only the signed app, and the development opt-in of `Login` does not extend to it.
#[tokio::test(start_paused = true)]
async fn another_program_is_refused() {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    b.signed_peer = false;
    b.cfg.pair_from_uid_only_peers = true;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    rig.routes.set("GET", "/home/users", 200, "{}");
    for op in [Op::Users, Op::HouseStream] {
        let r = app(&rig).await.request(call(op, None, None)).await;
        assert!(matches!(r, Some(IpcResponse::Refused { .. })), "{r:?}");
    }
    assert_eq!(seen(&rig, "GET", "/home/users"), 0);
}

#[tokio::test(start_paused = true)]
async fn what_the_gateway_could_not_take_never_leaves() {
    let rig = rig().await;
    rig.routes.set("POST", "/home/users", 201, "{}");
    let long = format!("\"{}\"", "a".repeat(16 * 1024));
    for req in [
        call(Op::UserCreate, None, Some("not json")),
        call(Op::UserCreate, None, Some(&long)),
        call(Op::UserCreate, Some("u-1"), Some("{}")),
        call(Op::Users, None, Some("{}")),
        call(Op::UserDelete, None, None),
        call(Op::UserDelete, Some("../devices/d-1"), None),
        call(Op::VoiceUpdate, None, Some("{}")),
    ] {
        assert_eq!(ask(&rig, req.clone()).await, Err(F::Invalid), "{req:?}");
    }
    let sent = rig.routes.seen();
    let sent = sent
        .iter()
        .find(|r| r.path.starts_with("/home") || r.path.starts_with("/system"));
    assert!(sent.is_none(), "{sent:?}");
}

/// Each operation has its own deadline, and a write that got no answer is not sent again.
#[tokio::test(start_paused = true)]
async fn a_slow_gateway_is_a_timeout_and_a_write_goes_out_once() {
    let rig = rig().await;
    let ever = Duration::from_secs(600);
    for (op, method, path, secs) in [
        (Op::UserCreate, "POST", "/home/users", 10),
        (Op::SystemRestart, "POST", "/system/restart", 20),
        (
            Op::PluginInstall,
            "POST",
            "/system/orchestrator/plugin/install",
            60,
        ),
    ] {
        rig.routes.set_delayed(method, path, 201, "{}", ever);
        let t0 = Instant::now();
        assert_eq!(ask(&rig, call(op, None, None)).await, Err(F::Timeout));
        assert_eq!(t0.elapsed().as_secs(), secs, "{op:?}");
        tokio::time::sleep(ever).await;
        assert_eq!(seen(&rig, method, path), 1, "{op:?}");
    }
}

/// A revoked session: the app gets the 401 and the link signs out, as with any other call.
#[tokio::test(start_paused = true)]
async fn a_revoked_account_is_told_and_signed_out() {
    let mut rig = rig().await;
    rig.hub.revoke();
    let (status, body) = ask(&rig, call(Op::Me, None, None)).await.unwrap();
    assert!(
        status == 401 && body.contains("not_authenticated"),
        "{body}"
    );
    wait_state(&mut rig.health, |v| {
        v.state == fogar_core::LinkState::NotPaired
    })
    .await;
    assert!(
        rig.secrets
            .get(SecretKey::GatewayAccount)
            .unwrap()
            .is_none()
    );
    assert_eq!(ask(&rig, call(Op::Me, None, None)).await, Err(F::Offline));
}

/// What one person asked never reaches the connection after they signed out: neither an answer
/// on its way nor the rest of a stream.
#[tokio::test(start_paused = true)]
async fn signing_out_cuts_the_calls_in_flight() {
    let rig = rig().await;
    let slow = Duration::from_secs(5);
    rig.routes
        .set_delayed("GET", "/home/users", 200, "{}", slow);
    rig.routes.set_stream(
        "GET",
        "/home/ha/stream",
        200,
        vec![
            StreamStep::Bytes(b"event: status\n\n".to_vec()),
            StreamStep::HoldOpen,
        ],
    );
    let (mut one, mut stream) = (app(&rig).await, app(&rig).await);
    send(&mut one, call(Op::Users, None, None)).await;
    send(&mut stream, call(Op::HouseStream, None, None)).await;
    let first = stream.next().await;
    assert!(
        matches!(&first, Some(IpcResponse::GatewayPart { status: 200, text, last: false })
            if text.as_str() == "event: status\n\n"),
        "{first:?}"
    );
    let out = app(&rig).await.request(IpcRequest::Logout).await;
    assert!(matches!(out, Some(IpcResponse::LoggedOut { .. })));
    let t0 = Instant::now();
    assert_eq!(answer(&mut one).await, Err(F::Offline));
    assert_eq!(answer(&mut stream).await, Err(F::Offline));
    assert_eq!(t0.elapsed(), Duration::ZERO);
}

/// The same between two parts of an answer that had already arrived whole.
#[tokio::test(start_paused = true)]
async fn signing_out_between_two_parts_discards_the_rest() {
    let rig = rig().await;
    // More parts than the fake connection holds unread (8): the agent waits in the ninth.
    let body = "a".repeat(10 * GATEWAY_PART_MAX_BYTES);
    rig.routes.set("GET", "/home/users", 200, body);
    let mut c = app(&rig).await;
    send(&mut c, call(Op::Users, None, None)).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    let out = app(&rig).await.request(IpcRequest::Logout).await;
    assert!(matches!(out, Some(IpcResponse::LoggedOut { .. })));
    assert_eq!(answer(&mut c).await, Err(F::Offline));
}

#[tokio::test(start_paused = true)]
async fn the_house_stream_passes_bytes_as_they_come_until_the_gateway_ends_it() {
    let rig = rig().await;
    let sse = "event: snapshot\ndata: {\"n\":\"salón 🔥\"}\n\n: ping\n\n";
    // Cut inside the four bytes of the emoji.
    let at = sse.find('🔥').unwrap() + 2;
    let big = format!("data: {}\n\n", "x".repeat(2 * 1024 * 1024));
    rig.routes.set_stream(
        "GET",
        "/home/ha/stream",
        200,
        vec![
            StreamStep::Bytes(sse.as_bytes()[..at].to_vec()),
            StreamStep::Wait(Duration::from_secs(39)),
            StreamStep::Bytes(sse.as_bytes()[at..].to_vec()),
            StreamStep::Bytes(big.clone().into_bytes()),
        ],
    );
    let got = ask(&rig, call(Op::HouseStream, None, None)).await;
    assert!(
        got == Ok((200, format!("{sse}{big}"))),
        "not the same bytes"
    );

    // An error of the gateway is an answer like any other.
    let no = r#"{"detail":"missing_permission"}"#;
    rig.routes.set_stream(
        "GET",
        "/home/ha/stream",
        403,
        vec![StreamStep::Bytes(no.into())],
    );
    assert_eq!(
        ask(&rig, call(Op::HouseStream, None, None)).await,
        Ok((403, no.into()))
    );
}

#[tokio::test(start_paused = true)]
async fn a_silent_house_stream_is_cut() {
    let rig = rig().await;
    rig.routes.set_stream(
        "GET",
        "/home/ha/stream",
        200,
        vec![
            StreamStep::Bytes(b": ping\n\n".to_vec()),
            StreamStep::HoldOpen,
        ],
    );
    let t0 = Instant::now();
    assert_eq!(
        ask(&rig, call(Op::HouseStream, None, None)).await,
        Err(F::Timeout)
    );
    assert_eq!(t0.elapsed().as_secs(), 40);
}

/// The app closing its connection closes the gateway's at once, and frees the place.
#[tokio::test(start_paused = true)]
async fn the_app_leaving_cuts_the_stream() {
    let rig = rig().await;
    rig.routes.set_stream(
        "GET",
        "/home/ha/stream",
        200,
        vec![
            StreamStep::Bytes(b": ping\n\n".to_vec()),
            StreamStep::HoldOpen,
        ],
    );
    let mut streams = Vec::new();
    for _ in 0..RELAY_IN_FLIGHT {
        let mut c = app(&rig).await;
        send(&mut c, call(Op::HouseStream, None, None)).await;
        assert!(matches!(
            c.next().await,
            Some(IpcResponse::GatewayPart { .. })
        ));
        streams.push(c);
    }
    // One more is refused at once; the conversation's own calls are not touched.
    assert_eq!(ask(&rig, call(Op::Me, None, None)).await, Err(F::Busy));
    assert!(matches!(
        app(&rig).await.request(IpcRequest::Status).await,
        Some(IpcResponse::Status(_))
    ));
    say(&rig, "hola").await;

    let (before, t0) = (rig.routes.disconnects(), Instant::now());
    drop(streams.pop());
    eventually(Duration::from_secs(1), || rig.routes.disconnects() > before).await;
    assert!(t0.elapsed() < Duration::from_millis(50));
    assert_eq!(ask(&rig, call(Op::Me, None, None)).await.unwrap().0, 200);
}

/// A request sent while a call runs is answered after it, on the same connection.
#[tokio::test(start_paused = true)]
async fn a_request_sent_meanwhile_waits_its_turn() {
    let rig = rig().await;
    let slow = Duration::from_secs(2);
    rig.routes
        .set_delayed("GET", "/home/roles", 200, "[]", slow);
    let mut c = app(&rig).await;
    send(&mut c, call(Op::Roles, None, None)).await;
    send(&mut c, IpcRequest::Status).await;
    assert_eq!(answer(&mut c).await, Ok((200, "[]".into())));
    assert!(matches!(c.next().await, Some(IpcResponse::Status(_))));
}

#[tokio::test(start_paused = true)]
async fn the_status_says_what_the_person_may_do() {
    let mut rig = rig().await;
    rig.health.wait_link(|_| true).await;
    let mut c = app(&rig).await;
    let account = within(Duration::from_secs(5), async {
        loop {
            match c.request(IpcRequest::Status).await {
                Some(IpcResponse::Status(s)) if s.account.is_some() => break s.account.unwrap(),
                _ => tokio::time::sleep(Duration::from_millis(10)).await,
            }
        }
    })
    .await;
    assert_eq!(account.permissions, ["house.view", "chat"]);
}
