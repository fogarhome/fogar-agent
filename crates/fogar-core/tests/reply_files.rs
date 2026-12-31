//! The files the agent leaves in its replies (`reply_attachments`, IPC v28), as the app sees them:
//! live, from the history, on their way and lost. Paused time over the `/events` hub.
#![allow(clippy::disallowed_methods)] // the harness drives tokio's paused clock directly
#![allow(clippy::unwrap_used)]

mod common;
use common::*;
use fogar_ports::ipc::{
    ATTACHMENTS_MAX, IpcRequest, IpcResponse, ReplyFileView, TurnOutcome, TurnView, ViewEntry,
};
use fogar_testkit::{HubConfig, MockConfig, REPLY_FILE_LOST, ReplyFile};
use std::time::Duration;

const SOON: Duration = Duration::from_secs(5);
const PENDING: Option<&str> = Some("attachment_pending");
const LOST: Option<&str> = Some("attachment_not_delivered");

fn secs(n: u64) -> Duration {
    Duration::from_secs(n)
}

fn pdf(name: &str) -> ReplyFile {
    ReplyFile::pdf(name, name.as_bytes())
}

/// Signed in, with the empty conversation `c-1` open.
async fn rig(set: impl FnOnce(&mut HubConfig)) -> Rig {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    b.hub.seed_conversation("c-1", "Informe");
    b.hub.set_config(set);
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    open(&rig, "c-1").await;
    rig
}

async fn open(rig: &Rig, id: &str) {
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::OpenConversation { id: id.into() })
            .await,
        Some(IpcResponse::ConversationOpened)
    );
    eventually(SOON, || {
        let open = rig.health.chat().open;
        open.is_some_and(|o| o.id == id && o.is_live())
    })
    .await;
}

fn turns(rig: &Rig) -> Vec<TurnView> {
    let entries = rig.health.conversation().entries;
    let turn = |e| match e {
        ViewEntry::Turn(t) => Some(t),
        _ => None,
    };
    entries.into_iter().filter_map(turn).collect()
}

fn files(rig: &Rig) -> Vec<ReplyFileView> {
    turns(rig).into_iter().flat_map(|t| t.files).collect()
}

fn errors(rig: &Rig) -> Vec<Option<String>> {
    files(rig).into_iter().map(|f| f.error).collect()
}

fn says(rig: &Rig, code: Option<&str>) -> bool {
    errors(rig) == [code.map(str::to_owned)]
}

/// The last turn ended.
async fn ended(rig: &Rig) {
    eventually(secs(20), || {
        turns(rig).last().is_some_and(|t| t.outcome.is_some())
    })
    .await;
}

/// How many times the history of `id` was read (an opening reads it once too).
fn reads(rig: &Rig, id: &str) -> usize {
    let path = format!("/conversations/{id}/messages?");
    let seen = rig.routes.seen();
    seen.iter()
        .filter(|r| r.method == "GET" && r.path.starts_with(&path))
        .count()
}

async fn stop(rig: Rig) {
    assert!(rig.agent.shutdown(SOON).await.clean);
}

/// Live and then from the history: the same files, once, each with what asks for its bytes.
#[tokio::test(start_paused = true)]
async fn live_and_then_history() {
    let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf"), pdf("b.pdf")]]).await;
    say(&rig, "el informe").await;
    ended(&rig).await;
    let [t] = &turns(&rig)[..] else {
        panic!("{:?}", turns(&rig))
    };
    let (live, id) = (t.files.clone(), t.history_id.clone());
    assert!(id.is_some() && t.reply == "Hola mundo" && t.files_left_out == 0);
    let asked: Vec<_> = live.iter().map(|f| (&f.message_id, f.index)).collect();
    assert_eq!(asked, [(&id, Some(0)), (&id, Some(1))]);
    assert_eq!((live[0].name.as_str(), live[0].size), ("a.pdf", 5));
    assert_eq!(live[0].error, None);

    open(&rig, "c-1").await;
    let [t] = &turns(&rig)[..] else {
        panic!("{:?}", turns(&rig))
    };
    assert!(t.turn_id.is_empty(), "from the history now");
    assert_eq!(t.files, live);
    // Nothing is on its way: nothing is read again.
    let before = reads(&rig, "c-1");
    tokio::time::sleep(secs(60)).await;
    assert_eq!(reads(&rig, "c-1"), before);
    stop(rig).await;
}

