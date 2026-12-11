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
use serde::Serialize;
use std::pin::Pin;
use std::sync::Once;
use std::{fs, net::SocketAddr, path::PathBuf};
use tokio::net::UdpSocket;

use tonic::{
    Request, Response, Status,
    transport::{Certificate, Identity, Server, ServerTlsConfig},
};
use tonic_health::server::health_reporter;
use tonic_reflection::server::Builder as ReflectionBuilder;

mod config;
use config::{Config, SecurityMode};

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

#[derive(Serialize)]
struct Varbind {
    oid: String,
    value: String,
}

#[derive(Serialize)]
struct TrapMessage {
    source: String,
    source_ip: String,
    version: String,
    community: String,
    body: String,
    varbinds: Vec<Varbind>,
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
    wait_for_nats_if_configured().await?;
    let pinned_path = config_bootstrap::pinned_path_from_env();
    let mut bootstrap = Bootstrap::new(BootstrapOptions {
        service_name: "trapd".to_string(),
        config_path: config_path.clone(),
        format: ConfigFormat::Json,
        pinned_path: pinned_path.clone(),
    })
    .await?;
    let cfg: Config = bootstrap.load().await?;
    cfg.validate()?;

    info!("Starting trap receiver on {}", cfg.listen_addr);

    if cfg.grpc_listen_addr.is_some() {
        let grpc_cfg = cfg.clone();
        tokio::spawn(async move {
            if let Err(e) = start_grpc_server(grpc_cfg).await {
                warn!("gRPC server error: {e:#}");
            }
        });
    }

    let socket = UdpSocket::bind(&cfg.listen_addr).await?;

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
        async_nats::jetstream::with_domain(nats_client, domain)
    } else {
        async_nats::jetstream::new(nats_client)
    };

    if let Err(e) = ensure_stream(&js, &cfg).await {
        warn!("failed to ensure stream {}: {e}", cfg.stream_name);
    }

    let mut buf = vec![0u8; 65535];
    loop {
        let (len, addr) = socket.recv_from(&mut buf).await?;
        let data = &buf[..len];
        match snmp2::Pdu::from_bytes(data) {
            Ok(pdu) => {
                if cert_policy
                    .as_ref()
                    .is_some_and(|guard| guard.ensure_authorized().is_err())
                {
                    warn!("NATS peer certificate policy unavailable; trap delivery blocked");
                    continue;
                }
                let msg = build_message(&pdu, addr);
                let payload = serde_json::to_vec(&msg)?;
                if let Err(e) = js.publish(cfg.subject.clone(), payload.into()).await?.await {
                    warn!("Failed to publish trap: {e}");
                }
            }
            Err(e) => {
                warn!("Failed to parse SNMP trap from {addr}: {e}");
            }
        }
    }
}

fn ensure_rustls_provider_installed() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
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

async fn ensure_stream(js: &async_nats::jetstream::Context, cfg: &Config) -> Result<()> {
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
                js.update_stream(updated_config).await?;
            }
        }
        Err(_) => {
            let stream_config = async_nats::jetstream::stream::Config {
                name: cfg.stream_name.clone(),
                subjects: vec![cfg.subject.clone()],
                storage: async_nats::jetstream::stream::StorageType::File,
                num_replicas: cfg.stream_replicas,
                ..Default::default()
            };
            js.get_or_create_stream(stream_config).await?;
        }
    }

    Ok(())
}

const SYS_UP_TIME_OID: &str = "1.3.6.1.2.1.1.3.0";
const SNMP_TRAP_OID: &str = "1.3.6.1.6.3.1.1.4.1.0";

fn build_message(pdu: &snmp2::Pdu<'_>, addr: SocketAddr) -> TrapMessage {
    let version = match pdu.version() {
        Ok(v) => format!("{v:?}"),
        Err(_) => "unknown".to_string(),
    };
    let community = String::from_utf8_lossy(pdu.community).into_owned();
    let mut varbinds = Vec::new();
    for (oid, value) in pdu.varbinds.clone() {
        varbinds.push(Varbind {
            oid: format!("{oid}"),
            value: format_snmp_value(&value),
        });
    }
    let source = addr.to_string();
    let source_ip = addr.ip().to_string();
    let body = format_trap_body(&source_ip, &varbinds);
    TrapMessage {
        source,
        source_ip,
        version,
        community,
        body,
        varbinds,
    }
}

