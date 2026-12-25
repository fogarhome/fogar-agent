//! `AppOpener` with `/usr/bin/open`: the app bundle this agent runs from, and only that one.
//!
//! - The bundle comes from the agent's own canonical executable path, exactly
//!   `<X>.app/Contents/MacOS/<exe>`. Anything else (a development build) is `Unsupported`.
//! - `-g`: in the background, without the focus. Not `-j`: a hidden app would not show its panel.
//! - Empty environment, stdio closed; the child is killed when the future is dropped (the core's
//!   deadline).
//!
//! Nothing here is macOS-only to the compiler, so its tests run on every host.

use fogar_ports::{
    Support,
    app_opener::{AppOpener, OpenAppError},
};
use std::{
    path::{Path, PathBuf},
    process::Stdio,
};
use tokio::process::Command;

const OPEN: &str = "/usr/bin/open";
/// The app reads it at launch (`apps/macos`): only the alert, no main window.
const ONLY_ALERT: &str = "--solo-aviso";

#[derive(Debug, Clone)]
pub struct MacAppOpener {
    open: PathBuf,
    app: Option<PathBuf>,
}

impl Default for MacAppOpener {
    fn default() -> Self {
        let exe = std::env::current_exe().and_then(|e| e.canonicalize());
        Self {
            open: OPEN.into(),
            app: exe.ok().and_then(|e| app_of(&e)),
        }
    }
}

/// The bundle whose `Contents/MacOS` holds `exe`.
fn app_of(exe: &Path) -> Option<PathBuf> {
    let macos = exe.parent()?;
    let contents = macos.parent()?;
    let app = contents.parent()?;
    let inside = exe.is_absolute()
        && macos.file_name()? == "MacOS"
        && contents.file_name()? == "Contents"
        && app.extension()? == "app";
    inside.then(|| app.to_owned())
}

impl AppOpener for MacAppOpener {
    fn capabilities(&self) -> Support {
        match self.app {
            Some(_) => Support::Native,
            None => Support::Unsupported,
        }
    }

    async fn open(&self) -> Result<(), OpenAppError> {
        let app = self.app.as_ref().ok_or(OpenAppError::Unavailable)?;
        let status = Command::new(&self.open)
            .arg("-g")
            .arg(app)
            .args(["--args", ONLY_ALERT])
            .env_clear()
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .status()
            .await;
        match status {
            Ok(s) if s.success() => Ok(()),
            _ => Err(OpenAppError::Failed),
        }
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use std::time::Duration;

    #[test]
    fn only_the_app_that_holds_the_agent() {
        let app = |p: &str| app_of(Path::new(p));
        assert_eq!(
            app("/Applications/Fogar Desktop.app/Contents/MacOS/fogar-agentd"),
            Some("/Applications/Fogar Desktop.app".into())
        );
        for no in [
            "/Users/x/fogar-agent/target/release/fogar-agentd",
            "/Applications/Fogar.app/Contents/Helpers/fogar-agentd",
            "/Applications/Fogar.app/Contents/MacOS/bin/fogar-agentd",
            "/Applications/Fogar.app/MacOS/fogar-agentd",
            "/Applications/Fogar/Contents/MacOS/fogar-agentd",
            "/Applications/.app/Contents/MacOS/fogar-agentd",
            "/Contents/MacOS/fogar-agentd",
            "Fogar.app/Contents/MacOS/fogar-agentd",
            "/MacOS/fogar-agentd",
            "/",
            "",
        ] {
            assert_eq!(app(no), None, "{no}");
        }
    }

    /// `tests/fixtures/open.sh` instead of `/usr/bin/open`: it checks its arguments and its
    /// environment, and does what the app's name says.
    fn stand_in(app: PathBuf) -> MacAppOpener {
        MacAppOpener {
            open: Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/open.sh"),
            app: Some(app),
        }
    }

    #[tokio::test]
    async fn opens_it_in_the_background_with_an_empty_env() {
        let open = |app: &str| stand_in(app.into());
        assert_eq!(open("/x y/Opens.app").open().await, Ok(()));
        let fails = open("/x y/Fails.app").open().await;
        assert_eq!(fails, Err(OpenAppError::Failed));
        let mut gone = open("/x/Opens.app");
        gone.open = "/nonexistent/open".into();
        assert_eq!(gone.open().await, Err(OpenAppError::Failed));
    }

    #[tokio::test]
    async fn a_dropped_call_leaves_nothing_running() {
        let dir = std::env::temp_dir().join(format!("fogar-open-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let pid_file = dir.join("pid");
        let _ = std::fs::remove_file(&pid_file);
        let opener = stand_in(dir.join("Hangs.app"));
        let started = async {
            loop {
                let pid = std::fs::read_to_string(&pid_file).unwrap_or_default();
                if pid.ends_with('\n') {
                    return pid.trim().to_owned();
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        };
        let pid = tokio::select! {
            r = opener.open() => panic!("the stand-in never ends: {r:?}"),
            pid = started => pid,
            () = tokio::time::sleep(Duration::from_secs(10)) => panic!("it did not start"),
        };
        let alive = || {
            let kill = std::process::Command::new("/bin/kill")
                .args(["-0", &pid])
                .stderr(Stdio::null())
                .status();
            kill.unwrap().success()
        };
        for _ in 0..50 {
            if !alive() {
                let _ = std::fs::remove_dir_all(&dir);
                return;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        panic!("it outlived the dropped call");
    }
}

// A test binary is in no app: `Unsupported`, so nothing is ever opened.
#[cfg(test)]
fogar_testkit::app_opener_contract!(MacAppOpener::default());
