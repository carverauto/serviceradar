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

use anyhow::{Context, Result};
use clap::Parser;
use config_bootstrap::{Bootstrap, BootstrapOptions, ConfigFormat};
use env_logger::Env;
use futures::Stream;
use log::{info, warn};
#[cfg(test)]
use serde::Serialize;
use serviceradar_cert_policy::{nats_stream, nats_stream_limit};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Once};
use std::time::Duration;
use std::{fs, net::SocketAddr, path::Path, path::PathBuf};

use tonic::{
    Request, Response, Status,
    transport::{Certificate, Identity, Server, ServerTlsConfig},
};
use tonic_health::server::health_reporter;
use tonic_reflection::server::Builder as ReflectionBuilder;

mod catalog_store;
mod config;
mod engine;
mod metrics;
mod msg_id;
mod publisher;
#[cfg(test)]
mod receiver;
#[cfg(test)]
mod record;
mod spool;
mod udp;
#[cfg(test)]
mod wire;
use config::{Config, OutputFormat, SecurityMode};

pub mod serviceradar {
    pub mod edge {
        pub mod v1 {
            tonic::include_proto!("serviceradar.edge.v1");
        }
    }
}

pub mod netperf {
    pub mod v1 {
        tonic::include_proto!("netperf.v1");
    }
}

pub mod monitoring {
    tonic::include_proto!("monitoring");
}
use monitoring::agent_service_server::{AgentService, AgentServiceServer};

const FILE_DESCRIPTOR_SET_MONITORING: &[u8] =
    include_bytes!(concat!(env!("OUT_DIR"), "/monitoring_descriptor.bin"));

#[derive(Parser, Debug)]
#[command(name = "serviceradar-trapd")]
#[command(about = "ServiceRadar SNMP Trap Receiver", long_about = None)]
struct Cli {
    /// Path to configuration file
    #[arg(short, long, env = "TRAPD_CONFIG")]
    config: Option<String>,
}

#[cfg(test)]
#[derive(Default, Serialize)]
struct Varbind {
    oid: String,
    value: String,
    #[serde(rename = "type")]
    value_type: &'static str,
    /// The exact bytes in hex, when `value` does not show them exactly.
    #[serde(skip_serializing_if = "Option::is_none")]
    raw: Option<String>,
}

#[cfg(test)]
#[derive(Serialize)]
struct TrapMessage {
    source: String,
    source_ip: String,
    version: String,
    body: String,
    varbinds: Vec<Varbind>,
    attributes: record::Attributes,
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

    info!(
        "Starting trap receiver on {} (format={:?}, partition={}, workers={}, state_dir={})",
        cfg.listen_addr, cfg.output_format, cfg.partition, cfg.workers, cfg.state_dir
    );
    if cfg.workers > 1 {
        warn!(
            "workers={} requested; SO_REUSEPORT hashes 4-tuple without a source-address BPF filter and may reorder traps from multi-port senders",
            cfg.workers
        );
    }

    if cfg.grpc_listen_addr.is_some() {
        let grpc_cfg = cfg.clone();
        tokio::spawn(async move {
            if let Err(e) = start_grpc_server(grpc_cfg).await {
                warn!("gRPC server error: {e:#}");
            }
        });
    }

    let metrics = Arc::new(metrics::Metrics::default());
    let state_dir = PathBuf::from(&cfg.state_dir);
    let catalog_manager = Arc::new(catalog_store::CatalogManager::load(
        &state_dir,
        cfg.shipped_catalog_path.as_deref().map(Path::new),
        Arc::clone(&metrics),
    )?);
    let spool = spool::DiskSpool::open(&state_dir, cfg.spool_max_bytes)?;

    let listen_addr: SocketAddr = cfg
        .listen_addr
        .parse()
        .with_context(|| format!("invalid listen_addr {}", cfg.listen_addr))?;
    let reuse_port = cfg.workers > 1;
    let mut receivers = Vec::with_capacity(cfg.workers);
    for _ in 0..cfg.workers {
        receivers.push(udp::UdpBatchReceiver::bind(
            listen_addr,
            cfg.rcvbuf_bytes,
            reuse_port,
            &metrics,
        )?);
    }

