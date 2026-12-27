//! IPC v24, «Actividad», end to end over the fake IPC and the mock gateway in paused time: every
//! running turn reaches the app that watches, in order, paced, and goes at once with the account.
#![allow(clippy::disallowed_methods)] // the harness drives tokio's paused clock directly
#![allow(clippy::unwrap_used, clippy::expect_used)]

mod common;
use common::*;
use fogar_ports::ipc::{IpcRequest, IpcResponse, RunningTurn};
use fogar_testkit::{FakeIpcClient, MockConfig};
use serde_json::json;
use std::time::Duration;
use tokio::time::{Instant, timeout};

async fn rig(signed: bool) -> Rig {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    b.signed_peer = signed;
    let mut rig = b.start();
    rig.hub.seed_conversation("c-1", "uno");
    rig.hub.seed_conversation("c-2", "dos");
    wait_ready(&mut rig.health).await;
    rig
}

async fn watching(rig: &Rig) -> FakeIpcClient {
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::WatchActivity { on: true }).await,
        Some(IpcResponse::ActivityWatch { on: true })
    );
    c
}

/// The next push within `within` (`None`: silence).
async fn push(c: &mut FakeIpcClient, within: Duration) -> Option<Vec<RunningTurn>> {
    match timeout(within, c.next()).await {
        Err(_) => None,
        Ok(Some(IpcResponse::Activity(t))) => {
            // `step` publishes an input and an output: neither ever gets here.
            for t in &t {
                let steps = t.steps.iter().flat_map(|s| [&s.name, &s.detail]);
                for text in steps.chain([&t.tool]).flatten() {
                    assert!(!text.contains("SECRETO"), "{text}");
                }
                assert!(t.steps.iter().all(|s| !s.io && s.at == 0));
            }
            Some(t)
        }
        Ok(other) => panic!("{other:?}"),
    }
}

/// Reads pushes until one satisfies `ok`.
async fn until(c: &mut FakeIpcClient, ok: impl Fn(&[RunningTurn]) -> bool) -> Vec<RunningTurn> {
    loop {
        let t = push(c, Duration::from_secs(60)).await.expect("a push");
        if ok(&t) {
            return t;
        }
    }
}

fn start(rig: &Rig, conv: &str, turn: &str) {
    rig.hub.publish_raw(
        &json!({"type":"turn_start","turn_id":turn,"conversation":conv,"origin":"user"}),
    );
}

fn step(rig: &Rig, conv: &str, turn: &str, n: usize, state: &str) {
    rig.hub.publish_raw(
        &json!({"type":"turn_step","turn_id":turn,"conversation":conv,"step":n,"name":"exec",
        "state":state,"ms":7,"detail":"ls","input":"SECRETO","output":"SECRETO"}),
    );
}

fn end(rig: &Rig, conv: &str, turn: &str) {
    rig.hub.publish_raw(
        &json!({"type":"turn_end","turn_id":turn,"conversation":conv,"reason":"done"}),
    );
}

const SOON: Duration = Duration::from_secs(5);

#[tokio::test(start_paused = true)]
async fn turns_nobody_opened_reach_the_app_until_they_end() {
    let rig = rig(true).await;
    let mut c = watching(&rig).await;
    assert_eq!(push(&mut c, SOON).await, Some(Vec::new()));
    start(&rig, "c-1", "t-1");
    start(&rig, "c-2", "t-2");
    step(&rig, "c-2", "t-2", 1, "running");
    let t = until(&mut c, |t| t.len() == 2 && t[1].steps.len() == 1).await;
    assert_eq!(
        (t[0].conversation.as_str(), t[1].conversation.as_str()),
        ("c-1", "c-2")
    );
    assert!(t.iter().all(|t| t.since_ms.is_some()));
    // Joined half way: no date is invented.
    step(&rig, "c-3", "t-3", 9, "done");
    let t = until(&mut c, |t| t.len() == 3).await;
    assert_eq!((t[2].since_ms, t[2].steps[0].step), (None, 9));
    for (conv, turn) in [("c-1", "t-1"), ("c-2", "t-2"), ("c-3", "t-3")] {
        end(&rig, conv, turn);
    }
    until(&mut c, <[_]>::is_empty).await;
    // At rest: silence, and the connection stays.
    assert_eq!(push(&mut c, Duration::from_secs(300)).await, None);
    // Off: nothing more.
    assert_eq!(
        c.request(IpcRequest::WatchActivity { on: false }).await,
        Some(IpcResponse::ActivityWatch { on: false })
    );
    start(&rig, "c-1", "t-5");
    assert_eq!(push(&mut c, SOON).await, None);
    assert!(rig.agent.shutdown(SOON).await.clean);
}

/// What went on while nobody watched is there, once, when someone does.
#[tokio::test(start_paused = true)]
async fn who_comes_late_gets_the_present() {
    let rig = rig(true).await;
    for n in 1..=3 {
        start(&rig, "c-1", "t-1");
        step(&rig, "c-1", "t-1", n, "done");
        tokio::time::sleep(SOON).await;
        let mut c = watching(&rig).await;
        let t = push(&mut c, SOON).await.unwrap();
        assert_eq!((t.len(), t[0].steps.len()), (1, n));
        assert_eq!(push(&mut c, SOON).await, None, "told once");
        drop(c);
        tokio::time::sleep(SOON).await;
    }
    assert!(rig.agent.shutdown(SOON).await.clean);
}

