//! The mock gateway's `/speech/dictation` (S4 PR 5a), as gateway 5.0.0's `dictation_routes.py`
//! runs it: handshake `{protocol, token}` with no `ready`, partials and finals, 1000 after `end`,
//! 4901 with the STT off or a sentence left without its final, the 10 s / 310 s ends of a take,
//! and one dictation per device. Paused time over the in-memory link; one real socket.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::field_reassign_with_default
)]

use fogar_ports::gateway::{Frame, GatewayLink, LinkEvent, LinkSession, WsRoute};
use fogar_proto::{ServerMsg, decode_server, server::IncompleteReason};
use fogar_testkit::{FakeGatewayLink, MockConfig, MockGateway, RouteLog};
use std::time::Duration;

const HELLO: &str = r#"{"protocol":5,"token":"test-client-key"}"#;

/// What the client saw: the texts of partials (`P:`) and finals (`F:`), why it is
/// incomplete (`I:`), then the close code.
#[derive(Debug, Default, PartialEq, Eq)]
struct Seen {
    said: Vec<String>,
    close: Option<u16>,
}

async fn read_all<S: LinkSession>(s: &mut S) -> Seen {
    let mut seen = Seen::default();
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_secs(300), s.recv()).await {
        match ev {
            LinkEvent::Frame(Frame::Text(t)) => match decode_server(&t).unwrap() {
                ServerMsg::TranscriptionPartial(x) => seen.said.push(format!("P:{}", x.text)),
                ServerMsg::Transcription(x) => seen.said.push(format!("F:{}", x.text)),
                ServerMsg::DictationIncomplete(x) => {
                    seen.said.push(format!("I:{:?} {}", x.reason, x.text_sent));
                }
                other => panic!("unexpected on a dictation: {other:?}"),
            },
            LinkEvent::Frame(Frame::Binary(_)) => panic!("no binary on a dictation"),
            LinkEvent::Closed { code, .. } => {
                seen.close = Some(code);
                break;
            }
        }
    }
    seen
}

fn audio() -> Frame {
    Frame::Binary(vec![0; 1280]) // 20 ms of f32 at 16 kHz
}

