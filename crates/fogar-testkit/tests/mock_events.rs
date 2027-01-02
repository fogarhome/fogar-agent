//! The `/events` hub: a stateful fake chat gateway (client-protocol §5, §14, §16 at the pinned
//! commit), served in memory (paused time) and over a real socket.
#![allow(clippy::unwrap_used, clippy::expect_used)]

use fogar_ports::gateway_http::{GatewayHttp, HttpCall, PathId, ResponseBody};
use fogar_proto::account::ApiError;
use fogar_proto::approvals::{AnswerApproval, ApprovalAnswered, decode_approvals};
use fogar_proto::automations::{decode_automations, decode_notices};
use fogar_proto::events::{
    ApprovalDecision, ApprovalEv, ApprovalKind, ApprovalResolvedEv, ApprovalRisk, Event,
    decode_event,
};
use fogar_proto::sse::{SseItem, SseReader};
use fogar_testkit::gateway::{APPROVALS_MAX, Planted};
use fogar_testkit::{EventsHub, FakeGatewayHttp, HttpRoutes, MockHttpServer, Scope};
use secrecy::SecretString;
use secrecy::zeroize::Zeroizing;
use serde_json::{Value, json};
use std::time::Duration;
use tokio::time::Instant;

fn token() -> SecretString {
    SecretString::from("tok".to_owned())
}

fn rig() -> (EventsHub, FakeGatewayHttp) {
    let hub = EventsHub::new();
    let routes = HttpRoutes::fogar();
    hub.install(&routes);
    (hub, FakeGatewayHttp::new(routes))
}

fn id(s: &str) -> PathId {
    PathId::new(s).unwrap()
}

/// One decoded SSE item: `(id, json)` or `None` for a comment.
type Item = Option<(Option<String>, Value)>;
type Ev = (Option<String>, Value);

struct Client<'a> {
    http: &'a FakeGatewayHttp,
    body: <FakeGatewayHttp as GatewayHttp>::Body,
    reader: SseReader,
    started: Instant,
}

async fn open_with<'a>(http: &'a FakeGatewayHttp, audio: bool, last: Option<&str>) -> Client<'a> {
    let r = http
        .open_stream(
            &http.addr(),
            &HttpCall::Events { audio },
            &token(),
            last,
            None,
        )
        .await
        .unwrap();
    assert_eq!(r.status, 200);
    Client {
        http,
        body: r.body,
        reader: SseReader::new(),
        started: Instant::now(),
    }
}

async fn open<'a>(http: &'a FakeGatewayHttp, last: Option<&str>) -> Client<'a> {
    open_with(http, false, last).await
}

impl Client<'_> {
    /// The next batch of items; `None` at EOF.
    async fn next(&mut self) -> Option<Vec<Item>> {
        let chunk = self.body.chunk().await.unwrap()?;
        let mut out = Vec::new();
        self.reader.feed(&chunk, &mut |it| match it {
            SseItem::Event { id, data } => out.push(Some((
                id.map(str::to_owned),
                serde_json::from_str(data).unwrap(),
            ))),
            SseItem::Comment => out.push(None),
            other => panic!("unexpected {other:?}"),
        });
        Some(out)
    }
    /// Reads until `n` events (comments skipped); returns them.
    async fn events(&mut self, n: usize) -> Vec<Ev> {
        let mut got = Vec::new();
        while got.len() < n {
            let batch = self.next().await.expect("stream ended early");
            got.extend(batch.into_iter().flatten());
        }
        got
    }
    async fn until_type(&mut self, ty: &str) -> Vec<Ev> {
        let mut got = Vec::new();
        loop {
            let batch = self.next().await.expect("stream ended early");
            for e in batch.into_iter().flatten() {
                let done = e.1["type"] == ty;
                got.push(e);
                if done {
                    return got;
                }
            }
        }
    }
    async fn post(&self, call: HttpCall, body: Value) -> (u16, Value) {
        call_json(self.http, call, Some(body)).await
    }
}

async fn call_json(http: &FakeGatewayHttp, call: HttpCall, body: Option<Value>) -> (u16, Value) {
    let b = body.map(|v| Zeroizing::new(serde_json::to_vec(&v).unwrap()));
    let r = http
        .request(&http.addr(), &call, Some(&token()), b)
        .await
        .unwrap();
    let v = if r.body.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&r.body).unwrap()
    };
    (r.status, v)
}

fn post_msg(conv: &str) -> HttpCall {
    HttpCall::PostMessage { id: id(conv) }
}

fn types(evs: &[Ev]) -> Vec<&str> {
    evs.iter().map(|e| e.1["type"].as_str().unwrap()).collect()
}

fn num(e: &Ev) -> u64 {
    e.0.as_ref().unwrap().parse().unwrap()
}

#[tokio::test(start_paused = true)]
async fn post_message_produces_message_and_turn() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "Hola");
    hub.set_reply(&["uno ", "dos"], Duration::from_millis(10));
    let mut c = open(&http, None).await;
    let ready = c.events(1).await;
    assert_eq!(ready[0].1["type"], "ready");
    assert_eq!(ready[0].1["protocol"], 5);
    assert!(ready[0].0.is_some(), "a fresh stream's ready carries an id");

    let (st, body) = c.post(post_msg("c1"), json!({"text": "hola"})).await;
    assert_eq!(st, 202);
    let mid = body["message_id"].as_str().unwrap().to_owned();

    let evs = c.until_type("turn_end").await;
    assert_eq!(
        types(&evs),
        ["message", "turn_start", "token", "token", "turn_end"]
    );
    assert_eq!(evs[0].1["id"], json!(mid));
    assert_eq!(evs[0].1["state"], "delivered");
    assert_eq!(evs[0].1["from"]["self"], true);
    assert_eq!(evs[0].1["conversation"], "c1");
    assert_eq!(evs[1].1["origin"], "user");
    assert_eq!(evs[1].1["by"]["self"], true);
    assert_eq!(evs[4].1["reason"], "done");
    let ids: Vec<u64> = evs.iter().map(num).collect();
    assert!(ids.windows(2).all(|w| w[0] < w[1]), "ids only go up");
    assert!(
        ids.windows(2).any(|w| w[1] - w[0] > 1),
        "ids are not contiguous: a client cannot assume +1"
    );
    // The reply is in history under ids of its own.
    let (_, h) = call_json(
        &http,
        HttpCall::GetMessages {
            id: id("c1"),
            before: None,
            limit: 50,
        },
        None,
    )
    .await;
    assert_eq!(h["messages"].as_array().unwrap().len(), 2);
    assert_eq!(h["messages"][1]["role"], "assistant");
    assert_eq!(h["messages"][1]["text"], "uno dos");
    assert_ne!(h["messages"][0]["id"], json!(mid));
}

#[tokio::test(start_paused = true)]
async fn pending_then_delivered_with_a_turn_running() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "Hola");
    hub.set_reply(&["a"], Duration::from_secs(1));
    let mut c = open(&http, None).await;
    c.events(1).await;
    c.post(post_msg("c1"), json!({"text": "uno"})).await;
    c.events(2).await; // message delivered + turn_start
    let (_, second) = c.post(post_msg("c1"), json!({"text": "dos"})).await;
    let second = second["message_id"].as_str().unwrap().to_owned();
    let pend = c.events(1).await;
    assert_eq!(pend[0].1["state"], "pending");
    assert_eq!(pend[0].1["id"], json!(second));
    // GET shows it pending, with the turn in flight and `as_of`.
    let (_, live) = call_json(
        &http,
        HttpCall::GetConversation {
            id: id("c1"),
            messages: None,
        },
        None,
    )
    .await;
    assert_eq!(live["pending"][0]["id"], json!(second));
    assert_eq!(live["turn"]["type"], "turn_start");
    assert!(live["as_of"].as_u64().unwrap() > 0);
    // Then: token, turn_end, message delivered, turn_start.
    let rest = c.until_type("turn_start").await;
    assert_eq!(types(&rest), ["token", "turn_end", "message", "turn_start"]);
    assert_eq!(rest[2].1["state"], "delivered");
    assert_eq!(rest[2].1["id"], json!(second));
    // Withdrawing what is no longer pending is 404 not_pending.
    let (st, b) = call_json(
        &http,
        HttpCall::Withdraw {
            id: id("c1"),
            message: id(&second),
        },
        None,
    )
    .await;
    assert_eq!((st, &b["detail"]), (404, &json!("not_pending")));
}

