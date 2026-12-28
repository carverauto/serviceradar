// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! [`WriterConfig`], [`CnpgConfig`] and the enabled-dataset defaults.

use std::fmt;
use std::net::SocketAddr;
use std::time::Duration;

use serviceradar_starrocks_load::StreamLoadConfig;
use serviceradar_telemetry_proto::TelemetryWriterSettings;
use snapshot_client::{DEFAULT_MANIFEST_BUCKET, DEFAULT_MAX_PAYLOAD_BYTES};

use super::{CUTOVER_MARKER_BUCKET, CUTOVER_MARKER_KEY, DEFAULT_HEALTH_PORT};
use crate::arena::{DEFAULT_MAX_DECOMPRESSED_BYTES, SinkFormat};
use crate::tables::DatasetId;

const REDACTED: &str = "<redacted>";

/// CNPG connection settings built from the split `CNPG_*` environment fields.
#[derive(Clone, PartialEq, Eq)]
pub struct CnpgConfig {
    pub host: String,
    pub port: u16,
    pub database: String,
    pub username: String,
    pub password: String,
    /// libpq-style `sslmode`; `disable` connects in plaintext, anything else uses TLS.
    pub sslmode: String,
    /// TLS name to verify when `host` is a pooler whose name differs from the certificate.
    pub tls_server_name: Option<String>,
    pub ca_file: Option<String>,
    pub cert_file: Option<String>,
    pub key_file: Option<String>,
}

impl CnpgConfig {
    /// Returns `true` unless `sslmode` is `disable`.
    pub fn tls_enabled(&self) -> bool {
        !self.sslmode.trim().eq_ignore_ascii_case("disable")
    }
}

impl fmt::Debug for CnpgConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CnpgConfig")
            .field("host", &self.host)
            .field("port", &self.port)
            .field("database", &self.database)
            .field("username", &self.username)
            .field("password", &REDACTED)
            .field("sslmode", &self.sslmode)
            .field("tls_server_name", &self.tls_server_name)
            .field("ca_file", &self.ca_file)
            .field("cert_file", &self.cert_file)
            .field("key_file", &self.key_file)
            .finish()
    }
}

/// Top-level runtime configuration for [`super::WorkerPool`].
#[derive(Clone)]
pub struct WriterConfig {
    pub replica_id: String,
    pub nats_url: String,
    pub consumer_base: String,
    pub nats_ca_file: Option<String>,
    pub nats_cert_file: Option<String>,
    pub nats_key_file: Option<String>,
    pub nats_creds_file: Option<String>,
    pub nats_tls_first: bool,
    /// StarRocks FE HTTP base URL. `None` or empty means CNPG mode.
    pub starrocks_fe_url: Option<String>,
    pub starrocks_database: String,
    pub starrocks_user: String,
    pub starrocks_password: String,
    /// CNPG connection used as the telemetry store when StarRocks is disabled.
    pub cnpg: Option<CnpgConfig>,
    /// Worker thread count; defaults to the number of CPUs this process may run on.
    pub worker_count: usize,
    /// Pin each worker to one CPU of the process's allowed set (Linux).
    pub pin_cores: bool,
    /// Wait for the `scale-alert-evaluation-pipeline` cutover marker before
    /// pulling alert-feeding streams.
    pub require_cutover_marker: bool,
    /// Cutover marker KV bucket and key (design D14).
    pub cutover_marker_bucket: String,
    pub cutover_marker_key: String,
    /// KV bucket and lease timings for fenced ordered block leases (design D4).
    pub lease_bucket: String,
    pub lease_ttl: Duration,
    pub lease_renew_interval: Duration,
    /// Candidate ordered shard IDs this replica may acquire via KV leases
    /// (defaults to `0..ORDERED_SHARD_COUNT`).
    pub ordered_block_ids: Vec<u16>,
    /// Datasets this replica consumes; see [`WriterConfig::active_datasets`].
    pub enabled_datasets: Vec<DatasetId>,
    pub max_decompressed_bytes: usize,
    pub health_bind: SocketAddr,
    pub health_publish_interval: Duration,
    /// Time allowed on shutdown to store pending rows before the rest is handed back.
    pub shutdown_drain_timeout: Duration,
    pub snapshot_manifest_bucket: String,
    pub snapshot_max_payload_bytes: u64,
    /// Runtime settings used until the first settings snapshot arrives.
    pub initial_settings: TelemetryWriterSettings,
}