/// Only a file: the turn names no message, the file does. Opened while its `turn_end` waits, the
/// reply is in the state and in the history: it shows once.
#[tokio::test(start_paused = true)]
async fn a_reply_that_is_only_a_file() {
    let rig = rig(|c| {
        c.reply.clear();
        c.reply_files = vec![vec![pdf("a.pdf").late(Duration::from_millis(1500))]];
    })
    .await;
    say(&rig, "el informe").await;
    ended(&rig).await;
    let [t] = &turns(&rig)[..] else {
        panic!("{:?}", turns(&rig))
    };
    assert_eq!((t.reply.as_str(), t.files.len()), ("", 1));
    assert_eq!(t.files[0].error, None);
    assert!(t.history_id.is_some() && t.history_id == t.files[0].message_id);

    say(&rig, "otro").await;
    tokio::time::sleep(Duration::from_millis(700)).await;
    assert_eq!(turns(&rig).last().unwrap().outcome, None, "it still waits");
    open(&rig, "c-1").await;
    tokio::time::sleep(secs(3)).await;
    let all = turns(&rig);
    assert_eq!(all.len(), 2, "{all:?}");
    assert!(all.iter().all(|t| t.files.len() == 1));
    assert_eq!(errors(&rig), [None, None]);
    stop(rig).await;
}

/// The same with text: the history had the reply before its `turn_end` came.
#[tokio::test(start_paused = true)]
async fn a_reply_already_in_the_history_shows_once() {
    let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(secs(1))]]).await;
    say(&rig, "el informe").await;
    eventually(SOON, || {
        turns(&rig).last().is_some_and(|t| t.reply == "Hola mundo")
    })
    .await;
    open(&rig, "c-1").await;
    tokio::time::sleep(secs(3)).await;
    let [t] = &turns(&rig)[..] else {
        panic!("{:?}", turns(&rig))
    };
    assert_eq!(
        (t.reply.as_str(), t.outcome),
        ("Hola mundo", Some(TurnOutcome::Done))
    );
    assert!(says(&rig, None));
    stop(rig).await;
}

/// A turn that leaves files in several messages: together live, each in its message from history.
#[tokio::test(start_paused = true)]
async fn files_in_several_messages() {
    let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf")], vec![pdf("b.pdf")]]).await;
    say(&rig, "los dos").await;
    ended(&rig).await;
    let live = files(&rig);
    assert_eq!(turns(&rig).len(), 1);
    assert_eq!(live.len(), 2);
    assert_ne!(live[0].message_id, live[1].message_id);
    assert_eq!((live[0].index, live[1].index), (Some(0), Some(0)));
    assert_eq!(turns(&rig)[0].history_id, live[1].message_id);

    open(&rig, "c-1").await;
    assert_eq!(turns(&rig).len(), 2);
    assert_eq!(files(&rig), live);
    stop(rig).await;
}

/// A file that comes after its `turn_end`: the history is read again 12 s later, once.
#[tokio::test(start_paused = true)]
async fn a_pending_file_comes() {
    let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(secs(5)), pdf("b.pdf")]]).await;
    say(&rig, "el informe").await;
    ended(&rig).await;
    let before = reads(&rig, "c-1");
    let first = files(&rig);
    assert_eq!((first[0].index, first[0].error.as_deref()), (None, PENDING));
    tokio::time::sleep(secs(11)).await;
    assert_eq!(reads(&rig, "c-1"), before, "not before 12 s");
    eventually(secs(3), || errors(&rig) == [None, None]).await;
    let all: Vec<_> = files(&rig).into_iter().map(|f| (f.name, f.index)).collect();
    assert_eq!(all, [("a.pdf".into(), Some(0)), ("b.pdf".into(), Some(1))]);
    tokio::time::sleep(secs(60)).await;
    assert_eq!(reads(&rig, "c-1"), before + 1);
    stop(rig).await;
}

/// One that never comes ends saying so.
#[tokio::test(start_paused = true)]
async fn a_pending_file_that_never_comes() {
    let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(REPLY_FILE_LOST)]]).await;
    say(&rig, "el informe").await;
    ended(&rig).await;
    assert!(says(&rig, PENDING));
    eventually(secs(15), || says(&rig, LOST)).await;
    assert_eq!(files(&rig)[0].name, "a.pdf");
    let before = reads(&rig, "c-1");
    tokio::time::sleep(secs(60)).await;
    assert_eq!(reads(&rig, "c-1"), before);
    stop(rig).await;
}

