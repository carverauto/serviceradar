use crate::manifest::{SnapshotError, SnapshotManifest, SnapshotName};
use crate::snapshots::{
    AnomalyConfigSnapshot, AxisMqttSnapshot, DeviceAttributionSnapshot, EdgeGrantsSnapshot,
    FlowAppRulesSnapshot, NetworkTriesSnapshot, OuiTableSnapshot, RuleSetSnapshot,
    TelemetryWriterSettingsSnapshot, ZenBundleSnapshot,
};
use crate::store::{SnapshotHealth, SnapshotSlot};
use chrono::{DateTime, Utc};
use std::collections::BTreeSet;

/// Returns the D8 snapshots required before a replica may pull from `dataset`.
pub fn required_snapshots_for_dataset(dataset: &str) -> &'static [SnapshotName] {
    match dataset {
        "logs" => &[
            SnapshotName::Settings,
            SnapshotName::RuleSet,
            SnapshotName::ZenBundle,
            SnapshotName::DeviceAttribution,
        ],
        "events" => &[
            SnapshotName::Settings,
            SnapshotName::RuleSet,
            SnapshotName::DeviceAttribution,
            SnapshotName::NetworkTries,
        ],
        "metrics" | "snmp_traps" | "trivy" | "falco" => &[
            SnapshotName::Settings,
            SnapshotName::RuleSet,
            SnapshotName::DeviceAttribution,
        ],
        "otel_metrics" | "otel_traces" | "rum" | "mtr" | "availability" => {
            &[SnapshotName::Settings, SnapshotName::DeviceAttribution]
        }
        "flows" | "flow_attribution" => &[
            SnapshotName::Settings,
            SnapshotName::OuiTable,
            SnapshotName::FlowAppRules,
            SnapshotName::NetworkTries,
            SnapshotName::DeviceAttribution,
        ],
        "axis_mqtt" => &[
            SnapshotName::Settings,
            SnapshotName::RuleSet,
            SnapshotName::AxisMqtt,
            SnapshotName::DeviceAttribution,
        ],
        "edge_records" => &[
            SnapshotName::Settings,
            SnapshotName::EdgeGrants,
            SnapshotName::DeviceAttribution,
        ],
        _ => &[SnapshotName::Settings],
    }
}

/// Holds all snapshot slots shared read-only across workers.
pub struct SnapshotRegistry {
    pub settings: SnapshotSlot<TelemetryWriterSettingsSnapshot>,
    pub rule_set: SnapshotSlot<RuleSetSnapshot>,
    pub zen_bundle: SnapshotSlot<ZenBundleSnapshot>,
    pub device_attribution: SnapshotSlot<DeviceAttributionSnapshot>,
    pub oui_table: SnapshotSlot<OuiTableSnapshot>,
    pub flow_app_rules: SnapshotSlot<FlowAppRulesSnapshot>,
    pub network_tries: SnapshotSlot<NetworkTriesSnapshot>,
    pub axis_mqtt: SnapshotSlot<AxisMqttSnapshot>,
    pub edge_grants: SnapshotSlot<EdgeGrantsSnapshot>,
    pub anomaly_config: SnapshotSlot<AnomalyConfigSnapshot>,
}

impl Default for SnapshotRegistry {
    fn default() -> Self {
        Self::new()
    }
}

impl SnapshotRegistry {
    pub fn new() -> Self {
        Self {
            settings: SnapshotSlot::new(SnapshotName::Settings.as_str()),
            rule_set: SnapshotSlot::new(SnapshotName::RuleSet.as_str()),
            zen_bundle: SnapshotSlot::new(SnapshotName::ZenBundle.as_str()),
            device_attribution: SnapshotSlot::new(SnapshotName::DeviceAttribution.as_str()),
            oui_table: SnapshotSlot::new(SnapshotName::OuiTable.as_str()),
            flow_app_rules: SnapshotSlot::new(SnapshotName::FlowAppRules.as_str()),
            network_tries: SnapshotSlot::new(SnapshotName::NetworkTries.as_str()),
            axis_mqtt: SnapshotSlot::new(SnapshotName::AxisMqtt.as_str()),
            edge_grants: SnapshotSlot::new(SnapshotName::EdgeGrants.as_str()),
            anomaly_config: SnapshotSlot::new(SnapshotName::AnomalyConfig.as_str()),
        }
    }

