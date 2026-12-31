/*
 * Copyright 2025 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

use anyhow::Result;
use clap::Parser;
use config_bootstrap::{Bootstrap, BootstrapOptions, ConfigFormat};
use env_logger::Env;
use log::info;
use serviceradar_trapd::{Config, ensure_rustls_provider_installed, run_with_shutdown};
use tokio::sync::watch;

#[derive(Parser, Debug)]
#[command(name = "serviceradar-trapd")]
#[command(about = "ServiceRadar SNMP Trap Receiver", long_about = None)]
struct Cli {
    /// Path to configuration file
    #[arg(short, long, env = "TRAPD_CONFIG")]
    config: Option<String>,
}

#[tokio::main]
async fn main() -> Result<()> {
    ensure_rustls_provider_installed();
    env_logger::Builder::from_env(Env::default().default_filter_or("info")).init();

    let cli = Cli::parse();
    let config_path = resolve_config_path(
        cli.config.as_deref(),
        std::env::var("CONFIG_PATH").ok().as_deref(),
    );
    config_bootstrap::wait_for_nats_if_configured().await?;
    let pinned_path = config_bootstrap::pinned_path_from_env();
    let mut bootstrap = Bootstrap::new(BootstrapOptions {
        service_name: "trapd".to_string(),
        config_path: config_path.clone(),
        format: ConfigFormat::Json,
        pinned_path: pinned_path.clone(),
    })
    .await?;
    let mut cfg: Config = bootstrap.load().await?;
    cfg.apply_env_overrides()?;
    cfg.validate()?;

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    tokio::spawn(async move {
        wait_for_shutdown_signal().await;
        info!("shutdown signal received; sealing open batches and flushing spool");
        let _ = shutdown_tx.send(true);
    });

    run_with_shutdown(cfg, shutdown_rx).await
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut term = signal(SignalKind::terminate()).ok();
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = async {
                if let Some(ref mut sigterm) = term {
                    let _ = sigterm.recv().await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

fn resolve_config_path(cli_config: Option<&str>, env_config: Option<&str>) -> String {
    cli_config
        .filter(|value| !value.trim().is_empty())
        .or_else(|| env_config.filter(|value| !value.trim().is_empty()))
        .unwrap_or("/etc/serviceradar/trapd.json")
        .to_string()
}

#[cfg(test)]
mod config_path_tests {
    use super::resolve_config_path;

    #[test]
    fn resolves_config_path() {
        assert_eq!(
            resolve_config_path(Some("/cli/trapd.json"), Some("/env/trapd.json")),
            "/cli/trapd.json"
        );
        assert_eq!(
            resolve_config_path(None, Some("/env/trapd.json")),
            "/env/trapd.json"
        );
        assert_eq!(
            resolve_config_path(None, None),
            "/etc/serviceradar/trapd.json"
        );
    }
}