/// Reader-backed values are lazy ASN.1 slices. Never recurse into their Debug
/// implementation: a UDP varbind can nest readers to exhaust the stack or heap.
fn format_snmp_value(value: &snmp2::Value<'_>) -> String {
    use snmp2::Value;
    let omitted = |label: &str, reader: &snmp2::AsnReader<'_>| {
        format!("{label}: ({} bytes omitted)", reader.bytes_left())
    };
    match value {
        Value::Boolean(v) => format!("BOOLEAN: {v}"),
        Value::Integer(v) => format!("INTEGER: {v}"),
        Value::OctetString(v) => format!("OCTET STRING: {}", String::from_utf8_lossy(v)),
        Value::ObjectIdentifier(v) => format!("OBJECT IDENTIFIER: {v}"),
        Value::Null => "NULL".to_string(),
        Value::IpAddress([a, b, c, d]) => format!("IP ADDRESS: {a}.{b}.{c}.{d}"),
        Value::Counter32(v) => format!("COUNTER32: {v}"),
        Value::Unsigned32(v) => format!("UNSIGNED32: {v}"),
        Value::Timeticks(v) => format!("TIMETICKS: {v}"),
        Value::Opaque(v) => format!("OPAQUE: {v:?}"),
        Value::Counter64(v) => format!("COUNTER64: {v}"),
        Value::EndOfMibView => "END OF MIB VIEW".to_string(),
        Value::NoSuchObject => "NO SUCH OBJECT".to_string(),
        Value::NoSuchInstance => "NO SUCH INSTANCE".to_string(),
        Value::Sequence(v) => omitted("SEQUENCE", v),
        Value::Set(v) => omitted("SET", v),
        Value::Constructed(tag, v) => omitted(&format!("CONSTRUCTED-{tag}"), v),
        Value::GetRequest(v) => omitted("SNMP GET REQUEST", v),
        Value::GetNextRequest(v) => omitted("SNMP GET NEXT REQUEST", v),
        Value::GetBulkRequest(v) => omitted("SNMP GET BULK REQUEST", v),
        Value::Response(v) => omitted("SNMP RESPONSE", v),
        Value::SetRequest(v) => omitted("SNMP SET REQUEST", v),
        Value::InformRequest(v) => omitted("SNMP INFORM REQUEST", v),
        Value::Trap(v) => omitted("SNMP TRAP", v),
        Value::Report(v) => omitted("SNMP REPORT", v),
    }
}

fn format_trap_body(source_ip: &str, varbinds: &[Varbind]) -> String {
    let trap_oid = varbinds.iter().find_map(|varbind| {
        oid_matches(&varbind.oid, SNMP_TRAP_OID).then(|| strip_snmp_type_prefix(&varbind.value))
    });
    let detail = varbinds.iter().find_map(human_varbind_text);

    match (trap_oid, detail) {
        (Some(oid), Some(text)) if !oid.is_empty() && !text.is_empty() => {
            format!("SNMP trap {oid} from {source_ip}: {text}")
        }
        (Some(oid), _) if !oid.is_empty() => format!("SNMP trap {oid} from {source_ip}"),
        (_, Some(text)) if !text.is_empty() => format!("SNMP trap from {source_ip}: {text}"),
        _ => format!("SNMP trap from {source_ip}"),
    }
}

fn human_varbind_text(varbind: &Varbind) -> Option<String> {
    if oid_matches(&varbind.oid, SYS_UP_TIME_OID) || oid_matches(&varbind.oid, SNMP_TRAP_OID) {
        return None;
    }
    let value = varbind.value.trim();
    if value.is_empty() || unhelpful_snmp_value(value) {
        return None;
    }
    let stripped = strip_snmp_type_prefix(value);
    if stripped.is_empty() || unhelpful_snmp_value(&stripped) {
        None
    } else {
        Some(stripped)
    }
}

fn oid_matches(oid: &str, expected: &str) -> bool {
    oid.trim_start_matches('.') == expected
}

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
    let wait = std::env::var("WAIT_FOR_NATS").ok();
    if wait.as_deref().map(str::trim).is_none_or(str::is_empty) {
        return Ok(());
    }
    let target = resolve_nats_wait_target(
        std::env::var("NATS_HOST").ok().as_deref(),
        std::env::var("NATS_PORT").ok().as_deref(),
        std::env::var("KUBERNETES_SERVICE_HOST").ok().as_deref(),
    );
    info!("Waiting for NATS service at {target}...");
    wait_for_tcp_target(&target, 30, std::time::Duration::from_secs(2)).await?;
    info!("NATS service is ready!");
    Ok(())
}

