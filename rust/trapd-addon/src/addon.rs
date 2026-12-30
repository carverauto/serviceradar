// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! [`addon_sdk::Addon`] implementation supervising an embedded
//! [`serviceradar_trapd`] instance.

use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex, MutexGuard, mpsc},
    thread,
    time::Duration,
};

use addon_sdk::{Addon, ConfigureResult, Health, HealthStatus, Info};
use async_trait::async_trait;
use serviceradar_trapd::Config;
use tempfile::TempDir;
use tokio::sync::watch;
use tracing::{debug, error, info, warn};

use crate::config::{
    ADDON_CAPABILITY, ADDON_ID, ADDON_VERSION, canonical_config_hash, parse_and_prepare,
};

const SHUTDOWN_JOIN_GRACE: Duration = Duration::from_secs(5);

enum ExitState {
    Running,
    Exited(Result<(), String>),
}

struct ActiveRuntime {
    config_hash: String,
    listen_addr: String,
    partition: String,
    nats_stream: String,
    instance_id: String,
    stop_timeout: Duration,
    shutdown_tx: watch::Sender<bool>,
    done_rx: Option<mpsc::Receiver<()>>,
    join: Option<thread::JoinHandle<()>>,
    exit_state: Arc<Mutex<ExitState>>,
    // Keeps materialized 0600 PEM files alive while trapd runs.
    _tls_dir: Option<TempDir>,
}

impl ActiveRuntime {
    fn spawn(
        config_hash: String,
        config: Config,
        tls_dir: Option<TempDir>,
    ) -> anyhow::Result<Self> {
        let listen_addr = config.listen_addr.clone();
        let partition = config.partition.clone();
        let nats_stream = config.nats_stream.clone();
        let instance_id = config.instance_name();
        let stop_timeout = Duration::from_millis(config.publish_timeout_ms.max(100))
            .saturating_add(SHUTDOWN_JOIN_GRACE);

        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .thread_name("trapd-addon-rt")
            .build()?;

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let (done_tx, done_rx) = mpsc::channel::<()>();
        let exit_state = Arc::new(Mutex::new(ExitState::Running));
        let exit_slot = Arc::clone(&exit_state);

        let join = thread::Builder::new()
            .name("trapd-addon-runtime".to_owned())
            .spawn(move || {
                let outcome = rt
                    .block_on(serviceradar_trapd::run_with_shutdown(config, shutdown_rx))
                    .map_err(|err| format!("{err:#}"));
                if let Err(err) = &outcome {
                    error!(error = %err, "trapd runtime exited with error");
                }
                if let Ok(mut guard) = exit_slot.lock() {
                    *guard = ExitState::Exited(outcome);
                }
                let _ = done_tx.send(());
            })?;

        Ok(Self {
            config_hash,
            listen_addr,
            partition,
            nats_stream,
            instance_id,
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
        details.insert("listen_addr".to_owned(), self.listen_addr.clone());
        details.insert("partition".to_owned(), self.partition.clone());
        details.insert("nats_stream".to_owned(), self.nats_stream.clone());
        details.insert("instance_id".to_owned(), self.instance_id.clone());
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
                        listen_addr = %self.listen_addr,
                        timeout_secs = self.stop_timeout.as_secs(),
                        "trapd runtime did not stop before bounded join timeout"
                    );
                }
            }
        }
    }
}

/// Native add-on wrapper owning at most one active `serviceradar_trapd` runtime.
#[derive(Default)]
pub struct TrapdAddon {
    reconfigure_lock: tokio::sync::Mutex<()>,
    state: Mutex<Option<ActiveRuntime>>,
}

impl TrapdAddon {
    fn lock_state(&self) -> MutexGuard<'_, Option<ActiveRuntime>> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

fn reject(config_hash: String, error: impl Into<String>) -> ConfigureResult {
    let error = error.into();
    warn!(error = %error, "rejecting trapd add-on configuration");
    ConfigureResult {
        config_hash,
        accepted: false,
        error,
    }
}

#[async_trait]
impl Addon for TrapdAddon {
    async fn info(&self) -> anyhow::Result<Info> {
        Ok(Info {
            id: ADDON_ID.to_owned(),
            version: ADDON_VERSION.to_owned(),
            capabilities: vec![ADDON_CAPABILITY.to_owned()],
        })
    }

    async fn configure(&self, config_json: &[u8]) -> anyhow::Result<ConfigureResult> {
        let hash = canonical_config_hash(config_json);

        // Parse, materialize inline PEMs, and validate everything BEFORE
        // touching the running receiver so a bad config never drops traps.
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
                debug!(config_hash = %hash, "configuration unchanged; keeping running trapd");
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
                listen_addr = %old.listen_addr,
                "stopping previous trapd runtime for reconfigure"
            );
            let _ = tokio::task::spawn_blocking(move || old.stop()).await;
        }

