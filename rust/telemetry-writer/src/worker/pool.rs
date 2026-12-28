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

//! Thread-per-core shared-nothing [`WorkerPool`] and CPU pinning helpers.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::{self, JoinHandle};

use anyhow::{Context as _, Result};
use snapshot_client::SnapshotRegistry;
use tokio::sync::watch;
use tokio::task::LocalSet;
use tracing::{debug, error, info};

use super::WriterConfig;
use super::core_worker::CoreWorker;
use super::health::{CutoverGate, HealthProbeState, SnapshotEpochs, WorkerMetrics};
use super::replica::ReplicaServices;

/// Owns `N` pinned single-threaded worker OS threads plus one replica-services
/// thread, sharing only read-only snapshots, atomic epochs, and counters.
pub struct WorkerPool {
    config: WriterConfig,
    snapshots: Arc<SnapshotRegistry>,
    epochs: Arc<SnapshotEpochs>,
    cutover_gate: Arc<CutoverGate>,
    health_state: Arc<HealthProbeState>,
    shutdown_tx: watch::Sender<bool>,
}

impl WorkerPool {
    pub fn new(config: WriterConfig) -> Self {
        let worker_count = config.worker_count.max(1);
        let snapshots = Arc::new(SnapshotRegistry::new());
        let epochs = Arc::new(SnapshotEpochs::new());
        let cutover_gate = Arc::new(CutoverGate::new(config.require_cutover_marker));
        let workers: Vec<Arc<WorkerMetrics>> = (0..worker_count)
            .map(|_| Arc::new(WorkerMetrics::default()))
            .collect();
        let health_state = Arc::new(HealthProbeState {
            replica_id: config.replica_id.clone(),
            workers,
            snapshots: Arc::clone(&snapshots),
            cutover_gate: Arc::clone(&cutover_gate),
            shutting_down: AtomicBool::new(false),
            shutdown_deadline: Default::default(),
        });
        let (shutdown_tx, _) = watch::channel(false);
        Self {
            config,
            snapshots,
            epochs,
            cutover_gate,
            health_state,
            shutdown_tx,
        }
    }

    /// Returns the shared probe state for `/healthz` and `/readyz`.
    pub fn health_state(&self) -> Arc<HealthProbeState> {
        Arc::clone(&self.health_state)
    }

    pub fn snapshots(&self) -> Arc<SnapshotRegistry> {
        Arc::clone(&self.snapshots)
    }

    pub fn epochs(&self) -> Arc<SnapshotEpochs> {
        Arc::clone(&self.epochs)
    }

    pub fn cutover_gate(&self) -> Arc<CutoverGate> {
        Arc::clone(&self.cutover_gate)
    }

    /// A receiver that flips to `true` once shutdown has been requested.
    pub fn shutdown_signal(&self) -> watch::Receiver<bool> {
        self.shutdown_tx.subscribe()
    }

    /// Returns `true` once shutdown has been requested.
    pub fn is_shutting_down(&self) -> bool {
        self.health_state.shutting_down.load(Ordering::Acquire)
    }

    /// Triggers graceful shutdown across every thread; readiness drops at once.
    pub fn request_shutdown(&self) {
        self.health_state
            .shutdown_deadline
            .get_or_init(|| std::time::Instant::now() + self.config.shutdown_drain_timeout);
        // Draining workers can still hold the watch read guard. A second
        // broadcast would queue a writer ahead of their own shutdown reads.
        if !self
            .health_state
            .shutting_down
            .swap(true, Ordering::Release)
        {
            self.shutdown_tx.send_replace(true);
        }
    }

    /// Spawns the worker and replica-services threads and joins them.
    ///
    /// The first thread to exit for any reason (error, panic, or an early
    /// clean return) requests pool-wide shutdown; the first failure is returned.
    pub fn run(&self) -> Result<()> {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
        let count = self.health_state.workers.len();
        let cpus = allowed_cpus();
        info!(
            replica_id = %self.config.replica_id,
            workers = count,
            allowed_cpus = cpus.len(),
            pin_cores = self.config.pin_cores,
            starrocks = self.config.starrocks_enabled(),
            "starting thread-per-core telemetry writer pool"
        );

        let (exit_tx, exit_rx) = std::sync::mpsc::channel::<()>();
        let mut handles: Vec<(String, JoinHandle<Result<()>>)> = Vec::with_capacity(count + 1);

        let services = ReplicaServices {
            config: self.config.clone(),
            snapshots: Arc::clone(&self.snapshots),
            epochs: Arc::clone(&self.epochs),
            cutover_gate: Arc::clone(&self.cutover_gate),
            health: Arc::clone(&self.health_state),
            shutdown_rx: self.shutdown_signal(),
        };
        handles.push(self.spawn("tw-replica", None, exit_tx.clone(), move || services.run())?);

        for worker_id in 0..count {
            let mut worker = CoreWorker::new(
                worker_id,
                self.config.clone(),
                Arc::clone(&self.snapshots),
                Arc::clone(&self.epochs),
                Arc::clone(&self.cutover_gate),
                Arc::clone(&self.health_state),
                self.shutdown_signal(),
            );
            let cpu =
                (self.config.pin_cores && !cpus.is_empty()).then(|| cpus[worker_id % cpus.len()]);
            let name = format!("tw-core-{worker_id}");
            match self.spawn(&name, cpu, exit_tx.clone(), move || async move {
                worker.run().await
            }) {
                Ok(handle) => handles.push(handle),
                Err(err) => {
                    self.request_shutdown();
                    let _ = join_all(handles);
                    return Err(err);
                }
            }
        }
        drop(exit_tx);

        let _ = exit_rx.recv();
        if !self.is_shutting_down() {
            error!("a telemetry writer thread exited; shutting down the pool");
        }
        self.request_shutdown();
        join_all(handles)
    }