#[tokio::test(start_paused = true)]
async fn withdraw_and_cancel() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    hub.set_reply(&["a", "b", "c"], Duration::from_secs(1));
    let mut c = open(&http, None).await;
    c.events(1).await;
    c.post(post_msg("c1"), json!({"text": "uno"})).await;
    let (_, p) = c.post(post_msg("c1"), json!({"text": "dos"})).await;
    let p = p["message_id"].as_str().unwrap().to_owned();
    c.until_type("turn_start").await;
    c.events(1).await; // pending
    let (st, _) = call_json(
        &http,
        HttpCall::Withdraw {
            id: id("c1"),
            message: id(&p),
        },
        None,
    )
    .await;
    assert_eq!(st, 204);
    let w = c.events(1).await;
    assert_eq!(w[0].1["state"], "withdrawn");
    let (_, r) = call_json(&http, HttpCall::Cancel { id: id("c1") }, None).await;
    assert_eq!(r["cancelled"], true);
    let end = c.until_type("turn_end").await;
    assert_eq!(end.last().unwrap().1["reason"], "cancelled");
    let (_, r) = call_json(&http, HttpCall::Cancel { id: id("c1") }, None).await;
    assert_eq!(r["cancelled"], false);
}

#[tokio::test(start_paused = true)]
async fn reconnect_with_last_event_id_gets_exactly_the_missed_events() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    hub.set_reply(&["a", "b"], Duration::from_millis(10));
    let mut c = open(&http, None).await;
    c.events(1).await;
    hub.other_device_send("c1", "uno");
    let seen = c.until_type("turn_end").await;
    let last = seen.last().unwrap().0.clone().unwrap();
    hub.drop_streams();
    assert!(c.next().await.is_none(), "dropped streams end");
    // Events while no stream is open are kept for the device.
    hub.other_device_send("c1", "dos");
    tokio::time::sleep(Duration::from_secs(1)).await;
    let mut c2 = open(&http, Some(&last)).await;
    let got = c2.events(1 + 5).await; // ready + message, turn_start, 2 tokens, turn_end
    assert_eq!(got[0].1["type"], "ready");
    assert!(got[0].0.is_none(), "a resumed ready carries no id");
    assert!(
        got[1..]
            .iter()
            .all(|e| num(e) > last.parse::<u64>().unwrap())
    );
    assert_eq!(got[1].1["text"], "dos");
    assert_eq!(got[1].1["from"]["self"], false);
    assert_eq!(got[5].1["type"], "turn_end");
    // Nothing is replayed twice: resuming from the newest id gets only `ready`.
    let newest = got[5].0.clone().unwrap();
    drop(c2);
    let mut c3 = open(&http, Some(&newest)).await;
    assert_eq!(types(&c3.events(1).await), ["ready"]);
    let more = tokio::time::timeout(Duration::from_secs(1), c3.next()).await;
    assert!(more.is_err(), "nothing but `ready` was missed");
    assert_eq!(hub.subscribers(), 1);
}

#[tokio::test(start_paused = true)]
async fn unknown_last_event_id_gets_resync() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    for last in ["1", "garbage", "99999999999999999"] {
        let mut c = open(&http, Some(last)).await;
        let got = c.events(2).await;
        assert_eq!(types(&got), ["ready", "resync"], "last-event-id {last}");
        assert!(got[0].0.is_some(), "both carry the current id");
        assert_eq!(got[0].0, got[1].0);
    }
    // forget_buffer: a once-valid id falls out.
    let mut c = open(&http, None).await;
    let last = c.events(1).await[0].0.clone().unwrap();
    hub.other_device_send("c1", "x");
    hub.forget_buffer();
    let mut c2 = open(&http, Some(&last)).await;
    assert_eq!(c2.events(2).await[1].1["type"], "resync");
}

#[tokio::test(start_paused = true)]
async fn a_long_gap_loses_the_buffer_and_revoking_cuts_streams() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    let mut c = open(&http, None).await;
    let last = c.events(1).await[0].0.clone().unwrap();
    hub.other_device_send("c1", "uno");
    drop(c);
    // Within RESUME_S (120 s) the device still resumes.
    tokio::time::sleep(Duration::from_secs(100)).await;
    let mut c = open(&http, Some(&last)).await;
    assert_ne!(types(&c.events(2).await)[1], "resync");
    drop(c);
    // Past it, the device is closed: `resync`.
    tokio::time::sleep(Duration::from_secs(121)).await;
    let mut c = open(&http, Some(&last)).await;
    assert_eq!(types(&c.events(2).await), ["ready", "resync"]);
    // Revoking cuts the open stream (`close_device`).
    hub.revoke();
    assert!(c.next().await.is_none());
    assert_eq!(hub.subscribers(), 0);
}

#[tokio::test(start_paused = true)]
async fn stop_before_the_turn_starts_withdraws_the_message() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    let mut c = open(&http, None).await;
    c.events(1).await;
    let (_, m) = c.post(post_msg("c1"), json!({"text": "uno"})).await;
    let mid = m["message_id"].clone();
    let sent = c.events(1).await;
    assert_eq!(sent[0].1["state"], "delivered");
    // Delivered but not started: stop withdraws it, with no turn events.
    let (_, r) = call_json(&http, HttpCall::Cancel { id: id("c1") }, None).await;
    assert_eq!(r["cancelled"], true);
    let w = c.events(1).await;
    assert_eq!(
        (&w[0].1["type"], &w[0].1["state"]),
        (&json!("message"), &json!("withdrawn"))
    );
    assert_eq!(w[0].1["id"], mid);
    let quiet = tokio::time::timeout(Duration::from_secs(10), c.next()).await;
    assert!(quiet.is_err(), "no turn_start / turn_end follows");
    let (_, live) = call_json(
        &http,
        HttpCall::GetConversation {
            id: id("c1"),
            messages: None,
        },
        None,
    )
    .await;
    assert!(live["turn"].is_null());
    assert_eq!(live["turn_count"], 0);
    let (_, r) = call_json(&http, HttpCall::Cancel { id: id("c1") }, None).await;
    assert_eq!(r["cancelled"], false);
}

#[tokio::test(start_paused = true)]
async fn list_order_changes_when_the_turn_starts() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "uno");
    hub.seed_conversation("c2", "dos");
    hub.set_reply(&["a"], Duration::from_secs(5));
    let mut c = open(&http, None).await;
    c.events(1).await;
    c.post(post_msg("c1"), json!({"text": "hola"})).await;
    let (_, l) = call_json(&http, HttpCall::ListConversations, None).await;
    assert_eq!(l[0]["id"], "c2", "nothing has talked yet");
    c.until_type("turn_start").await;
    // The turn is still running (5 s before its first token).
    let (_, l) = call_json(&http, HttpCall::ListConversations, None).await;
    assert_eq!(l[0]["id"], "c1");
    assert!(l[0]["last_turn_at"].is_string() && l[1]["last_turn_at"].is_null());
    assert_eq!(l[0]["turn_count"], 1);
    // `last_turn_at` is orderable: a second conversation talking later sorts after it.
    hub.push("c2", "x", false);
    let (_, l2) = call_json(&http, HttpCall::ListConversations, None).await;
    assert!(l2[0]["last_turn_at"].as_str() > l2[1]["last_turn_at"].as_str());
}

