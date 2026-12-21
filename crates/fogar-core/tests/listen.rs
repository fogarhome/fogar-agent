//! «Escuchar» (S4 PR 6) end to end over IPC, in paused time with the fakes: a finished reply's
//! voice comes from `POST …/messages/{id}/speech` and plays through the single output point
//! only because the person pressed Listen; one listen at a time; 404 / 503 / 403; stop,
//! replace, a live reply found in the history, a cut stream and a stalled one.
#![allow(clippy::disallowed_methods)] // the harness drives tokio's paused clock directly
#![allow(clippy::unwrap_used, clippy::expect_used)]

mod common;
use common::*;
use fogar_ports::audio::MicPermission;
use fogar_ports::ipc::{
    ActionRefusal, CaptureGesture, CaptureMode, CaptureRefusal, CaptureThen, IPC_VERSION,
    IpcRequest, IpcResponse, ListenState, ListenView, TurnView, UserText, ViewEntry,
};
use fogar_testkit::{FakeIpcClient, FakeSpeaker, MockConfig};
use std::time::Duration;

const SECOND: usize = 24_000;
/// The listen's idle deadline (`listen::IDLE`).
const IDLE: Duration = Duration::from_secs(35);

/// The mock's voice: a 440 Hz tone, PCM16 at 24 kHz (as `fogar-testkit`'s `speech_script`).
fn tone(samples: usize) -> Vec<i16> {
    (0..samples)
        .map(|i| {
            let t = i as f32 / SECOND as f32;
            ((t * 440.0 * std::f32::consts::TAU).sin() * 8000.0) as i16
        })
        .collect()
}

async fn subscribe(rig: &Rig) -> FakeIpcClient {
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    assert_eq!(
        c.request(IpcRequest::SubscribeConversation).await,
        Some(IpcResponse::ConversationSubscribed)
    );
    assert!(matches!(c.next().await, Some(IpcResponse::Conversation(_))));
    c
}

/// The answer to `r`, skipping the view pushes around it.
async fn answer(c: &mut FakeIpcClient, r: IpcRequest) -> Option<IpcResponse> {
    let mut a = c.request(r).await;
    while matches!(a, Some(IpcResponse::Conversation(_))) {
        a = c.next().await;
    }
    a
}

/// A rig whose conversation `c-1` has `hola` / `Hola, Sito.` in its history, open on screen.
/// Returns the reply's history id.
async fn open_rig(tune: impl FnOnce(&fogar_testkit::EventsHub)) -> (Rig, FakeIpcClient, String) {
    open_rig_with(FakeSpeaker::healthy(), tune).await
}

async fn open_rig_with(
    speaker: FakeSpeaker,
    tune: impl FnOnce(&fogar_testkit::EventsHub),
) -> (Rig, FakeIpcClient, String) {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.speaker = speaker;
    b.with_ipc = true;
    b.hub.seed_conversation("c-1", "Serie");
    b.hub.seed_history("c-1", "user", "hola");
    let reply = b
        .hub
        .seed_history("c-1", "assistant", "Hola, Sito.")
        .unwrap();
    tune(&b.hub);
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let mut c = subscribe(&rig).await;
    assert_eq!(
        answer(&mut c, IpcRequest::OpenConversation { id: "c-1".into() }).await,
        Some(IpcResponse::ConversationOpened)
    );
    eventually(Duration::from_secs(10), || {
        rig.health.chat().open.is_some_and(|o| o.is_live())
            && !rig.health.conversation().entries.is_empty()
    })
    .await;
    (rig, c, reply)
}

fn by_history(id: &str) -> IpcRequest {
    IpcRequest::Listen {
        conversation: "c-1".into(),
        turn_id: None,
        history_id: Some(id.into()),
    }
}

fn state(rig: &Rig) -> Option<ListenState> {
    rig.health.conversation().listen.map(|l| l.state)
}