    fn spawn<F, Fut>(
        &self,
        name: &str,
        cpu: Option<usize>,
        exit_tx: std::sync::mpsc::Sender<()>,
        body: F,
    ) -> Result<(String, JoinHandle<Result<()>>)>
    where
        F: FnOnce() -> Fut + Send + 'static,
        Fut: std::future::Future<Output = Result<()>> + 'static,
    {
        let thread_name = name.to_owned();
        let inner_name = thread_name.clone();
        let mut stop = self.shutdown_signal();
        let health = self.health_state();
        let handle = thread::Builder::new()
            .name(thread_name.clone())
            .spawn(move || {
                let _notify = ExitNotifier(exit_tx);
                if let Some(cpu) = cpu {
                    let pinned = pin_current_thread_to_core(cpu);
                    debug!(cpu, pinned, thread = %inner_name, "worker CPU affinity configured");
                }
                let rt = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .with_context(|| format!("failed to build runtime for {inner_name}"))?;
                let result = LocalSet::new().block_on(&rt, async move {
                    let task = body();
                    tokio::pin!(task);
                    tokio::select! {
                        result = &mut task => result,
                        _ = stop.wait_for(|s| *s) => {
                            let Some(&deadline) = health.shutdown_deadline.get() else {
                                return Ok(());
                            };
                            tokio::time::timeout_at(deadline.into(), task).await.unwrap_or(Ok(()))
                        }
                    }
                });
                rt.shutdown_background();
                result
            })
            .with_context(|| format!("failed to spawn thread {thread_name}"))?;
        Ok((thread_name, handle))
    }
}

/// Signals the pool when its thread ends, including by panic (drop runs on unwind).
struct ExitNotifier(std::sync::mpsc::Sender<()>);

impl Drop for ExitNotifier {
    fn drop(&mut self) {
        let _ = self.0.send(());
    }
}

fn join_all(handles: Vec<(String, JoinHandle<Result<()>>)>) -> Result<()> {
    let mut first_err: Option<anyhow::Error> = None;
    for (name, handle) in handles {
        let err = match handle.join() {
            Ok(Ok(())) => continue,
            Ok(Err(err)) => err.context(format!("thread {name} failed")),
            Err(_) => anyhow::anyhow!("thread {name} panicked"),
        };
        error!(error = %format!("{err:#}"), "telemetry writer thread exited with an error");
        first_err.get_or_insert(err);
    }
    first_err.map_or(Ok(()), Err)
}

/// CPUs this process may run on (its cgroup/cpuset affinity mask), ascending.
#[cfg(target_os = "linux")]
pub fn allowed_cpus() -> Vec<usize> {
    // SAFETY: `cpu_set_t` is plain data; `sched_getaffinity` writes at most
    // `size_of::<cpu_set_t>()` bytes into it and `CPU_ISSET` only reads it.
    unsafe {
        let mut set: libc::cpu_set_t = std::mem::zeroed();
        if libc::sched_getaffinity(0, std::mem::size_of::<libc::cpu_set_t>(), &mut set) != 0 {
            return fallback_cpus();
        }
        let cpus: Vec<usize> = (0..libc::CPU_SETSIZE as usize)
            .filter(|&cpu| libc::CPU_ISSET(cpu, &set))
            .collect();
        if cpus.is_empty() {
            fallback_cpus()
        } else {
            cpus
        }
    }
}

/// CPUs this process may run on (no affinity API; indices `0..parallelism`).
#[cfg(not(target_os = "linux"))]
pub fn allowed_cpus() -> Vec<usize> {
    fallback_cpus()
}

fn fallback_cpus() -> Vec<usize> {
    let n = thread::available_parallelism().map_or(1, std::num::NonZeroUsize::get);
    (0..n).collect()
}

