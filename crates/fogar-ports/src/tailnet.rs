//! TailnetPeers port: the machines of the user's private overlay network (Tailscale tailnet),
//! where discovery looks for gateways after the saved address and this machine (spec §0 step 3).
//!
//! - ASYNC: the macOS adapter asks the Tailscale app (a child process, ~100 ms). Desugared
//!   `fn -> impl Future + Send`, generic like `GatewayHttp`.
//! - ON DEMAND ONLY: called when the user asks to discover (the app repeats it every
//!   few seconds while its sign-in screen is visible and finds nothing), signs in or out or sends a secret, and
//!   when the link connects anew (for the gateway's planned rotations, every ten minutes at most).
//! - NOT a select branch: the core wraps the call in its own deadline and drops it on expiry.
//!   Dropping an in-flight call must not leave anything behind (the adapter kills its child).
//! - Answers are data, not trust: every address is checked with [`is_tailnet_ip`] by the
//!   adapter, every name goes through [`TailnetPeer::new`] (a `.ts.net` hostname or nothing), and
//!   the core still probes each one through `GatewayHttp` with its cleartext policy.
//! - ONLY THE USER'S OWN MACHINES: the adapter leaves out nodes shared into the tailnet and those
//!   of other people in it. Signing in by a machine's short name sends the password to the peer
//!   that has it, so a stranger's machine must never be listed.
//!
//! How Windows/Linux would do this: the same `tailscale status --json` (CLI on PATH or the
//! LocalAPI socket of `tailscaled`); until then they use the core's `NoTailnet` (Unsupported).

use crate::Support;
use std::{future::Future, net::IpAddr};

/// Most peers an adapter returns. The core probes each one.
pub const MAX_TAILNET_PEERS: usize = 32;
/// Longest DNS name (RFC 1035 presentation form, without the trailing dot).
pub const MAX_DNS_NAME_BYTES: usize = 253;

/// One online peer: its tailnet address and, when Tailscale gives a usable one, its MagicDNS
/// name (`DNSName` without the trailing dot, client-protocol 5.1 §0 step 3). A gateway serving
/// HTTPS on the tailnet answers only by that name (its certificate is for `*.ts.net`), so
/// discovery probes the name; a peer without one stays reachable by IP.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TailnetPeer {
    ip: IpAddr,
    dns_name: Option<String>,
}

impl TailnetPeer {
    /// `raw_dns_name` as Tailscale reports it (trailing dot and all); anything that is not a
    /// `.ts.net` hostname becomes `None` ([`tailnet_dns_name`]). Adapters build peers only here.
    pub fn new(ip: IpAddr, raw_dns_name: Option<&str>) -> Self {
        Self {
            ip,
            dns_name: raw_dns_name.and_then(tailnet_dns_name),
        }
    }
    pub fn ip(&self) -> IpAddr {
        self.ip
    }
    /// Lower-case `<host>.<tailnet>.ts.net`, no trailing dot.
    pub fn dns_name(&self) -> Option<&str> {
        self.dns_name.as_deref()
    }
}

/// A Tailscale `DNSName` as a hostname the core may put in a URL: one trailing dot stripped,
/// lower-cased, letters/digits/hyphens in non-empty labels of at most 63 bytes, at least one
/// label before `.ts.net`, at most [`MAX_DNS_NAME_BYTES`]. Anything else is `None`.
pub fn tailnet_dns_name(raw: &str) -> Option<String> {
    let name = raw.strip_suffix('.').unwrap_or(raw).to_ascii_lowercase();
    let host = name.strip_suffix(".ts.net")?;
    let ok = name.len() <= MAX_DNS_NAME_BYTES
        && host.split('.').all(|l| {
            !l.is_empty()
                && l.len() <= 63
                && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        });
    ok.then_some(name)
}

