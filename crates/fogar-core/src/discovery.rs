//! Gateway discovery (client-protocol §0): the `/.well-known` probe and the candidates of the
//! saved address, this machine and the tailnet peers. HTTP is the `GatewayHttp` port; the
//! well-known body comes from fogar-proto. Every probe runs under `Config::probe_timeout`.

use crate::{
    account::{Account, load},
    time::deadline,
};
use fogar_ports::{
    clock::Clock,
    gateway::{DEFAULT_GATEWAY_PORT, GatewayAddr},
    gateway_http::{GatewayHttp, HttpCall, HttpError},
    ipc::GatewayCandidate,
    tailnet::{MAX_TAILNET_PEERS, TailnetPeers},
};
use fogar_proto::pairing::WellKnown;
use std::{net::SocketAddr, sync::Arc};
use tokio::{sync::Semaphore, task::JoinSet};

/// `service` values of a Fogar gateway (before and after the jota -> fogar rename).
const FOGAR_SERVICES: [&str; 2] = ["fogar-gateway", "jota-gateway"];
/// Same-machine gateway (spec §0 step 2).
const LOCAL_GATEWAY: &str = "127.0.0.1:8004";
/// HTTPS ports of a tailnet peer, in the spec's order (5.2.1 §0 step 3): `fogar-gw access
/// setup` takes the first free of 8444…18443 (5.2.1), 443 or 8443 before (5.2.0), 8004 in 5.1.
const TAILNET_HTTPS_PORTS: [u16; 8] = [8444, 8445, 9443, 10443, 18443, 443, 8443, 8004];
/// Well-known probes running at once in one discovery: 32 peers × 9 addresses would be 288
/// sockets, over the 256 open files a macOS agent gets by default. Waiting for a slot counts
/// against that address's `probe_timeout`, so the call keeps its time bound; on a very large
/// tailnet a peer's last ports may go unprobed.
const MAX_PROBES_AT_ONCE: usize = 64;
/// Longest gateway-supplied label we keep (names, versions, ids).
const MAX_LABEL_CHARS: usize = 128;

/// Gateway-supplied text shown in the UI and stored in the account: no control, bidi or
/// invisible format characters (UI spoofing), at most `MAX_LABEL_CHARS`.
pub(crate) fn label(s: String) -> String {
    if s.chars().count() <= MAX_LABEL_CHARS && !s.chars().any(spoofing) {
        return s;
    }
    s.chars()
        .filter(|&c| !spoofing(c))
        .take(MAX_LABEL_CHARS)
        .collect()
}

/// A control, bidi or invisible format character: never shown from gateway text (UI spoofing).
pub(crate) fn spoofing(c: char) -> bool {
    c.is_control()
        || matches!(c, '\u{061C}' | '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}'
            | '\u{2060}'..='\u{2069}' | '\u{FEFF}')
}

pub(crate) enum Probe {
    Fogar(WellKnown),
    /// Something answered, but not a Fogar gateway.
    NotFogar,
    Unreachable,
    /// The transport policy refuses this address (clear text to a public IP, no TLS).
    Refused,
}

impl<C: Clock, H: GatewayHttp, T: TailnetPeers> Account<C, H, T> {
    /// `/.well-known/fogar-gateway`, then the pre-rename path; the whole probe of one address
    /// is bounded by `probe_timeout`.
    pub(crate) async fn probe(&self, addr: &GatewayAddr) -> Probe {
        let calls = async {
            let mut answered = false;
            for call in &[HttpCall::WellKnown, HttpCall::WellKnownLegacy] {
                match self.http.request(addr, call, None, None).await {
                    Ok(r) if r.status == 200 => {
                        match serde_json::from_slice::<WellKnown>(&r.body) {
                            Ok(wk) if FOGAR_SERVICES.contains(&wk.service.as_str()) => {
                                return Probe::Fogar(wk);
                            }
                            _ => answered = true,
                        }
                    }
                    Ok(_) | Err(HttpError::TooLarge { .. } | HttpError::Transport(_)) => {
                        answered = true;
                    }
                    Err(HttpError::Refused) => return Probe::Refused,
                    // Nothing listens: the legacy path will not answer either.
                    Err(_) => break,
                }
            }
            if answered {
                Probe::NotFogar
            } else {
                Probe::Unreachable
            }
        };
        deadline(&*self.clock, self.cfg.probe_timeout, calls)
            .await
            .unwrap_or(Probe::Unreachable)
    }

    /// The addresses of one candidate, probed at once (each within `probe_timeout`, a slot of
    /// `slots` included): the first in list order that is a Fogar wins (for a tailnet peer, its
    /// name over `https` port by port, then its IP over `http`, client-protocol §0 step 3).
    async fn probe_any(
        &self,
        addrs: Vec<GatewayAddr>,
        slots: Arc<Semaphore>,
    ) -> Option<(GatewayAddr, WellKnown)> {
        let mut probes = JoinSet::new();
        for (i, addr) in addrs.into_iter().enumerate() {
            let (me, slots) = (self.clone(), slots.clone());
            probes.spawn(async move {
                let probe = deadline(&*me.clock, me.cfg.probe_timeout, async {
                    // Never closed: `acquire` cannot fail while `slots` lives.
                    let _slot = slots.acquire().await.ok()?;
                    Some(me.probe(&addr).await)
                });
                match probe.await.flatten() {
                    Some(Probe::Fogar(wk)) => Some((i, addr, wk)),
                    _ => None,
                }
            });
        }
        let mut best: Option<(usize, GatewayAddr, WellKnown)> = None;
        while let Some(r) = probes.join_next().await {
            if let Ok(Some(found)) = r
                && best.as_ref().is_none_or(|b| found.0 < b.0)
            {
                best = Some(found);
            }
        }
        best.map(|(_, addr, wk)| (addr, wk))
    }

