// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Operator-supplied configuration for the `flow-collector` native add-on,
//! strict dual-mode NATS mTLS materialization, canonical hashing, and
//! conversion to [`serviceradar_flow_collector::Config`].

use std::path::PathBuf;

use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serviceradar_flow_collector::{
    Config, HostSliceConfig, ListenerConfig, SecurityConfig, SecurityMode, TlsConfig,
};
use sha2::{Digest as _, Sha256};
use tempfile::TempDir;

pub const ADDON_ID: &str = "flow-collector";
pub const ADDON_VERSION: &str = "0.1.0";
pub const ADDON_CAPABILITY: &str = "flow-collector:v1";

const DEFAULT_STREAM_NAME: &str = "flows";
const DEFAULT_PARTITION: &str = "default";
const DEFAULT_STREAM_MAX_BYTES: i64 = 10 * 1024 * 1024 * 1024;
const DEFAULT_STREAM_MAX_AGE_SECS: u64 = 6 * 60 * 60;
const DEFAULT_STREAM_REPLICAS: usize = 1;
const DEFAULT_CHANNEL_SIZE: usize = 10_000;
const DEFAULT_BATCH_SIZE: usize = 100;
const DEFAULT_PUBLISH_TIMEOUT_MS: u64 = 5_000;

/// Operator configuration matching `addons/flow-collector/config.schema.json`.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FlowCollectorAddonConfig {
    pub nats: NatsConfig,
    #[serde(default)]
    pub stream_name: Option<String>,
    #[serde(default)]
    pub stream_subjects: Option<Vec<String>>,
    #[serde(default)]
    pub stream_max_bytes: Option<i64>,
    #[serde(default)]
    pub stream_max_age_secs: Option<u64>,
    #[serde(default)]
    pub stream_replicas: Option<usize>,
    #[serde(default)]
    pub partition: Option<String>,
    #[serde(default)]
    pub channel_size: Option<usize>,
    #[serde(default)]
    pub batch_size: Option<usize>,
    #[serde(default)]
    pub publish_timeout_ms: Option<u64>,
    #[serde(default)]
    pub rehome_state_path: Option<String>,
    #[serde(default)]
    pub ready_state_path: Option<String>,
    #[serde(default)]
    pub metrics_addr: Option<String>,
    #[serde(default)]
    pub host_slices: Vec<HostSliceConfig>,
    #[serde(default)]
    pub host_slice_allowlist: Vec<String>,
    pub listeners: Vec<ListenerConfig>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NatsConfig {
    pub url: String,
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

/// Validated `Config` paired with the ephemeral `TempDir` backing any
/// materialized inline PEM files. Dropping this struct removes the PEM files.
pub struct PreparedFlowConfig {
    pub config: Config,
    pub tls_dir: Option<TempDir>,
}

fn non_empty(value: Option<String>) -> Option<String> {
    value.and_then(|s| {
        let trimmed = s.trim();
        (!trimmed.is_empty()).then(|| trimmed.to_owned())
    })
}

fn require_non_empty(field: &str, value: Option<String>) -> Result<String> {
    let raw = value.with_context(|| format!("{field} is required"))?;
    let trimmed = raw.trim();
    ensure!(!trimmed.is_empty(), "{field} must not be empty");
    Ok(trimmed.to_owned())
}

fn require_non_empty_pem(field: &str, value: Option<String>) -> Result<String> {
    let raw = value.with_context(|| format!("{field} is required"))?;
    ensure!(!raw.trim().is_empty(), "{field} must not be empty");
    Ok(raw)
}

fn validate_nats_url(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    ensure!(!trimmed.is_empty(), "nats.url must not be empty");

    let rest = if let Some(rest) = trimmed.strip_prefix("nats://") {
        rest
    } else if let Some(rest) = trimmed.strip_prefix("tls://") {
        rest
    } else {
        bail!("nats.url must use nats:// or tls:// scheme");
    };

    let authority = rest.split(['/', '?', '#']).next().unwrap_or(rest);
    ensure!(!authority.is_empty(), "nats.url must include a host");
    // Never echo the URL or authority in the error message because it may
    // carry embedded credentials.
    ensure!(
        !authority.contains('@'),
        "nats.url must not embed userinfo credentials"
    );

    Ok(trimmed.to_owned())
}

fn write_pem_file(dir: &TempDir, name: &str, contents: &str) -> Result<PathBuf> {
    let path = dir.path().join(name);
    std::fs::write(&path, contents)
        .with_context(|| format!("write ephemeral TLS file {}", path.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))
            .with_context(|| format!("chmod 0600 {}", path.display()))?;
    }
    Ok(path)
}

