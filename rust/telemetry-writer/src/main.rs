// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! CLI entrypoint for `serviceradar-telemetry-writer`.

use std::fmt;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context as _, Result};
use clap::Parser;
use serviceradar_telemetry_writer::worker::{CnpgConfig, DEFAULT_HEALTH_PORT};
use serviceradar_telemetry_writer::{HealthProbeState, WorkerPool, WriterConfig};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::{Semaphore, watch};
use tracing::{error, info, warn};
use tracing_subscriber::EnvFilter;

const PROBE_READ_TIMEOUT: Duration = Duration::from_secs(2);
const PROBE_MAX_CONNECTIONS: usize = 32;

#[derive(Parser)]
#[command(
    name = "serviceradar-telemetry-writer",
    about = "Thread-per-core telemetry ingestion writer for ServiceRadar"
)]
struct Cli {
    /// NATS server URL.
    #[arg(long, env = "NATS_URL", default_value = "nats://127.0.0.1:4222")]
    nats_url: String,
    /// NATS TLS CA certificate path.
    #[arg(long, env = "NATS_CA_FILE")]
    nats_ca_file: Option<String>,
    /// NATS mTLS client certificate path.
    #[arg(long, env = "NATS_CERT_FILE")]
    nats_cert_file: Option<String>,
    /// NATS mTLS client private key path.
    #[arg(long, env = "NATS_KEY_FILE")]
    nats_key_file: Option<String>,
    /// Start TLS before the NATS protocol handshake.
    #[arg(long, env = "NATS_TLS_FIRST", default_value_t = false)]
    nats_tls_first: bool,
    /// NATS credentials file path.
    #[arg(long, env = "NATS_CREDS_FILE")]
    nats_creds_file: Option<String>,

    /// CNPG host (telemetry store when StarRocks is disabled).
    #[arg(long, env = "CNPG_HOST")]
    cnpg_host: Option<String>,
    #[arg(long, env = "CNPG_PORT", default_value_t = 5432)]
    cnpg_port: u16,
    /// TLS name to verify when CNPG_HOST is a pooler.
    #[arg(long, env = "CNPG_TLS_SERVER_NAME")]
    cnpg_tls_server_name: Option<String>,
    #[arg(long, env = "CNPG_DATABASE", default_value = "serviceradar")]
    cnpg_database: String,
    #[arg(long, env = "CNPG_USERNAME", default_value = "serviceradar_telemetry_writer")]
    cnpg_username: String,
    /// File holding the CNPG password.
    #[arg(long, env = "CNPG_PASSWORD_FILE")]
    cnpg_password_file: Option<String>,
    #[arg(long, env = "CNPG_SSLMODE", default_value = "verify-full")]
    cnpg_sslmode: String,
    #[arg(long, env = "CNPG_CA_FILE")]
    cnpg_ca_file: Option<String>,
    #[arg(long, env = "CNPG_CERT_FILE")]
    cnpg_cert_file: Option<String>,
    #[arg(long, env = "CNPG_KEY_FILE")]
    cnpg_key_file: Option<String>,

    /// StarRocks FE HTTP base URL; unset or empty means StarRocks is disabled.
    #[arg(long, env = "STARROCKS_FE_URL")]
    starrocks_fe_url: Option<String>,
    #[arg(long, env = "STARROCKS_DATABASE", default_value = "serviceradar")]
    starrocks_database: String,
    #[arg(long, env = "STARROCKS_USER", default_value = "root")]
    starrocks_user: String,
    #[arg(
        long,
        env = "STARROCKS_PASSWORD",
        default_value = "",
        hide_env_values = true
    )]
    starrocks_password: String,

    /// Replica identifier (defaults to HOSTNAME).
    #[arg(long)]
    replica_id: Option<String>,
    /// Worker threads (0 = one per CPU the process may run on).
    #[arg(long, default_value_t = 0)]
    workers: usize,
    /// Disable CPU pinning on Linux.
    #[arg(long, default_value_t = false)]
    no_pin_cores: bool,
    /// Ordered block IDs this replica may lease (e.g. `0-127` or `0,1,2`).
    /// Defaults to all `0..128` blocks acquired via KV leases.
    #[arg(long, env = "TELEMETRY_WRITER_ORDERED_BLOCKS")]
    ordered_blocks: Option<String>,
    /// Bind address for `/livez`, `/healthz`, and `/readyz`.
    #[arg(long, env = "HEALTH_LISTEN_ADDR", default_value_t = default_health_bind())]
    health_bind: SocketAddr,
    /// Probe `/readyz` on the configured listen address and exit 0 when ready.
    #[arg(long, default_value_t = false)]
    check_ready: bool,
}

impl fmt::Debug for Cli {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Cli")
            .field("nats_url", &self.nats_url)
            .field("cnpg_host", &self.cnpg_host)
            .field("cnpg_password_file", &self.cnpg_password_file)
            .field("starrocks_fe_url", &self.starrocks_fe_url)
            .field("starrocks_user", &self.starrocks_user)
            .field("starrocks_password", &"<redacted>")
            .field("health_bind", &self.health_bind)
            .finish_non_exhaustive()
    }
}

