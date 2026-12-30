// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! [`addon_sdk::Addon`] implementation supervising an embedded
//! [`serviceradar_bmp_collector::run_with_shutdown`] task.

use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex, MutexGuard},
    time::Duration,
};

use addon_sdk::{Addon, ConfigureResult, Health, HealthStatus, Info};
use async_trait::async_trait;
use serviceradar_bmp_collector::Config;
use tempfile::TempDir;
use tokio::{sync::watch, task::JoinHandle};
use tracing::{debug, error, info, warn};

use crate::config::{
    ADDON_CAPABILITY, ADDON_ID, ADDON_VERSION, canonical_config_hash, parse_and_prepare,
};

const SHUTDOWN_JOIN_TIMEOUT: Duration = Duration::from_secs(10);

enum ExitState {
    Running,
    Exited(Result<(), String>),
}

struct ActiveRuntime {
    config_hash: String,
    listen_addr: String,
    metrics_addr: String,
    stream_name: String,
    subject_prefix: String,
    shutdown_tx: watch::Sender<bool>,
    task: Option<JoinHandle<()>>,
    exit_state: Arc<Mutex<ExitState>>,
    // Keeps materialized 0600 PEM files alive while the collector runs.
    _tls_dir: Option<TempDir>,
}

impl ActiveRuntime {
    fn spawn(config_hash: String, config: Config, tls_dir: Option<TempDir>) -> Self {
        let listen_addr = config.listen_addr.clone();
        let metrics_addr = config.metrics_addr.clone();
        let stream_name = config.stream_name.clone();
        let subject_prefix = config.subject_prefix.clone();

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let exit_state = Arc::new(Mutex::new(ExitState::Running));
        let exit_slot = Arc::clone(&exit_state);

        let task = tokio::spawn(async move {
            let outcome = serviceradar_bmp_collector::run_with_shutdown(config, shutdown_rx)
                .await
                .map_err(|err| format!("{err:#}"));
            if let Err(err) = &outcome {
                error!(error = %err, "BMP collector exited with error");
            }
            if let Ok(mut guard) = exit_slot.lock() {
                *guard = ExitState::Exited(outcome);
            }
        });

        Self {
            config_hash,
            listen_addr,
            metrics_addr,
            stream_name,
            subject_prefix,
            shutdown_tx,
            task: Some(task),
            exit_state,
            _tls_dir: tls_dir,
        }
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
        details.insert("listen_addr".to_owned(), self.listen_addr.clone());
        details.insert("metrics_addr".to_owned(), self.metrics_addr.clone());
        details.insert("stream_name".to_owned(), self.stream_name.clone());
        details.insert("subject_prefix".to_owned(), self.subject_prefix.clone());
        details.insert("config_hash".to_owned(), self.config_hash.clone());
        details
    }

    async fn stop(mut self) {
        let _ = self.shutdown_tx.send(true);
        if let Some(mut task) = self.task.take()
            && tokio::time::timeout(SHUTDOWN_JOIN_TIMEOUT, &mut task)
                .await
                .is_err()
        {
            warn!(
                listen_addr = %self.listen_addr,
                timeout_secs = SHUTDOWN_JOIN_TIMEOUT.as_secs(),
                "BMP collector did not stop before bounded join timeout; aborting task"
            );
            task.abort();
            let _ = task.await;
        }
    }
}

/// Native add-on wrapper owning at most one active BMP collector runtime.
#[derive(Default)]
pub struct BmpCollectorAddon {
    reconfigure_lock: tokio::sync::Mutex<()>,
    state: Mutex<Option<ActiveRuntime>>,
}

