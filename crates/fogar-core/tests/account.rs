//! S4 acceptance (paused time, fakes): signing in over the IPC, every `LoginFailure`, persist
//! before `LoggedIn`, the option-B address rule (no password in clear text over the LAN), logout
//! (always clears), revocation, IPC-4 authorization, discovery, the status subscription and the
//! version handshake.
#![allow(clippy::disallowed_methods, clippy::unwrap_used, clippy::expect_used)] // the harness drives tokio's paused clock directly

mod common;
use common::*;
use fogar_core::{AccountRecord, LinkState};
use fogar_ports::{
    gateway::GatewayAddr,
    ipc::{
        IPC_VERSION, IpcRequest, IpcResponse, LinkPhase, LoginFailure, LoginForm, Password,
        ServiceState, StatusReport,
    },
    secrets::{SecretKey, SecretStore as _},
};
use fogar_testkit::{FakeIpcClient, FakeTailnet, HttpRoutes, MemorySecretStore, MockConfig};
use std::{sync::Arc, time::Duration};

/// The token is the one the in-memory gateway accepts (`MockConfig::default().client_key`).
const TOKEN: &str = "test-client-key";
const PASSWORD: &str = "hunter2-secreta-ñ";
const LOGIN_OK: &str = r#"{"client_id":"c-9","token":"test-client-key","scopes":["conversations:read","conversations:write"],"user":{"id":"u-1","username":"sito","display_name":"Sito","role":"member"},"home":{"id":"home","name":"green-house"}}"#;

/// A rig that is NOT signed in, with an IPC socket and a Fogar answering `/auth/login` with 201
/// and `/auth/logout` with 204.
fn signed_out() -> RigBuilder<fogar_testkit::FakeGatewayLink> {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.secrets = Arc::new(MemorySecretStore::default());
    b.with_ipc = true;
    b.routes.set("POST", "/auth/login", 201, LOGIN_OK);
    b.routes.set("POST", "/auth/logout", 204, "");
    b
}

fn login(address: &str, username: &str, password: &str) -> IpcRequest {
    IpcRequest::Login(Box::new(LoginForm {
        address: address.into(),
        username: username.into(),
        password: Password::parse(password),
        new_password: None,
    }))
}

fn login_ok(address: &str) -> IpcRequest {
    login(address, "  sito ", PASSWORD)
}

async fn client(rig: &Rig) -> FakeIpcClient {
    rig.ipc.as_ref().unwrap().client().await
}

fn posts(routes: &HttpRoutes) -> usize {
    routes.seen().iter().filter(|r| r.method == "POST").count()
}

async fn event(c: &mut FakeIpcClient) -> StatusReport {
    match within(Duration::from_secs(600), c.next()).await {
        Some(IpcResponse::Event(r)) => r,
        other => panic!("expected an Event, got {other:?}"),
    }
}

async fn event_until(c: &mut FakeIpcClient, mut pred: impl FnMut(&StatusReport) -> bool) {
    loop {
        if pred(&event(c).await) {
            return;
        }
    }
}

/// Ready within 5 s: the signed-out link has no timer, so only the account-change signal can
/// get it there this fast.
async fn ready_promptly(h: &mut fogar_core::HealthProbe) {
    within(
        Duration::from_secs(5),
        h.wait_link(|v| matches!(v.state, LinkState::Ready { .. })),
    )
    .await;
}