    /// Dispatches a verified manifest + payload into the matching typed slot.
    pub fn apply_snapshot_bytes(
        &self,
        manifest: &SnapshotManifest,
        payload: &[u8],
    ) -> Result<(), SnapshotError> {
        match manifest.snapshot_name()? {
            SnapshotName::Settings => {
                self.settings.apply_json(
                    manifest,
                    payload,
                    Ok::<TelemetryWriterSettingsSnapshot, _>,
                )?;
            }
            SnapshotName::RuleSet => {
                self.rule_set
                    .apply_bytes(manifest, payload, RuleSetSnapshot::from_bytes)?;
            }
            SnapshotName::ZenBundle => {
                self.zen_bundle
                    .apply_bytes(manifest, payload, ZenBundleSnapshot::from_bytes)?;
            }
            SnapshotName::DeviceAttribution => {
                self.device_attribution.apply_json(
                    manifest,
                    payload,
                    DeviceAttributionSnapshot::from_raw,
                )?;
            }
            SnapshotName::OuiTable => {
                self.oui_table
                    .apply_json(manifest, payload, OuiTableSnapshot::from_raw)?;
            }
            SnapshotName::FlowAppRules => {
                self.flow_app_rules.apply_json(
                    manifest,
                    payload,
                    FlowAppRulesSnapshot::from_raw,
                )?;
            }
            SnapshotName::NetworkTries => {
                self.network_tries
                    .apply_json(manifest, payload, NetworkTriesSnapshot::from_raw)?;
            }
            SnapshotName::AxisMqtt => {
                self.axis_mqtt
                    .apply_json(manifest, payload, AxisMqttSnapshot::from_raw)?;
            }
            SnapshotName::EdgeGrants => {
                self.edge_grants
                    .apply_json(manifest, payload, EdgeGrantsSnapshot::from_raw)?;
            }
            SnapshotName::AnomalyConfig => {
                self.anomaly_config.apply_json(
                    manifest,
                    payload,
                    AnomalyConfigSnapshot::from_raw,
                )?;
            }
        }
        Ok(())
    }

    pub fn record_rejection(&self, name: SnapshotName, version: u64, reason: impl Into<String>) {
        match name {
            SnapshotName::Settings => self.settings.record_rejection(version, reason),
            SnapshotName::RuleSet => self.rule_set.record_rejection(version, reason),
            SnapshotName::ZenBundle => self.zen_bundle.record_rejection(version, reason),
            SnapshotName::DeviceAttribution => {
                self.device_attribution.record_rejection(version, reason)
            }
            SnapshotName::OuiTable => self.oui_table.record_rejection(version, reason),
            SnapshotName::FlowAppRules => self.flow_app_rules.record_rejection(version, reason),
            SnapshotName::NetworkTries => self.network_tries.record_rejection(version, reason),
            SnapshotName::AxisMqtt => self.axis_mqtt.record_rejection(version, reason),
            SnapshotName::EdgeGrants => self.edge_grants.record_rejection(version, reason),
            SnapshotName::AnomalyConfig => self.anomaly_config.record_rejection(version, reason),
        }
    }

    pub fn is_snapshot_ready(&self, name: SnapshotName) -> bool {
        match name {
            SnapshotName::Settings => self.settings.is_ready(),
            SnapshotName::RuleSet => self.rule_set.is_ready(),
            SnapshotName::ZenBundle => self.zen_bundle.is_ready(),
            SnapshotName::DeviceAttribution => self.device_attribution.is_ready(),
            SnapshotName::OuiTable => self.oui_table.is_ready(),
            SnapshotName::FlowAppRules => self.flow_app_rules.is_ready(),
            SnapshotName::NetworkTries => self.network_tries.is_ready(),
            SnapshotName::AxisMqtt => self.axis_mqtt.is_ready(),
            SnapshotName::EdgeGrants => self.edge_grants.is_ready(),
            SnapshotName::AnomalyConfig => self.anomaly_config.is_ready(),
        }
    }

    pub fn missing_snapshots_for_datasets(&self, enabled_datasets: &[&str]) -> Vec<SnapshotName> {
        let mut required = BTreeSet::new();
        for dataset in enabled_datasets {
            for &snapshot in required_snapshots_for_dataset(dataset) {
                required.insert(snapshot);
            }
        }
        required
            .into_iter()
            .filter(|&name| !self.is_snapshot_ready(name))
            .collect()
    }

    /// Returns `true` only once every snapshot required by `enabled_datasets` has a valid copy.
    pub fn is_ready_for_datasets(&self, enabled_datasets: &[&str]) -> bool {
        self.missing_snapshots_for_datasets(enabled_datasets)
            .is_empty()
    }

    pub fn health_report(&self) -> Vec<SnapshotHealth> {
        self.health_report_at(Utc::now())
    }

    pub fn health_report_at(&self, now: DateTime<Utc>) -> Vec<SnapshotHealth> {
        vec![
            self.settings.health_at(now),
            self.rule_set.health_at(now),
            self.zen_bundle.health_at(now),
            self.device_attribution.health_at(now),
            self.oui_table.health_at(now),
            self.flow_app_rules.health_at(now),
            self.network_tries.health_at(now),
            self.axis_mqtt.health_at(now),
            self.edge_grants.health_at(now),
            self.anomaly_config.health_at(now),
        ]
    }
}
