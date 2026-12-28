//! Shared dialer for the gateway adapters (HTTP + WS): resolve ONCE, apply the clear-text
//! policy (the stricter secret one when the call carries a password or token) to EVERY
//! resolved address, then connect to exactly those IPs (no second lookup, so
//! no TOCTOU between the policy check and the connect). A secret in clear text to a tailnet address
//! also needs a socket that leaves through the tailnet. `Scheme::Tls` wraps the socket in
//! rustls; the certificate is verified for the host the person typed (NET-1), so the
//! clear-text policy does not apply to it.

use fogar_ports::{
    gateway::{GatewayAddr, Scheme, cleartext_allowed, secret_cleartext_allowed, unmap_ipv4},
    tailnet::is_tailnet_ip,
};
use rustls::{ClientConfig, pki_types::ServerName};
use std::{
    future::Future,
    io,
    net::{IpAddr, SocketAddr},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpStream,
};

/// At most this many resolved addresses are checked and tried.
const MAX_ADDRS: usize = 8;

/// Name resolution, injectable so tests can make a LAN-looking name resolve to a public IP.
pub trait Resolver: Send + Sync + 'static {
    fn resolve(
        &self,
        host: &str,
        port: u16,
    ) -> impl Future<Output = io::Result<Vec<SocketAddr>>> + Send;
}

/// The OS resolver (`getaddrinfo` on tokio's blocking pool).
///
/// shortcut: a timed-out lookup keeps its blocking thread until `getaddrinfo` returns, so a
/// stalled DNS plus repeated probes can pile up blocking threads (bounded by the runtime's
/// `max_blocking_threads`); upgrade to a single-flight lookup if S1 measurements show it.
#[derive(Debug, Clone, Copy, Default)]
pub struct SystemResolver;

impl Resolver for SystemResolver {
    async fn resolve(&self, host: &str, port: u16) -> io::Result<Vec<SocketAddr>> {
        Ok(tokio::net::lookup_host((host, port)).await?.collect())
    }
}

/// TLS client configuration: ring provider, safe default versions (1.2 + 1.3), certificates
/// verified by the OS trust store (rustls-platform-verifier). `None` when the platform
/// verifier cannot be built: `https`/`wss` are then refused, never downgraded.
pub(crate) fn platform_tls() -> Option<Arc<ClientConfig>> {
    use rustls_platform_verifier::BuilderVerifierExt;
    // shortcut: rustls 0.23.48 deprecates the ring provider (no post-quantum key exchange) and
    // its `Ring` type is private, so there is no non-deprecated way to keep ring. Staying on it
    // is the S1 decision (no aws-lc: C toolchain, OpenSSL license, 5-target builds); upgrade by
    // switching the `ring` features to `aws_lc_rs` once the owner approves that stack.
    #[allow(deprecated)]
    let provider = rustls::crypto::ring::default_provider();
    ClientConfig::builder_with_provider(Arc::new(provider))
        .with_safe_default_protocol_versions()
        .ok()?
        .with_platform_verifier()
        .ok()
        .map(|b| Arc::new(b.with_no_client_auth()))
}

/// Byte stream to the gateway: plain TCP or TLS over TCP.
pub(crate) trait Io: AsyncRead + AsyncWrite + Send + Unpin {}
impl<T: AsyncRead + AsyncWrite + Send + Unpin> Io for T {}
pub(crate) type Conn = Box<dyn Io>;

#[derive(Debug)]
pub(crate) enum DialError {
    /// Transport policy: TLS unavailable, or clear text to a non-private address.
    Refused,
    /// Name did not resolve or no address accepted the connection.
    Unreachable(io::Error),
    /// Connected, but the TLS handshake failed (bad certificate, wrong name, protocol error).
    Tls(io::Error),
}

