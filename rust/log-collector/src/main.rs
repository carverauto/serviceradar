mod config;
#[cfg(feature = "otel")]
mod otel_pipeline;
mod rules;
#[cfg(feature = "otel")]
use otel_pipeline::start_otel;

#[cfg(feature = "syslog")]
use anyhow::Context;
use anyhow::Result;
use clap::{Arg, Command};
use config_bootstrap::{Bootstrap, BootstrapOptions, ConfigFormat};
use log::{error, info};
use std::io::{Write, stderr};
use std::net::SocketAddr;
use std::sync::Once;
#[cfg(feature = "otel")]
use std::time::Duration;
use tokio::task::{JoinError, JoinSet};
use tonic_health::ServingStatus;
use tonic_health::server::health_reporter;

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

fn ensure_rustls_provider_installed() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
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

    let mut health_server = tonic::transport::Server::builder();
    #[cfg(feature = "syslog")]
    if let Some(flowgger_config) = flowgger_config.as_deref()
        && let Some(tls) = flowgger::health_tls_config(flowgger_config)?
    {
        health_server = health_server.tls_config(tls)?;
    }

    #[cfg(feature = "syslog")]
    // --- Zen ruleset from the NATS rule bucket, or datasvc ---
    let rules = cfg
        .rules
        .as_ref()
        .map(|rules_cfg| -> Result<_> {
            let source = rules_cfg.source()?;
            let active = std::sync::Arc::new(serviceradar_zen_normalize::ActiveRules::new(
                rules_cfg.stream_name.clone(),
                rules_cfg.subject.clone(),
            ));
            let following = std::sync::Arc::clone(&active);
            match source {
                config::RulesSource::Nats(nats) => {
                    info!(
                        "Following Zen ruleset {} in NATS bucket {}",
                        active.key(),
                        nats.bucket
                    );
                    tokio::spawn(rules::follow(rules::NatsBucket(nats.clone()), following));
                }
                config::RulesSource::Datasvc(datasvc) => {
                    info!("Following Zen ruleset {} in datasvc", active.key());
                    tokio::spawn(rules::follow(rules::Datasvc(datasvc.endpoint()), following));
                }
            }
            Ok(active)
        })
        .transpose()?;

    let mut pipelines: JoinSet<Result<&'static str>> = JoinSet::new();

    // --- Flowgger (syslog) pipeline ---
    #[cfg(feature = "syslog")]
    if let Some(flowgger_config) = flowgger_config {
        info!(
            "Starting Flowgger pipeline with config: {}",
            cfg.flowgger.config_file
        );
        // Both entry points use the OTLP encoder on NATS. A configured
        // ruleset can replace the built-in mapping without restarting.
        let normalization = rules.map(|rules| flowgger::normalized::Normalization { rules });

        // Flowgger uses sync threads internally, so we run it in a blocking task.
        pipelines.spawn_blocking(move || {
            match normalization {
                Some(normalization) => {
                    flowgger::start_normalized_pipeline(&flowgger_config, normalization)
                }
                None => flowgger::start_pipeline(&flowgger_config),
            }
            Ok("flowgger")
        });
    }

    // --- OTEL gRPC collector ---
    #[cfg(feature = "otel")]
    if let Some(otel_overrides) = otel_overrides {
        let otel_config_path = cfg.otel.config_file.clone();
        info!("Starting OTEL collector with config: {otel_config_path}");

        pipelines.spawn(async move {
            let mut backoff_secs: u64 = 1;
            loop {
                if let Err(e) = start_otel(&otel_config_path, &otel_overrides).await {
                    error!("OTEL collector error: {e}");
                } else {
                    error!("OTEL collector exited unexpectedly; restarting");
                }
                tokio::time::sleep(Duration::from_secs(backoff_secs)).await;
                backoff_secs = (backoff_secs * 2).min(30);
            }
        });
    }

    if pipelines.is_empty() {
        anyhow::bail!("No inputs enabled — enable at least one of [flowgger] or [otel]");
    }

    // --- Unified gRPC health check ---
    let health_addr: SocketAddr = cfg.health.listen_addr.parse()?;
    let (reporter, health_service) = health_reporter();

    reporter
        .set_service_status("", ServingStatus::Serving)
        .await;
    reporter
        .set_service_status("log-collector", ServingStatus::Serving)
        .await;

    #[cfg(feature = "syslog")]
    if cfg.flowgger.enabled {
        reporter
            .set_service_status("flowgger", ServingStatus::Serving)
            .await;
    }
    #[cfg(feature = "otel")]
    if cfg.otel.enabled {
        reporter
            .set_service_status("otel", ServingStatus::Serving)
            .await;
    }

    info!("gRPC health server on {health_addr}");
    pipelines.spawn(async move {
        health_server
            .add_service(health_service)
            .serve(health_addr)
            .await?;
        Ok("health")
    });

    tokio::select! {
        shutdown = tokio::signal::ctrl_c() => {
            shutdown?;
            info!("Shutdown signal received, stopping...");
            Ok(())
        }
        completed = pipelines.join_next() => unexpected_pipeline_exit(completed),
    }
}