    let creds_path = cfg.nats_creds_path();
    let mut options = serviceradar_cert_policy::nats::prefer_hybrid_key_exchange(
        async_nats::ConnectOptions::new(),
    );
    if let Some(creds_path) = &creds_path {
        options = options.credentials_file(creds_path).await?;
    }
    let security = cfg.nats_security.as_ref();
    let ca = security.and_then(|sec| sec.ca_file.as_ref().map(|path| sec.resolve_path(path)));
    let cert = security.and_then(|sec| sec.cert_file.as_ref().map(|path| sec.resolve_path(path)));
    let key = security.and_then(|sec| sec.key_file.as_ref().map(|path| sec.resolve_path(path)));
    if security.is_some_and(|sec| matches!(sec.mode, SecurityMode::Mtls)) {
        if let Some(ca) = &ca {
            options = options.add_root_certificates(ca.clone());
        }
        if let (Some(cert), Some(key)) = (&cert, &key) {
            options = options.add_client_certificate(cert.clone(), key.clone());
        }
    }
    anyhow::ensure!(
        security.is_none_or(|sec| (sec.cert_policy_file.is_none()
            && sec.cert_policy_local_leaf_file.is_none())
            || matches!(sec.mode, SecurityMode::Mtls)),
        "managed certificate policy requires mTLS mode"
    );
    let policy_file = security
        .and_then(|sec| sec.cert_policy_file.as_deref())
        .map(std::path::Path::new);
    let (nats_client, cert_policy) = serviceradar_cert_policy::nats::connect(
        options,
        &cfg.nats_url,
        policy_file,
        security
            .and_then(|sec| sec.cert_policy_local_leaf_file.as_deref())
            .map(std::path::Path::new),
        ca.as_deref(),
        cert.as_deref(),
        key.as_deref(),
    )
    .await
    .map_err(anyhow::Error::from_boxed)?;
    let js = if let Some(domain) = &cfg.nats_domain {
        async_nats::jetstream::with_domain(nats_client.clone(), domain)
    } else {
        async_nats::jetstream::new(nats_client.clone())
    };

    prepare_output_stream(&js, &cfg).await?;

    if let (Some(kv_bucket), Some(kv_key), Some(obj_bucket)) = (
        cfg.operator_kv_bucket.clone(),
        cfg.operator_kv_key.clone(),
        cfg.operator_object_bucket.clone(),
    ) {
        let mgr = Arc::clone(&catalog_manager);
        let watch_js = js.clone();
        tokio::spawn(async move {
            catalog_store::watch_operator_layer(mgr, watch_js, kv_bucket, kv_key, obj_bucket).await;
        });
    }

    let reported = Arc::clone(&metrics);
    let metrics_instance = cfg.instance_name();
    let metrics_subject = cfg.metrics_subject();
    let metrics_interval = Duration::from_secs(cfg.metrics_interval_secs.max(1));
    tokio::spawn(async move {
        reported
            .report_loop(
                metrics_instance,
                metrics_interval,
                nats_client,
                metrics_subject,
            )
            .await;
    });

    let (pub_tx, pub_rx) = tokio::sync::mpsc::channel(1024);
    let transport: Arc<dyn publisher::BatchTransport> = Arc::new(
        publisher::JetStreamTransport::new(js, cert_policy.map(Arc::new)),
    );
    let mut outcome_rxs = Vec::with_capacity(receivers.len());
    let (outcome_tx, outcome_rx) = tokio::sync::mpsc::unbounded_channel();
    outcome_rxs.push(outcome_rx);
    let extra_workers = receivers.len().saturating_sub(1);

    let shutdown = Arc::new(AtomicBool::new(false));
    let shutdown_sig = Arc::clone(&shutdown);
    tokio::spawn(async move {
        wait_for_shutdown_signal().await;
        info!("shutdown signal received; sealing open batches and flushing spool");
        shutdown_sig.store(true, Ordering::Relaxed);
    });

    let pub_metrics = Arc::clone(&metrics);
    let publisher_handle = tokio::spawn(publisher::run_publisher(
        transport,
        spool,
        pub_metrics,
        pub_rx,
        outcome_tx,
    ));