/// A gateway that always says «on its way», or does not answer, is not asked for ever: the file
/// ends saying that it did not come, or that nobody could look.
#[tokio::test(start_paused = true)]
async fn the_wait_ends() {
    for (status, code) in [(200, LOST), (500, Some("orchestrator_unavailable"))] {
        let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(REPLY_FILE_LOST)]]).await;
        say(&rig, "el informe").await;
        ended(&rig).await;
        let id = files(&rig)[0].message_id.clone().unwrap();
        rig.routes.set("GET", PAGE, status, always_pending(&id));
        let before = reads(&rig, "c-1");
        eventually(secs(120), || says(&rig, code)).await;
        let asked = reads(&rig, "c-1") - before;
        assert!((2..=5).contains(&asked), "{asked}");
        tokio::time::sleep(secs(300)).await;
        assert_eq!(reads(&rig, "c-1") - before, asked);
        stop(rig).await;
    }
}

/// The history as a gateway where `files` of the message `id` are always on their way tells it.
fn always_pending(id: &str) -> String {
    format!(
        r#"{{"conversation_id":"c-1","has_more":false,"messages":[{{"id":"{id}","role":"assistant","text":"Hola mundo",
        "attachments":[{{"index":null,"name":"a.pdf","mime":"x","size":0,"error":"attachment_pending"}}]}}]}}"#
    )
}
const PAGE: &str = "/conversations/c-1/messages?limit=50";

/// Other turns ending do not make a file that never comes wait for ever.
#[tokio::test(start_paused = true)]
async fn other_turns_do_not_renew_the_wait() {
    let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(REPLY_FILE_LOST)]]).await;
    say(&rig, "el informe").await;
    ended(&rig).await;
    let id = files(&rig)[0].message_id.clone().unwrap();
    rig.routes.set("GET", PAGE, 200, always_pending(&id));
    rig.hub.set_config(|c| c.reply_files.clear());
    for _ in 0..10 {
        tokio::time::sleep(secs(15)).await;
        say(&rig, "sigue").await;
        ended(&rig).await;
    }
    assert!(says(&rig, LOST), "{:?}", errors(&rig));
    stop(rig).await;
}

/// Nor does a gateway that says it of every turn get the history read for ever.
#[tokio::test(start_paused = true)]
async fn a_gateway_that_always_waits_is_read_a_bounded_number_of_times() {
    let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(REPLY_FILE_LOST)]]).await;
    say(&rig, "el informe").await;
    ended(&rig).await;
    let id = files(&rig)[0].message_id.clone().unwrap();
    rig.routes.set("GET", PAGE, 200, always_pending(&id));
    let before = reads(&rig, "c-1");
    for _ in 0..120 {
        tokio::time::sleep(secs(15)).await;
        say(&rig, "otro").await;
        ended(&rig).await;
    }
    tokio::time::sleep(secs(3)).await;
    let asked = reads(&rig, "c-1") - before;
    assert!(asked <= 50, "{asked}");
    assert!(!errors(&rig).contains(&PENDING.map(str::to_owned)));

    // The person opens it again: it is looked for again.
    open(&rig, "c-1").await;
    let before = reads(&rig, "c-1");
    tokio::time::sleep(secs(14)).await;
    assert!(says(&rig, PENDING), "{:?}", errors(&rig));
    assert_eq!(reads(&rig, "c-1"), before + 1);
    stop(rig).await;
}

/// A conversation left open for days: files that come late are always waited for.
#[tokio::test(start_paused = true)]
async fn files_that_come_never_use_up_the_reads() {
    let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(secs(5))]]).await;
    for n in 1..=60 {
        let last = |rig: &Rig| turns(rig).pop().map(|t| t.turn_id);
        let before = last(&rig);
        say(&rig, "otro").await;
        eventually(SOON, || last(&rig) != before).await;
        ended(&rig).await;
        assert_eq!(errors(&rig).pop().unwrap().as_deref(), PENDING, "turn {n}");
        tokio::time::sleep(secs(13)).await;
        assert!(errors(&rig).iter().all(Option::is_none), "turn {n}");
    }
    stop(rig).await;
}

