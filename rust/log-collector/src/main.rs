#[cfg(feature = "syslog")]
use anyhow::Context;
use anyhow::Result;
use clap::{Arg, Command};
use config_bootstrap::{Bootstrap, BootstrapOptions, ConfigFormat};
use log::info;
use std::io::{Write, stderr};
use tokio::sync::watch;

#[cfg(all(test, feature = "otel"))]
use serviceradar_log_collector::otel_pipeline::OtelEnvOverrides;
#[cfg(feature = "otel")]
use serviceradar_log_collector::otel_pipeline::resolve_active_otel_overrides;
#[cfg(test)]
use serviceradar_log_collector::unexpected_pipeline_exit;
use serviceradar_log_collector::{
    RuntimeOptions, config, ensure_rustls_provider_installed, run_with_options,
};

const VERSION: &str = env!("CARGO_PKG_VERSION");

#[tokio::main]
async fn main() {
    ensure_rustls_provider_installed();
    let _ = env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info"))
        .format(|buf, record| {
            writeln!(
                buf,
                "{} {} {}",
                buf.timestamp_seconds(),
                record.level(),
                record.args()
            )
        })
        .try_init();

    if let Err(err) = run().await {
        let _ = writeln!(stderr(), "serviceradar-log-collector error: {err:#}");
        std::process::exit(1);
    }
}

async fn run() -> Result<()> {
    let matches = Command::new("serviceradar-log-collector")
        .version(VERSION)
        .about("Unified log collector for ServiceRadar (syslog + OpenTelemetry)")
        .arg(
            Arg::new("config_file")
                .short('c')
                .long("config")
                .help("Path to the log-collector config file")
                .value_name("FILE"),
        )
        .get_matches();

    let env_config_path = std::env::var("CONFIG_PATH").ok();
    let config_file = resolve_config_path(
        matches.get_one::<String>("config_file").map(String::as_str),
        env_config_path.as_deref(),
    );

    let collector_overrides = CollectorEnvOverrides::from_env(non_empty_env);
    #[cfg(feature = "syslog")]
    let flowgger_overrides = FlowggerEnvOverrides::from_env();

    config_bootstrap::wait_for_nats_if_configured().await?;

    let pinned_path = config_bootstrap::pinned_path_from_env();
    let mut bootstrap = Bootstrap::new(BootstrapOptions {
        service_name: "log-collector".to_string(),
        config_path: config_file,
        format: ConfigFormat::Toml,
        pinned_path,
    })
    .await?;

    let cfg: config::Config = bootstrap
        .load_with(|cfg: &mut config::Config| collector_overrides.apply(cfg))
        .await?;

    info!(
        "serviceradar-log-collector v{VERSION} starting (flowgger={}, otel={})",
        cfg.flowgger.enabled, cfg.otel.enabled
    );

    #[cfg(feature = "otel")]
    let otel_overrides = resolve_active_otel_overrides(cfg.otel.enabled, non_empty_env)?;

    #[cfg(feature = "syslog")]
    let flowgger_config = if cfg.flowgger.enabled {
        Some(
            load_flowgger_config(
                &cfg.flowgger.config_file,
                &flowgger_overrides,
                config_bootstrap::pinned_path_from_env(),
            )
            .await?,
        )
    } else {
        None
    };

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    tokio::spawn(async move {
        if tokio::signal::ctrl_c().await.is_ok() {
            let _ = shutdown_tx.send(true);
        }
    });

    let options = RuntimeOptions {
        #[cfg(feature = "syslog")]
        flowgger_config,
        #[cfg(feature = "otel")]
        otel_overrides,
    };
    run_with_options(cfg, options, shutdown_rx).await
}

fn resolve_config_path(cli_config: Option<&str>, env_config: Option<&str>) -> String {
    cli_config
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .or_else(|| env_config.map(str::trim).filter(|v| !v.is_empty()))
        .unwrap_or("/etc/serviceradar/log-collector.toml")
        .to_string()
}

fn non_empty_env(key: &str) -> Option<String> {
    std::env::var(key)
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}

struct CollectorEnvOverrides {
    health_listen_addr: Option<String>,
    flowgger_config_path: Option<String>,
    otel_config_path: Option<String>,
}

