// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Operator-supplied configuration for the `trapd` native add-on, inline TLS
//! PEM materialization, canonical SHA-256 hashing, and conversion to
//! [`serviceradar_trapd::Config`].

use std::{collections::BTreeMap, net::SocketAddr, path::PathBuf};

use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serviceradar_trapd::{Config, SecurityConfig, SecurityMode};
use sha2::{Digest as _, Sha256};
use tempfile::TempDir;

pub const ADDON_ID: &str = "trapd";
pub const ADDON_VERSION: &str = "0.1.0";
pub const ADDON_CAPABILITY: &str = "trapd:v1";

const DEFAULT_STATE_DIR: &str = "/var/lib/serviceradar/trapd";
const DEFAULT_PARTITION: &str = "default";
const DEFAULT_NATS_STREAM: &str = "SNMP_TRAPS";
const DEFAULT_WORKERS: usize = 1;
const DEFAULT_RCVBUF_BYTES: usize = 8 * 1024 * 1024;
const DEFAULT_SPOOL_MAX_BYTES: u64 = 256 * 1024 * 1024;
const DEFAULT_ZSTD_LEVEL: i32 = 1;
const DEFAULT_OVERSIZED_LIMIT: usize = 16 * 1024;
const DEFAULT_METRICS_INTERVAL_SECS: u64 = 30;
const DEFAULT_PUBLISH_TIMEOUT_MS: u64 = 5000;

