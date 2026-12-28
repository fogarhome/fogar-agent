//! Gateway discovery (client-protocol §0): the `/.well-known` probe and the candidates of the
//! saved address, this machine and the tailnet peers. HTTP is the `GatewayHttp` port; the
//! well-known body comes from fogar-proto. Every probe runs under `Config::probe_timeout`.

use crate::{
    account::{Account, load},
    time::deadline,
};
use fogar_ports::{
    clock::Clock,
    gateway::{DEFAULT_GATEWAY_PORT, GatewayAddr, Scheme},
    gateway_http::{GatewayHttp, HttpCall, HttpError},
    ipc::GatewayCandidate,
    tailnet::{MAX_TAILNET_PEERS, TailnetPeer, TailnetPeers, is_tailnet_ip},
};
use fogar_proto::pairing::WellKnown;
use std::{
    collections::VecDeque,
    net::{IpAddr, SocketAddr},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::task::JoinSet;

/// `service` values of a Fogar gateway (before and after the jota -> fogar rename).
pub(crate) const FOGAR_SERVICES: [&str; 2] = ["fogar-gateway", "jota-gateway"];
/// Same-machine gateway (spec §0 step 2).
const LOCAL_GATEWAY: &str = "127.0.0.1:8004";
/// HTTPS ports of a tailnet peer, in the spec's order (5.2.1 §0 step 3): `fogar-gw access
/// setup` takes the first free of 8444…18443 (5.2.1), 443 or 8443 before (5.2.0), 8004 in 5.1.
const TAILNET_HTTPS_PORTS: [u16; 8] = [8444, 8445, 9443, 10443, 18443, 443, 8443, 8004];
/// The order tailnet probes START in (not preference: a peer's winner is still its best place
/// in `TAILNET_HTTPS_PORTS`): the ports gateways really serve first (8444 of 5.2.1, 443 and
/// 8004 of 5.2.0 and 5.1, 8443), the IP over `http` right after 8444, the fallbacks
/// `access setup` only takes when 8444 is busy last. A silent peer holds a worker for the
/// whole `probe_timeout`, so with many silent peers the last of this order go unprobed.
const TAILNET_START_ORDER: [u16; 8] = [8444, 443, 8004, 8443, 8445, 9443, 10443, 18443];
/// Tailnet probes running at once in one discovery: 32 peers × 9 addresses would be 288
/// sockets, over the 256 open files a macOS agent gets by default. They take every peer's
/// addresses in `start` order (see `TAILNET_START_ORDER`), so silent peers cannot starve the
/// others' likely addresses; what is left when `probe_timeout` ends is not probed.
const MAX_PROBES_AT_ONCE: usize = 64;
/// Longest gateway-supplied label we keep (names, versions, ids).
const MAX_LABEL_CHARS: usize = 128;

/// When a tailnet address starts (lower first): its IP over `http` second, its name over
/// `https` by `TAILNET_START_ORDER`.
fn start(addr: &GatewayAddr) -> usize {
    match addr.scheme() {
        Scheme::Plain => 1,
        Scheme::Tls => match TAILNET_START_ORDER.iter().position(|&p| p == addr.port()) {
            Some(0) => 0,
            Some(p) => p + 1,
            None => TAILNET_START_ORDER.len() + 1,
        },
    }
}

/// A lock that ignores poisoning: nothing panics while these are held, and a lost queue or
/// result list would silently hide every gateway.
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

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

/// A control, bidi or invisible character: never shown from gateway text (UI spoofing). Beyond
/// the bidi and zero-width ranges: soft hyphen, combining grapheme joiner, Hangul and Braille
/// fillers, Mongolian vowel separator, line/paragraph separators, variation selectors, annotation
/// anchors and the tag characters.
pub(crate) fn spoofing(c: char) -> bool {
    c.is_control()
        || matches!(c, '\u{00AD}' | '\u{034F}' | '\u{061C}' | '\u{115F}' | '\u{1160}'
            | '\u{180E}' | '\u{200B}'..='\u{200F}' | '\u{2028}' | '\u{2029}'
            | '\u{202A}'..='\u{202E}' | '\u{2060}'..='\u{2069}' | '\u{2800}' | '\u{3164}'
            | '\u{FE00}'..='\u{FE0F}' | '\u{FEFF}' | '\u{FFA0}' | '\u{FFF9}'..='\u{FFFB}'
            | '\u{E0000}'..='\u{E007F}' | '\u{E0100}'..='\u{E01EF}')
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

    /// The tailnet addresses (`Item`, in start order), probed by
    /// `MAX_PROBES_AT_ONCE` workers for at most `probe_timeout`; dropping the workers (time up,
    /// or this future dropped) aborts what is still running. A peer that already answered with
    /// a better-ranked address is not probed further. Returns every Fogar that answered.
    async fn probe_tailnet(&self, items: Vec<Item>) -> Vec<Hit> {
        let workers_n = MAX_PROBES_AT_ONCE.min(items.len());
        let queue = Arc::new(Mutex::new(VecDeque::from(items)));
        let hits: Arc<Mutex<Vec<Hit>>> = Arc::default();
        let mut workers = JoinSet::new();
        for _ in 0..workers_n {
            let (me, queue, hits) = (self.clone(), queue.clone(), hits.clone());
            workers.spawn(async move {
                // Each lock is a statement of its own: never held across an `await`.
                loop {
                    let Some(item) = lock(&queue).pop_front() else {
                        break;
                    };
                    let settled = lock(&hits)
                        .iter()
                        .any(|hit| hit.cand == item.cand && hit.rank < item.rank);
                    if settled {
                        continue;
                    }
                    if let Probe::Fogar(wk) = me.probe(&item.addr).await {
                        lock(&hits).push(Hit {
                            cand: item.cand,
                            rank: item.rank,
                            dup: item.dup,
                            addr: item.addr,
                            wk,
                        });
                    }
                }
            });
        }
        let all_done = async { while workers.join_next().await.is_some() {} };
        let _ = deadline(&*self.clock, self.cfg.probe_timeout, all_done).await;
        drop(workers);
        std::mem::take(&mut *lock(&hits))
    }

    /// The gateway of the tailnet machine that `typed` names, by its IP, its full name or the
    /// first part of it: people type the short name, the IP or another port, and a gateway on
    /// HTTPS answers only by its full name. The peers are this person's own (`TailnetPeers`), and
    /// the address is one that discovery would offer. A typed `https` never becomes clear text.
    pub(crate) async fn on_tailnet(&self, typed: &GatewayAddr) -> Option<(GatewayAddr, WellKnown)> {
        let host = typed.host();
        // Anything else is no tailnet machine: Tailscale is not even asked.
        let may_be = match host.parse::<IpAddr>() {
            Ok(ip) => is_tailnet_ip(ip),
            Err(_) => host.ends_with(".ts.net") || !(host.contains('.') || host == "localhost"),
        };
        if !may_be || !self.tailnet.capabilities().is_available() {
            return None;
        }
        let peers = deadline(&*self.clock, self.cfg.tailnet_timeout, self.tailnet.peers())
            .await?
            .ok()?;
        let peer = peers.into_iter().find(|p| {
            host.parse() == Ok(p.ip())
                || p.dns_name()
                    .is_some_and(|n| n == host || n.split('.').next() == Some(host))
        })?;
        let mut addrs = peer_addrs(&peer);
        addrs.retain(|a| typed.scheme() != Scheme::Tls || a.scheme() == Scheme::Tls);
        let mut items: Vec<Item> = items(addrs, 0, false).collect();
        items.sort_by_key(|it| it.start);
        let best = self.probe_tailnet(items).await.into_iter();
        best.min_by_key(|h| h.rank).map(|h| (h.addr, h.wk))
    }

    /// Saved address, this machine, then each tailnet peer (spec §0 steps 1–3; manual entry is
    /// the UI's). A peer with a `.ts.net` name is probed at `https://<name>:<port>` for each of
    /// `TAILNET_HTTPS_PORTS` and at `http://<ip>:8004`, in parallel, and the first of that list
    /// that is a Fogar wins (a gateway serving HTTPS on the tailnet refuses plain HTTP, and its
    /// certificate is for the name; with Tailscale DNS off the name does not resolve, and an
    /// older gateway is still found by IP); a peer without one, by IP over `http`. The tailnet
    /// is asked only for a `SameSigner` app (`with_tailnet`): only it may sign in, and it keeps
    /// uid-only peers from making the agent run a child process. The saved address and this
    /// machine start before the tailnet answers; the tailnet's addresses go through
    /// `probe_tailnet` (see `queues`), so the whole call takes at most
    /// `tailnet_timeout + probe_timeout`. Every Fogar that answers is returned, in that order,
    /// with the address that answered.
    pub(crate) async fn discover(&self, with_tailnet: bool) -> Vec<GatewayCandidate> {
        let saved = load(&*self.secrets)
            .ok()
            .flatten()
            .map(|r| r.address().clone());
        let saved_host = saved.as_ref().map(|a| a.host().to_owned());
        let local = GatewayAddr::parse(LOCAL_GATEWAY).ok();
        // Dropped with this future (agent shutdown): aborts every probe still running.
        let mut first = JoinSet::new();
        let mut seen: Vec<GatewayAddr> =
            Vec::with_capacity((TAILNET_HTTPS_PORTS.len() + 1) * MAX_TAILNET_PEERS + 2);
        for addr in saved.into_iter().chain(local) {
            if seen.contains(&addr) {
                continue;
            }
            seen.push(addr.clone());
            let (cand, me) = (seen.len() - 1, self.clone());
            first.spawn(async move { (cand, me.probe(&addr).await, addr) });
        }
        let mut hits = Vec::new();
        if with_tailnet && self.tailnet.capabilities().is_available() {
            let peers = deadline(&*self.clock, self.cfg.tailnet_timeout, self.tailnet.peers())
                .await
                .and_then(Result::ok)
                .unwrap_or_default();
            let mut items = Vec::new();
            // The adapter promises the cap; the core does not rely on it.
            for (k, peer) in peers.into_iter().take(MAX_TAILNET_PEERS).enumerate() {
                // `dup`: a tailnet peer that is the saved gateway (by IP or name), listed only
                // when the saved address itself did not answer (e.g. it is http and the gateway
                // now wants https).
                let dup = saved_host
                    .as_deref()
                    .is_some_and(|h| h.parse() == Ok(peer.ip()) || Some(h) == peer.dns_name());
                let mut addrs = peer_addrs(&peer);
                addrs.retain(|a| !seen.contains(a));
                seen.extend(addrs.iter().cloned());
                // After the saved address and this machine (`cand` 0 and 1).
                let cand = 2 + k;
                items.extend(self::items(addrs, cand, dup));
            }
            items.sort_by_key(|it| (it.start, it.cand));
            hits = self.probe_tailnet(items).await;
        }
        while let Some(r) = first.join_next().await {
            if let Ok((cand, Probe::Fogar(wk), addr)) = r {
                hits.push(Hit {
                    cand,
                    rank: 0,
                    dup: false,
                    addr,
                    wk,
                });
            }
        }
        // One per candidate, its best-ranked address; candidates in order.
        hits.sort_by_key(|h| (h.cand, h.rank));
        hits.dedup_by_key(|h| h.cand);
        let saved_found = saved_host.is_some() && hits.first().is_some_and(|h| h.cand == 0);
        hits.into_iter()
            .filter(|h| !(saved_found && h.dup))
            .map(|Hit { addr, wk, .. }| {
                GatewayCandidate::new(
                    addr.to_string(),
                    // 5.0 dropped `name` from the well-known: show the host as probed.
                    label(wk.name.unwrap_or_else(|| addr.host().to_owned())),
                    label(wk.version),
                )
            })
            .collect()
    }
}

/// Where a peer's gateway may be, most wanted first. Clear text only to the IP Tailscale reported
/// (`secure_enough` checks it against the peer list), never to a name a LAN resolver could answer.
fn peer_addrs(peer: &TailnetPeer) -> Vec<GatewayAddr> {
    let by_ip = SocketAddr::new(peer.ip(), DEFAULT_GATEWAY_PORT).to_string();
    peer.dns_name()
        .into_iter()
        .flat_map(|n| TAILNET_HTTPS_PORTS.map(|p| format!("https://{n}:{p}")))
        .chain([by_ip])
        .filter_map(|a| GatewayAddr::parse(&a).ok())
        .collect()
}

fn items(addrs: Vec<GatewayAddr>, cand: usize, dup: bool) -> impl Iterator<Item = Item> {
    addrs.into_iter().enumerate().map(move |(rank, addr)| Item {
        start: start(&addr),
        rank,
        cand,
        dup,
        addr,
    })
}

/// One tailnet address to probe: when it starts (`start`, see `MAX_PROBES_AT_ONCE`), its `rank`
/// in its peer's list (0 = most wanted) and the candidate (`cand`) it belongs to.
struct Item {
    start: usize,
    rank: usize,
    cand: usize,
    dup: bool,
    addr: GatewayAddr,
}

/// A Fogar that answered.
struct Hit {
    cand: usize,
    rank: usize,
    dup: bool,
    addr: GatewayAddr,
    wk: WellKnown,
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
