//! Shared NATS connection (optional mTLS + managed cert policy), mirroring
//! `rust/srql`. Returns the core `Client` (used by the live state-change
//! subscriber) and provides [`connect_push`] for the `jetstream-push` verdict
//! emitter.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_nats::{Client, ConnectOptions, jetstream};
use jetstream_push::{PeerAuthorizer, PushClient, PushClientOptions, worker::parse_endpoint_specs};
use serviceradar_cert_policy::nats::{Guard as CertPolicyGuard, PeerGuard};

use crate::config::Config;
use crate::error::{CorrelationEngineError, Result};

struct CertPolicyPeer(PeerGuard);

impl PeerAuthorizer for CertPolicyPeer {
    fn ensure_authorized(&self) -> std::result::Result<(), String> {
        self.0.ensure_authorized().map_err(|e| e.to_string())
    }

    fn on_disconnect(&self) {
        self.0.clear_peer();
    }

    fn refresh_policy(&self) {
        self.0.refresh_policy();
    }
}

/// Connect to NATS using the engine config, wiring credentials, mTLS, and
/// managed certificate policy when configured.
pub async fn connect(
    config: &Config,
) -> Result<(Client, jetstream::Context, Option<CertPolicyGuard>)> {
    let mut opts =
        serviceradar_cert_policy::nats::prefer_hybrid_key_exchange(ConnectOptions::new());

    if let Some(creds) = &config.nats_creds_file {
        opts = opts
            .credentials_file(creds)
            .await
            .map_err(|e| CorrelationEngineError::Nats(format!("creds {creds}: {e}")))?;
    }
    if let Some(ca) = &config.nats_ca_file {
        opts = opts.add_root_certificates(PathBuf::from(ca));
    }
    if let (Some(cert), Some(key)) = (&config.nats_cert_file, &config.nats_key_file) {
        opts = opts.add_client_certificate(PathBuf::from(cert), PathBuf::from(key));
    }

    let (client, guard) = serviceradar_cert_policy::nats::connect(
        opts,
        &config.nats_url,
        config.nats_cert_policy_file.as_deref().map(Path::new),
        config
            .nats_cert_policy_local_leaf_file
            .as_deref()
            .map(Path::new),
        config.nats_ca_file.as_deref().map(Path::new),
        config.nats_cert_file.as_deref().map(Path::new),
        config.nats_key_file.as_deref().map(Path::new),
    )
    .await
    .map_err(|e| CorrelationEngineError::Nats(format!("connect {}: {e}", config.nats_url)))?;

    let jetstream = match &config.nats_domain {
        Some(domain) => jetstream::with_domain(client.clone(), domain),
        None => jetstream::new(client.clone()),
    };
    Ok((client, jetstream, guard))
}

/// Connect a dedicated `LocalSet` [`PushClient`] for JetStream verdict publishing.
pub async fn connect_push(config: &Config) -> Result<PushClient> {
    let managed = serviceradar_cert_policy::nats::managed_peer_tls(
        &config.nats_url,
        config.nats_cert_policy_file.as_deref().map(Path::new),
        config
            .nats_cert_policy_local_leaf_file
            .as_deref()
            .map(Path::new),
        config.nats_ca_file.as_deref().map(Path::new),
        config.nats_cert_file.as_deref().map(Path::new),
        config.nats_key_file.as_deref().map(Path::new),
    )
    .map_err(|e| CorrelationEngineError::Nats(format!("cert policy: {e}")))?;

    let (managed_tls, authorizer): (_, Option<Arc<dyn PeerAuthorizer>>) = match managed {
        Some((tls, peer_guard)) => (Some(tls), Some(Arc::new(CertPolicyPeer(peer_guard)))),
        None => (None, None),
    };

    let endpoints = parse_endpoint_specs(
        &config.nats_url,
        config.nats_creds_file.as_deref().map(Path::new),
        false,
        false,
        config.nats_ca_file.as_deref().map(Path::new),
        config.nats_cert_file.as_deref().map(Path::new),
        config.nats_key_file.as_deref().map(Path::new),
        managed_tls,
    )
    .map_err(|e| CorrelationEngineError::Nats(format!("resolve {}: {e}", config.nats_url)))?;

    let opts = PushClientOptions::new(
        "corr-js-push",
        endpoints,
        Duration::from_millis(config.publish_timeout_ms),
    )
    .with_authorizer(authorizer);

    PushClient::connect(opts)
        .await
        .map_err(|e| CorrelationEngineError::Nats(format!("jetstream-push connect: {e}")))
}
