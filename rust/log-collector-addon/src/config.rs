// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Operator-supplied configuration for the `log-collector` native add-on,
//! strict dual-mode NATS mTLS validation and 0600 PEM materialization, and
//! conversion to [`serviceradar_log_collector::Config`].

use std::path::PathBuf;

use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use serviceradar_log_collector::config::{
    Config as CollectorConfig, FlowggerInput, HealthConfig, NatsRulesConfig,
    NatsTlsConfig as CollectorNatsTlsConfig, OtelInput, RulesConfig, validate_nats_url,
};
use tempfile::TempDir;

pub const ADDON_ID: &str = "log-collector";
pub const ADDON_VERSION: &str = "0.1.0";
pub const ADDON_CAPABILITY: &str = "log-collector:v1";

const DEFAULT_FLOWGGER_CONFIG: &str = "/etc/serviceradar/flowgger.toml";
const DEFAULT_OTEL_CONFIG: &str = "/etc/serviceradar/otel.toml";
const DEFAULT_HEALTH_LISTEN_ADDR: &str = "127.0.0.1:50044";
const DEFAULT_RULES_STREAM: &str = "events";
const DEFAULT_RULES_SUBJECT: &str = "logs.syslog";
const DEFAULT_RULES_BUCKET: &str = "serviceradar-zen-rules";

