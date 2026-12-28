mod config;
mod rules;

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
    if let Some(flowgger_config) = flowgger_config {
        info!(
            "Starting Flowgger pipeline with config: {}",
            cfg.flowgger.config_file
        );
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

/// Boot the OTEL collector from its own config file.
#[cfg(feature = "otel")]
async fn start_otel(config_path: &str, overrides: &OtelEnvOverrides) -> Result<()> {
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

    let otel_cfg: OtelConfig = bootstrap
        .load_with(|cfg: &mut OtelConfig| overrides.apply(cfg))
        .await?;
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

    #[cfg(feature = "syslog")]
    const FLOWGGER_BASE: &str = r#"
[input]
type = "udp"
listen = "0.0.0.0:514"
[[inputs]]
type = "tcp"
listen = "0.0.0.0:514"
[[inputs]]
type = "tcp"
listen = "0.0.0.0:5514"
[[inputs]]
type = "tls"
listen = "0.0.0.0:514"
[output]
nats_url = "nats://old:4222"
nats_timeout_ms = 5000
"#;

    #[cfg(feature = "syslog")]
    async fn flowgger_table(base_toml: &str, pinned: Option<&str>) -> toml::Table {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().join("flowgger.toml");
        std::fs::write(&base, base_toml).unwrap();
        let pinned_path = pinned.map(|raw| {
            let path = dir.path().join("pinned.toml");
            std::fs::write(&path, raw).unwrap();
            path.to_string_lossy().into_owned()
        });
        let overrides = FlowggerEnvOverrides {
            listen: Some("127.0.0.1:1514".to_string()),
            nats_url: Some("tls://nats.example.com:4222".to_string()),
            nats_creds_file: Some("/creds/fg.creds".to_string()),
            nats_subject: Some("logs.custom".to_string()),
            nats_stream: Some("custom-events".to_string()),
        };
        let loaded = load_flowgger_config(base.to_str().unwrap(), &overrides, pinned_path)
            .await
            .unwrap();
        toml::from_str(&loaded).unwrap()
    }

    #[cfg(feature = "syslog")]
    #[tokio::test]
    async fn flowgger_env_overrides_move_only_matching_tcp_listeners() {
        let expected: toml::Table = toml::from_str(
            r#"
[input]
type = "udp"
listen = "127.0.0.1:1514"
[[inputs]]
type = "tcp"
listen = "127.0.0.1:1514"
[[inputs]]
type = "tcp"
listen = "0.0.0.0:5514"
[[inputs]]
type = "tls"
listen = "0.0.0.0:514"
[output]
nats_url = "tls://nats.example.com:4222"
nats_timeout_ms = 5000
nats_creds_file = "/creds/fg.creds"
nats_subject = "logs.custom"
nats_stream = "custom-events"
"#,
        )
        .unwrap();

        assert_eq!(flowgger_table(FLOWGGER_BASE, None).await, expected);
    }

    #[cfg(feature = "syslog")]
    #[tokio::test]
    async fn flowgger_listen_override_matches_default_addresses() {
        let moved = Some("127.0.0.1:1514");
        for (primary, tcp) in [
            ("", ""),
            ("", "listen = \"0.0.0.0:514\""),
            ("listen = \"0.0.0.0:514\"", ""),
        ] {
            let base = format!(
                "[input]\ntype = \"udp\"\n{primary}\n[[inputs]]\ntype = \"tcp\"\n{tcp}\n[[inputs]]\ntype = \"tls\"\n"
            );
            let table = flowgger_table(&base, None).await;

            assert_eq!(table["input"]["listen"].as_str(), moved, "{base}");
            assert_eq!(table["inputs"][0]["listen"].as_str(), moved, "{base}");
            assert!(table["inputs"][1].get("listen").is_none(), "{base}");
        }

        let table = flowgger_table(
            "[input]\ntype = \"udp\"\nlisten = \"0.0.0.0:5514\"\n[[inputs]]\ntype = \"tcp\"\n",
            None,
        )
        .await;
        assert_eq!(table["input"]["listen"].as_str(), moved);
        assert!(table["inputs"][0].get("listen").is_none());
    }

    #[cfg(feature = "syslog")]
    #[tokio::test]
    async fn flowgger_listen_override_leaves_non_udp_primary_alone() {
        for input_type in ["type = \"tls\"", "type = \"tcp\"", ""] {
            let base = format!(
                "[input]\n{input_type}\nlisten = \"0.0.0.0:514\"\n[[inputs]]\ntype = \"tcp\"\nlisten = \"0.0.0.0:514\"\n"
            );
            let before: toml::Table = toml::from_str(&base).unwrap();
            let table = flowgger_table(&base, None).await;

            assert_eq!(table["input"], before["input"], "{base}");
            assert_eq!(table["inputs"], before["inputs"], "{base}");
        }
    }

    #[cfg(feature = "syslog")]
    #[tokio::test]
    async fn pinned_flowgger_settings_win_over_env_overrides() {
        let table = flowgger_table(
            FLOWGGER_BASE,
            Some(
                r#"
[input]
listen = "192.0.2.10:514"
[[inputs]]
type = "tcp"
listen = "192.0.2.10:601"
[output]
nats_subject = "logs.pinned"
"#,
            ),
        )
        .await;
        let expected: toml::Table = toml::from_str(
            r#"
[input]
type = "udp"
listen = "192.0.2.10:514"
[[inputs]]
type = "tcp"
listen = "192.0.2.10:601"
[output]
nats_url = "tls://nats.example.com:4222"
nats_timeout_ms = 5000
nats_creds_file = "/creds/fg.creds"
nats_subject = "logs.pinned"
nats_stream = "custom-events"
"#,
        )
        .unwrap();

        assert_eq!(table, expected);
    }

    #[tokio::test]
    async fn collector_env_overrides_apply_before_pinned_overlay() {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().join("log-collector.toml");
        let pinned = dir.path().join("pinned.toml");
        std::fs::write(
            &base,
            "[health]\nlisten_addr = \"0.0.0.0:50044\"\n[flowgger]\nenabled = true\nconfig_file = \"/etc/serviceradar/flowgger.toml\"\n[otel]\nenabled = true\nconfig_file = \"/etc/serviceradar/otel.toml\"\n",
        )
        .unwrap();
        std::fs::write(
            &pinned,
            "[flowgger]\nconfig_file = \"/pinned/flowgger.toml\"\n",
        )
        .unwrap();

        let vars: std::collections::HashMap<&str, &str> = [
            ("LOG_COLLECTOR_HEALTH_LISTEN_ADDR", "127.0.0.1:50144"),
            ("FLOWGGER_CONFIG_PATH", "/env/flowgger.toml"),
            ("OTEL_CONFIG_PATH", "/env/otel.toml"),
        ]
        .into_iter()
        .collect();
        let overrides = CollectorEnvOverrides::from_env(|k| vars.get(k).map(|v| (*v).to_string()));
        let mut bootstrap = Bootstrap::new(BootstrapOptions {
            service_name: "log-collector".to_string(),
            config_path: base.to_string_lossy().into_owned(),
            format: ConfigFormat::Toml,
            pinned_path: Some(pinned.to_string_lossy().into_owned()),
        })
        .await
        .unwrap();
        let cfg: config::Config = bootstrap
            .load_with(|cfg: &mut config::Config| overrides.apply(cfg))
            .await
            .unwrap();

        assert_eq!(cfg.health.listen_addr, "127.0.0.1:50144");
        assert_eq!(cfg.flowgger.config_file, "/pinned/flowgger.toml");
        assert_eq!(cfg.otel.config_file, "/env/otel.toml");
    }

    #[cfg(feature = "otel")]
    #[test]
    fn inactive_otel_skips_invalid_otel_port_validation() {
        let lookup = |k: &str| {
            if k == "OTEL_PORT" {
                Some("not-a-port".to_string())
            } else {
                None
            }
        };
        assert!(
            resolve_active_otel_overrides(false, lookup)
                .unwrap()
                .is_none()
        );
        assert!(resolve_active_otel_overrides(true, lookup).is_err());
    }

    #[cfg(feature = "otel")]
    fn otel_env(vars: &[(&str, &str)]) -> Result<OtelEnvOverrides> {
        let vars: std::collections::HashMap<String, String> = vars
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        OtelEnvOverrides::from_env(|key| vars.get(key).cloned())
    }

    #[cfg(feature = "otel")]
    #[test]
    fn otel_env_overrides_apply_to_typed_config() {
        let overrides = otel_env(&[
            ("OTEL_BIND_ADDRESS", "127.0.0.1"),
            ("OTEL_PORT", "14317"),
            ("OTEL_NATS_URL", "tls://nats.example.com:4222"),
            ("OTEL_NATS_CREDS_FILE", "/creds/otel.creds"),
            ("OTEL_SUBJECT", "otel.custom"),
            ("OTEL_LOGS_SUBJECT", "logs.otel.custom"),
            ("OTEL_STREAM", "otel-events"),
        ])
        .unwrap();
        let mut cfg: otel::config::Config = toml::from_str(
            "[server]\nbind_address = \"0.0.0.0\"\nport = 4317\n[nats]\nurl = \"nats://old:4222\"\n",
        )
        .unwrap();
        overrides.apply(&mut cfg);

        assert_eq!(cfg.server.bind_address, "127.0.0.1");
        assert_eq!(cfg.server.port, 14317);
        let nats = cfg.nats.unwrap();
        assert_eq!(nats.url, "tls://nats.example.com:4222");
        assert_eq!(nats.creds_file.as_deref(), Some("/creds/otel.creds"));
        assert_eq!(nats.subject, "otel.custom");
        assert_eq!(nats.logs_subject.as_deref(), Some("logs.otel.custom"));
        assert_eq!(nats.stream, "otel-events");
    }

    #[cfg(feature = "otel")]
    #[test]
    fn otel_bind_address_moves_wildcard_http_and_metrics_listeners() {
        let overrides = otel_env(&[("OTEL_BIND_ADDRESS", "127.0.0.1")]).unwrap();
        for (configured, expected) in [("0.0.0.0", "127.0.0.1"), ("192.0.2.10", "192.0.2.10")] {
            let mut cfg: otel::config::Config = toml::from_str(&format!(
                "[server]\nbind_address = \"0.0.0.0\"\nport = 4317\n[server.http]\nbind_address = \"{configured}\"\nport = 4318\n[server.metrics]\nbind_address = \"{configured}\"\nport = 9090\n"
            ))
            .unwrap();
            overrides.apply(&mut cfg);

            assert_eq!(cfg.bind_address(), "127.0.0.1:4317");
            assert_eq!(cfg.http_address(), format!("{expected}:4318"));
            assert_eq!(cfg.metrics_address(), Some(format!("{expected}:9090")));
        }
    }

    #[cfg(feature = "otel")]
    #[test]
    fn otel_port_outside_u16_is_rejected() {
        assert!(otel_env(&[("OTEL_PORT", "65536")]).is_err());
        assert!(otel_env(&[("OTEL_PORT", "-1")]).is_err());
        assert_eq!(
            otel_env(&[("OTEL_PORT", "65535")]).unwrap().port,
            Some(65535)
        );
    }

    #[cfg(feature = "otel")]
    #[tokio::test]
    async fn pinned_overlay_wins_over_env_overrides() {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().join("otel.toml");
        let pinned = dir.path().join("pinned.toml");
        std::fs::write(
            &base,
            "[server]\nbind_address = \"0.0.0.0\"\nport = 4317\n[nats]\nurl = \"nats://old:4222\"\n",
        )
        .unwrap();
        std::fs::write(
            &pinned,
            "[server]\nbind_address = \"192.0.2.10\"\nport = 24317\n",
        )
        .unwrap();

        let overrides = otel_env(&[
            ("OTEL_PORT", "14317"),
            ("OTEL_BIND_ADDRESS", "127.0.0.1"),
            ("OTEL_NATS_URL", "tls://nats.example.com:4222"),
        ])
        .unwrap();
        let mut bootstrap = Bootstrap::new(BootstrapOptions {
            service_name: "otel".to_string(),
            config_path: base.to_string_lossy().into_owned(),
            format: ConfigFormat::Toml,
            pinned_path: Some(pinned.to_string_lossy().into_owned()),
        })
        .await
        .unwrap();
        let cfg: otel::config::Config = bootstrap
            .load_with(|cfg: &mut otel::config::Config| overrides.apply(cfg))
            .await
            .unwrap();

        assert_eq!(cfg.server.port, 24317);
        assert_eq!(cfg.server.bind_address, "192.0.2.10");
        assert_eq!(cfg.nats.unwrap().url, "tls://nats.example.com:4222");
    }
}
