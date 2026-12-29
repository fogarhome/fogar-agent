//! Takes and the single consent point (paused time, fakes + the `/events` hub + in-memory IPC +
//! the mock `/speech/dictation`). S4 PR 5b: a take opens one `/speech/dictation`; its finals go
//! out as my text (`Send`), to the text box (`Review`) or nowhere (`Discard`). Every take here is
//! opened by an explicit `CaptureStart` from a signed, subscribed connection; every other path
//! must leave `FakeMic::opens() == 0`.
#![allow(clippy::disallowed_methods)] // the harness drives tokio's paused clock directly
#![allow(clippy::unwrap_used)]

mod common;
use common::*;
use fogar_core::LinkState;
use fogar_ports::audio::MicPermission;
use fogar_ports::ipc::{
    CaptureGesture, CaptureMode, CaptureRefusal, CaptureThen, ConversationView, IncompleteReason,
    IpcRequest, IpcResponse, LoginForm, Notice, Password, SEND_TEXT_MAX_BYTES, ServiceState,
    TextRefusal, UserActivity, UserText,
};
use fogar_proto::server::IncompleteReason as Said;
use fogar_testkit::{
    FakeGatewayLink, FakeIpcClient, FakeMic, MockConfig, RouteLog, Scope, tone_chunks,
};
use std::time::Duration;

const START: IpcRequest = IpcRequest::CaptureStart {
    gesture: CaptureGesture::Toggle,
    mode: CaptureMode::Hold,
    then: CaptureThen::Review,
};

fn end(then: CaptureThen) -> IpcRequest {
    IpcRequest::CaptureEnd { then }
}

