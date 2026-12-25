//! AppOpener port: opens the desktop app this agent belongs to, in the background, so an alert
//! that rings has somewhere to be seen when the app is closed.
//!
//! - ASYNC: the macOS adapter runs a child process. Desugared `fn -> impl Future + Send`, generic
//!   like `TailnetPeers`.
//! - ON DEMAND ONLY: at most once per alert, never retried or polled (idle cost 0).
//! - The core wraps the call in its own deadline and drops it on expiry: a dropped call leaves
//!   nothing of the adapter's behind (it kills its child; an app that already opened stays).
//! - It takes no argument: WHAT is opened comes from where the agent itself is installed, never
//!   from the gateway or an alert.
//! - The app never takes the focus, and is told (`--solo-aviso`) to show only the alert.
//!
//! How Windows/Linux would do this: start the installed app's executable, found the same way;
//! until then they use the core's `NoAppOpener` (Unsupported).

use crate::Support;
use std::future::Future;

#[derive(Debug, Clone, Copy, thiserror::Error, PartialEq, Eq)]
#[non_exhaustive]
pub enum OpenAppError {
    /// This agent is not inside an installed app (or this adapter is `Unsupported`).
    #[error("no app to open")]
    Unavailable,
    /// The system could not open it.
    #[error("the app did not open")]
    Failed,
}

pub trait AppOpener: Send + Sync + 'static {
    /// Fixed for the adapter's lifetime. `Unsupported` ⇒ `open` returns `Unavailable` without
    /// any I/O.
    fn capabilities(&self) -> Support;
    /// `Ok`: the system took the request (the app shows up on its own later, or not).
    fn open(&self) -> impl Future<Output = Result<(), OpenAppError>> + Send;
}