/// Operator configuration matching `addons/trapd/config.schema.json`.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TrapdAddonConfig {
    pub listen_addr: String,
    pub nats: NatsConfig,
    #[serde(default)]
    pub grpc: Option<GrpcConfig>,
    #[serde(default)]
    pub state_dir: Option<String>,
    #[serde(default)]
    pub partition: Option<String>,
    #[serde(default)]
    pub instance_id: Option<String>,
    #[serde(default)]
    pub workers: Option<usize>,
    #[serde(default)]
    pub rcvbuf_bytes: Option<usize>,
    #[serde(default)]
    pub spool_max_bytes: Option<u64>,
    #[serde(default)]
    pub spool_persistent: Option<bool>,
    #[serde(default)]
    pub zstd_level: Option<i32>,
    #[serde(default)]
    pub oversized_limit: Option<usize>,
    #[serde(default)]
    pub publish_timeout_ms: Option<u64>,
    #[serde(default)]
    pub metrics_interval_secs: Option<u64>,
    #[serde(default)]
    pub shipped_catalog_path: Option<String>,
    #[serde(default)]
    pub operator_object_bucket: Option<String>,
    #[serde(default)]
    pub operator_kv_bucket: Option<String>,
    #[serde(default)]
    pub operator_kv_key: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NatsConfig {
    pub url: String,
    #[serde(default)]
    pub stream: Option<String>,
    #[serde(default)]
    pub domain: Option<String>,
    #[serde(default)]
    pub creds_file: Option<String>,
    #[serde(default)]
    pub tls: Option<NatsTlsConfig>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NatsTlsConfig {
    #[serde(default)]
    pub ca_file: Option<String>,
    #[serde(default)]
    pub cert_file: Option<String>,
    #[serde(default)]
    pub key_file: Option<String>,
    #[serde(default)]
    pub ca_pem: Option<String>,
    #[serde(default)]
    pub cert_pem: Option<String>,
    #[serde(default)]
    pub key_pem: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GrpcConfig {
    pub listen_addr: String,
    #[serde(default)]
    pub cert_dir: Option<String>,
    #[serde(default)]
    pub cert_file: Option<String>,
    #[serde(default)]
    pub key_file: Option<String>,
    #[serde(default)]
    pub ca_file: Option<String>,
    #[serde(default)]
    pub client_ca_file: Option<String>,
    #[serde(default)]
    pub cert_policy_file: Option<String>,
    #[serde(default)]
    pub cert_policy_local_leaf_file: Option<String>,
}

/// Validated `Config` paired with the ephemeral `TempDir` backing any
/// materialized inline PEM files. Dropping this struct removes the PEM files.
pub struct PreparedTrapdConfig {
    pub config: Config,
    pub tls_dir: Option<TempDir>,
}

struct ResolvedNatsSecurity {
    security: Option<SecurityConfig>,
    tls_dir: Option<TempDir>,
}

#[derive(Serialize)]
#[serde(untagged)]
enum CanonicalValue<'a> {
    Null,
    Bool(bool),
    Number(&'a serde_json::Number),
    String(&'a str),
    Array(Vec<CanonicalValue<'a>>),
    Object(BTreeMap<&'a str, CanonicalValue<'a>>),
}

impl<'a> From<&'a serde_json::Value> for CanonicalValue<'a> {
    fn from(value: &'a serde_json::Value) -> Self {
        match value {
            serde_json::Value::Null => Self::Null,
            serde_json::Value::Bool(b) => Self::Bool(*b),
            serde_json::Value::Number(n) => Self::Number(n),
            serde_json::Value::String(s) => Self::String(s),
            serde_json::Value::Array(items) => {
                Self::Array(items.iter().map(CanonicalValue::from).collect())
            }
            serde_json::Value::Object(map) => Self::Object(
                map.iter()
                    .map(|(k, v)| (k.as_str(), CanonicalValue::from(v)))
                    .collect(),
            ),
        }
    }
}

/// Computes a canonical SHA-256 hex digest of `config_json`, ignoring the
/// agent-injected top-level `_serviceradar` envelope and sorting object keys
/// recursively so formatting/key-order differences produce identical hashes.
///
/// Falls back to hashing the raw bytes when `config_json` is not valid JSON so
/// rejected error responses still carry a deterministic non-empty hash.
pub fn canonical_config_hash(config_json: &[u8]) -> String {
    let mut hasher = Sha256::new();
    let trimmed = config_json.trim_ascii();
    if let Ok(mut value) = serde_json::from_slice::<serde_json::Value>(trimmed) {
        if let Some(obj) = value.as_object_mut() {
            obj.remove("_serviceradar");
        }
        let canonical = CanonicalValue::from(&value);
        if let Ok(bytes) = serde_json::to_vec(&canonical) {
            hasher.update(bytes);
            return hex::encode(hasher.finalize());
        }
    }
    hasher.update(config_json);
    hex::encode(hasher.finalize())
}

fn non_empty(value: Option<String>) -> Option<String> {
    value.and_then(|s| {
        let trimmed = s.trim();
        (!trimmed.is_empty()).then(|| trimmed.to_owned())
    })
}

fn write_pem_file(dir: &TempDir, name: &str, contents: &str) -> Result<PathBuf> {
    let path = dir.path().join(name);
    std::fs::write(&path, contents.as_bytes())
        .with_context(|| format!("write ephemeral TLS file {}", path.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))
            .with_context(|| format!("chmod 0600 {}", path.display()))?;
    }
    Ok(path)
}

fn validate_nats_url(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    ensure!(!trimmed.is_empty(), "nats.url must not be empty");

    for entry in trimmed.split(',') {
        let candidate = entry.trim();
        ensure!(
            !candidate.is_empty(),
            "nats.url must not contain empty entries"
        );

        let rest = candidate
            .strip_prefix("nats://")
            .or_else(|| candidate.strip_prefix("tls://"))
            .ok_or_else(|| anyhow::anyhow!("nats.url must use nats:// or tls:// scheme"))?;

        let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
        ensure!(
            !authority.contains('@'),
            "nats.url must not contain embedded userinfo credentials"
        );
        ensure!(!authority.is_empty(), "nats.url must include a host");
    }

    Ok(trimmed.to_owned())
}

fn resolve_nats_tls(tls: Option<NatsTlsConfig>) -> Result<ResolvedNatsSecurity> {
    let Some(tls) = tls else {
        return Ok(ResolvedNatsSecurity {
            security: None,
            tls_dir: None,
        });
    };

    let any_file = tls.ca_file.is_some() || tls.cert_file.is_some() || tls.key_file.is_some();
    let any_pem = tls.ca_pem.is_some() || tls.cert_pem.is_some() || tls.key_pem.is_some();

    ensure!(
        !(any_file && any_pem),
        "nats.tls cannot mix *_file paths and inline *_pem fields"
    );
    ensure!(
        any_file || any_pem,
        "nats.tls requires either ca_file/cert_file/key_file or ca_pem/cert_pem/key_pem"
    );

    if any_file {
        let ca_file = non_empty(tls.ca_file).ok_or_else(|| {
            anyhow::anyhow!("nats.tls.ca_file is required in file-path mTLS mode")
        })?;
        let cert_file = non_empty(tls.cert_file).ok_or_else(|| {
            anyhow::anyhow!("nats.tls.cert_file is required in file-path mTLS mode")
        })?;
        let key_file = non_empty(tls.key_file).ok_or_else(|| {
            anyhow::anyhow!("nats.tls.key_file is required in file-path mTLS mode")
        })?;

        return Ok(ResolvedNatsSecurity {
            security: Some(SecurityConfig {
                mode: SecurityMode::Mtls,
                ca_file: Some(ca_file),
                cert_file: Some(cert_file),
                key_file: Some(key_file),
                ..Default::default()
            }),
            tls_dir: None,
        });
    }

    let ca_pem = tls
        .ca_pem
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| anyhow::anyhow!("nats.tls.ca_pem is required in inline PEM mTLS mode"))?;
    let cert_pem = tls
        .cert_pem
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| anyhow::anyhow!("nats.tls.cert_pem is required in inline PEM mTLS mode"))?;
    let key_pem = tls
        .key_pem
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| anyhow::anyhow!("nats.tls.key_pem is required in inline PEM mTLS mode"))?;

    let dir = tempfile::tempdir().context("create ephemeral NATS TLS directory")?;
    let ca_path = write_pem_file(&dir, "ca.pem", &ca_pem)?
        .to_string_lossy()
        .into_owned();
    let cert_path = write_pem_file(&dir, "client.pem", &cert_pem)?
        .to_string_lossy()
        .into_owned();
    let key_path = write_pem_file(&dir, "client-key.pem", &key_pem)?
        .to_string_lossy()
        .into_owned();

    Ok(ResolvedNatsSecurity {
        security: Some(SecurityConfig {
            mode: SecurityMode::Mtls,
            ca_file: Some(ca_path),
            cert_file: Some(cert_path),
            key_file: Some(key_path),
            ..Default::default()
        }),
        tls_dir: Some(dir),
    })
}

