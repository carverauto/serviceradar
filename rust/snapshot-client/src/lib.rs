pub mod manifest;
mod manifest_entry;
pub mod registry;
pub mod snapshots;
pub mod store;

#[cfg(test)]
mod tests;

pub use manifest::{
    DEFAULT_MANIFEST_BUCKET, DEFAULT_PAYLOAD_BUCKET, SnapshotError, SnapshotManifest, SnapshotName,
    SnapshotStorage, sha256_hex,
};
pub use manifest_entry::DEFAULT_MAX_PAYLOAD_BYTES;
pub use registry::{SnapshotRegistry, required_snapshots_for_dataset};
pub use snapshots::{
    AgentAttributionEntry, AnomalyConfigSnapshot, AnomalyEmissionConfig, AnomalyMetricClassConfig,
    AxisEventRule, AxisMqttSnapshot, CidrPrefix, ConfirmedAddressEntry, DeviceAttributionSnapshot,
    EdgeGrantsSnapshot, FlowAppRule, FlowAppRulesSnapshot, GeoEntry, GeoPrefixEntry,
    InterfaceMetadataEntry, MqttDeviceAttribution, NetworkTriesSnapshot, OuiTableSnapshot,
    PluginAssignmentEntry, PrefixTable, PrefixTagEntry, ProviderPrefixEntry, RawAxisMqttSnapshot,
    RawDeviceAttributionSnapshot, RawEdgeGrantsSnapshot, RawFlowAppRule, RawFlowAppRulesSnapshot,
    RawNetworkTriesSnapshot, RawOuiTableSnapshot, RevokedInterval, RuleSetSnapshot,
    TelemetryWriterSettingsSnapshot, ZenBundleSnapshot,
};
pub use store::{
    DEFAULT_FETCH_TIMEOUT, NatsSnapshotWatcher, SnapshotEntry, SnapshotHealth, SnapshotSlot,
};