    let mut worker_handles = Vec::with_capacity(receivers.len());
    let mut first_outcome = outcome_rxs.pop();
    for (idx, rx_sock) in receivers.into_iter().enumerate() {
        let w_cfg = cfg.clone();
        let w_metrics = Arc::clone(&metrics);
        let w_catalog = catalog_manager.subscribe();
        let w_pub_tx = pub_tx.clone();
        let w_shutdown = Arc::clone(&shutdown);
        let w_outcome_rx = if idx == 0 {
            first_outcome.take().unwrap()
        } else {
            let (_unused_tx, unused_rx) = tokio::sync::mpsc::unbounded_channel();
            unused_rx
        };
        let handle = std::thread::Builder::new()
            .name(format!("trapd-worker-{idx}"))
            .spawn(move || {
                engine::run_worker(
                    rx_sock,
                    w_cfg,
                    w_metrics,
                    w_catalog,
                    w_pub_tx,
                    w_outcome_rx,
                    w_shutdown,
                );
            })
            .context("failed to spawn trapd worker thread")?;
        worker_handles.push(handle);
    }
    if extra_workers > 0 {
        warn!("inform outcome forwarding currently binds to worker 0 when workers > 1");
    }
    drop(pub_tx);

    for handle in worker_handles {
        let _ = handle.join();
    }
    let _ = publisher_handle.await;
    Ok(())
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

fn ensure_rustls_provider_installed() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

/// Whether an existing stream `pattern` subject already covers `subject` under
/// NATS wildcard semantics (`*` = one token, `>` = tail). Used to skip a literal
/// subject append that is already covered (e.g. `logs.snmp` under `logs.>`):
/// appending it anyway makes JetStream reject the STREAM.UPDATE with a
/// subject-overlap error (10052) — exactly fj #4303.
fn subject_covers(pattern: &str, subject: &str) -> bool {
    let pattern_tokens: Vec<&str> = pattern.split('.').collect();
    let subject_tokens: Vec<&str> = subject.split('.').collect();

    let mut subject_index = 0;
    for (idx, token) in pattern_tokens.iter().enumerate() {
        match *token {
            ">" => return idx == pattern_tokens.len() - 1,
            "*" => {
                if subject_index >= subject_tokens.len() {
                    return false;
                }
                subject_index += 1;
            }
            literal => {
                if subject_index >= subject_tokens.len() || subject_tokens[subject_index] != literal
                {
                    return false;
                }
                subject_index += 1;
            }
        }
    }

    subject_index == subject_tokens.len()
}

#[cfg(test)]
mod subject_covers_tests {
    use super::subject_covers;

    #[test]
    fn wildcard_covers_literals() {
        // the #4303/#4302 cases: the events stream's `logs.>` already owns these,
        // so the literal append must be skipped (no overlapping STREAM.UPDATE).
        assert!(subject_covers("logs.>", "logs.snmp"));
        assert!(subject_covers("logs.>", "logs.syslog"));
        assert!(subject_covers("logs.>", "logs.snmp.partition-a"));
        assert!(subject_covers("logs.*", "logs.snmp"));
        assert!(subject_covers("logs.snmp", "logs.snmp"));
    }