#[derive(Default)]
struct ResolvedNatsTls {
    security: Option<SecurityConfig>,
    tls_dir: Option<TempDir>,
}

fn resolve_nats_tls(tls: Option<NatsTlsConfig>) -> Result<ResolvedNatsTls> {
    let Some(tls) = tls else {
        return Ok(ResolvedNatsTls::default());
    };

    let has_any_file = tls.ca_file.is_some() || tls.cert_file.is_some() || tls.key_file.is_some();
    let has_any_pem = tls.ca_pem.is_some() || tls.cert_pem.is_some() || tls.key_pem.is_some();

    ensure!(
        !(has_any_file && has_any_pem),
        "nats.tls cannot mix file path fields (*_file) with inline PEM fields (*_pem)"
    );

    if has_any_pem {
        let ca_pem = require_non_empty_pem("nats.tls.ca_pem", tls.ca_pem)?;
        let cert_pem = require_non_empty_pem("nats.tls.cert_pem", tls.cert_pem)?;
        let key_pem = require_non_empty_pem("nats.tls.key_pem", tls.key_pem)?;

        let dir = tempfile::tempdir().context("create ephemeral NATS TLS directory")?;
        let ca_path = write_pem_file(&dir, "ca.pem", &ca_pem)?;
        let cert_path = write_pem_file(&dir, "client.pem", &cert_pem)?;
        let key_path = write_pem_file(&dir, "client-key.pem", &key_pem)?;

        return Ok(ResolvedNatsTls {
            security: Some(SecurityConfig {
                cert_policy_file: None,
                cert_policy_local_leaf_file: None,
                mode: SecurityMode::Mtls,
                cert_dir: None,
                tls: Some(TlsConfig {
                    ca_file: Some(ca_path.to_string_lossy().into_owned()),
                    cert_file: Some(cert_path.to_string_lossy().into_owned()),
                    key_file: Some(key_path.to_string_lossy().into_owned()),
                }),
            }),
            tls_dir: Some(dir),
        });
    }

    if has_any_file {
        let ca_file = require_non_empty("nats.tls.ca_file", tls.ca_file)?;
        let cert_file = require_non_empty("nats.tls.cert_file", tls.cert_file)?;
        let key_file = require_non_empty("nats.tls.key_file", tls.key_file)?;

        return Ok(ResolvedNatsTls {
            security: Some(SecurityConfig {
                cert_policy_file: None,
                cert_policy_local_leaf_file: None,
                mode: SecurityMode::Mtls,
                cert_dir: None,
                tls: Some(TlsConfig {
                    ca_file: Some(ca_file),
                    cert_file: Some(cert_file),
                    key_file: Some(key_file),
                }),
            }),
            tls_dir: None,
        });
    }

    Ok(ResolvedNatsTls::default())
}

fn canonicalize_json(value: serde_json::Value) -> serde_json::Value {
    match value {
        serde_json::Value::Object(map) => {
            let mut entries: Vec<(String, serde_json::Value)> = map.into_iter().collect();
            entries.sort_by(|left, right| left.0.cmp(&right.0));
            let mut sorted = serde_json::Map::with_capacity(entries.len());
            for (k, v) in entries {
                sorted.insert(k, canonicalize_json(v));
            }
            serde_json::Value::Object(sorted)
        }
        serde_json::Value::Array(items) => {
            serde_json::Value::Array(items.into_iter().map(canonicalize_json).collect())
        }
        other => other,
    }
}

