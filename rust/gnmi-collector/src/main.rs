// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! CLI entrypoint for `serviceradar-gnmi-collector`.

use std::{net::SocketAddr, time::Duration};

use anyhow::{Context, Result};
use clap::Parser;
use serviceradar_gnmi_collector::{
    batch::BatchConfig,
    client::probe_capabilities,
    desired::DEFAULT_DESIRED_BUCKET,
    leases::DEFAULT_LEASE_BUCKET,
    runtime::{
        CollectorDaemon, DaemonConfig, default_replica_id, default_worker_count, load_root_store,
    },
};
use tracing::info;
use tracing_subscriber::EnvFilter;

#[derive(Parser, Debug)]
#[command(
    name = "serviceradar-gnmi-collector",
    about = "Shared-nothing OpenConfig gNMI telemetry collector for ServiceRadar"
)]
struct Cli {
    /// Collector pool identifier.
    #[arg(long, env = "GNMI_POOL_ID", default_value = "default")]
    pool_id: String,

    /// Replica identifier (defaults to HOSTNAME).
    #[arg(long, env = "GNMI_REPLICA_ID")]
    replica_id: Option<String>,

    /// NATS server URL.
    #[arg(long, env = "NATS_URL", default_value = "nats://127.0.0.1:4222")]
    nats_url: String,

    /// NATS credentials file path (.creds).
    #[arg(long, env = "NATS_CREDS_FILE")]
    nats_creds: Option<String>,

    /// NATS TLS CA certificate path.
    #[arg(long, env = "NATS_CA_FILE")]
    nats_ca_file: Option<String>,

    /// NATS mTLS client certificate path.
    #[arg(long, env = "NATS_CERT_FILE")]
    nats_cert_file: Option<String>,

    /// NATS mTLS client private key path.
    #[arg(long, env = "NATS_KEY_FILE")]
    nats_key_file: Option<String>,

    /// Perform TLS handshake before NATS protocol INFO line.
    #[arg(long, env = "NATS_TLS_FIRST", default_value_t = false)]
    nats_tls_first: bool,

    /// NATS KV bucket holding desired gNMI targets.
    #[arg(
        long,
        env = "GNMI_DESIRED_BUCKET",
        default_value = DEFAULT_DESIRED_BUCKET
    )]
    desired_bucket: String,

    /// NATS KV bucket holding 128-block fenced leases.
    #[arg(
        long,
        env = "GNMI_LEASE_BUCKET",
        default_value = DEFAULT_LEASE_BUCKET
    )]
    lease_bucket: String,

    /// JetStream stream name for published MetricBatch messages.
    #[arg(long, env = "GNMI_METRICS_STREAM", default_value = "metrics")]
    metrics_stream: String,

    /// Partition identifier for collector self-telemetry.
    #[arg(long, env = "GNMI_PARTITION", default_value = "default")]
    partition: String,

    /// Number of shared-nothing per-core worker threads (0 = CPU parallelism).
    #[arg(long, env = "GNMI_WORKERS", default_value_t = 0)]
    workers: usize,

    /// Optional gnmidialout (grpctunnel + mTLS) listen address.
    #[arg(long, env = "GNMI_DIALOUT_LISTEN_ADDR")]
    dialout_listen_addr: Option<SocketAddr>,

    /// Client CA certificate file for gnmidialout mTLS.
    #[arg(long, env = "GNMI_DIALOUT_CA_FILE")]
    dialout_ca_file: Option<String>,

    /// Server certificate file for gnmidialout mTLS.
    #[arg(long, env = "GNMI_DIALOUT_CERT_FILE")]
    dialout_cert_file: Option<String>,

    /// Server private key file for gnmidialout mTLS.
    #[arg(long, env = "GNMI_DIALOUT_KEY_FILE")]
    dialout_key_file: Option<String>,

    /// Maximum points per MetricBatch before flush.
    #[arg(long, env = "GNMI_BATCH_MAX_POINTS", default_value_t = 256)]
    batch_max_points: usize,

    /// Maximum bytes per MetricBatch before flush.
    #[arg(long, env = "GNMI_BATCH_MAX_BYTES", default_value_t = 262_144)]
    batch_max_bytes: usize,

    /// Maximum batch age in milliseconds before flush.
    #[arg(long, env = "GNMI_BATCH_MAX_AGE_MS", default_value_t = 100)]
    batch_max_age_ms: u64,

    /// Standalone unary Capabilities probe against `<host:port>`.
    #[arg(long)]
    probe_capabilities: Option<String>,

    /// TLS server name override for `--probe-capabilities`.
    #[arg(long)]
    probe_server_name: Option<String>,

    /// CA PEM file for `--probe-capabilities`.
    #[arg(long)]
    probe_ca_file: Option<String>,

    /// Optional mTLS client cert PEM file for `--probe-capabilities`.
    #[arg(long)]
    probe_cert_file: Option<String>,

    /// Optional mTLS client key PEM file for `--probe-capabilities`.
    #[arg(long)]
    probe_key_file: Option<String>,
}

