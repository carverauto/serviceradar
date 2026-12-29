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

//! CNPG binary `COPY` adapter and connection setup from [`CnpgConfig`].

use std::fs::File;
use std::io::BufReader;
use std::sync::Arc;

use anyhow::{Context as _, Result, bail};
use bytes::Bytes;
use rustls::RootCertStore;
use serviceradar_cnpg_copy::{CnpgCopyClient, CopyError, PgErrorClass};
use tracing::warn;

use super::{StoreFailure, TableStore};
use crate::tables::TableId;
use crate::worker::config::CnpgConfig;

/// One CNPG connection per worker, reconnected after a transient failure.
pub struct CnpgStore {
    config: CnpgConfig,
    tls: Option<rustls::ClientConfig>,
    client: Option<CnpgCopyClient>,
}

impl CnpgStore {
    /// Validates the TLS material up front so a bad path fails startup, not the first flush.
    pub fn new(config: CnpgConfig) -> Result<Self> {
        let tls = if config.tls_enabled() {
            Some(build_tls_config(&config)?)
        } else {
            None
        };
        Ok(Self {
            config,
            tls,
            client: None,
        })
    }

    pub(super) async fn connect(&mut self) -> Result<&mut CnpgCopyClient, StoreFailure> {
        if self.client.as_ref().is_none_or(CnpgCopyClient::is_closed) {
            let dsn = build_dsn(&self.config)
                .await
                .map_err(|err| StoreFailure::Transient(format!("{err:#}")))?;
            let connected = match &self.tls {
                Some(tls) => CnpgCopyClient::connect_tls(&dsn, tls.clone()).await,
                None => CnpgCopyClient::connect_no_tls(&dsn).await,
            };
            self.client = Some(connected.map_err(|err| StoreFailure::Transient(err.to_string()))?);
        }
        Ok(self.client.as_mut().expect("client set above"))
    }
}

impl TableStore for CnpgStore {
    async fn store(
        &mut self,
        table: TableId,
        body: Bytes,
        _rows: usize,
    ) -> Result<super::StoreResult, StoreFailure> {
        let Some(spec) = table.cnpg_copy_spec() else {
            return Err(StoreFailure::Data(format!(
                "table {} has no CNPG store",
                table.starrocks_table_name()
            )));
        };
        let client = self.connect().await?;
        match client.copy_batch(&spec, body).await {
            Ok(outcome) => Ok(super::StoreResult {
                rows: outcome.rows_inserted,
                inserted_keys: outcome.inserted_keys,
            }),
            Err(err) => {
                let failure = classify(&err);
                if matches!(failure, StoreFailure::Transient(_)) {
                    self.client = None;
                }
                Err(failure)
            }
        }
    }

    async fn probe(&mut self) -> bool {
        match self.connect().await {
            Ok(_) => true,
            Err(err) => {
                warn!(error = err.message(), "CNPG store not reachable");
                false
            }
        }
    }
}

fn classify(err: &CopyError) -> StoreFailure {
    match err.class() {
        PgErrorClass::Transient => StoreFailure::Transient(err.to_string()),
        PgErrorClass::DataError => StoreFailure::Data(err.to_string()),
    }
}

/// Builds a key/value DSN. With `tls_server_name`, `host` carries the name to
/// verify and `hostaddr` the resolved address of the configured host.
async fn build_dsn(cfg: &CnpgConfig) -> Result<String> {
    anyhow::ensure!(!cfg.username.trim().is_empty(), "writer login required");
    let mut dsn = String::new();
    match cfg
        .tls_server_name
        .as_deref()
        .filter(|s| !s.trim().is_empty())
    {
        Some(name) if cfg.tls_enabled() => {
            let addr = tokio::net::lookup_host((cfg.host.as_str(), cfg.port))
                .await
                .with_context(|| format!("failed to resolve CNPG host {}", cfg.host))?
                .next()
                .with_context(|| format!("CNPG host {} resolved to no address", cfg.host))?;
            push_kv(&mut dsn, "host", name.trim());
            push_kv(&mut dsn, "hostaddr", &addr.ip().to_string());
        }
        _ => push_kv(&mut dsn, "host", &cfg.host),
    }
    push_kv(&mut dsn, "port", &cfg.port.to_string());
    push_kv(&mut dsn, "dbname", &cfg.database);
    push_kv(&mut dsn, "user", &cfg.username);
    push_kv(&mut dsn, "password", &cfg.password);
    push_kv(
        &mut dsn,
        "sslmode",
        if cfg.tls_enabled() {
            "require"
        } else {
            "disable"
        },
    );
    push_kv(
        &mut dsn,
        "application_name",
        "serviceradar-telemetry-writer",
    );
    Ok(dsn)
}

