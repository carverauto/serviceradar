// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! [`addon_sdk::Addon`] implementation supervising an embedded flow collector
//! runtime via [`serviceradar_flow_collector::run_with_shutdown_and_drain`].

use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex, MutexGuard, mpsc},
    thread,
    time::Duration,
};

use addon_sdk::{Addon, ConfigureResult, Health, HealthStatus, Info};
use async_trait::async_trait;
use serviceradar_flow_collector::{Config, run_with_shutdown_and_drain};
use tempfile::TempDir;
use tokio::sync::watch;
use tracing::{debug, error, info, warn};

use crate::config::{
    ADDON_CAPABILITY, ADDON_ID, ADDON_VERSION, canonical_config_hash, parse_and_prepare,
};

const SHUTDOWN_DRAIN_TIMEOUT: Duration = Duration::from_secs(10);
const SHUTDOWN_JOIN_GRACE: Duration = Duration::from_secs(5);

enum ExitState {
    Running,
    Exited(Result<(), String>),
}

struct ActiveRuntime {
    config_hash: String,
    stream_name: String,
    partition: String,
    listener_count: usize,
    stop_timeout: Duration,
    shutdown_tx: watch::Sender<bool>,
    done_rx: Option<mpsc::Receiver<()>>,
    join: Option<thread::JoinHandle<()>>,
    exit_state: Arc<Mutex<ExitState>>,
    // Keeps materialized 0600 PEM files alive while the collector runs.
    _tls_dir: Option<TempDir>,
}

impl ActiveRuntime {
    fn spawn(
        config_hash: String,
        collector_config: Config,
        tls_dir: Option<TempDir>,
    ) -> anyhow::Result<Self> {
        let stream_name = collector_config.stream_name.clone();
        let partition = collector_config.partition.clone();
        let listener_count = collector_config.listeners.len();
        let stop_timeout = SHUTDOWN_DRAIN_TIMEOUT.saturating_add(SHUTDOWN_JOIN_GRACE);

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let (done_tx, done_rx) = mpsc::channel::<()>();
        let exit_state = Arc::new(Mutex::new(ExitState::Running));
        let exit_slot = Arc::clone(&exit_state);

        let join = thread::Builder::new()
            .name("flow-collector-addon-runtime".to_owned())
            .spawn(move || {
                let outcome = match tokio::runtime::Builder::new_multi_thread()
                    .enable_all()
                    .build()
                {
                    Ok(rt) => rt
                        .block_on(run_with_shutdown_and_drain(
                            collector_config,
                            shutdown_rx,
                            SHUTDOWN_DRAIN_TIMEOUT,
                        ))
                        .map_err(|err| format!("{err:#}")),
                    Err(err) => Err(format!("build tokio runtime: {err}")),
                };
                if let Err(err) = &outcome {
                    error!(error = %err, "flow collector runtime exited with error");
                }
                if let Ok(mut guard) = exit_slot.lock() {
                    *guard = ExitState::Exited(outcome);
                }
                let _ = done_tx.send(());
            })?;

        Ok(Self {
            config_hash,
            stream_name,
            partition,
            listener_count,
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

    fn details(&self, state: &str) -> BTreeMap<String, String> {
        let mut details = BTreeMap::new();
        details.insert("state".to_owned(), state.to_owned());
        details.insert("stream_name".to_owned(), self.stream_name.clone());
        details.insert("partition".to_owned(), self.partition.clone());
        details.insert("listeners".to_owned(), self.listener_count.to_string());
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
                        stream_name = %self.stream_name,
                        timeout_secs = self.stop_timeout.as_secs(),
                        "flow collector runtime did not stop before bounded join timeout"
                    );
                }
            }
        }
    }
}

/// Native add-on wrapper owning at most one active flow collector runtime.
#[derive(Default)]
pub struct FlowCollectorAddon {
    reconfigure_lock: tokio::sync::Mutex<()>,
    state: Mutex<Option<ActiveRuntime>>,
}

