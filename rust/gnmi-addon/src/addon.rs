// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! [`addon_sdk::Addon`] implementation supervising an embedded
//! [`serviceradar_gnmi_collector::runtime::CollectorDaemon`] instance.

use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex, MutexGuard, mpsc},
    thread,
    time::Duration,
};

use addon_sdk::{Addon, ConfigureResult, Health, HealthStatus, Info};
use async_trait::async_trait;
use serviceradar_gnmi_collector::runtime::{CollectorDaemon, DaemonConfig};
use sha2::{Digest as _, Sha256};
use tempfile::TempDir;
use tokio::sync::watch;
use tracing::{debug, error, info, warn};

use crate::config::{ADDON_CAPABILITY, ADDON_ID, ADDON_VERSION, parse_and_prepare};

const SHUTDOWN_JOIN_GRACE: Duration = Duration::from_secs(5);

enum ExitState {
    Running,
    Exited(Result<(), String>),
}

struct ActiveRuntime {
    config_hash: String,
    pool_id: String,
    replica_id: String,
    workers: usize,
    stop_timeout: Duration,
    shutdown_tx: watch::Sender<bool>,
    done_rx: Option<mpsc::Receiver<()>>,
    join: Option<thread::JoinHandle<()>>,
    exit_state: Arc<Mutex<ExitState>>,
    // Keeps materialized 0600 PEM files alive while the daemon runs.
    _tls_dir: Option<TempDir>,
}

impl ActiveRuntime {
    fn spawn(
        config_hash: String,
        daemon_config: DaemonConfig,
        tls_dir: Option<TempDir>,
    ) -> anyhow::Result<Self> {
        let pool_id = daemon_config.pool_id.clone();
        let replica_id = daemon_config.replica_id.clone();
        let workers = daemon_config.workers;
        let stop_timeout = daemon_config
            .shutdown_drain_timeout
            .saturating_add(SHUTDOWN_JOIN_GRACE);

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let (done_tx, done_rx) = mpsc::channel::<()>();
        let exit_state = Arc::new(Mutex::new(ExitState::Running));
        let exit_slot = Arc::clone(&exit_state);
        let daemon_tx = shutdown_tx.clone();

        let join = thread::Builder::new()
            .name("gnmi-addon-daemon".to_owned())
            .spawn(move || {
                let outcome =
                    CollectorDaemon::run_with_shutdown(daemon_config, daemon_tx, shutdown_rx)
                        .map_err(|err| format!("{err:#}"));
                if let Err(err) = &outcome {
                    error!(error = %err, "gNMI collector daemon exited with error");
                }
                if let Ok(mut guard) = exit_slot.lock() {
                    *guard = ExitState::Exited(outcome);
                }
                let _ = done_tx.send(());
            })?;

        Ok(Self {
            config_hash,
            pool_id,
            replica_id,
            workers,
            stop_timeout,
            shutdown_tx,
            done_rx: Some(done_rx),
            join: Some(join),
            exit_state,
            _tls_dir: tls_dir,
        })
    }

    fn is_running(&self) -> bool {
        let guard = self
            .exit_state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        matches!(*guard, ExitState::Running)
    }

    fn details(&self) -> BTreeMap<String, String> {
        let mut details = BTreeMap::new();
        details.insert("pool_id".to_owned(), self.pool_id.clone());
        details.insert("replica_id".to_owned(), self.replica_id.clone());
        details.insert("workers".to_owned(), self.workers.to_string());
        details.insert("config_hash".to_owned(), self.config_hash.clone());
        details
    }

    fn stop(mut self) {
        let _ = self.shutdown_tx.send(true);
        if let Some(done_rx) = self.done_rx.take() {
            match done_rx.recv_timeout(self.stop_timeout) {
                Ok(()) => {
                    if let Some(join) = self.join.take() {
                        let _ = join.join();
                    }
                }
                Err(_) => {
                    warn!(
                        pool_id = %self.pool_id,
                        timeout_secs = self.stop_timeout.as_secs(),
                        "gNMI collector daemon did not stop before bounded join timeout"
                    );
                }
            }
        }
    }
}

