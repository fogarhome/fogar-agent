//! The relay (IPC v24, `GatewayCall`): the signed app asks one operation of the gateway and gets
//! its own answer, in parts that fit a frame.
#![allow(clippy::unwrap_used, clippy::expect_used)]
#![allow(clippy::disallowed_methods)] // the harness drives tokio's paused clock directly

mod common;
use common::*;
use fogar_core::AccountRecord;
use fogar_core::queues::RELAY_IN_FLIGHT;
use fogar_ports::{
    gateway::GatewayAddr,
    gateway_http::{GatewayOp as Op, MAX_LIST_BODY_BYTES},
    ipc::{
        GATEWAY_FILES_BODY_MAX_BYTES, GATEWAY_PART_MAX_BYTES, GatewayFailure as F, GatewayText,
        IpcRequest, IpcResponse, ViewEntry,
    },
    secrets::{SecretKey, SecretStore},
};
use fogar_testkit::{FakeIpcClient, FakeTailnet, MockConfig, ReplyFile, StreamStep};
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
        sub: None,
        body: body.map(|b| GatewayText::new(b.into())),
    }
}

fn with_sub(mut req: IpcRequest, to: Option<&str>) -> IpcRequest {
    if let IpcRequest::GatewayCall { sub, .. } = &mut req {
        *sub = to.map(Into::into);
    }
    req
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
        call(Op::DeviceSay, None, Some(r#"{"text":"hola"}"#)),
        call(Op::Sessions, None, Some("{}")),
    ] {
        assert_eq!(ask(&rig, req.clone()).await, Err(F::Invalid), "{req:?}");
    }
    for (op, id, sub) in [
        (Op::DeviceToolSet, Some("d-1"), None),
        (Op::DeviceToolSet, Some("d-1"), Some("../../users/u-1")),
        (Op::DeviceToolSet, None, Some("tv.on")),
        (Op::DeviceProfileDelete, Some("d-1"), None),
        (Op::DeviceDelete, Some("d-1"), Some("p-1")),
        (Op::Users, None, Some("u-1")),
        (Op::ToolCalls, Some("x"), None),
        (Op::HouseActivity, Some("x"), None),
        (Op::HousePolicySet, None, None),
        (Op::HomeTerms, None, None),
        (Op::HomeTermDelete, Some("home"), None),
        (Op::HomeTermDelete, Some("home"), Some("replacements")),
        (Op::HomeRuleDelete, Some("../home"), Some("7")),
        (Op::Session, None, None),
    ] {
        let req = with_sub(call(op, id, None), sub);
        assert_eq!(ask(&rig, req.clone()).await, Err(F::Invalid), "{req:?}");
    }
    let sent = rig.routes.seen();
    let sent = sent
        .iter()
        .find(|r| r.path.starts_with("/home") || r.path.starts_with("/system"));
    assert!(sent.is_none(), "{sent:?}");
}

/// The second id reaches its place in the route, with the body.
#[tokio::test(start_paused = true)]
async fn a_tool_or_a_profile_of_a_device_goes_by_its_two_ids() {
    let rig = rig().await;
    for (op, method, path, body) in [
        (
            Op::DeviceToolSet,
            "PUT",
            "/home/devices/d-1/tools/k:1",
            Some(r#"{"enabled":false}"#),
        ),
        (
            Op::DeviceProfileSet,
            "PUT",
            "/home/devices/d-1/profiles/k:1",
            Some(r#"{"user_id":null}"#),
        ),
        (
            Op::DeviceProfileDelete,
            "DELETE",
            "/home/devices/d-1/profiles/k:1",
            None,
        ),
    ] {
        rig.routes.set(method, path, 204, "");
        let req = with_sub(call(op, Some("d-1"), body), Some("k:1"));
        assert_eq!(ask(&rig, req).await, Ok((204, String::new())), "{op:?}");
        let sent = rig.routes.seen().pop().unwrap();
        assert_eq!((sent.method.as_str(), sent.path.as_str()), (method, path));
        assert_eq!(sent.body, body.unwrap_or_default().as_bytes(), "{op:?}");
    }
}

fn me(device: &str) -> String {
    format!(
        r#"{{"user":{{"id":"u-1","username":"sito","display_name":"Sito","role":"member"}},
        "scopes":["conversations:read","conversations:write"],"notify_client_id":"{device}"}}"#
    )
}

/// `me_update` moves the notification device: the agent follows at once (the view, and the push
/// audio of its own stream), without asking `/auth/me` again; a refusal changes nothing.
#[tokio::test(start_paused = true)]
async fn choosing_the_notification_device_reaches_the_engine() {
    let rig = rig().await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    let shown = || rig.health.conversation().notify_device;
    let reads = seen(&rig, "GET", "/auth/me");
    let choose = async |status, device| {
        rig.routes.set("PATCH", "/auth/me", status, me(device));
        let body = format!(r#"{{"notify_client_id":"{device}"}}"#);
        let got = ask(&rig, call(Op::MeUpdate, None, Some(&body))).await;
        assert_eq!(got, Ok((status, me(device))));
    };
    let streams = || {
        let all = rig.routes.seen().into_iter();
        all.filter(|r| r.path.starts_with("/events"))
            .map(|r| r.path)
            .collect::<Vec<_>>()
    };
    assert_eq!(shown(), Some(false));
    choose(422, "client-1").await;
    assert_eq!(shown(), Some(false));
    choose(200, "client-1").await;
    assert_eq!(shown(), Some(true));
    eventually(Duration::from_secs(60), || {
        streams().last().is_some_and(|p| p == "/events?audio=1")
    })
    .await;
    choose(422, "otro-mac").await;
    assert_eq!(shown(), Some(true));
    choose(200, "otro-mac").await;
    assert_eq!(shown(), Some(false));
    eventually(Duration::from_secs(60), || {
        streams().last().is_some_and(|p| p == "/events")
    })
    .await;
    assert_eq!(seen(&rig, "GET", "/auth/me"), reads);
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

/// Whatever became of a deletion, the list is read again: only it says how the chat is.
#[tokio::test(start_paused = true)]
async fn asking_to_delete_a_conversation_reads_the_list_again() {
    let rig = rig().await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    let ever = Duration::from_secs(600);
    let path = "/conversations/c-9";
    for (status, wait) in [(204, Duration::ZERO), (503, Duration::ZERO), (204, ever)] {
        let reads = seen(&rig, "GET", "/conversations");
        rig.routes.set_delayed("DELETE", path, status, "", wait);
        let got = ask(&rig, call(Op::ConversationDelete, Some("c-9"), None)).await;
        let want = if wait == ever {
            Err(F::Timeout)
        } else {
            Ok((status, String::new()))
        };
        assert_eq!(got, want);
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(seen(&rig, "GET", "/conversations"), reads + 1);
    }
}

/// A `message_send`, its body in parts as they are asked for, and its answer; the connection
/// goes on.
async fn upload(rig: &Rig, id: &str, body: &str) -> (FakeIpcClient, Result<(u16, String), F>) {
    let mut c = app(rig).await;
    send(&mut c, call(Op::MessageSend, Some(id), None)).await;
    let mut left = body;
    while !left.is_empty() {
        match c.next().await {
            Some(IpcResponse::GatewayNext) => {}
            Some(IpcResponse::GatewayFailed(f)) => return (c, Err(f)),
            other => panic!("{other:?}"),
        }
        let (now, rest) = left.split_at(left.len().min(GATEWAY_PART_MAX_BYTES));
        send(&mut c, body_part(now, rest.is_empty())).await;
        left = rest;
    }
    let got = answer(&mut c).await;
    (c, got)
}

fn body_part(text: &str, last: bool) -> IpcRequest {
    IpcRequest::GatewayBody {
        text: GatewayText::new(text.into()),
        last,
    }
}

fn with_file(data: &str) -> String {
    format!(r#"{{"attachments":[{{"name":"a.txt","mime":"text/plain","data":"{data}"}}]}}"#)
}

/// A message with the most a message may carry reaches the gateway whole, everybody sees it in
/// the chat without its bytes, and those come back as they went up.
#[tokio::test(start_paused = true)]
async fn a_message_with_files_goes_up_and_comes_back() {
    let rig = rig().await;
    rig.hub.seed_conversation("c-1", "Uno");
    let data = "QUJD".repeat(2 * 1024 * 1024);
    let mut chat = app(&rig).await;
    send(&mut chat, IpcRequest::SubscribeConversation).await;
    send(&mut chat, IpcRequest::OpenConversation { id: "c-1".into() }).await;
    let (mut c, got) = upload(&rig, "c-1", &with_file(&data)).await;
    let (status, said) = got.unwrap();
    assert_eq!(status, 202, "{said}");
    let id = said.split('"').nth(3).unwrap().to_owned();
    // The same connection serves the next request.
    assert!(matches!(
        c.request(IpcRequest::Status).await,
        Some(IpcResponse::Status(_))
    ));
    let m = loop {
        let Some(IpcResponse::Conversation(v)) = chat.next().await else {
            continue;
        };
        let sent = v.entries.into_iter().find_map(|e| match e {
            ViewEntry::Message(m) if m.id == id => Some(m),
            _ => None,
        });
        if let Some(m) = sent {
            break m;
        }
    };
    let f = &m.attachments[0];
    assert_eq!(
        (m.text.as_str(), m.mine, m.attachments.len()),
        ("", true, 1)
    );
    assert_eq!(
        (f.index, f.name.as_str(), f.mime.as_str(), f.size),
        (0, "a.txt", "text/plain", 6 * 1024 * 1024)
    );
    let get = |sub: String| with_sub(call(Op::MessageFile, Some("c-1"), None), Some(&sub));
    let got = ask(&rig, get(format!("{id}/0"))).await;
    assert!(got == Ok((200, data)), "not the same file");
    let (status, said) = ask(&rig, get(format!("{id}/1"))).await.unwrap();
    assert!(status == 404 && said.contains("attachment_not_found"));
    for bad in ["m-1", "m-1/x", "/0", "m-1/../0", "m-1/-1"] {
        assert_eq!(ask(&rig, get(bad.into())).await, Err(F::Invalid), "{bad}");
    }
}

/// The bytes of a reply's file, by the message and the index its turn gives; and why not.
#[tokio::test(start_paused = true)]
async fn the_file_of_a_reply_is_asked_like_a_persons() {
    let rig = rig().await;
    rig.hub.seed_conversation("c-1", "Uno");
    rig.hub.set_config(|c| {
        let refused = ReplyFile {
            error: Some("attachment_deleted"),
            ..ReplyFile::pdf("b.pdf", b"")
        };
        c.reply_files = vec![vec![ReplyFile::pdf("a.pdf", b"%PDF-a"), refused]];
    });
    let mut chat = app(&rig).await;
    chat.request(IpcRequest::OpenConversation { id: "c-1".into() })
        .await;
    say(&rig, "el informe").await;
    let files = || {
        let view = rig.health.conversation();
        view.entries.into_iter().find_map(|e| match e {
            ViewEntry::Turn(t) if t.outcome.is_some() => Some(t.files),
            _ => None,
        })
    };
    eventually(Duration::from_secs(10), || files().is_some()).await;
    let files = files().unwrap();
    assert_eq!(files[1].error.as_deref(), Some("attachment_deleted"));
    let mut got = Vec::new();
    for f in &files {
        let sub = format!("{}/{}", f.message_id.as_ref().unwrap(), f.index.unwrap());
        let req = call(Op::MessageFile, Some("c-1"), None);
        got.push(ask(&rig, with_sub(req, Some(&sub))).await.unwrap());
    }
    assert_eq!(got[0], (200, "JVBERi1h".into()), "in base64");
    assert!(got[1].0 == 410 && got[1].1.contains("attachment_deleted"));
}

/// Half a message never leaves, nor one that is too large or not JSON; one goes up at a time;
/// and a call that was refused leaves its connection ready.
#[tokio::test(start_paused = true)]
async fn an_upload_that_cannot_go_on_sends_nothing() {
    let rig = rig().await;
    rig.hub.seed_conversation("c-1", "Uno");
    let path = "/conversations/c-1/messages";
    let mut half = app(&rig).await;
    send(&mut half, call(Op::MessageSend, Some("c-1"), None)).await;
    assert_eq!(half.next().await, Some(IpcResponse::GatewayNext));
    send(&mut half, body_part(r#"{"text":"a"}"#, false)).await;
    let (mut second, got) = upload(&rig, "c-1", r#"{"text":"b"}"#).await;
    assert_eq!(got, Err(F::Busy));
    assert!(matches!(
        second.request(IpcRequest::Status).await,
        Some(IpcResponse::Status(_))
    ));
    drop(half);
    tokio::time::sleep(Duration::from_millis(100)).await;

    assert_eq!(upload(&rig, "c-1", r#"{"text":"#).await.1, Err(F::Invalid));
    let huge = with_file(&"QUJD".repeat(GATEWAY_FILES_BODY_MAX_BYTES / 4));
    assert_eq!(upload(&rig, "c-1", &huge).await.1, Err(F::Invalid));
    let mut empty = app(&rig).await;
    send(&mut empty, call(Op::MessageSend, Some("c-1"), None)).await;
    assert_eq!(empty.next().await, Some(IpcResponse::GatewayNext));
    send(&mut empty, body_part("", false)).await;
    assert_eq!(answer(&mut empty).await, Err(F::Invalid));
    let inline = call(Op::MessageSend, Some("c-1"), Some("{}"));
    assert_eq!(ask(&rig, inline).await, Err(F::Invalid));
    // Silent in the middle: closed as any idle connection.
    let mut mute = app(&rig).await;
    send(&mut mute, call(Op::MessageSend, Some("c-1"), None)).await;
    assert_eq!(mute.next().await, Some(IpcResponse::GatewayNext));
    assert!(mute.next().await.is_none());
    assert_eq!(seen(&rig, "POST", path), 0);
    // With the screens' calls taken, files still go.
    let mut streams = Vec::new();
    for _ in 0..RELAY_IN_FLIGHT {
        let mut c = app(&rig).await;
        send(&mut c, call(Op::HouseStream, None, None)).await;
        assert!(c.next().await.is_some());
        streams.push(c);
    }
    let (_c, got) = upload(&rig, "c-1", &with_file("QUJD")).await;
    assert_eq!(got.unwrap().0, 202);
    assert_eq!(seen(&rig, "POST", path), 1);
}

/// A new chat for files is created without a message, and the list has it at once.
#[tokio::test(start_paused = true)]
async fn a_conversation_created_for_files_is_in_the_list() {
    let rig = rig().await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    let reads = seen(&rig, "GET", "/conversations");
    let (status, said) = ask(&rig, call(Op::ConversationCreate, None, Some("{}")))
        .await
        .unwrap();
    assert_eq!(status, 201);
    // The app opens it at once.
    let id = said.split(r#""id":""#).nth(1).unwrap();
    let id = id.split('"').next().unwrap().to_owned();
    let mut chat = app(&rig).await;
    send(&mut chat, IpcRequest::SubscribeConversation).await;
    send(&mut chat, IpcRequest::OpenConversation { id: id.clone() }).await;
    loop {
        if let Some(IpcResponse::Conversation(v)) = chat.next().await
            && v.id.as_deref() == Some(&*id)
        {
            break;
        }
    }
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(seen(&rig, "GET", "/conversations"), reads + 1);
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
    // The three connections the app always keeps do not use up the relay's places.
    let mut fixed = Vec::new();
    for what in [
        IpcRequest::Subscribe,
        IpcRequest::SubscribeConversation,
        IpcRequest::Status,
    ] {
        let mut c = app(&rig).await;
        assert!(c.request(what).await.is_some());
        fixed.push(c);
    }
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

/// The house stream's script, after a first `: ping`.
fn house(rig: &Rig, then: Vec<StreamStep>) {
    let mut script = vec![StreamStep::Bytes(b": ping\n\n".to_vec())];
    script.extend(then);
    rig.routes.set_stream("GET", "/home/ha/stream", 200, script);
}

async fn open_house(rig: &Rig) -> FakeIpcClient {
    let mut c = app(rig).await;
    send(&mut c, call(Op::HouseStream, None, None)).await;
    assert!(matches!(
        c.next().await,
        Some(IpcResponse::GatewayPart { last: false, .. })
    ));
    c
}

/// A keychain read blocks the agent's only thread for as long as it takes: the relay never makes
/// one, so a slow keychain cannot stop the rest of the IPC because of it.
#[tokio::test(start_paused = true)]
async fn a_call_never_reads_the_keychain() {
    let rig = rig().await;
    house(&rig, vec![StreamStep::HoldOpen]);
    let reads = || rig.secrets.reads.load(std::sync::atomic::Ordering::SeqCst);
    let before = reads();
    assert!(before > 0, "the link did read it");
    assert_eq!(ask(&rig, call(Op::Me, None, None)).await.unwrap().0, 200);
    drop(open_house(&rig).await);
    drop(open_house(&rig).await);
    assert!(matches!(
        app(&rig).await.request(IpcRequest::Status).await,
        Some(IpcResponse::Status(_))
    ));
    assert_eq!(reads(), before);
}

/// The gateway revokes the session: what was in flight ends then, as when signing out.
#[tokio::test(start_paused = true)]
async fn a_revocation_cuts_the_calls_in_flight() {
    let mut rig = rig().await;
    let ever = Duration::from_secs(600);
    let install = "/system/orchestrator/plugin/install";
    rig.routes.set_delayed("POST", install, 200, "{}", ever);
    let ping = || StreamStep::Bytes(b": ping\n\n".to_vec());
    let pings = (0..60).flat_map(|_| [StreamStep::Wait(Duration::from_secs(1)), ping()]);
    house(&rig, pings.collect());
    let mut one = app(&rig).await;
    send(&mut one, call(Op::PluginInstall, None, Some("{}"))).await;
    let mut stream = open_house(&rig).await;
    rig.hub.revoke();
    let ((a, a_at), (b, b_at), signed_out) = tokio::join!(
        async { (answer(&mut one).await, Instant::now()) },
        async { (answer(&mut stream).await, Instant::now()) },
        async {
            wait_state(&mut rig.health, |v| {
                v.state == fogar_core::LinkState::NotPaired
            })
            .await;
            Instant::now()
        }
    );
    assert_eq!((a, b), (Err(F::Offline), Err(F::Offline)));
    assert_eq!((a_at, b_at), (signed_out, signed_out));
}

/// The app is watched all the time a call runs, so what it sends meanwhile is bounded: one
/// request waits, a second one (or any during the stream, which may never end) closes.
#[tokio::test(start_paused = true)]
async fn too_many_requests_meanwhile_close_the_connection() {
    let rig = rig().await;
    house(&rig, vec![StreamStep::HoldOpen]);
    let before = rig.routes.disconnects();
    let mut stream = open_house(&rig).await;
    assert_eq!(stream.request(IpcRequest::Status).await, None);
    eventually(Duration::from_secs(1), || rig.routes.disconnects() > before).await;

    let slow = Duration::from_secs(5);
    rig.routes
        .set_delayed("GET", "/home/roles", 200, "[]", slow);
    let mut c = app(&rig).await;
    let t0 = Instant::now();
    send(&mut c, call(Op::Roles, None, None)).await;
    send(&mut c, IpcRequest::Status).await;
    assert_eq!(c.request(IpcRequest::Status).await, None);
    assert!(t0.elapsed() < slow);
}

/// A stream the gateway refuses says why its answer could not be read, as any other call.
#[tokio::test(start_paused = true)]
async fn a_refused_house_stream_tells_too_slow_from_too_large() {
    let rig = rig().await;
    for (step, want) in [
        (StreamStep::HoldOpen, F::Timeout),
        (StreamStep::Bytes(vec![b' '; 16 * 1024 + 1]), F::TooLarge),
        (StreamStep::Break, F::Offline),
    ] {
        rig.routes
            .set_stream("GET", "/home/ha/stream", 503, vec![step.clone()]);
        let got = ask(&rig, call(Op::HouseStream, None, None)).await;
        assert_eq!(got, Err(want), "{step:?}");
    }
}

/// A stream that is not text, ends inside a character or breaks never ends as if it were whole.
#[tokio::test(start_paused = true)]
async fn a_broken_house_stream_is_never_a_whole_one() {
    let rig = rig().await;
    for step in [
        StreamStep::Bytes(b"data: \xff\n\n".to_vec()),
        StreamStep::Bytes("data: 🔥".as_bytes()[..8].to_vec()),
        StreamStep::Break,
    ] {
        house(&rig, vec![step.clone()]);
        let mut c = open_house(&rig).await;
        assert_eq!(answer(&mut c).await, Err(F::Offline), "{step:?}");
    }
}

#[tokio::test(start_paused = true)]
async fn stopping_the_agent_cuts_the_calls_in_flight() {
    let rig = rig().await;
    house(&rig, vec![StreamStep::HoldOpen]);
    let slow = Duration::from_secs(9);
    rig.routes
        .set_delayed("GET", "/home/users", 200, "{}", slow);
    let mut one = app(&rig).await;
    send(&mut one, call(Op::Users, None, None)).await;
    let mut stream = open_house(&rig).await;
    let t0 = Instant::now();
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    assert!(t0.elapsed() < Duration::from_secs(1), "{:?}", t0.elapsed());
    assert_eq!((one.next().await, stream.next().await), (None, None));
}

/// While the link refuses to send the token, no call of the app sends it either.
#[tokio::test(start_paused = true)]
async fn nothing_goes_out_while_tailscale_does_not_list_the_gateway() {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    b.http_addrs = vec!["100.64.0.20:8004"];
    let there = AccountRecord::new(
        GatewayAddr::parse("100.64.0.20:8004").unwrap(),
        "client-1".into(),
        MockConfig::default().client_key.into(),
    );
    b.secrets
        .put(SecretKey::GatewayAccount, there.encode())
        .unwrap();
    b.tailnet = FakeTailnet::not_running();
    let mut rig = b.start();
    wait_state(&mut rig.health, |v| v.state.label() == "backoff_insecure").await;
    let got = ask(&rig, call(Op::Me, None, None)).await;
    assert_eq!(got, Err(F::Insecure));
    let seen = rig.routes.seen();
    assert!(seen.iter().all(|r| r.path.starts_with("/.well-known")));
}

/// A password, a key or a code goes in clear only to an address that Tailscale lists now (the
/// check of the sign-in); while the link is connected, the rest of the calls do not ask.
#[tokio::test(start_paused = true)]
async fn a_secret_needs_tailscale_to_list_the_gateway() {
    let secrets = [
        call(Op::MyDeviceDelete, Some("c-1"), None),
        call(Op::MyPassword, None, Some("{}")),
        call(Op::UserCreate, None, Some("{}")),
        call(Op::UserPassword, Some("u-1"), Some("{}")),
        call(Op::DeviceCreate, None, Some("{}")),
        call(Op::DeviceRotateKey, Some("d-1"), None),
        call(Op::PairingOpen, None, Some("{}")),
        call(Op::VoiceUpdate, Some("ab12"), Some("{}")),
        call(Op::VoiceVerify, None, Some("{}")),
    ];
    for (tailnet, ok, wait) in [
        (FakeTailnet::with_peers(&["100.64.0.20"]), true, 0),
        (FakeTailnet::with_peers(&["100.64.0.21"]), false, 0),
        (FakeTailnet::not_running(), false, 0),
        (FakeTailnet::unsupported(), false, 0),
        (FakeTailnet::hanging(), false, 2),
    ] {
        let mut b = RigBuilder::fake(MockConfig::default());
        b.with_ipc = true;
        b.http_addrs = vec!["100.64.0.20:8004"];
        let there = AccountRecord::new(
            GatewayAddr::parse("100.64.0.20:8004").unwrap(),
            "client-1".into(),
            MockConfig::default().client_key.into(),
        );
        b.secrets
            .put(SecretKey::GatewayAccount, there.encode())
            .unwrap();
        // The link connects while Tailscale lists the gateway; then it says what the case says.
        b.tailnet = FakeTailnet::with_peers(&["100.64.0.20"]);
        let (asked, now) = (b.tailnet.calls.clone(), b.tailnet.clone());
        let mut rig = b.start();
        wait_ready(&mut rig.health).await;
        now.becomes(&tailnet);
        assert_eq!(ask(&rig, call(Op::Me, None, None)).await.unwrap().0, 200);
        assert_eq!(asked.load(std::sync::atomic::Ordering::SeqCst), 1); // the link's
        for req in &secrets {
            let before = rig.routes.seen().len();
            let t0 = Instant::now();
            let got = ask(&rig, req.clone()).await;
            assert_eq!(t0.elapsed().as_secs(), wait, "{req:?}");
            if ok {
                assert!(got.is_ok(), "{req:?} {got:?}");
            } else {
                assert_eq!(got, Err(F::Insecure), "{req:?}");
                assert_eq!(rig.routes.seen().len(), before, "{req:?} left");
            }
        }
    }
}
