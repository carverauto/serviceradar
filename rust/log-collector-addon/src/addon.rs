// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! [`addon_sdk::Addon`] implementation supervising an embedded
//! [`serviceradar_log_collector::run_with_shutdown`] instance.

use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex, MutexGuard, mpsc},
    thread,
    time::Duration,
};

use addon_sdk::{Addon, ConfigureResult, Health, HealthStatus, Info};
use async_trait::async_trait;
use serviceradar_log_collector::config::Config as CollectorConfig;
use sha2::{Digest as _, Sha256};
use tempfile::TempDir;
use tokio::sync::watch;
use tracing::{debug, error, info, warn};

use crate::config::{ADDON_CAPABILITY, ADDON_ID, ADDON_VERSION, parse_and_prepare};

const SHUTDOWN_JOIN_TIMEOUT: Duration = Duration::from_secs(10);

enum ExitState {
    Running,
    Exited(Result<(), String>),
}

struct ActiveRuntime {
    config_hash: String,
    flowgger_enabled: bool,
    otel_enabled: bool,
    rules_enabled: bool,
    health_listen_addr: String,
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
        collector_config: CollectorConfig,
        tls_dir: Option<TempDir>,
    ) -> anyhow::Result<Self> {
        let flowgger_enabled = collector_config.flowgger.enabled;
        let otel_enabled = collector_config.otel.enabled;
        let rules_enabled = collector_config.rules.is_some();
        let health_listen_addr = collector_config.health.listen_addr.clone();

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let (done_tx, done_rx) = mpsc::channel::<()>();
        let exit_state = Arc::new(Mutex::new(ExitState::Running));
        let exit_slot = Arc::clone(&exit_state);

        let join = thread::Builder::new()
            .name("log-collector-addon".to_owned())
            .spawn(move || {
                let outcome = match tokio::runtime::Builder::new_multi_thread()
                    .enable_all()
                    .build()
                {
                    Ok(rt) => {
                        let result = rt
                            .block_on(serviceradar_log_collector::run_with_shutdown(
                                collector_config,
                                shutdown_rx,
                            ))
                            .map_err(|err| format!("{err:#}"));
                        // Flowgger owns blocking OS listener threads without a
                        // cancellation channel; avoid stalling runtime teardown
                        // indefinitely after run_with_shutdown has stopped async tasks.
                        rt.shutdown_background();
                        result
                    }
                    Err(err) => Err(format!("failed to build tokio runtime: {err}")),
                };
                if let Err(err) = &outcome {
                    error!(error = %err, "log-collector runtime exited with error");
                }
                if let Ok(mut guard) = exit_slot.lock() {
                    *guard = ExitState::Exited(outcome);
                }
                let _ = done_tx.send(());
            })?;

        Ok(Self {
            config_hash,
            flowgger_enabled,
            otel_enabled,
            rules_enabled,
            health_listen_addr,
            stop_timeout: SHUTDOWN_JOIN_TIMEOUT,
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
        details.insert(
            "flowgger_enabled".to_owned(),
            self.flowgger_enabled.to_string(),
        );
        details.insert("otel_enabled".to_owned(), self.otel_enabled.to_string());
        details.insert("rules_enabled".to_owned(), self.rules_enabled.to_string());
        details.insert(
            "health_listen_addr".to_owned(),
            self.health_listen_addr.clone(),
        );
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
                        timeout_secs = self.stop_timeout.as_secs(),
                        "log-collector runtime did not stop before bounded join timeout"
                    );
                }
            }
        }
    }
}

/// Native add-on wrapper owning at most one active log collector runtime.
#[derive(Default)]
pub struct LogCollectorAddon {
    reconfigure_lock: tokio::sync::Mutex<()>,
    state: Mutex<Option<ActiveRuntime>>,
}

impl LogCollectorAddon {
    fn lock_state(&self) -> MutexGuard<'_, Option<ActiveRuntime>> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

fn canonicalize_json(value: serde_json::Value) -> serde_json::Value {
    match value {
        serde_json::Value::Object(map) => {
            let mut sorted: BTreeMap<String, serde_json::Value> = BTreeMap::new();
            for (k, v) in map {
                sorted.insert(k, canonicalize_json(v));
            }
            let mut out = serde_json::Map::with_capacity(sorted.len());
            for (k, v) in sorted {
                out.insert(k, v);
            }
            serde_json::Value::Object(out)
        }
        serde_json::Value::Array(items) => {
            serde_json::Value::Array(items.into_iter().map(canonicalize_json).collect())
        }
        other => other,
    }
}

/// Computes a canonical SHA-256 hash of `config_json` ignoring the
/// agent-injected top-level `_serviceradar` envelope and JSON key ordering.
/// Falls back to hashing raw bytes when the input is not valid JSON.
pub fn canonical_config_hash(config_json: &[u8]) -> String {
    let bytes = match serde_json::from_slice::<serde_json::Value>(config_json.trim_ascii()) {
        Ok(mut value) => {
            if let Some(obj) = value.as_object_mut() {
                obj.remove("_serviceradar");
            }
            let canonical = canonicalize_json(value);
            serde_json::to_vec(&canonical).unwrap_or_else(|_| config_json.to_vec())
        }
        Err(_) => config_json.to_vec(),
    };
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hex::encode(hasher.finalize())
}

fn reject(config_hash: String, error: impl Into<String>) -> ConfigureResult {
    let error = error.into();
    warn!(error = %error, "rejecting log-collector add-on configuration");
    ConfigureResult {
        config_hash,
        accepted: false,
        error,
    }
}

#[async_trait]
impl Addon for LogCollectorAddon {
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
        // touching the running collector so a bad config never interrupts logs.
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
            info!("stopping previous log-collector runtime for reconfigure");
            let _ = tokio::task::spawn_blocking(move || old.stop()).await;
        }

