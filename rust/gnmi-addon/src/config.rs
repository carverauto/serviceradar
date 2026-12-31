// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Operator-supplied configuration for the `gnmi-collector` native add-on,
//! inline TLS PEM materialization, and conversion to
//! [`serviceradar_gnmi_collector::runtime::DaemonConfig`].

use std::{net::SocketAddr, path::PathBuf, time::Duration};

use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use serviceradar_gnmi_collector::{
    batch::BatchConfig,
    desired::DEFAULT_DESIRED_BUCKET,
    leases::{DEFAULT_LEASE_BUCKET, validate_pool_id},
    runtime::{CollectorDaemon, DaemonConfig, default_replica_id},
};
use tempfile::TempDir;

pub const ADDON_ID: &str = "gnmi-collector";
pub const ADDON_VERSION: &str = "0.1.1";
pub const ADDON_CAPABILITY: &str = "gnmi-collector:v1";

const DEFAULT_PARTITION: &str = "default";
const DEFAULT_WORKERS: usize = 2;
const DEFAULT_METRICS_STREAM: &str = "metrics";
const DEFAULT_EVENTS_STREAM: &str = "events";

/// Operator configuration matching `addons/gnmi-collector/config.schema.json`.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GnmiAddonConfig {
    pub pool_id: String,
    #[serde(default)]
    pub replica_id: Option<String>,
    #[serde(default)]
    pub partition: Option<String>,
    #[serde(default)]
    pub workers: Option<usize>,
    pub nats: NatsConfig,
    #[serde(default)]
    pub desired_bucket: Option<String>,
    #[serde(default)]
    pub lease_bucket: Option<String>,
    #[serde(default)]
    pub metrics_stream: Option<String>,
    #[serde(default)]
    pub events_stream: Option<String>,
    #[serde(default)]
    pub dialout: Option<DialoutConfig>,
    #[serde(default)]
    pub batch: Option<BatchConfigJson>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NatsConfig {
    pub url: String,
    #[serde(default)]
    pub domain: Option<String>,
    #[serde(default)]
    pub inbox_prefix: Option<String>,
    #[serde(default)]
    pub tls_first: Option<bool>,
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
pub struct DialoutConfig {
    pub listen_addr: String,
    #[serde(default)]
    pub ca_file: Option<String>,
    #[serde(default)]
    pub cert_file: Option<String>,
    #[serde(default)]
    pub key_file: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BatchConfigJson {
    #[serde(default)]
    pub max_points: Option<usize>,
    #[serde(default)]
    pub max_bytes: Option<usize>,
    #[serde(default)]
    pub max_age_ms: Option<u64>,
}

/// Validated `DaemonConfig` paired with the ephemeral `TempDir` backing any
/// materialized inline PEM files. Dropping this struct removes the PEM files.
pub struct PreparedDaemonConfig {
    pub daemon_config: DaemonConfig,
    pub tls_dir: Option<TempDir>,
}

fn non_empty(value: Option<String>) -> Option<String> {
    value.and_then(|s| {
        let trimmed = s.trim();
        (!trimmed.is_empty()).then(|| trimmed.to_owned())
    })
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
    ca_file: Option<String>,
    cert_file: Option<String>,
    key_file: Option<String>,
    tls_dir: Option<TempDir>,
}

fn resolve_nats_tls(tls: Option<NatsTlsConfig>) -> Result<ResolvedNatsTls> {
    let Some(tls) = tls else {
        return Ok(ResolvedNatsTls::default());
    };

    let has_ca_pem = tls.ca_pem.is_some();
    let has_cert_pem = tls.cert_pem.is_some();
    let has_key_pem = tls.key_pem.is_some();

    ensure!(
        has_cert_pem == has_key_pem,
        "nats.tls cert_pem and key_pem must both be provided"
    );

    if let Some(ca_pem) = tls.ca_pem.as_deref() {
        ensure!(
            !ca_pem.trim().is_empty(),
            "nats.tls.ca_pem must not be empty"
        );
    }
    if let Some(cert_pem) = tls.cert_pem.as_deref() {
        ensure!(
            !cert_pem.trim().is_empty(),
            "nats.tls.cert_pem must not be empty"
        );
    }
    if let Some(key_pem) = tls.key_pem.as_deref() {
        ensure!(
            !key_pem.trim().is_empty(),
            "nats.tls.key_pem must not be empty"
        );
    }

    fn ensure_dir(slot: &mut Option<TempDir>) -> Result<&TempDir> {
        if slot.is_none() {
            *slot = Some(tempfile::tempdir().context("create ephemeral NATS TLS directory")?);
        }
        Ok(slot.as_ref().expect("TempDir initialized"))
    }

    let mut tls_dir = None;

    let ca_file = if has_ca_pem {
        let dir = ensure_dir(&mut tls_dir)?;
        Some(
            write_pem_file(dir, "ca.pem", tls.ca_pem.as_deref().unwrap())?
                .to_string_lossy()
                .into_owned(),
        )
    } else {
        non_empty(tls.ca_file)
    };

    let (cert_file, key_file) = if has_cert_pem {
        let dir = ensure_dir(&mut tls_dir)?;
        let cert = write_pem_file(dir, "client.pem", tls.cert_pem.as_deref().unwrap())?
            .to_string_lossy()
            .into_owned();
        let key = write_pem_file(dir, "client-key.pem", tls.key_pem.as_deref().unwrap())?
            .to_string_lossy()
            .into_owned();
        (Some(cert), Some(key))
    } else {
        (non_empty(tls.cert_file), non_empty(tls.key_file))
    };

    Ok(ResolvedNatsTls {
        ca_file,
        cert_file,
        key_file,
        tls_dir,
    })
}

/// Parses operator configuration JSON into [`GnmiAddonConfig`].
///
/// Unknown fields are rejected except for the agent-injected top-level
/// `_serviceradar` credential metadata envelope.
pub fn parse_config_json(config_json: &[u8]) -> Result<GnmiAddonConfig> {
    let trimmed = config_json.trim_ascii();
    ensure!(!trimmed.is_empty(), "configuration JSON must not be empty");

    let mut value: serde_json::Value =
        serde_json::from_slice(trimmed).context("invalid configuration JSON")?;
    let obj = value
        .as_object_mut()
        .context("configuration JSON must be an object")?;
    obj.remove("_serviceradar");

    serde_json::from_value(value).context("invalid gNMI collector configuration")
}

/// Converts and validates [`GnmiAddonConfig`] into a [`PreparedDaemonConfig`]
/// before any running daemon is stopped.
pub fn prepare_daemon_config(config: GnmiAddonConfig) -> Result<PreparedDaemonConfig> {
    let pool_id = config.pool_id.trim().to_owned();
    validate_pool_id(&pool_id)?;

    let replica_id = non_empty(config.replica_id).unwrap_or_else(default_replica_id);
    let partition = non_empty(config.partition).unwrap_or_else(|| DEFAULT_PARTITION.to_owned());
    let workers = config.workers.unwrap_or(DEFAULT_WORKERS);
    ensure!(workers >= 1, "workers must be >= 1");

    let ResolvedNatsTls {
        ca_file: nats_ca_file,
        cert_file: nats_cert_file,
        key_file: nats_key_file,
        tls_dir,
    } = resolve_nats_tls(config.nats.tls)?;

    let (dialout_listen_addr, dialout_ca_file, dialout_cert_file, dialout_key_file) =
        match config.dialout {
            Some(dialout) => {
                let addr: SocketAddr = dialout
                    .listen_addr
                    .trim()
                    .parse()
                    .context("invalid dialout.listen_addr")?;
                (
                    Some(addr),
                    non_empty(dialout.ca_file),
                    non_empty(dialout.cert_file),
                    non_empty(dialout.key_file),
                )
            }
            None => (None, None, None, None),
        };

    let defaults = BatchConfig::default();
    let batch = match config.batch {
        Some(batch) => {
            let max_points = batch.max_points.unwrap_or(defaults.max_points);
            let max_bytes = batch.max_bytes.unwrap_or(defaults.max_bytes);
            let max_age = match batch.max_age_ms {
                Some(ms) => {
                    ensure!(ms >= 1, "batch.max_age_ms must be >= 1");
                    Duration::from_millis(ms)
                }
                None => defaults.max_age,
            };
            BatchConfig {
                max_points,
                max_bytes,
                max_age,
            }
        }
        None => defaults,
    };

    let daemon_config = DaemonConfig {
        pool_id,
        replica_id,
        nats_url: config.nats.url.trim().to_owned(),
        nats_ca_file,
        nats_cert_file,
        nats_key_file,
        nats_creds_file: non_empty(config.nats.creds_file),
        nats_tls_first: config.nats.tls_first.unwrap_or(false),
        nats_inbox_prefix: non_empty(config.nats.inbox_prefix),
        desired_bucket: non_empty(config.desired_bucket)
            .unwrap_or_else(|| DEFAULT_DESIRED_BUCKET.to_owned()),
        lease_bucket: non_empty(config.lease_bucket)
            .unwrap_or_else(|| DEFAULT_LEASE_BUCKET.to_owned()),
        metrics_stream: non_empty(config.metrics_stream)
            .unwrap_or_else(|| DEFAULT_METRICS_STREAM.to_owned()),
        events_stream: non_empty(config.events_stream)
            .unwrap_or_else(|| DEFAULT_EVENTS_STREAM.to_owned()),
        nats_domain: non_empty(config.nats.domain),
        partition,
        workers,
        dialout_listen_addr,
        dialout_ca_file,
        dialout_cert_file,
        dialout_key_file,
        batch,
        ..DaemonConfig::default()
    };

    CollectorDaemon::validate_config(&daemon_config)?;

    Ok(PreparedDaemonConfig {
        daemon_config,
        tls_dir,
    })
}

/// Parses, materializes inline TLS PEMs, and validates operator config bytes.
pub fn parse_and_prepare(config_json: &[u8]) -> Result<PreparedDaemonConfig> {
    let parsed = parse_config_json(config_json)?;
    prepare_daemon_config(parsed)
}

#[cfg(test)]
mod tests {
    use super::*;

    const CORE_EMITTED_FIXTURE: &str =
        include_str!("../../../go/pkg/agent/testdata/addonconfig_contract/gnmi-collector.json");
    const ADDON_MANIFEST: &str = include_str!("../../../addons/gnmi-collector/addon.yaml");

    fn minimal_nats_config() -> Vec<u8> {
        serde_json::json!({
            "pool_id": "pool-edge-01",
            "nats": {
                "url": "nats://192.0.2.10:4222"
            }
        })
        .to_string()
        .into_bytes()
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
            .expect("core-emitted gnmi-collector config_json must decode");
        assert_eq!(cfg.pool_id, "pool-edge-01");
        assert_eq!(cfg.replica_id.as_deref(), Some("edge-switch-01"));
        assert_eq!(cfg.partition.as_deref(), Some("default"));
        assert_eq!(cfg.workers, Some(2));
        assert_eq!(cfg.nats.url, "tls://nats.example.test:4222");
        assert_eq!(cfg.nats.domain.as_deref(), Some("edge"));
        assert_eq!(cfg.nats.tls_first, Some(false));
        let tls = cfg.nats.tls.expect("fixture must include nats.tls");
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
        let batch = cfg.batch.expect("fixture must include batch");
        assert_eq!(batch.max_points, Some(256));
        assert_eq!(batch.max_bytes, Some(262_144));
        assert_eq!(batch.max_age_ms, Some(100));
    }

    #[test]
    fn ignores_agent_serviceradar_metadata_and_rejects_unknown_fields() {
        let with_meta = serde_json::json!({
            "pool_id": "pool-edge-01",
            "nats": { "url": "nats://192.0.2.10:4222" },
            "_serviceradar": { "credentials": [] }
        })
        .to_string();
        let prepared = parse_and_prepare(with_meta.as_bytes()).expect("_serviceradar ignored");
        assert_eq!(prepared.daemon_config.pool_id, "pool-edge-01");
        assert_eq!(prepared.daemon_config.workers, DEFAULT_WORKERS);
        assert_eq!(prepared.daemon_config.partition, DEFAULT_PARTITION);
        assert_eq!(
            prepared.daemon_config.desired_bucket,
            DEFAULT_DESIRED_BUCKET
        );
        assert_eq!(prepared.daemon_config.lease_bucket, DEFAULT_LEASE_BUCKET);

        let with_unknown = serde_json::json!({
            "pool_id": "pool-edge-01",
            "nats": { "url": "nats://192.0.2.10:4222" },
            "unexpected_knob": true
        })
        .to_string();
        assert!(parse_config_json(with_unknown.as_bytes()).is_err());
    }

    #[test]
    fn rejects_invalid_configs_before_daemon_start() {
        assert!(parse_and_prepare(b"").is_err());
        assert!(parse_and_prepare(b"[]").is_err());

        for bad in [
            serde_json::json!({
                "pool_id": "",
                "nats": { "url": "nats://192.0.2.10:4222" }
            }),
            serde_json::json!({
                "pool_id": "invalid/pool",
                "nats": { "url": "nats://192.0.2.10:4222" }
            }),
            serde_json::json!({
                "pool_id": "pool-edge-01",
                "workers": 0,
                "nats": { "url": "nats://192.0.2.10:4222" }
            }),
            serde_json::json!({
                "pool_id": "pool-edge-01",
                "nats": { "url": "http://192.0.2.10:4222" }
            }),
            serde_json::json!({
                "pool_id": "pool-edge-01",
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": { "cert_pem": "-----BEGIN CERTIFICATE-----\nSYNTH\n-----END CERTIFICATE-----\n" }
                }
            }),
            serde_json::json!({
                "pool_id": "pool-edge-01",
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": { "ca_pem": "   " }
                }
            }),
            serde_json::json!({
                "pool_id": "pool-edge-01",
                "nats": { "url": "nats://192.0.2.10:4222" },
                "dialout": { "listen_addr": "not-an-addr" }
            }),
            serde_json::json!({
                "pool_id": "pool-edge-01",
                "nats": { "url": "nats://192.0.2.10:4222" },
                "dialout": { "listen_addr": "192.0.2.10:9339" }
            }),
            serde_json::json!({
                "pool_id": "pool-edge-01",
                "nats": { "url": "nats://192.0.2.10:4222" },
                "batch": { "max_age_ms": 0 }
            }),
            serde_json::json!({
                "pool_id": "pool-edge-01",
                "nats": { "url": "nats://192.0.2.10:4222" },
                "batch": { "max_points": 0 }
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
            "pool_id": "pool-edge-01",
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
        let key_pem = "-----BEGIN PRIVATE KEY-----\nSYNTHETIC-KEY\n-----END PRIVATE KEY-----\n";

        let raw = serde_json::json!({
            "pool_id": "pool-edge-01",
            "nats": {
                "url": "tls://192.0.2.10:4222",
                "tls": {
                    "ca_file": "/nonexistent/ignored-ca.pem",
                    "cert_file": "/nonexistent/ignored-cert.pem",
                    "key_file": "/nonexistent/ignored-key.pem",
                    "ca_pem": ca_pem,
                    "cert_pem": cert_pem,
                    "key_pem": key_pem,
                }
            }
        })
        .to_string();

        let prepared = parse_and_prepare(raw.as_bytes()).expect("inline PEM config valid");
        let ca_path = PathBuf::from(prepared.daemon_config.nats_ca_file.as_ref().unwrap());
        let cert_path = PathBuf::from(prepared.daemon_config.nats_cert_file.as_ref().unwrap());
        let key_path = PathBuf::from(prepared.daemon_config.nats_key_file.as_ref().unwrap());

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

        // Sanity check minimal config uses no TempDir.
        let minimal = parse_and_prepare(&minimal_nats_config()).unwrap();
        assert!(minimal.tls_dir.is_none());
    }
}
