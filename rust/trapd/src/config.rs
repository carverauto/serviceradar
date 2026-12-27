/*
 * Copyright 2025 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

use anyhow::Result;
use serde::{Deserialize, Serialize};
use snmp_trap::DEFAULT_OVERSIZED_LIMIT;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase", try_from = "String")]
pub enum SecurityMode {
    #[default]
    Mtls,
    None,
}

impl TryFrom<String> for SecurityMode {
    type Error = String;

    fn try_from(mode: String) -> Result<Self, Self::Error> {
        match mode.as_str() {
            "none" => Ok(Self::None),
            "mtls" | "" => Ok(Self::Mtls),
            "spiffe" | "spire" | "workload_api" => Err(format!(
                "security mode {mode:?} is no longer supported; see https://docs.serviceradar.cloud/docs/migrating-off-spire"
            )),
            _ => Err(format!(
                "unknown security mode {mode:?}; expected mtls or none"
            )),
        }
    }
}

/// Wire format published by trapd.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "kebab-case")]
pub enum OutputFormat {
    /// Legacy MIB-enriched JSON on `cfg.subject` (default: `logs.snmp`).
    #[default]
    LegacyJson,
    /// Zstd-compressed OTLP `ExportLogsServiceRequest` on `traps.snmp.v1.<partition>.b<block>`.
    OtlpV1,
}

impl OutputFormat {
    pub fn parse(raw: &str) -> Result<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "legacy-json" | "legacy_json" | "json" => Ok(Self::LegacyJson),
            "otlp-v1" | "otlp_v1" | "otlp" => Ok(Self::OtlpV1),
            other => anyhow::bail!(
                "unknown output format {other:?}; expected 'legacy-json' or 'otlp-v1'"
            ),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct SecurityConfig {
    #[serde(default)]
    pub cert_policy_file: Option<String>,
    #[serde(default)]
    pub cert_policy_local_leaf_file: Option<String>,
    #[serde(default)]
    pub mode: SecurityMode,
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
}

impl SecurityConfig {
    pub fn resolve_path(&self, path: &str) -> PathBuf {
        let trimmed = path.trim();
        let p = Path::new(trimmed);
        if p.is_absolute() {
            return p.to_path_buf();
        }

        self.cert_dir
            .as_deref()
            .map_or_else(|| p.to_path_buf(), |cert_dir| Path::new(cert_dir).join(p))
    }

    pub fn client_ca_path(&self) -> Option<PathBuf> {
        self.client_ca_file
            .as_ref()
            .or(self.ca_file.as_ref())
            .map(|p| self.resolve_path(p))
    }
}

fn default_stream_name() -> String {
    "events".to_string()
}

fn default_stream_replicas() -> usize {
    1
}

fn default_state_dir() -> String {
    "/var/lib/serviceradar/trapd".to_string()
}

fn default_partition() -> String {
    "default".to_string()
}

fn default_workers() -> usize {
    1
}

fn default_rcvbuf_bytes() -> usize {
    8 * 1024 * 1024
}

fn default_spool_max_bytes() -> u64 {
    256 * 1024 * 1024
}

fn default_zstd_level() -> i32 {
    1
}

fn default_oversized_limit() -> usize {
    DEFAULT_OVERSIZED_LIMIT
}

fn default_metrics_interval_secs() -> u64 {
    30
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Config {
    pub listen_addr: String,
    pub nats_url: String,
    #[serde(default)]
    pub nats_domain: Option<String>,
    #[serde(default = "default_stream_name")]
    pub stream_name: String,
    #[serde(default = "default_stream_replicas")]
    pub stream_replicas: usize,
    pub subject: String,
    #[serde(default)]
    pub nats_creds_file: Option<String>,
    #[serde(default, alias = "security")]
    pub nats_security: Option<SecurityConfig>,
    pub grpc_listen_addr: Option<String>,
    pub grpc_security: Option<SecurityConfig>,
    #[serde(default = "default_state_dir")]
    pub state_dir: String,
    #[serde(default = "default_partition")]
    pub partition: String,
    #[serde(default)]
    pub output_format: OutputFormat,
    #[serde(default)]
    pub shipped_catalog_path: Option<String>,
    #[serde(default)]
    pub operator_object_bucket: Option<String>,
    #[serde(default)]
    pub operator_kv_bucket: Option<String>,
    #[serde(default)]
    pub operator_kv_key: Option<String>,
    #[serde(default)]
    pub instance_id: Option<String>,
    #[serde(default = "default_workers")]
    pub workers: usize,
    #[serde(default = "default_rcvbuf_bytes")]
    pub rcvbuf_bytes: usize,
    #[serde(default = "default_spool_max_bytes")]
    pub spool_max_bytes: u64,
    #[serde(default = "default_zstd_level")]
    pub zstd_level: i32,
    #[serde(default = "default_oversized_limit")]
    pub oversized_limit: usize,
    #[serde(default = "default_metrics_interval_secs")]
    pub metrics_interval_secs: u64,
}

impl Config {
    /// Applies documented environment variable overrides.
    pub fn apply_env_overrides(&mut self) -> Result<()> {
        if let Ok(v) = std::env::var("TRAPD_STATE_DIR")
            && !v.trim().is_empty()
        {
            self.state_dir = v;
        }
        if let Ok(v) = std::env::var("TRAPD_PARTITION")
            && !v.trim().is_empty()
        {
            self.partition = v;
        }
        if let Ok(v) = std::env::var("TRAPD_OUTPUT_FORMAT")
            && !v.trim().is_empty()
        {
            self.output_format = OutputFormat::parse(&v)?;
        }
        if let Ok(v) = std::env::var("TRAPD_SHIPPED_CATALOG_PATH")
            && !v.trim().is_empty()
        {
            self.shipped_catalog_path = Some(v);
        }
        if let Ok(v) = std::env::var("TRAPD_OPERATOR_OBJECT_BUCKET")
            && !v.trim().is_empty()
        {
            self.operator_object_bucket = Some(v);
        }
        if let Ok(v) = std::env::var("TRAPD_OPERATOR_KV_BUCKET")
            && !v.trim().is_empty()
        {
            self.operator_kv_bucket = Some(v);
        }
        if let Ok(v) = std::env::var("TRAPD_OPERATOR_KV_KEY")
            && !v.trim().is_empty()
        {
            self.operator_kv_key = Some(v);
        }
        if let Ok(v) = std::env::var("TRAPD_INSTANCE_ID")
            && !v.trim().is_empty()
        {
            self.instance_id = Some(v);
        }
        if let Ok(v) = std::env::var("TRAPD_WORKERS")
            && !v.trim().is_empty()
        {
            self.workers = v.trim().parse()?;
        }
        if let Ok(v) = std::env::var("TRAPD_RCVBUF_BYTES")
            && !v.trim().is_empty()
        {
            self.rcvbuf_bytes = v.trim().parse()?;
        }
        if let Ok(v) = std::env::var("TRAPD_SPOOL_MAX_BYTES")
            && !v.trim().is_empty()
        {
            self.spool_max_bytes = v.trim().parse()?;
        }
        Ok(())
    }

    pub fn validate(&self) -> Result<()> {
        if self.listen_addr.is_empty() {
            anyhow::bail!("listen_addr is required");
        }
        if self.nats_url.is_empty() {
            anyhow::bail!("nats_url is required");
        }
        if self.stream_name.is_empty() {
            anyhow::bail!("stream_name is required");
        }
        if self.stream_replicas == 0 {
            anyhow::bail!("stream_replicas must be > 0");
        }
        if self.subject.is_empty() {
            anyhow::bail!("subject is required");
        }
        if self.state_dir.trim().is_empty() {
            anyhow::bail!("state_dir cannot be empty");
        }
        if self.partition.is_empty() {
            anyhow::bail!("partition cannot be empty");
        }
        if self.workers == 0 {
            anyhow::bail!("workers must be > 0");
        }
        if let Some(creds_file) = &self.nats_creds_file
            && creds_file.trim().is_empty()
        {
            anyhow::bail!("nats_creds_file cannot be empty");
        }
        if let Some(sec) = &self.nats_security {
            match sec.mode {
                SecurityMode::None => {}
                SecurityMode::Mtls => {
                    if sec.cert_file.is_none() || sec.key_file.is_none() || sec.ca_file.is_none() {
                        anyhow::bail!(
                            "nats_security requires cert_file, key_file, and ca_file when using mTLS"
                        );
                    }
                }
            }
        }
        if let Some(addr) = &self.grpc_listen_addr {
            if addr.is_empty() {
                anyhow::bail!("grpc_listen_addr cannot be empty if provided");
            }
            let sec = self.grpc_security.as_ref().ok_or_else(|| {
                anyhow::anyhow!("grpc_security is required when grpc_listen_addr is set")
            })?;
            match sec.mode {
                SecurityMode::None => {
                    anyhow::bail!(
                        "grpc_security.mode \"none\" is not allowed when grpc_listen_addr is set"
                    );
                }
                SecurityMode::Mtls => {
                    if sec.cert_file.is_none()
                        || sec.key_file.is_none()
                        || sec.client_ca_path().is_none()
                    {
                        anyhow::bail!(
                            "grpc_security requires cert_file, key_file, and client_ca_file or ca_file in mTLS mode"
                        );
                    }
                }
            }
        }
        Ok(())
    }

    pub fn nats_creds_path(&self) -> Option<PathBuf> {
        let path = self.nats_creds_file.as_ref()?.trim();
        if path.is_empty() {
            return None;
        }

        if let Some(sec) = &self.nats_security {
            Some(sec.resolve_path(path))
        } else {
            Some(PathBuf::from(path))
        }
    }

    /// Resolves the NATS metric subject `metrics.trapd.<instance>` (sanitized to a single token).
    pub fn metrics_subject(&self) -> String {
        let raw = self
            .instance_id
            .clone()
            .or_else(|| std::env::var("HOSTNAME").ok())
            .unwrap_or_else(|| "default".to_string());
        format!(
            "metrics.trapd.{}",
            snmp_trap::encode_partition_token(if raw.trim().is_empty() {
                "default"
            } else {
                raw.trim()
            })
        )
    }

    pub fn instance_name(&self) -> String {
        self.instance_id
            .clone()
            .or_else(|| std::env::var("HOSTNAME").ok())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "trapd".to_string())
    }
}

#[cfg(test)]
pub(crate) fn test_base_config() -> Config {
    Config {
        listen_addr: "0.0.0.0:162".into(),
        nats_url: "tls://serviceradar-nats:4222".into(),
        nats_domain: None,
        stream_name: "events".into(),
        stream_replicas: 1,
        subject: "logs.snmp".into(),
        nats_creds_file: None,
        nats_security: None,
        grpc_listen_addr: Some("0.0.0.0:50043".into()),
        grpc_security: Some(SecurityConfig {
            cert_policy_file: None,
            cert_policy_local_leaf_file: None,
            mode: SecurityMode::Mtls,
            cert_dir: Some("/etc/serviceradar/certs".into()),
            cert_file: Some("trapd.pem".into()),
            key_file: Some("trapd-key.pem".into()),
            ca_file: Some("root.pem".into()),
            client_ca_file: None,
        }),
        state_dir: default_state_dir(),
        partition: default_partition(),
        output_format: OutputFormat::default(),
        shipped_catalog_path: None,
        operator_object_bucket: None,
        operator_kv_bucket: None,
        operator_kv_key: None,
        instance_id: Some("trapd-test".into()),
        workers: default_workers(),
        rcvbuf_bytes: default_rcvbuf_bytes(),
        spool_max_bytes: default_spool_max_bytes(),
        zstd_level: default_zstd_level(),
        oversized_limit: default_oversized_limit(),
        metrics_interval_secs: default_metrics_interval_secs(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mtls_grpc_configuration_validates() {
        let cfg = test_base_config();
        cfg.validate().expect("expected configuration to validate");
    }

    #[test]
    fn output_format_parses_both_modes() {
        assert_eq!(
            OutputFormat::parse("legacy-json").unwrap(),
            OutputFormat::LegacyJson
        );
        assert_eq!(
            OutputFormat::parse("otlp-v1").unwrap(),
            OutputFormat::OtlpV1
        );
        assert!(OutputFormat::parse("xml").is_err());
    }

    #[test]
    fn spiffe_mode_is_rejected_on_deserialize() {
        for mode in ["spiffe", "spire", "workload_api"] {
            let raw = format!(r#"{{"mode":"{mode}"}}"#);
            let err = serde_json::from_str::<SecurityConfig>(&raw)
                .expect_err("expected spiffe security mode to fail deserialization");
            assert!(
                err.to_string()
                    .contains("https://docs.serviceradar.cloud/docs/migrating-off-spire"),
                "unexpected error: {err}"
            );
        }
    }

    #[test]
    fn grpc_security_none_is_rejected() {
        let mut cfg = test_base_config();
        if let Some(security) = cfg.grpc_security.as_mut() {
            security.mode = SecurityMode::None;
        }

        let err = cfg.validate().expect_err("expected validation error");
        assert!(
            err.to_string().contains("grpc_security.mode \"none\""),
            "error should mention rejected grpc none mode: {err}"
        );
    }

    #[test]
    fn client_ca_path_prefers_client_ca_file() {
        let config = SecurityConfig {
            cert_policy_file: None,
            cert_policy_local_leaf_file: None,
            cert_dir: Some("/etc/serviceradar/certs".into()),
            client_ca_file: Some("custom-client.pem".into()),
            ca_file: Some("root.pem".into()),
            ..Default::default()
        };

        let path = config.client_ca_path().expect("expected client CA path");
        assert_eq!(path, Path::new("/etc/serviceradar/certs/custom-client.pem"));
    }

    #[test]
    fn client_ca_path_falls_back_to_ca_file() {
        let config = SecurityConfig {
            cert_policy_file: None,
            cert_policy_local_leaf_file: None,
            cert_dir: Some("/etc/serviceradar/certs".into()),
            client_ca_file: None,
            ca_file: Some("root.pem".into()),
            ..Default::default()
        };

        let path = config.client_ca_path().expect("expected client CA path");
        assert_eq!(path, Path::new("/etc/serviceradar/certs/root.pem"));
    }

    #[test]
    fn supported_security_modes_deserialize() {
        for (raw, expected) in [
            (r#""mtls""#, SecurityMode::Mtls),
            (r#""none""#, SecurityMode::None),
        ] {
            assert_eq!(serde_json::from_str::<SecurityMode>(raw).unwrap(), expected);
        }
    }
}