    /// Saved address, this machine, then each tailnet peer (spec §0 steps 1–3; manual entry is
    /// the UI's). A peer with a `.ts.net` name is probed at `https://<name>:<port>` for each of
    /// `TAILNET_HTTPS_PORTS` and at `http://<ip>:8004`, all at once (a gateway serving HTTPS on
    /// the tailnet refuses plain HTTP, and its certificate is for the name; with Tailscale DNS
    /// off the name does not resolve, and an older gateway is still found by IP); a peer without
    /// one, by IP over `http`. The tailnet is asked only for a `SameSigner` app (`with_tailnet`): only it may
    /// sign in, and it keeps uid-only peers from making the agent run a child process. Every
    /// candidate is probed at once (at most `MAX_TAILNET_PEERS + 2` candidates, and
    /// `MAX_PROBES_AT_ONCE` addresses in flight, see `queues`); the first two start before the
    /// tailnet answers, so the whole call takes at most `tailnet_timeout + probe_timeout`. Every Fogar that answers is returned, in that
    /// order, with the address that answered.
    pub(crate) async fn discover(&self, with_tailnet: bool) -> Vec<GatewayCandidate> {
        let saved = load(&*self.secrets)
            .ok()
            .flatten()
            .map(|r| r.address().clone());
        let saved_host = saved.as_ref().map(|a| a.host().to_owned());
        let local = GatewayAddr::parse(LOCAL_GATEWAY).ok();
        let slots = Arc::new(Semaphore::new(MAX_PROBES_AT_ONCE));
        // Dropped with this future (agent shutdown): aborts every probe still running.
        let mut probes = JoinSet::new();
        let mut seen: Vec<GatewayAddr> =
            Vec::with_capacity((TAILNET_HTTPS_PORTS.len() + 1) * MAX_TAILNET_PEERS + 2);
        let mut next = 0;
        // `dup`: a tailnet peer that is the saved gateway (by IP or name), listed only when the
        // saved address itself did not answer (e.g. it is http and the gateway now wants https).
        let mut start = |addrs: Vec<GatewayAddr>, dup: bool, probes: &mut JoinSet<_>| {
            let addrs: Vec<_> = addrs.into_iter().filter(|a| !seen.contains(a)).collect();
            if addrs.is_empty() {
                return;
            }
            seen.extend(addrs.iter().cloned());
            let (i, me, slots) = (next, self.clone(), slots.clone());
            next += 1;
            probes.spawn(async move { (i, dup, me.probe_any(addrs, slots).await) });
        };
        for addr in saved.into_iter().chain(local) {
            start(vec![addr], false, &mut probes);
        }
        if with_tailnet && self.tailnet.capabilities().is_available() {
            let peers = deadline(&*self.clock, self.cfg.tailnet_timeout, self.tailnet.peers())
                .await
                .and_then(Result::ok)
                .unwrap_or_default();
            // The adapter promises the cap; the core does not rely on it.
            for peer in peers.into_iter().take(MAX_TAILNET_PEERS) {
                let dup = saved_host
                    .as_deref()
                    .is_some_and(|h| h.parse() == Ok(peer.ip()) || Some(h) == peer.dns_name());
                // Clear text only to the IP Tailscale reported (`secure_enough` checks it
                // against the peer list), never to a name a LAN resolver could answer.
                let by_ip = SocketAddr::new(peer.ip(), DEFAULT_GATEWAY_PORT).to_string();
                let addrs = peer
                    .dns_name()
                    .into_iter()
                    .flat_map(|n| TAILNET_HTTPS_PORTS.map(|p| format!("https://{n}:{p}")))
                    .chain([by_ip])
                    .filter_map(|a| GatewayAddr::parse(&a).ok())
                    .collect();
                start(addrs, dup, &mut probes);
            }
        }
        let mut found = Vec::new();
        while let Some(r) = probes.join_next().await {
            if let Ok((i, dup, Some((addr, wk)))) = r {
                found.push((
                    i,
                    dup,
                    GatewayCandidate::new(
                        addr.to_string(),
                        // 5.0 dropped `name` from the well-known: show the host as probed.
                        label(wk.name.unwrap_or_else(|| addr.host().to_owned())),
                        label(wk.version),
                    ),
                ));
            }
        }
        found.sort_by_key(|(i, ..)| *i);
        let saved_found = saved_host.is_some() && found.first().is_some_and(|(i, ..)| *i == 0);
        found
            .into_iter()
            .filter(|(_, dup, _)| !(saved_found && *dup))
            .map(|(.., c)| c)
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gateway_labels_are_cleaned_and_capped() {
        assert_eq!(label("green-house".into()), "green-house");
        assert_eq!(label("a\u{202E}b\nc\u{0}".into()), "abc");
        assert_eq!(
            label("green\u{200B}-house\u{FEFF}\u{2060}".into()),
            "green-house"
        );
        assert_eq!(label("ñ".repeat(500)).chars().count(), MAX_LABEL_CHARS);
    }
}