/// The page did not fit and the shorter one does not have the message: nobody could look.
#[tokio::test(start_paused = true)]
async fn a_page_without_the_message_is_not_a_file_that_did_not_come() {
    let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(REPLY_FILE_LOST)]]).await;
    say(&rig, "el informe").await;
    ended(&rig).await;
    let huge = vec![b' '; fogar_ports::gateway_http::MAX_LIST_BODY_BYTES + 1];
    rig.routes.set("GET", PAGE, 200, huge);
    let ten = "/conversations/c-1/messages?limit=10";
    rig.routes.set("GET", ten, 200, always_pending("otro"));
    let before = reads(&rig, "c-1");
    eventually(secs(120), || !says(&rig, PENDING)).await;
    assert!(
        says(&rig, Some("orchestrator_unavailable")),
        "{:?}",
        errors(&rig)
    );
    assert_eq!(
        reads(&rig, "c-1") - before,
        10,
        "five times, two requests each"
    );
    stop(rig).await;
}

/// A pending file that does not say its message: only a whole read of the conversation brings it.
#[tokio::test(start_paused = true)]
async fn a_pending_file_without_its_message() {
    let rig = rig(|c| {
        c.pending_without_message = true;
        c.reply_files = vec![vec![pdf("a.pdf").late(secs(5))]];
    })
    .await;
    say(&rig, "el informe").await;
    ended(&rig).await;
    assert!(says(&rig, PENDING) && files(&rig)[0].message_id.is_none());
    eventually(secs(15), || says(&rig, None)).await;
    assert!(files(&rig)[0].message_id.is_some());
    assert_eq!(turns(&rig).len(), 1);
    stop(rig).await;
}

/// Leaving the conversation, or the account, stops the wait.
#[tokio::test(start_paused = true)]
async fn the_wait_goes_with_the_conversation_and_the_account() {
    for leave in [true, false] {
        let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(secs(5))]]).await;
        rig.hub.seed_conversation("c-2", "Otra");
        say(&rig, "el informe").await;
        ended(&rig).await;
        assert!(says(&rig, PENDING));
        if leave {
            open(&rig, "c-2").await;
        } else {
            let mut c = rig.ipc.as_ref().unwrap().client().await;
            let out = c.request(IpcRequest::Logout).await;
            assert!(
                matches!(out, Some(IpcResponse::LoggedOut { .. })),
                "{out:?}"
            );
        }
        let before = (reads(&rig, "c-1"), reads(&rig, "c-2"));
        tokio::time::sleep(secs(60)).await;
        assert_eq!((reads(&rig, "c-1"), reads(&rig, "c-2")), before);
        if leave {
            open(&rig, "c-1").await;
            assert!(says(&rig, None), "it came meanwhile");
        }
        stop(rig).await;
    }
}

/// Left while the history is being read, and opened again: that answer is older than what the
/// new opening read, and changes nothing.
#[tokio::test(start_paused = true)]
async fn an_answer_that_comes_after_leaving_is_dropped() {
    let rig = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(secs(5))]]).await;
    rig.hub.seed_conversation("c-2", "Otra");
    say(&rig, "el informe").await;
    ended(&rig).await;
    let id = files(&rig)[0].message_id.clone().unwrap();
    let old = always_pending(&id).replace("attachment_pending", "attachment_too_large");
    rig.routes.set_delayed("GET", PAGE, 200, old, secs(8));
    let before = reads(&rig, "c-1");
    eventually(secs(15), || reads(&rig, "c-1") > before).await;
    open(&rig, "c-2").await;
    assert!(turns(&rig).is_empty());
    rig.routes.set("GET", PAGE, 200, always_pending(&id));
    open(&rig, "c-1").await;
    assert!(says(&rig, PENDING));
    tokio::time::sleep(secs(10)).await;
    assert!(says(&rig, PENDING), "{:?}", errors(&rig));
    stop(rig).await;
}

/// More files than the view shows: the first ones, and how many more there are; also in an older
/// page.
#[tokio::test(start_paused = true)]
async fn more_files_than_the_view_shows() {
    let many = (0..11).map(|i| pdf(&format!("{i}.pdf"))).collect();
    let rig = rig(|c| c.reply_files = vec![many]).await;
    say(&rig, "todos").await;
    ended(&rig).await;
    let id = turns(&rig)[0].history_id.clone();
    for history in [false, true] {
        if history {
            open(&rig, "c-1").await;
        }
        let t = &turns(&rig)[0];
        assert_eq!((t.files.len(), t.files_left_out), (ATTACHMENTS_MAX, 3));
        assert_eq!(t.files[7].name, "7.pdf");
    }
    rig.hub.set_config(|c| c.reply_files.clear());
    say(&rig, "gracias").await;
    eventually(SOON, || turns(&rig).len() == 2).await;
    ended(&rig).await;
    let before = turns(&rig)[1].history_id.clone();
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    let page = c.request(IpcRequest::LoadOlder { before }).await;
    let Some(IpcResponse::OlderPage(page)) = page else {
        panic!("{page:?}")
    };
    let old = page.entries.iter().find_map(|e| match e {
        ViewEntry::Turn(t) => Some((t.history_id.clone(), t.files.len(), t.files_left_out)),
        _ => None,
    });
    assert_eq!(old, Some((id, ATTACHMENTS_MAX, 3)));
    stop(rig).await;
}