impl CollectorEnvOverrides {
    fn from_env(get: impl Fn(&str) -> Option<String>) -> Self {
        Self {
            health_listen_addr: get("LOG_COLLECTOR_HEALTH_LISTEN_ADDR"),
            flowgger_config_path: get("FLOWGGER_CONFIG_PATH"),
            otel_config_path: get("OTEL_CONFIG_PATH"),
        }
    }

    fn apply(&self, cfg: &mut config::Config) {
        if let Some(addr) = &self.health_listen_addr {
            cfg.health.listen_addr = addr.clone();
        }
        if let Some(path) = &self.flowgger_config_path {
            cfg.flowgger.config_file = path.clone();
        }
        if let Some(path) = &self.otel_config_path {
            cfg.otel.config_file = path.clone();
        }
    }
}

#[cfg(feature = "syslog")]
fn set_toml_string(table: &mut toml::Table, section: &str, key: &str, value: &str) {
    let entry = table
        .entry(section.to_string())
        .or_insert_with(|| toml::Value::Table(toml::Table::new()));
    if let toml::Value::Table(sec) = entry {
        sec.insert(key.to_string(), toml::Value::String(value.to_string()));
    }
}

#[cfg(feature = "syslog")]
fn effective_syslog_listen(input: &toml::Table) -> Option<&str> {
    input
        .get("listen")
        .map_or(Some(flowgger::DEFAULT_SYSLOG_LISTEN), toml::Value::as_str)
}

/// Move a primary UDP input to `listen`, along with the additional TCP inputs
/// that share its address.
#[cfg(feature = "syslog")]
fn move_syslog_listeners(table: &mut toml::Table, listen: &str) {
    let Some(toml::Value::Table(primary)) = table.get_mut("input") else {
        return;
    };
    if primary.get("type").and_then(toml::Value::as_str) != Some("udp") {
        return;
    }
    let original = effective_syslog_listen(primary).map(str::to_string);
    primary.insert("listen".to_string(), listen.into());

    let Some(toml::Value::Array(inputs)) = table.get_mut("inputs") else {
        return;
    };
    for input in inputs.iter_mut().filter_map(toml::Value::as_table_mut) {
        let is_tcp = matches!(
            input.get("type").and_then(toml::Value::as_str),
            Some("tcp" | "syslog-tcp")
        );
        if is_tcp && effective_syslog_listen(input) == original.as_deref() {
            input.insert("listen".to_string(), listen.into());
        }
    }
}

#[cfg(feature = "syslog")]
struct FlowggerEnvOverrides {
    listen: Option<String>,
    nats_url: Option<String>,
    nats_creds_file: Option<String>,
    nats_subject: Option<String>,
    nats_stream: Option<String>,
}

#[cfg(feature = "syslog")]
impl FlowggerEnvOverrides {
    fn from_env() -> Self {
        Self {
            listen: non_empty_env("FLOWGGER_LISTEN_ADDR"),
            nats_url: non_empty_env("FLOWGGER_NATS_URL"),
            nats_creds_file: non_empty_env("FLOWGGER_NATS_CREDS_FILE"),
            nats_subject: non_empty_env("FLOWGGER_NATS_SUBJECT"),
            nats_stream: non_empty_env("FLOWGGER_NATS_STREAM"),
        }
    }

    fn apply(&self, table: &mut toml::Table) {
        if let Some(listen) = self.listen.as_deref() {
            move_syslog_listeners(table, listen);
        }
        for (key, value) in [
            ("nats_url", &self.nats_url),
            ("nats_creds_file", &self.nats_creds_file),
            ("nats_subject", &self.nats_subject),
            ("nats_stream", &self.nats_stream),
        ] {
            if let Some(value) = value {
                set_toml_string(table, "output", key, value);
            }
        }
    }
}

#[cfg(feature = "syslog")]
async fn load_flowgger_config(
    config_path: &str,
    overrides: &FlowggerEnvOverrides,
    pinned_path: Option<String>,
) -> Result<String> {
    let mut bootstrap = Bootstrap::new(BootstrapOptions {
        service_name: "flowgger".to_string(),
        config_path: config_path.to_string(),
        format: ConfigFormat::Toml,
        pinned_path,
    })
    .await?;
    let table: toml::Table = bootstrap
        .load_with(|table: &mut toml::Table| overrides.apply(table))
        .await
        .with_context(|| format!("failed to load flowgger config {config_path}"))?;
    Ok(toml::to_string(&table)?)
}

#[cfg(test)]
mod tests;
