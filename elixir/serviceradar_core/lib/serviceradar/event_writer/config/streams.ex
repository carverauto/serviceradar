defmodule ServiceRadar.EventWriter.Config.Streams do
  @moduledoc false

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
  alias ServiceRadar.EventWriter.Processors.EdgeRecord

  def k8s_nodes_stream do
    %{
      name: "K8S_NODES",
      stream_name: "k8s_inventory",
      subject: "inventory.k8s.nodes",
      processor: ServiceRadar.EventWriter.Processors.K8sNodes,
      batch_size: 1,
      batch_timeout: 2_000,
      stream_retention: "limits",
      stream_storage: "file",
      stream_discard: "old",
      stream_max_bytes: 1_073_741_824,
      stream_max_age: 86_400_000_000_000
    }
  end

  @doc """
  The dedicated ANALYTICS_PREDICTIONS stream/consumer definition.

  Dedicated verdict stream (restore-anomaly-alerting design D9): the shared
  `events` stream is byte-capped and the otel collector pins its MaxAge to
  30m, so anomaly/capacity verdicts died in any core outage >30m.
  1 GiB / 24h, discard old. Existing deployments keep consuming from `events`
  until the operator releases `signals.analytics.>` there (see the change
  runbook); fresh installs converge automatically.

  Shared by `analytics_inventory_stream/0`, `default_streams/0`, and both
  runtime.exs stream lists so the retention stanza cannot drift.
  """
  def analytics_predictions_stream do
    %{
      name: "ANALYTICS_PREDICTIONS",
      stream_name: "analytics_predictions",
      subject: "signals.analytics.predictions.>",
      processor: AnalyticsSignals,
      batch_size: 100,
      batch_timeout: 1_000,
      stream_retention: "limits",
      stream_storage: "file",
      stream_discard: "old",
      stream_max_bytes: 1_073_741_824,
      stream_max_age: 86_400_000_000_000
    }
  end

  @doc """
  The ANALYTICS_INVENTORY consumer: the signals core publishes about a device's
  inventory, such as a vulnerability finding opening or closing.

  A second subject on the `analytics_predictions` stream, which already holds
  core's other analytics signals for 24 hours, so it reserves no further
  JetStream storage. The shape comes from `analytics_predictions_stream/0`
  because each consumer reconciles the stream it shares.

  Every worker consumes it: `AnalyticsSignals` takes a lock per finding and
  orders its transitions by version, so replicas cannot lose or reorder one.
  """
  def analytics_inventory_stream do
    %{
      analytics_predictions_stream()
      | name: "ANALYTICS_INVENTORY",
        subject: "signals.analytics.inventory.>"
    }
  end

  @doc """
  The `EDGE_RECORD` stream/consumer definition (task 0.12's one real durable
  route -- minimum slice only).

  Subject/stream naming matches `ServiceRadar.Edge.StreamRoute`'s already-frozen
  placement exactly (`telemetry.edge-record.v1.bulk.pNN` ->
  `TELEMETRY_EDGE_RECORD_V1_BULK`), not an independently invented convention.
  Only the BULK traffic class is wired: 0.12's own acceptance scope is "ONE
  committed BULK `SweepObservationBatchV1` fixture"; INTERACTIVE is a separate,
  not-yet-provisioned stream this task does not touch. `batch_size: 1` because
  `ServiceRadar.EventWriter.Processors.EdgeRecord` runs one real,
  all-or-nothing CNPG transaction per record -- a redelivered message must
  never be folded into another record's batch outcome. The gateway has already
  acknowledged a stored record to its agent, so the stream uses `DiscardNew`:
  when `MaxBytes` is reached, NATS refuses new publishes (`err_code` 10077)
  rather than evicting records the gateway already acknowledged, and the gateway
  withholds `EdgeDeliveryAckV1` so the agent spool keeps the record and retries.
  A failed projection is retried
  without a delivery limit (`consumer_max_deliver: -1`), with backoff, until its
  `dead_letter_after_deliveries`-th delivery fails too. That delivery copies the
  record to the dead-letter stream (`edge_record_dead_letter_stream/0`) and is
  acknowledged only once the copy is stored; see
  `ServiceRadar.EventWriter.EdgeRecordDeadLetter`. The stream uses `WorkQueue`
  retention with exactly one owning durable, so an acknowledged record leaves
  the stream and `DiscardNew` refuses new publishes only when the unwritten
  backlog fills `MaxBytes`. `MaxAge` is disabled: a record that is never
  acknowledged comes from a stuck consumer and raises the backlog alert, it
  does not expire silently. `MaxBytes` is sized from the worst
  outage-plus-catch-up backlog (a 5.6h EventWriter outage at the ~160 MiB/h
  burst rate on the small profile's 896 MiB), not from total traffic. 20 deliveries with the 80-second
  backoff cap keep retrying a record for about 25 minutes.
  """
  def edge_record_stream do
    %{
      name: "EDGE_RECORD",
      stream_name: "TELEMETRY_EDGE_RECORD_V1_BULK",
      subject: "telemetry.edge-record.v1.bulk.>",
      allow_stream_fallback: false,
      processor: EdgeRecord,
      batch_size: 1,
      batch_timeout: 1_000,
      stream_retention: "workqueue",
      stream_storage: "file",
      stream_discard: "new",
      stream_replicas: 3,
      stream_max_bytes: 1_073_741_824,
      stream_max_age: 0,
      consumer_max_deliver: -1,
      dead_letter_after_deliveries: 20
    }
  end

  @doc """
  Reserved recovery control capacity, consumed by one shared durable across workers.

  A page ACK follows its exact durable receipt, so WorkQueue retention releases that
  broker space even while the full manifest is incomplete. A complete manifest whose
  mapping is pending or blocked remains unacknowledged with unlimited redelivery.
  DiscardNew and a finite byte ceiling preserve held work at capacity. MaxAge is
  zero: pending repair evidence cannot expire before its consumer commits. The same
  retention-risk diagnostics report actual backlog and byte utilization. No
  overlapping recovery consumer or dead-letter threshold may turn an incomplete
  recovery into terminal success.
  """
  def edge_record_recovery_stream do
    %{
      name: "EDGE_RECORD_RECOVERY",
      stream_name: "TELEMETRY_EDGE_RECORD_RECOVERY_V1",
      subject: "telemetry.edge-record-recovery.v1",
      allow_stream_fallback: false,
      processor: EdgeRecord,
      batch_size: 1,
      batch_timeout: 1_000,
      stream_retention: "workqueue",
      stream_storage: "file",
      stream_discard: "new",
      stream_replicas: 3,
      stream_max_bytes: 67_108_864,
      stream_max_age: 0,
      consumer_max_deliver: -1
    }
  end

  @doc """
  The audit route for edge records (unify-sweep-results-proto task 3.5, narrowed; extended by
  add-edge-production-time-admission Decision 7): a valid historical record delivered under a
  stale fence (`LATE_FENCED_DELIVERY`) or a `LATE_ADMISSION` record whose signed core grant
  decided AUDIT (`Sr-Edge-Late-Admission-Grant`), which the gateway resolves
  ACCEPTED_AUDIT_ONLY on this stream's PubAck.

  The same `EdgeRecord` processor consumes it, so the record claims its delivery slot and ledger
  row and nothing else: an audit delivery is never projected. The processor refuses any record
  on this subject that is not an audit delivery. Shape and replication follow the primary stream.
  """
  def edge_record_audit_stream do
    %{
      edge_record_stream()
      | name: "EDGE_RECORD_AUDIT",
        stream_name: "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK",
        subject: "telemetry.edge-record-audit.v1.bulk.>",
        stream_max_bytes: 67_108_864
    }
  end

  @doc """
  The security-quarantine route for edge records: a record signed under a compromise-revoked
  production or source key, which the gateway resolves ACCEPTED_QUARANTINE on this stream's
  PubAck.

  This is a dead-letter stream, not a projection input. `MaxAge` is disabled and `DiscardNew`
  refuses a publish once it is full, so a quarantined record is never aged or evicted out: the
  gateway's publish fails, the sequence stays unresolved and the agent keeps the bytes. The
  `EdgeRecordQuarantine` processor reads each message only to report it (a log line naming the
  stream sequence, and a counter); it writes nothing and leaves the message in the stream for
  inspection. The full DLQ catalog, retention and redrive are a later change.
  """
  def edge_record_security_quarantine_stream do
    %{
      name: "EDGE_RECORD_SECURITY_QUARANTINE",
      stream_name: "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK",
      subject: "telemetry.edge-record-security-quarantine.v1.bulk.>",
      allow_stream_fallback: false,
      batch_size: 1,
      batch_timeout: 1_000,
      stream_retention: "limits",
      stream_storage: "file",
      stream_discard: "new",
      stream_replicas: 3,
      stream_max_bytes: 67_108_864,
      stream_max_age: 0,
      consumer_max_deliver: -1
    }
  end

  @doc """
  The dead-letter stream for edge records whose projection kept failing
  (`ServiceRadar.EventWriter.EdgeRecordDeadLetter`): each message is the
  record's original bytes and transport headers plus `Sr-Edge-Dlq-*` failure
  headers, on `telemetry.edge-record-dlq.v1.bulk.pNN.<contract>.v<version>`.

  Shaped like the security-quarantine stream and for the same reason: a held
  record must not age or be evicted out, so `MaxAge` is disabled and `DiscardNew`
  refuses a dead-letter once the stream is full. A refused dead-letter leaves the
  source delivery unacknowledged, so the record keeps retrying on the edge-record
  stream instead of being lost. Only a replay
  (`ServiceRadar.EventWriter.EdgeRecordDeadLetter.Replay`) or an operator deletes
  a message. The duplicate window is an explicit 72 hours: the dead-letter id
  `edge-dlq:<source stream>:<source sequence>` then stores one copy of a
  redelivered source for as long as that source can still be redelivered (20
  deliveries under capped backoff span about 25 minutes; 72h keeps the previous
  horizon unchanged now that the source stream has no `MaxAge` to derive it
  from). `MaxAge` here is disabled, which is what lets the window be that long.
  The `EdgeRecordDeadLetter` processor binds this stream's durable and writes
  nothing; an acknowledgement does not remove a message under limits retention.
  The DLQ catalog, retention and redrive are `add-edge-record-stream-partitioning`.
  """
  # 72h in nanoseconds: covers the longest possible source redelivery span (20
  # deliveries under capped backoff) with the previous horizon unchanged. It is
  # a constant rather than the source stream's MaxAge because the source stream
  # no longer has one.
  @edge_record_dlq_duplicate_window_ns 259_200_000_000_000
  def edge_record_dead_letter_stream do
    # Map.merge, not the | update: the quarantine map has no duplicate window,
    # and | raises KeyError on a key the source map does not already hold.
    Map.merge(edge_record_security_quarantine_stream(), %{
      name: "EDGE_RECORD_DLQ",
      stream_name: "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK",
      subject: "telemetry.edge-record-dlq.v1.bulk.>",
      stream_duplicate_window: @edge_record_dlq_duplicate_window_ns
    })
  end

  @doc """
  Ad-hoc scan results (`scans.results.>`), persisted by the AdhocScan processor.

  Interactive and low-volume, so a small, short-lived stream: 256 MiB / 1h,
  discard old.

  Shared by `default_streams/0` and both runtime.exs stream lists. A stream the
  release list leaves out has no consumer and, because nothing else creates
  it, no stream either: every publish to its subject is refused.
  """
  def scan_results_stream do
    %{
      name: "SCAN_RESULTS",
      stream_name: "scan_results",
      subject: "scans.results.>",
      batch_size: 200,
      batch_timeout: 500,
      stream_retention: "limits",
      stream_storage: "file",
      stream_discard: "old",
      stream_replicas: 3,
      stream_max_bytes: 268_435_456,
      stream_max_age: 3_600_000_000_000
    }
  end

  @doc """
  MTR trace results (`mtr.results.>`), persisted by the Mtr processor.

  The only path MTR traces take to storage, so the stream is the buffer while
  EventWriter or the database is unavailable: 1 GiB / 24h, discard old. Each
  message carries a Nats-Msg-Id (its trace id); the duplicate window stores a
  retried publish once.

  Shared by `default_streams/0` and both runtime.exs stream lists, for the same
  reason as `scan_results_stream/0`.
  """
  def mtr_results_stream do
    %{
      name: "MTR_RESULTS",
      stream_name: "mtr_results",
      subject: "mtr.results.>",
      processor: ServiceRadar.EventWriter.Processors.Mtr,
      batch_size: 100,
      batch_timeout: 500,
      stream_retention: "limits",
      stream_storage: "file",
      stream_discard: "old",
      stream_max_bytes: 1_073_741_824,
      stream_max_age: 86_400_000_000_000,
      stream_duplicate_window: 120_000_000_000,
      consumer_max_deliver: 5
    }
  end

  @doc """
  The merged device availability history (`ServiceRadar.Inventory.Availability.History`).
  The records are few, one per change of a device's merged state, so they share the
  `events` stream under their own subject and consumer rather than a stream of their own.
  """
  def availability_transitions_stream do
    %{
      name: "AVAILABILITY_TRANSITIONS",
      stream_name: "events",
      subject: "availability.transitions.>",
      batch_size: 100,
      batch_timeout: 1_000,
      consumer_max_deliver: 5
    }
  end

  @doc """
  Boomerang RUM beacons published by `log-collector` on `rum.beacons.>`.
  Shares the `events` JetStream stream to preserve tenant stream memory budgets.
  """
  def rum_beacons_stream do
    %{
      name: "RUM_BEACONS",
      stream_name: "events",
      subject: "rum.beacons.>",
      batch_size: 200,
      batch_timeout: 1_000,
      consumer_max_deliver: 5
    }
  end

  @doc "Assessment after-images on the stream owned by the transactional outbox relay."
  def exposure_transitions_stream do
    %{
      name: "EXPOSURE_TRANSITIONS",
      subject: "vulnerability.assessment.transitions.>",
      processor: ServiceRadar.EventWriter.Processors.ExposureTransitions,
      ensure_stream: false,
      consumer_max_deliver: -1,
      batch_size: 100,
      batch_timeout: 1_000
    }
  end

  @doc "CVE and package descriptions on the stream owned by the dimension outbox relay."
  def exposure_dimensions_stream do
    %{
      name: "EXPOSURE_DIMENSIONS",
      subject: "exposure.dimensions.*",
      processor: ServiceRadar.EventWriter.Processors.ExposureDimensions,
      ensure_stream: false,
      batch_size: 100,
      batch_timeout: 1_000
    }
  end

  @doc "Snapshots and delayed delivery-copy cleanup share the bounded recovery stream."
  def exposure_snapshots_stream do
    %{
      name: "EXPOSURE_RECOVERY",
      subject: "exposure.>",
      processor: ServiceRadar.EventWriter.Processors.ExposureSnapshots,
      ensure_stream: false,
      consumer_max_deliver: -1,
      batch_size: 1,
      batch_timeout: 100
    }
  end

  @doc """
  Native NATS MQTT camera event ingress stream (`MQTT_EVENTS`, capturing
  `mqtt.events.>`). Bounded by `stream_max_bytes` (256 MiB default, overridden
  by `SERVICERADAR_JS_MQTT_EVENTS_MAX_BYTES`) and `stream_max_age` (24h,
  discard-old) so a chatty camera cannot exhaust broker storage.

  Activated only when `:nats_mqtt_enabled` (`SERVICERADAR_NATS_MQTT_ENABLED`)
  is true so deployments with `nats.mqtt.enabled: false` do not allocate
  unbudgeted JetStream capacity.
  """
  def mqtt_events_stream do
    %{
      name: "MQTT_EVENTS",
      stream_name: "MQTT_EVENTS",
      subject: "mqtt.events.>",
      batch_size: 100,
      batch_timeout: 1_000,
      stream_retention: "limits",
      stream_storage: "file",
      stream_discard: "old",
      stream_replicas: 1,
      stream_max_bytes: 268_435_456,
      stream_max_age: 86_400_000_000_000,
      consumer_max_deliver: 5
    }
  end

  @doc "Whether the opt-in native NATS MQTT ingress stream is enabled."
  def mqtt_events_enabled? do
    Application.get_env(:serviceradar, :nats_mqtt_enabled, false) == true
  end
end