/// Parses operator configuration JSON into [`TrapdAddonConfig`].
///
/// Unknown fields are rejected except for the agent-injected top-level
/// `_serviceradar` credential metadata envelope.
pub fn parse_config_json(config_json: &[u8]) -> Result<TrapdAddonConfig> {
    let trimmed = config_json.trim_ascii();
    ensure!(!trimmed.is_empty(), "configuration JSON must not be empty");

    let mut value: serde_json::Value =
        serde_json::from_slice(trimmed).context("invalid configuration JSON")?;
    let obj = value
        .as_object_mut()
        .context("configuration JSON must be an object")?;
    obj.remove("_serviceradar");

    serde_json::from_value(value).context("invalid trapd configuration")
}

/// Converts and validates [`TrapdAddonConfig`] into a [`PreparedTrapdConfig`]
/// before any running receiver is stopped.
pub fn prepare_trapd_config(input: TrapdAddonConfig) -> Result<PreparedTrapdConfig> {
    let listen_addr_str = input.listen_addr.trim().to_owned();
    let _: SocketAddr = listen_addr_str.parse().context("invalid listen_addr")?;

    let nats_url = validate_nats_url(&input.nats.url)?;
    let nats_stream =
        non_empty(input.nats.stream).unwrap_or_else(|| DEFAULT_NATS_STREAM.to_owned());
    let nats_domain = non_empty(input.nats.domain);
    let nats_creds_file = match input.nats.creds_file {
        Some(path) => {
            let trimmed = path.trim();
            ensure!(!trimmed.is_empty(), "nats.creds_file must not be empty");
            Some(trimmed.to_owned())
        }
        None => None,
    };

    let ResolvedNatsSecurity {
        security: nats_security,
        tls_dir,
    } = resolve_nats_tls(input.nats.tls)?;

    let (grpc_listen_addr, grpc_security) = match input.grpc {
        Some(grpc) => {
            let addr_str = grpc.listen_addr.trim().to_owned();
            let _: SocketAddr = addr_str.parse().context("invalid grpc.listen_addr")?;
            let sec = SecurityConfig {
                cert_policy_file: non_empty(grpc.cert_policy_file),
                cert_policy_local_leaf_file: non_empty(grpc.cert_policy_local_leaf_file),
                mode: SecurityMode::Mtls,
                cert_dir: non_empty(grpc.cert_dir),
                cert_file: non_empty(grpc.cert_file),
                key_file: non_empty(grpc.key_file),
                ca_file: non_empty(grpc.ca_file),
                client_ca_file: non_empty(grpc.client_ca_file),
            };
            (Some(addr_str), Some(sec))
        }
        None => (None, None),
    };

    let state_dir = non_empty(input.state_dir).unwrap_or_else(|| DEFAULT_STATE_DIR.to_owned());
    let partition = non_empty(input.partition).unwrap_or_else(|| DEFAULT_PARTITION.to_owned());
    let instance_id = non_empty(input.instance_id);
    let workers = input.workers.unwrap_or(DEFAULT_WORKERS);
    let rcvbuf_bytes = input.rcvbuf_bytes.unwrap_or(DEFAULT_RCVBUF_BYTES);
    ensure!(rcvbuf_bytes >= 1, "rcvbuf_bytes must be >= 1");
    let spool_max_bytes = input.spool_max_bytes.unwrap_or(DEFAULT_SPOOL_MAX_BYTES);
    ensure!(spool_max_bytes >= 1, "spool_max_bytes must be >= 1");
    let oversized_limit = input.oversized_limit.unwrap_or(DEFAULT_OVERSIZED_LIMIT);
    ensure!(oversized_limit >= 1, "oversized_limit must be >= 1");
    let publish_timeout_ms = input
        .publish_timeout_ms
        .unwrap_or(DEFAULT_PUBLISH_TIMEOUT_MS);
    ensure!(
        publish_timeout_ms >= 100,
        "publish_timeout_ms must be >= 100"
    );
    let metrics_interval_secs = input
        .metrics_interval_secs
        .unwrap_or(DEFAULT_METRICS_INTERVAL_SECS);
    ensure!(
        metrics_interval_secs >= 1,
        "metrics_interval_secs must be >= 1"
    );

    let config = Config {
        listen_addr: listen_addr_str,
        nats_url,
        nats_stream,
        nats_domain,
        nats_creds_file,
        publish_timeout_ms,
        nats_security,
        grpc_listen_addr,
        grpc_security,
        state_dir,
        partition,
        shipped_catalog_path: non_empty(input.shipped_catalog_path),
        operator_object_bucket: non_empty(input.operator_object_bucket),
        operator_kv_bucket: non_empty(input.operator_kv_bucket),
        operator_kv_key: non_empty(input.operator_kv_key),
        instance_id,
        workers,
        rcvbuf_bytes,
        spool_max_bytes,
        spool_persistent: input.spool_persistent.unwrap_or(false),
        zstd_level: input.zstd_level.unwrap_or(DEFAULT_ZSTD_LEVEL),
        oversized_limit,
        metrics_interval_secs,
    };

    config.validate()?;

    Ok(PreparedTrapdConfig { config, tls_dir })
}