/// Computes a deterministic SHA-256 hex digest over canonicalized JSON (with
/// sorted object keys and without the agent-injected `_serviceradar` envelope).
/// Falls back to hashing the raw bytes when `config_json` is not valid JSON.
pub fn canonical_config_hash(config_json: &[u8]) -> String {
    let mut hasher = Sha256::new();
    let trimmed = config_json.trim_ascii();
    if let Ok(mut value) = serde_json::from_slice::<serde_json::Value>(trimmed) {
        if let Some(obj) = value.as_object_mut() {
            obj.remove("_serviceradar");
        }
        let canonical = canonicalize_json(value);
        if let Ok(bytes) = serde_json::to_vec(&canonical) {
            hasher.update(bytes);
            return hex::encode(hasher.finalize());
        }
    }
    hasher.update(config_json);
    hex::encode(hasher.finalize())
}

/// Parses operator configuration JSON into [`FlowCollectorAddonConfig`].
///
/// Unknown fields are rejected except for the agent-injected top-level
/// `_serviceradar` credential metadata envelope.
pub fn parse_config_json(config_json: &[u8]) -> Result<FlowCollectorAddonConfig> {
    let trimmed = config_json.trim_ascii();
    ensure!(!trimmed.is_empty(), "configuration JSON must not be empty");

    let mut value: serde_json::Value =
        serde_json::from_slice(trimmed).context("invalid configuration JSON")?;
    let obj = value
        .as_object_mut()
        .context("configuration JSON must be an object")?;
    obj.remove("_serviceradar");

    serde_json::from_value(value).context("invalid flow-collector configuration")
}

/// Converts and validates [`FlowCollectorAddonConfig`] into a
/// [`PreparedFlowConfig`] before any running collector is stopped.
pub fn prepare_flow_config(config: FlowCollectorAddonConfig) -> Result<PreparedFlowConfig> {
    let nats_url = validate_nats_url(&config.nats.url)?;
    let ResolvedNatsTls { security, tls_dir } = resolve_nats_tls(config.nats.tls)?;

    let batch_size = config.batch_size.unwrap_or(DEFAULT_BATCH_SIZE);
    ensure!(batch_size >= 1, "batch_size must be >= 1");

    let publish_timeout_ms = config
        .publish_timeout_ms
        .unwrap_or(DEFAULT_PUBLISH_TIMEOUT_MS);
    ensure!(publish_timeout_ms >= 1, "publish_timeout_ms must be >= 1");

    let collector_config = Config {
        nats_url,
        nats_domain: non_empty(config.nats.domain),
        nats_creds_file: non_empty(config.nats.creds_file),
        stream_name: non_empty(config.stream_name)
            .unwrap_or_else(|| DEFAULT_STREAM_NAME.to_owned()),
        stream_subjects: config.stream_subjects,
        stream_max_bytes: config.stream_max_bytes.unwrap_or(DEFAULT_STREAM_MAX_BYTES),
        stream_max_age_secs: config
            .stream_max_age_secs
            .unwrap_or(DEFAULT_STREAM_MAX_AGE_SECS),
        stream_replicas: config.stream_replicas.unwrap_or(DEFAULT_STREAM_REPLICAS),
        rehome_state_path: non_empty(config.rehome_state_path).map(PathBuf::from),
        ready_state_path: non_empty(config.ready_state_path).map(PathBuf::from),
        partition: non_empty(config.partition).unwrap_or_else(|| DEFAULT_PARTITION.to_owned()),
        channel_size: config.channel_size.unwrap_or(DEFAULT_CHANNEL_SIZE),
        batch_size,
        publish_timeout_ms,
        security,
        metrics_addr: non_empty(config.metrics_addr),
        host_slices: config.host_slices,
        host_slice_allowlist: config.host_slice_allowlist,
        template_store: None,
        listeners: config.listeners,
    };

    collector_config.validate()?;

    Ok(PreparedFlowConfig {
        config: collector_config,
        tls_dir,
    })
}

/// Parses, materializes inline TLS PEMs, and validates operator config bytes.
pub fn parse_and_prepare(config_json: &[u8]) -> Result<PreparedFlowConfig> {
    let parsed = parse_config_json(config_json)?;
    prepare_flow_config(parsed)
}

#[cfg(test)]
mod tests {
    use super::*;

    const CORE_EMITTED_FIXTURE: &str =
        include_str!("../../../go/pkg/agent/testdata/addonconfig_contract/flow-collector.json");
    const ADDON_MANIFEST: &str = include_str!("../../../addons/flow-collector/addon.yaml");

