// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! NATS KV desired-state watcher (`serviceradar-gnmi-desired`, keys
//! `pool.<pool_id>.target.*`, schema `serviceradar.gnmi.desired_target.v1`).

use std::{fmt, time::Duration};

use anyhow::{Context, Result, ensure};
use async_nats::jetstream::kv::{Entry, Operation, Watch};
use futures::StreamExt;
use serde::{Deserialize, Serialize};
use tracing::warn;

use crate::{
    batch::BatchConfig,
    config::{
        CompiledProfile, EventMappingSpec, MetricMappingSpec, ProfilePreset, SubscriptionSpec,
    },
    leases::block_for_device,
    projection::valid_attr_value,
};

pub const DEFAULT_DESIRED_BUCKET: &str = "serviceradar-gnmi-desired";
pub const DESIRED_SCHEMA_V1: &str = "serviceradar.gnmi.desired_target.v1";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum TargetConnectMode {
    #[default]
    DialIn,
    #[serde(alias = "dial_out")]
    DialOutGrpctunnel,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct TlsSpec {
    #[serde(default)]
    pub mode: String,
    #[serde(default)]
    pub ca_pem_ref: Option<String>,
    #[serde(default)]
    pub ca_pem: Option<String>,
    #[serde(default)]
    pub require_alpn_h2: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CredentialGrantRef {
    pub grant_id: String,
    #[serde(default)]
    pub secret_ref: Option<String>,
    #[serde(default)]
    pub purpose: Option<String>,
    #[serde(default)]
    pub expires_at: Option<String>,
    #[serde(default)]
    pub redeem_subject: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct DesiredProfile {
    #[serde(default)]
    pub profile_id: Option<String>,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub preset: Option<ProfilePreset>,
    #[serde(default)]
    pub subscriptions: Vec<SubscriptionSpec>,
    #[serde(default)]
    pub metric_mappings: Vec<MetricMappingSpec>,
    #[serde(default)]
    pub event_mappings: Vec<EventMappingSpec>,
    #[serde(default)]
    pub sample_interval_ms: Option<u64>,
    #[serde(default)]
    pub max_points: Option<usize>,
    #[serde(default)]
    pub max_bytes: Option<usize>,
    #[serde(default)]
    pub max_age_ms: Option<u64>,
    #[serde(default)]
    pub max_in_flight: Option<usize>,
    #[serde(default)]
    pub stream_window_bytes: Option<u32>,
    #[serde(default)]
    pub connection_window_bytes: Option<u32>,
    #[serde(default)]
    pub connect_timeout_ms: Option<u64>,
    #[serde(default)]
    pub setup_timeout_ms: Option<u64>,
}

const fn default_true() -> bool {
    true
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DesiredTarget {
    #[serde(alias = "schema_version")]
    pub schema: String,
    #[serde(default)]
    pub revision: u64,
    pub pool_id: String,
    #[serde(alias = "partition")]
    pub partition_id: String,
    pub device_uid: String,
    #[serde(default, alias = "mode")]
    pub connection_mode: TargetConnectMode,
    #[serde(default)]
    pub endpoint: String,
    #[serde(default, alias = "tls_server_name")]
    pub server_name: Option<String>,
    #[serde(default)]
    pub tunnel_target_id: Option<String>,
    #[serde(default)]
    pub tls: Option<TlsSpec>,
    #[serde(default)]
    pub ca_pem: Option<String>,
    #[serde(default)]
    pub profile: DesiredProfile,
    #[serde(default)]
    pub block_id: Option<u16>,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub credential_grant: Option<CredentialGrantRef>,
}

impl fmt::Debug for DesiredTarget {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DesiredTarget")
            .field("schema", &self.schema)
            .field("revision", &self.revision)
            .field("pool_id", &self.pool_id)
            .field("partition_id", &self.partition_id)
            .field("device_uid", &self.device_uid)
            .field("connection_mode", &self.connection_mode)
            .field("endpoint", &self.endpoint)
            .field("server_name", &self.server_name)
            .field("tunnel_target_id", &self.tunnel_target_id)
            .field("has_tls", &self.tls.is_some())
            .field("has_ca_pem", &self.effective_ca_pem().is_some())
            .field("block_id", &self.block_id)
            .field("enabled", &self.enabled)
            .field("has_credential_grant", &self.credential_grant.is_some())
            .field("profile", &self.profile)
            .finish()
    }
}

impl DesiredTarget {
    pub fn validate(&self, expected_pool_id: &str) -> Result<()> {
        ensure!(
            self.schema == DESIRED_SCHEMA_V1,
            "unexpected desired_target schema '{}'",
            self.schema
        );
        ensure!(
            self.pool_id == expected_pool_id,
            "desired_target pool_id '{}' does not match '{}'",
            self.pool_id,
            expected_pool_id
        );
        ensure!(
            valid_attr_value(&self.partition_id),
            "invalid desired_target partition_id"
        );
        ensure!(
            valid_attr_value(&self.device_uid),
            "invalid desired_target device_uid"
        );
        if self.connection_mode == TargetConnectMode::DialIn {
            ensure!(
                !self.endpoint.trim().is_empty(),
                "empty desired_target endpoint"
            );
        }
        if let Some(block) = self.block_id {
            let expected = block_for_device(&self.device_uid);
            ensure!(
                block == expected,
                "desired_target block_id {block} does not match hash {expected}"
            );
        }
        Ok(())
    }

    pub fn block_id(&self) -> u16 {
        block_for_device(&self.device_uid)
    }

    /// True if all stream/target configuration fields match, ignoring `revision`
    /// and proactive `credential_grant` renewals.
    pub fn stream_config_eq(&self, other: &Self) -> bool {
        self.schema == other.schema
            && self.pool_id == other.pool_id
            && self.partition_id == other.partition_id
            && self.device_uid == other.device_uid
            && self.connection_mode == other.connection_mode
            && self.endpoint == other.endpoint
            && self.server_name == other.server_name
            && self.tunnel_target_id == other.tunnel_target_id
            && self.tls == other.tls
            && self.ca_pem == other.ca_pem
            && self.profile == other.profile
            && self.block_id == other.block_id
            && self.enabled == other.enabled
    }

    pub fn effective_ca_pem(&self) -> Option<&str> {
        self.ca_pem
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                self.tls
                    .as_ref()
                    .and_then(|t| t.ca_pem.as_deref())
                    .filter(|s| !s.trim().is_empty())
            })
    }

    pub fn dialout_lookup_key(&self) -> &str {
        self.tunnel_target_id
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&self.device_uid)
    }

    pub fn compile_profile(&self, default_batch: BatchConfig) -> Result<CompiledProfile> {
        let default_interval =
            Duration::from_millis(self.profile.sample_interval_ms.unwrap_or(10_000).max(1));
        let batch = BatchConfig {
            max_points: self.profile.max_points.unwrap_or(default_batch.max_points),
            max_bytes: self.profile.max_bytes.unwrap_or(default_batch.max_bytes),
            max_age: self
                .profile
                .max_age_ms
                .map(Duration::from_millis)
                .unwrap_or(default_batch.max_age),
        };
        let preset = if self.profile.preset.is_none() && self.profile.subscriptions.is_empty() {
            Some(ProfilePreset::StandardInterface)
        } else {
            self.profile.preset
        };
        CompiledProfile::compile(
            preset,
            &self.profile.subscriptions,
            &self.profile.metric_mappings,
            &self.profile.event_mappings,
            default_interval,
            batch,
            self.profile.max_in_flight.unwrap_or(1),
            self.profile.stream_window_bytes.unwrap_or(256 * 1024),
            self.profile.connection_window_bytes.unwrap_or(1024 * 1024),
        )
    }

    pub fn connect_timeout(&self) -> Duration {
        Duration::from_millis(self.profile.connect_timeout_ms.unwrap_or(5_000).max(100))
    }

    pub fn setup_timeout(&self) -> Duration {
        Duration::from_millis(self.profile.setup_timeout_ms.unwrap_or(10_000).max(100))
    }
}

