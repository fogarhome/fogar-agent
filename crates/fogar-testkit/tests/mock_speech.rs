//! `/speech` of the mock gateway (S4 PR 6, 5.1.1 `conversation_routes.py::message_speech`):
//! the voice of a finished reply, PCM16 LE mono 24 kHz, paced; 404 / 503 / 403 as the gateway.

#![allow(clippy::unwrap_used, clippy::expect_used)]

use fogar_ports::gateway_http::{GatewayHttp, HttpCall, PathId, ResponseBody};
use fogar_testkit::{EventsHub, FakeGatewayHttp, HttpRoutes, Scope};
use secrecy::SecretString;
use std::time::Duration;
use tokio::time::Instant;

fn token() -> SecretString {
    SecretString::from("tok-1")
}

fn rig() -> (EventsHub, FakeGatewayHttp) {
    let hub = EventsHub::new();
    let routes = HttpRoutes::fogar();
    hub.install(&routes);
    hub.seed_conversation("c1", "Casa");
    (hub, FakeGatewayHttp::new(routes))
}

fn speech(conv: &str, m: &str) -> HttpCall {
    HttpCall::Speech {
        id: PathId::new(conv).unwrap(),
        message: PathId::new(m).unwrap(),
    }
}

/// Status, the body's bytes and the sizes of its chunks.
async fn fetch<H: GatewayHttp>(
    http: &H,
    addr: &fogar_ports::gateway::GatewayAddr,
    call: HttpCall,
) -> (u16, Vec<u8>, Vec<usize>) {
    let mut r = http
        .open_stream(addr, &call, &token(), None, None)
        .await
        .unwrap();
    let mut body = Vec::new();
    let mut sizes = Vec::new();
    while let Some(c) = r.body.chunk().await.unwrap() {
        sizes.push(c.len());
        body.extend_from_slice(&c);
    }
    (r.status, body, sizes)
}

#[tokio::test(start_paused = true)]
async fn a_reply_from_history_sounds_at_playback_pace() {
    let (hub, http) = rig();
    hub.seed_history("c1", "user", "hola");
    let reply = hub.seed_history("c1", "assistant", "Hola, Sito.").unwrap();
    let t0 = Instant::now();
    let (status, body, sizes) = fetch(&http, &http.addr(), speech("c1", &reply)).await;
    assert_eq!(status, 200);
    // 1 s of 24 kHz PCM16: 48 000 bytes, a tone (not silence).
    assert_eq!(body.len(), 48_000);
    assert!(
        body.chunks(2)
            .any(|s| i16::from_le_bytes([s[0], s[1]]).abs() > 1000)
    );
    // Odd pieces: samples straddle chunks.
    assert!(sizes.iter().any(|n| n % 2 == 1), "{sizes:?}");
    let took = t0.elapsed();
    assert!(took >= Duration::from_millis(900), "{took:?}");
}

#[tokio::test(start_paused = true)]
async fn refusals_follow_the_gateway_order() {
    let (hub, http) = rig();
    let user = hub.seed_history("c1", "user", "hola").unwrap();
    let reply = hub.seed_history("c1", "assistant", "Hola.").unwrap();
    // Not an assistant reply, or unknown: 404 message_not_found.
    for m in [user.as_str(), "nope"] {
        let (status, body, _) = fetch(&http, &http.addr(), speech("c1", m)).await;
        assert_eq!(status, 404);
        assert!(String::from_utf8_lossy(&body).contains("message_not_found"));
    }
    // The lookup comes before the TTS: 503 only for a real reply.
    hub.set_config(|c| c.tts = false);
    let (status, body, _) = fetch(&http, &http.addr(), speech("c1", &reply)).await;
    assert_eq!(status, 503);
    assert!(String::from_utf8_lossy(&body).contains("tts_unavailable"));
    let (status, _, _) = fetch(&http, &http.addr(), speech("c1", "nope")).await;
    assert_eq!(status, 404);
    // `conversations:write` is required.
    hub.set_config(|c| c.tts = true);
    hub.missing_scope(Scope::Write);
    let (status, body, _) = fetch(&http, &http.addr(), speech("c1", &reply)).await;
    assert_eq!(status, 403);
    assert!(String::from_utf8_lossy(&body).contains("missing_scope"));
}

#[tokio::test(start_paused = true)]
async fn a_tts_that_drops_ends_the_body_cleanly() {
    let (hub, http) = rig();
    let reply = hub.seed_history("c1", "assistant", "Hola.").unwrap();
    hub.set_config(|c| c.speech_cut_after = Some(3));
    let (status, body, sizes) = fetch(&http, &http.addr(), speech("c1", &reply)).await;
    assert_eq!((status, sizes.len()), (200, 3));
    assert_eq!(body.len(), 3 * 4801);
}

#[tokio::test(start_paused = true)]
async fn a_stalled_tts_holds_the_stream_until_the_client_goes() {
    let (hub, http) = rig();
    let reply = hub.seed_history("c1", "assistant", "Hola.").unwrap();
    hub.set_config(|c| c.speech_stall_after = Some(1));
    let mut r = http
        .open_stream(&http.addr(), &speech("c1", &reply), &token(), None, None)
        .await
        .unwrap();
    assert!(r.body.chunk().await.unwrap().is_some());
    let next = tokio::time::timeout(Duration::from_secs(60), r.body.chunk()).await;
    assert!(next.is_err(), "silent, not ended");
    drop(r);
    tokio::time::sleep(Duration::from_millis(10)).await;
    assert_eq!(http.routes().disconnects(), 1);
}
