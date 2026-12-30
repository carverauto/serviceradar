# Design: Central JetStream Anomaly Scoring for gNMI Streaming Telemetry

## Context

`serviceradar-gnmi-collector` streams OpenConfig interface, RoCEv2 QoS, and
transceiver optics telemetry onto JetStream as `serviceradar.metric.v1.MetricBatch`
protobufs using device-hashed 128-block subjects:

```text
metrics.v1.b<000..127>.gnmi.<b64url(partition)>.<b64url(collector)>.<b64url(device_id)>
```

Three repository constraints govern this design:

1. **JetStream-first**: All metrics flow through JetStream first. Neither the
   collector nor the scorer may write metrics or telemetry directly to CNPG or
   StarRocks.
2. **Wire contract for gNMI**: `rust/telemetry-writer/src/transforms/metrics/gnmi.rs`
   enforces that `MetricPoint.if_index` is unset (`0`) on gNMI batches and that
   `interface` is carried as a mandatory point attribute (preserving verbatim
   slash-containing names such as `ethernet-1/1` and `Ethernet1/1`).
3. **Existing signal pipeline**: `telemetry-writer` already consumes
   `signals.analytics.predictions.v1.bNNN.edge.*` (stream
   `analytics_predictions`) as OTLP `common.v1.KeyValueList` protobufs in
   `rust/telemetry-writer/src/transforms/control_signals/edge_prediction.rs`,
   forwarding them into `StateFamily::AnalyticsPrediction`. Core's
   `ServiceRadar.EventWriter.Processors.AnalyticsSignals.Anomaly`,
   `AnomalyDevice`, `AnomalyMetadata`, and `AnomalyEpisodeRegistry` consume
   those findings into `platform.anomaly_episodes`, `platform.ocsf_events`,
   stateful alerting, causal correlation, and the UI.

Currently, `rust/anomaly-addon` is edge-only (depends on `addon-sdk` and
`tonic`), classifies only `snmp`/`snmp.*` as `"interface"`, keys
`seasonal_series_key` only by `if_index`, and runs per-agent over local metric
feeds. `rust/anomaly-core` holds the pure, stateless statistical primitives
(`RobustStats`, `Cusum`, `WelfordAcc`, `reason_impl`, `seasonal`).

## Goals / Non-Goals

- **Goals**:
  - Score gNMI interface counter telemetry from JetStream with the exact same
    statistical detector, counter rate normalization, dispersion floors, drift
    semantics, burst envelope, and episode lifecycle used at the edge.
  - Reuse a single shared Rust implementation across `rust/anomaly-addon` and
    the JetStream scorer so classification, identity, and counter math cannot
    drift.
  - Scale linearly from 1 to 128 replicas using `jetstream-pull` fenced block
    leases with zero cross-pod state sync and strict per-worker memory bounds.
  - Aggregate high-frequency (1s-5s) gNMI streams into evaluation slots so
    baseline horizons and CPU budgets remain bounded.
  - Emit standard OCSF v1.7.0 Detection Findings into the existing
    `analytics_predictions` pipeline with zero parallel alert or episode path.
  - Prevent duplicate `anomaly_episodes` when both SNMP (edge) and gNMI
    (JetStream) cover the same physical interface on a device.
- **Non-Goals**:
  - Adding streaming anomaly scoring inside `gnmi-collector` or
    `telemetry-writer`.
  - Modifying SNMP/sysmon behavior inside `rust/anomaly-addon`.
  - Synthesizing fake `if_index` values on gNMI wire payloads.
  - Alerting on collector self-telemetry (`gnmi.collector.*`) or static
    configuration gauges (`gnmi.interface.mtu`).
  - Adding new CNPG or StarRocks tables for anomaly scoring state.
  - Replacing `AnomalyDetectionConfig` or creating a separate settings UI.
  - Scoring `gnmi.qos.*` and `gnmi.transceiver.*` under new custom metric
    classes in this change (they remain classified under `"other"` until a
    dedicated follow-up defines class-specific physical floors and UI knobs).

## Decisions

### D1: Dedicated `serviceradar-anomaly-scorer` service (not inside `telemetry-writer`, `gnmi-collector`, or `anomaly-addon`)