async fn wait_for_tcp_target(
    target: &str,
    attempts: u32,
    interval: std::time::Duration,
) -> Result<()> {
    let mut last_err = None;
    for attempt in 1..=attempts {
        let addr = target.to_string();
        let connected = tokio::task::spawn_blocking(move || {
            use std::net::{TcpStream, ToSocketAddrs};
            let timeout = std::time::Duration::from_secs(2);
            let mut last_err = std::io::Error::new(
                std::io::ErrorKind::AddrNotAvailable,
                "no addresses resolved",
            );
            for candidate in addr.to_socket_addrs()? {
                match TcpStream::connect_timeout(&candidate, timeout) {
                    Ok(_) => return Ok(()),
                    Err(err) => last_err = err,
                }
            }
            Err(last_err)
        })
        .await
        .context("NATS port wait task failed")?;
        match connected {
            Ok(()) => return Ok(()),
            Err(err) => {
                last_err = Some(err);
                if attempt < attempts {
                    tokio::time::sleep(interval).await;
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::SecurityConfig;
    use std::path::Path;

    fn base_config() -> Config {
        Config {
            listen_addr: "0.0.0.0:162".into(),
            nats_url: "tls://serviceradar-nats:4222".into(),
            nats_domain: None,
            stream_name: "events".into(),
            stream_replicas: 1,
            subject: "logs.snmp".into(),
            nats_creds_file: None,
            nats_security: None,
            grpc_listen_addr: Some("0.0.0.0:50043".into()),
            grpc_security: Some(SecurityConfig {
                cert_policy_file: None,
                cert_policy_local_leaf_file: None,
                mode: SecurityMode::Mtls,
                cert_dir: Some("/etc/serviceradar/certs".into()),
                cert_file: Some("trapd.pem".into()),
                key_file: Some("trapd-key.pem".into()),
                ca_file: Some("root.pem".into()),
                client_ca_file: None,
            }),
        }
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
            },
            Varbind {
                oid: "1.3.6.1.6.3.1.1.4.1.0".into(),
                value: "OBJECT IDENTIFIER: 1.3.6.1.6.3.1.1.5.3".into(),
            },
            Varbind {
                oid: "1.3.6.1.2.1.2.2.1.2.1".into(),
                value: "OCTET STRING: GigabitEthernet0/1".into(),
            },
        ];

        assert_eq!(
            format_trap_body("192.168.1.10", &varbinds),
            "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.168.1.10: GigabitEthernet0/1"
        );
    }

    #[test]
    fn falls_back_to_source_when_only_timeticks_are_present() {
        let varbinds = vec![Varbind {
            oid: "1.3.6.1.2.1.1.3.0".into(),
            value: "TIMETICKS: 38611538".into(),
        }];

        assert_eq!(
            format_trap_body("10.0.0.8", &varbinds),
            "SNMP trap from 10.0.0.8"
        );
    }
}

#[cfg(test)]
mod value_format_tests {
    use super::*;

    fn ber(tag: u8, body: &[u8]) -> Vec<u8> {
        let mut out = vec![tag];
        if body.len() < 128 {
            out.push(body.len() as u8);
        } else {
            out.push(0x82);
            out.extend_from_slice(&(body.len() as u16).to_be_bytes());
        }
        out.extend_from_slice(body);
        out
    }

    // Entirely synthetic SNMPv2c response with a standard sysDescr OID.
    fn message(value: &[u8]) -> Vec<u8> {
        let mut varbind = ber(6, &[43, 6, 1, 2, 1, 1, 1, 0]);
        varbind.extend_from_slice(value);
        let varbinds = ber(0x30, &ber(0x30, &varbind));
        let mut response = vec![2, 1, 1, 2, 1, 0, 2, 1, 0];
        response.extend_from_slice(&varbinds);
        let mut body = vec![2, 1, 1];
        body.extend_from_slice(&ber(4, b"synthetic"));
        body.extend_from_slice(&ber(0xa2, &response));
        ber(0x30, &body)
    }

    #[test]
    fn wire_values_preserve_leaves_and_omit_every_reader_backed_variant() {
        // The pinned reader rejects BOOLEAN tags; protect its typed formatting
        // without changing dependency parsing as part of this security fix.
        assert_eq!(
            format_snmp_value(&snmp2::Value::Boolean(true)),
            "BOOLEAN: true"
        );
        let leaves: Vec<(u8, Vec<u8>, &str)> = vec![
            (2, vec![42], "INTEGER: 42"),
            (
                4,
                b"synthetic notice".to_vec(),
                "OCTET STRING: synthetic notice",
            ),
            (6, vec![43, 6, 1, 2, 1], "OBJECT IDENTIFIER: 1.3.6.1.2.1"),
            (5, vec![], "NULL"),
            (0x40, vec![192, 0, 2, 3], "IP ADDRESS: 192.0.2.3"),
            (0x41, vec![42], "COUNTER32: 42"),
            (0x42, vec![42], "UNSIGNED32: 42"),
            (0x43, vec![42], "TIMETICKS: 42"),
            (0x44, vec![1, 2], "OPAQUE: [1, 2]"),
            (0x46, vec![42], "COUNTER64: 42"),
            (0x80, vec![], "NO SUCH OBJECT"),
            (0x81, vec![], "NO SUCH INSTANCE"),
            (0x82, vec![], "END OF MIB VIEW"),
        ];
        let source = "192.0.2.1:162".parse().unwrap();
        for (tag, bytes, expected) in leaves {
            let wire = message(&ber(tag, &bytes));
            let pdu = snmp2::Pdu::from_bytes(&wire).unwrap();
            let built = build_message(&pdu, source);
            assert_eq!(
                built.varbinds.len(),
                1,
                "synthetic tag {tag:#x} did not parse"
            );
            assert_eq!(built.varbinds[0].value, expected);
            if tag == 4 {
                assert_eq!(built.body, "SNMP trap from 192.0.2.1: synthetic notice");
            }
        }
        for (tag, label) in [
            (0x30, "SEQUENCE"),
            (0x31, "SET"),
            (0x60, "CONSTRUCTED-96"),
            (0xa0, "SNMP GET REQUEST"),
            (0xa1, "SNMP GET NEXT REQUEST"),
            (0xa5, "SNMP GET BULK REQUEST"),
            (0xa2, "SNMP RESPONSE"),
            (0xa3, "SNMP SET REQUEST"),
            (0xa6, "SNMP INFORM REQUEST"),
            (0xa7, "SNMP TRAP"),
            (0xa8, "SNMP REPORT"),
        ] {
            // Invalid child bytes prove the formatter never tries to parse children.
            let wire = message(&ber(tag, &[0x30, 0x82, 255, 255]));
            let pdu = snmp2::Pdu::from_bytes(&wire).unwrap();
            assert_eq!(
                build_message(&pdu, source).varbinds[0].value,
                format!("{label}: (4 bytes omitted)")
            );
        }
        let mut nested = ber(4, b"synthetic");
        for _ in 0..4096 {
            nested = ber(0x30, &nested);
        }
        let wire = message(&nested);
        let pdu = snmp2::Pdu::from_bytes(&wire).unwrap();
        let built = build_message(&pdu, source);
        assert!(built.varbinds[0].value.len() < 64);
        assert!(serde_json::to_vec(&built).unwrap().len() < 1024);
    }

    #[test]
    fn ip_address_formatting_is_total_without_indexing() {
        assert_eq!(
            format_snmp_value(&snmp2::Value::IpAddress([192, 0, 2, 3])),
            "IP ADDRESS: 192.0.2.3"
        );
        let source = "192.0.2.1:162".parse().unwrap();
        let wire = message(&ber(0x40, &[192, 0]));
        let pdu = snmp2::Pdu::from_bytes(&wire).unwrap();
        let built = build_message(&pdu, source);
        assert!(built.varbinds.is_empty());
        assert_eq!(built.body, "SNMP trap from 192.0.2.1");
    }

    #[test]
    fn resolves_config_path_and_nats_wait_target() {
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

        assert_eq!(resolve_nats_wait_target(None, None, None), "nats:4222");
        assert_eq!(
            resolve_nats_wait_target(None, None, Some("10.96.0.1")),
            "serviceradar-nats:4222"
        );
        assert_eq!(
            resolve_nats_wait_target(Some("nats.demo.svc"), Some("5222"), Some("10.96.0.1")),
            "nats.demo.svc:5222"
        );
    }
}