fn end() -> Frame {
    Frame::Text(r#"{"type":"end"}"#.into())
}

/// Opens a dictation, sends `hello` then `frames`, and reads until the close.
async fn take(cfg: MockConfig, hello: &str, frames: Vec<Frame>) -> (Seen, FakeGatewayLink) {
    let link = FakeGatewayLink::new(cfg);
    let mut s = link
        .connect(&link.addr(), WsRoute::Dictation)
        .await
        .unwrap();
    s.send(Frame::Text(hello.into())).await.unwrap();
    for f in frames {
        s.send(f).await.unwrap();
    }
    (read_all(&mut s).await, link)
}

#[tokio::test(start_paused = true)]
async fn a_take_gets_its_partials_and_final_then_1000() {
    let mut cfg = MockConfig::default();
    cfg.partial_every_frames = Some(2);
    let (seen, link) = take(cfg, HELLO, vec![audio(), audio(), audio(), end()]).await;
    assert_eq!(
        seen,
        Seen {
            said: vec![
                "P:pon la serie".into(),
                "P:pon la serie".into(),
                "F:pon la serie".into()
            ],
            close: Some(1000),
        }
    );
    let log = link.log();
    assert_eq!((log.handshakes_ok, log.audio_frames), (1, 3));
    assert_eq!(log.client_msgs, ["end"]);
    assert_eq!(link.routes_used(), [WsRoute::Dictation]);
}

/// Several sentences come as several finals; a final already sent before `end` is not repeated,
/// and a take without speech closes 1000 with nothing.
#[tokio::test(start_paused = true)]
async fn finals_are_per_sentence_and_never_repeated() {
    let mut cfg = MockConfig::default();
    cfg.dictation_final_every_frames = Some(2);
    let (seen, _) = take(
        cfg.clone(),
        HELLO,
        vec![audio(), audio(), audio(), audio(), end()],
    )
    .await;
    assert_eq!(seen.said, ["F:pon la serie", "F:pon la serie"]);
    assert_eq!(seen.close, Some(1000));
    let (seen, _) = take(cfg, HELLO, vec![end()]).await;
    assert_eq!(
        seen,
        Seen {
            said: vec![],
            close: Some(1000)
        }
    );
}

/// STT off: 4901 right after the handshake (before any audio is heard).
#[tokio::test(start_paused = true)]
async fn stt_off_is_4901_at_the_handshake() {
    let mut cfg = MockConfig::default();
    cfg.voice = false;
    let (seen, link) = take(cfg, HELLO, vec![]).await;
    assert_eq!(
        seen,
        Seen {
            said: vec!["I:SpeechOff false".into()],
            close: Some(4901)
        }
    );
    assert_eq!(link.log().handshakes_rejected, 1);
}

/// The gateway's `pending`: a partial already said whose final never comes closes 4901 after
/// the final wait (10 s); with no partial said, 1000 after the settle wait (1.5 s), nothing
/// made up.
#[tokio::test(start_paused = true)]
async fn a_sentence_without_its_final_is_4901_only_after_a_partial() {
    let mut cfg = MockConfig::default();
    cfg.dictation_hang_final = true;
    cfg.partial_every_frames = Some(1);
    let t0 = tokio::time::Instant::now();
    let (seen, _) = take(cfg.clone(), HELLO, vec![audio(), end()]).await;
    assert_eq!(
        seen,
        Seen {
            said: vec!["P:pon la serie".into(), "I:NoFinal false".into()],
            close: Some(4901)
        }
    );
    let at = t0.elapsed();
    assert!(
        at >= Duration::from_secs(10) && at < Duration::from_secs(11),
        "{at:?}"
    );
    cfg.partial_every_frames = None;
    let t0 = tokio::time::Instant::now();
    let (seen, _) = take(cfg, HELLO, vec![audio(), end()]).await;
    assert_eq!(
        seen,
        Seen {
            said: vec![],
            close: Some(1000)
        }
    );
    let at = t0.elapsed();
    assert!(
        at >= Duration::from_millis(1500) && at < Duration::from_secs(2),
        "{at:?}"
    );
}

/// The wait after the take still hears a revocation (4200 at once) and a new dictation of the
/// same device (4901 at once), as the gateway's `stop()` does.
#[tokio::test(start_paused = true)]
async fn the_wait_after_the_take_hears_revocation_and_a_new_dictation() {
    let mut cfg = MockConfig::default();
    cfg.dictation_hang_final = true;
    cfg.partial_every_frames = Some(1);
    let link = FakeGatewayLink::new(cfg);
    let mut a = link
        .connect(&link.addr(), WsRoute::Dictation)
        .await
        .unwrap();
    a.send(Frame::Text(HELLO.into())).await.unwrap();
    a.send(audio()).await.unwrap();
    a.send(end()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    let t0 = tokio::time::Instant::now();
    assert_eq!(link.close_all(4200, "credential revoked"), 1);
    assert_eq!(read_all(&mut a).await.close, Some(4200));
    assert!(t0.elapsed() < Duration::from_secs(1));
    let mut b = link
        .connect(&link.addr(), WsRoute::Dictation)
        .await
        .unwrap();
    b.send(Frame::Text(HELLO.into())).await.unwrap();
    b.send(end()).await.unwrap(); // nothing said: settling for 1.5 s
    tokio::time::sleep(Duration::from_millis(100)).await;
    let t0 = tokio::time::Instant::now();
    let mut c = link
        .connect(&link.addr(), WsRoute::Dictation)
        .await
        .unwrap();
    c.send(Frame::Text(HELLO.into())).await.unwrap();
    assert_eq!(
        read_all(&mut b).await,
        Seen {
            said: vec!["I:Replaced false".into()],
            close: Some(4901)
        }
    );
    assert!(
        t0.elapsed() < Duration::from_secs(1),
        "at once, not after the settle wait"
    );
}

/// A take that lost text: what was heard, why, then 4901 (1011 when the STT failed). A gateway
/// before 5.22 closes without saying why.
#[tokio::test(start_paused = true)]
async fn an_incomplete_take_says_why_before_its_close() {
    let mut cfg = MockConfig::default();
    cfg.dictation_incomplete = Some(IncompleteReason::PhraseTruncated);
    let heard = ["P:pon la serie", "F:pon la serie"].map(String::from);
    let (seen, _) = take(cfg.clone(), HELLO, vec![audio(), end()]).await;
    assert_eq!(seen.said[..2], heard);
    assert_eq!(seen.said[2..], ["I:PhraseTruncated true"]);
    assert_eq!(seen.close, Some(4901));
    cfg.dictation_incomplete = Some(IncompleteReason::SttFailed);
    cfg.dictation_explains = false;
    let (seen, _) = take(cfg, HELLO, vec![audio(), end()]).await;
    assert_eq!((&seen.said[..], seen.close), (&heard[..], Some(1011)));
}

/// 10 s without audio, or 310 s in all, end the take like `end` (final, then 1000).
#[tokio::test(start_paused = true)]
async fn idle_and_the_maximum_end_the_take() {
    let t0 = tokio::time::Instant::now();
    let (seen, _) = take(MockConfig::default(), HELLO, vec![audio()]).await;
    assert_eq!(
        seen,
        Seen {
            said: vec!["P:pon la serie".into(), "F:pon la serie".into()],
            close: Some(1000)
        }
    );
    let idle = t0.elapsed();
    assert!(
        idle >= Duration::from_secs(10) && idle < Duration::from_secs(12),
        "{idle:?}"
    );
    // Audio every 5 s never idles: the 310 s maximum ends it.
    let link = FakeGatewayLink::new(MockConfig::default());
    let mut s = link
        .connect(&link.addr(), WsRoute::Dictation)
        .await
        .unwrap();
    s.send(Frame::Text(HELLO.into())).await.unwrap();
    let t0 = tokio::time::Instant::now();
    s.send(audio()).await.unwrap();
    let closed = loop {
        match tokio::time::timeout(Duration::from_secs(5), s.recv()).await {
            Ok(Some(LinkEvent::Closed { code, .. })) => break code,
            Ok(Some(_)) => {} // the closing partial and final
            Err(_) => s.send(audio()).await.unwrap(),
            Ok(None) => panic!("transport gone"),
        }
    };
    assert_eq!(closed, 1000);
    let at = t0.elapsed();
    assert!(
        at >= Duration::from_secs(310) && at < Duration::from_secs(316),
        "{at:?}"
    );
}

/// The handshake's closes are `/ws/stream`'s: protocol (4003, before the token), invalid (4000),
/// wrong token (4010), missing scope (4011), binary first (4001).
#[tokio::test(start_paused = true)]
async fn handshake_refusals() {
    for (hello, want) in [
        (r#"{"protocol":4,"token":"test-client-key"}"#, 4003),
        (r#"{"protocol":4,"token":"otra"}"#, 4003),
        (r#"{"protocol":5}"#, 4000),
        (r#"{"protocol":5,"token":""}"#, 4000),
        (r#"{"protocol":5,"token":"otra"}"#, 4010),
        ("no es json", 4000),
    ] {
        let (seen, _) = take(MockConfig::default(), hello, vec![]).await;
        assert_eq!(seen.close, Some(want), "{hello}");
    }
    let at_limit = format!(r#"{{"protocol":5,"token":"{}"}}"#, "a".repeat(1024));
    assert_eq!(
        take(MockConfig::default(), &at_limit, vec![]).await.0.close,
        Some(4010)
    );
    let long = format!(r#"{{"protocol":5,"token":"{}"}}"#, "a".repeat(1025));
    assert_eq!(
        take(MockConfig::default(), &long, vec![]).await.0.close,
        Some(4000)
    );
    let huge = format!(r#"{{"protocol":5,"token":"{}"}}"#, "a".repeat(5000));
    assert_eq!(
        take(MockConfig::default(), &huge, vec![]).await.0.close,
        Some(4002)
    );
    let mut cfg = MockConfig::default();
    cfg.missing_scope = true;
    let (seen, _) = take(cfg, HELLO, vec![]).await;
    assert_eq!(seen.close, Some(4011));
    // No handshake within 5 s: 4900.
    let link = FakeGatewayLink::new(MockConfig::default());
    let mut s = link
        .connect(&link.addr(), WsRoute::Dictation)
        .await
        .unwrap();
    assert_eq!(read_all(&mut s).await.close, Some(4900));
    let link = FakeGatewayLink::new(MockConfig::default());
    let mut s = link
        .connect(&link.addr(), WsRoute::Dictation)
        .await
        .unwrap();
    s.send(audio()).await.unwrap();
    assert_eq!(read_all(&mut s).await.close, Some(4001));
}

/// One dictation per device: a new one closes the open one with 4901 (the new one goes on);
/// a revocation closes it with 4200.
#[tokio::test(start_paused = true)]
async fn one_dictation_per_device_and_revocation() {
    let link = FakeGatewayLink::new(MockConfig::default());
    let mut a = link
        .connect(&link.addr(), WsRoute::Dictation)
        .await
        .unwrap();
    a.send(Frame::Text(HELLO.into())).await.unwrap();
    a.send(audio()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(10)).await;
    let mut b = link
        .connect(&link.addr(), WsRoute::Dictation)
        .await
        .unwrap();
    b.send(Frame::Text(HELLO.into())).await.unwrap();
    assert_eq!(read_all(&mut a).await.close, Some(4901));
    b.send(audio()).await.unwrap();
    tokio::time::sleep(Duration::from_millis(10)).await;
    assert_eq!(
        link.close_all(4200, "credential revoked"),
        1,
        "only the open one is live"
    );
    assert_eq!(read_all(&mut b).await.close, Some(4200));
}

/// Over a real local WebSocket too: `/speech/dictation` reaches the dictation server.
#[test]
fn a_take_over_a_real_socket() {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message;
    fogar_testkit::run_async(async {
        let ok = tokio::time::timeout(Duration::from_secs(20), async {
            let gw = MockGateway::start(MockConfig::default()).await.unwrap();
            let url = gw.url().replace("/ws/stream", "/speech/dictation");
            let (mut ws, _) = tokio_tungstenite::connect_async(url).await.unwrap();
            ws.send(Message::Text(HELLO.into())).await.unwrap();
            ws.send(Message::Binary(vec![0u8; 1280].into()))
                .await
                .unwrap();
            ws.send(Message::Text(r#"{"type":"end"}"#.into()))
                .await
                .unwrap();
            let mut said = Vec::new();
            let mut close = None;
            while let Some(Ok(m)) = ws.next().await {
                match m {
                    Message::Text(t) => {
                        let v: serde_json::Value = serde_json::from_str(t.as_str()).unwrap();
                        said.push(v["type"].as_str().unwrap().to_owned());
                    }
                    Message::Close(f) => {
                        close = f.map(|f| u16::from(f.code));
                        break;
                    }
                    _ => {}
                }
            }
            assert_eq!(said, ["transcription_partial", "transcription"]);
            assert_eq!(close, Some(1000));
            assert_eq!(gw.routes_used(), [WsRoute::Dictation]);
            assert_eq!(gw.request_targets(), ["/speech/dictation"]);
        })
        .await;
        assert!(ok.is_ok(), "the take over a real socket never ended");
    });
}
