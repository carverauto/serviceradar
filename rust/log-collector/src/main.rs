mod config;
mod rules;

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
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

async fn run() -> Result<()> {
    let matches = Command::new("serviceradar-log-collector")
        .version(VERSION)
        .about("Unified log collector for ServiceRadar (syslog/GELF + OpenTelemetry)")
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

    wait_for_nats_if_configured().await?;

    let pinned_path = config_bootstrap::pinned_path_from_env();
    let mut bootstrap = Bootstrap::new(BootstrapOptions {
        service_name: "log-collector".to_string(),
        config_path: config_file,
        format: ConfigFormat::Toml,
        pinned_path,
    })
    .await?;

    let mut cfg: config::Config = bootstrap.load().await?;
    apply_log_collector_env_overrides(&mut cfg)?;

    info!(
        "serviceradar-log-collector v{VERSION} starting (flowgger={}, otel={})",
        cfg.flowgger.enabled, cfg.otel.enabled
    );

    let mut health_server = tonic::transport::Server::builder();
    #[cfg(feature = "syslog")]
    if cfg.flowgger.enabled
        && let Some(tls) = flowgger::health_tls_config(&cfg.flowgger.config_file)?
    {
        health_server = health_server.tls_config(tls)?;
    }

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
    let normalize_syslog =
        cfg.normalize_syslog(std::env::var(config::NORMALIZE_SYSLOG_ENV).ok().as_deref())?;

    let mut pipelines: JoinSet<Result<&'static str>> = JoinSet::new();

    // --- Flowgger (syslog/GELF) pipeline ---
    #[cfg(feature = "syslog")]
    if cfg.flowgger.enabled {
        let flowgger_config = cfg.flowgger.config_file.clone();
        info!("Starting Flowgger pipeline with config: {flowgger_config}");
        // Syslog is taken from the first moment either way: until the ruleset
        // arrives, records go to EventWriter as JSON for it to normalize.
        let normalization = rules
            .clone()
            .filter(|_| normalize_syslog)
            .map(|rules| flowgger::normalized::Normalization { rules });
        if normalization.is_some() {
            info!("Normalizing syslog at the collector");
        }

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
    if cfg.otel.enabled {
        let otel_config_path = cfg.otel.config_file.clone();
        info!("Starting OTEL collector with config: {otel_config_path}");

        pipelines.spawn(async move {
            let mut backoff_secs: u64 = 1;
            loop {
                if let Err(e) = start_otel(&otel_config_path).await {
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

/// Boot the OTEL collector from its own config file.
#[cfg(feature = "otel")]
async fn start_otel(config_path: &str) -> Result<()> {
    use otel::config::Config as OtelConfig;
    use otel::server::{create_collector, start_metrics_server, start_server};
    use otel::tls::setup_grpc_tls;

    let pinned_path = config_bootstrap::pinned_path_from_env();
    let mut bootstrap = Bootstrap::new(BootstrapOptions {
        service_name: "otel".to_string(),
        config_path: config_path.to_string(),
        format: ConfigFormat::Toml,
        pinned_path,
    })
    .await?;

    let otel_cfg: OtelConfig = bootstrap.load().await?;
    let addr = otel_cfg.bind_address().parse()?;
    // nats_config() returns Result since it materializes [nats.tls] material to disk, so a
    // broken TLS section now fails startup here instead of silently yielding no NATS output.
    // Propagated with `?` to match otel/src/server.rs.
    let nats_config = otel_cfg.nats_config()?;
    let grpc_tls_config = setup_grpc_tls(&otel_cfg).map_err(|e| anyhow::anyhow!("{e}"))?;
    // Ingestion-token auth shared by the OTLP/gRPC interceptor and the
    // OTLP/HTTP listener (which builds its own copy from the same [auth]
    // section). Fails fast on unreadable token files / invalid entries.
    let ingest_auth = std::sync::Arc::new(
        otel::auth::IngestAuth::from_config(&otel_cfg.auth)
            .map_err(|e| anyhow::anyhow!("invalid [auth] configuration: {e}"))?,
    );
    if ingest_auth.enabled() {
        info!("OTLP ingestion authentication enforced");
    }
    let rum_nats_config = nats_config.clone();
    let collector = create_collector(nats_config)
        .await
        .map_err(|e| anyhow::anyhow!("{e}"))?;

    // Start metrics server if configured
    if let Some(metrics_addr_str) = otel_cfg.metrics_address() {
        let metrics_addr = metrics_addr_str.parse()?;
        info!("OTEL metrics server on {metrics_addr}");
        tokio::spawn(async move {
            if let Err(e) = start_metrics_server(metrics_addr).await {
                error!("OTEL metrics server error: {e}");
            }
        });
    }

    // Start OTLP/HTTP listener (default port 4318) unless disabled.
    match otel::http_server::HttpServerOptions::from_config(&otel_cfg) {
        Ok(Some(http_options)) => {
            if http_options.rum.config.enabled {
                if let Some(cfg) = rum_nats_config.clone() {
                    let policy_cache = std::sync::Arc::clone(&http_options.rum.policy);
                    let rum_cfg = http_options.rum.config.clone();
                    tokio::spawn(async move {
                        otel::rum::policy::run_policy_sync(cfg, policy_cache, rum_cfg).await;
                    });
                } else {
                    log::warn!("RUM enabled without [nats] config; policy sync inactive");
                }
            }
            let http_collector = collector.clone();
            tokio::spawn(async move {
                if let Err(e) =
                    otel::http_server::start_http_server(http_options, http_collector).await
                {
                    error!("OTLP/HTTP server error: {e}");
                }
            });
        }
        Ok(None) => info!("OTLP/HTTP listener disabled by configuration"),
        Err(e) => error!("Failed to configure OTLP/HTTP listener: {e}"),
    }

    start_server(
        addr,
        grpc_tls_config,
        collector,
        otel_cfg.server.max_request_bytes,
        ingest_auth,
    )
    .await
    .map_err(|e| anyhow::anyhow!("{e}"))?;
    Ok(())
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

fn resolve_nats_wait_target(
    nats_host: Option<&str>,
    nats_port: Option<&str>,
    k8s_service_host: Option<&str>,
) -> String {
    let host = nats_host
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| {
            if k8s_service_host
                .map(str::trim)
                .is_some_and(|v| !v.is_empty())
            {
                "serviceradar-nats"
            } else {
                "nats"
            }
        });
    let port = nats_port
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .unwrap_or("4222");
    format!("{host}:{port}")
}

async fn wait_for_nats_if_configured() -> Result<()> {
    if non_empty_env("WAIT_FOR_NATS").is_none() {
        return Ok(());
    }
    let target = resolve_nats_wait_target(
        non_empty_env("NATS_HOST").as_deref(),
        non_empty_env("NATS_PORT").as_deref(),
        non_empty_env("KUBERNETES_SERVICE_HOST").as_deref(),
    );
    info!("Waiting for NATS service at {target}...");
    let mut last_err = None;
    for attempt in 1..=30_u32 {
        let addr = target.clone();
        let connected = tokio::task::spawn_blocking(move || {
            use std::net::{TcpStream, ToSocketAddrs};
            let timeout = std::time::Duration::from_secs(2);
            let mut addrs = addr.to_socket_addrs()?;
            let Some(first) = addrs.next() else {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::AddrNotAvailable,
                    "no addresses resolved",
                ));
            };
            TcpStream::connect_timeout(&first, timeout).map(|_| ())
        })
        .await?;
        match connected {
            Ok(()) => {
                info!("NATS service is ready!");
                return Ok(());
            }
            Err(err) => {
                last_err = Some(err);
                if attempt < 30 {
                    tokio::time::sleep(std::time::Duration::from_secs(2)).await;
                }
            }
        }
    }
    anyhow::bail!(
        "timed out waiting for NATS at {target}: {}",
        last_err
            .map(|e| e.to_string())
            .unwrap_or_else(|| "unknown error".to_string())
    );
}

fn set_toml_string(table: &mut toml::Table, section: &str, key: &str, value: &str) {
    let entry = table
        .entry(section.to_string())
        .or_insert_with(|| toml::Value::Table(toml::Table::new()));
    if let toml::Value::Table(sec) = entry {
        sec.insert(key.to_string(), toml::Value::String(value.to_string()));
    }
}

fn set_toml_integer(table: &mut toml::Table, section: &str, key: &str, value: i64) {
    let entry = table
        .entry(section.to_string())
        .or_insert_with(|| toml::Value::Table(toml::Table::new()));
    if let toml::Value::Table(sec) = entry {
        sec.insert(key.to_string(), toml::Value::Integer(value));
    }
}

struct FlowggerEnvOverrides {
    listen: Option<String>,
    nats_url: Option<String>,
    nats_creds_file: Option<String>,
    nats_subject: Option<String>,
    nats_stream: Option<String>,
}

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

    fn is_any_set(&self) -> bool {
        self.listen.is_some()
            || self.nats_url.is_some()
            || self.nats_creds_file.is_some()
            || self.nats_subject.is_some()
            || self.nats_stream.is_some()
    }
}

struct OtelEnvOverrides {
    bind_address: Option<String>,
    port: Option<String>,
    nats_url: Option<String>,
    nats_creds_file: Option<String>,
    subject: Option<String>,
    logs_subject: Option<String>,
    stream: Option<String>,
}

impl OtelEnvOverrides {
    fn from_env() -> Self {
        Self {
            bind_address: non_empty_env("OTEL_BIND_ADDRESS"),
            port: non_empty_env("OTEL_PORT"),
            nats_url: non_empty_env("OTEL_NATS_URL"),
            nats_creds_file: non_empty_env("OTEL_NATS_CREDS_FILE"),
            subject: non_empty_env("OTEL_SUBJECT"),
            logs_subject: non_empty_env("OTEL_LOGS_SUBJECT"),
            stream: non_empty_env("OTEL_STREAM"),
        }
    }

    fn is_any_set(&self) -> bool {
        self.bind_address.is_some()
            || self.port.is_some()
            || self.nats_url.is_some()
            || self.nats_creds_file.is_some()
            || self.subject.is_some()
            || self.logs_subject.is_some()
            || self.stream.is_some()
    }
}

fn patch_flowgger_toml(raw: &str, overrides: &FlowggerEnvOverrides) -> Result<String> {
    let mut table: toml::Table = toml::from_str(raw)?;
    if let Some(v) = overrides.listen.as_deref() {
        set_toml_string(&mut table, "input", "listen", v);
    }
    if let Some(v) = overrides.nats_url.as_deref() {
        set_toml_string(&mut table, "output", "nats_url", v);
    }
    if let Some(v) = overrides.nats_creds_file.as_deref() {
        set_toml_string(&mut table, "output", "nats_creds_file", v);
    }
    if let Some(v) = overrides.nats_subject.as_deref() {
        set_toml_string(&mut table, "output", "nats_subject", v);
    }
    if let Some(v) = overrides.nats_stream.as_deref() {
        set_toml_string(&mut table, "output", "nats_stream", v);
    }
    Ok(toml::to_string(&table)?)
}

fn patch_otel_toml(raw: &str, overrides: &OtelEnvOverrides) -> Result<String> {
    let mut table: toml::Table = toml::from_str(raw)?;
    if let Some(v) = overrides.bind_address.as_deref() {
        set_toml_string(&mut table, "server", "bind_address", v);
    }
    if let Some(v) = overrides.port.as_deref() {
        let parsed: i64 = v
            .parse()
            .map_err(|_| anyhow::anyhow!("OTEL_PORT must be an integer, got {v:?}"))?;
        set_toml_integer(&mut table, "server", "port", parsed);
    }
    if let Some(v) = overrides.nats_url.as_deref() {
        set_toml_string(&mut table, "nats", "url", v);
    }
    if let Some(v) = overrides.nats_creds_file.as_deref() {
        set_toml_string(&mut table, "nats", "creds_file", v);
    }
    if let Some(v) = overrides.subject.as_deref() {
        set_toml_string(&mut table, "nats", "subject", v);
    }
    if let Some(v) = overrides.logs_subject.as_deref() {
        set_toml_string(&mut table, "nats", "logs_subject", v);
    }
    if let Some(v) = overrides.stream.as_deref() {
        set_toml_string(&mut table, "nats", "stream", v);
    }
    Ok(toml::to_string(&table)?)
}

fn apply_log_collector_env_overrides(cfg: &mut config::Config) -> Result<()> {
    if let Some(addr) = non_empty_env("LOG_COLLECTOR_HEALTH_LISTEN_ADDR") {
        cfg.health.listen_addr = addr;
    }
    if let Some(path) = non_empty_env("FLOWGGER_CONFIG_PATH") {
        cfg.flowgger.config_file = path;
    }
    if let Some(path) = non_empty_env("OTEL_CONFIG_PATH") {
        cfg.otel.config_file = path;
    }

    let fg_overrides = FlowggerEnvOverrides::from_env();
    if cfg.flowgger.enabled && fg_overrides.is_any_set() {
        let raw = std::fs::read_to_string(&cfg.flowgger.config_file)?;
        let patched = patch_flowgger_toml(&raw, &fg_overrides)?;
        let out_path =
            std::env::temp_dir().join(format!("serviceradar-flowgger-{}.toml", std::process::id()));
        std::fs::write(&out_path, patched)?;
        cfg.flowgger.config_file = out_path.to_string_lossy().into_owned();
    }

    let otel_overrides = OtelEnvOverrides::from_env();
    if cfg.otel.enabled && otel_overrides.is_any_set() {
        let raw = std::fs::read_to_string(&cfg.otel.config_file)?;
        let patched = patch_otel_toml(&raw, &otel_overrides)?;
        let out_path =
            std::env::temp_dir().join(format!("serviceradar-otel-{}.toml", std::process::id()));
        std::fs::write(&out_path, patched)?;
        cfg.otel.config_file = out_path.to_string_lossy().into_owned();
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn completed_pipeline_is_an_error() {
        let err = unexpected_pipeline_exit(Some(Ok(Ok("flowgger")))).unwrap_err();

        assert_eq!(err.to_string(), "flowgger pipeline exited unexpectedly");
    }

    #[tokio::test]
    async fn panicked_pipeline_is_an_error() {
        let join_error = tokio::spawn(async { panic!("pipeline panic") })
            .await
            .unwrap_err();

        let err = unexpected_pipeline_exit(Some(Err(join_error))).unwrap_err();

        assert!(err.to_string().contains("pipeline task failed"));
        assert!(err.to_string().contains("panicked"));
    }

    #[test]
    fn patches_flowgger_and_otel_toml_overrides() {
        let fg = patch_flowgger_toml(
            "[input]\nlisten = \"0.0.0.0:514\"\n[output]\nnats_url = \"nats://old:4222\"\n",
            &FlowggerEnvOverrides {
                listen: Some("127.0.0.1:1514".to_string()),
                nats_url: Some("tls://nats.demo:4222".to_string()),
                nats_creds_file: Some("/creds/fg.creds".to_string()),
                nats_subject: Some("logs.custom".to_string()),
                nats_stream: Some("custom-events".to_string()),
            },
        )
        .unwrap();
        let fg_tbl: toml::Table = toml::from_str(&fg).unwrap();
        assert_eq!(fg_tbl["input"]["listen"].as_str(), Some("127.0.0.1:1514"));
        assert_eq!(
            fg_tbl["output"]["nats_url"].as_str(),
            Some("tls://nats.demo:4222")
        );
        assert_eq!(
            fg_tbl["output"]["nats_creds_file"].as_str(),
            Some("/creds/fg.creds")
        );
        assert_eq!(
            fg_tbl["output"]["nats_subject"].as_str(),
            Some("logs.custom")
        );
        assert_eq!(
            fg_tbl["output"]["nats_stream"].as_str(),
            Some("custom-events")
        );

        let otel = patch_otel_toml(
            "[server]\nbind_address = \"0.0.0.0\"\nport = 4317\n[nats]\nurl = \"nats://old:4222\"\n",
            &OtelEnvOverrides {
                bind_address: Some("127.0.0.1".to_string()),
                port: Some("14317".to_string()),
                nats_url: Some("tls://nats.demo:4222".to_string()),
                nats_creds_file: Some("/creds/otel.creds".to_string()),
                subject: Some("otel.custom".to_string()),
                logs_subject: Some("logs.otel.custom".to_string()),
                stream: Some("otel-events".to_string()),
            },
        )
        .unwrap();
        let otel_tbl: toml::Table = toml::from_str(&otel).unwrap();
        assert_eq!(
            otel_tbl["server"]["bind_address"].as_str(),
            Some("127.0.0.1")
        );
        assert_eq!(otel_tbl["server"]["port"].as_integer(), Some(14317));
        assert_eq!(
            otel_tbl["nats"]["url"].as_str(),
            Some("tls://nats.demo:4222")
        );
        assert_eq!(
            otel_tbl["nats"]["creds_file"].as_str(),
            Some("/creds/otel.creds")
        );
        assert_eq!(otel_tbl["nats"]["subject"].as_str(), Some("otel.custom"));
        assert_eq!(
            otel_tbl["nats"]["logs_subject"].as_str(),
            Some("logs.otel.custom")
        );
        assert_eq!(otel_tbl["nats"]["stream"].as_str(), Some("otel-events"));
    }
}