/// Pins the calling OS thread to the absolute CPU id `cpu` (from [`allowed_cpus`]).
#[cfg(target_os = "linux")]
pub fn pin_current_thread_to_core(cpu: usize) -> bool {
    if cpu >= libc::CPU_SETSIZE as usize {
        return false;
    }
    // SAFETY: the set is zero-initialised plain data and `cpu` is in range.
    unsafe {
        let mut set: libc::cpu_set_t = std::mem::zeroed();
        libc::CPU_ZERO(&mut set);
        libc::CPU_SET(cpu, &mut set);
        libc::sched_setaffinity(0, std::mem::size_of::<libc::cpu_set_t>(), &set) == 0
    }
}

/// No-op CPU pinning on non-Linux hosts.
#[cfg(not(target_os = "linux"))]
pub fn pin_current_thread_to_core(_cpu: usize) -> bool {
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allowed_cpus_are_a_non_empty_ascending_set() {
        let cpus = allowed_cpus();
        assert!(!cpus.is_empty());
        assert!(cpus.windows(2).all(|w| w[0] < w[1]));
    }

    #[test]
    fn shutdown_interrupts_stalled_worker_and_replica_handshakes() {
        use std::time::{Duration, Instant};

        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let url = format!("nats://{}", listener.local_addr().unwrap());
        let mut cfg = WriterConfig::default_with_nats(url);
        cfg.worker_count = 1;
        cfg.shutdown_drain_timeout = Duration::from_millis(250);
        let pool = Arc::new(WorkerPool::new(cfg));
        let runner = Arc::clone(&pool);
        let (tx, rx) = std::sync::mpsc::channel();
        let handle = thread::spawn(move || tx.send(runner.run()).unwrap());
        let mut sockets = Vec::new();
        let until = Instant::now() + Duration::from_secs(10);
        while sockets.len() < 2 {
            assert!(Instant::now() < until, "both NATS handshakes must start");
            match listener.accept() {
                Ok((socket, _)) => sockets.push(socket),
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(5));
                }
                Err(e) => panic!("{e}"),
            }
        }
        pool.request_shutdown();
        let deadline = *pool.health_state.shutdown_deadline.get().unwrap();
        pool.request_shutdown();
        assert_eq!(pool.health_state.shutdown_deadline.get(), Some(&deadline));
        rx.recv_timeout(Duration::from_millis(750))
            .unwrap()
            .unwrap();
        handle.join().unwrap();
    }

    #[test]
    fn shutdown_request_drops_readiness_and_signals_receivers() {
        let mut cfg = WriterConfig::default_with_nats("nats://127.0.0.1:4222");
        cfg.worker_count = 2;
        let pool = WorkerPool::new(cfg);
        let mut rx = pool.shutdown_signal();
        for w in &pool.health_state().workers {
            w.set_readiness(true, true, true, true);
        }
        assert!(pool.health_state().is_ready());
        pool.request_shutdown();
        assert!(*rx.borrow_and_update());
        pool.request_shutdown();
        assert!(!rx.has_changed().unwrap());
        assert!(!pool.health_state().is_ready());
    }
}

pub(super) fn default_worker_count() -> usize {
    let count = allowed_cpus()
        .len()
        .min(thread::available_parallelism().map_or(1, usize::from));
    #[cfg(target_os = "linux")]
    let count = count.min(cpu_quota().unwrap_or(count));
    count.max(1)
}

#[cfg(target_os = "linux")]
fn cpu_quota() -> Option<usize> {
    use std::fs::read_to_string;
    if let Ok(limit) = read_to_string("/sys/fs/cgroup/cpu.max") {
        let (quota, period) = limit.split_once(' ')?;
        return quota_cores(quota, period);
    }
    ["cpu", "cpu,cpuacct", "cpuacct,cpu"]
        .into_iter()
        .find_map(|controller| {
            let read =
                |key| read_to_string(format!("/sys/fs/cgroup/{controller}/cpu.cfs_{key}_us")).ok();
            quota_cores(&read("quota")?, &read("period")?)
        })
}

#[cfg(any(target_os = "linux", test))]
fn quota_cores(quota: &str, period: &str) -> Option<usize> {
    let period = period.trim().parse::<std::num::NonZeroUsize>().ok()?;
    Some(
        quota
            .trim()
            .parse::<usize>()
            .ok()?
            .div_ceil(period.get())
            .max(1),
    )
}

#[test]
fn cgroup_cpu_limits_round_up_and_ignore_unlimited_quotas() {
    assert_eq!(quota_cores("150000", "100000\n"), Some(2));
    assert_eq!(quota_cores("25000\n", "100000\n"), Some(1));
    assert_eq!(quota_cores("max", "100000"), None);
    assert_eq!(quota_cores("-1\n", "100000\n"), None);
    assert_eq!(quota_cores("100000", "0"), None);
}