/// Parses, materializes inline TLS PEMs, and validates operator config bytes.
pub fn parse_and_prepare(config_json: &[u8]) -> Result<PreparedTrapdConfig> {
    let parsed = parse_config_json(config_json)?;
    prepare_trapd_config(parsed)
}

#[cfg(test)]
mod tests {
    use super::*;

    const CORE_EMITTED_FIXTURE: &str =
        include_str!("../../../go/pkg/agent/testdata/addonconfig_contract/trapd.json");
    const ADDON_MANIFEST: &str = include_str!("../../../addons/trapd/addon.yaml");

    fn synthetic_cert_pem(label: &str) -> String {
        format!(
            "{}{label}\n{}",
            concat!("-----BEGIN ", "CERTIFICATE-----\n"),
            concat!("-----END ", "CERTIFICATE-----\n")
        )
    }

    fn synthetic_key_pem(label: &str) -> String {
        format!(
            "{}{label}\n{}",
            concat!("-----BEGIN ", "PRIVATE KEY-----\n"),
            concat!("-----END ", "PRIVATE KEY-----\n")
        )
    }

    #[test]
    fn addon_version_matches_manifest() {
        let manifest_version = ADDON_MANIFEST
            .lines()
            .find_map(|line| line.trim().strip_prefix("version:"))
            .map(|v| v.trim().trim_matches('"').trim_matches('\''))
            .expect("addon.yaml must declare version");
        assert_eq!(ADDON_VERSION, manifest_version);
    }