#[tokio::test(start_paused = true)]
async fn rotation_ends_at_the_deadline_under_a_backlog() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    let mut c = open(&http, None).await;
    for _ in 0..5 {
        hub.push("c1", "x", false);
    }
    tokio::time::sleep(Duration::from_secs(26)).await;
    let mut seen = Vec::new();
    while let Some(b) = c.next().await {
        seen.extend(b.into_iter().flatten().map(|e| e.1["type"].clone()));
    }
    assert_eq!(
        seen,
        [json!("ready")],
        "the backlog waits for the next stream"
    );
    let mut c2 = open(&http, None).await;
    assert_eq!(c2.events(1).await[0].1["type"], "ready");
}

#[tokio::test(start_paused = true)]
async fn pings_and_rotation() {
    let (hub, http) = rig();
    let mut c = open(&http, None).await;
    c.events(1).await;
    let mut pings = 0;
    while let Some(batch) = c.next().await {
        pings += batch.iter().filter(|i| i.is_none()).count();
    }
    // The gateway pings at 15 s and, its wait timing out at 25 s, once more before it ends.
    assert_eq!(pings, 2, "`: ping` at 15 s and at 25 s");
    let took = c.started.elapsed();
    assert!(
        took >= Duration::from_secs(25) && took < Duration::from_secs(26),
        "{took:?}"
    );
    drop(c);
    assert_eq!(hub.subscribers(), 0, "dropping the stream unsubscribes");
}

#[tokio::test(start_paused = true)]
async fn silent_stream_sends_nothing_and_never_ends() {
    let (hub, http) = rig();
    let mut c = open(&http, None).await;
    c.events(1).await;
    hub.go_silent();
    let r = tokio::time::timeout(Duration::from_secs(300), c.next()).await;
    assert!(r.is_err(), "no byte and no EOF while silent");
    // A new stream is healthy again.
    let mut c2 = open(&http, None).await;
    assert_eq!(c2.events(1).await[0].1["type"], "ready");
}

/// §10 / `channel.py` 2c.3: a push's audio goes only to the notification device's session, and
/// only to a stream that asked for it (`?audio=1`); the text goes to every stream.
#[tokio::test(start_paused = true)]
async fn audio_only_to_audio_streams() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    let mut text = open(&http, None).await;
    let mut audio = open_with(&http, true, None).await;
    text.events(1).await;
    audio.events(1).await;
    let audios = |evs: &[Ev]| evs.iter().filter(|e| e.1["type"] == "audio").count();
    // Not the notification device: no audio anywhere, even on `?audio=1`.
    hub.push("c1", "ding", true);
    assert_eq!(audios(&audio.until_type("turn_end").await), 0);
    assert_eq!(audios(&text.until_type("turn_end").await), 0);
    // This device chosen (`PATCH /auth/me`): only the audio stream gets it.
    let (st, _) = call_json(
        &http,
        HttpCall::UpdateMe,
        Some(json!({"notify_client_id": "dev-mac"})),
    )
    .await;
    assert_eq!(st, 200);
    hub.push("c1", "dong", true);
    let t = text.until_type("turn_end").await;
    let a = audio.until_type("turn_end").await;
    assert_eq!(audios(&t), 0);
    let au: Vec<_> = a.iter().filter(|e| e.1["type"] == "audio").collect();
    assert_eq!(au.len(), 1);
    assert!(au[0].0.is_none(), "audio has no id");
    assert_eq!(t[0].1["origin"], "push");
    assert!(t[0].1["by"].is_null());
    // Another device chosen elsewhere: none again.
    hub.set_notify_device(Some("dev-phone"));
    hub.push("c1", "dang", true);
    assert_eq!(audios(&audio.until_type("turn_end").await), 0);
}

/// `channel.py` `send_user_message(interrupt=True)` -> `_interrupt` -> `cancel("interrupted")`
/// ends the running turn synchronously BEFORE `_chat_send`: `turn_end{interrupted}`, then my
/// `message` (`delivered`: nothing ahead), then my turn. The queue is left as it is.
#[tokio::test(start_paused = true)]
async fn interrupt_ends_the_turn_interrupted_then_runs_mine() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    hub.set_reply(&["a", "b", "c"], Duration::from_secs(1));
    let mut c = open(&http, None).await;
    c.events(1).await;
    c.post(post_msg("c1"), json!({"text": "uno"})).await;
    let first = c.until_type("token").await;
    let first_turn = first[1].1["turn_id"].clone();
    let (st, b) = c
        .post(post_msg("c1"), json!({"text": "ya", "interrupt": true}))
        .await;
    assert_eq!(st, 202);
    let mine = b["message_id"].clone();
    let mut evs = c.until_type("turn_end").await; // the interrupted one
    evs.extend(c.until_type("turn_end").await); // mine
    assert_eq!(
        types(&evs),
        [
            "turn_end",
            "message",
            "turn_start",
            "token",
            "token",
            "token",
            "turn_end"
        ]
    );
    assert_eq!(evs[0].1["turn_id"], first_turn);
    assert_eq!(evs[0].1["reason"], "interrupted");
    assert_eq!(
        (&evs[1].1["id"], &evs[1].1["state"]),
        (&mine, &json!("delivered"))
    );
    assert_eq!(evs[6].1["reason"], "done");
    // Nothing left running: the interrupted run's remaining tokens never come.
    let (_, live) = call_json(
        &http,
        HttpCall::GetConversation {
            id: id("c1"),
            messages: None,
        },
        None,
    )
    .await;
    assert!(live["turn"].is_null());

    // With a pending message queued, the queue stays as it is: mine goes behind it.
    c.post(post_msg("c1"), json!({"text": "dos"})).await;
    c.until_type("turn_start").await;
    let (_, p) = c.post(post_msg("c1"), json!({"text": "tres"})).await;
    c.events(1).await; // tres pending
    let (_, m) = c
        .post(post_msg("c1"), json!({"text": "cuatro", "interrupt": true}))
        .await;
    let evs = c.events(2).await;
    assert_eq!(types(&evs), ["turn_end", "message"]);
    assert_eq!(evs[0].1["reason"], "interrupted");
    assert_eq!(
        (&evs[1].1["id"], &evs[1].1["state"]),
        (&m["message_id"], &json!("pending"))
    );
    let next = c.until_type("turn_start").await;
    assert_eq!(types(&next), ["message", "turn_start"]);
    assert_eq!(next[0].1["id"], p["message_id"], "tres runs first");

    // No turn open: the head run that has not started yet is withdrawn (`cancel_head`).
    c.until_type("turn_end").await; // tres
    c.until_type("turn_start").await; // cuatro
    c.until_type("turn_end").await;
    let (_, h) = c.post(post_msg("c1"), json!({"text": "cinco"})).await;
    let (_, n) = c
        .post(post_msg("c1"), json!({"text": "seis", "interrupt": true}))
        .await;
    let evs = c.events(3).await;
    assert_eq!(types(&evs), ["message", "message", "message"]);
    assert_eq!(
        (&evs[0].1["id"], &evs[0].1["state"]),
        (&h["message_id"], &json!("delivered"))
    );
    assert_eq!(
        (&evs[1].1["id"], &evs[1].1["state"]),
        (&h["message_id"], &json!("withdrawn"))
    );
    assert_eq!(
        (&evs[2].1["id"], &evs[2].1["state"]),
        (&n["message_id"], &json!("delivered"))
    );
    let last = c.until_type("turn_end").await;
    assert_eq!(types(&last)[0], "turn_start");
    assert_eq!(last.last().unwrap().1["reason"], "done");
    // The body is closed (`extra="forbid"`) and `interrupt` is pydantic's lax `bool` (T1-L3):
    // what it cannot read as a bool is a 422; "yes", "off", 0 and 1 are bools there.
    for bad in [
        json!({"text": "x", "interrupt": "quizá"}),
        json!({"text": "x", "interrupt": 2}),
        json!({"text": "x", "interrupt": null}),
        json!({"text": "x", "steer": true}),
    ] {
        let (st, _) = c.post(post_msg("c1"), bad).await;
        assert_eq!(st, 422);
    }
    for lax in [
        json!({"text": "x", "interrupt": "off"}),
        json!({"text": "x", "interrupt": 0}),
    ] {
        let (st, _) = c.post(post_msg("c1"), lax).await;
        assert_eq!(st, 202);
    }
}