    #[test]
    fn does_not_cover_unrelated_or_narrower() {
        assert!(!subject_covers("otel.>", "logs.snmp"));
        assert!(!subject_covers("logs.snmp", "logs.syslog"));
        assert!(!subject_covers("logs.*", "logs.snmp.extra"));
        // a literal pattern must not be treated as covering the wildcard
        assert!(!subject_covers("logs.snmp", "logs.>"));
    }
}

// Only legacy JSON uses the shared events stream. The SNMP_TRAPS stream
// for otlp-v1 is managed by Core.
async fn prepare_output_stream(js: &async_nats::jetstream::Context, cfg: &Config) -> Result<()> {
    if cfg.output_format == OutputFormat::LegacyJson {
        let size = nats_stream_limit::configured_max_bytes(&cfg.stream_name, |name| std::env::var_os(name))
            .map_err(anyhow::Error::from_boxed)?;
        if let Err(e) = ensure_stream(js, cfg, size).await {
            warn!("failed to ensure stream {}: {e:#}", cfg.stream_name);
        }
    }
    Ok(())
}

/// Creates the stream or adapts the existing one. `max_bytes` is the size the
/// operator set for it, if any.
async fn ensure_stream(
    js: &async_nats::jetstream::Context,
    cfg: &Config,
    max_bytes: Option<i64>,
) -> Result<()> {
    match js.get_stream(&cfg.stream_name).await {
        Ok(mut stream) => {
            let info = stream.info().await?;
            let mut updated_config = info.config.clone();
            let mut changed = false;

            // Skip the append when an existing subject (e.g. the `logs.>` wildcard on
            // the shared `events` stream) already covers ours — a literal `logs.snmp`
            // append would self-overlap and JetStream rejects the UPDATE (10052, #4303).
            if !updated_config
                .subjects
                .iter()
                .any(|existing| subject_covers(existing, &cfg.subject))
            {
                updated_config.subjects.push(cfg.subject.clone());
                changed = true;
            }
            if updated_config.num_replicas != cfg.stream_replicas {
                updated_config.num_replicas = cfg.stream_replicas;
                changed = true;
            }

            if changed {
                match js.update_stream(updated_config).await {
                    Ok(_) => {}
                    Err(err) if nats_stream::update_refused(&err) => {
                        nats_stream::require_stream_covers(
                            js,
                            &cfg.stream_name,
                            std::slice::from_ref(&cfg.subject),
                        )
                        .await
                        .map_err(anyhow::Error::from_boxed)?;
                        warn!(
                            "stream '{}' configuration is managed elsewhere (update: {err}); using it as it is",
                            cfg.stream_name
                        );
                    }
                    Err(err) => return Err(err.into()),
                }
            }
        }
        Err(_) => {
            let stream_config = async_nats::jetstream::stream::Config {
                name: cfg.stream_name.clone(),
                subjects: vec![cfg.subject.clone()],
                storage: async_nats::jetstream::stream::StorageType::File,
                num_replicas: cfg.stream_replicas,
                max_bytes: max_bytes.unwrap_or(nats_stream_limit::DEFAULT_MAX_BYTES),
                ..Default::default()
            };
            js.get_or_create_stream(stream_config)
                .await
                .with_context(|| {
                    format!(
                        "stream '{}' for subject '{}' could not be created",
                        cfg.stream_name, cfg.subject
                    )
                })?;
        }
    }

    match nats_stream_limit::limit_stream(js, &cfg.stream_name, max_bytes).await {
        Ok(Some(change)) => info!("{change}"),
        Ok(None) => {}
        Err(e) => warn!("stream size limit not applied: {e}"),
    }

    Ok(())
}

#[cfg(test)]
mod stream_tests;

#[cfg(test)]
const SYS_UP_TIME_OID: &str = "1.3.6.1.2.1.1.3.0";
#[cfg(test)]
const SNMP_TRAP_OID: &str = "1.3.6.1.6.3.1.1.4.1.0";

/// The community string is a device credential, so it is never published:
/// neither the message's own nor the one a proxy forwards as a varbind (RFC 3584).
#[cfg(test)]
fn build_message(trap: &snmp_trap::Trap<'_>, addr: SocketAddr) -> TrapMessage {
    let version = match trap.version {
        snmp_trap::Version::V1 => "V1",
        snmp_trap::Version::V2c => "V2C",
    }
    .to_string();
    let mut varbinds = Vec::new();
    let mut undecoded = None;
    for varbind in trap.varbinds.clone() {
        match varbind {
            Ok(varbind) if varbind.value == snmp_trap::Value::Withheld => {}
            Ok(varbind) => varbinds.push(Varbind {
                oid: varbind.oid.to_string(),
                value: record::readable(&varbind),
                value_type: record::type_name(varbind.value_type),
                raw: record::raw(&varbind.value).map(hex::encode),
            }),
            Err(stopped) => undecoded = Some(stopped),
        }
    }
    let source = addr.to_string();
    let source_ip = addr.ip().to_string();
    let trap_oid = trap.oid().map(|oid| oid.to_string());
    let body = format_trap_body(&source_ip, trap_oid.as_deref(), &varbinds);
    TrapMessage {
        source,
        source_ip,
        version,
        body,
        varbinds,
        attributes: record::Attributes::new(trap, undecoded),
    }
}

#[cfg(test)]
fn format_trap_body(source_ip: &str, trap_oid: Option<&str>, varbinds: &[Varbind]) -> String {
    let detail = varbinds.iter().find_map(human_varbind_text);

    match (trap_oid, detail) {
        (Some(oid), Some(text)) if !text.is_empty() => {
            format!("SNMP trap {oid} from {source_ip}: {text}")
        }
        (Some(oid), _) => format!("SNMP trap {oid} from {source_ip}"),
        (_, Some(text)) if !text.is_empty() => format!("SNMP trap from {source_ip}: {text}"),
        _ => format!("SNMP trap from {source_ip}"),
    }
}

#[cfg(test)]
fn human_varbind_text(varbind: &Varbind) -> Option<String> {
    if oid_matches(&varbind.oid, SYS_UP_TIME_OID) || oid_matches(&varbind.oid, SNMP_TRAP_OID) {
        return None;
    }
    let value = varbind.value.trim();
    if value.is_empty() || unhelpful_snmp_value(value) {
        return None;
    }
    let stripped = strip_snmp_type_prefix(&varbind.value);
    if stripped.is_empty() || unhelpful_snmp_value(&stripped) {
        None
    } else {
        Some(stripped)
    }
}

#[cfg(test)]
fn oid_matches(oid: &str, expected: &str) -> bool {
    oid.trim_start_matches('.') == expected
}

#[cfg(test)]
fn unhelpful_snmp_value(value: &str) -> bool {
    let trimmed = value.trim();
    trimmed.chars().all(|ch| ch.is_ascii_digit())
        || trimmed.to_ascii_uppercase().starts_with("TIMETICKS")
        || trimmed.to_ascii_uppercase().starts_with("COUNTER32")
        || trimmed.to_ascii_uppercase().starts_with("COUNTER64")
        || trimmed.to_ascii_uppercase().starts_with("INTEGER")
        || trimmed.to_ascii_uppercase().starts_with("UNSIGNED32")
        || trimmed.to_ascii_uppercase().starts_with("BOOLEAN")
        || trimmed.eq_ignore_ascii_case("NULL")
}

#[cfg(test)]
fn strip_snmp_type_prefix(value: &str) -> String {
    match value.split_once(": ") {
        Some((_, rest)) => rest.trim().to_string(),
        None => value.trim().to_string(),
    }
}

#[derive(Debug, Default)]
struct TrapdAgentService;

#[tonic::async_trait]
impl AgentService for TrapdAgentService {
    type StreamResultsStream =
        Pin<Box<dyn Stream<Item = Result<monitoring::ResultsChunk, Status>> + Send + 'static>>;
    async fn get_status(
        &self,
        request: Request<monitoring::StatusRequest>,
    ) -> Result<Response<monitoring::StatusResponse>, Status> {
        let req = request.into_inner();
        let start = std::time::Instant::now();
        let msg = serde_json::json!({
            "status": "operational",
            "message": "trapd is operational",
        });
        let data = serde_json::to_vec(&msg).unwrap_or_default();
        Ok(Response::new(monitoring::StatusResponse {
            available: true,
            message: data,
            service_name: req.service_name,
            service_type: req.service_type,
            response_time: start.elapsed().as_nanos() as i64,
            agent_id: req.agent_id,
            gateway_id: req.gateway_id,
            sidecars: vec![],
        }))
    }

