//! Whether the process that opened a listener is still the one running.
//!
//! A listening socket produces no kernel event between `listen()` and `close()`.
//! An idle listener is therefore indistinguishable, by events alone, from one whose
//! close was lost, and the inventory cannot tell them apart by waiting. When a
//! listener's owner has not been observed for the inventory lifetime, the owner is
//! checked here instead of being dropped: one `stat` read for a known process, not a
//! walk of `/proc/net/*` or `/proc/*/fd`.

use std::{fs, path::PathBuf};

#[derive(Default)]
pub(super) struct ProcessLiveness {
    /// `None` disables the check, so an owner lives only for the inventory lifetime
    /// after its last observation.
    proc_root: Option<PathBuf>,
}

impl ProcessLiveness {
    pub(super) fn with_proc_root(proc_root: impl Into<PathBuf>) -> Self {
        Self {
            proc_root: Some(proc_root.into()),
        }
    }

    /// Start time of `tgid` in clock ticks since boot, or `None` when the check is
    /// disabled or the process is gone. Paired with the pid it tells a process from
    /// a later one that reused the pid.
    pub(super) fn started(&self, tgid: u32) -> Option<u64> {
        let root = self.proc_root.as_deref()?;
        let stat = fs::read_to_string(root.join(tgid.to_string()).join("stat")).ok()?;
        parse_start_time(&stat)
    }

    /// True when `tgid` is still the process whose start time was `started`.
    pub(super) fn same_process(&self, tgid: u32, started: Option<u64>) -> bool {
        started.is_some() && self.started(tgid) == started
    }
}

/// Field 22 of `/proc/<pid>/stat`. The command name (field 2) is parenthesised and
/// may itself contain spaces or `)`, so fields are counted from the last `)`.
fn parse_start_time(stat: &str) -> Option<u64> {
    let after_comm = &stat[stat.rfind(')')? + 1..];
    after_comm.split_whitespace().nth(19)?.parse().ok()
}
