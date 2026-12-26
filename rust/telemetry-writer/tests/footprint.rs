// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Gate W5: Single-replica idle memory and CPU footprint check.
//!
//! Initializes a single-worker `telemetry-writer` state at default
//! small-install settings (arenas, coalescers, sinks, ack tracker, bounded
//! `SeenSet`, snapshot registry, rule index, and `WorkerPool`), faults buffer
//! pages into resident memory, runs an actual `current_thread` Tokio runtime
//! with `LocalSet` idling on the pool's shutdown signal, and asserts:
//! - RSS growth stays strictly under 128 MiB.
//! - Idle CPU usage over a 200 ms quiescent runtime loop stays < 20 ms.

use std::time::{Duration, Instant};

use bytes::Bytes;
use serviceradar_rule_index::{CompiledRuleIndex, RuleSetSnapshot};
use serviceradar_telemetry_writer::arena::{ScratchArena, SinkFormat, TableRowSink};
use serviceradar_telemetry_writer::coalescer::{
    DEFAULT_SEEN_SET_CAPACITY, MessageBatchTracker, SeenSet, TableCoalescer,
};
use serviceradar_telemetry_writer::tables::TableId;
use serviceradar_telemetry_writer::transforms::TransformOutputs;
use serviceradar_telemetry_writer::worker::{WorkerPool, WriterConfig};
use snapshot_client::SnapshotRegistry;
use tokio::task::LocalSet;

/// Small-install idle RSS growth ceiling (128 MiB).
const MAX_IDLE_RSS_DELTA_BYTES: u64 = 128 * 1024 * 1024;
/// Idle CPU ceiling over a 200 ms quiescent runtime window.
const MAX_IDLE_CPU_TIME: Duration = Duration::from_millis(20);

/// Reads current process resident set size (bytes) using OS-native interfaces.
#[cfg(target_os = "linux")]
fn current_rss_bytes() -> u64 {
    let statm = std::fs::read_to_string("/proc/self/statm")
        .expect("failed to read /proc/self/statm for RSS measurement");
    let rss_pages = statm
        .split_whitespace()
        .nth(1)
        .expect("missing RSS column in /proc/self/statm")
        .parse::<u64>()
        .expect("invalid RSS column in /proc/self/statm");
    // SAFETY: sysconf with _SC_PAGESIZE is thread-safe and pure.
    let page_size = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
    assert!(page_size > 0, "sysconf(_SC_PAGESIZE) failed: {page_size}");
    rss_pages.saturating_mul(page_size as u64)
}

