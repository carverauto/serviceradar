// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Operator-supplied configuration for the `bmp-collector` native add-on,
//! strict dual-mode NATS mTLS handling (file paths OR inline 0600 temp PEMs),
//! and conversion to [`serviceradar_bmp_collector::Config`].

use std::{num::NonZeroU64, path::PathBuf};

use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serviceradar_bmp_collector::Config;
use sha2::{Digest as _, Sha256};
use tempfile::TempDir;

pub const ADDON_ID: &str = "bmp-collector";
pub const ADDON_VERSION: &str = "0.1.1";
pub const ADDON_CAPABILITY: &str = "bmp-collector:v1";

/// Operator configuration matching `addons/bmp-collector/config.schema.json`.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BmpAddonConfig {
    #[serde(default)]
    pub listen_addr: Option<String>,
    #[serde(default)]
    pub metrics_addr: Option<String>,
    #[serde(default)]
    pub max_connections: Option<usize>,
    #[serde(default)]
    pub read_buffer_bytes: Option<usize>,
    #[serde(default)]
    pub max_frame_size_bytes: Option<usize>,
    #[serde(default)]
    pub read_timeout_secs: Option<u64>,
    #[serde(default)]
    pub idle_timeout_secs: Option<u64>,
    #[serde(default)]
    pub router_heartbeat_interval_secs: Option<u64>,
    pub nats: NatsConfig,
    #[serde(default)]
    pub stream: Option<StreamConfig>,
    #[serde(default)]
    pub publish: Option<PublishConfig>,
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
    pub tls_required: Option<bool>,
    #[serde(default)]
    pub tls_first: Option<bool>,
    #[serde(default)]
    pub cert_policy_file: Option<String>,
    #[serde(default)]
    pub cert_policy_local_leaf_file: Option<String>,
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

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StreamConfig {
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub subject_prefix: Option<String>,
    #[serde(default)]
    pub peers_subject_prefix: Option<String>,
    #[serde(default)]
    pub routers_subject_prefix: Option<String>,
    #[serde(default)]
    pub subjects: Option<Vec<String>>,
    #[serde(default)]
    pub max_bytes: Option<i64>,
    #[serde(default)]
    pub replicas: Option<usize>,
    #[serde(default)]
    pub max_age_secs: Option<u64>,
    #[serde(default)]
    pub discard_policy: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PublishConfig {
    #[serde(default)]
    pub messages_per_second: Option<u64>,
    #[serde(default)]
    pub bytes_per_second: Option<u64>,
    #[serde(default)]
    pub timeout_ms: Option<u64>,
}

/// Validated collector [`Config`] paired with the ephemeral [`TempDir`] backing
/// any materialized inline PEM files. Dropping this struct deletes the files.
pub struct PreparedConfig {
    pub config: Config,
    pub tls_dir: Option<TempDir>,
}

#[derive(Default)]
struct ResolvedNatsTls {
    ca_file: Option<String>,
    cert_file: Option<String>,
    key_file: Option<String>,
    tls_dir: Option<TempDir>,
}

fn non_empty_opt(value: Option<String>, field: &str) -> Result<Option<String>> {
    match value {
        None => Ok(None),
        Some(raw) => {
            let trimmed = raw.trim();
            ensure!(!trimmed.is_empty(), "{field} must not be empty");
            Ok(Some(trimmed.to_owned()))
        }
    }
}

fn validate_nats_url(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    ensure!(!trimmed.is_empty(), "nats.url is required");

    let rest = if let Some(rest) = trimmed.strip_prefix("nats://") {
        rest
    } else if let Some(rest) = trimmed.strip_prefix("tls://") {
        rest
    } else {
        bail!("nats.url must use nats:// or tls:// scheme");
    };

    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    ensure!(!authority.is_empty(), "nats.url must include a host");
    // Reject embedded userinfo without echoing the URL (may contain secrets).
    ensure!(
        !authority.contains('@'),
        "nats.url must not contain embedded userinfo credentials"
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

fn resolve_nats_tls(tls: Option<NatsTlsConfig>) -> Result<ResolvedNatsTls> {
    let Some(tls) = tls else {
        return Ok(ResolvedNatsTls::default());
    };

    let has_any_file = tls.ca_file.is_some() || tls.cert_file.is_some() || tls.key_file.is_some();
    let has_any_pem = tls.ca_pem.is_some() || tls.cert_pem.is_some() || tls.key_pem.is_some();

    ensure!(
        !(has_any_file && has_any_pem),
        "nats.tls must use either *_file paths or inline *_pem fields, not both"
    );

    if has_any_file {
        ensure!(
            tls.cert_file.is_some() == tls.key_file.is_some(),
            "nats.tls cert_file and key_file must both be provided"
        );
        return Ok(ResolvedNatsTls {
            ca_file: non_empty_opt(tls.ca_file, "nats.tls.ca_file")?,
            cert_file: non_empty_opt(tls.cert_file, "nats.tls.cert_file")?,
            key_file: non_empty_opt(tls.key_file, "nats.tls.key_file")?,
            tls_dir: None,
        });
    }

    if has_any_pem {
        ensure!(
            tls.cert_pem.is_some() == tls.key_pem.is_some(),
            "nats.tls cert_pem and key_pem must both be provided"
        );

        let non_empty_pem = |value: Option<String>, field: &str| -> Result<Option<String>> {
            match value {
                None => Ok(None),
                Some(raw) => {
                    ensure!(!raw.trim().is_empty(), "{field} must not be empty");
                    Ok(Some(raw))
                }
            }
        };

        let ca_pem = non_empty_pem(tls.ca_pem, "nats.tls.ca_pem")?;
        let cert_pem = non_empty_pem(tls.cert_pem, "nats.tls.cert_pem")?;
        let key_pem = non_empty_pem(tls.key_pem, "nats.tls.key_pem")?;

        let dir = tempfile::tempdir().context("create ephemeral NATS TLS directory")?;
        let ca_file = match ca_pem.as_deref() {
            Some(pem) => Some(
                write_pem_file(&dir, "ca.pem", pem)?
                    .to_string_lossy()
                    .into_owned(),
            ),
            None => None,
        };
        let cert_file = match cert_pem.as_deref() {
            Some(pem) => Some(
                write_pem_file(&dir, "client.pem", pem)?
                    .to_string_lossy()
                    .into_owned(),
            ),
            None => None,
        };
        let key_file = match key_pem.as_deref() {
            Some(pem) => Some(
                write_pem_file(&dir, "client-key.pem", pem)?
                    .to_string_lossy()
                    .into_owned(),
            ),
            None => None,
        };

        return Ok(ResolvedNatsTls {
            ca_file,
            cert_file,
            key_file,
            tls_dir: Some(dir),
        });
    }

    Ok(ResolvedNatsTls::default())
}

/// Computes a canonical SHA-256 hex digest for JSON bytes so semantically
/// identical payloads with reordered object keys or whitespace produce the
/// same hash. Falls back to hashing raw bytes when input is not valid JSON.
pub fn canonical_config_hash(config_json: &[u8]) -> String {
    let mut hasher = Sha256::new();
    if let Ok(value) = serde_json::from_slice::<serde_json::Value>(config_json)
        && let Ok(canonical) = serde_json::to_vec(&value)
    {
        hasher.update(canonical);
    } else {
        hasher.update(config_json);
    }
    hex::encode(hasher.finalize())
}

/// Parses operator configuration JSON into [`BmpAddonConfig`].
///
/// Unknown fields are rejected except for the agent-injected top-level
/// `_serviceradar` credential metadata envelope.
pub fn parse_config_json(config_json: &[u8]) -> Result<BmpAddonConfig> {
    let trimmed = config_json.trim_ascii();
    ensure!(!trimmed.is_empty(), "configuration JSON must not be empty");

    let mut value: serde_json::Value =
        serde_json::from_slice(trimmed).context("invalid configuration JSON")?;
    let obj = value
        .as_object_mut()
        .context("configuration JSON must be an object")?;
    obj.remove("_serviceradar");

    serde_json::from_value(value).context("invalid BMP collector configuration")
}

/// Converts and validates [`BmpAddonConfig`] into a [`PreparedConfig`] before
/// any running collector is stopped.
pub fn prepare_config(addon_cfg: BmpAddonConfig) -> Result<PreparedConfig> {
    let nats_url = validate_nats_url(&addon_cfg.nats.url)?;
    let mut cfg = Config::new(nats_url);

    if let Some(addr) = non_empty_opt(addon_cfg.listen_addr, "listen_addr")? {
        cfg.listen_addr = addr;
    }
    if let Some(addr) = non_empty_opt(addon_cfg.metrics_addr, "metrics_addr")? {
        cfg.metrics_addr = addr;
    }
    if let Some(max_connections) = addon_cfg.max_connections {
        cfg.max_connections = max_connections;
    }
    if let Some(read_buffer_bytes) = addon_cfg.read_buffer_bytes {
        cfg.read_buffer_bytes = read_buffer_bytes;
    }
    if let Some(max_frame_size_bytes) = addon_cfg.max_frame_size_bytes {
        cfg.max_frame_size_bytes = max_frame_size_bytes;
    }
    if let Some(read_timeout_secs) = addon_cfg.read_timeout_secs {
        cfg.read_timeout_secs = read_timeout_secs;
    }
    if let Some(idle_timeout_secs) = addon_cfg.idle_timeout_secs {
        cfg.idle_timeout_secs = Some(
            NonZeroU64::new(idle_timeout_secs)
                .context("idle_timeout_secs must be >= 1 when set")?,
        );
    }
    if let Some(interval) = addon_cfg.router_heartbeat_interval_secs {
        cfg.router_heartbeat_interval_secs =
            NonZeroU64::new(interval).context("router_heartbeat_interval_secs must be >= 1")?;
    }

    cfg.nats_domain = non_empty_opt(addon_cfg.nats.domain, "nats.domain")?;
    cfg.nats_creds_file = non_empty_opt(addon_cfg.nats.creds_file, "nats.creds_file")?;
    if let Some(tls_required) = addon_cfg.nats.tls_required {
        cfg.nats_tls_required = tls_required;
    }
    if let Some(tls_first) = addon_cfg.nats.tls_first {
        cfg.nats_tls_first = tls_first;
    }
    cfg.nats_cert_policy_file =
        non_empty_opt(addon_cfg.nats.cert_policy_file, "nats.cert_policy_file")?;
    cfg.nats_cert_policy_local_leaf_file = non_empty_opt(
        addon_cfg.nats.cert_policy_local_leaf_file,
        "nats.cert_policy_local_leaf_file",
    )?;

    let ResolvedNatsTls {
        ca_file,
        cert_file,
        key_file,
        tls_dir,
    } = resolve_nats_tls(addon_cfg.nats.tls)?;
    cfg.nats_tls_ca_cert_path = ca_file;
    cfg.nats_tls_client_cert_path = cert_file;
    cfg.nats_tls_client_key_path = key_file;

    if let Some(stream) = addon_cfg.stream {
        if let Some(name) = non_empty_opt(stream.name, "stream.name")? {
            cfg.stream_name = name;
        }
        if let Some(prefix) = non_empty_opt(stream.subject_prefix, "stream.subject_prefix")? {
            cfg.subject_prefix = prefix;
        }
        if let Some(prefix) =
            non_empty_opt(stream.peers_subject_prefix, "stream.peers_subject_prefix")?
        {
            cfg.peers_subject_prefix = prefix;
        }
        if let Some(prefix) = non_empty_opt(
            stream.routers_subject_prefix,
            "stream.routers_subject_prefix",
        )? {
            cfg.routers_subject_prefix = prefix;
        }
        if let Some(subjects) = stream.subjects {
            let cleaned: Vec<String> = subjects
                .into_iter()
                .map(|s| {
                    let trimmed = s.trim();
                    ensure!(
                        !trimmed.is_empty(),
                        "stream.subjects entries must not be empty"
                    );
                    Ok(trimmed.to_owned())
                })
                .collect::<Result<_>>()?;
            cfg.stream_subjects = Some(cleaned);
        }
        if let Some(max_bytes) = stream.max_bytes {
            ensure!(max_bytes > 0, "stream.max_bytes must be > 0");
            cfg.stream_max_bytes = max_bytes;
        }
        if let Some(replicas) = stream.replicas {
            cfg.stream_replicas = replicas;
        }
        if let Some(max_age_secs) = stream.max_age_secs {
            cfg.stream_max_age_secs =
                NonZeroU64::new(max_age_secs).context("stream.max_age_secs must be >= 1")?;
        }
        if let Some(policy) = stream.discard_policy {
            cfg.set_stream_discard_policy(&policy)?;
        }
    }

    if let Some(publish) = addon_cfg.publish {
        if let Some(mps) = publish.messages_per_second {
            cfg.publish_messages_per_second = mps;
        }
        if let Some(bps) = publish.bytes_per_second {
            cfg.publish_bytes_per_second = bps;
        }
        if let Some(timeout_ms) = publish.timeout_ms {
            cfg.publish_timeout_ms = timeout_ms;
        }
    }

    cfg.validate()?;

    Ok(PreparedConfig {
        config: cfg,
        tls_dir,
    })
}

/// Parses, materializes inline TLS PEMs, and validates operator config bytes.
pub fn parse_and_prepare(config_json: &[u8]) -> Result<PreparedConfig> {
    let parsed = parse_config_json(config_json)?;
    prepare_config(parsed)
}

#[cfg(test)]
mod tests {
    use super::*;

    const CORE_EMITTED_FIXTURE: &str =
        include_str!("../../../go/pkg/agent/testdata/addonconfig_contract/bmp-collector.json");
    const ADDON_MANIFEST: &str = include_str!("../../../addons/bmp-collector/addon.yaml");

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
            .expect("core-emitted bmp-collector config_json must decode");
        assert_eq!(prepared.config.listen_addr, "192.0.2.10:11019");
        assert_eq!(prepared.config.metrics_addr, "127.0.0.1:9092");
        assert_eq!(prepared.config.max_connections, 16);
        assert_eq!(prepared.config.nats_url, "tls://nats.example.test:4222");
        assert_eq!(prepared.config.nats_domain.as_deref(), Some("edge"));
        assert!(prepared.config.nats_tls_required);
        assert!(!prepared.config.nats_tls_first);
        assert_eq!(
            prepared.config.nats_tls_ca_cert_path.as_deref(),
            Some("/etc/serviceradar/edge/nats-ca.pem")
        );
        assert_eq!(
            prepared.config.nats_tls_client_cert_path.as_deref(),
            Some("/etc/serviceradar/edge/nats-client.pem")
        );
        assert_eq!(
            prepared.config.nats_tls_client_key_path.as_deref(),
            Some("/etc/serviceradar/edge/nats-client-key.pem")
        );
        assert_eq!(prepared.config.stream_name, "ARANCINI_CAUSAL");
        assert_eq!(prepared.config.subject_prefix, "arancini.updates");
        assert_eq!(prepared.config.peers_subject_prefix, "arancini.peers");
        assert_eq!(prepared.config.routers_subject_prefix, "arancini.routers");
        assert_eq!(prepared.config.stream_replicas, 1);
        assert_eq!(prepared.config.publish_messages_per_second, 1000);
        assert_eq!(prepared.config.publish_timeout_ms, 5000);
        assert!(prepared.tls_dir.is_none());
    }

    #[test]
    fn canonical_hash_is_invariant_to_key_order_and_whitespace() {
        let a = br#"{ "nats": { "url": "nats://192.0.2.10:4222" }, "max_connections": 8 }"#;
        let b = br#"{"max_connections":8,"nats":{"url":"nats://192.0.2.10:4222"}}"#;
        assert_eq!(canonical_config_hash(a), canonical_config_hash(b));
    }

    #[test]
    fn ignores_agent_serviceradar_metadata_and_rejects_unknown_fields() {
        let with_meta = serde_json::json!({
            "nats": { "url": "nats://192.0.2.10:4222" },
            "_serviceradar": { "credentials": [] }
        })
        .to_string();
        let prepared = parse_and_prepare(with_meta.as_bytes()).expect("_serviceradar ignored");
        assert_eq!(prepared.config.nats_url, "nats://192.0.2.10:4222");

        let with_unknown = serde_json::json!({
            "nats": { "url": "nats://192.0.2.10:4222" },
            "unexpected_knob": true
        })
        .to_string();
        assert!(parse_config_json(with_unknown.as_bytes()).is_err());
    }

    #[test]
    fn rejects_invalid_configs_and_mixed_or_partial_tls() {
        assert!(parse_and_prepare(b"").is_err());
        assert!(parse_and_prepare(b"[]").is_err());

        let ca_pem = "-----BEGIN CERTIFICATE-----\nSYNTH-CA\n-----END CERTIFICATE-----\n";
        let cert_pem = "-----BEGIN CERTIFICATE-----\nSYNTH-CERT\n-----END CERTIFICATE-----\n";
        let key_pem = concat!(
            "-----BEGIN ",
            "PRIVATE KEY-----\nSYNTH-KEY\n-----END ",
            "PRIVATE KEY-----\n"
        );

        for bad in [
            serde_json::json!({ "nats": { "url": "http://192.0.2.10:4222" } }),
            serde_json::json!({ "nats": { "url": "nats://" } }),
            serde_json::json!({ "listen_addr": "bad-addr", "nats": { "url": "nats://192.0.2.10:4222" } }),
            serde_json::json!({ "metrics_addr": "bad-addr", "nats": { "url": "nats://192.0.2.10:4222" } }),
            serde_json::json!({ "max_connections": 0, "nats": { "url": "nats://192.0.2.10:4222" } }),
            serde_json::json!({ "stream": { "max_bytes": 0 }, "nats": { "url": "nats://192.0.2.10:4222" } }),
            serde_json::json!({ "stream": { "discard_policy": "drop" }, "nats": { "url": "nats://192.0.2.10:4222" } }),
            // Mixed file + inline PEM modes must be rejected.
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": { "ca_file": "/etc/serviceradar/edge/ca.pem", "ca_pem": ca_pem }
                }
            }),
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": {
                        "ca_file": "/etc/serviceradar/edge/ca.pem",
                        "cert_pem": cert_pem,
                        "key_pem": key_pem
                    }
                }
            }),
            // Partial file or inline PEM client credentials must be rejected.
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": { "cert_file": "/etc/serviceradar/edge/client.pem" }
                }
            }),
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": { "key_file": "/etc/serviceradar/edge/client-key.pem" }
                }
            }),
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": { "cert_pem": cert_pem }
                }
            }),
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": { "key_pem": key_pem }
                }
            }),
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": { "ca_pem": "   " }
                }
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
            "nats": { "url": "tls://user:synthetic-secret-token@192.0.2.10:4222" }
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
        let key_pem = concat!(
            "-----BEGIN ",
            "PRIVATE KEY-----\nSYNTHETIC-KEY\n-----END ",
            "PRIVATE KEY-----\n"
        );

        let raw = serde_json::json!({
            "nats": {
                "url": "tls://192.0.2.10:4222",
                "tls": {
                    "ca_pem": ca_pem,
                    "cert_pem": cert_pem,
                    "key_pem": key_pem
                }
            }
        })
        .to_string();

        let prepared = parse_and_prepare(raw.as_bytes()).expect("inline PEM config valid");
        let ca_path = PathBuf::from(prepared.config.nats_tls_ca_cert_path.as_ref().unwrap());
        let cert_path = PathBuf::from(prepared.config.nats_tls_client_cert_path.as_ref().unwrap());
        let key_path = PathBuf::from(prepared.config.nats_tls_client_key_path.as_ref().unwrap());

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