/// `channel.withdraw`: a pending message goes «lo envíe quien lo envíe».
#[tokio::test(start_paused = true)]
async fn withdraw_another_devices_pending() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    hub.set_reply(&["a"], Duration::from_secs(1));
    let mut c = open(&http, None).await;
    c.events(1).await;
    c.post(post_msg("c1"), json!({"text": "uno"})).await;
    c.until_type("turn_start").await;
    let theirs = hub.other_device_send("c1", "de la cocina");
    let p = c.events(1).await;
    assert_eq!(
        (&p[0].1["state"], &p[0].1["from"]["self"]),
        (&json!("pending"), &json!(false))
    );
    let withdraw = HttpCall::Withdraw {
        id: id("c1"),
        message: id(&theirs),
    };
    let (st, _) = call_json(&http, withdraw.clone(), None).await;
    assert_eq!(st, 204);
    let w = c.events(1).await;
    assert_eq!(
        (&w[0].1["id"], &w[0].1["state"]),
        (&json!(theirs), &json!("withdrawn"))
    );
    // Again: no longer pending.
    let (st, b) = call_json(&http, withdraw, None).await;
    assert_eq!((st, &b["detail"]), (404, &json!("not_pending")));
}

/// `GET /conversations/agents` and `resolve_agent` on create: the requested agent lower-cased;
/// not in the allowed list -> `422 agent_not_permitted` (also the default); not in the roster ->
/// `422 agent_not_available`; a malformed name is FastAPI's 422.
#[tokio::test(start_paused = true)]
async fn agents_and_bad_agent_422() {
    let (hub, http) = rig();
    let create = |body: Value| call_json(&http, HttpCall::CreateConversation, Some(body));
    let (st, a) = call_json(&http, HttpCall::ListAgents, None).await;
    assert_eq!(
        (st, a),
        (200, json!({"agents": ["main"], "default": "main"}))
    );
    hub.set_agents(&["main", "cocina", "salon"], "cocina");
    let (_, a) = call_json(&http, HttpCall::ListAgents, None).await;
    assert_eq!(
        a,
        json!({"agents": ["main", "cocina", "salon"], "default": "cocina"})
    );
    let (st, c) = create(json!({"agent": " Salon "})).await;
    assert_eq!((st, &c["agent"]), (201, &json!("salon")));
    let (st, c) = create(json!({})).await;
    assert_eq!((st, &c["agent"]), (201, &json!("cocina")), "the default");
    let (st, e) = create(json!({"agent": "garaje"})).await;
    assert_eq!((st, &e["detail"]), (422, &json!("agent_not_available")));
    for bad in ["", "-x", "con espacio"] {
        let (st, e) = create(json!({"agent": bad})).await;
        assert_eq!(st, 422, "{bad:?}");
        assert!(e["detail"].is_array(), "a validation error, not a code");
    }
    // The device may use only some: the list shrinks, the default may be gone.
    hub.set_allowed_agents(Some(&["main", "salon"]));
    let (_, a) = call_json(&http, HttpCall::ListAgents, None).await;
    assert_eq!(a, json!({"agents": ["main", "salon"], "default": null}));
    let (st, e) = create(json!({"agent": "cocina"})).await;
    assert_eq!((st, &e["detail"]), (422, &json!("agent_not_permitted")));
    let (st, e) = create(json!({"message": "hola"})).await;
    assert_eq!((st, &e["detail"]), (422, &json!("agent_not_permitted")));
    let (st, _) = create(json!({"agent": "main", "message": "hola"})).await;
    assert_eq!(st, 201);
}

/// `GET /auth/me` / `PATCH /auth/me {notify_client_id}`: only this person's device (else
/// `422 invalid_notify_device`), `null` clears, an absent key changes nothing; no scope needed.
#[tokio::test(start_paused = true)]
async fn auth_me_notify_round_trip() {
    let (hub, http) = rig();
    let me = || call_json(&http, HttpCall::Me, None);
    let patch = |body: Value| call_json(&http, HttpCall::UpdateMe, Some(body));
    let (st, m) = me().await;
    assert_eq!(st, 200);
    assert!(m["notify_client_id"].is_null());
    let parsed: fogar_proto::account::Me = serde_json::from_value(m).unwrap();
    assert!(parsed.notify_client_id.is_none());
    let (st, m) = patch(json!({"notify_client_id": "dev-mac"})).await;
    assert_eq!((st, &m["notify_client_id"]), (200, &json!("dev-mac")));
    assert_eq!(hub.notify_device().as_deref(), Some("dev-mac"));
    let (_, m) = patch(json!({})).await;
    assert_eq!(m["notify_client_id"], "dev-mac", "absent: no change");
    let (st, e) = patch(json!({"notify_client_id": "dev-other"})).await;
    assert_eq!((st, &e["detail"]), (422, &json!("invalid_notify_device")));
    let (st, e) = patch(json!({"notify_client_id": "dev-mac", "home": "x"})).await;
    assert_eq!(st, 422);
    assert!(e["detail"].is_array());
    let (_, m) = me().await;
    assert_eq!(
        m["notify_client_id"], "dev-mac",
        "failed patches change nothing"
    );
    let (st, m) = patch(json!({"notify_client_id": null})).await;
    assert_eq!((st, &m["notify_client_id"]), (200, &Value::Null));
    // No scope needed; revoked is 401.
    hub.missing_scope(Scope::Read);
    hub.missing_scope(Scope::Write);
    assert_eq!(me().await.0, 200);
    assert_eq!(patch(json!({"notify_client_id": "dev-mac"})).await.0, 200);
    hub.revoke();
    assert_eq!(me().await.0, 401);
}

#[tokio::test(start_paused = true)]
async fn lists_and_creates_conversations() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "uno");
    hub.seed_conversation("c2", "dos");
    hub.seed_history("c1", "user", "hola");
    let (st, l) = call_json(&http, HttpCall::ListConversations, None).await;
    assert_eq!(st, 200);
    assert_eq!(l.as_array().unwrap().len(), 2);
    let mut c = open(&http, None).await;
    c.events(1).await;
    let (st, v) = c
        .post(HttpCall::CreateConversation, json!({"message": "hola"}))
        .await;
    assert_eq!(st, 201);
    assert!(v["message_id"].is_string());
    assert!(v["title"].is_null(), "a new conversation has no title yet");
    let (st, bare) = c.post(HttpCall::CreateConversation, json!({})).await;
    assert_eq!(st, 201);
    assert!(bare.as_object().unwrap().contains_key("message_id"));
    assert!(bare["message_id"].is_null());
    hub.seed_history_without_id("c1", "assistant", "sin id");
    let (_, h) = call_json(
        &http,
        HttpCall::GetMessages {
            id: id("c1"),
            before: None,
            limit: 50,
        },
        None,
    )
    .await;
    assert!(h["messages"][1]["id"].is_null());
    let new = v["id"].as_str().unwrap().to_owned();
    c.until_type("turn_end").await;
    let (_, l) = call_json(&http, HttpCall::ListConversations, None).await;
    assert_eq!(
        l[0]["id"],
        json!(new),
        "the one that talked last goes first"
    );
    let (_, a) = call_json(&http, HttpCall::ListAgents, None).await;
    assert!(a["agents"].is_array());
    let (st, _) = call_json(
        &http,
        HttpCall::GetConversation {
            id: id("nope"),
            messages: None,
        },
        None,
    )
    .await;
    assert_eq!(st, 404);
    let (st, b) = call_json(&http, post_msg("c1"), Some(json!({"text": "  "}))).await;
    assert_eq!((st, &b["detail"]), (422, &json!("empty_message")));
    // §16: without text nor files, the same code (`""` was FastAPI's list before 5.42).
    for body in [json!({"text": ""}), json!({})] {
        let (st, b) = call_json(&http, post_msg("c1"), Some(body)).await;
        assert_eq!((st, &b["detail"]), (422, &json!("empty_message")));
    }
    let (st, b) = call_json(
        &http,
        HttpCall::CreateConversation,
        Some(json!({"message": ""})),
    )
    .await;
    assert_eq!(st, 422);
    assert!(b["detail"].is_array(), "{b}");
}

