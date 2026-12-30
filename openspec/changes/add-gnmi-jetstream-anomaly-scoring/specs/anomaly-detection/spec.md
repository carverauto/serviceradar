## ADDED Requirements

### Requirement: Shared JetStream and edge anomaly engine contract
The platform SHALL score gNMI streaming telemetry using the same shared statistical detector, classification rules, counter rate normalization, dispersion floors, drift lifecycle, burst envelope, and verdict calibration used by the edge `anomaly-addon`, housed in a transport-neutral `serviceradar-anomaly-engine` crate depending on `serviceradar-anomaly-core` and `serviceradar-metric-proto` without `addon-sdk`, `tonic`, or `tokio`.

#### Scenario: Identical rate normalization and floors for SNMP and gNMI byte counters
- **GIVEN** an SNMP octet counter series and a `gnmi.interface.in_octets` series carrying identical cumulative values and timestamps
- **WHEN** both are evaluated through `serviceradar-anomaly-engine`
- **THEN** both apply identical reset-lineage, gap, and non-monotonic timestamp rules
- **AND** both receive the byte-rate dispersion and effect floors (`min_std_floor = 32768`, `abs_effect_floor = 131072`, `min_cv = 0.20`), `deseasonalized_only` drift mode, and the default burst envelope

#### Scenario: Low-rate gNMI error and discard counters avoid traffic floors
- **GIVEN** a `gnmi.interface.in_errors`, `gnmi.interface.out_errors`, `gnmi.interface.in_discards`, `gnmi.interface.out_discards`, or `gnmi.interface.fcs_errors` counter series
- **WHEN** the engine resolves its `SeriesProfile`
- **THEN** the series is classified as `"interface"` and rate-normalized without byte-rate or packet-rate dispersion floors so sustained low-rate errors remain detectable

### Requirement: gNMI interface classification and `if_name` series identity
The system SHALL classify `metric_type == "gnmi"` interface metrics (`gnmi.interface.*`, excluding `gnmi.interface.mtu`) under the `"interface"` metric class and SHALL key per-interface series by verbatim `if_name` (`point.attributes["interface"]`) when `point.if_index` is absent (`0`), while preserving `if_index` keying for SNMP.

#### Scenario: Slash-containing gNMI interface names are preserved verbatim
- **GIVEN** a `MetricBatch` for device `switch-core-01` (`192.0.2.10`) containing `gnmi.interface.in_octets` with `point.if_index == 0` and point attribute `interface = "ethernet-1/1"` alongside another point with `interface = "Ethernet1/1"`
- **WHEN** the scorer computes series keys and emits verdicts
- **THEN** each interface resolves to a distinct hex-encoded `series_key` carrying `tag_696e74657266616365` without trimming, rewriting, or collapsing slashes
- **AND** `seasonal_series_key` uses `|if_name=<if_name>` so numeric interface names cannot collide with SNMP `|<if_index>` keys
- **AND** the emitted verdict carries `source_identity.if_index = 0`, `source_identity.tags.interface`, and `anomaly.interface_name` matching the raw name

#### Scenario: Static configuration gauges and collector self-telemetry are excluded
- **GIVEN** gNMI `MetricBatch` payloads containing `gnmi.interface.mtu` or any `gnmi.collector.*` metric
- **WHEN** `serviceradar-anomaly-scorer` processes the batch
- **THEN** those metrics are skipped before allocating detector or counter state
- **AND** zero anomaly findings are emitted for them
- **AND** skipped points are counted in `excluded_points_total` health telemetry

### Requirement: Sharded, slot-aggregated, memory-bounded JetStream gNMI scoring
The `serviceradar-anomaly-scorer` service SHALL consume `metrics.v1.b000..b127.gnmi.>` via `jetstream-pull` fenced 128-block leases in `KV_anomaly_scorer_leases`, aggregate high-frequency gNMI samples into configurable evaluation slots (`evaluation_interval_ns`, default `10s`) before rolling-window evaluation, and bound per-worker memory via configurable `max_series` with stale eviction and health telemetry.

#### Scenario: Linear horizontal sharding with single-writer device affinity
- **GIVEN** multiple `serviceradar-anomaly-scorer` replicas sharing `KV_anomaly_scorer_leases`
- **WHEN** gNMI batches arrive for devices hashed across blocks `000..127` via `block_for_key(device_id)`
- **THEN** each block is owned by exactly one leased worker with strictly monotonic fencing tokens
- **AND** planned shutdown cancels active pulls, sends immediate `-NAK` for held messages, and releases leases via CAS handoff

#### Scenario: High-frequency 1s gNMI telemetry preserves baseline horizon
- **GIVEN** a `gnmi.interface.out_octets` series streaming at 1-second intervals with default `evaluation_interval_ns = 10s` and `window_size = 300`
- **WHEN** 10 samples arrive within one 10-second slot
- **THEN** counter rate normalization runs across consecutive valid raw readings
- **AND** the slot collapses into a single spike-preserving evaluation sample so the 300-sample baseline spans 50 minutes rather than 5 minutes