**Decision**: Build a dedicated, opt-in Rust service `rust/anomaly-scorer`
(`serviceradar-anomaly-scorer`) that binds a pull consumer over the existing
`metrics` JetStream stream filtered to `metrics.v1.b<block:03>.gnmi.>` using
`rust/jetstream-pull` fenced block leases in a dedicated KV bucket
`KV_anomaly_scorer_leases`.

**Rationale**:
- Keeps `telemetry-writer` stateless per series and protects warehouse ingest
  latency and memory budgets from stateful baseline windows (~5.5 KB/series).
- Keeps `gnmi-collector` stateless per target and avoids duplicating scoring
  state across collector pools, dial-in/dial-out sessions, or leaf sites.
- Leaves edge `rust/anomaly-addon` untouched for SNMP/sysmon agents.
- Matches the exact HA block-lease architecture already proven in
  `telemetry-writer` and `gnmi-collector` (`block_for_key(device_id)` maps
  each device deterministically to one block `000..127`).

**Alternatives considered**:
- *Embed in `telemetry-writer`*: Rejected. `telemetry-writer` is designed for
  zero-copy, low-allocation batch ingestion; holding tens or hundreds of
  thousands of 300-sample `SeriesState` windows per worker violates its memory
  profile and couples writer deploys/restarts to detector warmup.
- *Embed in `gnmi-collector`*: Rejected. Collectors run in distributed HA pools
  and behind edge leaves; splitting detector state across collection planes
  prevents uniform `AnomalyDetectionConfig` governance and complicates
  checkpointing and scale-out.
- *Add a JetStream mode to `anomaly-addon`*: Rejected. `anomaly-addon` is
  built around `addon-sdk`, gRPC framing, local agent feed lifecycle, and
  `tonic`. Mixing a JetStream block-lease daemon into it bloats the edge binary
  and risks regressions on existing edge deployments.

### D2: Extract transport-neutral `rust/anomaly-engine` crate

**Decision**: Create `rust/anomaly-engine` (`serviceradar-anomaly-engine`)
containing the shared stateful detector code currently living inside
`rust/anomaly-addon/src/`:

- `metrics_classify.rs` (classification, `is_cumulative_counter`,
  `gauge_class`, `series_profile_for`, `counter_series_profile`,
  `metric_profile_class`, `is_excluded_from_anomaly_scoring`, counter metadata
  helpers).
- `identity.rs` (`series_key_for`, `seasonal_series_key`, `anomaly_device_uid`,
  `target_device_ip_for`, `attested_tags`, dimension sorting and hex encoding).
- `engine/` (`DetectorEngine`, `EngineConfig`, `SeriesProfile`,
  `SeriesState`, `CounterState`, `normalize_counter_with_max_rate`,
  `next_evaluation_sample` slot aggregation, `BurstEnvelope`, CUSUM drift,
  checkpoint serialization, stale eviction, drop/capacity counters).
- `verdict/` (OCSF v1.7.0 Detection Finding JSON payload builder, severity
  calibration, `verdict_source` parameter, episode/event ID derivation).

`serviceradar-anomaly-engine` depends on `serviceradar-anomaly-core` and
`serviceradar-metric-proto` (note: `addon_sdk::metric_pb` is already a direct
re-export of `serviceradar_metric_proto::pb::*`, so zero protobuf wrapper or
conversion copy is required). It MUST NOT depend on `addon-sdk`, `tonic`, or
`tokio`.

Both `rust/anomaly-addon` and `rust/anomaly-scorer` depend on
`serviceradar-anomaly-core` and `serviceradar-anomaly-engine`.
`serviceradar-anomaly-core` remains strictly stateless (preserving its
lightweight footprint for `anomaly_disposition_nif` and `anomaly-backtest`).

**Alternatives considered**:
- *Move modules into `rust/anomaly-core` behind a Cargo feature*: Rejected.
  `anomaly-core` is documented as the stateless statistical core consumed by
  Elixir NIFs and backtesting tools; adding `metric-proto` and mutable episode
  engine state conflates statistical primitives with wire/lifecycle policy.
- *Duplicate classification/counter logic in `rust/anomaly-scorer`*: Rejected.
  Guaranteed to drift from edge SNMP semantics.