#[tokio::test(start_paused = true)]
async fn a_burst_is_at_most_four_pushes_a_second() {
    let rig = rig(true).await;
    let mut c = watching(&rig).await;
    assert_eq!(push(&mut c, SOON).await, Some(Vec::new()));
    start(&rig, "c-1", "t-1");
    until(&mut c, |t| t.len() == 1).await;
    let began = Instant::now();
    let burst = async {
        for n in 1..=100 {
            step(&rig, "c-1", "t-1", n, "done");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    let read = async {
        let mut n = 0;
        loop {
            n += 1;
            let t = push(&mut c, SOON).await.expect("a push");
            if t[0].steps.last().is_some_and(|s| s.step == 100) {
                return n;
            }
        }
    };
    let ((), pushes) = tokio::join!(burst, read);
    let most = began.elapsed().as_millis() / 250 + 1;
    assert!((4..=most).contains(&pushes), "{pushes} of {most}");
    // Text arriving is no news.
    for _ in 0..50 {
        rig.hub
            .publish_raw(&json!({"type":"token","turn_id":"t-1","conversation":"c-1","text":"x"}));
    }
    assert_eq!(push(&mut c, SOON).await, None);
    assert!(rig.agent.shutdown(SOON).await.clean);
}

#[tokio::test(start_paused = true)]
async fn a_sign_out_empties_it() {
    let rig = rig(true).await;
    let mut c = watching(&rig).await;
    start(&rig, "c-1", "t-1");
    until(&mut c, |t| t.len() == 1).await;
    let mut other = rig.ipc.as_ref().unwrap().client().await;
    let asked = Instant::now();
    other.request(IpcRequest::Logout).await;
    until(&mut c, <[_]>::is_empty).await;
    assert!(
        asked.elapsed() < Duration::from_secs(1),
        "{:?}",
        asked.elapsed()
    );
    assert!(rig.agent.shutdown(SOON).await.clean);
}

#[tokio::test(start_paused = true)]
async fn an_unsigned_peer_is_refused() {
    let rig = rig(false).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert!(matches!(
        c.request(IpcRequest::WatchActivity { on: true }).await,
        Some(IpcResponse::Refused { .. })
    ));
    assert!(rig.agent.shutdown(SOON).await.clean);
}

/// The conversations the list marks as running are those of the activity.
fn same_as_the_list(rig: &Rig, last: &[RunningTurn]) {
    let list = rig.health.chat().list;
    let mut marked: Vec<_> = list.iter().filter(|c| c.running).map(|c| &c.id).collect();
    let mut told: Vec<_> = last.iter().map(|t| &t.conversation).collect();
    marked.sort();
    told.sort();
    assert_eq!(marked, told);
}

/// The gateway goes away: the last set stays, no empty one is sent. Back, having forgotten our
/// place: the quiet long turn stays (its state says so), the one that ended unseen goes, and the
/// list says the same.
#[tokio::test(start_paused = true)]
async fn a_cut_keeps_the_last_set_and_a_resync_tells_the_real_one() {
    let rig = rig(true).await;
    rig.hub.set_reply(&["a", "b"], Duration::from_secs(6000));
    let mut c = watching(&rig).await;
    rig.hub.other_device_send("c-1", "larga");
    start(&rig, "c-2", "t-2");
    let before = until(&mut c, |t| t.len() == 2).await;
    same_as_the_list(&rig, &before);
    rig.routes.set("GET", "/events", 503, "{}");
    rig.routes.set("GET", "/conversations/c-2", 503, "{}");
    rig.hub.drop_streams();
    end(&rig, "c-2", "t-2"); // unseen
    rig.hub.forget_buffer();
    assert_eq!(
        push(&mut c, Duration::from_secs(60)).await,
        None,
        "offline: the last one stays"
    );
    // The stream is back before the state can be read: still what was last known.
    rig.routes.unset("GET", "/events");
    eventually(Duration::from_secs(120), || {
        rig.health.snapshot().stats.events_resync == 1
    })
    .await;
    assert_eq!(
        push(&mut c, Duration::from_secs(40)).await,
        None,
        "not read yet"
    );
    rig.routes.unset("GET", "/conversations/c-2");
    let after = until(&mut c, |t| t.len() == 1).await;
    let long = before.iter().find(|t| t.conversation == "c-1").unwrap();
    assert_eq!(
        (&after[0].turn_id, after[0].since_ms),
        (&long.turn_id, long.since_ms)
    );
    same_as_the_list(&rig, &after);
    assert_eq!(
        push(&mut c, Duration::from_secs(60)).await,
        None,
        "it stays"
    );
    assert!(rig.agent.shutdown(SOON).await.clean);
}

/// Nothing runs any more after the cut: the empty set is told then, and only then.
#[tokio::test(start_paused = true)]
async fn a_resync_with_nothing_running_empties_it() {
    let rig = rig(true).await;
    let mut c = watching(&rig).await;
    start(&rig, "c-1", "t-1");
    start(&rig, "c-2", "t-2");
    until(&mut c, |t| t.len() == 2).await;
    rig.hub.drop_streams();
    end(&rig, "c-1", "t-1"); // unseen, like the next
    end(&rig, "c-2", "t-2");
    rig.hub.forget_buffer();
    let last = until(&mut c, <[_]>::is_empty).await;
    assert_eq!(rig.health.snapshot().stats.events_resync, 1);
    same_as_the_list(&rig, &last);
    assert!(rig.agent.shutdown(SOON).await.clean);
}

/// The gateway takes the access away.
#[tokio::test(start_paused = true)]
async fn a_revocation_empties_it() {
    let rig = rig(true).await;
    let mut c = watching(&rig).await;
    start(&rig, "c-1", "t-1");
    until(&mut c, |t| t.len() == 1).await;
    rig.hub.revoke();
    until(&mut c, <[_]>::is_empty).await;
    assert!(rig.agent.shutdown(SOON).await.clean);
}
