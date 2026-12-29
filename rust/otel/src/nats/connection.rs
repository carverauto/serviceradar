//! NATS connection management: connect options, access to the current
//! JetStream context, and generation-counted recovery behind a narrow lock.

use anyhow::{Result, anyhow};
use std::sync::Arc;

use async_nats::{Client, ConnectOptions, jetstream};
use jetstream_push::{PeerAuthorizer, PushClient, PushClientOptions, worker::parse_endpoint_specs};
use log::{debug, error, info, warn};
use serviceradar_cert_policy::nats::PeerGuard;

use super::stream::ensure_stream;
use super::{NATSConfig, NATSOutput};

type ConnectionLease = (
    PushClient,
    u64,
    Option<Arc<serviceradar_cert_policy::nats::Guard>>,
);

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

#[derive(Default)]
pub(super) struct ConnectionState {
    pub(super) jetstream: Option<jetstream::Context>,
    pub(super) push: Option<PushClient>,
    pub(super) cert_policy: Option<Arc<serviceradar_cert_policy::nats::Guard>>,
    /// Bumped after every recovery attempt (success or failure) so
    /// concurrent publishers can tell whether another task already
    /// reconnected while they waited.
    pub(super) generation: u64,
}

impl NATSOutput {
    pub(crate) async fn connect(
        config: &NATSConfig,
    ) -> Result<(
        Client,
        jetstream::Context,
        Option<serviceradar_cert_policy::nats::Guard>,
    )> {
        debug!("Connecting to NATS server: {}", config.url);
        let mut options =
            serviceradar_cert_policy::nats::prefer_hybrid_key_exchange(ConnectOptions::new());

        if let Some(creds_file) = &config.creds_file {
            debug!("Using NATS creds file: {creds_file:?}");
            options = options.credentials_file(creds_file).await?;
        }

        // Apply CA file if provided
        if let Some(ca_file) = &config.tls_ca {
            debug!("Using TLS CA file: {ca_file:?}");
            options = options.add_root_certificates(ca_file.clone());
        }

        // Apply client certificate and key for mTLS
        if let (Some(cert_file), Some(key_file)) = (&config.tls_cert, &config.tls_key) {
            debug!("Using TLS client certificate: {cert_file:?}, key: {key_file:?}");
            options = options.add_client_certificate(cert_file.clone(), key_file.clone());
        }

        let (client, cert_policy) = serviceradar_cert_policy::nats::connect(
            options,
            &config.url,
            config.cert_policy_file.as_deref(),
            config.cert_policy_local_leaf_file.as_deref(),
            config.tls_ca.as_deref(),
            config.tls_cert.as_deref(),
            config.tls_key.as_deref(),
        )
        .await
        .map_err(anyhow::Error::from_boxed)?;
        debug!("Creating JetStream context");
        let jetstream = match &config.domain {
            Some(domain) => jetstream::with_domain(client.clone(), domain),
            None => jetstream::new(client.clone()),
        };

        Ok((client, jetstream, cert_policy))
    }

    pub(crate) async fn connect_push(
        config: &NATSConfig,
        cert_policy: Option<&serviceradar_cert_policy::nats::Guard>,
    ) -> Result<PushClient> {
        let (managed_tls, authorizer): (_, Option<Arc<dyn PeerAuthorizer>>) =
            if let Some(guard) = cert_policy {
                let ca = config
                    .tls_ca
                    .as_deref()
                    .ok_or_else(|| anyhow!("managed NATS TLS requires a CA file"))?;
                let cert = config
                    .tls_cert
                    .as_deref()
                    .ok_or_else(|| anyhow!("managed NATS TLS requires a client certificate"))?;
                let key = config
                    .tls_key
                    .as_deref()
                    .ok_or_else(|| anyhow!("managed NATS TLS requires a private key"))?;
                let (tls, peer_guard) = guard
                    .peer_tls(&config.url, ca, cert, key)
                    .map_err(anyhow::Error::from_boxed)?;
                (Some(tls), Some(Arc::new(CertPolicyPeer(peer_guard))))
            } else {
                (None, None)
            };

        let endpoints = parse_endpoint_specs(
            &config.url,
            config.creds_file.as_deref(),
            false,
            false,
            config.tls_ca.as_deref(),
            config.tls_cert.as_deref(),
            config.tls_key.as_deref(),
            managed_tls,
        )?;
        let opts = PushClientOptions::new("otel-js-push", endpoints, config.timeout)
            .with_authorizer(authorizer);
        Ok(PushClient::connect(opts).await?)
    }

