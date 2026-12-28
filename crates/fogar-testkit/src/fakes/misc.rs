use fogar_ports::{
    Support,
    app_opener::{AppOpener, OpenAppError},
    power::{Applied, PowerCaps, PowerError, PowerPolicy, WorkClass},
    random::Random,
    secrets::{ExposeSecret, SecretCaps, SecretError, SecretKey, SecretStore, SecretString},
    tailnet::{TailnetError, TailnetPeer, TailnetPeers},
};
use std::{
    collections::HashMap,
    sync::{
        Mutex,
        atomic::{AtomicU64, Ordering},
    },
};

/// Deterministic xorshift64* generator (NOT cryptographic; jitter only).
#[derive(Debug)]
pub struct SeededRandom(AtomicU64);

impl SeededRandom {
    pub fn new(seed: u64) -> Self {
        Self(AtomicU64::new(seed.max(1)))
    }
}

impl Random for SeededRandom {
    fn next_u64(&self) -> u64 {
        let mut x = self.0.load(Ordering::Relaxed);
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0.store(x, Ordering::Relaxed);
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
}

/// In-memory secret store. `fail_next` injects `Unavailable` (locked keychain); `reads`
/// counts every read (a real one blocks the thread that asks).
#[derive(Debug, Default)]
pub struct MemorySecretStore {
    map: Mutex<HashMap<SecretKey, SecretString>>,
    fail: Mutex<u32>,
    pub reads: AtomicU64,
}

impl MemorySecretStore {
    pub fn with_client_key(key: &str) -> Self {
        let s = Self::default();
        s.put(
            SecretKey::GatewayClientKey,
            SecretString::from(key.to_owned()),
        )
        .unwrap();
        s
    }
    pub fn fail_next(&self, n: u32) {
        *self.fail.lock().unwrap() = n;
    }
    pub fn contains(&self, key: SecretKey) -> bool {
        self.map.lock().unwrap().contains_key(&key)
    }
}

impl SecretStore for MemorySecretStore {
    fn capabilities(&self) -> SecretCaps {
        let mut c = SecretCaps::NONE;
        c.persistent = Support::Unsupported;
        c
    }
    fn get(&self, key: SecretKey) -> Result<Option<SecretString>, SecretError> {
        self.reads.fetch_add(1, Ordering::SeqCst);
        {
            let mut f = self.fail.lock().unwrap();
            if *f > 0 {
                *f -= 1;
                return Err(SecretError::Unavailable);
            }
        }
        Ok(self
            .map
            .lock()
            .unwrap()
            .get(&key)
            .map(|s| SecretString::from(s.expose_secret().to_owned())))
    }
    fn put(&self, key: SecretKey, value: SecretString) -> Result<(), SecretError> {
        self.map.lock().unwrap().insert(key, value);
        Ok(())
    }
    fn delete(&self, key: SecretKey) -> Result<(), SecretError> {
        self.map.lock().unwrap().remove(&key);
        Ok(())
    }
}

/// Records every policy call; `minimal()` reports everything Unsupported.
#[derive(Debug)]
pub struct FakePowerPolicy {
    caps: PowerCaps,
    pub calls: Mutex<Vec<WorkClass>>,
    pub baseline_calls: AtomicU64,
}

impl FakePowerPolicy {
    pub fn healthy() -> Self {
        let mut caps = PowerCaps::NONE;
        caps.thread_class = Support::Native;
        caps.process_baseline = Support::Native;
        Self {
            caps,
            calls: Mutex::default(),
            baseline_calls: AtomicU64::new(0),
        }
    }
    pub fn minimal() -> Self {
        Self {
            caps: PowerCaps::NONE,
            calls: Mutex::default(),
            baseline_calls: AtomicU64::new(0),
        }
    }
}

impl PowerPolicy for FakePowerPolicy {
    fn capabilities(&self) -> PowerCaps {
        self.caps
    }
    fn apply_process_baseline(&self) -> Result<Applied, PowerError> {
        self.baseline_calls.fetch_add(1, Ordering::Relaxed);
        Ok(if self.caps.process_baseline.is_available() {
            Applied::Applied
        } else {
            Applied::NotSupported
        })
    }
    fn apply_current_thread(&self, class: WorkClass) -> Result<Applied, PowerError> {
        self.calls.lock().unwrap().push(class);
        Ok(if self.caps.thread_class.is_available() {
            Applied::Applied
        } else {
            Applied::NotSupported
        })
    }
}

/// Opens no app: a fixed answer, or one that never comes (`hanging`, for the core's deadline).
#[derive(Debug)]
pub struct FakeAppOpener {
    /// `None` = never answers.
    answer: Option<Result<(), OpenAppError>>,
    /// `open` calls. Shared: keep a clone before moving the fake into the agent.
    pub calls: std::sync::Arc<AtomicU64>,
}

impl FakeAppOpener {
    fn answering(answer: Option<Result<(), OpenAppError>>) -> Self {
        Self {
            answer,
            calls: std::sync::Arc::default(),
        }
    }
    pub fn healthy() -> Self {
        Self::answering(Some(Ok(())))
    }
    pub fn failing() -> Self {
        Self::answering(Some(Err(OpenAppError::Failed)))
    }
    pub fn hanging() -> Self {
        Self::answering(None)
    }
    pub fn unsupported() -> Self {
        Self::answering(Some(Err(OpenAppError::Unavailable)))
    }
}

impl AppOpener for FakeAppOpener {
    fn capabilities(&self) -> Support {
        match self.answer {
            Some(Err(OpenAppError::Unavailable)) => Support::Unsupported,
            _ => Support::Native,
        }
    }
    async fn open(&self) -> Result<(), OpenAppError> {
        self.calls.fetch_add(1, Ordering::Relaxed);
        match self.answer {
            Some(a) => a,
            None => std::future::pending().await,
        }
    }
}

/// Scripted tailnet: an answer, or one that never comes (`hanging`, for the core's deadline).
#[derive(Debug, Clone)]
pub struct FakeTailnet {
    /// `None` = never answers. Shared by the clones, to change it once the agent runs.
    answer: std::sync::Arc<std::sync::Mutex<TailnetAnswer>>,
    caps: Support,
    /// Shared: keep a clone before moving the fake into the agent.
    pub calls: std::sync::Arc<AtomicU64>,
}

type TailnetAnswer = Option<Result<Vec<TailnetPeer>, TailnetError>>;

impl FakeTailnet {
    /// From now on answers like `other`, in every clone.
    pub fn becomes(&self, other: &Self) {
        let new = other.answer.lock().expect("lock").clone();
        *self.answer.lock().expect("lock") = new;
    }
    /// Peers without a name (reachable by IP only).
    pub fn with_peers(ips: &[&str]) -> Self {
        let peers: Vec<_> = ips.iter().map(|ip| (*ip, None)).collect();
        Self::with_named_peers(&peers)
    }
    /// `(ip, raw DNSName)` as Tailscale reports them; names go through `TailnetPeer::new` like
    /// in a real adapter (a trailing dot is stripped, a non-`.ts.net` name is dropped).
    pub fn with_named_peers(peers: &[(&str, Option<&str>)]) -> Self {
        let peers = peers
            .iter()
            .map(|(ip, name)| TailnetPeer::new(ip.parse().expect("ip"), *name))
            .collect();
        Self {
            answer: std::sync::Arc::new(std::sync::Mutex::new(Some(Ok(peers)))),
            caps: Support::Native,
            calls: std::sync::Arc::default(),
        }
    }
    pub fn unsupported() -> Self {
        Self {
            answer: std::sync::Arc::new(std::sync::Mutex::new(Some(Err(
                TailnetError::Unavailable,
            )))),
            caps: Support::Unsupported,
            calls: std::sync::Arc::default(),
        }
    }
    pub fn not_running() -> Self {
        Self {
            answer: std::sync::Arc::new(std::sync::Mutex::new(Some(Err(TailnetError::NotRunning)))),
            caps: Support::Native,
            calls: std::sync::Arc::default(),
        }
    }
    pub fn hanging() -> Self {
        Self {
            answer: std::sync::Arc::new(std::sync::Mutex::new(None)),
            caps: Support::Native,
            calls: std::sync::Arc::default(),
        }
    }
}

impl TailnetPeers for FakeTailnet {
    fn capabilities(&self) -> Support {
        self.caps
    }
    async fn peers(&self) -> Result<Vec<TailnetPeer>, TailnetError> {
        self.calls.fetch_add(1, Ordering::Relaxed);
        let now = self.answer.lock().expect("lock").clone();
        match now {
            Some(a) => a,
            None => std::future::pending().await,
        }
    }
}