fn push_kv(dsn: &mut String, key: &str, value: &str) {
    if !dsn.is_empty() {
        dsn.push(' ');
    }
    dsn.push_str(key);
    dsn.push_str("='");
    for ch in value.chars() {
        if ch == '\'' || ch == '\\' {
            dsn.push('\\');
        }
        dsn.push(ch);
    }
    dsn.push('\'');
}

fn build_tls_config(cfg: &CnpgConfig) -> Result<rustls::ClientConfig> {
    let Some(ca_file) = cfg.ca_file.as_deref() else {
        bail!("CNPG_CA_FILE is required when CNPG_SSLMODE is not 'disable'");
    };
    let mut roots = RootCertStore::empty();
    for cert in read_certs(ca_file)? {
        roots
            .add(cert)
            .with_context(|| format!("invalid CA certificate in {ca_file}"))?;
    }
    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let builder = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .context("failed to select TLS protocol versions")?
        .with_root_certificates(roots);
    match (cfg.cert_file.as_deref(), cfg.key_file.as_deref()) {
        (Some(cert), Some(key)) => {
            let chain = read_certs(cert)?;
            let mut reader = BufReader::new(
                File::open(key).with_context(|| format!("failed to open CNPG key {key}"))?,
            );
            let key_der = rustls_pemfile::private_key(&mut reader)
                .with_context(|| format!("failed to parse CNPG key {key}"))?
                .with_context(|| format!("no private key found in {key}"))?;
            builder
                .with_client_auth_cert(chain, key_der)
                .context("invalid CNPG client certificate/key pair")
        }
        (None, None) => Ok(builder.with_no_client_auth()),
        _ => bail!("CNPG_CERT_FILE and CNPG_KEY_FILE must be set together"),
    }
}

fn read_certs(path: &str) -> Result<Vec<rustls::pki_types::CertificateDer<'static>>> {
    let mut reader =
        BufReader::new(File::open(path).with_context(|| format!("failed to open {path}"))?);
    let certs = rustls_pemfile::certs(&mut reader)
        .collect::<Result<Vec<_>, _>>()
        .with_context(|| format!("failed to parse certificates in {path}"))?;
    if certs.is_empty() {
        bail!("no certificates found in {path}");
    }
    Ok(certs)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg() -> CnpgConfig {
        CnpgConfig {
            host: "127.0.0.1".to_owned(),
            port: 5432,
            database: "telemetry".to_owned(),
            username: "writer".to_owned(),
            password: "it's\\x".to_owned(),
            sslmode: "disable".to_owned(),
            tls_server_name: Some("db01.example.com".to_owned()),
            ca_file: None,
            cert_file: None,
            key_file: None,
        }
    }

    #[tokio::test]
    async fn trace_load_does_not_block_readiness_or_mask_fe_failure() {
        let fe = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", fe.local_addr().unwrap());
        let config = super::super::StreamLoadConfig::new(&url, "telemetry", "writer", "");
        let mut store = super::super::StarRocksStore::new(config).unwrap();
        store.trace_gate = Some(tokio::sync::Mutex::new(Box::new(
            CnpgStore::new(cfg()).unwrap(),
        )));
        let _load = store.trace_gate.as_ref().unwrap().lock().await;
        assert!(store.probe_shared().await);
        drop(fe);
        assert!(!store.probe_shared().await);
    }

    #[tokio::test]
    async fn dsn_quotes_values_and_ignores_server_name_without_tls() {
        let dsn = build_dsn(&cfg()).await.expect("dsn");
        assert!(dsn.contains("host='127.0.0.1'"), "{dsn}");
        assert!(dsn.contains(r"password='it\'s\\x'"), "{dsn}");
        assert!(dsn.contains("sslmode='disable'"), "{dsn}");
        assert!(!dsn.contains("hostaddr"), "{dsn}");
    }

    #[tokio::test]
    async fn dsn_verifies_the_tls_server_name_against_the_resolved_address() {
        let mut c = cfg();
        c.sslmode = "verify-full".to_owned();
        let dsn = build_dsn(&c).await.expect("dsn");
        assert!(dsn.contains("host='db01.example.com'"), "{dsn}");
        assert!(dsn.contains("hostaddr='127.0.0.1'"), "{dsn}");
        assert!(dsn.contains("sslmode='require'"), "{dsn}");
    }

    #[test]
    fn tls_without_ca_fails_startup() {
        let mut c = cfg();
        c.sslmode = "verify-full".to_owned();
        assert!(CnpgStore::new(c).is_err());
    }
}