impl fmt::Debug for WriterConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WriterConfig")
            .field("replica_id", &self.replica_id)
            .field("nats_url", &self.nats_url)
            .field("nats_ca_file", &self.nats_ca_file)
            .field("nats_cert_file", &self.nats_cert_file)
            .field("nats_key_file", &self.nats_key_file)
            .field("nats_creds_file", &self.nats_creds_file)
            .field("nats_tls_first", &self.nats_tls_first)
            .field("starrocks_fe_url", &self.starrocks_fe_url)
            .field("starrocks_database", &self.starrocks_database)
            .field("starrocks_user", &self.starrocks_user)
            .field("starrocks_password", &REDACTED)
            .field("cnpg", &self.cnpg)
            .field("worker_count", &self.worker_count)
            .field("pin_cores", &self.pin_cores)
            .field("require_cutover_marker", &self.require_cutover_marker)
            .field("lease_bucket", &self.lease_bucket)
            .field("ordered_block_ids", &self.ordered_block_ids)
            .field("enabled_datasets", &self.enabled_datasets)
            .field("effective_sink_format", &self.effective_sink_format())
            .field("health_bind", &self.health_bind)
            .field("shutdown_drain_timeout", &self.shutdown_drain_timeout)
            .finish_non_exhaustive()
    }
}

impl WriterConfig {
    /// Returns a configuration with small-install defaults (design D11).
    pub fn default_with_nats(nats_url: impl Into<String>) -> Self {
        let replica_id = std::env::var("HOSTNAME").unwrap_or_else(|_| "tw-local-0".to_owned());
        Self {
            replica_id,
            nats_url: nats_url.into(),
            consumer_base: std::env::var("EVENT_WRITER_CONSUMER_NAME")
                .unwrap_or_else(|_| super::routing::DEFAULT_CONSUMER_BASE.to_owned()),
            nats_ca_file: None,
            nats_cert_file: None,
            nats_key_file: None,
            nats_creds_file: None,
            nats_tls_first: false,
            starrocks_fe_url: None,
            starrocks_database: "serviceradar".to_owned(),
            starrocks_user: "root".to_owned(),
            starrocks_password: String::new(),
            cnpg: None,
            worker_count: super::pool::default_worker_count(),
            pin_cores: true,
            require_cutover_marker: true,
            cutover_marker_bucket: CUTOVER_MARKER_BUCKET.to_owned(),
            cutover_marker_key: CUTOVER_MARKER_KEY.to_owned(),
            lease_bucket: jetstream_pull::DEFAULT_LEASE_BUCKET.to_owned(),
            lease_ttl: Duration::from_secs(15),
            lease_renew_interval: Duration::from_secs(5),
            ordered_block_ids: default_ordered_block_ids(),
            enabled_datasets: all_datasets(),
            max_decompressed_bytes: DEFAULT_MAX_DECOMPRESSED_BYTES,
            health_bind: ([0, 0, 0, 0], DEFAULT_HEALTH_PORT).into(),
            health_publish_interval: Duration::from_secs(10),
            shutdown_drain_timeout: Duration::from_secs(20),
            snapshot_manifest_bucket: DEFAULT_MANIFEST_BUCKET.to_owned(),
            snapshot_max_payload_bytes: DEFAULT_MAX_PAYLOAD_BYTES,
            initial_settings: TelemetryWriterSettings::default(),
        }
    }

    /// Returns `true` when StarRocks is the telemetry store. An empty URL disables it.
    #[inline]
    pub fn starrocks_enabled(&self) -> bool {
        self.starrocks_fe_url
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty())
    }

    /// Resolves the sink format for the selected telemetry store.
    ///
    /// StarRocks production loads exclusively use delimited CSV.
    #[inline]
    pub fn effective_sink_format(&self) -> SinkFormat {
        if self.starrocks_enabled() {
            SinkFormat::StarRocksCsv
        } else {
            SinkFormat::CnpgBinaryCopy
        }
    }

    /// Builds a [`StreamLoadConfig`] when StarRocks is enabled.
    pub fn stream_load_config(&self) -> Option<StreamLoadConfig> {
        if !self.starrocks_enabled() {
            return None;
        }
        let fe_url = self.starrocks_fe_url.as_deref()?.trim();
        Some(StreamLoadConfig::new(
            fe_url,
            &self.starrocks_database,
            &self.starrocks_user,
            &self.starrocks_password,
        ))
    }

    /// The enabled datasets this replica actually consumes in the active store mode.
    pub fn active_datasets(&self) -> Vec<DatasetId> {
        filter_for_store(&self.enabled_datasets, self.starrocks_enabled())
    }
}

/// Default candidate ordered shard IDs (`0..ORDERED_SHARD_COUNT`).
pub fn default_ordered_block_ids() -> Vec<u16> {
    (0..super::routing::ORDERED_SHARD_COUNT).collect()
}

/// Default dataset set for a full replica in the given store mode.
///
/// Without StarRocks the exposure streams are not consumed at all (design D5).
pub fn default_enabled_datasets(starrocks_enabled: bool) -> Vec<DatasetId> {
    filter_for_store(&all_datasets(), starrocks_enabled)
}

