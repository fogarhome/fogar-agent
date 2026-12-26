//! The Linux adapters pass the same contract suites as the fakes.
#![cfg(target_os = "linux")]

use fogar_agent_linux::*;
use std::{
    path::PathBuf,
    sync::atomic::{AtomicU32, Ordering},
};

fn scratch_dir(tag: &str) -> PathBuf {
    static N: AtomicU32 = AtomicU32::new(0);
    std::env::temp_dir().join(format!(
        "fogar-{tag}-{}-{}",
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed)
    ))
}

struct Client(UdsIpcClient);

impl fogar_testkit::contract::ipc_server::IpcTestClient for Client {
    async fn request(
        &mut self,
        r: fogar_ports::ipc::IpcRequest,
    ) -> Option<fogar_ports::ipc::IpcResponse> {
        self.0.request(r).await
    }
    async fn next(&mut self) -> Option<fogar_ports::ipc::IpcResponse> {
        self.0.next().await
    }
    async fn send_half(&mut self, r: &fogar_ports::ipc::IpcRequest, first: bool) {
        assert!(
            self.0.send_half(r, first).await.is_some(),
            "split write failed"
        );
    }
}

fogar_testkit::system_probe_contract!(ProcSystemProbe);
fogar_testkit::secret_store_contract!(FileSecretStore::open(&scratch_dir("secrets")).unwrap());
fogar_testkit::audio_source_contract!(NoAudioSource);
fogar_testkit::audio_sink_contract!(NoAudioSink);
fogar_testkit::power_policy_contract!(LinuxPowerPolicy);
fogar_testkit::ipc_server_contract!({
    let server = UdsIpcServer::bind(&scratch_dir("ipc")).unwrap();
    let path = server.path().to_path_buf();
    (server, move || async move {
        Client(UdsIpcClient::connect(&path).await.unwrap())
    })
});

#[test]
fn secret_file_with_loose_permissions_is_refused() {
    use fogar_ports::secrets::{SecretKey, SecretStore};
    use std::os::unix::fs::PermissionsExt;
    let dir = scratch_dir("loose");
    let s = FileSecretStore::open(&dir).unwrap();
    s.put(SecretKey::GatewayClientKey, "k".to_owned().into())
        .unwrap();
    let f = dir.join("gateway_client_key");
    assert_eq!(
        std::fs::metadata(&f).unwrap().permissions().mode() & 0o777,
        0o600
    );
    std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(
        s.get(SecretKey::GatewayClientKey).is_err(),
        "world-readable key must not be used"
    );
}

#[test]
fn stale_socket_is_replaced_but_live_one_is_not() {
    fogar_testkit::run_async(async {
        let dir = scratch_dir("live");
        let live = UdsIpcServer::bind(&dir).unwrap();
        assert!(
            UdsIpcServer::bind(&dir).is_err(),
            "a live agent owns the socket"
        );
        drop(live);
        assert!(
            !dir.join("agent.sock").exists(),
            "socket file removed on drop"
        );

        // A crashed agent leaves the file behind with nobody listening.
        let stale = scratch_dir("stale");
        ensure_private_dir(&stale).unwrap();
        drop(std::os::unix::net::UnixListener::bind(stale.join("agent.sock")).unwrap());
        assert!(stale.join("agent.sock").exists());
        assert!(
            UdsIpcServer::bind(&stale).is_ok(),
            "stale socket from a dead process is replaced"
        );

        // A non-socket file at the path is never deleted.
        let occupied = scratch_dir("occupied");
        ensure_private_dir(&occupied).unwrap();
        std::fs::write(occupied.join("agent.sock"), b"not a socket").unwrap();
        assert!(UdsIpcServer::bind(&occupied).is_err());
        assert!(occupied.join("agent.sock").exists());
    });
}

