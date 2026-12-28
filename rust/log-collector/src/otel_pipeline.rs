use super::*;
/// Boot the OTEL collector from its own config file.
pub(super) async fn start_otel(config_path: &str, overrides: &OtelEnvOverrides) -> Result<()> {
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