#[derive(Debug, Clone, thiserror::Error, PartialEq, Eq)]
#[non_exhaustive]
pub enum TailnetError {
    /// No overlay client on this machine (or this adapter is `Unsupported`).
    #[error("tailnet client unavailable")]
    Unavailable,
    /// Installed, but not connected (logged out, stopped, starting).
    #[error("tailnet not running")]
    NotRunning,
    /// The client answered something we could not read.
    #[error("tailnet answer malformed")]
    Malformed,
}

pub trait TailnetPeers: Send + Sync + 'static {
    /// Fixed for the adapter's lifetime. `Unsupported` ⇒ `peers` returns `Unavailable`
    /// without any I/O.
    fn capabilities(&self) -> Support;
    /// One entry per ONLINE peer of the same user, never this machine: an IPv4 tailnet address when the peer
    /// has one, else its IPv6 one, plus its name (built with [`TailnetPeer::new`]). No duplicate
    /// addresses, every one passes [`is_tailnet_ip`], at most [`MAX_TAILNET_PEERS`].
    fn peers(&self) -> impl Future<Output = Result<Vec<TailnetPeer>, TailnetError>> + Send;
}

/// Tailscale's address ranges: CGNAT 100.64.0.0/10 and the ULA prefix fd7a:115c:a1e0::/48.
pub fn is_tailnet_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, ..] = v4.octets();
            a == 100 && (b & 0xc0) == 64
        }
        IpAddr::V6(v6) => v6.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;

    #[test]
    fn tailnet_ranges() {
        let t = |s: &str| is_tailnet_ip(s.parse().unwrap());
        for ok in [
            "100.64.0.1",
            "100.64.0.10",
            "100.127.255.255",
            "fd7a:115c:a1e0::10",
        ] {
            assert!(t(ok), "{ok}");
        }
        for no in [
            "100.63.255.255",
            "100.128.0.0",
            "192.168.1.50",
            "127.0.0.1",
            "fd7a:115c:a1e1::1",
            "::1",
        ] {
            assert!(!t(no), "{no}");
        }
    }

    #[test]
    fn dns_names_are_ts_net_hostnames_or_nothing() {
        let n = |s: &str| tailnet_dns_name(s);
        assert_eq!(
            n("green-house.tail1234.ts.net.").as_deref(),
            Some("green-house.tail1234.ts.net")
        );
        assert_eq!(
            n("Mac-Mini.Tail1.TS.NET").as_deref(),
            Some("mac-mini.tail1.ts.net")
        );
        let labels = |k: usize| vec!["a".repeat(63); k].join(".");
        let long = format!("{}.ts.net", labels(4));
        assert!(long.len() > MAX_DNS_NAME_BYTES);
        let label64 = format!("{}.ts.net", "a".repeat(64));
        for no in [
            "",
            ".",
            "ts.net",
            ".ts.net",
            "a..ts.net",
            "green-house.local",
            "evil.ts.net.example.com",
            "a b.ts.net",
            "a/b.ts.net",
            "a_b.ts.net",
            "a@b.ts.net",
            "a:1.ts.net",
            "ñ.ts.net",
            "a.ts.net..",
            &long,
            &label64,
        ] {
            assert_eq!(n(no), None, "{no:?}");
        }
        let ok = n(&format!("{}.ts.net", labels(3))).unwrap();
        assert!(ok.len() <= MAX_DNS_NAME_BYTES);
        // What the core builds from it parses as a gateway address on the tailnet port.
        let a = crate::gateway::GatewayAddr::parse(&format!("https://{ok}:8004")).unwrap();
        assert_eq!((a.host(), a.port()), (ok.as_str(), 8004));
        let p = TailnetPeer::new("100.64.0.10".parse().unwrap(), Some("x.y.ts.net."));
        assert_eq!(p.dns_name(), Some("x.y.ts.net"));
        assert_eq!(TailnetPeer::new(p.ip(), Some("x.local")).dns_name(), None);
    }
}
