//! One-shot resource readings for running containers selected by docker-status.
//! Keep them out of inventory so advancing counters never invalidate identity.
use super::{docker_read, status};
use crate::{CriContainerLookup, now_unix_nano};
use chrono::DateTime;
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::{
    task::JoinSet,
    time::{Instant, timeout_at},
};

const MAX_WORKLOADS: usize = 128;
const MAX_IN_FLIGHT: usize = 4;
const MAX_STATS_BYTES: u64 = 1024 * 1024;
const SAMPLE_TIMEOUT: Duration = Duration::from_secs(3);
const POLL_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_OBSERVATION_AGE_NANOS: u64 = 5 * 60 * 1_000_000_000;

#[derive(Deserialize)]
struct Cpu {
    cpu_usage: Option<CpuUsage>,
}

#[derive(Deserialize)]
struct CpuUsage {
    total_usage: Option<u64>,
    usage_in_usermode: Option<u64>,
    usage_in_kernelmode: Option<u64>,
}

#[derive(Deserialize)]
struct Memory {
    usage: Option<u64>,
}

#[derive(Deserialize)]
struct Pids {
    current: Option<u64>,
}

#[derive(Deserialize)]
struct Io {
    io_service_bytes_recursive: Option<Vec<IoEntry>>,
    io_serviced_recursive: Option<Vec<IoEntry>>,
}

#[derive(Deserialize)]
struct IoEntry {
    op: String,
    value: u64,
}

/// Narrow subset of Docker's stats response. Some engines omit the ID for
/// one-shot reads. The full inspected ID is always part of the request URL.
#[derive(Deserialize)]
pub struct ContainerStats {
    id: Option<String>,
    #[serde(default)]
    read: String,
    cpu_stats: Option<Cpu>,
    memory_stats: Option<Memory>,
    pids_stats: Option<Pids>,
    blkio_stats: Option<Io>,
}

type Values = BTreeMap<&'static str, u64>;

#[derive(Serialize)]
pub struct Readings {
    // Each container is read independently. A slow peer must not move the
    // timestamp of an earlier reading and change its downstream rate.
    observed_at_unix_nano: u64,
    counters: Values,
    gauges: Values,
}

fn unix_nanos(timestamp: &str) -> Option<u64> {
    DateTime::parse_from_rfc3339(timestamp)
        .ok()?
        .timestamp_nanos_opt()
        .and_then(|n| u64::try_from(n).ok())
        .filter(|n| *n > 0)
}

fn in_observation_window(observed: u64, completed: u64) -> bool {
    completed
        .checked_sub(MAX_OBSERVATION_AGE_NANOS)
        .filter(|&oldest| oldest > 0)
        .is_some_and(|oldest| observed >= oldest && observed <= completed)
}

impl ContainerStats {
    /// Preserve integer cumulative values. The downstream normalizer owns rates.
    pub fn readings(self, expected_id: &str, started: u64) -> Option<Readings> {
        // A stopped container can return HTTP 200 and a zero 'read' timestamp.
        let observed_at_unix_nano = unix_nanos(&self.read)?;
        if self.id.as_deref().is_some_and(|id| id != expected_id) || observed_at_unix_nano < started
        {
            return None;
        }
        let mut counters = Values::new();
        let mut gauges = Values::new();
        if let Some(cpu) = self.cpu_stats.and_then(|c| c.cpu_usage) {
            for (name, nanos) in [
                ("cpu.usage_usec", cpu.total_usage),
                ("cpu.user_usec", cpu.usage_in_usermode),
                ("cpu.system_usec", cpu.usage_in_kernelmode),
            ] {
                if let Some(ns) = nanos {
                    counters.insert(name, ns / 1_000);
                }
            }
        }
        if let Some(io) = self.blkio_stats {
            for (entries, read, write) in [
                (io.io_service_bytes_recursive, "io.rbytes", "io.wbytes"),
                (io.io_serviced_recursive, "io.rios", "io.wios"),
            ] {
                if let Some(entries) = entries {
                    for (op, name) in [("read", read), ("write", write)] {
                        // Never mix in Total, Sync, Async or discard rows.
                        let mut values = entries
                            .iter()
                            .filter(|row| row.op.eq_ignore_ascii_case(op))
                            .map(|row| row.value);
                        if let Some(first) = values.next()
                            && let Some(sum) = values.try_fold(first, u64::checked_add)
                        {
                            counters.insert(name, sum);
                        }
                    }
                }
            }
        }
        if let Some(bytes) = self.memory_stats.and_then(|m| m.usage) {
            gauges.insert("memory.current", bytes);
        }
        if let Some(count) = self.pids_stats.and_then(|p| p.current) {
            gauges.insert("pids.current", count);
        }
        (!counters.is_empty() || !gauges.is_empty()).then_some(Readings {
            observed_at_unix_nano,
            counters,
            gauges,
        })
    }
}

#[derive(Serialize)]
pub struct Workload<'a> {
    container_id: &'a str,
    container_name: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    compose_project: Option<&'a String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    compose_service: Option<&'a String>,
    reset_anchor: String,
    #[serde(flatten)]
    readings: Readings,
}

pub struct Report<'a> {
    pub observed_at_unix_nano: u64,
    pub workloads: Vec<Workload<'a>>,
    pub diagnostic: Option<String>,
}