fn rig_with(mock: MockConfig) -> RigBuilder<FakeGatewayLink> {
    let mut b = RigBuilder::fake(mock);
    b.with_ipc = true;
    b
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

/// Writes the request without reading anything back.
async fn tx(c: &mut FakeIpcClient, r: &IpcRequest) {
    c.send_half(r, true).await;
    c.send_half(r, false).await;
}

/// Sends `req` on a subscribed connection and returns its answer, skipping the pushes that
/// arrive before it.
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

/// Pushed views until one satisfies `pred`.
async fn until(
    sub: &mut FakeIpcClient,
    pred: impl Fn(&ConversationView) -> bool,
) -> ConversationView {
    within(Duration::from_secs(600), async {
        loop {
            match sub.next().await {
                Some(IpcResponse::Conversation(v)) if pred(&v) => return v,
                Some(IpcResponse::Conversation(_) | IpcResponse::CaptureLevel(_)) => {}
                other => panic!("{other:?}"),
            }
        }
    })
    .await
}

/// Starts a take on a subscribed connection; returns the first view pushed after the answer.
async fn start_take(c: &mut FakeIpcClient) -> ConversationView {
    tx(c, &START).await;
    loop {
        match c.next().await {
            Some(IpcResponse::Conversation(_)) => {}
            Some(IpcResponse::CaptureStarted) => break,
            other => panic!("{other:?}"),
        }
    }
    match within(Duration::from_secs(60), c.next()).await {
        Some(IpcResponse::Conversation(v)) => v,
        other => panic!("{other:?}"),
    }
}

/// Speaks for `ms` milliseconds: one 20 ms chunk every 20 ms of virtual time.
async fn speak(rig: &Rig, ms: u64) {
    for _ in 0..ms / 20 {
        rig.mic.push_all(tone_chunks(1, 0.3));
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// Lets the agent finish what it is doing (virtual time).
async fn settle() {
    tokio::time::sleep(Duration::from_millis(200)).await;
}

/// The texts the agent posted (`POST …/messages` `text`, `POST /conversations` `message`).
fn posted(rig: &Rig) -> Vec<String> {
    rest(&rig.routes)
        .into_iter()
        .filter(|r| r.method == "POST" && r.path.starts_with("/conversations"))
        .filter_map(|r| {
            let v: serde_json::Value = serde_json::from_slice(&r.body).ok()?;
            v.get("text")
                .or_else(|| v.get("message"))
                .and_then(|t| t.as_str())
                .map(str::to_owned)
        })
        .collect()
}

/// Every dictation went through the mock, and none of its sessions is left over.
async fn no_dictation_left(rig: &Rig) {
    eventually(Duration::from_secs(30), || {
        rig.link.live_server_tasks() == 0
    })
    .await;
}

#[tokio::test(start_paused = true)]
async fn a_take_ended_with_send_sends_its_transcript() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut sub, first) = subscribe(&rig).await;
    assert_eq!(first.activity, UserActivity::Idle);
    assert_eq!(first.transcriber, ServiceState::Up);
    assert!(!rig.mic.is_open(), "never open at start");

    let v = start_take(&mut sub).await;
    assert_eq!(v.activity, UserActivity::Recording);
    assert!(rig.mic.is_open());
    speak(&rig, 1000).await;
    assert_eq!(
        ask(&mut sub, end(CaptureThen::Send)).await,
        IpcResponse::CaptureEnded
    );
    assert!(!rig.mic.is_open(), "released at once");
    until(&mut sub, |v| v.activity == UserActivity::Transcribing).await;
    // Nothing was open: the take starts a conversation, shown like a typed text.
    let v = until(&mut sub, |v| v.id.is_some()).await;
    assert_eq!(v.live, "");
    assert_eq!(posted(&rig), ["pon la serie"]);
    let log = rig.link.log();
    assert!(log.audio_frames > 0, "the take's audio reached the gateway");
    assert_eq!(log.client_msgs, ["end"]);
    until(&mut sub, |v| v.activity == UserActivity::Idle).await;
    let s = rig.health.snapshot().stats;
    assert_eq!((rig.mic.opens(), s.captures_opened), (1, 1));
    assert_eq!(s.dictations_started, 1);
    assert_eq!(
        rig.link.routes_used(),
        [fogar_ports::gateway::WsRoute::Dictation]
    );
    no_dictation_left(&rig).await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn review_and_discard_never_send() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;

    start_take(&mut sub).await;
    speak(&rig, 1000).await;
    assert_eq!(
        ask(&mut sub, end(CaptureThen::Review)).await,
        IpcResponse::CaptureEnded
    );
    let v = until(&mut sub, |v| v.draft.is_some()).await;
    assert_eq!(v.draft.as_deref(), Some("pon la serie"));
    assert_eq!(v.activity, UserActivity::Idle);

    start_take(&mut sub).await;
    speak(&rig, 1000).await;
    assert_eq!(
        ask(&mut sub, end(CaptureThen::Discard)).await,
        IpcResponse::CaptureEnded
    );
    until(&mut sub, |v| v.activity == UserActivity::Idle).await;
    settle().await;

    assert!(posted(&rig).is_empty(), "Review and Discard never send");
    assert_eq!(
        rig.link.log().count("end"),
        1,
        "a discarded take closes without `end`"
    );
    assert_eq!(rig.mic.opens(), 2);
    assert!(
        rig.health.conversation().draft.is_none(),
        "a new take clears it"
    );
    no_dictation_left(&rig).await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn a_take_under_250_ms_is_discarded_even_with_send() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 100).await;
    assert_eq!(
        ask(&mut sub, end(CaptureThen::Send)).await,
        IpcResponse::CaptureEnded
    );
    until(&mut sub, |v| v.activity == UserActivity::Idle).await;
    settle().await;
    assert!(posted(&rig).is_empty());
    assert_eq!(rig.link.log().count("end"), 0);
    assert_eq!(rig.health.snapshot().stats.captures_discarded, 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn closing_the_connection_closes_and_discards_the_take() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 1000).await;
    drop(sub);
    eventually(Duration::from_secs(5), || !rig.mic.is_open()).await;
    settle().await;
    let v = rig.health.conversation();
    assert_eq!((v.activity, v.draft), (UserActivity::Idle, None));
    assert!(posted(&rig).is_empty());
    assert_eq!(rig.health.snapshot().stats.captures_discarded, 1);
    no_dictation_left(&rig).await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn nothing_heard_for_5_s_cuts_to_review() {
    // No partial while recording (green-house in silence): only the final after `end`.
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    let t0 = tokio::time::Instant::now();
    let watch = async {
        let v = until(&mut sub, |v| v.notice == Some(Notice::SilenceCut)).await;
        (v, t0.elapsed())
    };
    let ((v, cut_after), ()) = tokio::join!(watch, speak(&rig, 7000));
    assert!(
        cut_after >= Duration::from_secs(5) && cut_after < Duration::from_millis(5500),
        "{cut_after:?}"
    );
    assert_ne!(v.activity, UserActivity::Recording);
    assert!(!rig.mic.is_open());
    let v = until(&mut sub, |v| v.draft.is_some()).await;
    assert_eq!(v.draft.as_deref(), Some("pon la serie"));
    assert!(posted(&rig).is_empty(), "an automatic cut never sends");
    assert_eq!(rig.health.snapshot().stats.captures_silence_cut, 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn the_safety_cut_closes_a_take_that_keeps_hearing() {
    let mut b = rig_with(MockConfig {
        partial_every_frames: Some(1),
        ..MockConfig::default()
    });
    // Shorter than the silence cut so the safety net is what fires.
    b.cfg.capture_safety_cut = Duration::from_secs(3);
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    let watch = async { until(&mut sub, |v| v.notice == Some(Notice::SafetyCut)).await };
    let (v, ()) = tokio::join!(watch, speak(&rig, 4000));
    assert!(!rig.mic.is_open());
    assert_eq!(v.live, "", "the live line goes with the take");
    let v = until(&mut sub, |v| v.draft.is_some()).await;
    assert_eq!(v.draft.as_deref(), Some("pon la serie"));
    assert!(posted(&rig).is_empty());
    assert_eq!(rig.health.snapshot().stats.captures_safety_cut, 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// 5 minutes at most (Sito, 2026-12-22), below the gateway's own maximum.
#[test]
fn the_safety_cut_comes_before_the_gateways_maximum() {
    let c = fogar_core::Config::default();
    assert_eq!(c.capture_safety_cut, Duration::from_secs(300));
    assert!(c.capture_safety_cut < MockConfig::default().dictation_max);
    assert!(c.dictation_end_wait > MockConfig::default().dictation_final_wait);
}

#[tokio::test(start_paused = true)]
async fn the_live_partial_shows_while_recording() {
    let mut rig = rig_with(MockConfig {
        partial_every_frames: Some(5),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    let watch = async { until(&mut sub, |v| v.live == "pon la serie").await };
    let (v, ()) = tokio::join!(watch, speak(&rig, 500));
    assert_eq!(v.activity, UserActivity::Recording);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Several sentences in one take: their finals go out as one text, joined by a space, and never
/// past what `SendText` accepts.
#[tokio::test(start_paused = true)]
async fn several_finals_are_joined_and_capped() {
    let mut rig = rig_with(MockConfig {
        dictation_final_every_frames: Some(10),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 600).await; // 30 frames: three finals
    assert_eq!(
        ask(&mut sub, end(CaptureThen::Send)).await,
        IpcResponse::CaptureEnded
    );
    until(&mut sub, |v| v.id.is_some()).await;
    assert_eq!(posted(&rig), ["pon la serie pon la serie pon la serie"]);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);

    // A long sentence with a two-byte character: capped at a char boundary.
    let long = format!("a{}", "é".repeat(3000));
    let mut rig = rig_with(MockConfig {
        transcript: long.clone(),
        dictation_final_every_frames: Some(10),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 600).await;
    assert_eq!(
        ask(&mut sub, end(CaptureThen::Review)).await,
        IpcResponse::CaptureEnded
    );
    let v = until(&mut sub, |v| v.draft.is_some()).await;
    let d = v.draft.unwrap();
    assert!(d.len() <= SEND_TEXT_MAX_BYTES && d.len() > SEND_TEXT_MAX_BYTES - 4);
    assert!(d.starts_with(&format!("{long} a")));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// The gateway ends a take on its own (10 s without audio, or its maximum): that is a cut, never a
/// send, and the device closes.
#[tokio::test(start_paused = true)]
async fn the_gateway_ending_the_take_is_a_cut_to_review() {
    let mut rig = rig_with(MockConfig {
        partial_every_frames: Some(5),
        dictation_max: Duration::from_secs(2),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    let watch = async {
        until(&mut sub, |v| {
            v.notice == Some(Notice::SafetyCut) && v.draft.is_some()
        })
        .await
    };
    let (v, ()) = tokio::join!(watch, speak(&rig, 3000));
    assert_eq!(v.draft.as_deref(), Some("pon la serie"));
    assert!(!rig.mic.is_open());
    // The person's late «Send» changes nothing.
    assert_eq!(
        ask(&mut sub, end(CaptureThen::Send)).await,
        IpcResponse::CaptureEnded
    );
    settle().await;
    assert!(posted(&rig).is_empty());
    assert_eq!(rig.link.log().count("end"), 0);
    assert_eq!(rig.health.conversation().activity, UserActivity::Idle);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// No STT at the gateway: the dictation closes 4901 before anything was heard. The take ends,
/// the transcriber shows down and takes are refused for the cooldown, then it is up again.
#[tokio::test(start_paused = true)]
async fn no_stt_ends_the_take_and_cools_down() {
    let mut rig = rig_with(MockConfig {
        voice: false,
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    let v = until(&mut sub, |v| v.transcriber == ServiceState::Down).await;
    assert_eq!((v.activity, v.draft.clone()), (UserActivity::Idle, None));
    assert_eq!(v.notice, lost(IncompleteReason::SpeechOff, false));
    assert!(!rig.mic.is_open());
    assert_eq!(
        ask(&mut sub, START).await,
        IpcResponse::CaptureRefused(CaptureRefusal::NoTranscriber)
    );
    assert_eq!(rig.mic.opens(), 1, "the refusal never touched the device");
    let t0 = tokio::time::Instant::now();
    until(&mut sub, |v| v.transcriber == ServiceState::Up).await;
    let waited = t0.elapsed();
    assert!(
        waited >= Duration::from_secs(29) && waited <= Duration::from_secs(30),
        "{waited:?}"
    );
    let s = rig.health.snapshot().stats;
    assert_eq!((s.dictations_unavailable, s.dictations_started), (1, 1));
    assert_eq!(rig.link.log().connections, 1, "never retried on its own");
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// A sentence left without its final after `end` (4901): what was heard goes at most to the
/// text box, never out, and the transcriber is not marked down.
#[tokio::test(start_paused = true)]
async fn a_hanging_sentence_is_never_sent() {
    let mut rig = rig_with(MockConfig {
        partial_every_frames: Some(5),
        dictation_hang_final: true,
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 1000).await;
    assert_eq!(
        ask(&mut sub, end(CaptureThen::Send)).await,
        IpcResponse::CaptureEnded
    );
    let v = until(&mut sub, |v| v.draft.is_some()).await;
    assert_eq!(v.draft.as_deref(), Some("pon la serie"));
    assert_eq!(v.transcriber, ServiceState::Up);
    assert_eq!(v.notice, lost(IncompleteReason::NoFinal, true));
    assert!(posted(&rig).is_empty());
    assert_eq!(rig.health.snapshot().stats.dictations_unavailable, 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

fn lost(reason: IncompleteReason, has_text: bool) -> Option<Notice> {
    Some(Notice::Incomplete { reason, has_text })
}

const REASONS: [(Said, IncompleteReason); 7] = [
    (Said::PhraseLost, IncompleteReason::PhraseLost),
    (Said::PhraseTruncated, IncompleteReason::PhraseTruncated),
    (Said::NoFinal, IncompleteReason::NoFinal),
    (Said::SpeechOff, IncompleteReason::SpeechOff),
    (Said::Replaced, IncompleteReason::Replaced),
    (Said::SttFailed, IncompleteReason::SttFailed),
    (Said::Other, IncompleteReason::Other),
];

/// A take that lost words (`said`, or a gateway before 5.22 closing without a word), ended with
/// `Send`: with something transcribed, or with nothing (`text_sent` false).
fn losing(said: Said, text_sent: bool, explains: bool) -> MockConfig {
    MockConfig {
        dictation_incomplete: Some(said),
        dictation_hang_final: !text_sent,
        dictation_explains: explains,
        ..MockConfig::default()
    }
}

/// #127: whatever the gateway lost, it is never sent and the person is told why, with what was
/// heard in the box or without it. Sending the reviewed text takes the notice away.
#[tokio::test(start_paused = true)]
async fn lost_words_are_never_sent_and_always_explained() {
    for (said, reason) in REASONS {
        for text_sent in [true, false] {
            let mut rig = rig_with(losing(said, text_sent, true)).start();
            wait_ready(&mut rig.health).await;
            let (mut sub, _) = subscribe(&rig).await;
            start_take(&mut sub).await;
            speak(&rig, 1000).await;
            ask(&mut sub, end(CaptureThen::Send)).await;
            let v = until(&mut sub, |v| v.notice.is_some()).await;
            assert_eq!(v.notice, lost(reason, text_sent), "{said:?}");
            settle().await;
            let v = rig.health.conversation();
            assert_eq!(v.notice, lost(reason, text_sent), "{said:?}");
            assert_eq!(v.draft.as_deref(), text_sent.then_some("pon la serie"));
            assert_eq!(v.activity, UserActivity::Idle);
            assert!(posted(&rig).is_empty(), "{said:?} {text_sent}");
            // Only «no speech» with nothing heard stops the next take: the others ask to repeat.
            let down = said == Said::SpeechOff && !text_sent;
            assert_eq!(v.transcriber == ServiceState::Down, down, "{said:?}");
            assert_eq!(rig.link.log().connections, 1, "never repeated on its own");
            if down {
                // There is speech again: «not available now» is no longer true.
                tokio::time::sleep(Duration::from_secs(31)).await;
                assert_eq!(rig.health.conversation().notice, None);
            }
            let send = IpcRequest::SendText {
                text: UserText("pon la serie".into()),
                interrupt: false,
            };
            assert_eq!(ask(&mut sub, send).await, IpcResponse::TextAccepted);
            let v = rig.health.conversation();
            assert_eq!((v.notice, v.draft), (None, None));
            assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
        }
    }
}

/// #127: a gateway before 5.22 sends no message: its 4901 or 1011 after `end` is enough.
#[tokio::test(start_paused = true)]
async fn a_close_that_loses_words_is_explained_without_a_message() {
    for (said, code) in [(Said::PhraseLost, 4901), (Said::SttFailed, 1011)] {
        for text_sent in [true, false] {
            let mut rig = rig_with(losing(said, text_sent, false)).start();
            wait_ready(&mut rig.health).await;
            let (mut sub, _) = subscribe(&rig).await;
            start_take(&mut sub).await;
            speak(&rig, 1000).await;
            ask(&mut sub, end(CaptureThen::Send)).await;
            let v = until(&mut sub, |v| v.notice.is_some()).await;
            assert_eq!(v.notice, lost(IncompleteReason::Other, text_sent), "{code}");
            settle().await;
            let v = rig.health.conversation();
            assert_eq!(v.draft.as_deref(), text_sent.then_some("pon la serie"));
            assert_eq!(v.transcriber, ServiceState::Up, "it came after `end`");
            assert!(posted(&rig).is_empty());
            assert_eq!(rig.link.log().closes_sent[0].0, code);
            assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
        }
    }
}

/// #127: another dictation of this device takes over before anything was heard: explained, and
/// the person may repeat it at once (no `stt_cooldown`: there is speech).
#[tokio::test(start_paused = true)]
async fn a_replaced_take_may_be_repeated_at_once() {
    use fogar_ports::gateway::{Frame, GatewayLink, LinkSession, WsRoute};
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 500).await;
    let mut other = rig
        .link
        .connect(&rig.link.addr(), WsRoute::Dictation)
        .await
        .unwrap();
    let hello = r#"{"protocol":5,"token":"test-client-key"}"#;
    other.send(Frame::Text(hello.into())).await.unwrap();
    let v = until(&mut sub, |v| v.notice.is_some()).await;
    assert_eq!(v.notice, lost(IncompleteReason::Replaced, false));
    assert!(!rig.mic.is_open());
    let v = start_take(&mut sub).await;
    assert_eq!((v.activity, v.notice), (UserActivity::Recording, None));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// #127: a half-said phrase goes to the box, except the one the gateway withheld; and why words
/// are missing weighs more than the cut that ended the take.
#[tokio::test(start_paused = true)]
async fn a_withheld_phrase_does_not_reach_the_box() {
    for (said, reason, draft) in [
        (Said::PhraseLost, IncompleteReason::PhraseLost, None),
        (
            Said::SttFailed,
            IncompleteReason::SttFailed,
            Some("pon la serie"),
        ),
    ] {
        let mut b = rig_with(MockConfig {
            partial_every_frames: Some(5),
            ..losing(said, false, true)
        });
        b.cfg.capture_safety_cut = Duration::from_secs(2);
        let mut rig = b.start();
        wait_ready(&mut rig.health).await;
        let (mut sub, _) = subscribe(&rig).await;
        start_take(&mut sub).await;
        let watch = until(&mut sub, |v| {
            v.activity == UserActivity::Idle && v.notice.is_some()
        });
        tokio::join!(watch, speak(&rig, 3000));
        settle().await;
        let v = rig.health.conversation();
        assert_eq!(v.notice, lost(reason, draft.is_some()));
        assert_eq!(v.draft.as_deref(), draft);
        assert_eq!(rig.health.snapshot().stats.captures_safety_cut, 1);
        assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
    }
}

/// #127: a system take's owner gets why, its words are not sent, and the chat never notices.
#[tokio::test(start_paused = true)]
async fn a_system_take_says_why_its_words_are_incomplete() {
    for then in [CaptureThen::Deliver, CaptureThen::Send] {
        for text_sent in [true, false] {
            let mut rig = rig_with(losing(Said::PhraseTruncated, text_sent, true)).start();
            wait_ready(&mut rig.health).await;
            let (mut app, _) = subscribe(&rig).await;
            ask(&mut app, start(CaptureMode::Hold, CaptureThen::Deliver)).await;
            let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 1000)).await;
            tx(&mut app, &end(then)).await;
            let (got, ()) = heard(&mut app, Duration::from_secs(20), async {}).await;
            let text = if text_sent { "pon la serie" } else { "" };
            assert_eq!(dictated(&got), [(text, true)]);
            assert!(got.iter().any(|r| matches!(r, IpcResponse::Dictated(d)
                if d.incomplete == Some(IncompleteReason::PhraseTruncated))));
            assert!(posted(&rig).is_empty());
            let v = rig.health.conversation();
            assert_eq!((v.notice, v.draft.as_deref()), (None, None));
            assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
        }
    }
}

/// The key revoked mid-take (4200): the take ends, nothing is sent, nothing reconnects.
#[tokio::test(start_paused = true)]
async fn a_revoked_dictation_ends_the_take_and_never_reconnects() {
    let mut rig = rig_with(MockConfig {
        partial_every_frames: Some(5),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 500).await;
    assert_eq!(rig.link.close_all(4200, "credential revoked"), 1);
    let watch = async { until(&mut sub, |v| v.activity == UserActivity::Idle).await };
    let (v, ()) = tokio::join!(watch, speak(&rig, 200));
    assert!(!rig.mic.is_open());
    // What was heard (a partial) is offered for review, never sent.
    assert_eq!(v.draft.as_deref(), Some("pon la serie"));
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert!(posted(&rig).is_empty());
    assert_eq!(rig.link.log().connections, 1);
    assert_eq!(rig.mic.opens(), 1);
    assert_eq!(rig.health.snapshot().stats.dictation_failures, 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// While the previous take still waits for its final, a new one is refused busy (a new
/// connect would close the old one with 4901 and lose its words).
#[tokio::test(start_paused = true)]
async fn busy_while_the_previous_dictation_is_open() {
    let mut rig = rig_with(MockConfig {
        partial_every_frames: Some(5),
        dictation_hang_final: true,
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 1000).await;
    assert_eq!(
        ask(&mut sub, end(CaptureThen::Review)).await,
        IpcResponse::CaptureEnded
    );
    assert_eq!(
        ask(&mut sub, START).await,
        IpcResponse::CaptureRefused(CaptureRefusal::Busy)
    );
    assert_eq!(rig.mic.opens(), 1);
    until(&mut sub, |v| v.draft.is_some()).await;
    start_take(&mut sub).await;
    assert_eq!(rig.link.log().connections, 2);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// The `/events` link dropping (or a sign-out) closes the take and discards its dictation.
#[tokio::test(start_paused = true)]
async fn a_dropped_link_closes_the_take_and_nothing_reopens_it() {
    let mut b = rig_with(MockConfig::default());
    // Only the dropped link may end this take (the link sees a silent stream after 40 s).
    b.cfg.capture_silence_cut = Duration::from_secs(600);
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 500).await;
    rig.hub.go_silent();
    let watch = async { until(&mut sub, |v| v.activity == UserActivity::Idle).await };
    let (v, ()) = tokio::join!(watch, speak(&rig, 60_000));
    assert_eq!(v.draft, None);
    assert!(!rig.mic.is_open());
    wait_ready(&mut rig.health).await;
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(rig.mic.opens(), 1);
    assert!(!rig.mic.is_open());
    assert!(posted(&rig).is_empty());
    assert_eq!(rig.link.log().count("end"), 0);
    no_dictation_left(&rig).await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn signing_out_closes_the_take() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 500).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    tx(&mut c, &IpcRequest::Logout).await;
    let v = until(&mut sub, |v| {
        v.activity == UserActivity::Idle && v.transcriber == ServiceState::Unknown
    })
    .await;
    assert_eq!(v.draft, None);
    assert!(!rig.mic.is_open());
    assert!(posted(&rig).is_empty());
    no_dictation_left(&rig).await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Review of #101 (security): a draft nobody sent belongs to the account that dictated it. The
/// next person to sign in gets none of it in their first view.
#[tokio::test(start_paused = true)]
async fn the_draft_does_not_outlive_the_account() {
    let b = rig_with(MockConfig::default());
    b.routes.set(
        "POST",
        "/auth/login",
        201,
        r#"{"client_id":"c-b","token":"token-b","scopes":["conversations:read","conversations:write"],"user":{"id":"u-b","username":"joan","display_name":"Joan","role":"member"},"home":{"id":"home","name":"green-house"}}"#,
    );
    b.routes.set("POST", "/auth/logout", 204, "");
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 1000).await;
    // Nothing more is heard: the silence cut leaves both a draft and its notice.
    let v = until(&mut sub, |v| v.draft.is_some()).await;
    assert_eq!(v.draft.as_deref(), Some("pon la serie"));
    assert_eq!(v.notice, Some(Notice::SilenceCut));

    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert!(matches!(
        c.request(IpcRequest::Logout).await,
        Some(IpcResponse::LoggedOut { .. })
    ));
    wait_state(&mut rig.health, |v| v.state == LinkState::NotPaired).await;
    let login = IpcRequest::Login(Box::new(LoginForm {
        address: "127.0.0.1".into(),
        username: "joan".into(),
        password: Password::parse("la-de-joan"),
        new_password: None,
    }));
    let r = c.request(login).await;
    assert!(matches!(r, Some(IpcResponse::LoggedIn(_))), "{r:?}");
    wait_ready(&mut rig.health).await;

    let (_sub, v) = subscribe(&rig).await;
    assert_eq!((v.draft, v.notice, v.live.as_str()), (None, None, ""));
    assert!(posted(&rig).is_empty());
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Audio the dictation cannot take fast enough is never dropped silently: the take is cut to
/// Review.
#[tokio::test(start_paused = true)]
async fn a_full_audio_queue_cuts_the_take_to_review() {
    let mut rig = rig_with(MockConfig {
        partial_every_frames: Some(5),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    rig.link.set_uplink_delay(Some(Duration::from_millis(100)));
    let watch = async { until(&mut sub, |v| v.activity != UserActivity::Recording).await };
    let (_, ()) = tokio::join!(watch, speak(&rig, 10_000));
    assert!(!rig.mic.is_open());
    assert_eq!(rig.health.snapshot().stats.dictation_audio_cuts, 1);
    let v = until(&mut sub, |v| v.draft.is_some()).await;
    assert_eq!(v.draft.as_deref(), Some("pon la serie"));
    assert_eq!(v.notice, lost(IncompleteReason::Other, true));
    assert!(posted(&rig).is_empty());
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// #127: the link goes away mid-take: its words go with it, and the chat says so until the person
/// moves on to another conversation.
#[tokio::test(start_paused = true)]
async fn a_take_lost_with_the_link_is_explained() {
    let mut rig = rig_with(MockConfig {
        partial_every_frames: Some(5),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 500).await;
    rig.hub.drop_streams();
    let v = until(&mut sub, |v| v.activity == UserActivity::Idle).await;
    assert_eq!(v.notice, lost(IncompleteReason::Other, false));
    assert!(!rig.mic.is_open() && posted(&rig).is_empty());
    wait_ready(&mut rig.health).await;
    ask(&mut sub, IpcRequest::NewConversation { agent: None }).await;
    assert_eq!(rig.health.conversation().notice, None);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// #127: a 4011 after words were heard: the app that dictated is told that they are not whole.
#[tokio::test(start_paused = true)]
async fn a_system_take_closed_4011_with_words_is_incomplete() {
    let mut rig = rig_with(MockConfig {
        partial_every_frames: Some(5),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    ask(&mut app, start(CaptureMode::Hold, CaptureThen::Deliver)).await;
    let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 500)).await;
    assert_eq!(rig.link.close_all(4011, "missing scope"), 1);
    let (got, ()) = heard(&mut app, Duration::from_secs(5), async {}).await;
    assert!(got.iter().any(|r| matches!(r, IpcResponse::Dictated(d)
        if d.text == "pon la serie" && d.incomplete == Some(IncompleteReason::Other))));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Review M2: a read-only account (no `conversations:write`), as the real gateway has it: the
/// REST writes answer 403 and `/speech/dictation` closes its handshake 4011. The transcriber is
/// not shown up and a take is refused before the microphone opens.
#[tokio::test(start_paused = true)]
async fn a_read_only_account_cannot_dictate() {
    let rig = rig_with(MockConfig {
        missing_scope: true,
        ..MockConfig::default()
    });
    rig.hub.missing_scope(Scope::Write);
    let mut rig = rig.start();
    wait_ready(&mut rig.health).await;
    let (mut sub, first) = subscribe(&rig).await;
    let v = if first.read_only {
        first
    } else {
        until(&mut sub, |v| v.read_only).await
    };
    assert_eq!(v.transcriber, ServiceState::Unknown);
    assert_eq!(
        ask(&mut sub, START).await,
        IpcResponse::CaptureRefused(CaptureRefusal::NoTranscriber)
    );
    assert_eq!((rig.mic.opens(), rig.link.log().connections), (0, 0));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Review M2: a dictation closed 4011 (the scope was taken away, or `/auth/me` did not say)
/// marks the account read-only like a REST `403 missing_scope`: the take ends, nothing is
/// sent, and the next take is refused without touching the microphone.
#[tokio::test(start_paused = true)]
async fn a_dictation_closed_4011_makes_the_account_read_only() {
    let mut rig = rig_with(MockConfig {
        missing_scope: true,
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut sub, first) = subscribe(&rig).await;
    assert_eq!(
        (first.read_only, first.transcriber),
        (false, ServiceState::Up)
    );
    start_take(&mut sub).await;
    let v = until(&mut sub, |v| v.read_only).await;
    assert_eq!(
        (v.activity, v.transcriber, v.draft.clone()),
        (UserActivity::Idle, ServiceState::Unknown, None)
    );
    assert!(!rig.mic.is_open());
    assert_eq!(
        ask(&mut sub, START).await,
        IpcResponse::CaptureRefused(CaptureRefusal::NoTranscriber)
    );
    assert_eq!(rig.mic.opens(), 1);
    assert_eq!(rig.link.log().connections, 1, "never retried");
    assert!(posted(&rig).is_empty());
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn refusals_never_touch_the_device() {
    for (name, mic, want) in [
        (
            "not determined",
            FakeMic::not_determined(),
            CaptureRefusal::PermissionNotDetermined,
        ),
        (
            "denied",
            FakeMic::denied(),
            CaptureRefusal::PermissionDenied,
        ),
        (
            "restricted",
            FakeMic::healthy().with_permission(MicPermission::Restricted),
            CaptureRefusal::PermissionDenied,
        ),
        (
            "unknown on a platform with a model",
            FakeMic::healthy().with_permission(MicPermission::Unknown),
            CaptureRefusal::PermissionNotDetermined,
        ),
        (
            "no capture",
            FakeMic::minimal(),
            CaptureRefusal::NoMicrophone,
        ),
        // "No transcriber" comes only after a 4901: `no_stt_ends_the_take_and_cools_down`.
    ] {
        let mut b = rig_with(MockConfig::default());
        b.mic = mic;
        let mut rig = b.start();
        wait_ready(&mut rig.health).await;
        let (mut sub, _) = subscribe(&rig).await;
        assert_eq!(
            ask(&mut sub, START).await,
            IpcResponse::CaptureRefused(want),
            "{name}"
        );
        assert_eq!((rig.mic.opens(), rig.mic.prompts()), (0, 0), "{name}");
        assert_eq!(rig.link.log().connections, 0, "{name}");
        assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
    }
}

#[tokio::test(start_paused = true)]
async fn a_start_while_offline_is_refused() {
    let mut b = rig_with(MockConfig::default());
    b.secrets = std::sync::Arc::new(fogar_testkit::MemorySecretStore::default());
    let mut rig = b.start();
    wait_state(&mut rig.health, |v| {
        v.state == fogar_core::LinkState::NotPaired
    })
    .await;
    let (mut sub, first) = subscribe(&rig).await;
    assert_eq!(first.transcriber, ServiceState::Unknown);
    assert_eq!(
        ask(&mut sub, START).await,
        IpcResponse::CaptureRefused(CaptureRefusal::NotReady)
    );
    assert_eq!(rig.mic.opens(), 0);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn uid_only_peers_and_unsubscribed_connections_cannot_open_a_take() {
    let mut b = rig_with(MockConfig::default());
    b.signed_peer = false;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    for req in [
        START,
        IpcRequest::RequestMicPermission,
        end(CaptureThen::Send),
    ] {
        assert_eq!(
            c.request(req).await,
            Some(IpcResponse::Refused {
                reason: "needs the signed Fogar app"
            })
        );
    }
    assert_eq!((rig.mic.opens(), rig.mic.permission_requests()), (0, 0));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);

    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(START).await,
        Some(IpcResponse::CaptureRefused(CaptureRefusal::NotSubscribed))
    );
    assert_eq!(rig.mic.opens(), 0);
    assert_eq!(rig.health.snapshot().stats.captures_refused_unsubscribed, 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn one_take_at_a_time_and_no_text_while_recording() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut a, _) = subscribe(&rig).await;
    let (mut b, _) = subscribe(&rig).await;
    start_take(&mut a).await;
    assert_eq!(
        ask(&mut b, START).await,
        IpcResponse::CaptureRefused(CaptureRefusal::Busy)
    );
    assert_eq!(
        ask(&mut a, START).await,
        IpcResponse::CaptureRefused(CaptureRefusal::Busy),
        "the same connection pressing again keeps its take"
    );
    assert!(rig.mic.is_open());
    assert_eq!(
        ask(
            &mut b,
            IpcRequest::SendText {
                text: UserText("hola".into()),
                interrupt: false,
            }
        )
        .await,
        IpcResponse::TextRefused(TextRefusal::Recording)
    );
    assert_eq!(rig.mic.opens(), 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
    assert!(!rig.mic.is_open(), "stopping the agent closes the take");
    let link = rig.link.clone();
    eventually(Duration::from_secs(30), || link.live_server_tasks() == 0).await;
}

/// Issue #26: once `CaptureStarted` is answered, no view with another activity may follow
/// while the take is open, even with another device's turn streaming at that moment.
#[tokio::test(start_paused = true)]
async fn the_recording_view_is_published_before_capture_started() {
    let mut rig = rig_with(MockConfig {
        partial_every_frames: Some(5),
        ..MockConfig::default()
    })
    .start();
    rig.hub.seed_conversation("c-1", "Serie");
    rig.hub.set_reply(
        &["uno ", "dos ", "tres ", "cuatro "],
        Duration::from_millis(200),
    );
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    assert_eq!(
        ask(&mut sub, IpcRequest::OpenConversation { id: "c-1".into() }).await,
        IpcResponse::ConversationOpened
    );
    rig.hub.other_device_send("c-1", "pon la serie");
    tx(&mut sub, &START).await;
    loop {
        match sub.next().await {
            Some(IpcResponse::Conversation(_)) => {}
            Some(IpcResponse::CaptureStarted) => break,
            other => panic!("{other:?}"),
        }
    }
    assert_eq!(
        rig.health.conversation().activity,
        UserActivity::Recording,
        "published before the answer"
    );
    let mut pushes = 0;
    let watch = async {
        while let Ok(Some(r)) = tokio::time::timeout(Duration::from_secs(2), sub.next()).await {
            match r {
                IpcResponse::Conversation(v) => {
                    assert_eq!(v.activity, UserActivity::Recording);
                    pushes += 1;
                }
                IpcResponse::CaptureLevel(_) => {}
                other => panic!("{other:?}"),
            }
        }
    };
    tokio::join!(watch, speak(&rig, 1000));
    assert!(pushes >= 1, "the recording view itself is pushed");
    assert!(rig.mic.is_open());
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn gateway_traffic_alone_never_opens_the_microphone() {
    let mut rig = rig_with(MockConfig::default()).start();
    rig.hub.seed_conversation("c-1", "Serie");
    rig.hub.set_config(|c| c.audio_to_all = true);
    wait_ready(&mut rig.health).await;
    let (_sub, _) = subscribe(&rig).await;
    for i in 0..5u64 {
        rig.hub.push("c-1", "hola", true);
        rig.hub.other_device_send("c-1", "pon la serie");
        tokio::time::sleep(Duration::from_secs(2)).await;
        if i % 2 == 0 {
            rig.hub.drop_streams();
        } else {
            rig.hub.go_silent();
        }
        tokio::time::sleep(Duration::from_secs(60)).await;
    }
    wait_ready(&mut rig.health).await;
    assert_eq!((rig.mic.opens(), rig.mic.permission_requests()), (0, 0));
    assert_eq!(rig.link.log().connections, 0, "no dictation without a take");
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Review M1: a take waiting for its final (`Transcribing`) whose `/events` link drops is
/// discarded: its dictation closes the socket at once, and once the link is back a new take
/// opens (not `Busy`).
#[tokio::test(start_paused = true)]
async fn a_dropped_link_while_transcribing_stops_the_dictation() {
    let mut b = rig_with(MockConfig {
        partial_every_frames: Some(5),
        dictation_hang_final: true,
        // The gateway would hold the socket open for two minutes after `end`.
        dictation_final_wait: Duration::from_secs(120),
        ..MockConfig::default()
    });
    // Longer than the 40 s the link needs to see the silent stream.
    b.cfg.dictation_end_wait = Duration::from_secs(120);
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let (mut sub, _) = subscribe(&rig).await;
    start_take(&mut sub).await;
    speak(&rig, 1000).await;
    assert_eq!(
        ask(&mut sub, end(CaptureThen::Review)).await,
        IpcResponse::CaptureEnded
    );
    until(&mut sub, |v| v.activity == UserActivity::Transcribing).await;
    rig.hub.go_silent(); // `Down` after `events_read_timeout` (40 s)
    let v = until(&mut sub, |v| v.activity == UserActivity::Idle).await;
    assert_eq!(v.draft, None, "discarded");
    let t0 = tokio::time::Instant::now();
    eventually(Duration::from_secs(5), || rig.link.log().client_closes == 1).await;
    no_dictation_left(&rig).await;
    assert!(t0.elapsed() <= Duration::from_secs(2), "{:?}", t0.elapsed());
    wait_ready(&mut rig.health).await;
    let v = start_take(&mut sub).await;
    assert_eq!(v.activity, UserActivity::Recording, "not Busy");
    assert_eq!(rig.link.log().connections, 2);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Review M1: signing out or stopping the agent while `Transcribing` closes the dictation (the
/// old account's token does not live on).
#[tokio::test(start_paused = true)]
async fn signing_out_or_stopping_while_transcribing_closes_the_dictation() {
    let cfg = MockConfig {
        partial_every_frames: Some(5),
        dictation_hang_final: true,
        dictation_final_wait: Duration::from_secs(120),
        ..MockConfig::default()
    };
    for logout in [true, false] {
        let mut rig = rig_with(cfg.clone()).start();
        wait_ready(&mut rig.health).await;
        let (mut sub, _) = subscribe(&rig).await;
        start_take(&mut sub).await;
        speak(&rig, 1000).await;
        assert_eq!(
            ask(&mut sub, end(CaptureThen::Review)).await,
            IpcResponse::CaptureEnded
        );
        until(&mut sub, |v| v.activity == UserActivity::Transcribing).await;
        let t0 = tokio::time::Instant::now();
        if logout {
            let mut c = rig.ipc.as_ref().unwrap().client().await;
            tx(&mut c, &IpcRequest::Logout).await;
            until(&mut sub, |v| v.activity == UserActivity::Idle).await;
            eventually(Duration::from_secs(5), || rig.link.log().client_closes == 1).await;
            assert!(t0.elapsed() <= Duration::from_secs(2), "{:?}", t0.elapsed());
            assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
        } else {
            assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
            assert_eq!(
                rig.link.log().client_closes,
                1,
                "a close frame, not an abort"
            );
        }
        let link = rig.link.clone();
        eventually(Duration::from_secs(5), || link.live_server_tasks() == 0).await;
    }
}

// ---- S10: system takes, modes and the level (spec «FGA Spec S10», R1-R9) ------------------

fn start(mode: CaptureMode, then: CaptureThen) -> IpcRequest {
    IpcRequest::CaptureStart {
        gesture: CaptureGesture::Hold,
        mode,
        then,
    }
}

/// Everything pushed to `c` while `f` runs and `after` more.
async fn heard<T>(
    c: &mut FakeIpcClient,
    after: Duration,
    f: impl Future<Output = T>,
) -> (Vec<IpcResponse>, T) {
    let mut got = Vec::new();
    let f = async {
        let r = f.await;
        tokio::time::sleep(after).await;
        r
    };
    tokio::pin!(f);
    loop {
        tokio::select! {
            biased;
            r = c.next() => match r {
                Some(r) => got.push(r),
                None => return (got, f.await),
            },
            r = &mut f => return (got, r),
        }
    }
}

/// Silence for `ms` milliseconds (the device keeps delivering quiet chunks).
async fn hush(rig: &Rig, ms: u64) {
    for _ in 0..ms / 20 {
        rig.mic.push_all(tone_chunks(1, 0.0));
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// The takes' `Dictated`s in `got`, as `(text, partial)`.
fn dictated(got: &[IpcResponse]) -> Vec<(&str, bool)> {
    got.iter()
        .filter_map(|r| match r {
            IpcResponse::Dictated(d) => Some((d.text.as_str(), d.partial)),
            _ => None,
        })
        .collect()
}

fn levels(got: &[IpcResponse]) -> usize {
    got.iter()
        .filter(|r| matches!(r, IpcResponse::CaptureLevel(_)))
        .count()
}

fn place(got: &[IpcResponse], pred: impl Fn(&IpcResponse) -> bool) -> usize {
    got.iter().position(pred).unwrap()
}

fn shows(r: &IpcResponse, a: UserActivity) -> bool {
    matches!(r, IpcResponse::Conversation(v) if v.activity == a)
}

/// R2, R3, R5, R7: the words and the level reach only the connection that dictates, once and
/// before the view leaves the take; the chat (its draft included) never notices.
#[tokio::test(start_paused = true)]
async fn a_system_take_answers_its_owner_only_and_leaves_the_chat_alone() {
    let mut rig = rig_with(MockConfig {
        partial_every_frames: Some(5),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut chat, _) = subscribe(&rig).await;
    // A draft waits in the chat's box.
    start_take(&mut chat).await;
    speak(&rig, 500).await;
    ask(&mut chat, end(CaptureThen::Review)).await;
    until(&mut chat, |v| v.draft.is_some()).await;

    let (mut app, _) = subscribe(&rig).await;
    let take = async {
        assert_eq!(
            ask(&mut app, start(CaptureMode::Hold, CaptureThen::Deliver)).await,
            IpcResponse::CaptureStarted
        );
        // A voice that moves: an unchanged level is not pushed again.
        let voice = async {
            for i in 1..=50u8 {
                rig.mic.push_all(tone_chunks(1, f32::from(i) / 100.0));
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        };
        let (got, ()) = heard(&mut app, Duration::ZERO, voice).await;
        assert!((5..=15).contains(&levels(&got)), "{}", levels(&got));
        assert_eq!(dictated(&got), []);
        // A last loud chunk right before the end: its level must not follow the closed mic.
        tokio::time::sleep(Duration::from_millis(100)).await;
        rig.mic.push_all(tone_chunks(1, 1.0));
        tx(&mut app, &end(CaptureThen::Deliver)).await;
        heard(&mut app, Duration::from_secs(20), async {}).await.0
    };
    let (seen, mine) = heard(&mut chat, Duration::ZERO, take).await;

    assert_eq!(dictated(&mine), [("pon la serie", false)]);
    let ended = place(&mine, |r| *r == IpcResponse::CaptureEnded);
    assert_eq!(
        levels(&mine[ended..]),
        0,
        "no level once the microphone closed"
    );
    assert!(
        place(&mine, |r| matches!(r, IpcResponse::Dictated(_)))
            < place(&mine, |r| shows(r, UserActivity::Idle)),
        "{mine:?}"
    );
    assert!(seen.iter().any(|r| shows(r, UserActivity::Recording)));
    for r in seen.iter().chain(&mine) {
        match r {
            IpcResponse::Conversation(v) => {
                assert_eq!(v.live, "");
                assert_eq!(v.draft.as_deref(), Some("pon la serie"), "the chat's own");
                assert_eq!(v.notice, None);
                assert!(v.entries.is_empty());
            }
            _ => assert!(!seen.contains(r), "{r:?}"),
        }
    }
    assert!(posted(&rig).is_empty());
    no_dictation_left(&rig).await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// `Auto` ends by itself, as the person's own end, `silence_ms` after the last voice; with
/// `Send` it sends (Sito, 2026-12-17).
#[tokio::test(start_paused = true)]
async fn auto_ends_on_silence_as_the_persons_own_end() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    let auto = CaptureMode::Auto { silence_ms: 1500 };
    for then in [CaptureThen::Deliver, CaptureThen::Send] {
        assert_eq!(
            ask(&mut app, start(auto, then)).await,
            IpcResponse::CaptureStarted
        );
        // Not before the person says something: the key's click is no voice.
        let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 40)).await;
        let (_, ()) = heard(&mut app, Duration::ZERO, hush(&rig, 2000)).await;
        assert!(rig.mic.is_open());
        let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 600)).await;
        let (_, ()) = heard(&mut app, Duration::ZERO, hush(&rig, 1300)).await;
        assert!(
            rig.mic.is_open(),
            "{then:?}: a pause shorter than its silence"
        );
        let (got, ()) = heard(&mut app, Duration::from_secs(5), hush(&rig, 300)).await;
        assert!(!rig.mic.is_open(), "{then:?}");
        for r in &got {
            assert!(!matches!(r, IpcResponse::Conversation(v) if v.notice.is_some()));
        }
        if then == CaptureThen::Deliver {
            assert_eq!(dictated(&got), [("pon la serie", false)]);
            assert!(posted(&rig).is_empty());
        } else {
            assert_eq!(dictated(&got), []);
            assert_eq!(posted(&rig), ["pon la serie"]);
        }
        no_dictation_left(&rig).await;
    }
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// R6, R8: the 5 s cut ends an `Auto` take whose silence never comes (here, a stalled microphone
/// would do the same); a cut never sends, and it marks the words partial.
#[tokio::test(start_paused = true)]
async fn the_silence_cut_ends_auto_and_never_sends() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    for (mode, then) in [
        (CaptureMode::Auto { silence_ms: 1000 }, CaptureThen::Deliver),
        (CaptureMode::Auto { silence_ms: 1000 }, CaptureThen::Send),
    ] {
        assert_eq!(
            ask(&mut app, start(mode, then)).await,
            IpcResponse::CaptureStarted
        );
        let (got, ()) = heard(&mut app, Duration::from_secs(20), hush(&rig, 5500)).await;
        assert!(!rig.mic.is_open(), "{mode:?}");
        if then == CaptureThen::Deliver {
            assert_eq!(dictated(&got), [("pon la serie", true)], "{mode:?}");
        } else {
            assert_eq!(dictated(&got), []);
            let v = rig.health.conversation();
            assert_eq!(v.draft.as_deref(), Some("pon la serie"));
        }
        no_dictation_left(&rig).await;
    }
    assert!(posted(&rig).is_empty());
    assert_eq!(rig.health.snapshot().stats.captures_silence_cut, 2);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Sito, 2026-12-22: hands free or with the key held, only the person ends the take, however
/// long the pause; the safety cut stays.
#[tokio::test(start_paused = true)]
async fn a_pause_does_not_end_a_held_or_hands_free_take() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    for (mode, then) in [
        (CaptureMode::HandsFree, CaptureThen::Deliver),
        (CaptureMode::Hold, CaptureThen::Deliver),
        (CaptureMode::HandsFree, CaptureThen::Send),
    ] {
        ask(&mut app, start(mode, then)).await;
        let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 500)).await;
        let (got, ()) = heard(&mut app, Duration::ZERO, hush(&rig, 120_000)).await;
        assert!(rig.mic.is_open(), "{mode:?}");
        assert_eq!(dictated(&got), []);
        // Left open, the safety cut ends it, and it never sends.
        let (got, ()) = heard(&mut app, Duration::ZERO, hush(&rig, 185_000)).await;
        assert!(!rig.mic.is_open(), "{mode:?}");
        if then == CaptureThen::Deliver {
            assert_eq!(dictated(&got), [("pon la serie", true)], "{mode:?}");
        }
        no_dictation_left(&rig).await;
    }
    assert!(posted(&rig).is_empty());
    let stats = rig.health.snapshot().stats;
    assert_eq!(
        (stats.captures_silence_cut, stats.captures_safety_cut),
        (0, 3)
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// R1: `SetCaptureMode` changes the owner's open take and never opens one.
#[tokio::test(start_paused = true)]
async fn the_mode_changes_only_on_the_owners_open_take() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    let (mut other, _) = subscribe(&rig).await;
    let set = |mode| IpcRequest::SetCaptureMode { mode };
    let auto = CaptureMode::Auto { silence_ms: 1000 };
    let refused = |r| matches!(r, IpcResponse::Refused { .. });
    assert!(refused(ask(&mut app, set(auto)).await));
    assert_eq!(rig.mic.opens(), 0);

    ask(&mut app, start(CaptureMode::Hold, CaptureThen::Deliver)).await;
    assert!(refused(ask(&mut other, set(auto)).await));
    let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 200)).await;
    assert_eq!(ask(&mut app, set(auto)).await, IpcResponse::CaptureModeSet);
    assert_eq!(
        ask(&mut app, set(CaptureMode::HandsFree)).await,
        IpcResponse::CaptureModeSet
    );
    let (_, ()) = heard(&mut app, Duration::ZERO, hush(&rig, 20_000)).await;
    assert!(rig.mic.is_open(), "hands free: a pause does not end it");
    assert_eq!(ask(&mut app, set(auto)).await, IpcResponse::CaptureModeSet);
    let (got, ()) = heard(&mut app, Duration::from_secs(5), hush(&rig, 100)).await;
    assert_eq!(dictated(&got), [("pon la serie", false)]);
    assert!(refused(ask(&mut app, set(auto)).await), "the take is over");
    assert_eq!(rig.mic.opens(), 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// R5: one `Dictated`, and only one, for the ends that leave no words.
#[tokio::test(start_paused = true)]
async fn every_end_without_words_answers_once() {
    for case in ["short", "discard", "link", "failed", "stop"] {
        let mut b = rig_with(MockConfig::default());
        b.cfg.capture_silence_cut = Duration::from_secs(600);
        let mut rig = b.start();
        wait_ready(&mut rig.health).await;
        let (mut app, _) = subscribe(&rig).await;
        ask(&mut app, start(CaptureMode::Hold, CaptureThen::Deliver)).await;
        let ms = if case == "short" { 100 } else { 500 };
        let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, ms)).await;
        let wait = Duration::from_secs(20);
        let (got, partial) = match case {
            "short" => {
                tx(&mut app, &end(CaptureThen::Deliver)).await;
                (heard(&mut app, wait, async {}).await.0, false)
            }
            "discard" => {
                tx(&mut app, &end(CaptureThen::Discard)).await;
                (heard(&mut app, wait, async {}).await.0, false)
            }
            "link" => {
                rig.hub.go_silent();
                let got = heard(&mut app, wait, speak(&rig, 60_000)).await.0;
                (got, true)
            }
            "failed" => {
                assert_eq!(rig.link.close_all(4200, "credential revoked"), 1);
                (heard(&mut app, wait, speak(&rig, 200)).await.0, true)
            }
            _ => {
                let stop = rig.agent.shutdown(Duration::from_secs(5));
                let (got, report) = heard(&mut app, Duration::ZERO, stop).await;
                assert!(report.clean);
                assert_eq!(dictated(&got), [("", true)], "{case}");
                continue;
            }
        };
        assert_eq!(dictated(&got), [("", partial)], "{case}");
        assert!(
            place(&got, |r| matches!(r, IpcResponse::Dictated(_)))
                < place(&got, |r| shows(r, UserActivity::Idle)),
            "{case}"
        );
        assert!(!rig.mic.is_open() && posted(&rig).is_empty());
        assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
    }
}

/// A system take the person ends with `Send` goes to Fogar; one that cannot be sent goes back to
/// its owner, never to the chat's box.
#[tokio::test(start_paused = true)]
async fn a_system_take_sent_to_fogar_or_given_back() {
    for hang in [false, true] {
        let mut rig = rig_with(MockConfig {
            partial_every_frames: Some(5),
            dictation_hang_final: hang,
            ..MockConfig::default()
        })
        .start();
        wait_ready(&mut rig.health).await;
        let (mut app, _) = subscribe(&rig).await;
        ask(&mut app, start(CaptureMode::Hold, CaptureThen::Deliver)).await;
        let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 1000)).await;
        tx(&mut app, &end(CaptureThen::Send)).await;
        let (got, ()) = heard(&mut app, Duration::from_secs(20), async {}).await;
        if hang {
            assert_eq!(dictated(&got), [("pon la serie", true)]);
            assert!(posted(&rig).is_empty());
        } else {
            assert_eq!(dictated(&got), []);
            assert_eq!(posted(&rig), ["pon la serie"]);
        }
        assert_eq!(rig.health.conversation().draft, None);
        assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
    }
}

/// R4: more than `SEND_TEXT_MAX_BYTES` is cut on a char boundary and marked partial.
#[tokio::test(start_paused = true)]
async fn a_long_dictation_is_cut_and_marked_partial() {
    let mut rig = rig_with(MockConfig {
        transcript: "ñ".repeat(3000),
        dictation_final_every_frames: Some(20),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    ask(&mut app, start(CaptureMode::Hold, CaptureThen::Deliver)).await;
    let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 1500)).await;
    tx(&mut app, &end(CaptureThen::Deliver)).await;
    let (got, ()) = heard(&mut app, Duration::from_secs(20), async {}).await;
    let [(text, true)] = dictated(&got)[..] else {
        panic!("not one partial Dictated");
    };
    assert!(text.len() <= SEND_TEXT_MAX_BYTES && text.len() > SEND_TEXT_MAX_BYTES - 4);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Words cut at the limit are never sent as if they were all: they go back to the owner.
#[tokio::test(start_paused = true)]
async fn a_dictation_cut_at_the_limit_is_not_sent() {
    let mut rig = rig_with(MockConfig {
        transcript: "ñ".repeat(3000),
        dictation_final_every_frames: Some(20),
        ..MockConfig::default()
    })
    .start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    ask(&mut app, start(CaptureMode::Hold, CaptureThen::Deliver)).await;
    let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 1500)).await;
    tx(&mut app, &end(CaptureThen::Send)).await;
    let (got, ()) = heard(&mut app, Duration::from_secs(20), async {}).await;
    assert!(matches!(dictated(&got)[..], [(_, true)]));
    assert!(posted(&rig).is_empty());
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// The chat's take keeps its 5 s cut whatever its mode.
#[tokio::test(start_paused = true)]
async fn the_chats_take_keeps_its_silence_cut_hands_free() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    ask(&mut app, start(CaptureMode::HandsFree, CaptureThen::Review)).await;
    let (_, ()) = heard(&mut app, Duration::ZERO, hush(&rig, 5500)).await;
    assert!(!rig.mic.is_open());
    assert_eq!(rig.health.snapshot().stats.captures_silence_cut, 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// R2: the owner gone while the words were on their way: nobody gets them, now or later.
#[tokio::test(start_paused = true)]
async fn the_words_of_a_gone_owner_are_dropped() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    let (mut other, _) = subscribe(&rig).await;
    ask(&mut app, start(CaptureMode::Hold, CaptureThen::Deliver)).await;
    let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 1000)).await;
    assert_eq!(
        ask(&mut app, end(CaptureThen::Deliver)).await,
        IpcResponse::CaptureEnded
    );
    drop(app);
    let (got, ()) = heard(&mut other, Duration::from_secs(20), async {}).await;
    let (mut back, v) = subscribe(&rig).await;
    let (later, ()) = heard(&mut back, Duration::from_secs(5), async {}).await;
    assert_eq!(dictated(&got), []);
    assert_eq!(dictated(&later), []);
    assert_eq!(
        (v.activity, v.draft, v.live.as_str()),
        (UserActivity::Idle, None, "")
    );
    assert!(v.entries.is_empty() && posted(&rig).is_empty());
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// A microphone that stalls is not the person's silence: `Auto` waits, and the cut that ends the
/// take does not send half a sentence.
#[tokio::test(start_paused = true)]
async fn a_stalled_microphone_never_sends() {
    let mut rig = rig_with(MockConfig::default()).start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    let auto = CaptureMode::Auto { silence_ms: 1000 };
    ask(&mut app, start(auto, CaptureThen::Send)).await;
    let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 600)).await;
    let (_, ()) = heard(&mut app, Duration::from_secs(4), async {}).await;
    assert!(rig.mic.is_open());
    let (_, ()) = heard(&mut app, Duration::from_secs(10), async {}).await;
    assert!(!rig.mic.is_open());
    assert!(posted(&rig).is_empty());
    let v = rig.health.conversation();
    assert_eq!(v.draft.as_deref(), Some("pon la serie"));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Esc after `Auto` ended the take, while its words are on their way: neither sent nor given.
#[tokio::test(start_paused = true)]
async fn a_take_can_be_thrown_away_while_transcribing() {
    for then in [CaptureThen::Send, CaptureThen::Deliver] {
        let mut rig = rig_with(MockConfig {
            // The gateway takes its time with the last sentence.
            partial_every_frames: Some(5),
            dictation_hang_final: true,
            ..MockConfig::default()
        })
        .start();
        wait_ready(&mut rig.health).await;
        let (mut app, _) = subscribe(&rig).await;
        let (mut other, _) = subscribe(&rig).await;
        let auto = CaptureMode::Auto { silence_ms: 1000 };
        ask(&mut app, start(auto, then)).await;
        let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 600)).await;
        let quiet = async {
            while rig.mic.is_open() {
                hush(&rig, 20).await;
            }
        };
        let (got, ()) = heard(&mut app, Duration::ZERO, quiet).await;
        assert_eq!(dictated(&got), []);
        assert_eq!(
            rig.health.conversation().activity,
            UserActivity::Transcribing
        );
        // Only its owner.
        ask(&mut other, end(CaptureThen::Discard)).await;
        assert_eq!(
            rig.health.conversation().activity,
            UserActivity::Transcribing
        );
        tx(&mut app, &end(CaptureThen::Discard)).await;
        let (got, ()) = heard(&mut app, Duration::from_secs(20), async {}).await;
        assert!(got.contains(&IpcResponse::CaptureEnded));
        let none: &[(&str, bool)] = if then == CaptureThen::Deliver {
            &[("", false)]
        } else {
            &[]
        };
        assert_eq!(dictated(&got), none);
        assert!(posted(&rig).is_empty());
        let v = rig.health.conversation();
        assert_eq!((v.activity, v.draft), (UserActivity::Idle, None));
        no_dictation_left(&rig).await;
        assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
    }
}

/// R6: the safety cut ends a hands-free system take that keeps hearing.
#[tokio::test(start_paused = true)]
async fn the_safety_cut_ends_a_hands_free_take() {
    let mut b = rig_with(MockConfig {
        partial_every_frames: Some(1),
        ..MockConfig::default()
    });
    b.cfg.capture_safety_cut = Duration::from_secs(3);
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    ask(
        &mut app,
        start(CaptureMode::HandsFree, CaptureThen::Deliver),
    )
    .await;
    let (got, ()) = heard(&mut app, Duration::from_secs(20), speak(&rig, 3500)).await;
    assert_eq!(dictated(&got), [("pon la serie", true)]);
    assert!(!rig.mic.is_open());
    assert_eq!(rig.health.snapshot().stats.captures_safety_cut, 1);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// The chat's draft keeps its `dictation_id` across a system take.
#[tokio::test(start_paused = true)]
async fn a_system_take_leaves_the_drafts_dictation_id() {
    let mut rig = rig_with(MockConfig {
        dictation_id: Some("d-SENTINEL-ID-7".into()),
        ..MockConfig::default()
    })
    .start();
    rig.hub.seed_conversation("c-1", "La serie");
    wait_ready(&mut rig.health).await;
    let (mut app, _) = subscribe(&rig).await;
    let open = IpcRequest::OpenConversation { id: "c-1".into() };
    assert_eq!(ask(&mut app, open).await, IpcResponse::ConversationOpened);
    start_take(&mut app).await;
    let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 500)).await;
    ask(&mut app, end(CaptureThen::Review)).await;
    until(&mut app, |v| v.draft.is_some()).await;
    ask(&mut app, start(CaptureMode::Hold, CaptureThen::Deliver)).await;
    let (_, ()) = heard(&mut app, Duration::ZERO, speak(&rig, 500)).await;
    ask(&mut app, end(CaptureThen::Deliver)).await;
    let (_, ()) = heard(&mut app, Duration::from_secs(20), async {}).await;
    let send = IpcRequest::SendText {
        text: UserText("pon la serie".into()),
        interrupt: false,
    };
    assert_eq!(ask(&mut app, send).await, IpcResponse::TextAccepted);
    settle().await;
    assert_eq!(
        rig.hub.posted_dictation_ids(),
        [Some("d-SENTINEL-ID-7".to_owned())]
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}
