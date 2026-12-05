//! Where the daemon's stderr lines end up, and their timestamps (S4 PR 7: Sito's test found an
//! agent that left no trace). Under launchd stderr goes nowhere, and the bundle's plist cannot
//! name a per-user path, so the agent sends its own stderr to a private file, capped in size.
//! systemd (Linux) keeps stderr in the journal: there it stays as it is.

use std::{
    fs, io,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

/// Past this size at start the file becomes `agent.log.1` (the one before is dropped).
/// shortcut: checked only at start; the status limiter keeps a run to ~2 MB a day at worst,
/// rotate while running if runs of weeks ever fill it.
pub(crate) const MAX_BYTES: u64 = 4 << 20;

/// Sends stderr to `dir/agent.log` (append, 0600, never through a symlink). `dir` is made private.
pub(crate) fn stderr_to(dir: &Path) -> io::Result<PathBuf> {
    let (file, path) = open(dir)?;
    rustix::stdio::dup2_stderr(&file)?;
    Ok(path)
}

fn open(dir: &Path) -> io::Result<(fs::File, PathBuf)> {
    crate::state_dir::ensure_private_dir(dir)?;
    let path = dir.join("agent.log");
    if fs::symlink_metadata(&path).is_ok_and(|m| m.len() > MAX_BYTES) {
        // A failed rotation keeps appending to the big file rather than logging nowhere.
        let _ = fs::rename(&path, dir.join("agent.log.1"));
    }
    let file = crate::state_dir::private_file()
        .create(true)
        .append(true)
        .open(&path)?;
    // An existing file keeps its mode and links (review #56 I1): only a regular file of ours with
    // one link is written, and never readable by others.
    let st = rustix::fs::fstat(&file)?;
    let regular =
        rustix::fs::FileType::from_raw_mode(st.st_mode) == rustix::fs::FileType::RegularFile;
    if !regular || st.st_nlink != 1 || st.st_uid != rustix::process::getuid().as_raw() {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "agent.log is not a private regular file",
        ));
    }
    if st.st_mode & 0o077 != 0 {
        rustix::fs::fchmod(&file, rustix::fs::Mode::from_raw_mode(0o600))?;
    }
    Ok((file, path))
}

/// Now in UTC, `2026-12-03T09:24:50Z` (the log's clock; never used to decide anything).
pub(crate) fn stamp() -> String {
    let s = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    utc(s)
}

fn utc(secs: u64) -> String {
    let (days, rem) = (secs / 86_400, secs % 86_400);
    // Howard Hinnant's civil_from_days, for days since 1970-01-01.
    let z = days as i64 + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!(
        "{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z",
        rem / 3_600,
        rem % 3_600 / 60,
        rem % 60
    )
}

/// One status line on stderr, with its time: `<UTC> fogar-agentd: …`.
macro_rules! log {
    ($($arg:tt)*) => {
        // Never `eprintln!`: stderr is a file now, and a full disk must not panic (abort) the
        // daemon (review #56 #2). A line that cannot be written is lost.
        {
            use std::io::Write as _;
            let _ = writeln!(
                std::io::stderr(),
                "{} fogar-agentd: {}",
                $crate::logfile::stamp(),
                format_args!($($arg)*)
            );
        }
    };
}
pub(crate) use log;

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;

    #[test]
    fn utc_dates() {
        assert_eq!(utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(utc(951_782_400), "2000-02-29T00:00:00Z");
        assert_eq!(utc(1_796_289_890), "2026-12-03T09:24:50Z");
        assert_eq!(utc(4_107_542_399), "2100-02-28T23:59:59Z");
    }

    #[test]
    fn rotates_a_full_file_and_refuses_a_symlink() {
        let dir = std::env::temp_dir().join(format!("fogar-log-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let log = dir.join("agent.log");
        fs::write(&log, vec![b'x'; MAX_BYTES as usize + 1]).unwrap();
        let (_, path) = open(&dir).unwrap();
        assert_eq!(path, log);
        assert_eq!(
            fs::metadata(dir.join("agent.log.1")).unwrap().len(),
            MAX_BYTES + 1
        );
        assert_eq!(fs::metadata(&log).unwrap().len(), 0, "a fresh file");
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(&log).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(
            fs::metadata(&dir).unwrap().permissions().mode() & 0o077,
            0,
            "private dir"
        );
        fs::remove_file(&log).unwrap();
        std::os::unix::fs::symlink(dir.join("elsewhere"), &log).unwrap();
        assert!(open(&dir).is_err(), "never written through a symlink");
        fs::remove_dir_all(&dir).unwrap();
    }
}