    /// Returns the current `LocalSet` `jetstream-push` client, reconnecting
    /// first if absent. No lock is held when this returns.
    pub(super) async fn current_push(&self) -> Result<ConnectionLease> {
        let observed_generation = {
            let state = self.state.read().await;
            if let Some(guard) = &state.cert_policy {
                guard
                    .ensure_authorized()
                    .map_err(anyhow::Error::from_boxed)?;
            }
            if let Some(push) = &state.push {
                push.ensure_authorized()
                    .map_err(|reason| anyhow!("NATS cert policy unauthorized: {reason}"))?;
                return Ok((push.clone(), state.generation, state.cert_policy.clone()));
            }
            state.generation
        };

        warn!(
            "jetstream-push publisher missing before publish; attempting reconnect for stream '{}'",
            self.config.stream
        );
        self.recover(observed_generation).await
    }

    /// Reconnects and re-ensures the stream behind the narrow `recovery`
    /// lock. Publishers that lost the recovery race reuse the fresh context
    /// instead of reconnecting again; if the racing recovery failed, this
    /// attempt proceeds with its own reconnect.
    async fn recover(&self, observed_generation: u64) -> Result<ConnectionLease> {
        let _guard = self.recovery.lock().await;

        {
            let state = self.state.read().await;
            // If a concurrent recovery succeeded while we waited for the
            // lock, reuse its context. If it ran and failed (generation
            // bumped, context still absent), fall through and try again
            // ourselves.
            if state.generation != observed_generation
                && let Some(push) = &state.push
            {
                return Ok((push.clone(), state.generation, state.cert_policy.clone()));
            }
        }

        warn!(
            "Attempting to recover NATS JetStream context for stream '{}'",
            self.config.stream
        );
        match Self::connect(&self.config).await {
            Ok((_client, jetstream, cert_policy)) => {
                ensure_stream(&jetstream, &self.config).await?;
                let cert_policy = cert_policy.map(Arc::new);
                let push = Self::connect_push(&self.config, cert_policy.as_deref()).await?;
                let mut state = self.state.write().await;
                state.jetstream = Some(jetstream);
                state.push = Some(push.clone());
                state.cert_policy = cert_policy.clone();
                state.generation += 1;
                let generation = state.generation;
                drop(state);
                info!(
                    "Successfully recovered JetStream stream '{}'",
                    self.config.stream
                );
                Ok((push, generation, cert_policy))
            }
            Err(e) => {
                error!(
                    "Failed to reconnect to NATS while recovering stream '{}': {e}",
                    self.config.stream
                );
                let mut state = self.state.write().await;
                state.jetstream = None;
                state.push = None;
                state.cert_policy = None;
                state.generation += 1;
                Err(e)
            }
        }
    }

    /// Best-effort recovery after a publish/ack error that indicates the
    /// stream is missing. Failures are logged, never propagated — the
    /// original publish error is what the caller reports.
    pub(super) async fn try_recover_after_error(&self, observed_generation: u64, what: &str) {
        warn!(
            "JetStream stream '{}' missing during {what}; attempting recovery",
            self.config.stream
        );
        if let Err(recover_err) = self.recover(observed_generation).await {
            error!(
                "Failed to recover JetStream stream '{}' after {what} error: {recover_err}",
                self.config.stream
            );
        }
    }
}