### D3: gNMI metric classification, `if_name` identity, and static exclusions

**Decision**: Apply the following exact rules in `serviceradar-anomaly-engine`
for `metric_type == "gnmi"`:

1. **Class mapping (`metric_profile_class`)**:
   - `metric_type == "gnmi"` and `name.starts_with("gnmi.interface.")`
     (excluding `gnmi.interface.mtu`) -> `"interface"`.
   - Preserve existing rules: `snmp`/`snmp.*` -> `"interface"`,
     `icmp`/`icmp.*` -> `"icmp"`, percent utilization gauges ->
     `"cpu"`/`"memory"`/`"disk"`, everything else -> `"other"`.
2. **Static and self-telemetry exclusion (`should_skip_metric`)**:
   - Skip `gnmi.interface.mtu` (static interface config gauge; must never
     allocate baseline state).
   - Skip `gnmi.collector.*` (`active_sessions`, `publish_queue_depth`,
     `reconnects`, `dropped_points`, `gap_events`, `puback_latency_ns` --
     collector internal self-telemetry must never alert as device interface
     anomalies or allocate baseline state).
   - Check exclusions *before* inserting into `DetectorEngine.series` or
     `DetectorEngine.counters` so zero memory is spent on excluded series.
3. **Counter rate normalization**:
   - `gnmi.interface.in_octets` and `gnmi.interface.out_octets` are
     `MetricKind::Sum`, `MetricTemporality::Cumulative`, `is_monotonic: true`,
     `counter_width: 64`, unit `"By"`. They match `is_cumulative_counter` and
     `counter_series_profile` byte-rate branch (`min_std_floor: 32 KiB/s`,
     `abs_effect_floor: 128 KiB/s`, `min_cv: 0.20`,
     `DriftMode::DeseasonalizedOnly`, `drift_min_cv: 0.05`,
     `spike_adopt_after_samples: Some(300)`, `BurstEnvelope::default()`).
   - `gnmi.interface.in_errors`, `gnmi.interface.out_errors`,
     `gnmi.interface.in_discards`, `gnmi.interface.out_discards`, and
     `gnmi.interface.fcs_errors` are `MetricKind::Sum`,
     `MetricTemporality::Cumulative`, `is_monotonic: true`,
     `counter_width: 64`, unit `"1"`. They match the error/discard counter
     branch (no traffic std/abs floor so low-rate errors remain detectable,
     `DriftMode::DeseasonalizedOnly`, `drift_min_cv: 0.05`,
     `spike_adopt_after_samples: Some(300)`).
   - Use `counter_raw_value(point)` (exact `raw_value` uint64 string before
     float `value`) and `normalize_counter_with_max_rate` for reset-lineage,
     gap (`COUNTER_MAX_GAP_NS = 2h`), and non-monotonic timestamp guards.
4. **Per-interface identity (`if_name` fallback when `if_index == 0`)**:
   - For detector series key (`series_key_for`): when `point.if_index > 0`
     (SNMP), keep `|if_index=<hex>`. When `point.if_index == 0`,
     `push_series_dimension_components` already encodes
     `point.attributes["interface"]` verbatim as
     `|tag_696e74657266616365=<hex(if_name)>`, preserving slash-containing
     names (`ethernet-1/1`, `Ethernet1/1`) without trimming, splitting, or
     collapsing.
   - For seasonal lookup key (`seasonal_series_key`): keep
     `<device_uid>|<metric_name>|<if_index>` when `if_index > 0`; when
     `if_index == 0` and `point.attributes["interface"]` is non-empty, emit
     `<device_uid>|<metric_name>|if_name=<if_name>` so numeric interface names
     cannot collide with `if_index` keys.
   - In emitted `source_identity`: set `metric_class: "gnmi"`,
     `metric_name`, `device_id` (`resource.device_id`), `partition`,
     `if_index: 0`, `interface_name` (from `point.attributes["interface"]`), and
     `tags` containing `"interface": <if_name>` plus any additional point
     attributes.
   - Note: `ServiceRadar.Observability.AnomalyDetection.SeriesKey` already
     encodes `tags["interface"]` when `if_index == 0`, so Elixir canonical
     re-keying matches the Rust key byte-for-byte.

