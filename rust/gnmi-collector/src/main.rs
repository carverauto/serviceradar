// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! CLI entrypoint for `serviceradar-gnmi-collector`.

use std::{net::SocketAddr, time::Duration};

use anyhow::{Context, Result};
use clap::Parser;
use serviceradar_gnmi_collector::{
    batch::BatchConfig,
    desired::DEFAULT_DESIRED_BUCKET,
    leases::DEFAULT_LEASE_BUCKET,
    runtime::{
        CollectorDaemon, DaemonConfig, PROBE_REQUEST_SCHEMA_V1, ProbeRequest, connect_nats,
        default_replica_id, default_worker_count, run_probe_and_emit,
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

    /// Custom NATS reply inbox prefix (e.g. `_INBOX.gnmi-collector.pool-core-01`).
    #[arg(long, env = "NATS_INBOX_PREFIX")]
    nats_inbox_prefix: Option<String>,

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

    /// Expected JetStream stream for OCSF events.
    #[arg(long, env = "GNMI_EVENTS_STREAM", default_value = "events")]
    events_stream: String,

    /// Require event acknowledgements from this JetStream domain.
    #[arg(long, env = "SERVICERADAR_GNMI_NATS_DOMAIN")]
    nats_domain: Option<String>,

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

    /// Optional device UID for `--probe-capabilities` OCSF emission and grant redemption.
    #[arg(long)]
    probe_device_uid: Option<String>,

    /// Optional scoped credential grant ID redeemed over NATS for `--probe-capabilities`.
    #[arg(long)]
    probe_credential_grant_id: Option<String>,

    /// Timeout in milliseconds applied separately to credential redemption and the Capabilities RPC.
    #[arg(long, default_value_t = 10_000)]
    probe_timeout_ms: u64,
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
        nats_inbox_prefix: non_empty(cli.nats_inbox_prefix),
        desired_bucket: cli.desired_bucket,
        lease_bucket: cli.lease_bucket,
        metrics_stream: cli.metrics_stream,
        events_stream: cli.events_stream,
        nats_domain: non_empty(cli.nats_domain),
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

    if let Some(target) = non_empty(cli.probe_capabilities) {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .context("build probe runtime")?;
        return rt.block_on(run_cli_probe(
            &config,
            target,
            non_empty(cli.probe_server_name),
            non_empty(cli.probe_ca_file),
            non_empty(cli.probe_device_uid),
            non_empty(cli.probe_credential_grant_id),
            cli.probe_timeout_ms,
        ));
    }

    init_tracing();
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
    config: &DaemonConfig,
    target: String,
    server_name: Option<String>,
    ca_file: Option<String>,
    device_uid: Option<String>,
    credential_grant_id: Option<String>,
    timeout_ms: u64,
) -> Result<()> {
    let ca_pem = match ca_file {
        Some(path) => {
            Some(std::fs::read_to_string(&path).with_context(|| format!("read CA file {path}"))?)
        }
        None => None,
    };
    let nats_client = connect_nats(config, "cli-probe").await?;
    let req = ProbeRequest {
        schema: Some(PROBE_REQUEST_SCHEMA_V1.to_owned()),
        pool_id: Some(config.pool_id.clone()),
        endpoint: target,
        device_uid,
        tls_mode: Some("verified_tls".to_owned()),
        server_name,
        credential_grant_id,
        ca_pem,
        timeout_ms: Some(timeout_ms),
    };
    let (report, delivery) = run_probe_and_emit(config, &nats_client, &req).await;
    println!("{}", serde_json::to_string_pretty(&report)?);
    delivery.context("gNMI probe completed but scan event delivery failed")?;
    if !report.supported {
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
            "--probe-device-uid",
            "sr:leaf-01",
            "--probe-credential-grant-id",
            "grant-1",
        ])
        .expect("probe flags parse");
        assert_eq!(probe.probe_capabilities.as_deref(), Some("127.0.0.1:6030"));
        assert_eq!(
            probe.probe_server_name.as_deref(),
            Some("leaf01.example.test")
        );
        assert_eq!(probe.probe_device_uid.as_deref(), Some("sr:leaf-01"));
        assert_eq!(probe.probe_credential_grant_id.as_deref(), Some("grant-1"));
    }
}