    fn minimal_config() -> serde_json::Value {
        serde_json::json!({
            "nats": {
                "url": "nats://192.0.2.10:4222"
            },
            "listeners": [
                {
                    "protocol": "sflow",
                    "listen_addr": "127.0.0.1:0",
                    "subject": "flows.raw.sflow"
                }
            ]
        })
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
        let cfg = parse_config_json(CORE_EMITTED_FIXTURE.as_bytes())
            .expect("core-emitted flow-collector config_json must decode");
        assert_eq!(cfg.nats.url, "tls://nats.example.test:4222");
        assert_eq!(cfg.nats.domain.as_deref(), Some("edge"));
        assert_eq!(cfg.stream_name.as_deref(), Some("flows"));
        assert_eq!(cfg.partition.as_deref(), Some("default"));
        assert_eq!(cfg.channel_size, Some(10_000));
        assert_eq!(cfg.batch_size, Some(100));
        assert_eq!(cfg.publish_timeout_ms, Some(5_000));
        assert_eq!(cfg.listeners.len(), 2);

        let tls = cfg
            .nats
            .tls
            .as_ref()
            .expect("fixture must include nats.tls");
        assert_eq!(
            tls.ca_file.as_deref(),
            Some("/etc/serviceradar/edge/nats-ca.pem")
        );
        assert_eq!(
            tls.cert_file.as_deref(),
            Some("/etc/serviceradar/edge/nats-client.pem")
        );
        assert_eq!(
            tls.key_file.as_deref(),
            Some("/etc/serviceradar/edge/nats-client-key.pem")
        );

        let prepared = prepare_flow_config(cfg).expect("fixture must pass full validation");
        assert!(prepared.tls_dir.is_none());
        assert_eq!(prepared.config.stream_name, "flows");
    }

    #[test]
    fn canonical_hash_ignores_key_order_and_serviceradar_envelope() {
        let first = br#"{"stream_name":"flows","nats":{"url":"nats://192.0.2.10:4222"},"listeners":[{"subject":"flows.raw.sflow","listen_addr":"127.0.0.1:0","protocol":"sflow"}],"_serviceradar":{"token":"a"}}"#;
        let second = br#"{"listeners":[{"protocol":"sflow","listen_addr":"127.0.0.1:0","subject":"flows.raw.sflow"}],"nats":{"url":"nats://192.0.2.10:4222"},"stream_name":"flows","_serviceradar":{"token":"b"}}"#;
        assert_eq!(canonical_config_hash(first), canonical_config_hash(second));

        let changed = br#"{"listeners":[{"protocol":"sflow","listen_addr":"127.0.0.1:0","subject":"flows.raw.sflow"}],"nats":{"url":"nats://198.51.100.10:4222"},"stream_name":"flows"}"#;
        assert_ne!(canonical_config_hash(first), canonical_config_hash(changed));
    }

    #[test]
    fn ignores_agent_serviceradar_metadata_and_rejects_unknown_fields() {
        let mut with_meta = minimal_config();
        with_meta["_serviceradar"] = serde_json::json!({ "credentials": [] });
        let prepared =
            parse_and_prepare(with_meta.to_string().as_bytes()).expect("_serviceradar ignored");
        assert_eq!(prepared.config.stream_name, DEFAULT_STREAM_NAME);
        assert_eq!(prepared.config.partition, DEFAULT_PARTITION);
        assert_eq!(prepared.config.channel_size, DEFAULT_CHANNEL_SIZE);
        assert_eq!(prepared.config.batch_size, DEFAULT_BATCH_SIZE);

        let mut with_unknown = minimal_config();
        with_unknown["unexpected_knob"] = serde_json::json!(true);
        assert!(parse_config_json(with_unknown.to_string().as_bytes()).is_err());
    }

