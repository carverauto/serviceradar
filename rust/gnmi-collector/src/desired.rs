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
    DialOut,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct DesiredProfile {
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
    pub schema_version: String,
    #[serde(default)]
    pub revision: u64,
    pub pool_id: String,
    pub partition: String,
    pub device_uid: String,
    pub endpoint: String,
    #[serde(default)]
    pub tls_server_name: Option<String>,
    #[serde(default)]
    pub ca_pem: Option<String>,
    #[serde(default)]
    pub mode: TargetConnectMode,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub credential_grant: Option<String>,
    #[serde(default)]
    pub profile: DesiredProfile,
}

impl fmt::Debug for DesiredTarget {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DesiredTarget")
            .field("schema_version", &self.schema_version)
            .field("revision", &self.revision)
            .field("pool_id", &self.pool_id)
            .field("partition", &self.partition)
            .field("device_uid", &self.device_uid)
            .field("endpoint", &self.endpoint)
            .field("tls_server_name", &self.tls_server_name)
            .field("has_ca_pem", &self.ca_pem.is_some())
            .field("mode", &self.mode)
            .field("enabled", &self.enabled)
            .field("has_credential_grant", &self.credential_grant.is_some())
            .field("profile", &self.profile)
            .finish()
    }
}

impl DesiredTarget {
    pub fn validate(&self, expected_pool_id: &str) -> Result<()> {
        ensure!(
            self.schema_version == DESIRED_SCHEMA_V1,
            "unexpected desired_target schema_version '{}'",
            self.schema_version
        );
        ensure!(
            self.pool_id == expected_pool_id,
            "desired_target pool_id '{}' does not match '{}'",
            self.pool_id,
            expected_pool_id
        );
        ensure!(
            valid_attr_value(&self.partition),
            "invalid desired_target partition"
        );
        ensure!(
            valid_attr_value(&self.device_uid),
            "invalid desired_target device_uid"
        );
        ensure!(
            !self.endpoint.trim().is_empty(),
            "empty desired_target endpoint"
        );
        Ok(())
    }

    pub fn block_id(&self) -> u16 {
        block_for_device(&self.device_uid)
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
