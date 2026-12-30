use anyhow::Result;
use config_bootstrap::{Bootstrap, BootstrapOptions, ConfigFormat};
use log::{error, info};
use tokio::task::JoinSet;

/// Environment variable overrides applied to the OTEL TOML configuration
/// before any pinned overlay.
pub struct OtelEnvOverrides {
    pub bind_address: Option<String>,
    pub port: Option<u16>,
    pub nats_url: Option<String>,
    pub nats_creds_file: Option<String>,
    pub subject: Option<String>,
    pub logs_subject: Option<String>,
    pub stream: Option<String>,
}

impl OtelEnvOverrides {
    pub fn from_env(get: impl Fn(&str) -> Option<String>) -> Result<Self> {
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

    pub fn apply(&self, cfg: &mut otel::config::Config) {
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

pub fn resolve_active_otel_overrides(
    otel_enabled: bool,
    get: impl Fn(&str) -> Option<String>,
) -> Result<Option<OtelEnvOverrides>> {
    if !otel_enabled {
        return Ok(None);
    }
    Ok(Some(OtelEnvOverrides::from_env(get)?))
}

/// Boot the OTEL collector from its own config file.
pub async fn start_otel(config_path: &str, overrides: Option<&OtelEnvOverrides>) -> Result<()> {
    use otel::config::Config as OtelConfig;

    let otel_cfg: OtelConfig = if let Some(overrides) = overrides {
        let pinned_path = config_bootstrap::pinned_path_from_env();
        let mut bootstrap = Bootstrap::new(BootstrapOptions {
            service_name: "otel".to_string(),
            config_path: config_path.to_string(),
            format: ConfigFormat::Toml,
            pinned_path,
        })
        .await?;

        bootstrap
            .load_with(|cfg: &mut OtelConfig| overrides.apply(cfg))
            .await?
    } else {
        let raw = std::fs::read_to_string(config_path)
            .map_err(|err| anyhow::anyhow!("failed to read otel config {config_path}: {err}"))?;
        toml::from_str(&raw)
            .map_err(|err| anyhow::anyhow!("failed to parse otel config {config_path}: {err}"))?
    };

    start_otel_with_config(otel_cfg).await
}

/// Run the OTEL gRPC collector and its auxiliary HTTP/metrics/RUM subtasks.
/// Dropping or aborting this future aborts every auxiliary subtask so bound
/// sockets are released cleanly during reconfigure or shutdown.
pub async fn start_otel_with_config(otel_cfg: otel::config::Config) -> Result<()> {
    use otel::server::{create_collector, start_metrics_server, start_server};
    use otel::tls::setup_grpc_tls;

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

    let mut subtasks: JoinSet<()> = JoinSet::new();

    // Start metrics server if configured
    if let Some(metrics_addr_str) = otel_cfg.metrics_address() {
        let metrics_addr = metrics_addr_str.parse()?;
        info!("OTEL metrics server on {metrics_addr}");
        subtasks.spawn(async move {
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
                    subtasks.spawn(async move {
                        otel::rum::policy::run_policy_sync(cfg, policy_cache, rum_cfg).await;
                    });
                } else {
                    log::warn!("RUM enabled without [nats] config; policy sync inactive");
                }
            }
            let http_collector = collector.clone();
            subtasks.spawn(async move {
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

    let result = start_server(
        addr,
        grpc_tls_config,
        collector,
        otel_cfg.server.max_request_bytes,
        ingest_auth,
    )
    .await
    .map_err(|e| anyhow::anyhow!("{e}"));

    subtasks.abort_all();
    result
}