fn filter_for_store(datasets: &[DatasetId], starrocks_enabled: bool) -> Vec<DatasetId> {
    datasets
        .iter()
        .copied()
        .filter(|&d| starrocks_enabled || !is_exposure(d))
        .collect()
}

#[inline]
pub(crate) const fn is_exposure(dataset: DatasetId) -> bool {
    matches!(
        dataset,
        DatasetId::ExposureTransitions
            | DatasetId::ExposureDimensions
            | DatasetId::ExposureSnapshots
    )
}

fn all_datasets() -> Vec<DatasetId> {
    let mut datasets = vec![
        DatasetId::Logs,
        DatasetId::SnmpTraps,
        DatasetId::Metrics,
        DatasetId::OtelMetrics,
        DatasetId::OtelTraces,
        DatasetId::Flows,
        DatasetId::FlowAttributionObservations,
        DatasetId::FlowAttributionUpdates,
        DatasetId::Events,
        DatasetId::PowerDns,
        DatasetId::Falco,
        DatasetId::RumBeacons,
        DatasetId::AvailabilityTransitions,
        DatasetId::Mtr,
        DatasetId::AdhocScan,
        DatasetId::ExposureTransitions,
        DatasetId::ExposureDimensions,
        DatasetId::ExposureSnapshots,
        DatasetId::Trivy,
        DatasetId::K8sNodes,
        DatasetId::K8sPublicEndpoints,
        DatasetId::BmpRouterState,
        DatasetId::AnalyticsSignals,
        DatasetId::EdgeRecord,
        DatasetId::EdgeRecordAudit,
        DatasetId::EdgeRecordRecovery,
        DatasetId::EdgeRecordQuarantine,
        DatasetId::Default,
    ];
    if std::env::var("SERVICERADAR_NATS_MQTT_ENABLED").is_ok_and(|v| v == "true") {
        datasets.push(DatasetId::AxisMqtt);
    }
    datasets
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exposure_datasets_are_not_consumed_without_starrocks() {
        let datasets = default_enabled_datasets(false);
        assert!(!datasets.iter().any(|&d| is_exposure(d)));
        assert!(datasets.contains(&DatasetId::Logs));
        assert!(datasets.contains(&DatasetId::Flows));
    }

    #[test]
    fn exposure_datasets_are_consumed_with_starrocks() {
        let datasets = default_enabled_datasets(true);
        assert!(datasets.contains(&DatasetId::ExposureTransitions));
        assert!(datasets.contains(&DatasetId::ExposureDimensions));
        assert!(datasets.contains(&DatasetId::ExposureSnapshots));
    }

    #[test]
    fn empty_starrocks_url_means_disabled_and_drops_exposure() {
        let mut cfg = WriterConfig::default_with_nats("nats://127.0.0.1:4222");
        cfg.starrocks_fe_url = Some("   ".to_owned());
        assert!(!cfg.starrocks_enabled());
        assert!(cfg.stream_load_config().is_none());
        assert_eq!(cfg.effective_sink_format(), SinkFormat::CnpgBinaryCopy);
        assert!(!cfg.active_datasets().iter().any(|&d| is_exposure(d)));

        cfg.starrocks_fe_url = Some("http://starrocks-fe.example.com:8030".to_owned());
        assert!(cfg.starrocks_enabled());
        assert!(
            cfg.active_datasets()
                .contains(&DatasetId::ExposureSnapshots)
        );
    }

    #[test]
    fn debug_output_redacts_every_password() {
        let mut cfg = WriterConfig::default_with_nats("nats://127.0.0.1:4222");
        cfg.starrocks_password = "sr-secret-value-01".to_owned();
        cfg.cnpg = Some(CnpgConfig {
            host: "db01.example.com".to_owned(),
            port: 5432,
            database: "telemetry".to_owned(),
            username: "writer".to_owned(),
            password: "pg-secret-value-02".to_owned(),
            sslmode: "verify-full".to_owned(),
            tls_server_name: None,
            ca_file: None,
            cert_file: None,
            key_file: None,
        });
        let rendered = format!("{cfg:?}");
        assert!(!rendered.contains("sr-secret-value-01"), "{rendered}");
        assert!(!rendered.contains("pg-secret-value-02"), "{rendered}");
        assert!(rendered.contains(REDACTED));
        assert!(rendered.contains("db01.example.com"));
    }

    #[test]
    fn default_ordered_blocks_cover_ordered_shard_count() {
        let cfg = WriterConfig::default_with_nats("nats://127.0.0.1:4222");
        assert_eq!(
            cfg.ordered_block_ids.len(),
            usize::from(super::super::routing::ORDERED_SHARD_COUNT)
        );
        assert_eq!(cfg.ordered_block_ids.first().copied(), Some(0));
        assert_eq!(
            cfg.ordered_block_ids.last().copied(),
            Some(super::super::routing::ORDERED_SHARD_COUNT - 1)
        );
    }
}