fn unexpected_pipeline_exit(
    completed: Option<std::result::Result<Result<&'static str>, JoinError>>,
) -> Result<()> {
    match completed {
        Some(Ok(Ok(name))) => anyhow::bail!("{name} pipeline exited unexpectedly"),
        Some(Ok(Err(err))) => Err(err.context("log collector service failed")),
        Some(Err(err)) => anyhow::bail!("log collector pipeline task failed: {err}"),
        None => anyhow::bail!("all log collector pipelines exited unexpectedly"),
    }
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

#[cfg(feature = "otel")]
fn resolve_active_otel_overrides(
    otel_enabled: bool,
    get: impl Fn(&str) -> Option<String>,
) -> Result<Option<OtelEnvOverrides>> {
    if !otel_enabled {
        return Ok(None);
    }
    Ok(Some(OtelEnvOverrides::from_env(get)?))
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

#[cfg(feature = "otel")]
struct OtelEnvOverrides {
    bind_address: Option<String>,
    port: Option<u16>,
    nats_url: Option<String>,
    nats_creds_file: Option<String>,
    subject: Option<String>,
    logs_subject: Option<String>,
    stream: Option<String>,
}

#[cfg(feature = "otel")]
impl OtelEnvOverrides {
    fn from_env(get: impl Fn(&str) -> Option<String>) -> Result<Self> {
        let port = get("OTEL_PORT")
            .map(|v| {
                v.parse::<u16>().map_err(|_| {
                    anyhow::anyhow!("OTEL_PORT must be a port number (0-65535), got {v:?}")
                })
            })
            .transpose()?;
        Ok(Self {
            bind_address: get("OTEL_BIND_ADDRESS"),
            port,
            nats_url: get("OTEL_NATS_URL"),
            nats_creds_file: get("OTEL_NATS_CREDS_FILE"),
            subject: get("OTEL_SUBJECT"),
            logs_subject: get("OTEL_LOGS_SUBJECT"),
            stream: get("OTEL_STREAM"),
        })
    }

    fn apply(&self, cfg: &mut otel::config::Config) {
        if let Some(v) = &self.bind_address {
            cfg.server.bind_address = v.clone();
            let additional = [
                Some(&mut cfg.server.http.bind_address),
                cfg.server.metrics.as_mut().map(|m| &mut m.bind_address),
            ];
            for address in additional.into_iter().flatten() {
                if address == "0.0.0.0" {
                    *address = v.clone();
                }
            }
        }
        if let Some(v) = self.port {
            cfg.server.port = v;
        }
        let Some(nats) = cfg.nats.as_mut() else {
            return;
        };
        if let Some(v) = &self.nats_url {
            nats.url = v.clone();
        }
        if let Some(v) = &self.nats_creds_file {
            nats.creds_file = Some(v.clone());
        }
        if let Some(v) = &self.subject {
            nats.subject = v.clone();
        }
        if let Some(v) = &self.logs_subject {
            nats.logs_subject = Some(v.clone());
        }
        if let Some(v) = &self.stream {
            nats.stream = v.clone();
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
