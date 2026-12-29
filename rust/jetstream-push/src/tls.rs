// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Verified TLS and mTLS client configuration for NATS connections.

use std::{io::Cursor, net::SocketAddr, sync::Arc};

use rustls::{
    ClientConfig, NamedGroup, RootCertStore,
    crypto::aws_lc_rs,
    pki_types::{CertificateDer, PrivateKeyDer, ServerName},
};

use crate::client::PublishError;

/// TLS/mTLS settings for connecting to a NATS server.
#[derive(Clone)]
pub struct TlsConfig {
    /// PEM-encoded CA bundle used to verify the server certificate.
    pub ca_pem: Vec<u8>,
    /// Optional PEM-encoded client certificate chain for mTLS.
    pub client_cert_pem: Option<Vec<u8>>,
    /// Optional PEM-encoded client private key for mTLS.
    pub client_key_pem: Option<Vec<u8>>,
    /// Perform the TLS handshake before waiting for the server `INFO` line.
    pub tls_first: bool,
    /// Optional pre-built rustls client config (for example, carrying a custom
    /// `ServerCertVerifier`). When set, this config is used directly on every
    /// initial connect and reconnect handshake.
    pub client_config: Option<Arc<ClientConfig>>,
}

impl TlsConfig {
    /// Builds a TLS configuration backed by a pre-built rustls `ClientConfig`.
    pub fn from_client_config(client_config: Arc<ClientConfig>, tls_first: bool) -> Self {
        Self {
            ca_pem: Vec::new(),
            client_cert_pem: None,
            client_key_pem: None,
            tls_first,
            client_config: Some(client_config),
        }
    }
}

impl std::fmt::Debug for TlsConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        struct RedactedLen(usize);
        impl std::fmt::Debug for RedactedLen {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                write!(f, "[REDACTED; {} bytes]", self.0)
            }
        }
        f.debug_struct("TlsConfig")
            .field("ca_pem_len", &self.ca_pem.len())
            .field(
                "client_cert_pem_len",
                &self.client_cert_pem.as_ref().map(Vec::len),
            )
            .field(
                "client_key_pem",
                &self
                    .client_key_pem
                    .as_ref()
                    .map(|key| RedactedLen(key.len())),
            )
            .field("tls_first", &self.tls_first)
            .field("custom_client_config", &self.client_config.is_some())
            .finish()
    }
}

pub(crate) fn build_client_config(tls: &TlsConfig) -> Result<Arc<ClientConfig>, PublishError> {
    if let Some(cfg) = &tls.client_config {
        return Ok(Arc::clone(cfg));
    }
    let mut roots = RootCertStore::empty();
    let ca_certs = parse_certs(&tls.ca_pem)?;
    if ca_certs.is_empty() {
        return Err(PublishError::InvalidInput(
            "TLS ca_pem contains no certificates",
        ));
    }
    for cert in ca_certs {
        roots
            .add(cert)
            .map_err(|_| PublishError::InvalidInput("invalid CA certificate"))?;
    }

    let mut provider = aws_lc_rs::default_provider();
    provider
        .kx_groups
        .retain(|kx| kx.name() != NamedGroup::X25519MLKEM768);
    provider
        .kx_groups
        .insert(0, aws_lc_rs::kx_group::X25519MLKEM768);

    let builder = ClientConfig::builder_with_provider(Arc::new(provider))
        .with_safe_default_protocol_versions()
        .map_err(|_| PublishError::InvalidInput("unsupported TLS protocol configuration"))?
        .with_root_certificates(roots);

    let mut config = match (&tls.client_cert_pem, &tls.client_key_pem) {
        (Some(cert_pem), Some(key_pem)) => {
            let certs = parse_certs(cert_pem)?;
            if certs.is_empty() {
                return Err(PublishError::InvalidInput(
                    "client_cert_pem contains no certificates",
                ));
            }
            let key = parse_private_key(key_pem)?;
            builder
                .with_client_auth_cert(certs, key)
                .map_err(|_| PublishError::InvalidInput("invalid mTLS client identity"))?
        }
        (None, None) => builder.with_no_client_auth(),
        _ => {
            return Err(PublishError::InvalidInput(
                "client_cert_pem and client_key_pem must both be set",
            ));
        }
    };
    config.resumption = rustls::client::Resumption::disabled();

    Ok(Arc::new(config))
}

pub(crate) fn resolve_server_name(
    addr: SocketAddr,
    server_name: Option<&str>,
) -> Result<ServerName<'static>, PublishError> {
    match server_name {
        Some(name) => ServerName::try_from(name.to_owned())
            .map_err(|_| PublishError::InvalidInput("invalid TLS server_name")),
        None => Ok(ServerName::IpAddress(addr.ip().into())),
    }
}

fn parse_certs(pem: &[u8]) -> Result<Vec<CertificateDer<'static>>, PublishError> {
    let mut cursor = Cursor::new(pem);
    rustls_pemfile::certs(&mut cursor)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| PublishError::InvalidInput("invalid PEM certificate"))
}

fn parse_private_key(pem: &[u8]) -> Result<PrivateKeyDer<'static>, PublishError> {
    let mut cursor = Cursor::new(pem);
    rustls_pemfile::private_key(&mut cursor)
        .map_err(|_| PublishError::InvalidInput("invalid PEM private key"))?
        .ok_or(PublishError::InvalidInput(
            "client_key_pem contains no private key",
        ))
}