### D4: High-cardinality and high-frequency scaling guardrails

gNMI deployments commonly stream 1s-5s intervals across hundreds of interfaces
per switch. Four concrete guardrails prevent CPU blowup, horizon collapse, and
unbounded memory growth:

1. **Horizontal sharding over 128 blocks (`metrics.v1.b000..b127.gnmi.>`)**:
   - `gnmi-collector` already hashes `device_id` via
     `serviceradar_telemetry_proto::partition::block_for_key(device_id)` to
     blocks `000..127`.
   - `serviceradar-anomaly-scorer` binds one pull consumer per owned block
     filtered to `metrics.v1.b<block:03>.gnmi.>` using `jetstream-pull` fenced
     leases in `KV_anomaly_scorer_leases` (same CAS renewal and planned handoff
     pattern as `telemetry-writer/src/worker/core_worker/leases.rs`).
   - Deploying 1..128 replicas pins every device's series, counter, and episode
     state to a single worker thread with linear CPU/RAM scaling and zero
     cross-pod state sync.
   - On startup, bind consumers with live delivery policy (`DeliverNew`) and
     restore per-block checkpoints when present and within staleness bounds
     (`6h`).
2. **Evaluation cadence / slot aggregation (`evaluation_interval_ns`)**:
   - Default `evaluation_interval_ns = 10_000_000_000` (10s) for gNMI rate
     series (configurable via `ANOMALY_SCORER_EVAL_INTERVAL_SECS` up to 30s
     and overridable per class in `AnomalyDetectionConfig`).
   - Rate normalization runs on consecutive raw samples; the resulting rate
     enters `DetectorEngine::next_evaluation_sample`, collapsing sub-10s
     samples into spike-preserving max values per 10s slot before feeding
     `anomaly-core`'s 300-sample window.
   - Preserves a 50-minute rolling baseline horizon at 10s slots (or 2.5 hours
     at 30s slots) instead of collapsing to 5 minutes at 1s streaming, and cuts
     statistical scoring calls by up to 10x on 1s targets.
3. **Bounded memory per worker**:
   - Enforce configurable per-worker `max_series` (default `50_000` series per
     worker, approx. 275 MB RAM at ~5.5 KB per `SeriesState`).
   - Run stale eviction using `STATE_EVICTION_MAX_AGE_NS` (`2h`, matching
     `COUNTER_MAX_GAP_NS`) before dropping new series at the cap.
   - Skip `gnmi.interface.mtu` and `gnmi.collector.*` before state allocation.
   - Expose cap-pressure and drop counters in health telemetry:
     `active_series`, `active_counters`, `max_series`, `dropped_at_capacity`,
     `evicted_series_total`, `excluded_points_total`, and
     `counter_rate_drop_*`.
4. **CPU hot-path optimization (optional isolated Phase 4)**:
   - `serviceradar-anomaly-core::stats::RobustStats::from_values` currently
     allocates a `Vec<f64>` and executes two O(N log N) `sort_by` calls per
     evaluated sample (~5 us/sample for N=300).
   - Add `RobustStats::from_values_with_scratch(values: &[f64], scratch: &mut Vec<f64>)`
     using O(N) `select_nth_unstable_by` (handling even-length upper-middle
     element via slice scan of the right partition) while keeping
     `from_values` as a thin wrapper. Benchmark and assert bit-for-bit parity
     with the sort-based oracle for ~4x CPU headroom at high fleet scale.

### D5: Signal output onto existing `analytics_predictions` stream

**Decision**: Encode every confirmed spike open/update/clear and drift
open/update/clear verdict as an OCSF v1.7.0 Detection Finding (`class_uid: 2004`,
`category_uid: 2`, `type_uid: 200_401`, `event_type: "anomaly"`,
`signal_type: "prediction"`) wrapped in OTLP `common.v1.KeyValueList` protobuf
and publish via `jetstream-push` to:

```text
signals.analytics.predictions.v1.b<block:03>.edge.<safe_key>
```

where `<block>` is `block_for_key(device_id)`.