enum Failure {
    Timeout,
    RequestOrDecode,
    InvalidOrEmpty,
    UnverifiedInstance,
}

async fn verified_readings(socket: &Path, id: &str, start: u64) -> Result<Readings, Failure> {
    let path = format!("/containers/{id}/stats?stream=false&one-shot=true");
    let stats = docker_read::<ContainerStats>(socket, &path, MAX_STATS_BYTES)
        .await
        .map_err(|_| Failure::RequestOrDecode)?;
    let readings = stats.readings(id, start).ok_or(Failure::InvalidOrEmpty)?;

    // Docker keeps the full ID across restarts. A sample from the next run can
    // have a valid read time yet belong to a different set of counters.
    let current = status::running_start(socket, id)
        .await
        .map_err(|_| Failure::RequestOrDecode)?;
    if current.as_deref().and_then(unix_nanos) != Some(start) {
        return Err(Failure::UnverifiedInstance);
    }
    Ok(readings)
}

/// Holds the daemon's per-run start times separately from identity records.
pub struct Poll {
    socket: PathBuf,
    starts: BTreeMap<String, u64>,
    running: usize,
}

impl Poll {
    pub(super) fn new(socket: &Path) -> Self {
        Self {
            socket: socket.to_owned(),
            starts: BTreeMap::new(),
            running: 0,
        }
    }

    pub(super) fn track(&mut self, row: &CriContainerLookup, started_at: Option<&str>) {
        if row.identity.annotations["docker.state"] == "running" {
            self.running += 1;
            if self.starts.len() < MAX_WORKLOADS
                && let Some(start) = started_at.and_then(unix_nanos)
            {
                self.starts.insert(row.container_id.clone(), start);
            }
        }
    }

    /// Each task owns one slot and timeout across stats and re-inspection.
    /// The poller alone manages admission, deadlines and ordering.
    pub async fn collect(mut self, identities: &[CriContainerLookup]) -> Report<'_> {
        let deadline = Instant::now() + POLL_TIMEOUT;
        let mut results = BTreeMap::new();
        let mut active = JoinSet::new();
        let mut skipped = self.running;
        let mut timeouts = 0;
        let mut errors = 0;
        let mut invalid = 0;
        let mut unverified = 0;
        let mut requests = identities.iter().enumerate().filter_map(|(index, row)| {
            let start = self.starts.remove(&row.container_id)?;
            let socket = self.socket.clone();
            let id = row.container_id.clone();
            Some(async move {
                let until = deadline.min(Instant::now() + SAMPLE_TIMEOUT);
                let readings = timeout_at(until, verified_readings(&socket, &id, start))
                    .await
                    .map_err(|_| Failure::Timeout)??;
                Ok((index, start, readings))
            })
        });

        while Instant::now() < deadline {
            for request in requests.by_ref().take(MAX_IN_FLIGHT - active.len()) {
                active.spawn(request);
                skipped -= 1;
            }
            let Ok(Some(result)) = timeout_at(deadline, active.join_next()).await else {
                break;
            };
            match result.unwrap_or(Err(Failure::RequestOrDecode)) {
                Ok((index, start, readings)) => {
                    results.insert(index, (start, readings));
                }
                Err(Failure::Timeout) => timeouts += 1,
                Err(Failure::InvalidOrEmpty) => invalid += 1,
                Err(Failure::UnverifiedInstance) => unverified += 1,
                Err(Failure::RequestOrDecode) => errors += 1,
            }
        }
        // At the pass deadline, admitted requests still pending are timeouts.
        // Requests never admitted remain in the skipped count.
        timeouts += active.len();
        active.shutdown().await;

        // The agent reads signed nanoseconds. Use the same completion time for
        // filtering and publishing, and fail closed if the clock is out of range.
        let observed_at_unix_nano = i64::try_from(now_unix_nano()).map_or(0, |n| n as u64);
        let mut workloads = Vec::with_capacity(results.len());
        for (index, (start, readings)) in results {
            if !in_observation_window(readings.observed_at_unix_nano, observed_at_unix_nano) {
                invalid += 1;
                continue;
            }
            let row = &identities[index];
            let id = &row.container_id;
            let labels = &row.identity.labels;
            workloads.push(Workload {
                container_id: id,
                container_name: row.identity.container_name.as_deref().unwrap_or_default(),
                compose_project: labels.get("com.docker.compose.project"),
                compose_service: labels.get("com.docker.compose.service"),
                reset_anchor: format!("{id}:{start}"),
                readings,
            });
        }
        let diagnostic = (workloads.len() != self.running).then(|| {
            format!(
                "Docker metrics collected for {} of {} running containers \
                 (timeouts={timeouts}, request_or_decode_errors={errors}, \
                 invalid_or_empty={invalid}, unverified_instance={unverified}, skipped={skipped})",
                workloads.len(),
                self.running,
            )
        });
        Report {
            observed_at_unix_nano,
            workloads,
            diagnostic,
        }
    }
}

#[test]
fn observation_window_includes_completion_and_exactly_five_minutes() {
    let completed = i64::MAX as u64;
    let oldest = completed - 300_000_000_000;
    assert!(in_observation_window(completed, completed));
    assert!(in_observation_window(oldest, completed));
    assert!(!in_observation_window(oldest - 1, completed));
    assert!(!in_observation_window(completed + 1, completed));
    assert!(!in_observation_window(0, 0));
}
