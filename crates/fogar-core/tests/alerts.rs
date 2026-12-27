//! Timers, reminders and their alerts (IPC v20) over IPC, in paused time against the fake gateway:
//! what the app sees, when an alert may sound, and what the person does with it.
#![allow(clippy::disallowed_methods)] // the harness drives tokio's paused clock directly
#![allow(clippy::unwrap_used, clippy::expect_used)]

mod common;
use common::*;
use fogar_ports::audio::MicPermission;
use fogar_ports::ipc::{
    ActionRefusal, AlertKind, AlertView, AutomationView, CaptureGesture, CaptureMode, CaptureThen,
    IpcRequest, IpcResponse, ListenState, OrderOutcome,
};
use fogar_testkit::{EventsHub, FakeAppOpener, FakeIpcClient, MockConfig, gateway::Planted};
use std::time::Duration;

const SOON: Duration = Duration::from_secs(2);
const MIN: Duration = Duration::from_secs(60);

/// The app: one connection that watches the alerts and shows the conversation.
struct App {
    c: FakeIpcClient,
    alerts: Option<Vec<AlertView>>,
    automations: Option<Vec<AutomationView>>,
    /// `Alerts` pushes so far.
    pushes: usize,
}

impl App {
    async fn open(rig: &Rig) -> Self {
        let mut app = Self {
            c: rig.ipc.as_ref().unwrap().client().await,
            alerts: None,
            automations: None,
            pushes: 0,
        };
        let r = app.ask(IpcRequest::SubscribeConversation).await;
        assert_eq!(r, IpcResponse::ConversationSubscribed);
        let r = app.ask(IpcRequest::WatchAlerts).await;
        assert_eq!(r, IpcResponse::AlertsSubscribed);
        app.settle(SOON).await;
        assert!(app.pushes > 0);
        app
    }

    fn take(&mut self, r: IpcResponse) -> Option<IpcResponse> {
        match r {
            IpcResponse::Alerts(a) => {
                self.alerts = a;
                self.pushes += 1;
            }
            IpcResponse::Automations(a) => self.automations = a,
            IpcResponse::Conversation(_)
            | IpcResponse::CaptureLevel(_)
            | IpcResponse::Dictated(_) => {}
            other => return Some(other),
        }
        None
    }

    async fn ask(&mut self, r: IpcRequest) -> IpcResponse {
        let mut next = self.c.request(r).await;
        loop {
            match self.take(next.expect("the agent closed the connection")) {
                Some(answer) => return answer,
                None => next = self.c.next().await,
            }
        }
    }

    /// Takes every push that comes within `d`.
    async fn settle(&mut self, d: Duration) {
        let end = tokio::time::Instant::now() + d;
        while let Ok(m) = tokio::time::timeout_at(end, self.c.next()).await {
            let other = self.take(m.expect("the agent closed the connection"));
            assert!(other.is_none(), "unasked {other:?}");
        }
    }

    fn alert(&self, id: &str) -> Option<&AlertView> {
        self.alerts.as_ref()?.iter().find(|a| a.id == id)
    }

    fn voice(&self, id: &str) -> Option<ListenState> {
        self.alert(id)?.voice
    }

    /// The app shows the alert; what its voice does then.
    async fn show(&mut self, id: &str) -> Option<ListenState> {
        let r = self.ask(IpcRequest::AlertShown { id: id.into() }).await;
        assert_eq!(r, IpcResponse::AlertDone);
        self.settle(Duration::from_millis(500)).await;
        self.voice(id)
    }
}

async fn rig_with(tune: impl FnOnce(&EventsHub)) -> (Rig, App) {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    // Long voices: a test says when one is over.
    b.hub.set_config(|c| c.speech_ms = 20_000);
    tune(&b.hub);
    let mut rig = b.start();
    rig.mic.set_permission(MicPermission::Granted);
    wait_ready(&mut rig.health).await;
    let app = App::open(&rig).await;
    (rig, app)
}

async fn rig() -> (Rig, App) {
    rig_with(|_| {}).await
}

/// A timer that just went off; its notice.
fn ring(hub: &EventsHub) -> String {
    let t = hub.add_automation(&Planted {
        text: Some("pasta"),
        in_s: 60,
        ..Planted::default()
    });
    hub.fire(&t, Duration::ZERO).unwrap()
}

/// The Mac sleeps `d`: time goes by, its timers do not.
fn sleep_mac(rig: &Rig, d: Duration) {
    rig.clock.suspend(d);
    rig.hub.advance_wall(d);
}

/// The stream drops, `meanwhile` happens, and the gateway forgets it: `resync` on reconnect.
fn lose_place(rig: &Rig, meanwhile: impl FnOnce()) {
    rig.hub.drop_streams();
    meanwhile();
    rig.hub.forget_buffer();
}

fn calls(rig: &Rig, method: &str, path: &str) -> usize {
    let seen = rig.routes.seen();
    seen.iter()
        .filter(|r| r.method == method && r.path == path)
        .count()
}

fn reads(rig: &Rig) -> usize {
    calls(rig, "GET", "/notices") + calls(rig, "GET", "/automations")
}

fn voices(rig: &Rig) -> usize {
    let seen = rig.routes.seen();
    seen.iter().filter(|r| r.path.ends_with("/speech")).count()
}

async fn stop(rig: Rig) {
    assert!(rig.agent.shutdown(Duration::from_secs(5)).await.clean);
}

const TAKE: IpcRequest = IpcRequest::CaptureStart {
    gesture: CaptureGesture::Hold,
    mode: CaptureMode::Hold,
    then: CaptureThen::Review,
};