impl FlowCollectorAddon {
    fn lock_state(&self) -> MutexGuard<'_, Option<ActiveRuntime>> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

fn reject(config_hash: String, error: impl Into<String>) -> ConfigureResult {
    let error = error.into();
    warn!(error = %error, "rejecting flow-collector add-on configuration");
    ConfigureResult {
        config_hash,
        accepted: false,
        error,
    }
}

#[async_trait]
impl Addon for FlowCollectorAddon {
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
        // touching the running collector so a bad config never drops ingestion.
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
                debug!(config_hash = %hash, "configuration unchanged; keeping running collector");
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
                stream_name = %old.stream_name,
                "stopping previous flow collector runtime for reconfigure"
            );
            let _ = tokio::task::spawn_blocking(move || old.stop()).await;
        }

        info!(
            stream_name = %prepared.config.stream_name,
            partition = %prepared.config.partition,
            listeners = prepared.config.listeners.len(),
            "starting flow collector runtime"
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
            Err(err) => Ok(reject(
                hash,
                format!("failed to start flow collector runtime: {err:#}"),
            )),
        }
    }

    async fn health(&self) -> anyhow::Result<Health> {
        let state = self.lock_state();
        let Some(runtime) = state.as_ref() else {
            let mut details = BTreeMap::new();
            details.insert("state".to_owned(), "unconfigured".to_owned());
            return Ok(Health {
                status: HealthStatus::Degraded,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: "awaiting configuration".to_owned(),
                details,
            });
        };

        let exit = runtime
            .exit_state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        match &*exit {
            ExitState::Running => Ok(Health {
                status: HealthStatus::Healthy,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: String::new(),
                details: runtime.details("running"),
            }),
            ExitState::Exited(Ok(())) => Ok(Health {
                status: HealthStatus::Degraded,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: "flow collector exited unexpectedly".to_owned(),
                details: runtime.details("failed"),
            }),
            ExitState::Exited(Err(err)) => Ok(Health {
                status: HealthStatus::Degraded,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: format!("flow collector exited: {err}"),
                details: runtime.details("failed"),
            }),
        }
    }

    async fn shutdown(&self) -> anyhow::Result<()> {
        let _guard = self.reconfigure_lock.lock().await;
        let active = self.lock_state().take();
        if let Some(runtime) = active {
            info!(
                stream_name = %runtime.stream_name,
                "shutting down flow collector runtime"
            );
            let _ = tokio::task::spawn_blocking(move || runtime.stop()).await;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid_config(stream_name: &str) -> Vec<u8> {
        let temp_ready = std::env::temp_dir().join(format!(
            "flow-collector-addon-test-{}-{stream_name}.ready",
            std::process::id()
        ));
        serde_json::json!({
            "stream_name": stream_name,
            "partition": "default",
            "ready_state_path": temp_ready.to_string_lossy(),
            "nats": {
                "url": "nats://192.0.2.10:4222"
            },
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "127.0.0.1:0",
                    "subject": "flows.raw.sflow"
                }
            ]
        })
        .to_string()
        .into_bytes()
    }

    #[tokio::test]
    async fn info_and_lifecycle_health_transitions() {
        let addon = FlowCollectorAddon::default();

        let info = addon.info().await.unwrap();
        assert_eq!(info.id, "flow-collector");
        assert_eq!(info.version, ADDON_VERSION);
        assert_eq!(info.capabilities, vec!["flow-collector:v1".to_owned()]);

        let initial = addon.health().await.unwrap();
        assert_eq!(initial.status, HealthStatus::Degraded);
        assert_eq!(initial.degradation_reason, "awaiting configuration");
        assert_eq!(
            initial.details.get("state").map(String::as_str),
            Some("unconfigured")
        );

        let cfg = valid_config("flows");
        let first = addon.configure(&cfg).await.unwrap();
        assert!(first.accepted, "unexpected error: {}", first.error);
        assert_eq!(first.config_hash, canonical_config_hash(&cfg));

        let healthy = addon.health().await.unwrap();
        assert_eq!(healthy.status, HealthStatus::Healthy);
        assert_eq!(
            healthy.details.get("state").map(String::as_str),
            Some("running")
        );
        assert_eq!(
            healthy.details.get("stream_name").map(String::as_str),
            Some("flows")
        );
        assert_eq!(
            healthy.details.get("partition").map(String::as_str),
            Some("default")
        );
        assert_eq!(
            healthy.details.get("listeners").map(String::as_str),
            Some("1")
        );
        assert_eq!(
            healthy.details.get("config_hash").map(String::as_str),
            Some(first.config_hash.as_str())
        );

        // Re-applying equivalent JSON with different key ordering is an idempotent no-op.
        let mut parsed: serde_json::Value = serde_json::from_slice(&cfg).unwrap();
        parsed["_serviceradar"] = serde_json::json!({"epoch": 2});
        let reordered = parsed.to_string().into_bytes();
        let second = addon.configure(&reordered).await.unwrap();
        assert!(second.accepted);
        assert_eq!(second.config_hash, first.config_hash);

        // Bad config is rejected and leaves the running collector healthy.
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
        assert_eq!(
            stopped.details.get("state").map(String::as_str),
            Some("unconfigured")
        );
    }

    #[tokio::test]
    async fn health_reports_failed_when_runtime_exits_with_error_without_secret_leaks() {
        let addon = FlowCollectorAddon::default();
        let exit_state = Arc::new(Mutex::new(ExitState::Exited(Err(
            "synthetic stream failure".to_owned(),
        ))));
        let (shutdown_tx, _) = watch::channel(false);
        *addon.lock_state() = Some(ActiveRuntime {
            config_hash: "abc123".to_owned(),
            stream_name: "flows".to_owned(),
            partition: "default".to_owned(),
            listener_count: 2,
            stop_timeout: Duration::from_secs(1),
            shutdown_tx,
            done_rx: None,
            join: None,
            exit_state,
            _tls_dir: None,
        });

        let health = addon.health().await.unwrap();
        assert_eq!(health.status, HealthStatus::Degraded);
        assert_eq!(
            health.details.get("state").map(String::as_str),
            Some("failed")
        );
        assert!(
            health
                .degradation_reason
                .contains("synthetic stream failure")
        );
        assert_eq!(
            health.details.get("stream_name").map(String::as_str),
            Some("flows")
        );
        assert!(!health.details.contains_key("nats_url"));
        assert!(!health.details.contains_key("key_pem"));
    }
}