#[derive(Debug, Clone)]
pub enum DesiredEvent {
    Upsert {
        key: String,
        target: Box<DesiredTarget>,
    },
    Delete {
        key: String,
    },
}

pub fn target_watch_pattern(pool_id: &str) -> String {
    format!("pool.{pool_id}.target.*")
}

pub fn parse_kv_entry(expected_pool_id: &str, entry: Entry) -> Result<DesiredEvent> {
    let key = entry.key;
    match entry.operation {
        Operation::Put => {
            let target: DesiredTarget =
                serde_json::from_slice(&entry.value).context("decode DesiredTarget JSON")?;
            target.validate(expected_pool_id)?;
            Ok(DesiredEvent::Upsert {
                key,
                target: Box::new(target),
            })
        }
        Operation::Delete | Operation::Purge => Ok(DesiredEvent::Delete { key }),
    }
}

pub struct DesiredWatcher {
    pool_id: String,
    watch: Watch,
}

impl DesiredWatcher {
    pub async fn bind(
        js: &async_nats::jetstream::Context,
        bucket: &str,
        pool_id: &str,
    ) -> Result<Self> {
        let store = js
            .get_key_value(bucket)
            .await
            .with_context(|| format!("bind desired KV bucket '{bucket}'"))?;
        let pattern = target_watch_pattern(pool_id);
        let watch = store
            .watch_with_history(&pattern)
            .await
            .with_context(|| format!("watch desired KV pattern '{pattern}'"))?;
        Ok(Self {
            pool_id: pool_id.to_owned(),
            watch,
        })
    }

    pub async fn next_event(&mut self) -> Option<DesiredEvent> {
        while let Some(item) = self.watch.next().await {
            match item {
                Ok(entry) => match parse_kv_entry(&self.pool_id, entry) {
                    Ok(ev) => return Some(ev),
                    Err(err) => {
                        warn!(pool_id = %self.pool_id, error = %err, "ignoring invalid desired_target KV entry");
                    }
                },
                Err(err) => {
                    warn!(pool_id = %self.pool_id, error = %err, "desired_target KV watch error");
                    return None;
                }
            }
        }
        None
    }
}
