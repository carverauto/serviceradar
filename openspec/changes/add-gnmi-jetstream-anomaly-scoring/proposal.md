# Change: Add Central JetStream Anomaly Scoring for gNMI Streaming Telemetry

## Why

The Rust `serviceradar-gnmi-collector` publishes high-frequency OpenConfig
interface counters, RoCEv2 QoS counters, and transceiver optics DOM metrics as
`serviceradar.metric.v1.MetricBatch` protobufs to JetStream subjects
`metrics.v1.bNNN.gnmi.<p>.<c>.<d>`, while ServiceRadar's streaming anomaly
detector (`serviceradar-anomaly-addon`) runs only at the edge on agent-local
SNMP/sysmon feeds and keys interfaces by `if_index`. As a result, gNMI
interface telemetry bypasses streaming anomaly detection entirely, and operators
cannot get baseline-learned spike or drift findings for gNMI-monitored switches
such as `switch-core-01` (`192.0.2.10`).

## What Changes

- Extract shared metric classification, series identity, cumulative-counter
  rate normalization, evaluation-slot aggregation, episode lifecycle state, and
  verdict scoring out of `rust/anomaly-addon` into a transport-neutral
  `rust/anomaly-engine` crate depending on `serviceradar-anomaly-core` and
  `serviceradar-metric-proto` (zero `addon-sdk`, `tonic`, or `tokio`
  dependencies). Refactor `rust/anomaly-addon` onto it with zero behavior
  change for SNMP and sysmon.
- Extend shared classification and identity rules for gNMI:
  - Classify `metric_type == "gnmi"` interface metrics (`gnmi.interface.*`)
    under the `"interface"` metric class, preserving exact SNMP classification.
  - Key per-interface series by `if_name` (`point.attributes["interface"]`,
    preserving slash-containing names such as `ethernet-1/1` and `Ethernet1/1`
    verbatim) when `if_index` is absent (`0`), while preserving `if_index`
    keying for SNMP.
  - Rate-normalize cumulative monotonic gNMI counters
    (`gnmi.interface.in_octets`, `out_octets`, `in_errors`, `out_errors`,
    `in_discards`, `out_discards`, `fcs_errors`) using the existing
    `CounterNormalizer` and `counter_series_profile` semantics (byte-rate
    floors for octets, error/discard profile without traffic floors for
    errors and discards).
  - Skip static and self-telemetry metrics (`gnmi.interface.mtu`,
    `gnmi.collector.*`) before allocating detector state.
- Add a standalone, horizontally scalable Rust service
  `serviceradar-anomaly-scorer` (`rust/anomaly-scorer`) that consumes
  `metrics.v1.b000..b127.gnmi.>` via `jetstream-pull` fenced 128-block leases
  (`KV_anomaly_scorer_leases`), applies a configurable default `10s`
  evaluation-slot aggregation (`evaluation_interval_ns`) for high-rate gNMI
  streams, enforces bounded per-worker `max_series` with stale eviction and
  cap-pressure health telemetry, and publishes OCSF v1.7.0 Detection Findings
  (`class_uid: 2004`, `signal_type: "prediction"`, `verdict_source`:
  `"jetstream-spike"` / `"jetstream-drift"`) encoded as OTLP
  `common.v1.KeyValueList` protobuf onto the existing
  `signals.analytics.predictions.v1.b<block:03>.edge.<safe_key>` subject
  (stream `analytics_predictions`).
- Sync `AnomalyDetectionConfig` (`n_sigma`, `window_size`, `min_samples`,
  `confirm_slots`, `metric_class_overrides` including `"interface"`,
  `metric_denylist`, `emission`, and kill switches) to
  `serviceradar-anomaly-scorer` via a new optional `SnapshotName::AnomalyConfig`
  manifest in `KV_SERVICERADAR_WRITER_SNAPSHOTS` (reusing `snapshot-client`
  and `SnapshotPublisher` without affecting `telemetry-writer` readiness).
- Update `ServiceRadar.EventWriter.Processors.AnalyticsSignals` and
  `AnomalyEpisodeRegistry` to recognize `"jetstream-spike"` /
  `"jetstream-drift"` and deduplicate episodes when both SNMP (edge-scored) and
  gNMI (JetStream-scored) monitor the same physical interface on a device,
  preferring fresh gNMI verdicts while folding SNMP verdicts into the same
  episode's `producer_states`.
- Add Helm chart, Docker Compose, and NATS ACL wiring for opt-in
  `serviceradar-anomaly-scorer` deployments (1..128 replicas), plus an
  optional CPU hot-path optimization in `serviceradar-anomaly-core`
  (`RobustStats::from_values_with_scratch` using `select_nth_unstable_by`).

## Impact

- Affected specs: `anomaly-detection` (additive), `gnmi-collector` (additive).
- Affected code:
  - New: `rust/anomaly-engine`, `rust/anomaly-scorer`, Helm template
    `helm/serviceradar/templates/anomaly-scorer.yaml`.
  - Modified: `rust/anomaly-addon`, `rust/anomaly-core` (optional Phase 4
    optimization), `rust/snapshot-client`, `Cargo.toml`,
    `elixir/serviceradar_core` (`snapshot_publisher.ex`,
    `anomaly_config_runtime.ex`, `analytics_signals/anomaly_device.ex`,
    `analytics_signals/anomaly_metadata.ex`, `anomaly_episode_registry.ex`),
    Helm values/NATS ACL templates, and Docker Compose definitions.
- Non-breaking and purely additive: no new database tables, no direct-to-DB
  metric writes, zero impact on edge `anomaly-addon` SNMP/sysmon scoring, and
  zero impact on `telemetry-writer` ingestion throughput or readiness.