        info!(
            flowgger_enabled = prepared.collector_config.flowgger.enabled,
            otel_enabled = prepared.collector_config.otel.enabled,
            rules_enabled = prepared.collector_config.rules.is_some(),
            health_listen_addr = %prepared.collector_config.health.listen_addr,
            "starting log-collector runtime"
        );

        match ActiveRuntime::spawn(hash.clone(), prepared.collector_config, prepared.tls_dir) {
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
                format!("failed to start log-collector runtime: {err:#}"),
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
                degradation_reason: "log-collector exited unexpectedly".to_owned(),
                details: runtime.details("failed"),
            }),
            ExitState::Exited(Err(err)) => Ok(Health {
                status: HealthStatus::Degraded,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: format!("log-collector exited: {err}"),
                details: runtime.details("failed"),
            }),
        }
    }

    async fn shutdown(&self) -> anyhow::Result<()> {
        let _guard = self.reconfigure_lock.lock().await;
        let active = self.lock_state().take();
        if let Some(runtime) = active {
            info!("shutting down log-collector runtime");
            let _ = tokio::task::spawn_blocking(move || runtime.stop()).await;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid_config(health_addr: &str, config_file: &str) -> Vec<u8> {
        serde_json::json!({
            "flowgger": {
                "enabled": false,
                "config_file": config_file
            },
            "otel": {
                "enabled": true,
                "config_file": config_file
            },
            "health": {
                "listen_addr": health_addr
            },
            "nats": {
                "url": "nats://192.0.2.10:4222"
            }
        })
        .to_string()
        .into_bytes()
    }

    #[test]
    fn canonical_hash_ignores_serviceradar_envelope_and_key_order() {
        let a = br#"{"nats":{"url":"nats://192.0.2.10:4222"},"otel":{"enabled":true},"_serviceradar":{"token":"one"}}"#;
        let b = br#"{"otel":{"enabled":true},"nats":{"url":"nats://192.0.2.10:4222"},"_serviceradar":{"token":"two"}}"#;
        let c = br#"{"nats":{"url":"nats://198.51.100.10:4222"},"otel":{"enabled":true}}"#;
        assert_eq!(canonical_config_hash(a), canonical_config_hash(b));
        assert_ne!(canonical_config_hash(a), canonical_config_hash(c));
    }

    #[tokio::test]
    async fn info_and_lifecycle_health_transitions() {
        let addon = LogCollectorAddon::default();

        let info = addon.info().await.unwrap();
        assert_eq!(info.id, "log-collector");
        assert_eq!(info.version, ADDON_VERSION);
        assert_eq!(info.capabilities, vec!["log-collector:v1".to_owned()]);

        let initial = addon.health().await.unwrap();
        assert_eq!(initial.status, HealthStatus::Degraded);
        assert_eq!(initial.degradation_reason, "awaiting configuration");
        assert_eq!(
            initial.details.get("state").map(String::as_str),
            Some("unconfigured")
        );

        let dir = tempfile::tempdir().unwrap();
        let otel_cfg = dir.path().join("otel.toml");
        std::fs::write(
            &otel_cfg,
            "[server]\nbind_address = \"127.0.0.1\"\nport = 0\n[server.http]\nenabled = false\n",
        )
        .unwrap();

        let cfg = valid_config("127.0.0.1:0", otel_cfg.to_str().unwrap());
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
            healthy.details.get("flowgger_enabled").map(String::as_str),
            Some("false")
        );
        assert_eq!(
            healthy.details.get("otel_enabled").map(String::as_str),
            Some("true")
        );
        assert_eq!(
            healthy.details.get("config_hash").map(String::as_str),
            Some(first.config_hash.as_str())
        );

        // Re-applying semantically equivalent JSON with _serviceradar envelope is a no-op.
        let with_envelope = serde_json::json!({
            "_serviceradar": { "credentials": ["synthetic"] },
            "nats": { "url": "nats://192.0.2.10:4222" },
            "health": { "listen_addr": "127.0.0.1:0" },
            "otel": { "config_file": otel_cfg.to_str().unwrap(), "enabled": true },
            "flowgger": { "config_file": otel_cfg.to_str().unwrap(), "enabled": false }
        })
        .to_string()
        .into_bytes();
        let second = addon.configure(&with_envelope).await.unwrap();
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
    async fn health_reports_degraded_failed_without_leaking_secrets() {
        let addon = LogCollectorAddon::default();
        let exit_state = Arc::new(Mutex::new(ExitState::Exited(Err(
            "synthetic listener failure".to_owned(),
        ))));
        let (shutdown_tx, _) = watch::channel(false);
        *addon.lock_state() = Some(ActiveRuntime {
            config_hash: "deadbeef".to_owned(),
            flowgger_enabled: true,
            otel_enabled: true,
            rules_enabled: false,
            health_listen_addr: "127.0.0.1:50044".to_owned(),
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
                .contains("synthetic listener failure")
        );
        assert!(!health.details.contains_key("nats_url"));
        assert!(!health.details.contains_key("tls"));
    }
}
