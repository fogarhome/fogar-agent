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
use std::net::SocketAddr;
use tokio::task::JoinSet;

/// `service` values of a Fogar gateway (before and after the jota -> fogar rename).
const FOGAR_SERVICES: [&str; 2] = ["fogar-gateway", "jota-gateway"];
/// Same-machine gateway (spec §0 step 2).
const LOCAL_GATEWAY: &str = "127.0.0.1:8004";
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

    /// The addresses of one candidate, probed at once (one `probe_timeout`): the first that is a
    /// Fogar wins (`https` by name before `http` by IP for a tailnet peer, client-protocol 5.1
    /// §0 step 3).
    async fn probe_any(&self, addrs: Vec<GatewayAddr>) -> Option<(GatewayAddr, WellKnown)> {
        let (first, second) = match addrs.as_slice() {
            [a] => (self.probe(a).await, Probe::Unreachable),
            [a, b] => tokio::join!(self.probe(a), self.probe(b)),
            _ => return None,
        };
        [first, second]
            .into_iter()
            .zip(addrs)
            .find_map(|(p, a)| match p {
                Probe::Fogar(wk) => Some((a, wk)),
                _ => None,
            })
    }

    /// Saved address, this machine, then each tailnet peer (spec §0 steps 1–3; manual entry is
    /// the UI's). A peer with a `.ts.net` name is probed at `https://<name>:8004` and
    /// `http://<ip>:8004` at once (5.1: a gateway serving HTTPS on the tailnet refuses plain
    /// HTTP, and its certificate is for the name; with Tailscale DNS off the name does not
    /// resolve, and an older gateway is still found by IP); a peer without one, by IP over
    /// `http`. The tailnet is asked only for a `SameSigner` app (`with_tailnet`): only it may
    /// sign in, and it keeps uid-only peers from making the agent run a child process. Every
    /// candidate is probed at once (at most `MAX_TAILNET_PEERS + 2` tasks and twice that many
    /// HTTP calls, see `queues`); the first two start before the tailnet answers, so the whole
    /// call takes at most `tailnet_timeout + probe_timeout`. Every Fogar that answers is returned, in that
    /// order, with the address that answered.
    pub(crate) async fn discover(&self, with_tailnet: bool) -> Vec<GatewayCandidate> {
        let saved = load(&*self.secrets)
            .ok()
            .flatten()
            .map(|r| r.address().clone());
        let saved_host = saved.as_ref().map(|a| a.host().to_owned());
        let local = GatewayAddr::parse(LOCAL_GATEWAY).ok();
        // Dropped with this future (agent shutdown): aborts every probe still running.
        let mut probes = JoinSet::new();
        let mut seen: Vec<GatewayAddr> = Vec::with_capacity(2 * MAX_TAILNET_PEERS + 2);
        let mut next = 0;
        // `dup`: a tailnet peer that is the saved gateway (by IP or name), listed only when the
        // saved address itself did not answer (e.g. it is http and the gateway now wants https).
        let mut start = |addrs: Vec<GatewayAddr>, dup: bool, probes: &mut JoinSet<_>| {
            let addrs: Vec<_> = addrs.into_iter().filter(|a| !seen.contains(a)).collect();
            if addrs.is_empty() {
                return;
            }
            seen.extend(addrs.iter().cloned());
            let (i, me) = (next, self.clone());
            next += 1;
            probes.spawn(async move { (i, dup, me.probe_any(addrs).await) });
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
                    .map(|n| format!("https://{n}:{DEFAULT_GATEWAY_PORT}"))
                    .into_iter()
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