    async fn get_results(
        &self,
        request: Request<monitoring::ResultsRequest>,
    ) -> Result<Response<monitoring::ResultsResponse>, Status> {
        let req = request.into_inner();
        let start = std::time::Instant::now();
        Ok(Response::new(monitoring::ResultsResponse {
            available: true,
            data: vec![],
            service_name: req.service_name,
            service_type: req.service_type,
            response_time: start.elapsed().as_nanos() as i64,
            agent_id: req.agent_id,
            gateway_id: req.gateway_id,
            timestamp: std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_secs() as i64,
            current_sequence: "1".to_string(),
            has_new_data: false,
            sweep_completion: None,
            execution_id: String::new(),
            sweep_group_id: String::new(),
        }))
    }

    async fn stream_results(
        &self,
        request: Request<monitoring::ResultsRequest>,
    ) -> Result<Response<Self::StreamResultsStream>, Status> {
        let _req = request.into_inner();

        // Create an empty stream for now - in a real implementation this would
        // stream actual results data in chunks
        let stream = futures::stream::empty();

        Ok(Response::new(Box::pin(stream)))
    }
}

async fn start_grpc_server(cfg: Config) -> Result<()> {
    let addr: std::net::SocketAddr = match cfg.grpc_listen_addr {
        Some(ref a) => a.parse()?,
        None => return Ok(()),
    };

    match resolve_grpc_server_transport(&cfg)? {
        GrpcServerTransport::Mtls {
            cert_path,
            key_path,
            ca_path,
            policy_path,
        } => {
            if let Some(policy_file) = policy_path {
                let incoming = serviceradar_cert_policy::server::Config {
                    policy_file,
                    ca_file: ca_path,
                    cert_file: cert_path,
                    key_file: key_path,
                }
                .bind(addr)
                .await
                .map_err(anyhow::Error::from_boxed)?;
                return serve_with_tls(addr, None, Some(incoming)).await;
            }
            let cert = fs::read(&cert_path)?;
            let key = fs::read(&key_path)?;
            let identity = Identity::from_pem(cert, key);
            let ca = Certificate::from_pem(fs::read(&ca_path)?);
            let tls = ServerTlsConfig::new().identity(identity).client_ca_root(ca);
            serve_with_tls(addr, Some(tls), None).await
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum GrpcServerTransport {
    Mtls {
        cert_path: PathBuf,
        key_path: PathBuf,
        ca_path: PathBuf,
        policy_path: Option<PathBuf>,
    },
}

fn resolve_grpc_server_transport(cfg: &Config) -> Result<GrpcServerTransport> {
    let sec = cfg
        .grpc_security
        .as_ref()
        .ok_or_else(|| anyhow::anyhow!("grpc_security is required when grpc_listen_addr is set"))?;

    match sec.mode {
        SecurityMode::None => {
            anyhow::bail!("grpc_security.mode \"none\" is not allowed when grpc_listen_addr is set")
        }
        SecurityMode::Mtls => Ok(GrpcServerTransport::Mtls {
            policy_path: sec.cert_policy_file.as_ref().map(PathBuf::from),
            cert_path: sec
                .cert_file
                .as_ref()
                .map(|p| sec.resolve_path(p))
                .ok_or_else(|| anyhow::anyhow!("missing trapd gRPC cert_file"))?,
            key_path: sec
                .key_file
                .as_ref()
                .map(|p| sec.resolve_path(p))
                .ok_or_else(|| anyhow::anyhow!("missing trapd gRPC key_file"))?,
            ca_path: sec
                .client_ca_path()
                .ok_or_else(|| anyhow::anyhow!("missing trapd gRPC client_ca_file or ca_file"))?,
        }),
    }
}

async fn serve_with_tls(
    addr: SocketAddr,
    tls: Option<ServerTlsConfig>,
    incoming: Option<serviceradar_cert_policy::server::Incoming>,
) -> Result<()> {
    let service = TrapdAgentService;
    let (health_reporter, health_service) = health_reporter();
    health_reporter
        .set_serving::<AgentServiceServer<TrapdAgentService>>()
        .await;

    let reflection_service = ReflectionBuilder::configure()
        .register_encoded_file_descriptor_set(FILE_DESCRIPTOR_SET_MONITORING)
        .build_v1()?;

    let mut builder = Server::builder();
    if let Some(tls) = tls {
        builder = builder.tls_config(tls)?;
    }
    let router = builder
        .add_service(health_service)
        .add_service(AgentServiceServer::new(service))
        .add_service(reflection_service);
    match incoming {
        Some(incoming) => router.serve_with_incoming(incoming).await,
        None => router.serve(addr).await,
    }
    .context("trapd gRPC server failed")
}

fn resolve_config_path(cli_config: Option<&str>, env_config: Option<&str>) -> String {
    cli_config
        .filter(|value| !value.trim().is_empty())
        .or_else(|| env_config.filter(|value| !value.trim().is_empty()))
        .unwrap_or("/etc/serviceradar/trapd.json")
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::SecurityConfig;

    fn base_config() -> Config {
        crate::config::test_base_config()
    }

    #[test]
    fn resolve_grpc_server_transport_rejects_none_mode() {
        let mut cfg = base_config();
        if let Some(sec) = cfg.grpc_security.as_mut() {
            sec.mode = SecurityMode::None;
        }

        let err = resolve_grpc_server_transport(&cfg).expect_err("expected validation error");
        assert!(
            err.to_string().contains("grpc_security.mode \"none\""),
            "expected none-mode error, got {err}"
        );
    }

    #[test]
    fn resolve_grpc_server_transport_resolves_mtls_paths() {
        let mut cfg = base_config();
        cfg.grpc_security = Some(SecurityConfig {
            cert_policy_file: None,
            cert_policy_local_leaf_file: None,
            mode: SecurityMode::Mtls,
            cert_dir: Some("/etc/serviceradar/certs".into()),
            cert_file: Some("trapd.pem".into()),
            key_file: Some("trapd-key.pem".into()),
            ca_file: Some("root.pem".into()),
            client_ca_file: Some("client-root.pem".into()),
        });

        let transport =
            resolve_grpc_server_transport(&cfg).expect("expected mtls transport resolution");

        assert_eq!(
            transport,
            GrpcServerTransport::Mtls {
                cert_path: Path::new("/etc/serviceradar/certs/trapd.pem").to_path_buf(),
                key_path: Path::new("/etc/serviceradar/certs/trapd-key.pem").to_path_buf(),
                ca_path: Path::new("/etc/serviceradar/certs/client-root.pem").to_path_buf(),
                policy_path: None,
            }
        );
    }
}

#[cfg(test)]
mod trap_body_tests {
    use super::{Varbind, format_trap_body};

    #[test]
    fn prefers_trap_oid_and_octet_string_over_sys_uptime() {
        let varbinds = vec![
            Varbind {
                oid: "1.3.6.1.2.1.1.3.0".into(),
                value: "TIMETICKS: 38611538".into(),
                ..Default::default()
            },
            Varbind {
                oid: "1.3.6.1.6.3.1.1.4.1.0".into(),
                value: "OBJECT IDENTIFIER: 1.3.6.1.6.3.1.1.5.3".into(),
                ..Default::default()
            },
            Varbind {
                oid: "1.3.6.1.2.1.2.2.1.2.1".into(),
                value: "OCTET STRING: GigabitEthernet0/1".into(),
                ..Default::default()
            },
        ];

        assert_eq!(
            format_trap_body("192.168.1.10", Some("1.3.6.1.6.3.1.1.5.3"), &varbinds),
            "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.168.1.10: GigabitEthernet0/1"
        );
    }

    #[test]
    fn falls_back_to_source_when_only_timeticks_are_present() {
        let varbinds = vec![Varbind {
            oid: "1.3.6.1.2.1.1.3.0".into(),
            value: "TIMETICKS: 38611538".into(),
            ..Default::default()
        }];

        assert_eq!(
            format_trap_body("10.0.0.8", None, &varbinds),
            "SNMP trap from 10.0.0.8"
        );
    }

    #[test]
    fn skips_an_empty_octet_string_for_the_next_text() {
        let varbinds = vec![
            Varbind {
                oid: "1.3.6.1.2.1.31.1.1.1.18.7".into(),
                value: "OCTET STRING: ".into(),
                ..Default::default()
            },
            Varbind {
                oid: "1.3.6.1.2.1.2.2.1.2.7".into(),
                value: "OCTET STRING: Port 7".into(),
                ..Default::default()
            },
        ];

        assert_eq!(
            format_trap_body("192.0.2.20", Some("1.3.6.1.6.3.1.1.5.3"), &varbinds),
            "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.20: Port 7"
        );
    }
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