/// v21 through the real socket: two connections (one reads every view, one is sent only some and
/// reads them late, as a watch skips versions), a re-subscription mid-stream, and a raw reader
/// that sees the patches on the wire. Every rebuilt view equals what a whole view would show.
/// Writes and reads in one task: keep the views small (far under a frame) or a full socket
/// buffer would hang it instead of failing.
#[test]
fn conversation_patches_rebuild_the_view_over_the_socket() {
    use fogar_host::ipc_wire::{decode_response, encode_response};
    use fogar_ports::ipc::{
        ConversationView, IpcConn, IpcResponse, IpcServer, ListState, MessageView, TurnOutcome,
        TurnView, ViewEntry,
    };
    use tokio::io::AsyncReadExt;

    fn whole(v: &ConversationView) -> IpcResponse {
        decode_response(&encode_response(IpcResponse::Conversation(v.clone())).unwrap()).unwrap()
    }

    fn step(v: &mut ConversationView, i: usize) {
        let open = matches!(v.entries.last(), Some(ViewEntry::Turn(t)) if t.outcome.is_none());
        if !open || i.is_multiple_of(40) {
            if let Some(ViewEntry::Turn(t)) = v.entries.last_mut() {
                t.outcome = Some(TurnOutcome::Done);
            }
            let mut m = MessageView::default();
            m.text = format!("pregunta {i} 🙂");
            m.mine = true;
            v.entries.push(ViewEntry::Message(m));
            let mut t = TurnView::default();
            t.turn_id = format!("t-{i}");
            t.by_self = true;
            v.entries.push(ViewEntry::Turn(t));
        }
        if let Some(ViewEntry::Turn(t)) = v.entries.last_mut() {
            t.reply
                .push_str(["Vale, ", "ñ", "👨‍👩‍👧", "e\u{301} ", "\"q\"\n"][i % 5]);
        }
        while v.entries.len() > 2 * fogar_ports::ipc::CONVERSATION_MAX_TURNS {
            v.entries.remove(0);
        }
    }

    fogar_testkit::run_async(async {
        let server = UdsIpcServer::bind(&scratch_dir("patch")).unwrap();
        let path = server.path().to_path_buf();
        let mut fast = UdsIpcClient::connect(&path).await.unwrap();
        let (_, mut fast_conn) = server.accept().await.unwrap();
        let mut slow = UdsIpcClient::connect(&path).await.unwrap();
        let (_, mut slow_conn) = server.accept().await.unwrap();
        let mut raw = tokio::net::UnixStream::connect(&path).await.unwrap();
        let (_, mut raw_conn) = server.accept().await.unwrap();

        for conn in [&mut fast_conn, &mut slow_conn, &mut raw_conn] {
            conn.send(IpcResponse::ConversationSubscribed)
                .await
                .unwrap();
        }
        for c in [&mut fast, &mut slow] {
            assert!(matches!(
                c.next().await,
                Some(IpcResponse::ConversationSubscribed)
            ));
        }
        let mut v = ConversationView::default();
        v.id = Some("c-1".into());
        v.state = ListState::Ready;
        let (mut patches, mut frames, mut pending) = (0, 0, Vec::new());
        let mut len = [0u8; 4];
        let mut body = Vec::new();
        for i in 0..600 {
            step(&mut v, i);
            if i == 300 {
                // Re-subscription mid-stream: the next view goes whole.
                fast_conn
                    .send(IpcResponse::ConversationSubscribed)
                    .await
                    .unwrap();
                assert!(matches!(
                    fast.next().await,
                    Some(IpcResponse::ConversationSubscribed)
                ));
            }
            fast_conn
                .send(IpcResponse::Conversation(v.clone()))
                .await
                .unwrap();
            assert_eq!(fast.next().await, Some(whole(&v)), "fast reader, view {i}");

            raw_conn
                .send(IpcResponse::Conversation(v.clone()))
                .await
                .unwrap();
            raw.read_exact(&mut len).await.unwrap();
            body.resize(u32::from_be_bytes(len) as usize, 0);
            raw.read_exact(&mut body).await.unwrap();
            frames += 1;
            patches += usize::from(body.starts_with(br#"{"type":"conversation_patch""#));

            if i.is_multiple_of(3) {
                slow_conn
                    .send(IpcResponse::Conversation(v.clone()))
                    .await
                    .unwrap();
                pending.push(whole(&v));
            }
            if pending.len() == 4 {
                // Reads late: four frames queued in the socket.
                for (k, w) in pending.drain(..).enumerate() {
                    assert_eq!(slow.next().await, Some(w), "slow reader, view {i}.{k}");
                }
            }
        }
        assert!(
            patches * 10 > frames * 9,
            "{patches} patches of {frames} frames"
        );
    });
}