/// Native add-on wrapper owning at most one active [`CollectorDaemon`].
#[derive(Default)]
pub struct GnmiCollectorAddon {
    reconfigure_lock: tokio::sync::Mutex<()>,
    state: Mutex<Option<ActiveRuntime>>,
}

impl GnmiCollectorAddon {
    fn lock_state(&self) -> MutexGuard<'_, Option<ActiveRuntime>> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

fn config_hash(config_json: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(config_json);
    hex::encode(hasher.finalize())
}

fn reject(config_hash: String, error: impl Into<String>) -> ConfigureResult {
    let error = error.into();
    warn!(error = %error, "rejecting gNMI collector add-on configuration");
    ConfigureResult {
        config_hash,
        accepted: false,
        error,
    }
}

#[async_trait]
impl Addon for GnmiCollectorAddon {
    async fn info(&self) -> anyhow::Result<Info> {
        Ok(Info {
            id: ADDON_ID.to_owned(),
            version: ADDON_VERSION.to_owned(),
            capabilities: vec![ADDON_CAPABILITY.to_owned()],
        })
    }

    async fn configure(&self, config_json: &[u8]) -> anyhow::Result<ConfigureResult> {
        let hash = config_hash(config_json);

        // Parse, materialize inline PEMs, and validate everything BEFORE
        // touching the running daemon so a bad config never drops collection.
        let prepared = match parse_and_prepare(config_json) {
            Ok(prepared) => prepared,
            Err(err) => return Ok(reject(hash, format!("{err:#}"))),
        };

        let _guard = self.reconfigure_lock.lock().await;

        let previous = {
            let mut state = self.lock_state();
            if let Some(active) = state.as_ref()
                && active.config_hash == hash
                && active.is_running()
            {
                debug!(config_hash = %hash, "configuration unchanged; keeping running daemon");
                return Ok(ConfigureResult {
                    config_hash: hash,
                    accepted: true,
                    error: String::new(),
                });
            }
            state.take()
        };

        if let Some(old) = previous {
            info!(
                pool_id = %old.pool_id,
                "stopping previous gNMI collector daemon for reconfigure"
            );
            let _ = tokio::task::spawn_blocking(move || old.stop()).await;
        }

        info!(
            pool_id = %prepared.daemon_config.pool_id,
            replica_id = %prepared.daemon_config.replica_id,
            workers = prepared.daemon_config.workers,
            "starting gNMI collector daemon"
        );

        match ActiveRuntime::spawn(hash.clone(), prepared.daemon_config, prepared.tls_dir) {
            Ok(runtime) => {
                *self.lock_state() = Some(runtime);
                Ok(ConfigureResult {
                    config_hash: hash,
                    accepted: true,
                    error: String::new(),
                })
            }
            Err(err) => Ok(reject(
                hash,
                format!("failed to start gNMI collector daemon: {err:#}"),
            )),
        }
    }

    async fn health(&self) -> anyhow::Result<Health> {
        let state = self.lock_state();
        let Some(runtime) = state.as_ref() else {
            return Ok(Health {
                status: HealthStatus::Degraded,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: "awaiting configuration".to_owned(),
                details: BTreeMap::new(),
            });
        };

        let details = runtime.details();
        let exit = runtime
            .exit_state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        match &*exit {
            ExitState::Running => Ok(Health {
                status: HealthStatus::Healthy,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: String::new(),
                details,
            }),
            ExitState::Exited(Ok(())) => Ok(Health {
                status: HealthStatus::Degraded,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: "gNMI collector daemon exited unexpectedly".to_owned(),
                details,
            }),
            ExitState::Exited(Err(err)) => Ok(Health {
                status: HealthStatus::Degraded,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: format!("gNMI collector daemon exited: {err}"),
                details,
            }),
        }
    }