/// A turn that was stopped keeps what it had delivered, and only that.
#[tokio::test(start_paused = true)]
async fn a_cancelled_turn_keeps_what_it_delivered() {
    let rig = rig(|c| {
        c.reply_files = vec![vec![pdf("a.pdf")], vec![pdf("b.pdf")]];
        c.token_gap = secs(5);
    })
    .await;
    say(&rig, "los dos").await;
    eventually(secs(10), || {
        turns(&rig).last().is_some_and(|t| !t.reply.is_empty())
    })
    .await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::CancelTurn).await,
        Some(IpcResponse::TurnCancelSent)
    );
    ended(&rig).await;
    let t = turns(&rig).pop().unwrap();
    assert_eq!(t.outcome, Some(TurnOutcome::Cancelled));
    let names: Vec<_> = t.files.iter().map(|f| f.name.as_str()).collect();
    assert_eq!(names, ["a.pdf"]);
    stop(rig).await;
}

/// Stopped after the tries were used up: it is looked for once more, and the history does not
/// announce the file any longer.
#[tokio::test(start_paused = true)]
async fn a_turn_stopped_late_is_looked_at_once_more() {
    let rig = rig(|c| {
        c.reply_files = vec![vec![pdf("a.pdf").late(REPLY_FILE_LOST)], vec![]];
        c.token_gap = secs(400);
    })
    .await;
    say(&rig, "el informe").await;
    tokio::time::sleep(secs(1)).await;
    open(&rig, "c-1").await;
    assert!(says(&rig, PENDING), "{:?}", turns(&rig));
    let id = files(&rig)[0].message_id.clone().unwrap();
    rig.routes.set("GET", PAGE, 200, always_pending(&id));
    tokio::time::sleep(secs(100)).await;
    assert!(says(&rig, PENDING), "it still runs");
    let none = format!(
        r#"{{"conversation_id":"c-1","has_more":false,"messages":[{{"id":"{id}","role":"assistant","text":"Hola","attachments":null}}]}}"#
    );
    rig.routes.set("GET", PAGE, 200, none);
    let before = reads(&rig, "c-1");
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    c.request(IpcRequest::CancelTurn).await;
    ended(&rig).await;
    tokio::time::sleep(secs(60)).await;
    assert_eq!(errors(&rig), []);
    assert_eq!(reads(&rig, "c-1"), before + 1);
    stop(rig).await;
}

/// A gateway without `reply_attachments`: everything as before.
#[tokio::test(start_paused = true)]
async fn an_older_gateway() {
    let rig = rig(|c| {
        c.reply_attachments = false;
        c.reply_files = vec![vec![pdf("a.pdf").late(secs(5))]];
    })
    .await;
    say(&rig, "el informe").await;
    ended(&rig).await;
    let before = reads(&rig, "c-1");
    tokio::time::sleep(secs(60)).await;
    let t = &turns(&rig)[0];
    assert_eq!(
        (t.reply.as_str(), t.files.len(), t.files_left_out),
        ("Hola mundo", 0, 0)
    );
    assert_eq!(reads(&rig, "c-1"), before);
    stop(rig).await;
}

/// Two devices with the conversation open, and a turn a third one started: the same files in both.
#[tokio::test(start_paused = true)]
async fn every_device_gets_the_files() {
    let one = rig(|c| c.reply_files = vec![vec![pdf("a.pdf").late(secs(5))]]).await;
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    (b.hub, b.routes) = (one.hub.clone(), one.routes.clone());
    let mut two = b.start();
    wait_ready(&mut two.health).await;
    open(&two, "c-1").await;
    one.hub.other_device_send("c-1", "el informe");
    for rig in [&one, &two] {
        ended(rig).await;
        assert!(says(rig, PENDING));
    }
    for rig in [&one, &two] {
        eventually(secs(15), || says(rig, None)).await;
    }
    assert_eq!(files(&one), files(&two));
    stop(two).await;
    stop(one).await;
}