#[tokio::test(start_paused = true)]
async fn login_stores_the_account_and_connects() {
    let mut rig = signed_out().start();
    wait_state(&mut rig.health, |v| v.state == LinkState::NotPaired).await;
    let mut c = client(&rig).await;
    assert_eq!(
        c.request(IpcRequest::Hello {
            version: IPC_VERSION
        })
        .await,
        Some(IpcResponse::Hello {
            version: IPC_VERSION
        })
    );
    assert_eq!(
        c.request(IpcRequest::Subscribe).await,
        Some(IpcResponse::Subscribed)
    );
    let first = event(&mut c).await;
    assert_eq!(
        (first.phase, first.gateway.clone()),
        (LinkPhase::NotPaired, None)
    );

    let mut p = client(&rig).await;
    let r = p.request(login_ok("127.0.0.1:8004")).await;
    // Persist-before-ack: the account is in the store the moment `LoggedIn` is read.
    assert!(rig.secrets.contains(SecretKey::GatewayAccount));
    let Some(IpcResponse::LoggedIn(info)) = r else {
        panic!("{r:?}")
    };
    assert_eq!(
        (
            info.address.as_str(),
            info.name.as_str(),
            info.version.as_str(),
            info.client_name.as_str(),
            info.user.as_str(),
        ),
        (
            "http://127.0.0.1:8004",
            "green-house",
            "5.0.0",
            test_config().client_name.as_str(),
            "Sito"
        )
    );
    // What went over the wire: the well-known probe, then the login (username trimmed, the
    // password as typed, our device name, the app type and the three scopes we ask for).
    let seen = rest(&rig.routes);
    assert_eq!(seen[0].path, "/.well-known/fogar-gateway");
    let post = seen.iter().find(|r| r.method == "POST").unwrap();
    assert_eq!(post.path, "/auth/login");
    assert_eq!(post.authorization, None);
    let mut body: serde_json::Value = serde_json::from_slice(&post.body).unwrap();
    let id = body.as_object_mut().unwrap().remove("installation_id");
    assert_eq!(id.unwrap().as_str().unwrap().len(), 32);
    assert_eq!(
        body,
        serde_json::json!({
            "username": "sito",
            "password": PASSWORD,
            "device_name": test_config().client_name,
            "client_type": "app",
            "scopes": ["conversations:write", "home:read", "home:control", "home:announce", "home:admin"],
        })
    );

    // The link starts on the new account and the subscriber sees it.
    ready_promptly(&mut rig.health).await;
    assert_eq!(rig.hub.subscribers(), 1, "the account token works");
    event_until(&mut c, |r| {
        r.phase == LinkPhase::Ready && r.gateway.as_deref() == Some(&*info)
    })
    .await;
    let s = p.request(IpcRequest::Status).await;
    assert!(
        matches!(&s, Some(IpcResponse::Status(r)) if r.gateway.as_deref() == Some(&*info)),
        "{s:?}"
    );
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

/// Old pairing items (S1 record, slice-0 key) are deleted at login and never read: a store that
/// holds only them is signed out.
#[tokio::test(start_paused = true)]
async fn login_deletes_legacy_pairing_items() {
    let b = signed_out();
    let legacy = r#"{"v":1,"address":"http://127.0.0.1:8004","client_id":"c-1","client_key":"test-client-key","gateway_name":"g","gateway_version":"1","client_name":"Mac"}"#;
    b.secrets
        .put(SecretKey::GatewayPairing, legacy.to_owned().into())
        .unwrap();
    b.secrets
        .put(SecretKey::GatewayClientKey, TOKEN.to_owned().into())
        .unwrap();
    let mut rig = b.start();
    wait_state(&mut rig.health, |v| v.state == LinkState::NotPaired).await;
    tokio::time::sleep(Duration::from_secs(600)).await;
    assert_eq!(rig.hub.stream_opens(), 0, "legacy items are never used");
    let mut c = client(&rig).await;
    let r = c.request(login_ok("127.0.0.1")).await;
    assert!(matches!(r, Some(IpcResponse::LoggedIn(_))), "{r:?}");
    assert!(!rig.secrets.contains(SecretKey::GatewayPairing));
    assert!(!rig.secrets.contains(SecretKey::GatewayClientKey));
    assert!(rig.secrets.contains(SecretKey::GatewayAccount));
    ready_promptly(&mut rig.health).await;
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

/// Logs in against a gateway whose `/auth/login` answers `status` + `body`; returns the answer.
/// Asserts nothing was stored and the link never started.
async fn login_against(status: u16, body: &str) -> Option<IpcResponse> {
    let b = signed_out();
    b.routes.set("POST", "/auth/login", status, body.to_owned());
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = c.request(login_ok("127.0.0.1:8004")).await;
    let logins = rig
        .routes
        .seen()
        .iter()
        .filter(|r| r.path == "/auth/login")
        .count();
    assert_eq!(logins, 1, "{status} {body}");
    assert!(!rig.secrets.contains(SecretKey::GatewayAccount));
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert_eq!(rig.health.snapshot().stats.connect_attempts, 0);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    r
}

#[tokio::test(start_paused = true)]
async fn invalid_credentials_store_nothing() {
    assert_eq!(
        login_against(401, r#"{"detail":"invalid_credentials"}"#).await,
        Some(IpcResponse::LoginFailed(LoginFailure::InvalidCredentials))
    );
}

#[tokio::test(start_paused = true)]
async fn insecure_transport_is_reported() {
    assert_eq!(
        login_against(403, r#"{"detail":"insecure_transport"}"#).await,
        Some(IpcResponse::LoginFailed(LoginFailure::InsecureTransport))
    );
    // A password someone else set (gateway 5.40): each answer has its own way out.
    for (status, code, f) in [
        (
            403,
            "password_change_required",
            LoginFailure::PasswordChangeRequired,
        ),
        (
            403,
            "password_change_on_device",
            LoginFailure::PasswordChangeOnDevice,
        ),
        (422, "password_unchanged", LoginFailure::PasswordUnchanged),
    ] {
        let body = format!(r#"{{"detail":"{code}"}}"#);
        assert_eq!(
            login_against(status, &body).await,
            Some(IpcResponse::LoginFailed(f))
        );
    }
    // Another 403 is not "use https".
    assert_eq!(
        login_against(403, r#"{"detail":"missing_scope"}"#).await,
        Some(IpcResponse::LoginFailed(LoginFailure::GatewayError))
    );
}

/// The password the person chooses goes with the temporary one, and signs in.
#[tokio::test(start_paused = true)]
async fn a_chosen_password_goes_with_the_temporary_one() {
    let rig = signed_out().start();
    let mut c = client(&rig).await;
    let IpcRequest::Login(mut form) = login_ok("127.0.0.1:8004") else {
        unreachable!()
    };
    form.new_password = Password::parse("la mía \"nueva\"");
    let r = c.request(IpcRequest::Login(form)).await;
    assert!(matches!(r, Some(IpcResponse::LoggedIn(_))), "{r:?}");
    let seen = rig.routes.seen();
    let login = seen.iter().find(|r| r.path == "/auth/login").unwrap();
    let body: serde_json::Value = serde_json::from_slice(&login.body).unwrap();
    assert_eq!(body["password"], PASSWORD);
    assert_eq!(body["new_password"], "la mía \"nueva\"");
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn too_many_attempts_is_reported() {
    assert_eq!(
        login_against(429, r#"{"detail":"too_many_attempts"}"#).await,
        Some(IpcResponse::LoginFailed(LoginFailure::TooManyAttempts))
    );
}

#[tokio::test(start_paused = true)]
async fn unexpected_answers_are_gateway_errors() {
    for (status, body) in [
        (500, r#"{"detail":"boom"}"#),
        (422, r#"{"detail":[{"loc":["body"]}]}"#),
        (200, LOGIN_OK),
        // 201, but not a login reply / an unusable token.
        (201, r#"{"client_id":"c"}"#),
        (201, &LOGIN_OK.replace("test-client-key", "a b")),
        (201, &LOGIN_OK.replace("test-client-key", "")),
        (201, &LOGIN_OK.replace("test-client-key", &"k".repeat(1025))),
    ] {
        assert_eq!(
            login_against(status, body).await,
            Some(IpcResponse::LoginFailed(LoginFailure::GatewayError)),
            "{status} {body}"
        );
    }
}

/// The `Authorization` of every `POST /auth/logout` the gateway saw.
fn logouts(routes: &HttpRoutes) -> Vec<Option<String>> {
    routes
        .seen()
        .into_iter()
        .filter(|r| r.method == "POST" && r.path == "/auth/logout")
        .map(|r| r.authorization)
        .collect()
}

/// A 201 we cannot keep leaves no orphan device: the agent logs the new token out (best effort)
/// before answering. Unusable token, and a store that fails.
#[tokio::test(start_paused = true)]
async fn unkept_login_logs_the_new_device_out() {
    let long = "k".repeat(1025);
    let b = signed_out();
    b.routes.set(
        "POST",
        "/auth/login",
        201,
        LOGIN_OK.replace("test-client-key", &long),
    );
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = c.request(login_ok("127.0.0.1")).await;
    assert_eq!(
        r,
        Some(IpcResponse::LoginFailed(LoginFailure::GatewayError))
    );
    assert_eq!(logouts(&rig.routes), [Some(format!("Bearer {long}"))]);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    // The store failing after the 201: `storage_read_back_failure_is_storage_failed`.
}

/// Failures decided before the gateway is asked to check the password.
#[tokio::test(start_paused = true)]
async fn input_and_discovery_failures() {
    // (address, username, password, well-known service, expected, requests seen)
    let rows: &[(&str, &str, &str, &str, LoginFailure, usize)] = &[
        (
            "u:p@host",
            "sito",
            PASSWORD,
            "fogar-gateway",
            LoginFailure::BadAddress,
            0,
        ),
        (
            "127.0.0.1",
            "  ",
            PASSWORD,
            "fogar-gateway",
            LoginFailure::BadCredentialsInput,
            0,
        ),
        (
            "127.0.0.1",
            &"a".repeat(65),
            PASSWORD,
            "fogar-gateway",
            LoginFailure::BadCredentialsInput,
            0,
        ),
        (
            "127.0.0.1",
            "sito",
            "",
            "fogar-gateway",
            LoginFailure::BadCredentialsInput,
            0,
        ),
        (
            "127.0.0.1:9",
            "sito",
            PASSWORD,
            "fogar-gateway",
            LoginFailure::Unreachable,
            0,
        ),
        (
            "127.0.0.1:8004",
            "sito",
            PASSWORD,
            "something-else",
            LoginFailure::NotAGateway,
            2,
        ),
    ];
    for (address, username, password, service, expected, n_seen) in rows {
        let b = signed_out();
        b.routes.set(
            "GET",
            "/.well-known/fogar-gateway",
            200,
            format!(r#"{{"service":"{service}","version":"1"}}"#),
        );
        let rig = b.start();
        let mut c = client(&rig).await;
        let r = c.request(login(address, username, password)).await;
        assert_eq!(
            r,
            Some(IpcResponse::LoginFailed(*expected)),
            "{address} {username:?}"
        );
        assert_eq!(rest(&rig.routes).len(), *n_seen, "{expected:?}");
        assert_eq!(posts(&rig.routes), 0);
        assert!(!rig.secrets.contains(SecretKey::GatewayAccount));
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

/// Option B: the password never goes in clear text to the home LAN, whatever answers there.
/// Refused before any request, without asking the tailnet.
#[tokio::test(start_paused = true)]
async fn lan_address_needs_secure_without_network() {
    for address in [
        "192.168.1.50",
        "http://192.168.1.50:8004",
        "10.0.0.2:8004",
        "172.16.0.1",
        "169.254.1.1",
        "[fd00::1]:8004",
        "green-house.local",
        "8.8.8.8",
    ] {
        let mut b = signed_out();
        b.http_addrs = vec!["192.168.1.50:8004", "127.0.0.1:8004"];
        b.tailnet = FakeTailnet::with_peers(&["100.64.0.20"]);
        let calls = b.tailnet.calls.clone();
        let rig = b.start();
        let mut c = client(&rig).await;
        let r = c.request(login_ok(address)).await;
        assert_eq!(
            r,
            Some(IpcResponse::LoginFailed(LoginFailure::NeedsSecureAddress)),
            "{address}"
        );
        assert!(rest(&rig.routes).is_empty(), "{address}: no request at all");
        assert_eq!(calls.load(std::sync::atomic::Ordering::Relaxed), 0);
        assert!(!rig.secrets.contains(SecretKey::GatewayAccount));
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

/// Without the development switch, this machine is not trusted either: another local user can
/// listen on 127.0.0.1:8004 and receive the password, then the token. Refused before any request.
#[tokio::test(start_paused = true)]
async fn loopback_needs_secure_without_network() {
    for address in [
        "127.0.0.1",
        "http://127.0.0.1:8004",
        "127.0.0.2:8004",
        "[::1]:8004",
        "[::ffff:127.0.0.1]:8004",
        "localhost:8004",
    ] {
        let mut b = signed_out();
        b.cfg.login_over_loopback = false;
        b.http_addrs = vec!["127.0.0.1:8004"];
        b.tailnet = FakeTailnet::with_peers(&["100.64.0.20"]);
        let calls = b.tailnet.calls.clone();
        let rig = b.start();
        let mut c = client(&rig).await;
        let r = c.request(login_ok(address)).await;
        assert_eq!(
            r,
            Some(IpcResponse::LoginFailed(LoginFailure::NeedsSecureAddress)),
            "{address}"
        );
        assert!(rest(&rig.routes).is_empty(), "{address}: no request at all");
        assert_eq!(calls.load(std::sync::atomic::Ordering::Relaxed), 0);
        assert!(!rig.secrets.contains(SecretKey::GatewayAccount));
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

/// What people type for a gateway on Tailscale (its short name, its IP, no port, no `https`) signs
/// in at the full name it answers by; a machine that Tailscale does not list, nowhere.
#[tokio::test(start_paused = true)]
async fn login_finds_the_full_name_of_a_tailnet_machine() {
    const FULL: &str = "https://green-house.tail1234.ts.net:8004";
    const CLEAR: &str = "http://100.64.0.10:8004";
    let insecure = Err(LoginFailure::NeedsSecureAddress);
    for (typed, serving, expected) in [
        ("https://green-house:8004", FULL, Ok(FULL)),
        ("green-house", FULL, Ok(FULL)),
        ("https://100.64.0.10:8004", FULL, Ok(FULL)),
        ("100.64.0.10:8004", FULL, Ok(FULL)),
        ("green-house.tail1234.ts.net", FULL, Ok(FULL)),
        ("https://green-house.tail1234.ts.net", FULL, Ok(FULL)),
        ("green", FULL, insecure),
        (
            "https://100.64.0.99:8004",
            FULL,
            Err(LoginFailure::Unreachable),
        ),
        ("green-house.other.ts.net", FULL, insecure),
        // Only plain http, to the IP that Tailscale lists; never for someone who typed https.
        ("green-house", CLEAR, Ok(CLEAR)),
        (
            "https://green-house:8004",
            CLEAR,
            Err(LoginFailure::Unreachable),
        ),
    ] {
        let mut b = signed_out();
        b.http_addrs = vec![serving];
        b.tailnet =
            FakeTailnet::with_named_peers(&[("100.64.0.10", Some("green-house.tail1234.ts.net."))]);
        let rig = b.start();
        let mut c = client(&rig).await;
        let r = match c.request(login_ok(typed)).await {
            Some(IpcResponse::LoggedIn(info)) => Ok(info.address),
            Some(IpcResponse::LoginFailed(f)) => Err(f),
            r => panic!("{typed}: {r:?}"),
        };
        assert_eq!(r, expected.map(String::from), "{typed}, serving {serving}");
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

/// A tailnet IP literal is trusted only when Tailscale lists it as a peer (CGNAT operators use
/// 100.64/10 too).
#[tokio::test(start_paused = true)]
async fn tailnet_ip_needs_tailscale_to_list_it() {
    for (tailnet, ok) in [
        (FakeTailnet::unsupported(), false),
        (FakeTailnet::not_running(), false),
        (FakeTailnet::hanging(), false),
        (FakeTailnet::with_peers(&["100.89.15.8"]), false),
        (
            FakeTailnet::with_peers(&["100.64.0.1", "100.64.0.20"]),
            true,
        ),
    ] {
        let mut b = signed_out();
        b.http_addrs = vec!["100.64.0.20:8004"];
        b.tailnet = tailnet;
        let budget = b.cfg.tailnet_timeout;
        let rig = b.start();
        let mut c = client(&rig).await;
        let r = within(
            budget + Duration::from_secs(1),
            c.request(login_ok("100.64.0.20")),
        )
        .await;
        if ok {
            assert!(matches!(r, Some(IpcResponse::LoggedIn(_))), "{r:?}");
        } else {
            assert_eq!(
                r,
                Some(IpcResponse::LoginFailed(LoginFailure::NeedsSecureAddress))
            );
            assert!(rest(&rig.routes).is_empty());
        }
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

/// The core's check passes (`localhost`, development `login_over_loopback`), but the name
/// resolves to the LAN: the adapter refuses the login before sending it, and the person hears
/// `NeedsSecureAddress`.
#[tokio::test(start_paused = true)]
async fn adapter_refusal_after_the_core_check_needs_secure() {
    let mut b = signed_out();
    b.http_addrs = vec!["localhost:8004"];
    b.names_resolve_to_lan = true;
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = c.request(login_ok("localhost:8004")).await;
    assert_eq!(
        r,
        Some(IpcResponse::LoginFailed(LoginFailure::NeedsSecureAddress))
    );
    // Discovery answered; the login never reached the gateway.
    assert_eq!(rest(&rig.routes).len(), 1);
    assert_eq!(posts(&rig.routes), 0);
    assert!(!rig.secrets.contains(SecretKey::GatewayAccount));
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

/// Loopback here only because `test_config()` turns on `login_over_loopback` (development).
#[tokio::test(start_paused = true)]
async fn ts_net_and_https_and_loopback_are_accepted() {
    for address in [
        "127.0.0.1:8004",
        "[::1]:8004",
        "localhost:8004",
        "https://gw.tail1234.ts.net:8004",
        "https://fogar.example.com",
    ] {
        let mut b = signed_out();
        b.http_addrs = vec![address];
        let rig = b.start();
        let mut c = client(&rig).await;
        let r = c.request(login_ok(address)).await;
        let Some(IpcResponse::LoggedIn(info)) = r else {
            panic!("{address}: {r:?}")
        };
        assert_eq!(
            fogar_ports::gateway::GatewayAddr::parse(&info.address),
            fogar_ports::gateway::GatewayAddr::parse(address)
        );
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
    // A name that only contains `ts.net` is not a tailnet name; a real `.ts.net` name in clear
    // is refused too: the resolver (the LAN's, with Tailscale DNS off) picks where it goes, so
    // clear text only goes to a tailnet IP that Tailscale lists.
    for address in ["evil-ts.net:8004", "gw.tail1234.ts.net:8004"] {
        let mut b = signed_out();
        b.http_addrs = vec![address];
        let rig = b.start();
        let mut c = client(&rig).await;
        let r = c.request(login_ok(address)).await;
        assert_eq!(
            r,
            Some(IpcResponse::LoginFailed(LoginFailure::NeedsSecureAddress)),
            "{address}"
        );
        assert_eq!(posts(&rig.routes), 0, "{address}");
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

#[tokio::test(start_paused = true)]
async fn already_signed_in_and_busy() {
    // Signed in: refused without network.
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    // The link's own reads (its well-known included) are done once it is ready.
    let before = rest(&rig.routes).len();
    let mut c = client(&rig).await;
    let r = c.request(login_ok("127.0.0.1")).await;
    assert_eq!(
        r,
        Some(IpcResponse::LoginFailed(LoginFailure::AlreadySignedIn))
    );
    assert_eq!(rest(&rig.routes).len(), before);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);

    // One sign-in at a time.
    let b = signed_out();
    b.routes
        .set_delayed("POST", "/auth/login", 201, LOGIN_OK, Duration::from_secs(3));
    let rig = b.start();
    let mut first = client(&rig).await;
    let mut second = client(&rig).await;
    let slow = first.request(login_ok("127.0.0.1"));
    tokio::pin!(slow);
    let busy = tokio::select! {
        r = &mut slow => panic!("answered too early: {r:?}"),
        r = async {
            tokio::time::sleep(Duration::from_secs(1)).await;
            second.request(login_ok("127.0.0.1")).await
        } => r,
    };
    assert_eq!(busy, Some(IpcResponse::LoginFailed(LoginFailure::Busy)));
    assert!(matches!(slow.await, Some(IpcResponse::LoggedIn(_))));
    assert_eq!(posts(&rig.routes), 1);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn no_answer_to_login_is_a_gateway_error_within_the_deadline() {
    let b = signed_out();
    let timeout = b.cfg.account_timeout;
    b.routes
        .set_delayed("POST", "/auth/login", 201, LOGIN_OK, timeout * 3);
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = within(
        timeout + Duration::from_secs(5),
        c.request(login_ok("127.0.0.1")),
    )
    .await;
    assert_eq!(
        r,
        Some(IpcResponse::LoginFailed(LoginFailure::GatewayError))
    );
    assert!(!rig.secrets.contains(SecretKey::GatewayAccount));
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

/// The token arrived but the store did not keep it (read-back fails): `StorageFailed`, nothing
/// left behind, the link stays signed out.
#[tokio::test(start_paused = true)]
async fn storage_read_back_failure_is_storage_failed() {
    let b = signed_out();
    b.routes
        .set_delayed("POST", "/auth/login", 201, LOGIN_OK, Duration::from_secs(2));
    let mut rig = b.start();
    wait_state(&mut rig.health, |v| v.state == LinkState::NotPaired).await;
    let mut c = client(&rig).await;
    let pending = c.request(login_ok("127.0.0.1"));
    tokio::pin!(pending);
    // While `/auth/login` is in flight (past the AlreadySignedIn check): the next read fails.
    let r = tokio::select! {
        r = &mut pending => panic!("answered too early: {r:?}"),
        () = tokio::time::sleep(Duration::from_secs(1)) => {
            rig.secrets.fail_next(1);
            pending.await
        }
    };
    assert_eq!(
        r,
        Some(IpcResponse::LoginFailed(LoginFailure::StorageFailed))
    );
    assert!(!rig.secrets.contains(SecretKey::GatewayAccount));
    // No orphan device: the token we could not keep was logged out.
    assert_eq!(logouts(&rig.routes), [Some(format!("Bearer {TOKEN}"))]);
    tokio::time::sleep(Duration::from_secs(120)).await;
    assert_eq!(rig.health.snapshot().link, LinkState::NotPaired);
    assert_eq!(rig.health.snapshot().stats.connect_attempts, 0);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn logout_calls_the_gateway_and_clears() {
    let b = signed_out();
    let damaged = "x y".to_owned().into();
    b.secrets.put(SecretKey::InstallationId, damaged).unwrap();
    let mut rig = b.start();
    let mut c = client(&rig).await;
    let r = c.request(login_ok("127.0.0.1")).await;
    assert!(matches!(r, Some(IpcResponse::LoggedIn(_))), "{r:?}");
    ready_promptly(&mut rig.health).await;
    assert_eq!(
        c.request(IpcRequest::Logout).await,
        Some(IpcResponse::LoggedOut {
            gateway_reached: true
        })
    );
    let out = rest(&rig.routes).into_iter().last().unwrap();
    assert_eq!(
        (out.method.as_str(), out.path.as_str()),
        ("POST", "/auth/logout")
    );
    assert_eq!(out.authorization.as_deref(), Some("Bearer test-client-key"));
    assert!(!rig.secrets.contains(SecretKey::GatewayAccount));
    let v = wait_state(&mut rig.health, |v| v.state == LinkState::NotPaired).await;
    assert_eq!(v.gateway, None);
    eventually(Duration::from_secs(5), || rig.hub.subscribers() == 0).await;
    let opens = rig.hub.stream_opens();
    tokio::time::sleep(Duration::from_secs(600)).await;
    assert_eq!(rig.hub.stream_opens(), opens, "signed out: no reconnect");

    // Signing in again works at once; a second logout with nothing stored still answers.
    let mut c = client(&rig).await; // the first one was closed for being idle
    let r = c.request(login_ok("127.0.0.1")).await;
    assert!(matches!(r, Some(IpcResponse::LoggedIn(_))), "{r:?}");
    within(
        Duration::from_secs(5),
        rig.health
            .wait_link(|v| matches!(v.state, LinkState::Ready { session: 2 })),
    )
    .await;
    assert!(matches!(
        c.request(IpcRequest::Logout).await,
        Some(IpcResponse::LoggedOut { .. })
    ));
    assert_eq!(
        c.request(IpcRequest::Logout).await,
        Some(IpcResponse::LoggedOut {
            gateway_reached: false
        })
    );
    // Both sign-ins say they are the same installation: the gateway keeps one device.
    let ids: Vec<serde_json::Value> = rest(&rig.routes)
        .iter()
        .filter(|r| r.path == "/auth/login")
        .map(|r| serde_json::from_slice::<serde_json::Value>(&r.body).unwrap())
        .map(|b| b["installation_id"].clone())
        .collect();
    assert_eq!(ids.len(), 2);
    assert_eq!(ids[0], ids[1]);
    assert_eq!(
        ids[0].as_str().unwrap().len(),
        32,
        "the damaged one is gone"
    );
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

/// The gateway is down or broken: the account is deleted anyway, and the answer says the gateway
/// was not reached (the app tells the person to remove the device from the web).
#[tokio::test(start_paused = true)]
async fn logout_with_gateway_down_still_clears() {
    for broken in ["silent", "500", "dead"] {
        let mut b = RigBuilder::fake(MockConfig::default());
        b.with_ipc = true;
        let timeout = b.cfg.account_timeout;
        match broken {
            "silent" => {
                b.routes
                    .set_delayed("POST", "/auth/logout", 204, "", Duration::from_secs(3600))
            }
            "500" => b.routes.set("POST", "/auth/logout", 500, ""),
            _ => b.http_addrs = vec!["127.0.0.1:9"],
        }
        let mut rig = b.start();
        // "dead": no gateway answers at all, so the link never gets up either.
        if broken != "dead" {
            wait_ready(&mut rig.health).await;
        }
        let mut c = client(&rig).await;
        let r = within(
            timeout + Duration::from_secs(5),
            c.request(IpcRequest::Logout),
        )
        .await;
        assert_eq!(
            r,
            Some(IpcResponse::LoggedOut {
                gateway_reached: false
            }),
            "{broken}"
        );
        assert!(!rig.secrets.contains(SecretKey::GatewayAccount), "{broken}");
        wait_state(&mut rig.health, |v| v.state == LinkState::NotPaired).await;
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

/// `401 not_authenticated` on `/events`: the account is deleted and the link waits for a new
/// sign-in (no retry); signing in again brings it back at once.
#[tokio::test(start_paused = true)]
async fn revocation_deletes_the_account() {
    {
        let mut b = RigBuilder::fake(MockConfig::default());
        b.with_ipc = true;
        b.routes.set("POST", "/auth/login", 201, LOGIN_OK);
        let mut rig = b.start();
        wait_ready(&mut rig.health).await;
        rig.hub.revoke();
        wait_state(&mut rig.health, |v| v.state == LinkState::NotPaired).await;
        assert!(!rig.secrets.contains(SecretKey::GatewayAccount));
        // Past the post-revocation backoff: the link sits in the timer-less signed-out wait.
        let opens = rig.hub.stream_opens();
        tokio::time::sleep(Duration::from_secs(90)).await;
        assert_eq!(rig.hub.stream_opens(), opens);
        rig.hub.restore();
        let mut c = client(&rig).await;
        let r = c.request(login_ok("127.0.0.1")).await;
        assert!(matches!(r, Some(IpcResponse::LoggedIn(_))), "{r:?}");
        within(
            Duration::from_secs(5),
            rig.health
                .wait_link(|v| matches!(v.state, LinkState::Ready { session: 2 })),
        )
        .await;
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

/// Review focus 1: neither the password nor the token shows in anything the agent prints or
/// sends to the app: every IPC message of a sign-in (success and failure), the status, the
/// health snapshot and the link view. fogar-core has no logger, so `Debug` is the whole surface.
#[tokio::test(start_paused = true)]
async fn login_never_leaks_the_password_or_token() {
    let mut seen = Vec::<String>::new();
    for login_status in [401, 201] {
        let b = signed_out();
        if login_status == 401 {
            b.routes.set(
                "POST",
                "/auth/login",
                401,
                r#"{"detail":"invalid_credentials"}"#,
            );
        }
        let mut rig = b.start();
        let mut sub = client(&rig).await;
        let mut c = client(&rig).await;
        for req in [
            IpcRequest::Subscribe,
            login_ok("127.0.0.1"),
            login_ok("192.168.1.50"),
            IpcRequest::Status,
        ] {
            seen.push(format!("{req:?}"));
            seen.push(format!("{:?}", c.request(req).await));
        }
        seen.push(format!("{:?}", sub.request(IpcRequest::Subscribe).await));
        if login_status == 201 {
            ready_promptly(&mut rig.health).await;
        }
        seen.push(format!("{:?}", c.request(IpcRequest::Status).await));
        seen.push(format!("{:?}", rig.health.snapshot()));
        seen.push(format!("{:?}", rig.health.wait_link(|_| true).await));
        seen.push(format!("{:?}", c.request(IpcRequest::Logout).await));
        while let Ok(Some(m)) = tokio::time::timeout(Duration::from_millis(100), sub.next()).await {
            seen.push(format!("{m:?}"));
        }
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
    let all = seen.join("\n");
    assert!(
        all.contains("LoggedIn") && all.contains("InvalidCredentials"),
        "{all}"
    );
    for secret in [PASSWORD, "hunter2", TOKEN] {
        assert!(!all.contains(secret), "{secret} leaked:\n{all}");
    }
}

/// IPC-4: a peer verified by uid only may read but not sign in or out.
#[tokio::test(start_paused = true)]
async fn uid_only_peers_cannot_login_or_logout() {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    b.signed_peer = false;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let before = rest(&rig.routes).len();
    let mut c = client(&rig).await;
    for req in [IpcRequest::Logout, login_ok("127.0.0.1")] {
        let r = c.request(req.clone()).await;
        assert!(
            matches!(r, Some(IpcResponse::Refused { .. })),
            "{req:?}: {r:?}"
        );
    }
    assert_eq!(rest(&rig.routes).len(), before);
    assert!(rig.secrets.contains(SecretKey::GatewayAccount));
    let s = c.request(IpcRequest::Status).await;
    assert!(
        matches!(&s, Some(IpcResponse::Status(r)) if r.phase == LinkPhase::Ready && r.gateway.is_some()),
        "{s:?}"
    );
    // The same request to a signed-out agent is refused too (no gateway contacted).
    let mut b = signed_out();
    b.signed_peer = false;
    let rig2 = b.start();
    let mut c2 = client(&rig2).await;
    let r = c2.request(login_ok("127.0.0.1")).await;
    assert!(matches!(r, Some(IpcResponse::Refused { .. })), "{r:?}");
    assert!(rest(&rig2.routes).is_empty());
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    assert!(rig2.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn discover_finds_gateways_on_tailnet_peers() {
    // A gateway on this machine and one on a tailnet peer; another peer runs no gateway.
    let mut b = signed_out();
    b.http_addrs = vec!["127.0.0.1:8004", "100.64.0.10:8004"];
    b.tailnet = FakeTailnet::with_peers(&["100.64.0.11", "100.64.0.10"]);
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = c.request(IpcRequest::Discover).await;
    let Some(IpcResponse::Discovered(found)) = r else {
        panic!("{r:?}")
    };
    let addrs: Vec<&str> = found.iter().map(|g| g.address.as_str()).collect();
    assert_eq!(addrs, ["http://127.0.0.1:8004", "http://100.64.0.10:8004"]);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

/// §0 step 3 (5.2.1): a named peer is probed at `https://<name>` on 8444, 8445, 9443, 10443,
/// 18443, 443, 8443 and 8004 and at `http://<ip>`, in parallel from one queue; the first of
/// that list that answers wins. A peer without a usable name, by IP over `http`. Clear text goes
/// only to the IP Tailscale reported, never to a name (a LAN resolver could answer it).
#[tokio::test(start_paused = true)]
async fn discover_probes_tailnet_names_over_https_then_http() {
    let mut b = signed_out();
    b.http_addrs = vec![
        // HTTPS-only on 8004 (5.1 `access setup`, plain HTTP answers 400): found by name.
        "https://green-house.tail1234.ts.net:8004",
        // Both answer: listed once, as https.
        "https://both.tail1234.ts.net:8004",
        "100.64.0.11:8004",
        // Plain http by name only: never probed, so not found.
        "http://old.tail1234.ts.net:8004",
        // No usable name: by IP.
        "100.64.0.13:8004",
        // "Use Tailscale DNS" off: the name does not resolve, the IP serves plain http.
        "100.64.0.14:8004",
        // 5.2.1 `access setup`: the first free of 8444…
        "https://new.tail1234.ts.net:8445",
        // An old serve left on 443 (5.2.0) and the new one on 8444: the spec's order wins.
        "https://moved.tail1234.ts.net:443",
        "https://moved.tail1234.ts.net:8444",
        // 5.2.0 on 443 only.
        "https://v520.tail1234.ts.net:443",
    ];
    b.tailnet = FakeTailnet::with_named_peers(&[
        ("100.64.0.10", Some("green-house.tail1234.ts.net.")),
        ("100.64.0.11", Some("both.tail1234.ts.net.")),
        ("100.64.0.12", Some("old.tail1234.ts.net.")),
        ("100.64.0.13", Some("printer.lan.")),
        ("100.64.0.14", Some("ghost.tail1234.ts.net.")),
        ("100.64.0.15", Some("new.tail1234.ts.net.")),
        ("100.64.0.16", Some("moved.tail1234.ts.net.")),
        ("100.64.0.17", Some("v520.tail1234.ts.net.")),
    ]);
    let budget = b.cfg.tailnet_timeout + b.cfg.probe_timeout;
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = within(
        budget + Duration::from_secs(1),
        c.request(IpcRequest::Discover),
    )
    .await;
    let Some(IpcResponse::Discovered(found)) = r else {
        panic!("{r:?}")
    };
    let addrs: Vec<&str> = found.iter().map(|g| g.address.as_str()).collect();
    assert_eq!(
        addrs,
        [
            "https://green-house.tail1234.ts.net:8004",
            "https://both.tail1234.ts.net:8004",
            "http://100.64.0.13:8004",
            "http://100.64.0.14:8004",
            "https://new.tail1234.ts.net:8445",
            "https://moved.tail1234.ts.net:8444",
            "https://v520.tail1234.ts.net:443",
        ]
    );
    // What the UI shows (no name in the well-known): the host as probed.
    assert_eq!(found[0].name, "green-house.tail1234.ts.net");
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

/// Review L: the saved gateway is listed once, not again as the tailnet peer it is (by its IP
/// or by its name), unless the saved address itself no longer answers.
#[tokio::test(start_paused = true)]
async fn discover_lists_the_saved_gateway_once() {
    const IP: &str = "http://100.64.0.10:8004";
    const NAME: &str = "https://gh.tail1234.ts.net:8004";
    for (saved, serving, expected) in [
        (IP, vec![IP, NAME], IP),
        (NAME, vec![IP, NAME], NAME),
        // The saved http address no longer answers (the gateway moved to https).
        (IP, vec![NAME], NAME),
    ] {
        let mock = MockConfig::default();
        let mut b = RigBuilder::fake(mock.clone());
        b.with_ipc = true;
        let store = MemorySecretStore::default();
        let rec = AccountRecord::new(
            GatewayAddr::parse(saved).unwrap(),
            "client-1".into(),
            mock.client_key.clone().into(),
        );
        store.put(SecretKey::GatewayAccount, rec.encode()).unwrap();
        b.secrets = Arc::new(store);
        b.http_addrs = serving;
        b.tailnet = FakeTailnet::with_named_peers(&[("100.64.0.10", Some("gh.tail1234.ts.net."))]);
        let rig = b.start();
        let mut c = client(&rig).await;
        let r = c.request(IpcRequest::Discover).await;
        let Some(IpcResponse::Discovered(found)) = r else {
            panic!("{r:?}")
        };
        let addrs: Vec<&str> = found.iter().map(|g| g.address.as_str()).collect();
        assert_eq!(addrs, [expected], "saved {saved}");
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

#[tokio::test(start_paused = true)]
async fn discover_asks_the_tailnet_only_for_the_signed_app() {
    // A uid-only peer (another local app) cannot make the agent run the tailnet client.
    let mut b = signed_out();
    b.signed_peer = false;
    b.http_addrs = vec!["127.0.0.1:8004", "100.64.0.10:8004"];
    b.tailnet = FakeTailnet::with_peers(&["100.64.0.10"]);
    let calls = b.tailnet.calls.clone();
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = c.request(IpcRequest::Discover).await;
    let Some(IpcResponse::Discovered(found)) = r else {
        panic!("{r:?}")
    };
    assert_eq!(found.len(), 1, "this machine only: {found:?}");
    assert_eq!(calls.load(std::sync::atomic::Ordering::Relaxed), 0);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn shutdown_during_discover_is_quick_and_clean() {
    let mut b = signed_out();
    b.tailnet = FakeTailnet::hanging();
    b.routes.set_delayed(
        "GET",
        "/.well-known/fogar-gateway",
        200,
        r#"{"service":"fogar-gateway","version":"2.0.0","name":"green-house"}"#,
        Duration::from_secs(3600),
    );
    let rig = b.start();
    let mut c = client(&rig).await;
    let pending = tokio::spawn(async move { c.request(IpcRequest::Discover).await });
    tokio::time::sleep(Duration::from_millis(100)).await; // local probe + tailnet query in flight
    let t0 = tokio::time::Instant::now();
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    assert!(t0.elapsed() < Duration::from_secs(1), "{:?}", t0.elapsed());
    let _ = pending.await;
}

#[tokio::test(start_paused = true)]
async fn discover_survives_a_tailnet_that_never_answers() {
    for tailnet in [FakeTailnet::hanging(), FakeTailnet::not_running()] {
        let mut b = signed_out();
        b.tailnet = tailnet;
        let budget = b.cfg.tailnet_timeout + b.cfg.probe_timeout;
        let rig = b.start();
        let mut c = client(&rig).await;
        let r = within(
            budget + Duration::from_millis(100),
            c.request(IpcRequest::Discover),
        )
        .await;
        let Some(IpcResponse::Discovered(found)) = r else {
            panic!("{r:?}")
        };
        assert_eq!(found.len(), 1, "this machine is still found");
        assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
    }
}

/// A full tailnet (32 named peers, 9 addresses each, over `MAX_PROBES_AT_ONCE`) whose first
/// 20 peers drop every packet: the call keeps its time bound, and the silent peers do not
/// starve the others: the last peer is still found by IP and another one on 8444.
#[tokio::test(start_paused = true)]
async fn discover_keeps_its_bound_on_a_full_silent_tailnet() {
    let mut b = signed_out();
    let peers: Vec<(String, String)> = (0..32)
        .map(|i| (format!("100.64.1.{i}"), format!("peer{i}.tail1234.ts.net")))
        .collect();
    b.silent_hosts = peers
        .iter()
        .take(20)
        .flat_map(|(ip, name)| [ip.clone(), name.clone()])
        .collect();
    let dotted: Vec<String> = peers.iter().map(|(_, n)| format!("{n}.")).collect();
    let named: Vec<(&str, Option<&str>)> = peers
        .iter()
        .zip(&dotted)
        .map(|((ip, _), n)| (ip.as_str(), Some(n.as_str())))
        .collect();
    b.tailnet = FakeTailnet::with_named_peers(&named);
    // An old gateway by IP on the last peer, a 5.2.1 one on peer 25.
    b.http_addrs = vec!["100.64.1.31:8004", "https://peer25.tail1234.ts.net:8444"];
    let budget = b.cfg.tailnet_timeout + b.cfg.probe_timeout;
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = within(
        budget + Duration::from_millis(100),
        c.request(IpcRequest::Discover),
    )
    .await;
    let Some(IpcResponse::Discovered(found)) = r else {
        panic!("{r:?}")
    };
    let addrs: Vec<&str> = found.iter().map(|g| g.address.as_str()).collect();
    assert_eq!(
        addrs,
        [
            "https://peer25.tail1234.ts.net:8444",
            "http://100.64.1.31:8004"
        ]
    );
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

/// Review 2 (N1): with 10 silent peers holding workers, the ports gateways really serve start
/// before the fallbacks, so a 5.1 gateway serving HTTPS on 8004 (only by name: plain HTTP
/// answers 400) is still found, as before this change.
#[tokio::test(start_paused = true)]
async fn discover_finds_an_old_https_gateway_behind_silent_peers() {
    let mut b = signed_out();
    let peers: Vec<(String, String)> = (0..11)
        .map(|i| (format!("100.64.2.{i}"), format!("p{i}.tail1234.ts.net")))
        .collect();
    b.silent_hosts = peers
        .iter()
        .take(10)
        .flat_map(|(ip, name)| [ip.clone(), name.clone()])
        .collect();
    let dotted: Vec<String> = peers.iter().map(|(_, n)| format!("{n}.")).collect();
    let named: Vec<(&str, Option<&str>)> = peers
        .iter()
        .zip(&dotted)
        .map(|((ip, _), n)| (ip.as_str(), Some(n.as_str())))
        .collect();
    b.tailnet = FakeTailnet::with_named_peers(&named);
    b.http_addrs = vec!["https://p10.tail1234.ts.net:8004"];
    let budget = b.cfg.tailnet_timeout + b.cfg.probe_timeout;
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = within(
        budget + Duration::from_millis(100),
        c.request(IpcRequest::Discover),
    )
    .await;
    let Some(IpcResponse::Discovered(found)) = r else {
        panic!("{r:?}")
    };
    let addrs: Vec<&str> = found.iter().map(|g| g.address.as_str()).collect();
    assert_eq!(addrs, ["https://p10.tail1234.ts.net:8004"]);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn discover_tries_the_saved_address_then_this_machine() {
    // Signed out: this machine answers. No tailnet adapter: never asked (no I/O).
    let b = signed_out();
    let tailnet_calls = b.tailnet.calls.clone();
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = c.request(IpcRequest::Discover).await;
    let Some(IpcResponse::Discovered(found)) = r else {
        panic!("{r:?}")
    };
    assert_eq!(found.len(), 1);
    // 5.0: the well-known has no name, so the label is the probed host.
    assert_eq!(
        (found[0].address.as_str(), found[0].name.as_str()),
        ("http://127.0.0.1:8004", "127.0.0.1")
    );
    assert_eq!(tailnet_calls.load(std::sync::atomic::Ordering::Relaxed), 0);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);

    // Signed in at the same address: probed once, not twice.
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    // The link reads the well-known on each connect; discovery adds exactly one more.
    let probes = |rig: &Rig| {
        rig.routes
            .seen()
            .iter()
            .filter(|r| r.path.starts_with("/.well-known"))
            .count()
    };
    let before = probes(&rig);
    let mut c = client(&rig).await;
    assert!(
        matches!(c.request(IpcRequest::Discover).await, Some(IpcResponse::Discovered(f)) if f.len() == 1)
    );
    assert_eq!(probes(&rig), before + 1);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);

    // Nothing Fogar anywhere: empty, both well-known paths asked, within the probe deadline.
    let mut b = signed_out();
    b.routes = HttpRoutes::new();
    let probe = b.cfg.probe_timeout;
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = within(
        probe + Duration::from_millis(100),
        c.request(IpcRequest::Discover),
    )
    .await;
    assert_eq!(r, Some(IpcResponse::Discovered(Vec::new())));
    assert_eq!(rest(&rig.routes).len(), 2);
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn legacy_well_known_path_is_accepted() {
    let mut b = signed_out();
    b.routes = HttpRoutes::new();
    b.routes.set(
        "GET",
        "/.well-known/jota-gateway",
        200,
        r#"{"service":"jota-gateway","version":"1.20.0","name":"old-house"}"#,
    );
    b.routes.set("POST", "/auth/login", 201, LOGIN_OK);
    let rig = b.start();
    let mut c = client(&rig).await;
    let r = c.request(login_ok("127.0.0.1")).await;
    assert!(matches!(r, Some(IpcResponse::LoggedIn(_))), "{r:?}");
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn subscription_pushes_changes_and_is_exempt_from_the_idle_close() {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    let idle = b.cfg.ipc_idle_timeout;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let mut c = client(&rig).await;
    assert_eq!(
        c.request(IpcRequest::Subscribe).await,
        Some(IpcResponse::Subscribed)
    );
    let first = event(&mut c).await;
    assert_eq!(first.phase, LinkPhase::Ready);
    // Silent for 10 idle periods: still subscribed (no request needed).
    tokio::time::sleep(idle * 10).await;
    rig.hub.go_silent(); // a dead stream: a real reconnect
    event_until(&mut c, |r| r.phase == LinkPhase::Reconnecting).await;
    // S4 PR 5b: the transcriber shows in the status too (unknown offline, up again online).
    event_until(&mut c, |r| {
        r.phase == LinkPhase::Ready && r.sessions == 2 && r.transcriber == ServiceState::Up
    })
    .await;
    // Requests still work on a subscribed connection.
    assert!(matches!(
        c.request(IpcRequest::Status).await,
        Some(IpcResponse::Status(_))
    ));
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

/// A subscriber that stops reading cannot hold its slot: the push that misses `write_timeout`
/// closes the connection, and the slot serves a new client.
#[tokio::test(start_paused = true)]
async fn slow_subscriber_is_closed() {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    let write_timeout = b.cfg.write_timeout;
    let mut rig = b.start();
    wait_ready(&mut rig.health).await;
    let ipc = rig.ipc.clone().unwrap();
    let mut slow = ipc.client().await;
    assert_eq!(
        slow.request(IpcRequest::Subscribe).await,
        Some(IpcResponse::Subscribed)
    );
    // Plenty of state changes while `slow` reads nothing (its buffer holds 8 messages).
    for session in 1..=6u64 {
        rig.hub.go_silent(); // a dead stream: a real reconnect
        wait_state(
            &mut rig.health,
            |v| matches!(v.state, LinkState::Ready { session: s } if s == session + 1),
        )
        .await;
    }
    tokio::time::sleep(write_timeout * 2).await;
    let mut got = 0;
    loop {
        match within(Duration::from_secs(60), slow.next()).await {
            Some(IpcResponse::Event(_)) => got += 1,
            None => break,
            other => panic!("{other:?}"),
        }
    }
    assert!(got <= 9, "bounded: {got}");
    // Every slot is usable again.
    let mut clients = Vec::new();
    for _ in 0..fogar_core::queues::IPC_MAX_CONNS {
        let mut c = ipc.client().await;
        assert!(matches!(
            c.request(IpcRequest::Status).await,
            Some(IpcResponse::Status(_))
        ));
        clients.push(c);
    }
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn another_ipc_version_is_told_ours_then_refused() {
    let mut b = RigBuilder::fake(MockConfig::default());
    b.with_ipc = true;
    let rig = b.start();
    let mut c = client(&rig).await;
    assert_eq!(
        c.request(IpcRequest::Hello { version: 1 }).await,
        Some(IpcResponse::Hello {
            version: IPC_VERSION
        })
    );
    for req in [
        IpcRequest::Status,
        IpcRequest::Subscribe,
        IpcRequest::Logout,
    ] {
        let r = c.request(req.clone()).await;
        assert!(
            matches!(r, Some(IpcResponse::Refused { .. })),
            "{req:?}: {r:?}"
        );
    }
    assert!(rig.secrets.contains(SecretKey::GatewayAccount));
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}

#[tokio::test(start_paused = true)]
async fn candidate_without_name_shows_the_host() {
    // 5.0: no `name` in the well-known -> the host as probed (here a tailnet peer's IP).
    let mut b = signed_out();
    b.http_addrs = vec!["100.64.0.10:8004"];
    b.tailnet = FakeTailnet::with_peers(&["100.64.0.10"]);
    let rig = b.start();
    let mut c = client(&rig).await;
    let Some(IpcResponse::Discovered(found)) = c.request(IpcRequest::Discover).await else {
        panic!()
    };
    assert_eq!(found.len(), 1, "{found:?}");
    assert_eq!(found[0].name, "100.64.0.10");
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);

    // A well-known that carries `name` (lenient reader): it wins.
    let b = signed_out();
    b.routes.set(
        "GET",
        "/.well-known/fogar-gateway",
        200,
        r#"{"service":"fogar-gateway","version":"5.0.0","name":"green-house"}"#,
    );
    let rig = b.start();
    let mut c = client(&rig).await;
    let Some(IpcResponse::Discovered(found)) = c.request(IpcRequest::Discover).await else {
        panic!()
    };
    assert_eq!(found[0].name, "green-house");
    assert!(rig.agent.shutdown(Duration::from_secs(4)).await.clean);
}