#[tokio::test(start_paused = true)]
async fn an_alert_sounds_once_and_only_when_it_is_on_screen() {
    let (rig, mut app) = rig_with(|h| h.set_config(|c| c.speech_ms = 1000)).await;
    assert_eq!(
        (app.alerts.as_deref(), app.automations.as_deref()),
        (Some(&[][..]), Some(&[][..]))
    );
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    let a = app.alert(&id).unwrap();
    assert_eq!((a.ring, a.late, a.voice), (true, false, None));
    assert_eq!(a.text.as_deref(), Some("pasta"));
    assert!(app.automations.as_ref().unwrap().is_empty(), "it went off");
    assert_eq!(voices(&rig), 0, "not shown, not heard");

    assert_eq!(app.show(&id).await, Some(ListenState::Playing));
    assert!(rig.health.conversation().listen.is_none(), "not a reply");
    app.settle(SOON).await;
    assert_eq!(rig.speaker.played_samples().len(), 24_000, "all of it");
    rig.speaker.drain();
    app.settle(SOON).await;
    assert_eq!(app.voice(&id), None, "it ended; the alert stays");
    assert!(app.alert(&id).unwrap().ring);

    // The same notice again, a lost place and another `AlertShown`: nothing opens or sounds.
    let pushes = app.pushes;
    assert!(rig.hub.repeat_notice(&id));
    app.settle(SOON).await;
    lose_place(&rig, || assert!(rig.hub.repeat_notice(&id)));
    // (Within its first minute: then it is late, and that is news.)
    app.settle(20 * Duration::from_secs(1)).await;
    assert_eq!(calls(&rig, "GET", "/notices"), 4, "all of them read it");
    assert_eq!(app.pushes, pushes, "nothing changed");
    assert_eq!(app.show(&id).await, None);
    assert_eq!(voices(&rig), 1);
    // Asked for, it does.
    let r = app.ask(IpcRequest::ListenAlert { id: id.clone() }).await;
    assert_eq!(r, IpcResponse::ListenStarted);
    app.settle(SOON).await;
    assert_eq!(app.voice(&id), Some(ListenState::Playing));
    assert_eq!(
        app.ask(IpcRequest::StopListening).await,
        IpcResponse::ListenStopped
    );
    app.settle(SOON).await;
    assert_eq!(app.voice(&id), None);
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn a_mac_that_slept_past_its_ringing_does_not_sound() {
    let (rig, mut app) = rig().await;
    // Within its ten minutes: it still rings.
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    sleep_mac(&rig, 5 * MIN);
    assert_eq!(app.show(&id).await, Some(ListenState::Playing));
    app.ask(IpcRequest::StopListening).await;
    // Past them, decided when it is shown, before any timer of the agent could run.
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    assert!(app.alert(&id).unwrap().ring);
    sleep_mac(&rig, 10 * MIN);
    assert_eq!(app.show(&id).await, None);
    assert!(!app.alert(&id).unwrap().ring);
    // And told by itself soon after waking, with nobody asking.
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    assert!(app.alert(&id).unwrap().ring);
    sleep_mac(&rig, 10 * MIN);
    // A connection that asks before that sees it right too.
    assert!(!App::open(&rig).await.alert(&id).unwrap().ring);
    app.settle(Duration::from_secs(31)).await;
    assert!(!app.alert(&id).unwrap().ring);
    assert_eq!(voices(&rig), 1);
    stop(rig).await;
}

/// Its voice already sounds when the Mac sleeps past its ringing: on wake it is over, unless the
/// person asked for it.
#[tokio::test(start_paused = true)]
async fn a_voice_that_slept_past_its_ringing_stops() {
    let (rig, mut app) = rig().await;
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    // Within its ringing the voice goes on.
    assert_eq!(app.show(&id).await, Some(ListenState::Playing));
    sleep_mac(&rig, MIN);
    app.settle(SOON).await;
    assert_eq!(app.voice(&id), Some(ListenState::Playing));
    let heard = rig.speaker.played_samples().len();
    sleep_mac(&rig, 10 * MIN);
    rig.speaker.drain(); // room for more, if more came
    app.settle(SOON).await;
    assert_eq!(app.voice(&id), None);
    assert!(!app.alert(&id).unwrap().ring);
    assert_eq!(rig.speaker.played_samples().len(), heard, "not a sample");

    let id = ring(&rig.hub);
    app.settle(SOON).await;
    let r = app.ask(IpcRequest::ListenAlert { id: id.clone() }).await;
    assert_eq!(r, IpcResponse::ListenStarted);
    app.settle(SOON).await;
    let heard = rig.speaker.played_samples().len();
    sleep_mac(&rig, 10 * MIN);
    rig.speaker.drain(); // room for more, if more came
    app.settle(SOON).await;
    assert_eq!(app.voice(&id), Some(ListenState::Playing));
    assert!(rig.speaker.played_samples().len() > heard);
    stop(rig).await;
}

/// Awake, its ringing ends: a voice that sounds ends its sentence, one still loading does not start.
#[tokio::test(start_paused = true)]
async fn a_voice_that_sounds_when_the_ringing_ends_finishes() {
    let (rig, mut app) = rig().await;
    for (stall, then) in [(None, Some(ListenState::Playing)), (Some(0), None)] {
        rig.hub.set_config(|c| c.speech_stall_after = stall);
        let id = ring(&rig.hub);
        app.settle(10 * MIN - Duration::from_secs(5)).await;
        assert!(app.show(&id).await.is_some());
        app.settle(Duration::from_secs(10)).await;
        assert!(!app.alert(&id).unwrap().ring);
        assert_eq!(app.voice(&id), then);
        for _ in 0..30 {
            rig.speaker.drain();
            app.settle(Duration::from_secs(1)).await;
        }
        assert_eq!(app.voice(&id), None);
    }
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn without_a_link_the_chance_to_sound_is_kept() {
    let (rig, mut app) = rig().await;
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    rig.routes.set("GET", "/events", 502, "");
    rig.hub.drop_streams();
    app.settle(SOON).await;
    assert_eq!(app.show(&id).await, None);
    rig.routes.unset("GET", "/events");
    app.settle(2 * MIN).await;
    assert_eq!(app.voice(&id), None, "not by itself");
    assert_eq!(app.show(&id).await, Some(ListenState::Playing));
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn seen_anywhere_it_goes_and_its_voice_stops() {
    let (rig, mut app) = rig().await;
    let (a, b) = (ring(&rig.hub), ring(&rig.hub));
    app.settle(SOON).await;
    assert_eq!(app.show(&a).await, Some(ListenState::Playing));
    // The other one goes: this voice goes on.
    assert!(rig.hub.see_elsewhere(&b));
    app.settle(SOON).await;
    assert!(app.alert(&b).is_none());
    assert_eq!(app.voice(&a), Some(ListenState::Playing));
    assert!(rig.hub.see_elsewhere(&a));
    app.settle(SOON).await;
    assert_eq!(app.alerts.as_deref(), Some(&[][..]));
    let heard = rig.speaker.played_samples().len();
    app.settle(SOON).await;
    assert_eq!(rig.speaker.played_samples().len(), heard, "silent");

    // «Hecho» here.
    let c = ring(&rig.hub);
    app.settle(SOON).await;
    app.show(&c).await;
    let seen = || IpcRequest::AlertSeen { id: c.clone() };
    assert_eq!(app.ask(seen()).await, IpcResponse::AlertDone);
    app.settle(SOON).await;
    assert!(app.alert(&c).is_none() && rig.hub.notice_ids().is_empty());
    assert_eq!(app.ask(seen()).await, IpcResponse::AlertDone, "again");
    assert_eq!(calls(&rig, "POST", &format!("/notices/{c}/seen")), 1);
    // Gone from the gateway without an event: done too. Any other failure keeps it.
    let d = ring(&rig.hub);
    app.settle(SOON).await;
    let path = format!("/notices/{d}/seen");
    let seen = || IpcRequest::AlertSeen { id: d.clone() };
    rig.routes.set("POST", &path, 500, "{}");
    let refused = IpcResponse::ActionRefused(ActionRefusal::NotReady);
    assert_eq!(app.ask(seen()).await, refused);
    assert!(app.alert(&d).is_some());
    rig.routes
        .set("POST", &path, 404, r#"{"detail":"notice_not_found"}"#);
    assert_eq!(app.ask(seen()).await, IpcResponse::AlertDone);
    app.settle(SOON).await;
    assert!(app.alert(&d).is_none());
    stop(rig).await;
}

/// A repeating reminder goes off again with the last one still unseen: the gateway sends that one's
/// `notice_seen` and then the new `notice`. Only the new one stays, and it has its own voice.
#[tokio::test(start_paused = true)]
async fn a_repeated_reminder_replaces_its_unseen_one() {
    let (rig, mut app) = rig().await;
    let t = rig.hub.add_automation(&Planted {
        text: Some("agua"),
        reminder: true,
        days: &["mon"],
        ..Planted::default()
    });
    let old = rig.hub.fire(&t, Duration::ZERO).unwrap();
    app.settle(SOON).await;
    assert_eq!(app.show(&old).await, Some(ListenState::Playing));
    assert!(rig.hub.see_elsewhere(&old));
    let new = rig.hub.fire(&t, Duration::ZERO).unwrap();
    app.settle(SOON).await;
    let ids: Vec<_> = app.alerts.iter().flatten().map(|a| &a.id).collect();
    assert_eq!(ids, [&new]);
    assert_eq!(app.voice(&new), None, "not on screen yet");
    let heard = rig.speaker.played_samples().len();
    app.settle(SOON).await;
    assert_eq!(
        rig.speaker.played_samples().len(),
        heard,
        "the old voice stopped"
    );
    assert_eq!(app.show(&new).await, Some(ListenState::Playing));
    // One this Mac never had changes nothing.
    let other = rig.hub.fire(&t, Duration::ZERO).unwrap();
    assert!(rig.hub.see_elsewhere(&other));
    app.settle(SOON).await;
    assert!(app.alert(&other).is_none() && app.alert(&new).is_some());
    stop(rig).await;
}

/// Seen while a read that still has it is on its way: it never comes back.
#[tokio::test(start_paused = true)]
async fn seen_during_a_read_it_does_not_come_back() {
    let (rig, mut app) = rig().await;
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    let old = format!(
        r#"{{"now":"2026-12-25T18:00:00Z","notices":[{{"id":"{id}","kind":"timer","due_at":"2026-12-25T18:00:00Z","ring":true}}]}}"#
    );
    rig.routes
        .set_delayed("GET", "/notices", 200, old, Duration::from_secs(3));
    assert!(rig.hub.repeat_notice(&id));
    app.settle(Duration::from_secs(1)).await;
    assert!(rig.hub.see_elsewhere(&id));
    app.settle(Duration::from_secs(1)).await;
    assert!(app.alert(&id).is_none());
    rig.routes.unset("GET", "/notices");
    let pushes = app.pushes;
    app.settle(MIN).await;
    assert!(app.alert(&id).is_none());
    assert_eq!(app.pushes, pushes, "not even for a moment");
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn what_went_off_offline_is_there_on_reconnect() {
    let (rig, mut app) = rig().await;
    let t = rig.hub.add_automation(&Planted {
        text: Some("cita"),
        reminder: true,
        in_s: 60,
        conversation: Some("c-1"),
        ..Planted::default()
    });
    app.settle(SOON).await;
    assert_eq!(app.automations.as_ref().unwrap().len(), 1);
    // A resumed stream replays the event; the list says how late it is.
    rig.hub.drop_streams();
    let id = rig.hub.fire(&t, 2 * MIN).unwrap();
    app.settle(MIN).await;
    let a = app.alert(&id).unwrap().clone();
    assert_eq!((a.ring, a.late, a.ring_until_ms), (true, true, None));
    assert_eq!(a.conversation.as_deref(), Some("c-1"));
    // One that lost its place reads the lists.
    let mut id = String::new();
    lose_place(&rig, || id = ring(&rig.hub));
    app.settle(MIN).await;
    assert!(app.alert(&id).is_some());
    stop(rig).await;
}

/// The one hint there is, hours after the start, and its read fails: asked again until it comes.
#[tokio::test(start_paused = true)]
async fn a_failed_read_does_not_lose_the_alert() {
    let (rig, mut app) = rig().await;
    app.settle(300 * MIN).await;
    rig.routes.set("GET", "/notices", 503, "{}");
    let id = ring(&rig.hub);
    app.settle(3 * MIN).await;
    assert!(app.alert(&id).is_none());
    assert!(app.alerts.is_some(), "the last list stays");
    // Also when its retry fell due without a link, which then resumes (its event does not come
    // again).
    rig.routes.set("GET", "/events", 502, "");
    rig.hub.drop_streams();
    app.settle(MIN).await;
    rig.routes.unset("GET", "/notices");
    let before = reads(&rig);
    rig.routes.unset("GET", "/events");
    app.settle(2 * MIN).await;
    assert_eq!(reads(&rig), before + 1, "only the owed one: no resync");
    assert!(app.alert(&id).unwrap().ring);
    let before = reads(&rig);
    app.settle(300 * MIN).await;
    assert_eq!(reads(&rig), before, "and no more once it came");
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn at_rest_nothing_is_asked() {
    let (rig, mut app) = rig().await;
    rig.hub.add_automation(&Planted {
        in_s: 86_400,
        ..Planted::default()
    });
    app.settle(MIN).await;
    let (before, pushes) = (reads(&rig), app.pushes);
    app.settle(24 * 60 * MIN).await;
    assert_eq!(reads(&rig), before);
    assert_eq!(app.pushes, pushes);
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn an_older_gateway_hides_it_until_it_is_updated() {
    for panel in [false, true] {
        let (rig, mut app) = rig_with(|h| {
            h.set_config(|c| {
                c.automations = false;
                c.panel_page = panel;
            });
        })
        .await;
        app.settle(60 * MIN).await;
        assert_eq!(
            (app.alerts.as_ref(), app.automations.as_ref()),
            (None, None)
        );
        assert_eq!(reads(&rig), 2, "not asked again meanwhile");
        assert_eq!(rig.health.rest_failures(), 0, "not a failure");
        let r = app.ask(IpcRequest::AlertSeen { id: "n".into() }).await;
        assert_eq!(r, IpcResponse::ActionRefused(ActionRefusal::NotReady));
        rig.hub.set_config(|c| c.automations = true);
        lose_place(&rig, || {
            rig.hub.add_automation(&Planted::default());
        });
        app.settle(MIN).await;
        assert!(app.alerts.is_some() && app.automations.is_some());
        stop(rig).await;
    }
}

#[tokio::test(start_paused = true)]
async fn an_alert_never_cuts_what_the_person_listens_to() {
    let mut reply = None;
    let (rig, mut app) = rig_with(|h| {
        h.seed_conversation("c-1", "Serie");
        h.seed_history("c-1", "user", "hola");
        reply = h.seed_history("c-1", "assistant", "Hola, Sito.");
    })
    .await;
    let r = app
        .ask(IpcRequest::OpenConversation { id: "c-1".into() })
        .await;
    assert_eq!(r, IpcResponse::ConversationOpened);
    app.settle(SOON).await;
    let listen = || IpcRequest::Listen {
        conversation: "c-1".into(),
        turn_id: None,
        history_id: reply.clone(),
    };
    let heard = || rig.health.conversation().listen.map(|l| l.state);
    assert_eq!(app.ask(listen()).await, IpcResponse::ListenStarted);
    app.settle(SOON).await;
    assert_eq!(heard(), Some(ListenState::Playing));
    // On the same connection, whose listen must not lose its owner.
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    assert_eq!(app.show(&id).await, None);
    app.settle(SOON).await;
    assert_eq!(heard(), Some(ListenState::Playing));
    // Not queued for later either.
    app.ask(IpcRequest::StopListening).await;
    app.settle(SOON).await;
    assert_eq!(app.show(&id).await, None);
    // The person asks for one, then for the other: each replaces what sounds.
    let r = app.ask(IpcRequest::ListenAlert { id: id.clone() }).await;
    assert_eq!(r, IpcResponse::ListenStarted);
    app.settle(SOON).await;
    assert_eq!(
        (app.voice(&id), heard()),
        (Some(ListenState::Playing), None)
    );
    assert_eq!(app.ask(listen()).await, IpcResponse::ListenStarted);
    app.settle(SOON).await;
    assert_eq!(
        (app.voice(&id), heard()),
        (None, Some(ListenState::Playing))
    );
    // A listen that failed only shows its error: it does not keep the next alert silent.
    rig.hub.set_config(|c| c.tts = false);
    app.ask(listen()).await;
    app.settle(SOON).await;
    assert_eq!(heard(), Some(ListenState::NoVoice));
    rig.hub.set_config(|c| c.tts = true);
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    assert_eq!(app.show(&id).await, Some(ListenState::Playing));
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn an_alert_is_silent_while_dictating_and_a_take_cuts_it() {
    let (rig, mut app) = rig().await;
    let (a, b) = (ring(&rig.hub), ring(&rig.hub));
    app.settle(SOON).await;
    assert_eq!(app.show(&a).await, Some(ListenState::Playing));
    assert_eq!(app.ask(TAKE).await, IpcResponse::CaptureStarted);
    app.settle(Duration::from_millis(300)).await;
    assert_eq!(app.voice(&a), None, "the microphone must not hear it");
    assert_eq!(app.show(&b).await, None);
    let r = app.ask(IpcRequest::ListenAlert { id: b.clone() }).await;
    assert_eq!(r, IpcResponse::ActionRefused(ActionRefusal::Busy));
    let end = IpcRequest::CaptureEnd {
        then: CaptureThen::Discard,
    };
    assert_eq!(app.ask(end).await, IpcResponse::CaptureEnded);
    app.settle(MIN).await;
    assert_eq!((app.voice(&a), app.voice(&b)), (None, None), "not queued");
    assert_eq!(voices(&rig), 1);
    stop(rig).await;
}

/// A take or a listen the person starts while the alert's voice still loads takes its place.
#[tokio::test(start_paused = true)]
async fn what_the_person_starts_replaces_a_voice_still_loading() {
    let mut reply = None;
    let (rig, mut app) = rig_with(|h| {
        h.seed_conversation("c-1", "Serie");
        h.seed_history("c-1", "user", "hola");
        reply = h.seed_history("c-1", "assistant", "Hola, Sito.");
        h.set_config(|c| c.speech_stall_after = Some(0));
    })
    .await;
    let open = IpcRequest::OpenConversation { id: "c-1".into() };
    assert_eq!(app.ask(open).await, IpcResponse::ConversationOpened);
    let (a, b) = (ring(&rig.hub), ring(&rig.hub));
    app.settle(SOON).await;

    assert_eq!(app.show(&a).await, Some(ListenState::Loading));
    assert_eq!(app.ask(TAKE).await, IpcResponse::CaptureStarted);
    app.settle(SOON).await;
    assert_eq!(app.voice(&a), None);
    let end = IpcRequest::CaptureEnd {
        then: CaptureThen::Discard,
    };
    assert_eq!(app.ask(end).await, IpcResponse::CaptureEnded);
    app.settle(SOON).await;
    assert!(rig.speaker.played_samples().is_empty());

    assert_eq!(app.show(&b).await, Some(ListenState::Loading));
    rig.hub.set_config(|c| c.speech_stall_after = None);
    let listen = IpcRequest::Listen {
        conversation: "c-1".into(),
        turn_id: None,
        history_id: reply,
    };
    assert_eq!(app.ask(listen).await, IpcResponse::ListenStarted);
    app.settle(SOON).await;
    assert_eq!(app.voice(&b), None);
    let heard = rig.health.conversation().listen.map(|l| l.state);
    assert_eq!(heard, Some(ListenState::Playing));
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn without_a_voice_the_alert_stays_and_says_so() {
    let (rig, mut app) = rig_with(|h| h.set_config(|c| c.tts = false)).await;
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    assert_eq!(app.show(&id).await, Some(ListenState::NoVoice));
    assert!(app.alert(&id).unwrap().ring);
    assert_eq!(app.show(&id).await, Some(ListenState::NoVoice));
    assert_eq!(voices(&rig), 1, "not tried again by itself");
    assert!(rig.speaker.played_samples().is_empty());
    // Not for this Mac: it only waits in the list.
    rig.hub.set_config(|c| {
        c.tts = true;
        c.ring_here = false;
    });
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    assert!(!app.alert(&id).unwrap().ring);
    assert_eq!(app.show(&id).await, None);
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn the_voice_goes_with_the_app_that_shows_it() {
    let (rig, mut app) = rig().await;
    let id = ring(&rig.hub);
    let mut other = App::open(&rig).await;
    app.settle(SOON).await;
    assert_eq!(app.show(&id).await, Some(ListenState::Playing));
    drop(app);
    other.settle(SOON).await;
    assert_eq!(other.alert(&id).unwrap().voice, None);
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn snoozing() {
    let (rig, mut app) = rig().await;
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    app.show(&id).await;
    let snooze = |id: &str| IpcRequest::SnoozeAlert { id: id.into() };
    assert_eq!(app.ask(snooze(&id)).await, IpcResponse::AlertDone);
    app.settle(SOON).await;
    assert!(app.alert(&id).is_none(), "and its voice with it");
    let again = &app.automations.as_ref().unwrap()[0];
    assert_eq!(
        (again.text.as_deref(), again.duration_s),
        (Some("pasta"), Some(600))
    );
    assert_eq!(calls(&rig, "POST", &format!("/notices/{id}/seen")), 0);
    assert_eq!(app.ask(snooze(&id)).await, IpcResponse::AlertDone, "again");
    assert_eq!(rig.hub.automation_ids().len(), 1);

    // The gateway did it and its answer was lost: the next try says the same.
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    let path = format!("/notices/{id}/snooze");
    let late = Duration::from_secs(60);
    rig.routes.set_delayed("POST", &path, 201, "{}", late);
    let refused = |r| IpcResponse::ActionRefused(r);
    assert_eq!(app.ask(snooze(&id)).await, refused(ActionRefusal::NotReady));
    assert!(app.alert(&id).is_some(), "it stays");
    rig.routes.unset("POST", &path);
    assert_eq!(app.ask(snooze(&id)).await, IpcResponse::AlertDone);
    let seen = rig.routes.seen();
    let bodies: Vec<_> = seen.iter().filter(|r| r.path == path).collect();
    assert_eq!(bodies.len(), 2);
    assert_eq!(bodies[0].body, bodies[1].body, "the same request_id");
    let body: serde_json::Value = serde_json::from_slice(&bodies[0].body).unwrap();
    assert_eq!(body["in_s"], 600);
    assert_eq!(body["request_id"], id.as_str());

    // Somebody dealt with it first.
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    let path = format!("/notices/{id}/snooze");
    rig.routes
        .set("POST", &path, 409, r#"{"detail":"notice_seen"}"#);
    assert_eq!(app.ask(snooze(&id)).await, IpcResponse::AlertDone);
    app.settle(SOON).await;
    assert!(app.alert(&id).is_none());

    // As many as the gateway allows.
    let id = ring(&rig.hub);
    for _ in 0..100 {
        rig.hub.add_automation(&Planted {
            in_s: 60,
            ..Planted::default()
        });
    }
    app.settle(SOON).await;
    let r = app.ask(snooze(&id)).await;
    assert_eq!(r, refused(ActionRefusal::LimitReached));
    assert!(app.alert(&id).is_some());
    stop(rig).await;
}

/// An order whose run just ended so (or waits); it and its notice.
fn order(hub: &EventsHub, outcome: &'static str) -> (String, String) {
    let o = hub.add_automation(&Planted {
        text: Some("Correo"),
        in_s: 60,
        conversation: Some("c-order"),
        order: Some(outcome),
        sticky: true,
        ..Planted::default()
    });
    let n = hub.fire(&o, Duration::ZERO).unwrap();
    (o, n)
}

#[tokio::test(start_paused = true)]
async fn an_order_that_waits_goes_on_when_the_person_says() {
    let (rig, mut app) = rig_with(|h| h.set_config(|c| c.ring_here = false)).await;
    let (o, id) = order(&rig.hub, "waiting");
    app.settle(SOON).await;
    let a = app.alert(&id).unwrap();
    assert_eq!(
        (a.kind, a.outcome),
        (AlertKind::Order, Some(OrderOutcome::Waiting))
    );
    assert!(a.sticky && !a.ring);
    assert_eq!(a.conversation.as_deref(), Some("c-order"));
    assert!(
        app.automations.as_ref().unwrap().is_empty(),
        "never among the timers"
    );
    assert_eq!(
        app.show(&id).await,
        None,
        "an order with no voice stays silent"
    );

    let go = |id: &str| IpcRequest::ContinueOrder { id: id.into() };
    let path = format!("/automations/{o}/continue");
    // No answer: it still waits.
    rig.routes.set("POST", &path, 503, "{}");
    let refused = |r| IpcResponse::ActionRefused(r);
    assert_eq!(app.ask(go(&id)).await, refused(ActionRefusal::NotReady));
    assert!(app.alert(&id).is_some());
    rig.routes.unset("POST", &path);
    assert_eq!(app.ask(go(&id)).await, IpcResponse::AlertDone);
    app.settle(SOON).await;
    assert!(app.alert(&id).is_none());
    assert_eq!(calls(&rig, "POST", &format!("/notices/{id}/seen")), 0);
    // Twice is not «it goes on».
    assert_eq!(app.ask(go(&id)).await, refused(ActionRefusal::NotWaiting));
    assert_eq!(calls(&rig, "POST", &path), 2);

    // Seen gives the run up; put off, it comes back as a reminder.
    let (o, id) = order(&rig.hub, "waiting");
    app.settle(SOON).await;
    let seen = IpcRequest::AlertSeen { id: id.clone() };
    assert_eq!(app.ask(seen).await, IpcResponse::AlertDone);
    assert_eq!(app.ask(go(&id)).await, refused(ActionRefusal::NotWaiting));
    let path = format!("/automations/{o}/continue");
    assert_eq!(calls(&rig, "POST", &path), 0);
    let (_, id) = order(&rig.hub, "done");
    app.settle(SOON).await;
    let later = IpcRequest::SnoozeAlert { id: id.clone() };
    assert_eq!(app.ask(later).await, IpcResponse::AlertDone);
    app.settle(SOON).await;
    assert!(app.alert(&id).is_none());
    let kinds: Vec<_> = app.automations.iter().flatten().map(|a| a.kind).collect();
    assert_eq!(kinds, [AlertKind::Reminder]);
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn an_order_that_no_longer_waits_is_said() {
    let (rig, mut app) = rig().await;
    let go = |id: &str| IpcRequest::ContinueOrder { id: id.into() };
    let refused = || IpcResponse::ActionRefused(ActionRefusal::NotWaiting);
    for (status, code) in [(409, "order_not_waiting"), (404, "automation_not_found")] {
        let (o, id) = order(&rig.hub, "waiting");
        app.settle(SOON).await;
        let before = calls(&rig, "GET", "/notices");
        let body = format!(r#"{{"detail":"{code}"}}"#);
        rig.routes.set(
            "POST",
            &format!("/automations/{o}/continue"),
            status,
            &*body,
        );
        assert_eq!(app.ask(go(&id)).await, refused());
        app.settle(SOON).await;
        assert_eq!(
            calls(&rig, "GET", "/notices"),
            before + 1,
            "what there is now"
        );
    }
    // One that ended, and what is not an order, never reach the gateway.
    let (o, done) = order(&rig.hub, "done");
    let timer = ring(&rig.hub);
    app.settle(SOON).await;
    assert_eq!(app.ask(go(&done)).await, refused());
    assert_eq!(app.ask(go(&timer)).await, refused());
    assert_eq!(
        calls(&rig, "POST", &format!("/automations/{o}/continue")),
        0
    );
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn cancelling_and_signing_out() {
    let (rig, mut app) = rig().await;
    let plant = |in_s| {
        rig.hub.add_automation(&Planted {
            in_s,
            ..Planted::default()
        })
    };
    let (late, soon) = (plant(900), plant(60));
    app.settle(SOON).await;
    let ids = |app: &App| -> Vec<String> {
        let l = app.automations.iter().flatten();
        l.map(|a| a.id.clone()).collect()
    };
    assert_eq!(ids(&app), [soon.clone(), late.clone()], "soonest first");
    let cancel = || IpcRequest::CancelAutomation { id: soon.clone() };
    assert_eq!(app.ask(cancel()).await, IpcResponse::AlertDone);
    app.settle(SOON).await;
    assert_eq!(ids(&app), std::slice::from_ref(&late));
    assert_eq!(app.ask(cancel()).await, IpcResponse::AlertDone, "again");
    assert_eq!(rig.hub.automation_ids(), [late]);

    let id = ring(&rig.hub);
    app.settle(SOON).await;
    assert_eq!(app.show(&id).await, Some(ListenState::Playing));
    let r = app.ask(IpcRequest::Logout).await;
    assert!(matches!(r, IpcResponse::LoggedOut { .. }), "{r:?}");
    app.settle(SOON).await;
    assert_eq!(
        (app.alerts.as_ref(), app.automations.as_ref()),
        (None, None)
    );
    let heard = rig.speaker.played_samples().len();
    app.settle(SOON).await;
    assert_eq!(rig.speaker.played_samples().len(), heard, "silent");
    stop(rig).await;
}

// ---- D8: the app is closed ----------------------------------------------------------------

const SEC: Duration = Duration::from_secs(1);

/// The agent with no app. How many times it was opened.
async fn closed(opener: FakeAppOpener) -> (Rig, impl Fn() -> u64) {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    let calls = opener.calls.clone();
    b.opener = opener;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let opens = move || calls.load(std::sync::atomic::Ordering::Relaxed);
    (rig, opens)
}

#[tokio::test(start_paused = true)]
async fn a_closed_app_is_opened_once_per_alert() {
    let (rig, opens) = closed(FakeAppOpener::healthy()).await;
    // Several at once, just after the agent started: one launch, after the grace.
    let ids = [ring(&rig.hub), ring(&rig.hub), ring(&rig.hub)];
    tokio::time::sleep(8 * SEC).await;
    assert_eq!(opens(), 0, "an app that starts with the Mac has its time");
    tokio::time::sleep(3 * SEC).await;
    assert_eq!(opens(), 1);
    // The same ones again, by an event and by a lost place; and it never came.
    assert!(rig.hub.repeat_notice(&ids[0]));
    lose_place(&rig, || assert!(rig.hub.repeat_notice(&ids[1])));
    tokio::time::sleep(5 * MIN).await;
    assert_eq!(opens(), 1);
    // Another one, nobody watching for long: at once.
    ring(&rig.hub);
    tokio::time::sleep(SEC).await;
    assert_eq!(opens(), 2);
    // One more while it opens waits for it; a silent one never opens it.
    ring(&rig.hub);
    tokio::time::sleep(5 * SEC).await;
    assert_eq!(opens(), 2);
    let mut app = App::open(&rig).await;
    assert_eq!(app.alerts.as_ref().unwrap().len(), 5);
    app.settle(MIN).await;
    drop(app);
    rig.hub.set_config(|c| c.ring_here = false);
    ring(&rig.hub);
    order(&rig.hub, "waiting");
    // (With that, this Mac no longer rings for the others either.)
    tokio::time::sleep(5 * MIN).await;
    assert_eq!(opens(), 2);
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn an_app_that_watches_is_not_opened() {
    let (rig, opens) = closed(FakeAppOpener::healthy()).await;
    let mut app = App::open(&rig).await;
    tokio::time::sleep(MIN).await;
    // It has the alert on screen; then the person quits: not opened again for that one.
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    app.show(&id).await;
    drop(app);
    tokio::time::sleep(MIN).await;
    assert_eq!(opens(), 0);
    // It quits with one it never showed, and is back within the grace.
    let mut app = App::open(&rig).await;
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    drop(app);
    tokio::time::sleep(8 * SEC).await;
    let mut app = App::open(&rig).await;
    app.settle(MIN).await;
    assert_eq!(opens(), 0);
    // Not back this time. A connection that only asks for something else is no app watching.
    drop(app);
    let mut other = rig.ipc.as_ref().unwrap().client().await;
    other.request(IpcRequest::SubscribeConversation).await;
    tokio::time::sleep(8 * SEC).await;
    assert_eq!(opens(), 0);
    tokio::time::sleep(3 * SEC).await;
    assert_eq!(opens(), 1);
    let app = App::open(&rig).await;
    assert!(app.alert(&id).unwrap().ring, "and it finds it ringing");
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn what_no_longer_rings_does_not_open_the_app() {
    // Its time passes, or it is seen elsewhere, during the grace.
    let (rig, opens) = closed(FakeAppOpener::healthy()).await;
    let app = App::open(&rig).await;
    let (_, seen) = (ring(&rig.hub), ring(&rig.hub));
    tokio::time::sleep(10 * MIN - 5 * SEC).await;
    drop(app);
    assert!(rig.hub.see_elsewhere(&seen));
    tokio::time::sleep(MIN).await;
    assert_eq!(opens(), 0);
    // The Mac slept past it.
    let app = App::open(&rig).await;
    ring(&rig.hub);
    tokio::time::sleep(SOON).await;
    drop(app);
    tokio::time::sleep(5 * SEC).await;
    sleep_mac(&rig, 10 * MIN);
    tokio::time::sleep(MIN).await;
    assert_eq!(opens(), 0);
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn an_app_that_does_not_open_is_not_tried_again() {
    for opener in [FakeAppOpener::failing(), FakeAppOpener::hanging()] {
        let (rig, opens) = closed(opener).await;
        ring(&rig.hub);
        tokio::time::sleep(5 * MIN).await;
        assert_eq!(opens(), 1);
        assert_eq!(rig.health.snapshot().stats.app_opens_failed, 1);
        // The next one has its own chance.
        ring(&rig.hub);
        tokio::time::sleep(MIN).await;
        assert_eq!(opens(), 2);
        stop(rig).await;
    }
    let (rig, opens) = closed(FakeAppOpener::unsupported()).await;
    ring(&rig.hub);
    tokio::time::sleep(5 * MIN).await;
    assert_eq!(opens(), 0);
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn signed_out_nothing_opens_the_app() {
    let (rig, opens) = closed(FakeAppOpener::healthy()).await;
    ring(&rig.hub);
    tokio::time::sleep(SOON).await;
    let mut c = rig.ipc.as_ref().unwrap().client().await;
    let r = c.request(IpcRequest::Logout).await;
    assert!(matches!(r, Some(IpcResponse::LoggedOut { .. })), "{r:?}");
    tokio::time::sleep(5 * MIN).await;
    assert_eq!(opens(), 0);
    stop(rig).await;
}

/// A gateway cannot keep open an app the person closes, nor one that never connects.
#[tokio::test(start_paused = true)]
async fn the_app_is_opened_three_times_in_half_an_hour_at_most() {
    // A new alert each time the person quits.
    let (rig, opens) = closed(FakeAppOpener::healthy()).await;
    for _ in 0..10 {
        let id = ring(&rig.hub);
        tokio::time::sleep(11 * SEC).await;
        let mut app = App::open(&rig).await;
        app.show(&id).await;
        drop(app);
        tokio::time::sleep(20 * SEC).await;
    }
    assert_eq!(opens(), 3);
    stop(rig).await;

    // The same alert, left out of the list and back.
    let (rig, opens) = closed(FakeAppOpener::healthy()).await;
    let id = ring(&rig.hub);
    let row =
        format!(r#"{{"id":"{id}","kind":"reminder","due_at":"2026-12-25T18:00:00Z","ring":true}}"#);
    for i in 0..50 {
        let rows = if i % 2 == 0 { row.as_str() } else { "" };
        let body = format!(r#"{{"notices":[{rows}]}}"#);
        rig.routes.set("GET", "/notices", 200, body);
        assert!(rig.hub.repeat_notice(&id));
        tokio::time::sleep(30 * SEC).await;
    }
    assert_eq!(opens(), 3);
    stop(rig).await;

    // An app that never connects. Later, only what still rings opens it.
    for (reminder, later) in [(false, 3), (true, 4)] {
        let (rig, opens) = closed(FakeAppOpener::healthy()).await;
        for _ in 0..3 {
            ring(&rig.hub);
            tokio::time::sleep(20 * SEC).await;
        }
        assert_eq!(opens(), 3);
        let t = rig.hub.add_automation(&Planted {
            text: Some("cita"),
            reminder,
            in_s: 60,
            ..Planted::default()
        });
        rig.hub.fire(&t, Duration::ZERO).unwrap();
        tokio::time::sleep(28 * MIN).await;
        assert_eq!(opens(), 3);
        tokio::time::sleep(60 * MIN).await;
        assert_eq!(opens(), later);
        stop(rig).await;
    }
}

#[tokio::test(start_paused = true)]
async fn an_app_that_connects_while_it_is_being_opened() {
    let (rig, opens) = closed(FakeAppOpener::hanging()).await;
    let id = ring(&rig.hub);
    tokio::time::sleep(12 * SEC).await;
    assert_eq!(opens(), 1);
    let mut app = App::open(&rig).await;
    assert_eq!(app.show(&id).await, Some(ListenState::Playing));
    ring(&rig.hub);
    app.settle(MIN).await;
    assert_eq!(opens(), 1);
    stop(rig).await;
}

#[tokio::test(start_paused = true)]
async fn an_alert_listened_to_does_not_open_the_app_again() {
    let (rig, opens) = closed(FakeAppOpener::healthy()).await;
    let mut app = App::open(&rig).await;
    let id = ring(&rig.hub);
    app.settle(SOON).await;
    let r = app.ask(IpcRequest::ListenAlert { id }).await;
    assert_eq!(r, IpcResponse::ListenStarted);
    drop(app);
    tokio::time::sleep(MIN).await;
    assert_eq!(opens(), 0);
    stop(rig).await;
}
