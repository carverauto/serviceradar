//! Shared NATS connection (optional mTLS), mirroring `rust/srql`. Returns the
//! core `Client` (used by the live state-change subscriber) and provides
//! [`connect_push`] for the `jetstream-push` verdict emitter.

use std::path::{Path, PathBuf};
use std::time::Duration;

use async_nats::{Client, ConnectOptions, jetstream};

use crate::config::Config;
use crate::error::{CorrelationEngineError, Result};
use crate::push::{PushClient, resolve_publisher_configs};

/// Connect to NATS using the engine config, wiring mTLS when cert paths are set.
pub async fn connect(config: &Config) -> Result<(Client, jetstream::Context)> {
    let mut opts = ConnectOptions::new();

    if let Some(ca) = &config.nats_ca_file {
        opts = opts.add_root_certificates(PathBuf::from(ca));
    }
    if let (Some(cert), Some(key)) = (&config.nats_cert_file, &config.nats_key_file) {
        opts = opts.add_client_certificate(PathBuf::from(cert), PathBuf::from(key));
    }

    let client = opts
        .connect(&config.nats_url)
        .await
        .map_err(|e| CorrelationEngineError::Nats(format!("connect {}: {e}", config.nats_url)))?;

    let jetstream = jetstream::new(client.clone());
    Ok((client, jetstream))
}

/// Connect a dedicated `LocalSet` [`PushClient`] for JetStream verdict publishing.
pub async fn connect_push(config: &Config) -> Result<PushClient> {
    let configs = resolve_publisher_configs(
        &config.nats_url,
        config.nats_creds_file.as_deref().map(Path::new),
        config.nats_ca_file.as_deref().map(Path::new),
        config.nats_cert_file.as_deref().map(Path::new),
        config.nats_key_file.as_deref().map(Path::new),
        Duration::from_millis(config.publish_timeout_ms),
    )
    .await
    .map_err(|e| CorrelationEngineError::Nats(format!("resolve {}: {e}", config.nats_url)))?;

    PushClient::connect(configs)
        .await
        .map_err(|e| CorrelationEngineError::Nats(format!("jetstream-push connect: {e}")))
}