Payload discriminators:
- `collector`: `"anomaly_scorer"`
- `producer_id`: `"anomaly-scorer"`
- `verdict_source`: `"jetstream-spike"` (rolling robust z-score) or
  `"jetstream-drift"` (CUSUM drift)
- `detector_method`: `"rolling_robust_zscore"` or `"cusum_drift"`
- `source_identity.if_index`: `0`
- `source_identity.tags.interface`: verbatim `if_name`
- `anomaly.interface_name`: verbatim `if_name`

**Rationale**:
- Reuses `telemetry-writer`'s existing `edge_prediction.rs` branch without
  changing NATS stream topology or wildcard ACLs targeting
  `signals.analytics.predictions.v1.b*.edge.>`.
- Flows unchanged through `AnalyticsSignals.Anomaly`, `AnomalyDevice`,
  `AnomalyMetadata`, `AnomalyEpisodeRegistry`, stateful alerting, causal
  correlation, and UI.
- Distinct `verdict_source` values let operators, SRQL queries, and alerts
  distinguish edge SNMP findings from JetStream gNMI findings.
- Enforce per-series cooldown and per-tick emission budget with auditable shed
  rollup records, reusing the engine's existing emission governor.

### D6: `AnomalyDetectionConfig` sync via NATS KV snapshot

**Decision**: Add an optional `SnapshotName::AnomalyConfig` entry
(`"anomaly_config"`) to `rust/snapshot-client` and
`ServiceRadar.TelemetryWriter.SnapshotPublisher`, publishing the singleton
`AnomalyDetectionConfig` payload (`n_sigma`, `window_size`, `min_samples`,
`confirm_slots`, `metric_class_overrides`, `metric_denylist`, `emission`, plus
optional `scorer_enabled` and `gnmi_evaluation_interval_secs`) to
`KV_SERVICERADAR_WRITER_SNAPSHOTS`.

- Do NOT add `SnapshotName::AnomalyConfig` to `required_snapshots_for_dataset`
  for any existing `telemetry-writer` dataset so `telemetry-writer` readiness
  and startup are completely unaffected.
- `serviceradar-anomaly-scorer` watches the manifest bucket with the existing
  `NatsSnapshotWatcher` and applies updates atomically between batches without
  restarting or dropping warmup windows.
- Trigger a snapshot publish whenever `AnomalyDetectionConfig` changes (and
  on `SnapshotSyncWorker` reconciliation).
- If the snapshot is not yet present on boot, start with safe built-in defaults
  and log a warning (or fail-closed when `ANOMALY_SCORER_REQUIRE_CONFIG=true`).
- Honor kill switches at three layers: global env `ANOMALY_SCORER_ENABLED=false`,
  `metric_class_overrides["interface"]["enabled"] == false`, and
  `metric_denylist` entries matching metric names.

### D7: SNMP + gNMI dual-source episode deduplication

**Decision**: Prevent duplicate `anomaly_episodes` when a device has both SNMP
(edge `anomaly-addon`, keyed by `if_index`) and gNMI (JetStream
`anomaly-scorer`, keyed by `if_name`) enabled on the same physical interface
through two coordinated layers:

1. **Ingest correlation (Elixir, never on the gNMI wire)**:
   - In `ServiceRadar.EventWriter.Processors.AnalyticsSignals.AnomalyDevice`,
     for `metric_class == "gnmi"` findings where `device_id` is already
     populated, resolve canonical `device_uid` directly (fail-open to
     `resource.device_id`, never routing through SNMP's target-IP path).
   - When `if_index` is absent (`0`) and `interface_name` (`tags["interface"]`)
     is present, perform a cache-backed lookup on `(device_uid, if_name)`
     against discovered interface inventory to attach `interface_uid` (and
     resolved inventory `if_index` for episode grouping only, keeping
     `source_identity.if_index == 0` untouched as wire attestation).
2. **Episode registry precedence (`AnomalyEpisodeRegistry`)**:
   - Update `episode_detector/4` to map `"jetstream-spike"` -> `"spike"` and
     `"jetstream-drift"` -> `"drift"`.
   - When matching an existing open episode in `platform.anomaly_episodes`,
     allow a finding carrying a resolved `(device_uid, interface_uid,
     metric_family, detector)` to match an open episode for the same physical
     interface regardless of whether the opener was SNMP (`if_index`) or gNMI
     (`if_name`).
   - Record each source distinctly in `episode_registry.producer_states`
     (e.g., `"gnmi:<device_uid>"` vs `"<agent_id>"`).
   - Precedence rule: when a fresh `jetstream-*` (gNMI) report exists within
     the producer stale window (`producer_stale_seconds`), prefer the gNMI
     report's severity/value/transition metadata for the shared episode and
     fold the SNMP report as a secondary contributor. When gNMI is absent or
     stale, SNMP opens, updates, and clears the episode normally.
   - If `(device_uid, if_name)` has no inventory match (interface not yet
     discovered), fall back to the distinct `if_name`-keyed episode so findings
     are never silently dropped.

## Risks / Trade-offs

- **Cold-start delay on initial deploy or un-checkpointed failover** ->
  Mitigated by per-block checkpointing (default 6h staleness bound) and `10s`
  slot aggregation (30-sample `min_samples` warms in 5 minutes).
- **High-cardinality interface fleets exceeding pod RAM** -> Mitigated by
  128-block horizontal sharding (1..128 replicas), per-worker `max_series` cap
  with 2h stale eviction, static/self-telemetry exclusions, and cap-pressure
  health telemetry.
- **Double-scoring transition during Phase 3 dual-source rollout** -> Mitigated
  by `ANOMALY_SCORER_ENABLED` kill switch, explicit `verdict_source` tagging,
  and `(device_uid, interface_uid)` episode deduplication in
  `AnomalyEpisodeRegistry`.
- **Slash-containing interface names breaking downstream lookups or UI** ->
  Mitigated by keeping hex-encoded `series_key` components, verbatim `if_name`
  in `tags["interface"]` and `anomaly.interface_name`, and explicit test
  coverage for `ethernet-1/1`, `Ethernet1/1`, and `port-channel1/1`.
- **Unresolved gNMI `if_name` when SNMP also monitors the port** -> Temporary
  separate episode until interface discovery populates the `(device_uid,
  if_name)` mapping; documented fallback avoids dropping valid findings.
- **Checkpointing churn on local disk** -> Write checkpoints asynchronously
  off the hot scoring loop on a bounded cadence (e.g., per N frames or timer)
  using atomic write-and-rename; support disabling checkpointing when no
  writable volume is mounted.

## Migration Plan

1. Land Phase 1 (`rust/anomaly-engine` extraction + `rust/anomaly-addon`
   refactor) behind existing edge tests with zero wire or behavior changes.
2. Land Phase 2 (`rust/anomaly-scorer` + `SnapshotName::AnomalyConfig` in
   `snapshot-client`) with scorer disabled by default in Helm/Compose.
3. Land Phase 3 (Core snapshot publishing, `AnomalyEpisodeRegistry`
   `jetstream-*` + dual-source deduplication, Helm/Compose/NATS ACL wiring).
4. Enable `anomalyScorer.enabled: true` in staging/demo with `replicaCount: 2`
   and soak-test cardinality, CPU, memory, signal volume, and SNMP+gNMI
   deduplication before expanding.
5. Rollback: set `anomalyScorer.enabled: false` (or `ANOMALY_SCORER_ENABLED=false`
   or `metric_class_overrides.interface.enabled = false`). Edge SNMP anomaly
   scoring and `telemetry-writer` ingestion remain completely unaffected.
6. Optionally land Phase 4 (`RobustStats::from_values_with_scratch`) as an
   isolated benchmarked optimization PR.

## Open Questions

- Should `gnmi.qos.*` (RoCEv2 ECN/PFC/CNP/queue_drops/buffer_watermark) and
  `gnmi.transceiver.*` (DOM optics power/temp/voltage/BER/FEC) get dedicated
  metric classes (`"qos"`, `"optics"`) with physical defaults in a follow-up
  spec? (Deferred from this change to keep `AnomalyDetectionConfig` class keys
  unchanged.)
- Should `serviceradar-anomaly-scorer` support storing per-block checkpoints in
  NATS Object Store in addition to local PVC for stateless pod rescheduling?
  (Local PVC / optional emptyDir is the initial default; Object Store can be
  added without changing the detector or signal contract.)