fn default_health_bind() -> SocketAddr {
    SocketAddr::from(([0, 0, 0, 0], DEFAULT_HEALTH_PORT))
}

fn init_tracing() {
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_target(true)
        .init();
}

fn non_empty(v: Option<String>) -> Option<String> {
    v.filter(|s| !s.trim().is_empty())
}

fn build_config(cli: Cli) -> Result<WriterConfig> {
    let mut cfg = WriterConfig::default_with_nats(cli.nats_url);
    if let Some(id) = non_empty(cli.replica_id) {
        cfg.replica_id = id;
    }
    cfg.nats_ca_file = non_empty(cli.nats_ca_file);
    cfg.nats_cert_file = non_empty(cli.nats_cert_file);
    cfg.nats_key_file = non_empty(cli.nats_key_file);
    cfg.nats_creds_file = non_empty(cli.nats_creds_file);
    cfg.nats_tls_first = cli.nats_tls_first;
    cfg.starrocks_fe_url = non_empty(cli.starrocks_fe_url).filter(|_| {
        std::env::var("STARROCKS_ENABLED")
            .map_or(true, |v| matches!(v.to_ascii_lowercase().as_str(), "true" | "1" | "yes" | "on"))
    });
    cfg.starrocks_database = cli.starrocks_database;
    cfg.starrocks_user = cli.starrocks_user;
    cfg.starrocks_password = cli.starrocks_password;
    cfg.cnpg = match non_empty(cli.cnpg_host) {
        Some(host) => {
            let password = match non_empty(cli.cnpg_password_file) {
                Some(path) => std::fs::read_to_string(&path)
                    .with_context(|| format!("failed to read CNPG_PASSWORD_FILE {path}"))?
                    .trim_end_matches(['\r', '\n'])
                    .to_owned(),
                None => std::env::var("CNPG_WRITER_PASSWORD").unwrap_or_default(),
            };
            Some(CnpgConfig {
                host,
                port: cli.cnpg_port,
                database: cli.cnpg_database,
                username: cli.cnpg_username,
                password,
                sslmode: cli.cnpg_sslmode,
                tls_server_name: non_empty(cli.cnpg_tls_server_name),
                ca_file: non_empty(cli.cnpg_ca_file),
                cert_file: non_empty(cli.cnpg_cert_file),
                key_file: non_empty(cli.cnpg_key_file),
            })
        }
        None => None,
    };
    if cfg.cnpg.is_none() {
        anyhow::bail!("CNPG_HOST is required for telemetry storage or the StarRocks trace write gate");
    }
    if cli.workers > 0 {
        cfg.worker_count = cli.workers;
    }
    if let Some(spec) = non_empty(cli.ordered_blocks) {
        cfg.ordered_block_ids = parse_ordered_blocks(&spec)?;
    }
    cfg.pin_cores = !cli.no_pin_cores;
    cfg.health_bind = cli.health_bind;
    Ok(cfg)
}

fn parse_ordered_blocks(spec: &str) -> Result<Vec<u16>> {
    let max_block = u16::from(serviceradar_telemetry_proto::BLOCK_COUNT);
    let mut blocks = Vec::new();
    for raw in spec.split(',') {
        let token = raw.trim();
        if token.is_empty() {
            continue;
        }
        if let Some((start_s, end_s)) = token.split_once('-') {
            let start: u16 = start_s
                .trim()
                .parse()
                .with_context(|| format!("invalid ordered block start in '{token}'"))?;
            let end: u16 = end_s
                .trim()
                .parse()
                .with_context(|| format!("invalid ordered block end in '{token}'"))?;
            if start > end || end >= max_block {
                anyhow::bail!(
                    "ordered block range '{token}' must satisfy 0 <= start <= end < {max_block}"
                );
            }
            blocks.extend(start..=end);
        } else {
            let id: u16 = token
                .parse()
                .with_context(|| format!("invalid ordered block id '{token}'"))?;
            if id >= max_block {
                anyhow::bail!("ordered block id {id} must be < {max_block}");
            }
            blocks.push(id);
        }
    }
    blocks.sort_unstable();
    blocks.dedup();
    Ok(blocks)
}

fn main() -> Result<()> {
    #[allow(deprecated)]
    let _ = rustls::crypto::ring::default_provider().install_default();
    let cli = Cli::parse();
    if cli.check_ready {
        return check_ready_probe(cli.health_bind);
    }
    init_tracing();
    let cfg = build_config(cli)?;
    info!(config = ?cfg, "starting telemetry writer");

    let pool = Arc::new(WorkerPool::new(cfg.clone()));
    let probe_state = pool.health_state();
    let control_pool = Arc::clone(&pool);
    let health_bind = cfg.health_bind;

    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .context("failed to build control runtime")?;
    let listener = rt
        .block_on(TcpListener::bind(health_bind))
        .with_context(|| format!("failed to bind health listener on {health_bind}"))?;
    info!(%health_bind, "health probe listener started (/livez, /healthz, /readyz)");

    let control_handle = std::thread::Builder::new()
        .name("tw-control".to_owned())
        .spawn(move || {
            rt.block_on(async move {
                let mut shutdown = control_pool.shutdown_signal();
                let probes = tokio::spawn(serve_health_probes(listener, probe_state));
                tokio::select! {
                    () = wait_for_shutdown_signal() => {
                        info!("shutdown signal received; initiating graceful drain");
                        control_pool.request_shutdown();
                    }
                    () = wait_for_flag(&mut shutdown) => {}
                }
                probes.abort();
            });
        })
        .context("failed to spawn control thread")?;

    let pool_res = pool.run();
    pool.request_shutdown();
    if control_handle.join().is_err() {
        error!("control thread panicked");
    }
    if let Err(err) = &pool_res {
        error!(error = %format!("{err:#}"), "telemetry writer stopped with an error");
    }
    pool_res
}