fn non_empty(v: Option<String>) -> Option<String> {
    v.filter(|s| !s.trim().is_empty())
}

fn init_tracing() {
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_target(true)
        .init();
}

fn main() -> Result<()> {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    let cli = Cli::parse();

    if let Some(target) = non_empty(cli.probe_capabilities) {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .context("build probe runtime")?;
        return rt.block_on(run_cli_probe(
            &target,
            cli.probe_server_name.as_deref(),
            cli.probe_ca_file.as_deref(),
            cli.probe_cert_file.as_deref(),
            cli.probe_key_file.as_deref(),
        ));
    }

    init_tracing();
    let workers = if cli.workers == 0 {
        default_worker_count()
    } else {
        cli.workers
    };
    let config = DaemonConfig {
        pool_id: cli.pool_id,
        replica_id: non_empty(cli.replica_id).unwrap_or_else(default_replica_id),
        nats_url: cli.nats_url,
        nats_ca_file: non_empty(cli.nats_ca_file),
        nats_cert_file: non_empty(cli.nats_cert_file),
        nats_key_file: non_empty(cli.nats_key_file),
        nats_creds_file: non_empty(cli.nats_creds),
        nats_tls_first: cli.nats_tls_first,
        desired_bucket: cli.desired_bucket,
        lease_bucket: cli.lease_bucket,
        metrics_stream: cli.metrics_stream,
        partition: cli.partition,
        workers,
        dialout_listen_addr: cli.dialout_listen_addr,
        dialout_ca_file: non_empty(cli.dialout_ca_file),
        dialout_cert_file: non_empty(cli.dialout_cert_file),
        dialout_key_file: non_empty(cli.dialout_key_file),
        batch: BatchConfig {
            max_points: cli.batch_max_points,
            max_bytes: cli.batch_max_bytes,
            max_age: Duration::from_millis(cli.batch_max_age_ms),
        },
        ..DaemonConfig::default()
    };

    info!(
        pool_id = %config.pool_id,
        replica_id = %config.replica_id,
        workers = config.workers,
        desired_bucket = %config.desired_bucket,
        lease_bucket = %config.lease_bucket,
        dialout_listen_addr = ?config.dialout_listen_addr,
        "starting serviceradar-gnmi-collector"
    );

    CollectorDaemon::run(config)
}

async fn run_cli_probe(
    target: &str,
    server_name: Option<&str>,
    ca_file: Option<&str>,
    cert_file: Option<&str>,
    key_file: Option<&str>,
) -> Result<()> {
    let addr = tokio::net::lookup_host(target)
        .await
        .with_context(|| format!("resolve probe target '{target}'"))?
        .next()
        .with_context(|| format!("no address resolved for '{target}'"))?;
    let sni = server_name
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| target.rsplit_once(':').map_or(target, |(h, _)| h));
    let roots = load_root_store(None, ca_file)?;
    let identity = match (cert_file, key_file) {
        (Some(c), Some(k)) => Some((std::fs::read(c)?, std::fs::read(k)?)),
        _ => None,
    };
    let report =
        probe_capabilities(addr, sni, roots, identity, None, Duration::from_secs(10)).await?;
    println!("{}", serde_json::to_string_pretty(&report)?);
    if !report.compatible {
        std::process::exit(1);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_parses_daemon_and_probe_modes() {
        let daemon = Cli::try_parse_from([
            "serviceradar-gnmi-collector",
            "--pool-id",
            "fabric-a",
            "--replica-id",
            "replica-01",
            "--nats-url",
            "tls://127.0.0.1:4222",
            "--workers",
            "2",
            "--dialout-listen-addr",
            "127.0.0.1:9339",
        ])
        .expect("daemon flags parse");
        assert_eq!(daemon.pool_id, "fabric-a");
        assert_eq!(daemon.replica_id.as_deref(), Some("replica-01"));
        assert_eq!(daemon.workers, 2);
        assert_eq!(daemon.desired_bucket, DEFAULT_DESIRED_BUCKET);
        assert_eq!(daemon.lease_bucket, DEFAULT_LEASE_BUCKET);
        assert_eq!(
            daemon.dialout_listen_addr,
            Some("127.0.0.1:9339".parse().unwrap())
        );

        let probe = Cli::try_parse_from([
            "serviceradar-gnmi-collector",
            "--probe-capabilities",
            "127.0.0.1:6030",
            "--probe-server-name",
            "leaf01.example.test",
        ])
        .expect("probe flags parse");
        assert_eq!(probe.probe_capabilities.as_deref(), Some("127.0.0.1:6030"));
        assert_eq!(
            probe.probe_server_name.as_deref(),
            Some("leaf01.example.test")
        );
    }
}