/// 5.1 §16: `cancel {"turn_id"}` stops only that turn; once it is not the open one, nothing.
#[tokio::test(start_paused = true)]
async fn cancel_with_turn_id_stops_only_that_turn() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    hub.set_reply(&["a", "b", "c"], Duration::from_secs(1));
    let mut c = open(&http, None).await;
    c.events(1).await;
    c.post(post_msg("c1"), json!({"text": "uno"})).await;
    c.post(post_msg("c1"), json!({"text": "dos"})).await;
    let first = c.until_type("turn_start").await.last().unwrap().1["turn_id"].clone();
    let cancel = HttpCall::Cancel { id: id("c1") };
    for bad in [
        json!({"turn_id": ""}),
        json!({"x": 1}),
        json!({"turn_id": 7}),
    ] {
        let (st, b) = call_json(&http, cancel.clone(), Some(bad)).await;
        assert_eq!(st, 422);
        assert!(b["detail"].is_array(), "{b}");
    }
    let (_, r) = c.post(cancel.clone(), json!({"turn_id": "nope"})).await;
    assert_eq!(r["cancelled"], false);
    let (_, r) = c.post(cancel.clone(), json!({"turn_id": first})).await;
    assert_eq!(r["cancelled"], true);
    let end = c.until_type("turn_end").await;
    assert_eq!(end.last().unwrap().1["reason"], "cancelled");
    // «dos» runs now: the old id stops nothing.
    let second = c.until_type("turn_start").await.last().unwrap().1["turn_id"].clone();
    assert_ne!(second, first);
    let (_, r) = c.post(cancel.clone(), json!({"turn_id": first})).await;
    assert_eq!(r["cancelled"], false);
    let end = c.until_type("turn_end").await;
    assert_eq!(end.last().unwrap().1["reason"], "done");
}

#[tokio::test(start_paused = true)]
async fn revoked_is_401_and_scopes_are_403() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    let events = |http: &FakeGatewayHttp| {
        let http = http.clone();
        async move {
            http.open_stream(
                &http.addr(),
                &HttpCall::Events { audio: false },
                &token(),
                None,
                None,
            )
            .await
            .unwrap()
            .status
        }
    };
    hub.revoke();
    assert_eq!(events(&http).await, 401);
    let (st, b) = call_json(&http, HttpCall::ListConversations, None).await;
    assert_eq!((st, &b["detail"]), (401, &json!("not_authenticated")));
    hub.restore();
    hub.missing_scope(Scope::Read);
    assert_eq!(events(&http).await, 403);
    hub.restore();
    hub.missing_scope(Scope::Write);
    let (st, b) = call_json(&http, post_msg("c1"), Some(json!({"text": "x"}))).await;
    assert_eq!((st, &b["detail"]), (403, &json!("missing_scope")));
    let (st, _) = call_json(&http, HttpCall::ListConversations, None).await;
    assert_eq!(st, 200, "reads still work without the write scope");
}

/// `POST /approvals/{id}` with a raw body; `(status, body)`.
async fn answer_raw(http: &FakeGatewayHttp, approval: &str, body: &[u8]) -> (u16, Vec<u8>) {
    let r = http
        .request(
            &http.addr(),
            &HttpCall::AnswerApproval { id: id(approval) },
            Some(&token()),
            Some(Zeroizing::new(body.to_vec())),
        )
        .await
        .unwrap();
    (r.status, r.body.to_vec())
}

fn code(body: &[u8]) -> Option<String> {
    serde_json::from_slice::<ApiError>(body)
        .ok()?
        .code()
        .map(str::to_owned)
}

async fn list(http: &FakeGatewayHttp, call: HttpCall) -> (u16, Option<Vec<ApprovalEv>>) {
    let r = http
        .request(&http.addr(), &call, Some(&token()), None)
        .await
        .unwrap();
    (r.status, decode_approvals(&r.body))
}