async fn wait_for_flag(rx: &mut watch::Receiver<bool>) {
    let _ = rx.wait_for(|v| *v).await;
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut sigterm = signal(SignalKind::terminate()).ok();
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = async {
                match sigterm.as_mut() {
                    Some(s) => { s.recv().await; }
                    None => std::future::pending::<()>().await,
                }
            } => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

async fn serve_health_probes(listener: TcpListener, state: Arc<HealthProbeState>) {
    let limit = Arc::new(Semaphore::new(PROBE_MAX_CONNECTIONS));
    loop {
        let (mut stream, _) = match listener.accept().await {
            Ok(conn) => conn,
            Err(err) => {
                warn!(error = %err, "health probe accept failed");
                tokio::time::sleep(Duration::from_millis(50)).await;
                continue;
            }
        };
        let Ok(permit) = Arc::clone(&limit).try_acquire_owned() else {
            drop(stream);
            continue;
        };
        let state = Arc::clone(&state);
        tokio::spawn(async move {
            let _permit = permit;
            let mut req_buf = [0u8; 512];
            let n = match tokio::time::timeout(PROBE_READ_TIMEOUT, stream.read(&mut req_buf)).await
            {
                Ok(Ok(n)) => n,
                _ => return,
            };
            let req = std::str::from_utf8(&req_buf[..n]).unwrap_or("");
            let path = req
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().nth(1))
                .unwrap_or("/");
            let (status, body) = match path {
                "/readyz" => {
                    let report = state.report();
                    let code = if report.ready {
                        "200 OK"
                    } else {
                        "503 Service Unavailable"
                    };
                    (
                        code,
                        serde_json::to_string(&report).unwrap_or_else(|_| "{}".to_owned()),
                    )
                }
                "/livez" | "/healthz" | "/" => {
                    let report = state.report();
                    (
                        "200 OK",
                        serde_json::to_string(&report).unwrap_or_else(|_| "{}".to_owned()),
                    )
                }
                _ => ("404 Not Found", "{\"error\":\"not found\"}".to_owned()),
            };
            let resp = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ =
                tokio::time::timeout(PROBE_READ_TIMEOUT, stream.write_all(resp.as_bytes())).await;
        });
    }
}

/// Address to probe for a listener bound to `bind`: a wildcard bind is
/// reached over loopback of the same family.
fn probe_target(bind: SocketAddr) -> SocketAddr {
    let ip = match bind.ip() {
        IpAddr::V4(v4) if v4.is_unspecified() => IpAddr::V4(Ipv4Addr::LOCALHOST),
        IpAddr::V6(v6) if v6.is_unspecified() => IpAddr::V6(Ipv6Addr::LOCALHOST),
        ip => ip,
    };
    SocketAddr::new(ip, bind.port())
}

fn check_ready_probe(bind: SocketAddr) -> Result<()> {
    use std::io::{Read, Write};
    use std::net::TcpStream;

    let addr = probe_target(bind);
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(2))
        .with_context(|| format!("failed to connect to readiness endpoint at {addr}"))?;
    stream.set_read_timeout(Some(Duration::from_secs(2)))?;
    stream.set_write_timeout(Some(Duration::from_secs(2)))?;
    stream.write_all(b"GET /readyz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")?;
    let mut buf = [0u8; 256];
    let n = stream.read(&mut buf)?;
    let head = std::str::from_utf8(&buf[..n]).unwrap_or("");
    if head.starts_with("HTTP/1.1 200") || head.starts_with("HTTP/1.0 200") {
        Ok(())
    } else {
        anyhow::bail!(
            "readiness probe not ready: {}",
            head.lines().next().unwrap_or("")
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_rejects_removed_skip_cutover_gate_flag() {
        let parsed = Cli::try_parse_from(["serviceradar-telemetry-writer", "--skip-cutover-gate"]);
        assert!(
            parsed.is_err(),
            "--skip-cutover-gate must not be a CLI flag"
        );
    }

    #[test]
    fn parse_ordered_blocks_accepts_lists_and_ranges_and_rejects_out_of_bounds() {
        assert_eq!(
            parse_ordered_blocks("3, 0-2, 2, 127").unwrap(),
            vec![0, 1, 2, 3, 127]
        );
        assert!(parse_ordered_blocks("128").is_err());
        assert!(parse_ordered_blocks("5-2").is_err());
        assert!(parse_ordered_blocks("0-128").is_err());
    }
}