#[cfg(target_os = "macos")]
fn current_rss_bytes() -> u64 {
    let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
    assert_eq!(rc, 0, "getrusage(RUSAGE_SELF) failed with rc={rc}");

    #[repr(C)]
    struct MachTaskBasicInfo {
        virtual_size: u64,
        resident_size: u64,
        resident_size_max: u64,
        user_time: libc::time_value_t,
        system_time: libc::time_value_t,
        policy: i32,
        suspend_count: i32,
    }
    const MACH_TASK_BASIC_INFO: i32 = 20;
    unsafe extern "C" {
        fn mach_task_self() -> u32;
        fn task_info(
            target_task: u32,
            flavor: i32,
            task_info_out: *mut MachTaskBasicInfo,
            task_info_out_cnt: *mut u32,
        ) -> i32;
    }
    let mut info: MachTaskBasicInfo = unsafe { std::mem::zeroed() };
    let mut count = (std::mem::size_of::<MachTaskBasicInfo>() / std::mem::size_of::<u32>()) as u32;
    let kr = unsafe {
        task_info(
            mach_task_self(),
            MACH_TASK_BASIC_INFO,
            &mut info,
            &mut count,
        )
    };
    if kr == 0 && info.resident_size > 0 {
        info.resident_size
    } else {
        assert!(
            usage.ru_maxrss > 0,
            "both task_info (kr={kr}) and ru_maxrss failed"
        );
        usage.ru_maxrss as u64
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn current_rss_bytes() -> u64 {
    panic!("unsupported OS for RSS footprint measurement");
}

/// Returns total process CPU time (user + system).
fn current_cpu_time() -> Duration {
    let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
    assert_eq!(rc, 0, "getrusage(RUSAGE_SELF) failed with rc={rc}");
    let user = Duration::new(
        usage.ru_utime.tv_sec.max(0) as u64,
        usage.ru_utime.tv_usec.max(0) as u32 * 1000,
    );
    let sys = Duration::new(
        usage.ru_stime.tv_sec.max(0) as u64,
        usage.ru_stime.tv_usec.max(0) as u32 * 1000,
    );
    user + sys
}

#[test]
fn single_replica_idle_rss_and_cpu_within_small_install_budget() {
    let rss_before = current_rss_bytes();
    assert!(rss_before > 0, "failed to sample baseline RSS");

    // Construct a full single-worker replica state at default small-install settings.
    let mut cfg = WriterConfig::default_with_nats("nats://127.0.0.1:1");
    cfg.worker_count = 1;
    cfg.pin_cores = false;
    cfg.require_cutover_marker = false;

    let pool = WorkerPool::new(cfg);
    let snapshots = SnapshotRegistry::new();
    let rule_index =
        CompiledRuleIndex::compile(RuleSetSnapshot::default()).expect("empty rule index compiles");
    let mut arena = ScratchArena::with_defaults();
    let mut coalescers: Vec<TableCoalescer> = TableId::ALL
        .iter()
        .map(|&t| TableCoalescer::new(t))
        .collect();
    let mut sinks: Vec<TableRowSink> = TableId::ALL
        .iter()
        .map(|&t| TableRowSink::new(t, SinkFormat::StarRocksCsv, 64 * 1024, 1024))
        .collect();
    let tracker = MessageBatchTracker::new();
    let mut seen_set = SeenSet::new(DEFAULT_SEEN_SET_CAPACITY);
    let outputs = TransformOutputs::with_capacity(256);

    // Fault buffer pages into resident memory by exercising write/clear paths.
    arena.scratch_bytes.resize(4096, 0x5a);
    arena.scratch_bytes.clear();
    arena.scratch_str.reserve(4096);
    arena.scratch_str.push_str("warmup");
    arena.reset_scratch();

    let now = Instant::now();
    for (sink, coalescer) in sinks.iter_mut().zip(coalescers.iter_mut()) {
        sink.begin_row(1);
        sink.push_str("warmup");
        let _ = sink.end_row();
        sink.clear_reuse();
        coalescer.push(1, 1, Bytes::from_static(b"warmup"), now);
        let _ = coalescer.take_batch();
    }
    assert!(seen_set.insert_if_new(b"warmup-key"));
    seen_set.clear();

    assert_eq!(sinks.len(), TableId::COUNT);
    assert_eq!(coalescers.len(), TableId::COUNT);
    assert_eq!(tracker.pending_count(), 0);
    assert_eq!(seen_set.capacity(), DEFAULT_SEEN_SET_CAPACITY);
    assert!(outputs.is_empty());
    assert!(snapshots.health_report().iter().all(|h| !h.ready));
    assert_eq!(pool.health_state().workers.len(), 1);
    assert!(arena.max_decompressed_bytes > 0);
    let _ = &rule_index;

    // Build and drive a real single-threaded Tokio runtime + LocalSet idling
    // on the pool's shutdown watch channel for a 200 ms quiescent window.
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("build current_thread runtime");
    let local = LocalSet::new();
    let mut shutdown_rx = pool.shutdown_signal();

    let rss_after = current_rss_bytes();
    let rss_delta = rss_after.saturating_sub(rss_before);
    eprintln!(
        "footprint: rss_before={} B, rss_after={} B, rss_delta={} B ({:.2} MiB)",
        rss_before,
        rss_after,
        rss_delta,
        rss_delta as f64 / (1024.0 * 1024.0)
    );
    assert!(
        rss_delta < MAX_IDLE_RSS_DELTA_BYTES,
        "single-worker idle RSS delta {} bytes exceeded {} byte small-install budget",
        rss_delta,
        MAX_IDLE_RSS_DELTA_BYTES
    );

    let cpu_before = current_cpu_time();
    let wall_start = Instant::now();
    let ticks = local.block_on(&rt, async {
        let mut tick = tokio::time::interval(Duration::from_millis(50));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let deadline = tokio::time::Instant::now() + Duration::from_millis(200);
        let mut count = 0u32;
        loop {
            tokio::select! {
                _ = tick.tick() => {
                    count += 1;
                    if tokio::time::Instant::now() >= deadline {
                        break;
                    }
                }
                _ = shutdown_rx.changed() => break,
            }
        }
        count
    });
    let wall_elapsed = wall_start.elapsed();
    let cpu_delta = current_cpu_time().saturating_sub(cpu_before);
    pool.request_shutdown();
    eprintln!("footprint: idle cpu_delta={cpu_delta:?} over wall={wall_elapsed:?} (ticks={ticks})");
    assert!(ticks >= 3, "idle worker loop did not advance ticks");
    assert!(
        cpu_delta < MAX_IDLE_CPU_TIME,
        "idle CPU time {cpu_delta:?} over {wall_elapsed:?} exceeded {MAX_IDLE_CPU_TIME:?}"
    );

    drop((
        local, rt, pool, snapshots, rule_index, arena, coalescers, sinks, tracker, seen_set,
        outputs,
    ));
}