    #[test]
    fn rejects_invalid_mixed_partial_and_secret_urls_before_start() {
        assert!(parse_and_prepare(b"").is_err());
        assert!(parse_and_prepare(b"[]").is_err());

        for bad in [
            serde_json::json!({
                "nats": { "url": "http://192.0.2.10:4222" },
                "listeners": [{ "protocol": "sflow", "listen_addr": "127.0.0.1:0", "subject": "flows.raw.sflow" }]
            }),
            serde_json::json!({
                "nats": { "url": "nats://192.0.2.10:4222" },
                "listeners": []
            }),
            serde_json::json!({
                "nats": { "url": "nats://192.0.2.10:4222" },
                "batch_size": 0,
                "listeners": [{ "protocol": "sflow", "listen_addr": "127.0.0.1:0", "subject": "flows.raw.sflow" }]
            }),
            serde_json::json!({
                "nats": { "url": "nats://192.0.2.10:4222" },
                "listeners": [{ "protocol": "sflow", "listen_addr": "127.0.0.1:0", "subject": "flows.raw.>" }]
            }),
            // Mixed file path and inline PEM must be rejected.
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": {
                        "ca_file": "/etc/serviceradar/edge/nats-ca.pem",
                        "cert_pem": "SYNTH-CERT",
                        "key_pem": "SYNTH-KEY"
                    }
                },
                "listeners": [{ "protocol": "sflow", "listen_addr": "127.0.0.1:0", "subject": "flows.raw.sflow" }]
            }),
            // Partial inline PEM must be rejected.
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": {
                        "cert_pem": "SYNTH-CERT",
                        "key_pem": "SYNTH-KEY"
                    }
                },
                "listeners": [{ "protocol": "sflow", "listen_addr": "127.0.0.1:0", "subject": "flows.raw.sflow" }]
            }),
            // Empty inline PEM must be rejected.
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": {
                        "ca_pem": "   ",
                        "cert_pem": "SYNTH-CERT",
                        "key_pem": "SYNTH-KEY"
                    }
                },
                "listeners": [{ "protocol": "sflow", "listen_addr": "127.0.0.1:0", "subject": "flows.raw.sflow" }]
            }),
            // Partial file paths must be rejected.
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": {
                        "ca_file": "/etc/serviceradar/edge/nats-ca.pem",
                        "cert_file": "/etc/serviceradar/edge/nats-client.pem"
                    }
                },
                "listeners": [{ "protocol": "sflow", "listen_addr": "127.0.0.1:0", "subject": "flows.raw.sflow" }]
            }),
        ] {
            let bytes = bad.to_string().into_bytes();
            assert!(
                parse_and_prepare(&bytes).is_err(),
                "expected config rejection for {bad}"
            );
        }

        // Userinfo secrets must not be echoed in validation errors.
        let secret_url = serde_json::json!({
            "nats": { "url": "tls://user:synthetic-secret-token@192.0.2.10:4222" },
            "listeners": [{ "protocol": "sflow", "listen_addr": "127.0.0.1:0", "subject": "flows.raw.sflow" }]
        })
        .to_string();
        let err = parse_and_prepare(secret_url.as_bytes())
            .err()
            .expect("userinfo URL rejected");
        assert!(!format!("{err:#}").contains("synthetic-secret-token"));
    }

    #[test]
    fn materializes_inline_pem_with_0600_mode_and_cleans_up_on_drop() {
        let ca_pem = "-----BEGIN CERTIFICATE-----\nSYNTHETIC-CA\n-----END CERTIFICATE-----\n";
        let cert_pem = "-----BEGIN CERTIFICATE-----\nSYNTHETIC-CERT\n-----END CERTIFICATE-----\n";
        let key_pem = "-----BEGIN PRIVATE KEY-----\nSYNTHETIC-KEY\n-----END PRIVATE KEY-----\n";

        let raw = serde_json::json!({
            "nats": {
                "url": "tls://192.0.2.10:4222",
                "tls": {
                    "ca_pem": ca_pem,
                    "cert_pem": cert_pem,
                    "key_pem": key_pem,
                }
            },
            "listeners": [{ "protocol": "sflow", "listen_addr": "127.0.0.1:0", "subject": "flows.raw.sflow" }]
        })
        .to_string();

        let prepared = parse_and_prepare(raw.as_bytes()).expect("inline PEM config valid");
        let security = prepared.config.security.as_ref().expect("security set");
        let ca_path = security.ca_file_path().unwrap();
        let cert_path = security.cert_file_path().unwrap();
        let key_path = security.key_file_path().unwrap();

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

        // Minimal config uses no TempDir and no security block.
        let minimal = parse_and_prepare(minimal_config().to_string().as_bytes()).unwrap();
        assert!(minimal.tls_dir.is_none());
        assert!(minimal.config.security.is_none());
    }
}