#[tokio::test(start_paused = true)]
async fn listen_plays_the_reply_then_goes_idle() {
    let (rig, mut c, reply) = open_rig(|_| {}).await;
    assert!(
        rig.speaker.played_samples().is_empty(),
        "nothing sounds by itself"
    );
    assert_eq!(
        answer(&mut c, by_history(&reply)).await,
        Some(IpcResponse::ListenStarted)
    );
    assert_eq!(
        rig.health.conversation().listen,
        Some(ListenView::new(
            "c-1".into(),
            None,
            Some(reply.clone()),
            ListenState::Loading
        ))
    );
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::Playing)
    })
    .await;
    // The whole second of tone reached the speaker, every sample whole (odd chunks joined).
    eventually(Duration::from_secs(5), || {
        rig.speaker.played_samples().len() == SECOND
    })
    .await;
    assert_eq!(
        rig.speaker.played_samples(),
        tone(SECOND),
        "the samples, in order"
    );
    // Still sounding until the speaker drained.
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(state(&rig), Some(ListenState::Playing));
    rig.speaker.drain();
    eventually(Duration::from_secs(5), || state(&rig).is_none()).await;
    let s = rig.health.snapshot().stats;
    assert_eq!((s.listens_started, s.listens_failed), (1, 0));
    let speech = rest(&rig.routes)
        .into_iter()
        .filter(|r| r.path.ends_with("/speech"))
        .count();
    assert_eq!(speech, 1, "TTS paid once, only on press");
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn no_such_reply_and_no_voice_show_in_the_view() {
    let (rig, mut c, reply) = open_rig(|_| {}).await;
    let path = format!("/conversations/c-1/messages/{reply}/speech");
    rig.routes
        .set("POST", &path, 404, r#"{"detail":"message_not_found"}"#);
    assert_eq!(
        answer(&mut c, by_history(&reply)).await,
        Some(IpcResponse::ListenStarted)
    );
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::Unavailable)
    })
    .await;
    rig.routes
        .set("POST", &path, 503, r#"{"detail":"tts_unavailable"}"#);
    answer(&mut c, by_history(&reply)).await;
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::NoVoice)
    })
    .await;
    // The hub's own TTS switch, too (no scripted route).
    rig.routes
        .set("POST", &path, 500, r#"{"detail":"orchestrator_error"}"#);
    answer(&mut c, by_history(&reply)).await;
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::Failed)
    })
    .await;
    assert!(rig.speaker.played_samples().is_empty());
    // An entry the view does not have is refused at once.
    assert_eq!(
        answer(&mut c, by_history("nope")).await,
        Some(IpcResponse::ActionRefused(ActionRefusal::NotReady))
    );
    assert_eq!(
        answer(&mut c, IpcRequest::StopListening).await,
        Some(IpcResponse::ListenStopped)
    );
    assert_eq!(state(&rig), None);
    let s = rig.health.snapshot().stats;
    assert_eq!((s.listens_started, s.listens_failed), (3, 3));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn the_hub_without_tts_says_no_voice() {
    let (rig, mut c, reply) = open_rig(|h| h.set_config(|c| c.tts = false)).await;
    answer(&mut c, by_history(&reply)).await;
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::NoVoice)
    })
    .await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn stop_silences_and_a_new_listen_replaces_the_old() {
    let (rig, mut c, first) = open_rig(|h| {
        h.set_config(|c| c.speech_ms = 20_000);
        h.seed_history("c-1", "user", "¿y mañana?");
        h.seed_history("c-1", "assistant", "Lloverá.");
    })
    .await;
    let second = rig.hub.last_history_id("c-1").unwrap();
    answer(&mut c, by_history(&first)).await;
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::Playing)
    })
    .await;
    // Backpressure: the stream is read at the speaker's pace, never far ahead of it.
    tokio::time::sleep(Duration::from_secs(5)).await;
    let queued = rig.speaker.played_samples().len();
    assert!(queued <= 3 * SECOND, "read ahead of the speaker: {queued}");
    answer(&mut c, by_history(&second)).await;
    assert_eq!(
        rig.health.conversation().listen,
        Some(ListenView::new(
            "c-1".into(),
            None,
            Some(second.clone()),
            ListenState::Loading
        ))
    );
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::Playing)
    })
    .await;
    assert_eq!(
        answer(&mut c, IpcRequest::StopListening).await,
        Some(IpcResponse::ListenStopped)
    );
    assert_eq!(state(&rig), None);
    rig.speaker.drain();
    let after = rig.speaker.played_samples().len();
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(
        rig.speaker.played_samples().len(),
        after,
        "silent after stop"
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn the_connection_that_asked_leaving_stops_the_sound() {
    let (rig, mut c, reply) = open_rig(|h| h.set_config(|c| c.speech_ms = 20_000)).await;
    answer(&mut c, by_history(&reply)).await;
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::Playing)
    })
    .await;
    drop(c);
    eventually(Duration::from_secs(5), || state(&rig).is_none()).await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