impl BmpCollectorAddon {
    fn lock_state(&self) -> MutexGuard<'_, Option<ActiveRuntime>> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

fn reject(config_hash: String, error: impl Into<String>) -> ConfigureResult {
    let error = error.into();
    warn!(error = %error, "rejecting BMP collector add-on configuration");
    ConfigureResult {
        config_hash,
        accepted: false,
        error,
    }
}

#[async_trait]
impl Addon for BmpCollectorAddon {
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
        // touching the running collector so a bad config never drops sessions.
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
                listen_addr = %old.listen_addr,
                "stopping previous BMP collector for reconfigure"
            );
            old.stop().await;
        }

        info!(
            listen_addr = %prepared.config.listen_addr,
            metrics_addr = %prepared.config.metrics_addr,
            stream_name = %prepared.config.stream_name,
            "starting BMP collector"
        );

        let runtime = ActiveRuntime::spawn(hash.clone(), prepared.config, prepared.tls_dir);
        *self.lock_state() = Some(runtime);

        Ok(ConfigureResult {
            config_hash: hash,
            accepted: true,
            error: String::new(),
        })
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
                degradation_reason: "BMP collector exited unexpectedly".to_owned(),
                details: runtime.details("failed"),
            }),
            ExitState::Exited(Err(err)) => Ok(Health {
                status: HealthStatus::Degraded,
                version: ADDON_VERSION.to_owned(),
                degradation_reason: format!("BMP collector exited: {err}"),
                details: runtime.details("failed"),
            }),
        }
    }

    async fn shutdown(&self) -> anyhow::Result<()> {
        let _guard = self.reconfigure_lock.lock().await;
        let active = self.lock_state().take();
        if let Some(runtime) = active {
            info!(
                listen_addr = %runtime.listen_addr,
                "shutting down BMP collector"
            );
            runtime.stop().await;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        net::SocketAddr,
        process::{Child, Command, Stdio},
    };

    fn free_addr() -> SocketAddr {
        std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
    }

    struct NatsBroker {
        child: Child,
        addr: SocketAddr,
        _dir: TempDir,
    }

    impl NatsBroker {
        fn start() -> Self {
            let bin = std::env::var("NATS_SERVER_BIN")
                .expect("NATS_SERVER_BIN must point to nats-server");
            let addr = free_addr();
            let dir = tempfile::tempdir().unwrap();
            let child = Command::new(bin)
                .args([
                    "-a",
                    &addr.ip().to_string(),
                    "-p",
                    &addr.port().to_string(),
                    "-js",
                    "-sd",
                    dir.path().to_str().unwrap(),
                ])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .expect("spawn nats-server");
            let broker = Self {
                child,
                addr,
                _dir: dir,
            };
            for _ in 0..100 {
                if std::net::TcpStream::connect(addr).is_ok() {
                    return broker;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            panic!("nats-server did not listen on {addr}");
        }
    }

    impl Drop for NatsBroker {
        fn drop(&mut self) {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }

    #[tokio::test]
    async fn info_and_lifecycle_health_transitions_against_real_nats() {
        let broker = NatsBroker::start();
        let listen_addr = free_addr();
        let metrics_addr = free_addr();
        let addon = BmpCollectorAddon::default();

        let info = addon.info().await.unwrap();
        assert_eq!(info.id, "bmp-collector");
        assert_eq!(info.version, ADDON_VERSION);
        assert_eq!(info.capabilities, vec!["bmp-collector:v1".to_owned()]);

        let initial = addon.health().await.unwrap();
        assert_eq!(initial.status, HealthStatus::Degraded);
        assert_eq!(initial.degradation_reason, "awaiting configuration");
        assert_eq!(
            initial.details.get("state").map(String::as_str),
            Some("unconfigured")
        );

        let cfg = serde_json::json!({
            "listen_addr": listen_addr.to_string(),
            "metrics_addr": metrics_addr.to_string(),
            "nats": {
                "url": format!("nats://{}", broker.addr),
                "tls_required": false
            }
        })
        .to_string()
        .into_bytes();

        let first = addon.configure(&cfg).await.unwrap();
        assert!(first.accepted, "unexpected error: {}", first.error);
        assert_eq!(first.config_hash, canonical_config_hash(&cfg));

        // Wait until the BMP listener actually binds.
        tokio::time::timeout(Duration::from_secs(5), async {
            while std::net::TcpStream::connect(listen_addr).is_err() {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("bmp listener should bind");

        let healthy = addon.health().await.unwrap();
        assert_eq!(healthy.status, HealthStatus::Healthy);
        assert_eq!(
            healthy.details.get("state").map(String::as_str),
            Some("running")
        );
        assert_eq!(
            healthy.details.get("listen_addr").map(String::as_str),
            Some(listen_addr.to_string().as_str())
        );
        assert_eq!(
            healthy.details.get("config_hash").map(String::as_str),
            Some(first.config_hash.as_str())
        );
        // Zero secret leaks: NATS URL / creds / TLS material never appear in details.
        for key in healthy.details.keys() {
            assert!(!key.contains("nats") && !key.contains("pem") && !key.contains("key"));
        }

        // Semantically identical JSON with reordered keys/whitespace is a no-op.
        let reordered = format!(
            "{{ \"nats\": {{ \"tls_required\": false, \"url\": \"nats://{}\" }}, \"metrics_addr\": \"{metrics_addr}\", \"listen_addr\": \"{listen_addr}\" }}",
            broker.addr
        );
        let second = addon.configure(reordered.as_bytes()).await.unwrap();
        assert!(second.accepted);
        assert_eq!(second.config_hash, first.config_hash);

        // Bad config is rejected and leaves the running collector healthy.
        let bad = addon.configure(b"{not valid json").await.unwrap();
        assert!(!bad.accepted);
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
    async fn health_reports_failed_when_runtime_exits_with_error() {
        let addon = BmpCollectorAddon::default();
        let exit_state = Arc::new(Mutex::new(ExitState::Exited(Err(
            "synthetic bind failure".to_owned()
        ))));
        let (shutdown_tx, _) = watch::channel(false);
        *addon.lock_state() = Some(ActiveRuntime {
            config_hash: "abc123".to_owned(),
            listen_addr: "192.0.2.10:11019".to_owned(),
            metrics_addr: "127.0.0.1:9092".to_owned(),
            stream_name: "ARANCINI_CAUSAL".to_owned(),
            subject_prefix: "arancini.updates".to_owned(),
            shutdown_tx,
            task: None,
            exit_state,
            _tls_dir: None,
        });

        let health = addon.health().await.unwrap();
        assert_eq!(health.status, HealthStatus::Degraded);
        assert_eq!(
            health.details.get("state").map(String::as_str),
            Some("failed")
        );
        assert!(health.degradation_reason.contains("synthetic bind failure"));
    }
}