/// §20 at v5.17.0: requested and resolved go out on `/events` (decoded with the real codec), the
/// lists show the pending ones oldest first, and answering follows the gateway's order of checks.
#[tokio::test(start_paused = true)]
async fn approvals_live_list_and_answer() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "x");
    hub.seed_conversation("c2", "y");
    let mut ev = open(&http, None).await;
    ev.events(1).await; // ready
    let exec = hub
        .request_approval("c1", "exec", "Ejecutar un comando", "ls -la /tmp", "high")
        .unwrap();
    let plugin = hub
        .request_approval("c2", "plugin", "Enviar el correo", "", "normal")
        .unwrap();
    assert_eq!(hub.request_approval("nope", "exec", "t", "s", "high"), None);
    let got = ev.events(2).await;
    let decoded: Vec<Event> = got
        .iter()
        .map(|(_, v)| decode_event(&v.to_string()))
        .collect();
    let Event::ApprovalRequested(a) = &decoded[0] else {
        panic!("{decoded:?}")
    };
    assert_eq!(
        (a.id.as_str(), a.conversation.as_str(), a.kind, a.risk),
        (exec.as_str(), "c1", ApprovalKind::Exec, ApprovalRisk::High)
    );
    assert_eq!(
        (a.title.as_str(), a.summary.as_str()),
        ("Ejecutar un comando", "ls -la /tmp")
    );
    assert!(a.expires_at.is_some());
    assert!(
        matches!(&decoded[1], Event::ApprovalRequested(p) if p.id == plugin && p.risk == ApprovalRisk::Normal)
    );

    // Lists: all of them oldest first; one conversation's; an unknown conversation is 404.
    let (st, l) = list(&http, HttpCall::ListApprovals).await;
    let ids: Vec<String> = l.unwrap().into_iter().map(|a| a.id).collect();
    assert_eq!((st, ids), (200, vec![exec.clone(), plugin.clone()]));
    let (st, l) = list(&http, HttpCall::ConversationApprovals { id: id("c2") }).await;
    assert_eq!((st, l.unwrap().len()), (200, 1));
    let (st, l) = list(&http, HttpCall::ConversationApprovals { id: id("c9") }).await;
    assert_eq!((st, l), (404, None));

    // 422 first (strict body), whatever the id.
    for (body, field, error) in [
        (&b"not json"[..], "body", "type"),
        (b"[]", "body", "type"),
        (br#"{"decision":"approve","why":"x"}"#, "body", "unknown"),
        (b"{}", "decision", "missing"),
        (br#"{"decision":null}"#, "decision", "missing"),
        (br#"{"decision":"maybe"}"#, "decision", "choice"),
        (br#"{"decision":true}"#, "decision", "choice"),
    ] {
        let (st, b) = answer_raw(&http, "nope", body).await;
        let v: Value = serde_json::from_slice(&b).unwrap();
        assert_eq!(st, 422, "{}", String::from_utf8_lossy(body));
        assert_eq!(
            v["detail"],
            json!({"code": "invalid_params", "field": field, "error": error})
        );
    }
    let approve = serde_json::to_vec(&AnswerApproval::new(true)).unwrap();
    let deny = serde_json::to_vec(&AnswerApproval::new(false)).unwrap();
    // 404 for an unknown id.
    let (st, b) = answer_raw(&http, "nope", &approve).await;
    assert_eq!((st, code(&b).as_deref()), (404, Some("approval_not_found")));
    // A high-risk one needs an administrator: 403, still pending.
    let (st, b) = answer_raw(&http, &exec, &approve).await;
    assert_eq!((st, code(&b).as_deref()), (403, Some("missing_scope")));
    // 503s: the audit only guards a high-risk one; the orchestrator any. Still pending after.
    hub.set_admin(true);
    hub.fail_answers(Some("audit_unavailable"));
    let (st, b) = answer_raw(&http, &exec, &approve).await;
    assert_eq!((st, code(&b).as_deref()), (503, Some("audit_unavailable")));
    hub.fail_answers(Some("orchestrator_unavailable"));
    let (st, b) = answer_raw(&http, &plugin, &deny).await;
    assert_eq!(
        (st, code(&b).as_deref()),
        (503, Some("orchestrator_unavailable"))
    );
    hub.fail_answers(None);
    assert_eq!(hub.pending_approvals(), 2);
    // 200 and `approval_resolved` with who answered; then 409.
    let (st, b) = answer_raw(&http, &exec, &approve).await;
    let a: ApprovalAnswered = serde_json::from_slice(&b).unwrap();
    assert_eq!(
        (st, a.id.as_str(), a.decision),
        (200, exec.as_str(), ApprovalDecision::Approved)
    );
    let (st, b) = answer_raw(&http, &exec, &deny).await;
    assert_eq!((st, code(&b).as_deref()), (409, Some("already_resolved")));
    // OpenClaw or the expiry closes the other one: `by: null`.
    assert!(hub.close_approval(&plugin, "expired"));
    assert!(!hub.close_approval(&plugin, "expired"));
    let got = ev.events(2).await;
    let resolved: Vec<ApprovalResolvedEv> = got
        .iter()
        .map(|(_, v)| match decode_event(&v.to_string()) {
            Event::ApprovalResolved(r) => r,
            other => panic!("{other:?}"),
        })
        .collect();
    assert_eq!(
        (
            resolved[0].id.as_str(),
            resolved[0].decision,
            resolved[0].by.as_deref()
        ),
        (exec.as_str(), ApprovalDecision::Approved, Some("Sito"))
    );
    assert_eq!(
        (
            resolved[1].id.as_str(),
            resolved[1].decision,
            resolved[1].by.as_deref()
        ),
        (plugin.as_str(), ApprovalDecision::Expired, None)
    );
    let (_, l) = list(&http, HttpCall::ListApprovals).await;
    assert_eq!(l, Some(vec![]));
    // Approved in OpenClaw: `by` is "OpenClaw" (`OPENCLAW_BY`); denied there: null.
    let a = hub
        .request_approval("c1", "plugin", "t", "", "normal")
        .unwrap();
    let d = hub
        .request_approval("c1", "plugin", "t", "", "normal")
        .unwrap();
    assert!(hub.close_approval(&a, "approved"));
    assert!(hub.close_approval(&d, "denied"));
    let got = ev.events(4).await;
    let by: Vec<(String, Option<String>)> = got
        .iter()
        .filter_map(|(_, v)| match decode_event(&v.to_string()) {
            Event::ApprovalResolved(r) => Some((r.id, r.by)),
            _ => None,
        })
        .collect();
    assert_eq!(by, vec![(a, Some("OpenClaw".into())), (d, None)]);
    // `/auth/me` shows the administrator.
    let (_, me) = call_json(&http, HttpCall::Me, None).await;
    assert!(
        me["scopes"]
            .as_array()
            .unwrap()
            .contains(&json!("home:admin"))
    );
}

/// The gateway's limits: 8 pending per conversation, 64 in all; and the scopes.
#[tokio::test(start_paused = true)]
async fn approvals_are_bounded_and_scoped() {
    let (hub, http) = rig();
    for c in 0..10 {
        hub.seed_conversation(&format!("c{c}"), "x");
    }
    for _ in 0..8 {
        assert!(
            hub.request_approval("c0", "exec", "t", "s", "high")
                .is_some()
        );
    }
    assert_eq!(hub.request_approval("c0", "exec", "t", "s", "high"), None);
    for c in 1..10 {
        for _ in 0..8 {
            hub.request_approval(&format!("c{c}"), "plugin", "t", "", "normal");
        }
    }
    assert_eq!(hub.pending_approvals(), APPROVALS_MAX);
    assert_eq!(hub.request_approval("c9", "exec", "t", "s", "high"), None);
    let (st, l) = list(&http, HttpCall::ListApprovals).await;
    assert_eq!((st, l.unwrap().len()), (200, APPROVALS_MAX));
    // Reads need `conversations:read`, answering `conversations:write`; a revoked token is 401.
    hub.missing_scope(Scope::Read);
    let (st, _) = list(&http, HttpCall::ListApprovals).await;
    assert_eq!(st, 403);
    hub.restore();
    hub.missing_scope(Scope::Write);
    let (st, b) = answer_raw(&http, "ap-1", br#"{"decision":"deny"}"#).await;
    assert_eq!((st, code(&b).as_deref()), (403, Some("missing_scope")));
    let (st, _) = list(&http, HttpCall::ListApprovals).await;
    assert_eq!(st, 200);
    hub.restore();
    hub.revoke();
    let (st, _) = list(&http, HttpCall::ConversationApprovals { id: id("c0") }).await;
    assert_eq!(st, 401);
}

#[tokio::test]
async fn the_same_hub_over_a_real_socket() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let hub = EventsHub::new();
    let routes = HttpRoutes::fogar();
    hub.install(&routes);
    hub.seed_conversation("c1", "x");
    let server = MockHttpServer::start(routes).await.unwrap();
    // Raw HTTP: the testkit does not depend on fogar-host.
    let mut s = tokio::net::TcpStream::connect(server.addr().authority())
        .await
        .unwrap();
    s.write_all(b"GET /events HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer t\r\n\r\n")
        .await
        .unwrap();
    let mut got = Vec::new();
    let mut buf = [0u8; 1024];
    while !String::from_utf8_lossy(&got).contains("\"ready\"") {
        let n = tokio::time::timeout(Duration::from_secs(5), s.read(&mut buf))
            .await
            .unwrap()
            .unwrap();
        assert!(n > 0, "stream ended before ready");
        got.extend_from_slice(&buf[..n]);
    }
    let text = String::from_utf8_lossy(&got);
    assert!(text.starts_with("HTTP/1.1 200"));
    assert!(text.contains("retry: 1000"));
    assert_eq!(hub.subscribers(), 1);
    drop(s);
}

/// G2 (`MessageCreate.dictation_id`): `POST …/messages` takes the optional id (1..=64 chars) and
/// the hub records it in order; `POST /conversations` has no such field (`extra="forbid"`).
#[tokio::test(start_paused = true)]
async fn dictation_id_is_accepted_on_messages_only() {
    let (hub, http) = rig();
    hub.seed_conversation("c1", "Hola");
    let (st, _) = call_json(
        &http,
        post_msg("c1"),
        Some(json!({"text": "a", "dictation_id": "d-1"})),
    )
    .await;
    assert_eq!(st, 202);
    let (st, _) = call_json(&http, post_msg("c1"), Some(json!({"text": "b"}))).await;
    assert_eq!(st, 202);
    for bad in [json!(""), json!("x".repeat(65)), json!(7), json!(["a"])] {
        let (st, _) = call_json(
            &http,
            post_msg("c1"),
            Some(json!({"text": "c", "dictation_id": bad})),
        )
        .await;
        assert_eq!(st, 422, "{bad}");
    }
    assert_eq!(hub.posted_dictation_ids(), [Some("d-1".to_owned()), None]);
    let (st, _) = call_json(
        &http,
        HttpCall::CreateConversation,
        Some(json!({"message": "hola", "dictation_id": "d-1"})),
    )
    .await;
    assert_eq!(st, 422);
}

/// The gateway's cap: at 200 rows an add forgets the oldest learned one; only a list of manual
/// rows is `409 vocabulary_full`. A manual add of a learned word keeps the row as `manual`.
#[tokio::test(start_paused = true)]
async fn the_vocabulary_cap_forgets_learned_rows_and_a_manual_add_owns_them() {
    use fogar_testkit::Learn;
    let (hub, http) = rig();
    let words: Vec<String> = (0..200).map(|i| format!("w{i}")).collect();
    let items: Vec<Learn> = words.iter().map(|w| Learn::Term(w)).collect();
    let ids = hub.learn(&items);
    let add = |t: &str| Some(json!({"term": t}));
    // Typing a learned word is the same row, now the person's own (200, source manual).
    let (st, row) = call_json(&http, HttpCall::AddTerm, add("W5")).await;
    assert_eq!(
        (st, row["id"].as_u64(), row["source"].as_str()),
        (200, Some(ids[5]), Some("manual"))
    );
    // At the cap a new word makes room: the oldest learned row goes.
    let (st, _) = call_json(&http, HttpCall::AddTerm, add("nuevo")).await;
    assert_eq!(st, 201);
    let now = hub.vocabulary_ids(false);
    assert_eq!(
        (now.len(), now.contains(&ids[0]), now.contains(&ids[1])),
        (200, false, true)
    );
    // Once every row is the person's, the cap is real.
    for w in &words[1..] {
        call_json(&http, HttpCall::AddTerm, add(w)).await;
    }
    let (st, body) = call_json(&http, HttpCall::AddTerm, add("otro")).await;
    assert_eq!(
        (st, body["detail"]["code"].as_str()),
        (409, Some("vocabulary_full"))
    );
}

/// G1/G2: the person's vocabulary routes and the `vocabulary_learned` event.
#[tokio::test(start_paused = true)]
async fn the_vocabulary_routes_and_the_learned_event() {
    use fogar_testkit::Learn;
    let (hub, http) = rig();
    let mut c = open(&http, None).await;
    c.events(1).await;
    let ids = hub.learn(&[Learn::Term("main"), Learn::Rule("mina", "main")]);
    let evs = c.events(1).await;
    assert_eq!(
        evs[0].1,
        json!({"type": "vocabulary_learned", "learned": [
            {"kind": "term", "id": ids[0], "term": "main"},
            {"kind": "rule", "id": ids[1], "from": "mina", "to": "main"},
        ]})
    );
    let (st, list) = call_json(&http, HttpCall::ListTerms, None).await;
    assert_eq!(st, 200);
    assert_eq!(
        (list[0]["term"].as_str(), list[0]["source"].as_str()),
        (Some("main"), Some("learned"))
    );
    // 201 new, 200 the same again, 422 blank / too long / extra field / not an object.
    let add = |t: &str| Some(json!({"term": t}));
    assert_eq!(
        call_json(&http, HttpCall::AddTerm, add("fogar")).await.0,
        201
    );
    assert_eq!(
        call_json(&http, HttpCall::AddTerm, add("FOGAR")).await.0,
        200
    );
    let too_long = "x".repeat(41);
    for bad in [
        add(" "),
        add(&too_long),
        Some(json!({"term": "a", "x": 1})),
        Some(json!([])),
    ] {
        assert_eq!(call_json(&http, HttpCall::AddTerm, bad).await.0, 422);
    }
    // 409 for the same `from` with another `to`.
    let rule = |f: &str, t: &str| Some(json!({"from": f, "to": t}));
    assert_eq!(
        call_json(&http, HttpCall::AddRule, rule("a", "b")).await.0,
        201
    );
    let (st, body) = call_json(&http, HttpCall::AddRule, rule("A", "c")).await;
    assert_eq!(
        (st, body["detail"]["code"].as_str()),
        (409, Some("rule_exists"))
    );
    // Delete: 204, then 404 for a row that is not there.
    let gone = HttpCall::DeleteTerm { id: ids[0] };
    assert_eq!(call_json(&http, gone.clone(), None).await.0, 204);
    assert_eq!(call_json(&http, gone, None).await.0, 404);
    // A household device, too many writes, a read-only token, a gateway without the routes.
    hub.set_config(|c| c.person = false);
    let (st, body) = call_json(&http, HttpCall::ListRules, None).await;
    assert_eq!(
        (st, body["detail"]["code"].as_str()),
        (403, Some("person_required"))
    );
    hub.set_config(|c| {
        c.person = true;
        c.vocabulary_write_limit = Some(0);
    });
    let (st, body) = call_json(&http, HttpCall::AddTerm, add("otra")).await;
    assert_eq!(
        (st, body["detail"]["code"].as_str()),
        (429, Some("too_many_writes"))
    );
    hub.set_config(|c| c.vocabulary_write_limit = None);
    hub.missing_scope(Scope::Write);
    assert_eq!(
        call_json(&http, HttpCall::AddTerm, add("otra")).await.0,
        403
    );
    assert_eq!(call_json(&http, HttpCall::ListTerms, None).await.0, 200);
    hub.restore();
    hub.set_config(|c| c.vocabulary = false);
    assert_eq!(call_json(&http, HttpCall::ListTerms, None).await.0, 404);
}

#[tokio::test(start_paused = true)]
async fn an_order_that_waits_goes_on_once() {
    let (hub, http) = rig();
    let order = hub.add_automation(&Planted {
        text: Some("Correo"),
        order: Some("waiting"),
        ..Planted::default()
    });
    let notice = hub.fire(&order, Duration::ZERO).unwrap();
    let (_, l) = call_json(&http, HttpCall::ListNotices, None).await;
    let n = &l["notices"][0];
    assert_eq!(
        (&n["id"], &n["automation_id"]),
        (&json!(notice), &json!(order))
    );
    assert_eq!(
        (&n["kind"], &n["outcome"], &n["card"]),
        (&json!("order"), &json!("waiting"), &json!("auto"))
    );
    let go = |o: &str| HttpCall::ContinueOrder { id: id(o) };
    assert_eq!(call_json(&http, go(&order), None).await.0, 200);
    let (_, l) = call_json(&http, HttpCall::ListNotices, None).await;
    assert_eq!(l["notices"], json!([]));
    let (st, b) = call_json(&http, go(&order), None).await;
    assert_eq!((st, error_code(&b)), (409, Some("order_not_waiting")));
    let (st, b) = call_json(&http, go("x"), None).await;
    assert_eq!((st, error_code(&b)), (404, Some("automation_not_found")));
}

/// The code of an error body, in either of its forms.
fn error_code(b: &Value) -> Option<&str> {
    let d = &b["detail"];
    d.as_str().or_else(|| d["code"].as_str())
}

#[tokio::test(start_paused = true)]
async fn automations_go_off_and_are_seen() {
    let (hub, http) = rig();
    let mut ev = open_with(&http, false, None).await;
    ev.events(1).await.remove(0); // ready
    let timer = hub.add_automation(&Planted {
        in_s: 600,
        ..Planted::default()
    });
    assert_eq!(
        ev.events(1).await.remove(0).1["type"],
        "automations_changed"
    );
    let (st, l) = call_json(&http, HttpCall::ListAutomations, None).await;
    let a = &l["automations"][0];
    assert_eq!((st, &a["id"]), (200, &json!(timer)));
    assert_eq!(a["duration_s"].as_u64(), Some(600));

    let notice = hub.fire(&timer, Duration::ZERO).unwrap();
    let fired = ev.events(1).await.remove(0).1;
    assert_eq!(
        (&fired["type"], &fired["notice"]["id"]),
        (&json!("notice"), &json!(notice))
    );
    assert_eq!(
        ev.events(1).await.remove(0).1["type"],
        "automations_changed"
    );
    assert!(hub.automation_ids().is_empty());
    // Once it went off it cannot be cancelled.
    let gone = HttpCall::DeleteAutomation { id: id(&timer) };
    let (st, b) = call_json(&http, gone, None).await;
    assert_eq!((st, error_code(&b)), (404, Some("automation_not_found")));
    let (st, l) = call_json(&http, HttpCall::ListNotices, None).await;
    assert_eq!((st, l["notices"][0]["ring"].as_bool()), (200, Some(true)));
    assert_eq!(l["notices"][0]["late"], false);
    // Ten minutes later it no longer rings, and it is late.
    hub.advance_wall(Duration::from_secs(601));
    let (_, l) = call_json(&http, HttpCall::ListNotices, None).await;
    assert_eq!(l["notices"][0]["ring"], false);
    assert_eq!(l["notices"][0]["late"], true);

    let seen = HttpCall::NoticeSeen { id: id(&notice) };
    assert_eq!(call_json(&http, seen.clone(), None).await.0, 204);
    assert_eq!(
        ev.events(1).await.remove(0).1,
        json!({"type": "notice_seen", "id": notice})
    );
    assert_eq!(call_json(&http, seen, None).await.0, 204, "repeated");
    let (st, b) = call_json(&http, HttpCall::NoticeSeen { id: id("x") }, None).await;
    assert_eq!((st, error_code(&b)), (404, Some("notice_not_found")));
    assert!(!hub.repeat_notice(&notice) && !hub.see_elsewhere(&notice));
}

#[tokio::test(start_paused = true)]
async fn snoozing_is_one_idempotent_step() {
    let (hub, http) = rig();
    let daily = hub.add_automation(&Planted {
        text: Some("agua"),
        reminder: true,
        days: &["mon"],
        home: true,
        conversation: Some("c-1"),
        ..Planted::default()
    });
    let notice = hub.fire(&daily, Duration::ZERO).unwrap();
    let mut ev = open_with(&http, false, None).await;
    ev.events(1).await.remove(0); // ready
    let snooze = async |n: &str, body: Value| {
        call_json(&http, HttpCall::SnoozeNotice { id: id(n) }, Some(body)).await
    };
    let body = |r: &str| json!({"in_s": 600, "request_id": r});
    for bad in [
        json!({"in_s": 600}),
        json!({"in_s": 0, "request_id": "r-1"}),
        json!({"in_s": 600, "request_id": "r-1", "x": 1}),
        json!([]),
    ] {
        let (st, b) = snooze(&notice, bad).await;
        assert_eq!((st, error_code(&b)), (422, Some("invalid_automation")));
    }
    let (st, a) = snooze(&notice, body("r-1")).await;
    assert_eq!(st, 201);
    assert_eq!(
        (&a["kind"], &a["text"], &a["owner"], &a["conversation"]),
        (
            &json!("reminder"),
            &json!("agua"),
            &json!("home"),
            &json!("c-1")
        ),
        "inherited"
    );
    assert_eq!(a["days"], json!([]), "only once");
    assert!(hub.notice_ids().is_empty(), "seen in the same step");
    let evs = ev.events(2).await;
    assert_eq!(evs[0].1, json!({"type": "notice_seen", "id": notice}));
    assert_eq!(evs[1].1["type"], "automations_changed");
    // The same request again makes nothing new, also once it went off.
    let made = a["id"].as_str().unwrap();
    assert_eq!(snooze(&notice, body("r-1")).await.1["id"], made);
    hub.fire(made, Duration::ZERO).unwrap();
    let (st, b) = snooze(&notice, body("r-1")).await;
    assert_eq!((st, b["id"].as_str()), (200, Some(made)));
    assert_eq!(hub.automation_ids(), [daily.as_str()]);
    // Another request for a notice already seen, or one that never was.
    let (st, b) = snooze(&notice, body("r-2")).await;
    assert_eq!((st, error_code(&b)), (409, Some("notice_seen")));
    let (st, b) = snooze("x", body("r-3")).await;
    assert_eq!((st, error_code(&b)), (404, Some("notice_not_found")));
}

#[tokio::test(start_paused = true)]
async fn automations_repeat_cancel_limit_and_an_older_gateway() {
    let (hub, http) = rig();
    let daily = hub.add_automation(&Planted {
        text: Some("agua"),
        reminder: true,
        in_s: 60,
        days: &["mon"],
        home: true,
        ..Planted::default()
    });
    let notice = hub.fire(&daily, Duration::from_secs(120)).unwrap();
    assert_eq!(hub.automation_ids(), [daily.as_str()], "it repeats");
    let (_, l) = call_json(&http, HttpCall::ListNotices, None).await;
    let n = &l["notices"][0];
    assert_eq!((&n["late"], &n["ring"]), (&json!(true), &json!(true)));
    assert_eq!(
        (&n["ring_until"], &n["owner"]),
        (&Value::Null, &json!("home"))
    );
    assert!(hub.repeat_notice(&notice) && hub.see_elsewhere(&notice));
    assert!(hub.notice_ids().is_empty());

    let cancel = HttpCall::DeleteAutomation { id: id(&daily) };
    assert_eq!(call_json(&http, cancel.clone(), None).await.0, 204);
    assert_eq!(call_json(&http, cancel, None).await.0, 204, "repeated");

    let timer = hub.add_automation(&Planted::default());
    let notice = hub.fire(&timer, Duration::ZERO).unwrap();
    let snooze = || HttpCall::SnoozeNotice { id: id(&notice) };
    for _ in 0..100 {
        hub.add_automation(&Planted {
            in_s: 60,
            ..Planted::default()
        });
    }
    let one = || Some(json!({"in_s": 1, "request_id": "r"}));
    let (st, b) = call_json(&http, snooze(), one()).await;
    assert_eq!((st, error_code(&b)), (409, Some("automations_limit")));
    assert_eq!(hub.notice_ids(), [notice.as_str()], "it stays");
    hub.missing_scope(Scope::Write);
    assert_eq!(call_json(&http, snooze(), one()).await.0, 403);
    assert_eq!(
        call_json(&http, HttpCall::ListAutomations, None).await.0,
        200
    );
    hub.restore();
    hub.set_config(|c| c.automations = false);
    for call in [HttpCall::ListAutomations, HttpCall::ListNotices, snooze()] {
        assert_eq!(call_json(&http, call, None).await.0, 404);
    }
    // One with a panel answers its page to a path it does not know: no list either.
    hub.set_config(|c| c.panel_page = true);
    let r = http
        .request(
            &http.addr(),
            &HttpCall::ListAutomations,
            Some(&token()),
            None,
        )
        .await
        .unwrap();
    assert_eq!(r.status, 200);
    assert!(decode_automations(&r.body).is_none() && decode_notices(&r.body).is_none());
}

#[tokio::test(start_paused = true)]
async fn a_notice_has_a_voice() {
    let (hub, http) = rig();
    let timer = hub.add_automation(&Planted::default());
    let notice = hub.fire(&timer, Duration::ZERO).unwrap();
    let speech = async |n: &str| {
        let call = HttpCall::NoticeSpeech { id: id(n) };
        http.open_stream(&http.addr(), &call, &token(), None, None)
            .await
            .unwrap()
    };
    let mut r = speech(&notice).await;
    assert_eq!(r.status, 200);
    let mut bytes = 0;
    while let Some(c) = r.body.chunk().await.unwrap() {
        bytes += c.len();
    }
    assert_eq!(bytes, 48_000, "one second of 24 kHz mono");
    assert_eq!(speech("nope").await.status, 404);
    hub.set_config(|c| c.tts = false);
    assert_eq!(speech(&notice).await.status, 503);
}