#### Scenario: Worker series cap triggers eviction and reports pressure
- **GIVEN** a worker whose tracked series count reaches `max_series`
- **WHEN** a new gNMI interface series arrives
- **THEN** the worker first evicts series and counters idle longer than `STATE_EVICTION_MAX_AGE_NS` (`2h`)
- **AND** if still at capacity, the new series is dropped without crashing and counted in `dropped_at_capacity` health telemetry

### Requirement: Standard analytics signal output and live config snapshot sync
The `serviceradar-anomaly-scorer` service SHALL publish confirmed anomaly findings as OCSF v1.7.0 Detection Findings (`class_uid: 2004`, `signal_type: "prediction"`) encoded as OTLP `common.v1.KeyValueList` protobuf onto `signals.analytics.predictions.v1.b<block:03>.edge.<safe_key>` with `verdict_source` set to `"jetstream-spike"` or `"jetstream-drift"`, and SHALL hot-reload `AnomalyDetectionConfig` from an optional `SnapshotName::AnomalyConfig` manifest in `KV_SERVICERADAR_WRITER_SNAPSHOTS`.

#### Scenario: Verdict flows through the existing analytics predictions pipeline
- **GIVEN** a confirmed gNMI interface spike or drift transition on `switch-core-01`
- **WHEN** `serviceradar-anomaly-scorer` emits the finding
- **THEN** it publishes an OTLP `common.v1.KeyValueList` OCSF v1.7.0 record to `signals.analytics.predictions.v1.b<block:03>.edge.<safe_key>` carrying `collector = "anomaly_scorer"` and `verdict_source = "jetstream-spike"` (or `"jetstream-drift"`)
- **AND** `telemetry-writer`, `AnalyticsSignals.Anomaly`, `AnomalyEpisodeRegistry`, stateful alerting, causal correlation, and UI consume it without a parallel pipeline

#### Scenario: Interface class override hot-reloads without restart or writer impact
- **GIVEN** an operator updates `AnomalyDetectionConfig` (`metric_class_overrides["interface"]`, thresholds, denylist, or emission settings)
- **WHEN** Core publishes the updated `anomaly_config` snapshot manifest to `KV_SERVICERADAR_WRITER_SNAPSHOTS`
- **THEN** `serviceradar-anomaly-scorer` applies the updated settings to subsequent evaluations without restarting or discarding warm baselines
- **AND** `telemetry-writer` readiness does not depend on `SnapshotName::AnomalyConfig`

#### Scenario: Class and global kill switches suppress scoring
- **GIVEN** `ANOMALY_SCORER_ENABLED=false` or `metric_class_overrides["interface"]["enabled"] == false`
- **WHEN** gNMI interface batches arrive
- **THEN** zero new anomaly findings are emitted for disabled classes

### Requirement: Dual-source SNMP and gNMI episode deduplication
The platform SHALL prevent duplicate `platform.anomaly_episodes` rows when both edge SNMP (`if_index`-keyed) and JetStream gNMI (`if_name`-keyed) monitor the same physical interface on a device, preferring fresh gNMI verdicts while preserving SNMP fallback when gNMI is absent or stale.

#### Scenario: Simultaneous SNMP and gNMI spike opens one episode
- **GIVEN** `switch-core-01` has both SNMP (`if_index = 4`) and gNMI (`interface = "Ethernet1/1"`) enabled on the same physical port, and inventory resolves `(device_uid, "Ethernet1/1")` to the same `interface_uid`
- **WHEN** both `edge-spike` and `jetstream-spike` report a confirmed spike for that port within the active window
- **THEN** `AnomalyEpisodeRegistry` maps both to detector `"spike"` and folds them into one open `anomaly_episodes` row
- **AND** both contributors are recorded distinctly in `episode_registry.producer_states`
- **AND** the fresh `jetstream-spike` payload takes precedence for episode severity and metric metadata

#### Scenario: Stale or absent gNMI falls back to SNMP edge episodes
- **GIVEN** gNMI telemetry stops arriving for `switch-core-01` past `producer_stale_seconds` (or gNMI scoring is disabled)
- **WHEN** the edge SNMP anomaly add-on reports a confirmed spike on `if_index = 4`
- **THEN** `AnomalyEpisodeRegistry` opens and manages the episode from the SNMP verdict without waiting for gNMI

#### Scenario: Unresolved gNMI interface name fails open without dropping findings
- **GIVEN** a gNMI finding whose `(device_uid, if_name)` has no matching discovered interface row
- **WHEN** `AnalyticsSignals.AnomalyDevice` and `AnomalyEpisodeRegistry` process the finding
- **THEN** the finding is persisted using its `if_name`-keyed series identity rather than being withheld or dropped