    #[test]
    fn decodes_core_emitted_contract_fixture() {
        let prepared = parse_and_prepare(CORE_EMITTED_FIXTURE.as_bytes())
            .expect("core-emitted trapd config_json must decode");
        assert_eq!(prepared.config.listen_addr, "192.0.2.10:1162");
        assert_eq!(prepared.config.partition, "default");
        assert_eq!(
            prepared.config.instance_id.as_deref(),
            Some("trapd-edge-01")
        );
        assert_eq!(prepared.config.workers, 1);
        assert_eq!(prepared.config.nats_url, "tls://nats.example.test:4222");
        assert_eq!(prepared.config.nats_stream, "SNMP_TRAPS");
        assert_eq!(prepared.config.nats_domain.as_deref(), Some("edge"));
        assert_eq!(prepared.config.publish_timeout_ms, 5000);
        assert_eq!(prepared.config.metrics_interval_secs, 30);
        assert!(prepared.tls_dir.is_none());

        let sec = prepared
            .config
            .nats_security
            .expect("fixture must include nats.tls");
        assert_eq!(sec.mode, SecurityMode::Mtls);
        assert_eq!(
            sec.ca_file.as_deref(),
            Some("/etc/serviceradar/edge/nats-ca.pem")
        );
        assert_eq!(
            sec.cert_file.as_deref(),
            Some("/etc/serviceradar/edge/nats-client.pem")
        );
        assert_eq!(
            sec.key_file.as_deref(),
            Some("/etc/serviceradar/edge/nats-client-key.pem")
        );
    }

    #[test]
    fn canonical_hash_ignores_serviceradar_envelope_and_key_order() {
        let a = br#"{"listen_addr":"192.0.2.10:1162","nats":{"stream":"SNMP_TRAPS","url":"nats://192.0.2.20:4222"}}"#;
        let b = br#"{
            "_serviceradar": { "credentials": [{ "id": "cred-1" }] },
            "nats": { "url": "nats://192.0.2.20:4222", "stream": "SNMP_TRAPS" },
            "listen_addr": "192.0.2.10:1162"
        }"#;
        let c = br#"{"listen_addr":"192.0.2.10:1162","nats":{"url":"nats://192.0.2.21:4222","stream":"SNMP_TRAPS"}}"#;