/// Resolves `addr` once and connects to the first resolved address that answers within
/// `per_attempt` (at most `SKIP_ADDR_AFTER` while others are left); for `Scheme::Tls` then runs the handshake (also within `per_attempt`).
/// `secret` = the call carries the password or the token: clear text then needs EVERY resolved
/// address to be loopback or tailnet ([`secret_cleartext_allowed`], option B), never the LAN.
pub(crate) async fn dial<R: Resolver>(
    resolver: &R,
    tls: Option<&Arc<ClientConfig>>,
    addr: &GatewayAddr,
    per_attempt: Duration,
    secret: bool,
) -> Result<Conn, DialError> {
    let tls = match addr.scheme() {
        Scheme::Tls => {
            let cfg = tls.ok_or(DialError::Refused)?;
            let name =
                ServerName::try_from(addr.host().to_owned()).map_err(|_| DialError::Refused)?;
            Some((cfg, name))
        }
        Scheme::Plain => None,
    };
    let ips = match addr.host().parse::<IpAddr>() {
        Ok(ip) => vec![SocketAddr::new(ip, addr.port())],
        Err(_) => {
            let mut v =
                tokio::time::timeout(per_attempt, resolver.resolve(addr.host(), addr.port()))
                    .await
                    .map_err(|_| DialError::Unreachable(io::ErrorKind::TimedOut.into()))?
                    .map_err(DialError::Unreachable)?;
            v.truncate(MAX_ADDRS);
            v
        }
    };
    // Refuse the whole call if ANY address fails the policy: a hostile resolver must not get a
    // secret in clear text by mixing one allowed address with another.
    let allowed = if secret {
        secret_cleartext_allowed
    } else {
        cleartext_allowed
    };
    if tls.is_none() && ips.iter().any(|a| !allowed(a.ip())) {
        return Err(DialError::Refused);
    }
    let tcp = connect_any(ips, per_attempt).await?;
    let Some((cfg, name)) = tls else {
        if secret {
            let (from, to) = tcp
                .local_addr()
                .and_then(|l| Ok((l.ip(), tcp.peer_addr()?.ip())))
                .map_err(DialError::Unreachable)?;
            if !leaves_encrypted(from, to) {
                return Err(DialError::Refused);
            }
        }
        return Ok(Box::new(tcp));
    };
    // FGA-8 (fogarhome/fogar-agent#8): on macOS the platform verifier runs
    // SecTrustEvaluateWithError synchronously inside the handshake poll and may fetch revocation
    // data online. The handshake therefore runs on a blocking-pool thread, so the runtime thread
    // (current_thread in fogar-agentd) keeps serving IPC and timers and the deadline below fires.
    // `Handle::block_on` there works while the runtime thread sits in `Runtime::block_on` and
    // drives I/O for it (true for every caller: fogar-agentd's `serve` and the test runtimes).
    // Verification itself is untouched: a stream comes back only after rustls finished
    // verifying, and one that finishes after the deadline is dropped on the blocking thread.
    // The blocking side uses no tokio timer (one polled after runtime shutdown panics, and
    // aborts the process under panic = "abort"); it ends when `dial` is dropped (`cancel`) or
    // on an I/O error once the runtime is gone.
    // shortcut: a SecTrust call that never returns keeps its thread (and permit) until it does;
    // at most `MAX_HANDSHAKES` at once, further dials fail as timeouts, and fogar-agentd's
    // `shutdown_timeout` leaves them behind on exit; move to one dedicated verifier thread if
    // M2 measurements (OCSP blackholed, captive portal) show it.
    let permit = HANDSHAKES
        .try_acquire()
        .map_err(|_| DialError::Tls(io::ErrorKind::TimedOut.into()))?;
    let rt =
        tokio::runtime::Handle::try_current().map_err(|e| DialError::Tls(io::Error::other(e)))?;
    let connector = tokio_rustls::TlsConnector::from(cfg.clone());
    let (_cancel, mut cancelled) = tokio::sync::oneshot::channel::<()>();
    let mut tasks = tokio::task::JoinSet::new();
    tasks.spawn_blocking(move || {
        let _permit = permit;
        rt.block_on(async {
            tokio::select! {
                biased;
                _ = &mut cancelled => Err(io::ErrorKind::TimedOut.into()),
                r = connector.connect(name, tcp) => r,
            }
        })
    });
    match tokio::time::timeout(per_attempt, tasks.join_next()).await {
        Ok(Some(Ok(Ok(s)))) => Ok(Box::new(s)),
        Ok(Some(Ok(Err(e)))) => Err(DialError::Tls(e)),
        Ok(Some(Err(e))) => Err(DialError::Tls(io::Error::other(e))),
        Err(_) | Ok(None) => Err(DialError::Tls(io::ErrorKind::TimedOut.into())),
    }
}

/// With Tailscale off, its addresses go out in clear text through whatever network this machine is
/// on: then the socket's own address is not a tailnet one. Not proof by itself (a network can hand
/// out 100.64/10 addresses): the core also asks Tailscale when it connects.
fn leaves_encrypted(from: IpAddr, to: IpAddr) -> bool {
    !is_tailnet_ip(unmap_ipv4(to)) || is_tailnet_ip(unmap_ipv4(from))
}

/// TLS handshakes in flight at once (each holds a blocking thread while it verifies).
const MAX_HANDSHAKES: usize = 16;
static HANDSHAKES: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(MAX_HANDSHAKES);

/// Longest wait for an address with another one after it: below the core's 1-2 s probe deadline,
/// so a dead first address still leaves time for the next.
const SKIP_ADDR_AFTER: Duration = Duration::from_secs(1);

async fn connect_any(ips: Vec<SocketAddr>, per_attempt: Duration) -> Result<TcpStream, DialError> {
    let mut last = io::Error::new(io::ErrorKind::NotFound, "name resolved to no address");
    let n = ips.len();
    for (i, ip) in ips.into_iter().enumerate() {
        let wait = if i + 1 < n {
            per_attempt.min(SKIP_ADDR_AFTER)
        } else {
            per_attempt
        };
        match tokio::time::timeout(wait, TcpStream::connect(ip)).await {
            Ok(Ok(s)) => {
                // Small request/response exchanges: do not wait for Nagle.
                let _ = s.set_nodelay(true);
                return Ok(s);
            }
            Ok(Err(e)) => last = e,
            Err(_) => last = io::ErrorKind::TimedOut.into(),
        }
    }
    Err(DialError::Unreachable(last))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;

    #[test]
    fn a_tailnet_address_is_reached_only_from_a_tailnet_one() {
        let ok =
            |from: &str, to: &str| leaves_encrypted(from.parse().unwrap(), to.parse().unwrap());
        assert!(ok("100.64.0.2", "100.64.0.20"));
        assert!(ok("fd7a:115c:a1e0::2", "fd7a:115c:a1e0::20"));
        assert!(ok("::ffff:100.64.0.2", "::ffff:100.64.0.20"));
        assert!(ok("127.0.0.1", "127.0.0.1"));
        // Tailscale is off: out through the Wi-Fi.
        assert!(!ok("192.168.1.7", "100.64.0.20"));
        assert!(!ok("192.168.1.7", "::ffff:100.64.0.20"));
        assert!(!ok("fd00::7", "fd7a:115c:a1e0::20"));
    }
}