/// Operator configuration matching `addons/log-collector/config.schema.json`.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LogCollectorAddonConfig {
    #[serde(default)]
    pub flowgger: Option<InputSection>,
    #[serde(default)]
    pub otel: Option<InputSection>,
    #[serde(default)]
    pub health: Option<HealthSection>,
    pub nats: NatsConfig,
    #[serde(default)]
    pub rules: Option<RulesSection>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InputSection {
    #[serde(default)]
    pub enabled: Option<bool>,
    #[serde(default)]
    pub config_file: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HealthSection {
    #[serde(default)]
    pub listen_addr: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NatsConfig {
    pub url: String,
    #[serde(default)]
    pub domain: Option<String>,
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

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RulesSection {
    #[serde(default)]
    pub stream_name: Option<String>,
    #[serde(default)]
    pub subject: Option<String>,
    #[serde(default)]
    pub bucket: Option<String>,
}

/// Validated `CollectorConfig` paired with the ephemeral `TempDir` backing any
/// materialized inline PEM files. Dropping this struct removes the PEM files.
pub struct PreparedCollectorConfig {
    pub collector_config: CollectorConfig,
    pub tls_dir: Option<TempDir>,
}

fn non_empty_trimmed(value: Option<String>) -> Option<String> {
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

#[derive(Default)]
struct ResolvedNatsTls {
    tls: Option<CollectorNatsTlsConfig>,
    tls_dir: Option<TempDir>,
}

/// Enforce strict dual-mode NATS mTLS: either all three `*_file` paths OR all
/// three inline `*_pem` blobs (materialized verbatim to mode-0600 tempfiles).
/// Mixed or partial modes are rejected.
fn resolve_nats_tls(nats_url: &str, tls: Option<NatsTlsConfig>) -> Result<ResolvedNatsTls> {
    let is_tls_scheme = nats_url.trim().starts_with("tls://");
    let Some(tls) = tls else {
        ensure!(
            !is_tls_scheme,
            "nats.url with tls:// requires nats.tls mTLS configuration"
        );
        return Ok(ResolvedNatsTls::default());
    };

    let has_any_file = tls.ca_file.is_some() || tls.cert_file.is_some() || tls.key_file.is_some();
    let has_any_pem = tls.ca_pem.is_some() || tls.cert_pem.is_some() || tls.key_pem.is_some();

    ensure!(
        !(has_any_file && has_any_pem),
        "nats.tls must not mix *_file paths and inline *_pem values"
    );

    if has_any_pem {
        let ca_pem = tls
            .ca_pem
            .as_deref()
            .filter(|v| !v.trim().is_empty())
            .context("nats.tls inline PEM mode requires ca_pem, cert_pem, and key_pem")?;
        let cert_pem = tls
            .cert_pem
            .as_deref()
            .filter(|v| !v.trim().is_empty())
            .context("nats.tls inline PEM mode requires ca_pem, cert_pem, and key_pem")?;
        let key_pem = tls
            .key_pem
            .as_deref()
            .filter(|v| !v.trim().is_empty())
            .context("nats.tls inline PEM mode requires ca_pem, cert_pem, and key_pem")?;

        let dir = tempfile::tempdir().context("create ephemeral NATS TLS directory")?;
        let ca_path = write_pem_file(&dir, "ca.pem", ca_pem)?
            .to_string_lossy()
            .into_owned();
        let cert_path = write_pem_file(&dir, "client.pem", cert_pem)?
            .to_string_lossy()
            .into_owned();
        let key_path = write_pem_file(&dir, "client-key.pem", key_pem)?
            .to_string_lossy()
            .into_owned();

        return Ok(ResolvedNatsTls {
            tls: Some(CollectorNatsTlsConfig {
                cert_file: cert_path,
                key_file: key_path,
                ca_file: Some(ca_path),
                cert_policy_file: None,
                cert_policy_local_leaf_file: None,
            }),
            tls_dir: Some(dir),
        });
    }

    if has_any_file {
        let ca_file = non_empty_trimmed(tls.ca_file)
            .context("nats.tls file mode requires ca_file, cert_file, and key_file")?;
        let cert_file = non_empty_trimmed(tls.cert_file)
            .context("nats.tls file mode requires ca_file, cert_file, and key_file")?;
        let key_file = non_empty_trimmed(tls.key_file)
            .context("nats.tls file mode requires ca_file, cert_file, and key_file")?;

        return Ok(ResolvedNatsTls {
            tls: Some(CollectorNatsTlsConfig {
                cert_file,
                key_file,
                ca_file: Some(ca_file),
                cert_policy_file: None,
                cert_policy_local_leaf_file: None,
            }),
            tls_dir: None,
        });
    }

    anyhow::bail!(
        "nats.tls must specify either ca_file/cert_file/key_file or ca_pem/cert_pem/key_pem"
    )
}

/// Parses operator configuration JSON into [`LogCollectorAddonConfig`].
///
/// Unknown fields are rejected except for the agent-injected top-level
/// `_serviceradar` credential metadata envelope.
pub fn parse_config_json(config_json: &[u8]) -> Result<LogCollectorAddonConfig> {
    let trimmed = config_json.trim_ascii();
    ensure!(!trimmed.is_empty(), "configuration JSON must not be empty");

    let mut value: serde_json::Value =
        serde_json::from_slice(trimmed).context("invalid configuration JSON")?;
    let obj = value
        .as_object_mut()
        .context("configuration JSON must be an object")?;
    obj.remove("_serviceradar");

    serde_json::from_value(value).context("invalid log-collector configuration")
}

/// Converts and validates [`LogCollectorAddonConfig`] into a
/// [`PreparedCollectorConfig`] before any running collector is stopped.
pub fn prepare_collector_config(
    config: LogCollectorAddonConfig,
) -> Result<PreparedCollectorConfig> {
    validate_nats_url(&config.nats.url)?;
    let nats_url = config.nats.url.trim().to_owned();
    let ResolvedNatsTls { tls, tls_dir } = resolve_nats_tls(&nats_url, config.nats.tls)?;

    let flowgger = match config.flowgger {
        Some(section) => FlowggerInput {
            enabled: section.enabled.unwrap_or(true),
            config_file: non_empty_trimmed(section.config_file)
                .unwrap_or_else(|| DEFAULT_FLOWGGER_CONFIG.to_owned()),
        },
        None => FlowggerInput {
            enabled: true,
            config_file: DEFAULT_FLOWGGER_CONFIG.to_owned(),
        },
    };

    let otel = match config.otel {
        Some(section) => OtelInput {
            enabled: section.enabled.unwrap_or(true),
            config_file: non_empty_trimmed(section.config_file)
                .unwrap_or_else(|| DEFAULT_OTEL_CONFIG.to_owned()),
        },
        None => OtelInput {
            enabled: true,
            config_file: DEFAULT_OTEL_CONFIG.to_owned(),
        },
    };

    let health = HealthConfig {
        listen_addr: config
            .health
            .and_then(|section| non_empty_trimmed(section.listen_addr))
            .unwrap_or_else(|| DEFAULT_HEALTH_LISTEN_ADDR.to_owned()),
    };

    let rules = config.rules.map(|section| RulesConfig {
        stream_name: non_empty_trimmed(section.stream_name)
            .unwrap_or_else(|| DEFAULT_RULES_STREAM.to_owned()),
        subject: non_empty_trimmed(section.subject)
            .unwrap_or_else(|| DEFAULT_RULES_SUBJECT.to_owned()),
        nats: Some(NatsRulesConfig {
            url: nats_url,
            domain: non_empty_trimmed(config.nats.domain),
            bucket: non_empty_trimmed(section.bucket)
                .unwrap_or_else(|| DEFAULT_RULES_BUCKET.to_owned()),
            creds_file: non_empty_trimmed(config.nats.creds_file),
            tls,
        }),
        datasvc: None,
    });

    let collector_config = CollectorConfig {
        flowgger,
        otel,
        health,
        rules,
    };

    collector_config.validate()?;

    Ok(PreparedCollectorConfig {
        collector_config,
        tls_dir,
    })
}

/// Parses, materializes inline TLS PEMs, and validates operator config bytes.
pub fn parse_and_prepare(config_json: &[u8]) -> Result<PreparedCollectorConfig> {
    let parsed = parse_config_json(config_json)?;
    prepare_collector_config(parsed)
}

#[cfg(test)]
mod tests {
    use super::*;

    const CORE_EMITTED_FIXTURE: &str =
        include_str!("../../../go/pkg/agent/testdata/addonconfig_contract/log-collector.json");
    const ADDON_MANIFEST: &str = include_str!("../../../addons/log-collector/addon.yaml");

    fn synthetic_ca_pem() -> &'static str {
        concat!(
            "-----BEGIN ",
            "CERTIFICATE-----\nSYNTHETIC-CA\n-----END ",
            "CERTIFICATE-----\n"
        )
    }

    fn synthetic_cert_pem() -> &'static str {
        concat!(
            "-----BEGIN ",
            "CERTIFICATE-----\nSYNTHETIC-CERT\n-----END ",
            "CERTIFICATE-----\n"
        )
    }

    fn synthetic_key_pem() -> &'static str {
        concat!(
            "-----BEGIN ",
            "PRIVATE KEY-----\nSYNTHETIC-KEY\n-----END ",
            "PRIVATE KEY-----\n"
        )
    }

    fn minimal_nats_config() -> Vec<u8> {
        serde_json::json!({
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
        let prepared = parse_and_prepare(CORE_EMITTED_FIXTURE.as_bytes())
            .expect("core-emitted log-collector config_json must decode and validate");
        assert!(prepared.collector_config.flowgger.enabled);
        assert!(prepared.collector_config.otel.enabled);
        assert_eq!(
            prepared.collector_config.health.listen_addr,
            "127.0.0.1:50044"
        );
        let rules = prepared
            .collector_config
            .rules
            .expect("fixture must include rules");
        assert_eq!(rules.stream_name, "events");
        assert_eq!(rules.subject, "logs.syslog");
        let nats = rules.nats.expect("rules must inherit nats config");
        assert_eq!(nats.url, "tls://nats.example.test:4222");
        assert_eq!(nats.domain.as_deref(), Some("edge"));
        assert_eq!(nats.bucket, "serviceradar-zen-rules");
        let tls = nats.tls.expect("fixture must include nats.tls");
        assert_eq!(
            tls.ca_file.as_deref(),
            Some("/etc/serviceradar/edge/nats-ca.pem")
        );
        assert_eq!(tls.cert_file, "/etc/serviceradar/edge/nats-client.pem");
        assert_eq!(tls.key_file, "/etc/serviceradar/edge/nats-client-key.pem");
    }

    #[test]
    fn ignores_agent_serviceradar_metadata_and_rejects_unknown_fields() {
        let with_meta = serde_json::json!({
            "nats": { "url": "nats://192.0.2.10:4222" },
            "_serviceradar": { "credentials": [] }
        })
        .to_string();
        let prepared = parse_and_prepare(with_meta.as_bytes()).expect("_serviceradar ignored");
        assert!(prepared.collector_config.flowgger.enabled);
        assert!(prepared.collector_config.otel.enabled);
        assert_eq!(
            prepared.collector_config.health.listen_addr,
            DEFAULT_HEALTH_LISTEN_ADDR
        );

        let with_unknown = serde_json::json!({
            "nats": { "url": "nats://192.0.2.10:4222" },
            "unexpected_knob": true
        })
        .to_string();
        assert!(parse_config_json(with_unknown.as_bytes()).is_err());
    }

    #[test]
    fn rejects_invalid_configs_and_never_echoes_url_secrets() {
        assert!(parse_and_prepare(b"").is_err());
        assert!(parse_and_prepare(b"[]").is_err());

        for bad in [
            serde_json::json!({
                "flowgger": { "enabled": false },
                "otel": { "enabled": false },
                "nats": { "url": "nats://192.0.2.10:4222" }
            }),
            serde_json::json!({
                "health": { "listen_addr": "not-an-addr" },
                "nats": { "url": "nats://192.0.2.10:4222" }
            }),
            serde_json::json!({
                "nats": { "url": "http://192.0.2.10:4222" }
            }),
            serde_json::json!({
                "nats": { "url": "nats://:4222" }
            }),
            serde_json::json!({
                "nats": { "url": "tls://192.0.2.10:4222" }
            }),
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": {}
                }
            }),
            // Partial inline PEM mode.
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": { "cert_pem": synthetic_cert_pem() }
                }
            }),
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": {
                        "cert_pem": synthetic_cert_pem(),
                        "key_pem": synthetic_key_pem()
                    }
                }
            }),
            // Partial file mode.
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": {
                        "ca_file": "/etc/serviceradar/ca.pem",
                        "cert_file": "/etc/serviceradar/client.pem"
                    }
                }
            }),
            // Mixed file and inline PEM mode.
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": {
                        "ca_file": "/etc/serviceradar/ca.pem",
                        "cert_pem": synthetic_cert_pem(),
                        "key_pem": synthetic_key_pem()
                    }
                }
            }),
            serde_json::json!({
                "nats": {
                    "url": "tls://192.0.2.10:4222",
                    "tls": {
                        "ca_pem": "   ",
                        "cert_pem": synthetic_cert_pem(),
                        "key_pem": synthetic_key_pem()
                    }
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
    fn materializes_inline_pem_exact_bytes_0600_and_cleans_up_on_drop() {
        // Deliberately include leading/trailing whitespace to verify exact bytes.
        let ca_pem = format!("\n{}\n", synthetic_ca_pem());
        let cert_pem = synthetic_cert_pem().to_owned();
        let key_pem = synthetic_key_pem().to_owned();

        let raw = serde_json::json!({
            "nats": {
                "url": "tls://192.0.2.10:4222",
                "tls": {
                    "ca_pem": ca_pem,
                    "cert_pem": cert_pem,
                    "key_pem": key_pem,
                }
            },
            "rules": {}
        })
        .to_string();

        let prepared = parse_and_prepare(raw.as_bytes()).expect("inline PEM config valid");
        let tls = prepared
            .collector_config
            .rules
            .as_ref()
            .unwrap()
            .nats
            .as_ref()
            .unwrap()
            .tls
            .as_ref()
            .unwrap();
        let ca_path = PathBuf::from(tls.ca_file.as_ref().unwrap());
        let cert_path = PathBuf::from(&tls.cert_file);
        let key_path = PathBuf::from(&tls.key_file);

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

        // Plaintext config allocates no TempDir.
        let minimal = parse_and_prepare(&minimal_nats_config()).unwrap();
        assert!(minimal.tls_dir.is_none());
    }
}