fn last_live_turn(rig: &Rig) -> Option<TurnView> {
    rig.health
        .conversation()
        .entries
        .iter()
        .rev()
        .find_map(|e| match e {
            ViewEntry::Turn(t) if !t.turn_id.is_empty() && t.outcome.is_some() => Some(t.clone()),
            _ => None,
        })
}

fn history_reads(rig: &Rig) -> usize {
    rest(&rig.routes)
        .iter()
        .filter(|r| r.path.starts_with("/conversations/c-1/messages?"))
        .count()
}

/// Gateway 5.1.2: the `turn_end` names the reply's history id; `/speech` takes it directly.
#[tokio::test(start_paused = true)]
async fn a_live_reply_uses_the_id_its_turn_end_named() {
    let (rig, mut c, _) = open_rig(|_| {}).await;
    let send = IpcRequest::SendText {
        text: UserText("hola otra vez".into()),
        interrupt: false,
    };
    assert_eq!(answer(&mut c, send).await, Some(IpcResponse::TextAccepted));
    eventually(Duration::from_secs(10), || last_live_turn(&rig).is_some()).await;
    let t = last_live_turn(&rig).unwrap();
    let hist = rig.hub.last_history_id("c-1").unwrap();
    assert_eq!(
        t.history_id.as_deref(),
        Some(hist.as_str()),
        "from turn_end"
    );
    let reads = history_reads(&rig);
    answer(
        &mut c,
        IpcRequest::Listen {
            conversation: "c-1".into(),
            turn_id: Some(t.turn_id.clone()),
            history_id: None,
        },
    )
    .await;
    eventually(Duration::from_secs(5), || {
        rig.speaker.played_samples().len() == SECOND
    })
    .await;
    assert!(
        rest(&rig.routes)
            .iter()
            .any(|r| r.path == format!("/conversations/c-1/messages/{hist}/speech")),
    );
    assert_eq!(history_reads(&rig), reads, "no history read");
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Fallback: a `turn_end` without `message_id` (the reply reached the history late).
#[tokio::test(start_paused = true)]
async fn a_live_reply_is_found_in_the_history() {
    let (rig, mut c, _) = open_rig(|h| h.set_config(|c| c.turn_end_message_id = false)).await;
    let send = IpcRequest::SendText {
        text: UserText("hola otra vez".into()),
        interrupt: false,
    };
    assert_eq!(answer(&mut c, send).await, Some(IpcResponse::TextAccepted));
    eventually(Duration::from_secs(10), || last_live_turn(&rig).is_some()).await;
    let t = last_live_turn(&rig).unwrap();
    assert_eq!(t.history_id, None);
    let hist = rig.hub.last_history_id("c-1").unwrap();
    answer(
        &mut c,
        IpcRequest::Listen {
            conversation: "c-1".into(),
            turn_id: Some(t.turn_id.clone()),
            history_id: None,
        },
    )
    .await;
    eventually(Duration::from_secs(5), || {
        rig.speaker.played_samples().len() == SECOND
    })
    .await;
    assert!(
        rest(&rig.routes)
            .iter()
            .any(|r| r.path == format!("/conversations/c-1/messages/{hist}/speech")),
        "the reply's history id"
    );
    // Not in the history (another text there): no such reply.
    rig.routes.set(
        "GET",
        "/conversations/c-1/messages?limit=50",
        200,
        r#"{"conversation_id":"c-1","messages":[{"id":"x","role":"assistant","text":"otra"}],"has_more":false}"#,
    );
    answer(
        &mut c,
        IpcRequest::Listen {
            conversation: "c-1".into(),
            turn_id: Some(t.turn_id),
            history_id: None,
        },
    )
    .await;
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::Unavailable)
    })
    .await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn a_cut_stream_plays_what_came_and_a_stalled_one_gives_up() {
    let (rig, mut c, reply) = open_rig(|h| h.set_config(|c| c.speech_cut_after = Some(3))).await;
    answer(&mut c, by_history(&reply)).await;
    eventually(Duration::from_secs(5), || {
        rig.speaker.played_samples().len() == 3 * 2400 + 1
    })
    .await;
    rig.speaker.drain();
    eventually(Duration::from_secs(5), || state(&rig).is_none()).await;
    // Stalled after two pieces (4801 whole samples): the idle deadline ends it, counted from the
    // last byte; what came played (the speaker is drained, so only the deadline holds it).
    rig.hub.set_config(|c| {
        c.speech_cut_after = None;
        c.speech_stall_after = Some(2);
    });
    let before = rig.speaker.played_samples().len();
    answer(&mut c, by_history(&reply)).await;
    eventually(Duration::from_secs(5), || {
        rig.speaker.played_samples().len() == before + 2 * 2400 + 1
    })
    .await;
    let t0 = tokio::time::Instant::now();
    rig.speaker.drain();
    tokio::time::sleep_until(t0 + IDLE - Duration::from_millis(200)).await;
    assert_eq!(state(&rig), Some(ListenState::Playing), "still waiting");
    tokio::time::sleep_until(t0 + IDLE + Duration::from_millis(200)).await;
    assert_eq!(state(&rig), None, "given up at the idle deadline");
    assert_eq!(rig.routes.disconnects(), 1, "the stalled stream was closed");
    let s = rig.health.snapshot().stats;
    assert_eq!((s.listens_started, s.listens_failed), (2, 1));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn missing_scope_makes_the_account_read_only() {
    let (rig, mut c, reply) = open_rig(|_| {}).await;
    rig.hub.missing_scope(fogar_testkit::Scope::Write);
    answer(&mut c, by_history(&reply)).await;
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::Failed)
    })
    .await;
    assert!(rig.health.conversation().read_only);
    assert_eq!(
        answer(&mut c, by_history(&reply)).await,
        Some(IpcResponse::ActionRefused(ActionRefusal::MissingScope))
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Playing `reply` (a 20 s voice) on `c`.
async fn playing(rig: &Rig, c: &mut FakeIpcClient, reply: &str) {
    assert_eq!(
        answer(c, by_history(reply)).await,
        Some(IpcResponse::ListenStarted)
    );
    eventually(Duration::from_secs(5), || {
        state(rig) == Some(ListenState::Playing)
    })
    .await;
}

#[tokio::test(start_paused = true)]
async fn a_refused_listen_leaves_the_one_playing() {
    let (rig, mut c, reply) = open_rig(|h| h.set_config(|c| c.speech_ms = 20_000)).await;
    playing(&rig, &mut c, &reply).await;
    assert_eq!(
        answer(&mut c, by_history("nope")).await,
        Some(IpcResponse::ActionRefused(ActionRefusal::NotReady))
    );
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(state(&rig), Some(ListenState::Playing), "A keeps playing");
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn another_ipc_version_stops_the_listen() {
    let (rig, mut c, reply) = open_rig(|h| h.set_config(|c| c.speech_ms = 20_000)).await;
    playing(&rig, &mut c, &reply).await;
    assert!(matches!(
        answer(
            &mut c,
            IpcRequest::Hello {
                version: IPC_VERSION + 1
            }
        )
        .await,
        Some(IpcResponse::Hello { .. })
    ));
    eventually(Duration::from_secs(5), || state(&rig).is_none()).await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn the_view_names_the_entry_not_the_request() {
    let (rig, mut c, reply) = open_rig(|_| {}).await;
    answer(
        &mut c,
        IpcRequest::Listen {
            conversation: "c-1".into(),
            turn_id: Some("bogus".into()),
            history_id: Some(reply.clone()),
        },
    )
    .await;
    assert_eq!(
        rig.health.conversation().listen,
        Some(ListenView::new(
            "c-1".into(),
            None,
            Some(reply),
            ListenState::Loading
        ))
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn nothing_heard_is_a_failed_listen() {
    let (rig, mut c, reply) = open_rig_with(FakeSpeaker::minimal(), |_| {}).await;
    answer(&mut c, by_history(&reply)).await;
    eventually(Duration::from_secs(10), || {
        state(&rig) == Some(ListenState::Failed)
    })
    .await;
    let s = rig.health.snapshot().stats;
    assert_eq!((s.listens_started, s.listens_failed), (1, 1));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// The asked-for reply is still playing `c-1`'s voice: more of it reached the speaker.
async fn sounds_on(rig: &Rig, why: &str) {
    let before = rig.speaker.played_samples().len();
    rig.speaker.drain();
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(rig.speaker.played_samples().len() > before, "{why}: silent");
    let l = rig.health.conversation().listen.unwrap();
    assert_eq!(
        (l.conversation.as_str(), l.state),
        ("c-1", ListenState::Playing),
        "{why}"
    );
}

/// Sito 2026-12-01: a reply the person asked to hear plays to the end. Cancelling a turn,
/// opening another conversation, starting a new one or the `/events` link dropping do not stop
/// it; the view's top-level `listen` keeps naming it whatever conversation is open.
#[tokio::test(start_paused = true)]
async fn an_asked_for_reply_plays_on_through_navigation_cancel_and_a_link_drop() {
    let (rig, mut c, reply) = open_rig(|h| {
        h.set_config(|c| c.speech_ms = 20_000);
        h.seed_conversation("c-2", "Otra");
    })
    .await;
    playing(&rig, &mut c, &reply).await;
    answer(&mut c, IpcRequest::CancelTurn).await;
    sounds_on(&rig, "cancel").await;
    assert_eq!(
        answer(&mut c, IpcRequest::OpenConversation { id: "c-2".into() }).await,
        Some(IpcResponse::ConversationOpened)
    );
    eventually(Duration::from_secs(5), || {
        rig.health.conversation().id.as_deref() == Some("c-2")
    })
    .await;
    sounds_on(&rig, "another conversation open").await;
    assert_eq!(
        answer(&mut c, IpcRequest::NewConversation { agent: None }).await,
        Some(IpcResponse::ConversationOpened)
    );
    sounds_on(&rig, "a new conversation").await;
    let sessions = rig.health.snapshot().stats.sessions_started;
    rig.hub.drop_streams();
    eventually(Duration::from_secs(10), || {
        rig.health.snapshot().stats.sessions_started > sessions
    })
    .await;
    sounds_on(&rig, "the link dropped and came back").await;
    assert_eq!(
        answer(&mut c, IpcRequest::StopListening).await,
        Some(IpcResponse::ListenStopped)
    );
    assert_eq!(state(&rig), None);
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// A sign-out (here the gateway revoking the device) stops it.
#[tokio::test(start_paused = true)]
async fn a_revoked_credential_stops_the_listen() {
    let (rig, mut c, reply) = open_rig(|h| h.set_config(|c| c.speech_ms = 20_000)).await;
    playing(&rig, &mut c, &reply).await;
    rig.hub.revoke();
    eventually(Duration::from_secs(10), || state(&rig).is_none()).await;
    rig.speaker.drain();
    let after = rig.speaker.played_samples().len();
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(rig.speaker.played_samples().len(), after, "silent");
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn a_take_stops_the_listen_and_refuses_a_new_one() {
    let (rig, mut c, reply) = open_rig(|h| h.set_config(|c| c.speech_ms = 20_000)).await;
    playing(&rig, &mut c, &reply).await;
    assert_eq!(
        answer(
            &mut c,
            IpcRequest::CaptureStart {
                gesture: CaptureGesture::Toggle,
                mode: CaptureMode::Hold,
                then: CaptureThen::Review,
            }
        )
        .await,
        Some(IpcResponse::CaptureStarted)
    );
    assert_eq!(state(&rig), None, "the microphone never hears the reply");
    assert_eq!(
        answer(&mut c, by_history(&reply)).await,
        Some(IpcResponse::ActionRefused(ActionRefusal::Busy))
    );
    assert_eq!(
        answer(
            &mut c,
            IpcRequest::CaptureEnd {
                then: CaptureThen::Discard
            }
        )
        .await,
        Some(IpcResponse::CaptureEnded)
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// Review (S4 PR 6, low): a take that is refused never opens the microphone, so the reply
/// being listened to plays on.
#[tokio::test(start_paused = true)]
async fn a_refused_take_leaves_the_listen_playing() {
    let (rig, mut c, reply) = open_rig(|h| h.set_config(|c| c.speech_ms = 20_000)).await;
    playing(&rig, &mut c, &reply).await;
    rig.mic.set_permission(MicPermission::Denied);
    assert_eq!(
        answer(
            &mut c,
            IpcRequest::CaptureStart {
                gesture: CaptureGesture::Toggle,
                mode: CaptureMode::Hold,
                then: CaptureThen::Review,
            }
        )
        .await,
        Some(IpcResponse::CaptureRefused(
            CaptureRefusal::PermissionDenied
        ))
    );
    sounds_on(&rig, "a refused take").await;
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn a_live_reply_is_named_by_both_ids() {
    let (rig, mut c, _) = open_rig(|h| h.set_config(|c| c.speech_ms = 20_000)).await;
    let send = IpcRequest::SendText {
        text: UserText("hola otra vez".into()),
        interrupt: false,
    };
    assert_eq!(answer(&mut c, send).await, Some(IpcResponse::TextAccepted));
    eventually(Duration::from_secs(10), || last_live_turn(&rig).is_some()).await;
    let t = last_live_turn(&rig).unwrap();
    let hist = rig.hub.last_history_id("c-1").unwrap();
    answer(
        &mut c,
        IpcRequest::Listen {
            conversation: "c-1".into(),
            turn_id: Some(t.turn_id.clone()),
            history_id: None,
        },
    )
    .await;
    eventually(Duration::from_secs(5), || {
        state(&rig) == Some(ListenState::Playing)
    })
    .await;
    // Both ids: the live turn's, and the history id `/speech` used (found in the history), so
    // the app still matches the row once a history read turns it into `{turn_id: "", h}`.
    assert_eq!(
        rig.health.conversation().listen,
        Some(ListenView::new(
            "c-1".into(),
            Some(t.turn_id.clone()),
            Some(hist.clone()),
            ListenState::Playing
        ))
    );
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// A stalled stream given up while what came still plays out (the speaker never drained) is
/// counted as failed even if the person stops it before the play-out ends.
#[tokio::test(start_paused = true)]
async fn a_stalled_stream_stopped_during_play_out_counts_as_failed() {
    let (rig, mut c, reply) = open_rig(|h| h.set_config(|c| c.speech_stall_after = Some(2))).await;
    answer(&mut c, by_history(&reply)).await;
    eventually(Duration::from_secs(5), || {
        rig.speaker.played_samples().len() == 2 * 2400 + 1
    })
    .await;
    tokio::time::sleep(IDLE + Duration::from_secs(1)).await;
    assert_eq!(state(&rig), Some(ListenState::Playing), "still playing out");
    assert_eq!(
        rig.routes.disconnects(),
        1,
        "the stalled stream was given up"
    );
    answer(&mut c, IpcRequest::StopListening).await;
    assert_eq!(state(&rig), None);
    let s = rig.health.snapshot().stats;
    assert_eq!((s.listens_started, s.listens_failed), (1, 1));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

/// A speaker that opens but reports `!is_alive()` (issue #25): what waited for it is dropped
/// like after a failed open, so the gate never holds the stream back for good; the body is
/// read to its end and the listen, heard by nobody, ends `Failed` (not `Playing` forever with
/// `/speech` open and the device reopened forever).
#[tokio::test(start_paused = true)]
async fn a_speaker_that_opens_dead_fails_the_listen() {
    let speaker = FakeSpeaker::healthy();
    speaker.set_open_dead(true);
    let (rig, mut c, reply) =
        open_rig_with(speaker, |h| h.set_config(|c| c.speech_ms = 5_000)).await;
    answer(&mut c, by_history(&reply)).await;
    eventually(Duration::from_secs(60), || {
        state(&rig) == Some(ListenState::Failed)
    })
    .await;
    assert!(rig.speaker.played_samples().is_empty());
    let s = rig.health.snapshot().stats;
    assert!(s.playback_dead > 0, "the dead outputs were seen");
    assert_eq!((s.listens_started, s.listens_failed), (1, 1));
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}
