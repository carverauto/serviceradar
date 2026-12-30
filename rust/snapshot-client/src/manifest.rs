use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use thiserror::Error;

/// Default NATS JetStream KV bucket holding snapshot manifests.
pub const DEFAULT_MANIFEST_BUCKET: &str = "SERVICERADAR_WRITER_SNAPSHOTS";

/// Default NATS JetStream Object Store bucket holding large snapshot payloads.
pub const DEFAULT_PAYLOAD_BUCKET: &str = "SERVICERADAR_WRITER_PAYLOADS";

/// Canonical names of the snapshots published by core (nine D8 writer snapshots
/// plus the optional `anomaly_config` snapshot for `serviceradar-anomaly-scorer`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SnapshotName {
    Settings,
    RuleSet,
    ZenBundle,
    DeviceAttribution,
    OuiTable,
    FlowAppRules,
    NetworkTries,
    AxisMqtt,
    EdgeGrants,
    AnomalyConfig,
}

impl SnapshotName {
    pub const ALL: [SnapshotName; 10] = [
        SnapshotName::Settings,
        SnapshotName::RuleSet,
        SnapshotName::ZenBundle,
        SnapshotName::DeviceAttribution,
        SnapshotName::OuiTable,
        SnapshotName::FlowAppRules,
        SnapshotName::NetworkTries,
        SnapshotName::AxisMqtt,
        SnapshotName::EdgeGrants,
        SnapshotName::AnomalyConfig,
    ];

    pub const fn as_str(self) -> &'static str {
        match self {
            SnapshotName::Settings => "settings",
            SnapshotName::RuleSet => "rule_set",
            SnapshotName::ZenBundle => "zen_bundle",
            SnapshotName::DeviceAttribution => "device_attribution",
            SnapshotName::OuiTable => "oui_table",
            SnapshotName::FlowAppRules => "flow_app_rules",
            SnapshotName::NetworkTries => "network_tries",
            SnapshotName::AxisMqtt => "axis_mqtt",
            SnapshotName::EdgeGrants => "edge_grants",
            SnapshotName::AnomalyConfig => "anomaly_config",
        }
    }

    pub const fn manifest_key(self) -> &'static str {
        self.as_str()
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "settings" => Some(SnapshotName::Settings),
            "rule_set" => Some(SnapshotName::RuleSet),
            "zen_bundle" => Some(SnapshotName::ZenBundle),
            "device_attribution" => Some(SnapshotName::DeviceAttribution),
            "oui_table" => Some(SnapshotName::OuiTable),
            "flow_app_rules" => Some(SnapshotName::FlowAppRules),
            "network_tries" => Some(SnapshotName::NetworkTries),
            "axis_mqtt" => Some(SnapshotName::AxisMqtt),
            "edge_grants" => Some(SnapshotName::EdgeGrants),
            "anomaly_config" => Some(SnapshotName::AnomalyConfig),
            _ => None,
        }
    }
}

/// Where the snapshot payload bytes referenced by a manifest are stored.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SnapshotStorage {
    Kv { bucket: String, key: String },
    ObjectStore { bucket: String, object: String },
}

/// Versioned manifest describing an immutable snapshot payload and its SHA-256 digest.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SnapshotManifest {
    pub name: String,
    pub version: u64,
    pub sha256: String,
    pub published_at_ns: i64,
    pub storage: SnapshotStorage,
}

impl SnapshotManifest {
    /// Returns the lower-case 64-character hex digest after stripping an optional `sha256:` prefix.
    pub fn normalized_sha256(&self) -> Result<String, SnapshotError> {
        let stripped = self.sha256.strip_prefix("sha256:").unwrap_or(&self.sha256);
        let decoded = hex::decode(stripped).map_err(|_| SnapshotError::InvalidDigestFormat {
            name: self.name.clone(),
            version: self.version,
            value: self.sha256.clone(),
        })?;
        if decoded.len() != 32 {
            return Err(SnapshotError::InvalidDigestFormat {
                name: self.name.clone(),
                version: self.version,
                value: self.sha256.clone(),
            });
        }
        Ok(stripped.to_ascii_lowercase())
    }

    /// Computes the SHA-256 digest of `payload` and verifies it matches this manifest.
    pub fn verify_digest(&self, payload: &[u8]) -> Result<String, SnapshotError> {
        let expected = self.normalized_sha256()?;
        let actual = sha256_hex(payload);
        if actual != expected {
            return Err(SnapshotError::DigestMismatch {
                name: self.name.clone(),
                version: self.version,
                expected,
                actual,
            });
        }
        Ok(actual)
    }

    /// Parses `published_at_ns` as a UTC timestamp.
    pub fn published_at(&self) -> Result<DateTime<Utc>, SnapshotError> {
        if self.published_at_ns < 0 {
            return Err(SnapshotError::InvalidManifest(format!(
                "snapshot '{}' version {} has negative published_at_ns: {}",
                self.name, self.version, self.published_at_ns
            )));
        }
        Ok(DateTime::from_timestamp_nanos(self.published_at_ns))
    }

    /// Resolves `name` to a known D8 [`SnapshotName`].
    pub fn snapshot_name(&self) -> Result<SnapshotName, SnapshotError> {
        SnapshotName::parse(&self.name).ok_or_else(|| {
            SnapshotError::InvalidManifest(format!("unknown snapshot '{}'", self.name))
        })
    }
}

/// Computes the lower-case hex SHA-256 digest of `payload`.
pub fn sha256_hex(payload: &[u8]) -> String {
    hex::encode(Sha256::digest(payload))
}

#[derive(Debug, Clone, Error, PartialEq, Eq)]
pub enum SnapshotError {
    #[error("invalid snapshot manifest: {0}")]
    InvalidManifest(String),

    #[error("snapshot '{name}' version {version} has invalid sha256 format '{value}'")]
    InvalidDigestFormat {
        name: String,
        version: u64,
        value: String,
    },

    #[error(
        "snapshot '{name}' version {version} digest mismatch: expected {expected}, got {actual}"
    )]
    DigestMismatch {
        name: String,
        version: u64,
        expected: String,
        actual: String,
    },

    #[error("snapshot '{name}' version {version} name mismatch: slot expects '{expected}'")]
    NameMismatch {
        expected: String,
        name: String,
        version: u64,
    },

    #[error("snapshot '{name}' version {version} decode failed: {reason}")]
    Decode {
        name: String,
        version: u64,
        reason: String,
    },

    #[error("snapshot '{name}' version {version} build failed: {reason}")]
    Build {
        name: String,
        version: u64,
        reason: String,
    },

    #[error("snapshot '{name}' version {received} rejected: current version is {current}")]
    StaleVersion {
        name: String,
        current: u64,
        received: u64,
    },

    #[error("snapshot '{name}' version {version} conflicts with already loaded digest")]
    ConflictingVersion { name: String, version: u64 },

    #[error("snapshot store error: {0}")]
    Store(String),

    #[error("snapshot payload not found for '{name}'")]
    NotFound { name: String },
}