    async fn shutdown(&self) -> anyhow::Result<()> {
        let _guard = self.reconfigure_lock.lock().await;
        let active = self.lock_state().take();
        if let Some(runtime) = active {
            info!(
                pool_id = %runtime.pool_id,
                "shutting down gNMI collector daemon"
            );
            let _ = tokio::task::spawn_blocking(move || runtime.stop()).await;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid_config(pool_id: &str) -> Vec<u8> {
        serde_json::json!({
            "pool_id": pool_id,
            "replica_id": "edge-switch-01",
            "workers": 1,
            "nats": {
                "url": "nats://192.0.2.10:4222"
            }
        })
        .to_string()
        .into_bytes()
    }

    #[tokio::test]
    async fn info_and_lifecycle_health_transitions() {
        let addon = GnmiCollectorAddon::default();

        let info = addon.info().await.unwrap();
        assert_eq!(info.id, "gnmi-collector");
        assert_eq!(info.version, ADDON_VERSION);
        assert_eq!(info.capabilities, vec!["gnmi-collector:v1".to_owned()]);

        let initial = addon.health().await.unwrap();
        assert_eq!(initial.status, HealthStatus::Degraded);
        assert_eq!(initial.degradation_reason, "awaiting configuration");

        let cfg = valid_config("pool-edge-01");
        let first = addon.configure(&cfg).await.unwrap();
        assert!(first.accepted, "unexpected error: {}", first.error);
        assert_eq!(first.config_hash, config_hash(&cfg));

        let healthy = addon.health().await.unwrap();
        assert_eq!(healthy.status, HealthStatus::Healthy);
        assert_eq!(
            healthy.details.get("pool_id").map(String::as_str),
            Some("pool-edge-01")
        );
        assert_eq!(
            healthy.details.get("replica_id").map(String::as_str),
            Some("edge-switch-01")
        );
        assert_eq!(
            healthy.details.get("workers").map(String::as_str),
            Some("1")
        );
        assert_eq!(
            healthy.details.get("config_hash").map(String::as_str),
            Some(first.config_hash.as_str())
        );

        // Re-applying identical bytes is an idempotent no-op.
        let second = addon.configure(&cfg).await.unwrap();
        assert!(second.accepted);
        assert_eq!(second.config_hash, first.config_hash);

        // Bad config is rejected and leaves the running daemon healthy.
        let bad = addon.configure(b"{not valid json").await.unwrap();
        assert!(!bad.accepted);
        assert!(!bad.config_hash.is_empty());
        let still_healthy = addon.health().await.unwrap();
        assert_eq!(still_healthy.status, HealthStatus::Healthy);
        assert_eq!(
            still_healthy.details.get("config_hash").map(String::as_str),
            Some(first.config_hash.as_str())
        );

        addon.shutdown().await.unwrap();
        let stopped = addon.health().await.unwrap();
        assert_eq!(stopped.status, HealthStatus::Degraded);
        assert_eq!(stopped.degradation_reason, "awaiting configuration");
    }

    #[tokio::test]
    async fn health_reports_degraded_when_daemon_exits_with_error() {
        let addon = GnmiCollectorAddon::default();
        let exit_state = Arc::new(Mutex::new(ExitState::Exited(Err(
            "synthetic lease failure".to_owned(),
        ))));
        let (shutdown_tx, _) = watch::channel(false);
        *addon.lock_state() = Some(ActiveRuntime {
            config_hash: "abc123".to_owned(),
            pool_id: "pool-edge-01".to_owned(),
            replica_id: "edge-switch-01".to_owned(),
            workers: 2,
            stop_timeout: Duration::from_secs(1),
            shutdown_tx,
            done_rx: None,
            join: None,
            exit_state,
            _tls_dir: None,
        });

        let health = addon.health().await.unwrap();
        assert_eq!(health.status, HealthStatus::Degraded);
        assert!(
            health
                .degradation_reason
                .contains("synthetic lease failure")
        );
        assert_eq!(
            health.details.get("pool_id").map(String::as_str),
            Some("pool-edge-01")
        );
    }
}