        info!(
            listen_addr = %prepared.config.listen_addr,
            partition = %prepared.config.partition,
            nats_stream = %prepared.config.nats_stream,
            "starting trapd runtime"
        );

        match ActiveRuntime::spawn(hash.clone(), prepared.config, prepared.tls_dir) {
            Ok(runtime) => {
                *self.lock_state() = Some(runtime);
                Ok(ConfigureResult {
                    config_hash: hash,
                    accepted: true,
                    error: String::new(),
                })
            }
            Err(err) => Ok(reject(hash, format!("failed to start trapd: {err:#}"))),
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
                degradation_reason: "trapd exited unexpectedly".to_owned(),
                details,
            }),
            ExitState::Exited(Err(err)) => Ok(Health {
                status: HealthStatus::Degraded,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: format!("trapd exited: {err}"),
                details,
            }),
        }
    }

    async fn shutdown(&self) -> anyhow::Result<()> {
        let _guard = self.reconfigure_lock.lock().await;
        let active = self.lock_state().take();
        if let Some(runtime) = active {
            info!(
                listen_addr = %runtime.listen_addr,
                "shutting down trapd runtime"
            );
            let _ = tokio::task::spawn_blocking(move || runtime.stop()).await;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid_config(state_dir: &std::path::Path) -> Vec<u8> {
        serde_json::json!({
            "listen_addr": "127.0.0.1:0",
            "partition": "default",
            "instance_id": "trapd-test-01",
            "state_dir": state_dir.to_string_lossy(),
            "nats": {
                "url": "nats://192.0.2.20:4222",
                "stream": "SNMP_TRAPS"
            }
        })
        .to_string()
        .into_bytes()
    }

    #[tokio::test]
    async fn info_and_lifecycle_health_transitions() {
        let state_dir = tempfile::tempdir().unwrap();
        let addon = TrapdAddon::default();

        let info = addon.info().await.unwrap();
        assert_eq!(info.id, "trapd");
        assert_eq!(info.version, ADDON_VERSION);
        assert_eq!(info.capabilities, vec!["trapd:v1".to_owned()]);

        let initial = addon.health().await.unwrap();
        assert_eq!(initial.status, HealthStatus::Degraded);
        assert_eq!(initial.degradation_reason, "awaiting configuration");

        let cfg = valid_config(state_dir.path());
        let first = addon.configure(&cfg).await.unwrap();
        assert!(first.accepted, "unexpected error: {}", first.error);
        assert_eq!(first.config_hash, canonical_config_hash(&cfg));

        let healthy = addon.health().await.unwrap();
        assert_eq!(healthy.status, HealthStatus::Healthy);
        assert_eq!(
            healthy.details.get("listen_addr").map(String::as_str),
            Some("127.0.0.1:0")
        );
        assert_eq!(
            healthy.details.get("partition").map(String::as_str),
            Some("default")
        );
        assert_eq!(
            healthy.details.get("nats_stream").map(String::as_str),
            Some("SNMP_TRAPS")
        );
        assert_eq!(
            healthy.details.get("instance_id").map(String::as_str),
            Some("trapd-test-01")
        );
        assert_eq!(
            healthy.details.get("config_hash").map(String::as_str),
            Some(first.config_hash.as_str())
        );

        // Re-applying equivalent JSON with reordered keys and _serviceradar
        // envelope is an idempotent no-op.
        let reordered = serde_json::json!({
            "_serviceradar": { "credentials": [{ "id": "cred-1" }] },
            "nats": { "stream": "SNMP_TRAPS", "url": "nats://192.0.2.20:4222" },
            "state_dir": state_dir.path().to_string_lossy(),
            "instance_id": "trapd-test-01",
            "partition": "default",
            "listen_addr": "127.0.0.1:0"
        })
        .to_string()
        .into_bytes();
        let second = addon.configure(&reordered).await.unwrap();
        assert!(second.accepted);
        assert_eq!(second.config_hash, first.config_hash);

        // Bad config is rejected and leaves the running receiver healthy.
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
    async fn health_reports_degraded_when_trapd_exits_with_error() {
        let addon = TrapdAddon::default();
        let exit_state = Arc::new(Mutex::new(ExitState::Exited(Err(
            "synthetic socket failure".to_owned(),
        ))));
        let (shutdown_tx, _) = watch::channel(false);
        *addon.lock_state() = Some(ActiveRuntime {
            config_hash: "abc123".to_owned(),
            listen_addr: "192.0.2.10:1162".to_owned(),
            partition: "default".to_owned(),
            nats_stream: "SNMP_TRAPS".to_owned(),
            instance_id: "trapd-edge-01".to_owned(),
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
                .contains("synthetic socket failure")
        );
        assert_eq!(
            health.details.get("listen_addr").map(String::as_str),
            Some("192.0.2.10:1162")
        );
    }
}
