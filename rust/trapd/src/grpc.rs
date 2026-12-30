//! Health and agent status RPCs. Trap delivery always goes through JetStream.
use crate::config::{Config, SecurityMode};
use crate::monitoring;
use anyhow::{Context, Result};
use futures::Stream;
use std::{fs, net::SocketAddr, path::PathBuf, pin::Pin};
use tonic::{
    Request, Response, Status,
    transport::{Certificate, Identity, Server, ServerTlsConfig},
};
use tonic_health::server::health_reporter;
use tonic_reflection::server::Builder as ReflectionBuilder;

use monitoring::agent_service_server::{AgentService, AgentServiceServer};

const FILE_DESCRIPTOR_SET_MONITORING: &[u8] =
    include_bytes!(concat!(env!("OUT_DIR"), "/monitoring_descriptor.bin"));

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

pub(crate) async fn start_grpc_server_with_shutdown(
    cfg: Config,
    shutdown_rx: tokio::sync::watch::Receiver<bool>,
) -> Result<()> {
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
                return serve_with_tls(addr, None, Some(incoming), shutdown_rx).await;
            }
            let cert = fs::read(&cert_path)?;
            let key = fs::read(&key_path)?;
            let identity = Identity::from_pem(cert, key);
            let ca = Certificate::from_pem(fs::read(&ca_path)?);
            let tls = ServerTlsConfig::new().identity(identity).client_ca_root(ca);
            serve_with_tls(addr, Some(tls), None, shutdown_rx).await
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
    mut shutdown_rx: tokio::sync::watch::Receiver<bool>,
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
    let shutdown = async move { crate::wait_for_shutdown(&mut shutdown_rx).await };
    match incoming {
        Some(incoming) => {
            router
                .serve_with_incoming_shutdown(incoming, shutdown)
                .await
        }
        None => router.serve_with_shutdown(addr, shutdown).await,
    }
    .context("trapd gRPC server failed")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::SecurityConfig;
    use std::path::Path;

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