        assert_eq!(canonical_config_hash(a), canonical_config_hash(b));
        assert_ne!(canonical_config_hash(a), canonical_config_hash(c));
    }

    #[test]
    fn ignores_agent_serviceradar_metadata_and_rejects_unknown_fields() {
        let with_meta = serde_json::json!({
            "listen_addr": "192.0.2.10:1162",
            "nats": { "url": "nats://192.0.2.20:4222" },
            "_serviceradar": { "credentials": [] }
        })
        .to_string();
        let prepared = parse_and_prepare(with_meta.as_bytes()).expect("_serviceradar ignored");
        assert_eq!(prepared.config.listen_addr, "192.0.2.10:1162");
        assert_eq!(prepared.config.partition, DEFAULT_PARTITION);
        assert_eq!(prepared.config.nats_stream, DEFAULT_NATS_STREAM);
        assert_eq!(prepared.config.workers, DEFAULT_WORKERS);

        let with_unknown = serde_json::json!({
            "listen_addr": "192.0.2.10:1162",
            "nats": { "url": "nats://192.0.2.20:4222" },
            "unexpected_knob": true
        })
        .to_string();
        assert!(parse_config_json(with_unknown.as_bytes()).is_err());
    }

    #[test]
    fn rejects_invalid_configs_before_receiver_start() {
        assert!(parse_and_prepare(b"").is_err());
        assert!(parse_and_prepare(b"[]").is_err());

        let cert_pem = synthetic_cert_pem("SYNTH-CERT");
        let ca_pem = synthetic_cert_pem("SYNTH-CA");
        let key_pem = synthetic_key_pem("SYNTH-KEY");

        for bad in [
            serde_json::json!({
                "listen_addr": "not-an-addr",
                "nats": { "url": "nats://192.0.2.20:4222" }
            }),
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "workers": 2,
                "nats": { "url": "nats://192.0.2.20:4222" }
            }),
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "nats": { "url": "http://192.0.2.20:4222" }
            }),
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "nats": {
                    "url": "tls://192.0.2.20:4222",
                    "tls": {}
                }
            }),
            // Partial file-path mode
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "nats": {
                    "url": "tls://192.0.2.20:4222",
                    "tls": { "ca_file": "/etc/serviceradar/edge/ca.pem" }
                }
            }),
            // Partial inline PEM mode
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "nats": {
                    "url": "tls://192.0.2.20:4222",
                    "tls": { "ca_pem": ca_pem, "cert_pem": cert_pem }
                }
            }),
            // Mixed file-path + inline PEM mode
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "nats": {
                    "url": "tls://192.0.2.20:4222",
                    "tls": {
                        "ca_file": "/etc/serviceradar/edge/ca.pem",
                        "cert_pem": cert_pem,
                        "key_pem": key_pem
                    }
                }
            }),
            // Empty PEM
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "nats": {
                    "url": "tls://192.0.2.20:4222",
                    "tls": {
                        "ca_pem": "   ",
                        "cert_pem": cert_pem,
                        "key_pem": key_pem
                    }
                }
            }),
            // Invalid grpc listen_addr
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "nats": { "url": "nats://192.0.2.20:4222" },
                "grpc": {
                    "listen_addr": "bad-addr",
                    "ca_file": "/etc/serviceradar/certs/ca.pem",
                    "cert_file": "/etc/serviceradar/certs/trapd.pem",
                    "key_file": "/etc/serviceradar/certs/trapd-key.pem"
                }
            }),
            // Missing grpc mTLS paths
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "nats": { "url": "nats://192.0.2.20:4222" },
                "grpc": {
                    "listen_addr": "192.0.2.10:50043",
                    "cert_file": "/etc/serviceradar/certs/trapd.pem"
                }
            }),
            // Invalid numeric bounds
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "publish_timeout_ms": 50,
                "nats": { "url": "nats://192.0.2.20:4222" }
            }),
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "metrics_interval_secs": 0,
                "nats": { "url": "nats://192.0.2.20:4222" }
            }),
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "rcvbuf_bytes": 0,
                "nats": { "url": "nats://192.0.2.20:4222" }
            }),
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "spool_max_bytes": 0,
                "nats": { "url": "nats://192.0.2.20:4222" }
            }),
            serde_json::json!({
                "listen_addr": "192.0.2.10:1162",
                "oversized_limit": 0,
                "nats": { "url": "nats://192.0.2.20:4222" }
            }),
        ] {
            let bytes = bad.to_string().into_bytes();
            assert!(
                parse_and_prepare(&bytes).is_err(),
                "expected config rejection for {bad}"
            );
        }

        // Userinfo secrets must never be echoed in validation errors.
        let secret_url = serde_json::json!({
            "listen_addr": "192.0.2.10:1162",
            "nats": { "url": "tls://user:synthetic-secret-token@192.0.2.20:4222" }
        })
        .to_string();
        let err = parse_and_prepare(secret_url.as_bytes())
            .err()
            .expect("userinfo URL rejected");
        assert!(!format!("{err:#}").contains("synthetic-secret-token"));
    }

    #[test]
    fn materializes_inline_pem_preserving_exact_bytes_with_0600_and_drop_cleanup() {
        let ca_pem = format!("  {}\n", synthetic_cert_pem("SYNTHETIC-CA"));
        let cert_pem = synthetic_cert_pem("SYNTHETIC-CERT");
        let key_pem = format!("{}\n", synthetic_key_pem("SYNTHETIC-KEY"));

        let raw = serde_json::json!({
            "listen_addr": "192.0.2.10:1162",
            "nats": {
                "url": "tls://192.0.2.20:4222",
                "tls": {
                    "ca_pem": ca_pem,
                    "cert_pem": cert_pem,
                    "key_pem": key_pem,
                }
            }
        })
        .to_string();

        let prepared = parse_and_prepare(raw.as_bytes()).expect("inline PEM config valid");
        let sec = prepared.config.nats_security.as_ref().unwrap();
        let ca_path = PathBuf::from(sec.ca_file.as_ref().unwrap());
        let cert_path = PathBuf::from(sec.cert_file.as_ref().unwrap());
        let key_path = PathBuf::from(sec.key_file.as_ref().unwrap());

        assert_eq!(std::fs::read_to_string(&ca_path).unwrap(), ca_pem);
        assert_eq!(std::fs::read_to_string(&cert_path).unwrap(), cert_pem);
        assert_eq!(std::fs::read_to_string(&key_path).unwrap(), key_pem);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for path in [&ca_path, &cert_path, &key_path] {
                let mode = std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
                assert_eq!(mode, 0o600, "expected 0600 on {}", path.display());
            }
        }

        let dir_path = prepared.tls_dir.as_ref().unwrap().path().to_path_buf();
        drop(prepared);
        assert!(!dir_path.exists(), "TempDir must be removed on drop");
        assert!(!ca_path.exists());
        assert!(!cert_path.exists());
        assert!(!key_path.exists());
    }
}
