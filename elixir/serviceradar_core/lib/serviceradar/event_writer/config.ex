defmodule ServiceRadar.EventWriter.Config do
  @moduledoc """
  Configuration management for the EventWriter.

  Loads configuration from application environment and environment variables,
  with support for multi-stream configurations.

  ## Configuration

  Configure in runtime.exs:

      config :serviceradar_core, ServiceRadar.EventWriter,
        enabled: true,
        nats: [
          host: "localhost",
          port: 4222,
          user: "serviceradar",
          password: {:system, "NATS_PASSWORD"},
          creds_file: "/etc/serviceradar/creds/platform.creds"
        ],
        batch_size: 100,
        batch_timeout: 1000,
        streams: [
          %{name: "EVENTS", subject: "events.>", processor: ServiceRadar.EventWriter.Processors.Events},
          %{
            name: "FALCO",
            stream_name: "events",
            subject: "falco.logs",
            processor: ServiceRadar.EventWriter.Processors.FalcoEvents
          },
          %{name: "OTEL_METRICS", subject: "otel.metrics.>", processor: ServiceRadar.EventWriter.Processors.OtelMetrics},
          %{name: "OTEL_TRACES", subject: "otel.traces.>", processor: ServiceRadar.EventWriter.Processors.OtelTraces},
          %{name: "METRICS", subject: "metrics.>", processor: ServiceRadar.EventWriter.Processors.Metrics},
          %{name: "LOGS", subject: "logs.>", processor: ServiceRadar.EventWriter.Processors.Logs}
        ]

  ## Environment Variables

  - `EVENT_WRITER_ENABLED` - Enable/disable the EventWriter (default: false)
  - `EVENT_WRITER_NATS_URL` - NATS connection URL (e.g., nats://localhost:4222)
  - `EVENT_WRITER_NATS_CREDS_FILE` - Path to NATS .creds file (JWT auth)
  - `EVENT_WRITER_BATCH_SIZE` - Batch size for inserts (default: 100)
  - `EVENT_WRITER_BATCH_TIMEOUT` - Batch timeout in ms (default: 1000)
  - `EVENT_WRITER_CONSUMER_PULL_BATCH_SIZE` - Max JetStream messages requested per pull (default: 16)
  - `EVENT_WRITER_CONSUMER_LAG_POLL_INTERVAL_MS` - JetStream consumer lag poll interval (default: 30000)
  - `EVENT_WRITER_OWNERSHIP_RECONCILE_INTERVAL_MS` - stream ownership reconcile tick (default: 300000)
  - `EVENT_WRITER_OWNERSHIP_GRACE_PERIOD_MS` - how long a stream with no `serviceradar.owner`
    claim stays unclaimed before EventWriter claims it (default: 900000)
  - `EVENT_WRITER_WORKERS` - how many core replicas run EventWriter workers on the shared
    durables (default: 1). The Helm chart renders it from the core replica count; it scales
    each shared durable's `max_ack_pending` and divides the StarRocks Stream Load budget
  - `SERVICERADAR_JS_<STREAM>_MAX_BYTES`, `SERVICERADAR_JS_<STREAM>_FALLBACK_MAX_BYTES` and
    `_FALLBACK_REPLICAS` - JetStream stream sizes, see `jetstream_sizes_from_env!/1`
  """

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
  alias ServiceRadar.EventWriter.Processors.AxisMqttEvents
  alias ServiceRadar.EventWriter.Processors.BmpRouterState
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.EventWriter.Processors.Events
  alias ServiceRadar.EventWriter.Processors.Flows
  alias ServiceRadar.EventWriter.Processors.PowerDNS
  alias ServiceRadar.EventWriter.StreamOwnership
  alias ServiceRadar.NATS.StateBucketSizing

  @default_batch_size 100
  @default_batch_timeout 1_000
  @default_consumer_name "serviceradar-event-writer"

  # Flow-control defaults. The Broadway producer uses JetStream pull consumers
  # and requests at most this many NATS messages per pull request. These are
  # messages, not expanded metric rows; high-payload streams should stay small.
  @default_consumer_pull_batch_size 16
  @default_consumer_lag_poll_interval_ms 30_000
  # Flow pipeline long-poll window (2s). Zero disables expires (legacy no_wait).
  @default_flow_pull_expires_ns 2_000_000_000
  @default_flow_pull_batch_size 64
  @default_flow_max_ack_pending 1024
  @gib 1_073_741_824

  # Create-if-missing age for the dedicated `flows` stream (6h). Its size is the
  # EventWriter fallback below; flow-collector owns the shape once it claims it.
  @default_flows_stream_max_age_ns 21_600_000_000_000
  @default_events_stream_max_age_ns 86_400_000_000_000
  # bmp-collector's default age (24h). Without one, a stream bmp-collector later
  # claims keeps no age limit under its discard-new policy and never frees space
  # once full.
  @default_arancini_stream_max_age_ns 86_400_000_000_000

  # Streams only EventWriter creates, keyed by JetStream stream name: their
  # compiled default `max_bytes` (design D3). Each is overridden by
  # SERVICERADAR_JS_<STREAM>_MAX_BYTES, which the Helm chart renders from
  # `core.eventWriter.streams.<name>.maxBytes`.
  @default_stream_max_bytes %{
    "metrics" => @gib,
    "k8s_inventory" => @gib,
    "analytics_predictions" => @gib,
    "mtr_results" => @gib,
    "scan_results" => 268_435_456,
    "trivy_reports" => @gib,
    "MQTT_EVENTS" => 268_435_456,
    "TELEMETRY_EDGE_RECORD_V1_BULK" => @gib,
    "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK" => 67_108_864,
    "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK" => 67_108_864,
    "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK" => 67_108_864,
    "TELEMETRY_EDGE_RECORD_RECOVERY_V1" => 67_108_864
  }

  # Compiled default `num_replicas` for streams only EventWriter creates.
  # Each is overridden by SERVICERADAR_JS_<STREAM>_REPLICAS, which the Helm
  # chart renders from the profile's `replicas` table capped to `nats.replicas`.
  @default_stream_replicas %{
    "metrics" => 3,
    "k8s_inventory" => 1,
    "analytics_predictions" => 1,
    "mtr_results" => 1,
    "scan_results" => 3,
    "trivy_reports" => 1,
    "MQTT_EVENTS" => 1,
    "TELEMETRY_EDGE_RECORD_V1_BULK" => 3,
    "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK" => 3,
    "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK" => 3,
    "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK" => 3,
    "TELEMETRY_EDGE_RECORD_RECOVERY_V1" => 3
  }

  # EventWriter's fallback shape for the streams a collector may own (design D3,
  # D6): used when EventWriter creates the stream and while it owns it. Each is
  # overridden by SERVICERADAR_JS_<STREAM>_FALLBACK_MAX_BYTES / _REPLICAS.
  @default_fallbacks %{
    "events" => %{max_bytes: 2 * @gib, replicas: 1},
    "flows" => %{max_bytes: @gib, replicas: 1},
    "ARANCINI_CAUSAL" => %{max_bytes: @gib, replicas: 1}
  }

  @fallback_max_age_ns %{
    "events" => @default_events_stream_max_age_ns,
    "flows" => @default_flows_stream_max_age_ns,
    "ARANCINI_CAUSAL" => @default_arancini_stream_max_age_ns
  }

  @default_ownership_reconcile_interval_ms 300_000
  @default_startup_wait_bound_ms 60_000

  # See coordinator_stream?/1 for why each stays on the coordinator.
  @coordinator_streams ~w(ANALYTICS_PREDICTIONS BMP_CAUSAL ARANCINI_CAUSAL ARANCINI_PEERS ARANCINI_ROUTERS SIEM_CAUSAL K8S_INVENTORY TRIVY)

  # `max_ack_pending` is still the server-side delivered-but-unacked ceiling for
  # each durable, but pull mode means it is a safety bound rather than a push
  # prefetch target.
  @default_max_ack_pending 256
  @default_processor_concurrency 10
  # 120s (in ns) gives a slow batch room before the server redelivers, avoiding
  # the redelivery storm a 30s ack_wait caused once a backlog formed.
  @default_ack_wait_ns 120_000_000_000
  @default_max_deliver 5

  # Durables earlier releases created that nothing consumes any more. The shared
  # pipeline deletes them once its own consumers are ready, so they do not sit
  # on the server as dead state with an ever-growing pending count.
  @retired_consumers [
    # Core's standalone log promotion consumer. The LOGS consumer below already
    # promotes every log on the same stream, so the two promoted each processed
    # log twice, under different event ids.
    %{stream_name: "events", consumer_name: "log-promotion"},
    # The retired Go db-event-writer service, which this EventWriter replaced.
    %{stream_name: "events", consumer_name: "db-event-writer"},
    # The retired zen rules engine; the LOGS consumer reads its logs.* subjects.
    %{stream_name: "events", consumer_name: "zen-consumer"},
    # EventWriter's former FLOW_ATTRIBUTION stream config; EVENTS now reads
    # events.flow.attribution and routes it to the :flow_attribution batcher.
    %{stream_name: "events", consumer_name: "serviceradar-event-writer-flow-attribution"}
  ]

  defstruct [
    :enabled,
    :nats,
    :batch_size,
    :batch_timeout,
    :consumer_name,
    :producer_name,
    :streams,
    :consumer_pull_batch_size,
    :max_ack_pending,
    :processor_concurrency,
    :ack_wait_ns,
    :max_deliver,
    :consumer_lag_poll_interval_ms,
    :pull_expires_ns,
    :ownership_reconcile_interval_ms,
    :ownership_grace_period_ms,
    :startup_wait_bound_ms,
    workers: 1,
    retired_consumers: []
  ]

  @type t :: %__MODULE__{
          enabled: boolean(),
          nats: nats_config(),
          batch_size: pos_integer(),
          batch_timeout: pos_integer(),
          consumer_name: String.t(),
          producer_name: atom() | nil,
          streams: [stream_config()],
          consumer_pull_batch_size: pos_integer(),
          max_ack_pending: pos_integer(),
          processor_concurrency: pos_integer(),
          ack_wait_ns: pos_integer(),
          max_deliver: pos_integer(),
          consumer_lag_poll_interval_ms: pos_integer(),
          pull_expires_ns: non_neg_integer() | nil,
          ownership_reconcile_interval_ms: pos_integer() | nil,
          ownership_grace_period_ms: non_neg_integer() | nil,
          startup_wait_bound_ms: non_neg_integer() | nil,
          workers: pos_integer(),
          retired_consumers: [%{stream_name: String.t(), consumer_name: String.t()}]
        }

  @type nats_config :: %{
          host: String.t(),
          port: pos_integer(),
          user: String.t() | nil,
          password: String.t() | nil,
          tls: boolean() | keyword(),
          jwt: String.t() | nil,
          nkey_seed: String.t() | nil,
          creds_file: String.t() | nil
        }

  @type stream_config :: %{
          required(:name) => String.t(),
          required(:subject) => String.t(),
          required(:processor) => module(),
          optional(:stream_name) => String.t() | nil,
          optional(:batch_size) => pos_integer() | nil,
          optional(:batch_timeout) => pos_integer() | nil,
          optional(:stream_retention) => String.t() | nil,
          optional(:stream_storage) => String.t() | nil,
          optional(:stream_discard) => String.t() | nil,
          optional(:stream_replicas) => pos_integer() | nil,
          optional(:stream_max_bytes) => pos_integer() | nil,
          optional(:stream_max_age) => non_neg_integer() | nil,
          optional(:stream_duplicate_window) => pos_integer() | nil,
          optional(:consumer_max_deliver) => integer() | nil,
          optional(:dead_letter_after_deliveries) => pos_integer() | nil,
          optional(:consumer_max_ack_pending) => pos_integer() | nil,
          optional(:consumer_ack_wait_ns) => pos_integer() | nil,
          optional(:consumer_pull_batch_size) => pos_integer() | nil,
          optional(:consumer_deliver_policy) => atom() | nil,
          optional(:consumer_inactive_threshold) => non_neg_integer() | nil,
          optional(:allow_stream_fallback) => boolean() | nil,
          optional(:reconcile_stream_shape) => boolean() | nil,
          optional(:stream_owner_claim) => String.t() | nil
        }

  @typedoc """
  JetStream sizes for the streams EventWriter creates: `max_bytes` and optional
  `replicas` for the streams only EventWriter creates, and the fallback size and
  replicas for the streams a collector may own. Keys are JetStream stream names.
  """
  @type jetstream_sizes :: %{
          required(:max_bytes) => %{optional(String.t()) => pos_integer()},
          optional(:replicas) => %{optional(String.t()) => pos_integer()},
          required(:fallbacks) => %{
            optional(String.t()) => %{max_bytes: pos_integer(), replicas: pos_integer()}
          }
        }

  @doc """
  Loads the EventWriter configuration from the application environment.
  """
  @spec load() :: t()
  def load do
    config = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])
    consumer_name = load_consumer_name(config)

    streams =
      config
      |> load_non_flow_streams()
      |> Enum.map(&tune_events_consumer/1)
      |> apply_jetstream_sizes(load_jetstream_sizes(config))

    # Non-flow streams must also fail closed on durable/inbox collisions after
    # canonicalization (long EVENT_WRITER_CONSUMER_NAME prefixes included).
    assert_no_canonical_consumer_collisions!(streams, consumer_name)
    assert_recovery_stream!(streams)
    assert_edge_record_stream!(streams)

    %__MODULE__{
      enabled: enabled?(),
      nats: load_nats_config(config),
      batch_size: load_batch_size(config),
      batch_timeout: load_batch_timeout(config),
      consumer_name: consumer_name,
      producer_name: Keyword.get(config, :producer_name),
      streams: streams,
      consumer_pull_batch_size: load_consumer_pull_batch_size(config),
      max_ack_pending: load_max_ack_pending(config),
      processor_concurrency: load_processor_concurrency(config),
      ack_wait_ns: load_ack_wait_ns(config),
      max_deliver: load_max_deliver(config),
      consumer_lag_poll_interval_ms: load_consumer_lag_poll_interval_ms(config),
      # Non-flow pipelines keep the legacy no_wait + timer path (pull_expires_ns nil/0).
      pull_expires_ns: 0,
      ownership_reconcile_interval_ms: load_ownership_reconcile_interval_ms(config),
      ownership_grace_period_ms: load_ownership_grace_period_ms(config),
      startup_wait_bound_ms: load_startup_wait_bound_ms(config),
      workers: worker_count(),
      retired_consumers: retired_consumers_for(consumer_name)
    }
  end

  defp retired_consumers_for(consumer_name) when is_binary(consumer_name) do
    events_flow_drains =
      Enum.map(["SFLOW_RAW", "NETFLOW_RAW"], fn source_name ->
        %{stream_name: "events", consumer_name: durable_name(consumer_name, source_name)}
      end)

    attributed_durable = durable_name(consumer_name, "ATTRIBUTED_FLOW")

    attributed_retired = [
      %{stream_name: "events", consumer_name: attributed_durable},
      %{stream_name: "attributed_flow", consumer_name: attributed_durable}
    ]

    Enum.uniq(@retired_consumers ++ events_flow_drains ++ attributed_retired)
  end

  # WorkQueue permits only one durable whose filter covers a subject. Every worker
  # binds this same durable; a second configured recovery consumer is a startup error.
  # Four MiB covers both bounded five-record attempts, including transport overhead.
  defp assert_recovery_stream!(streams) do
    recovery =
      Enum.filter(streams, fn stream ->
        stream.name == "EDGE_RECORD_RECOVERY" or
          jetstream_stream_name(stream) == "TELEMETRY_EDGE_RECORD_RECOVERY_V1"
      end)

    case recovery do
      [] ->
        :ok

      [stream] ->
        if !recovery_stream_safe?(stream),
          do:
            raise(
              ArgumentError,
              "unsafe EDGE_RECORD_RECOVERY stream: require WorkQueue, no age expiry, and at least 4 MiB"
            )

      _ ->
        raise ArgumentError, "EDGE_RECORD_RECOVERY requires one shared durable consumer"
    end
  end

  defp recovery_stream_safe?(stream) do
    fixed = [
      :name,
      :stream_name,
      :subject,
      :processor,
      :allow_stream_fallback,
      :batch_size,
      :stream_retention,
      :stream_storage,
      :stream_discard,
      :consumer_max_deliver
    ]

    Map.take(stream, fixed) == Map.take(edge_record_recovery_stream(), fixed) and
      is_integer(stream[:stream_max_bytes]) and stream.stream_max_bytes >= 4_194_304 and
      stream[:stream_max_age] === 0 and
      is_nil(stream[:dead_letter_after_deliveries]) and
      stream[:ensure_stream] != false and stream[:reconcile_stream_shape] != false and
      stream[:consumer_deliver_policy] in [nil, :all]
  end

  # The bulk and audit streams follow the recovery model: WorkQueue permits only
  # one durable whose filter covers a subject, so every worker binds the same
  # owning durable and a second configured source consumer is a startup error.
  # No age expiry (a stuck record alerts, it never expires), and the same 4 MiB
  # floor. Unlike recovery, the dead-letter threshold is required: without it a
  # poison record would retry forever instead of dead-lettering after 20.
  defp assert_edge_record_stream!(streams) do
    for name <- ["EDGE_RECORD", "EDGE_RECORD_AUDIT"] do
      prod = if name == "EDGE_RECORD", do: edge_record_stream(), else: edge_record_audit_stream()

      matching =
        Enum.filter(streams, fn stream ->
          stream.name == name or jetstream_stream_name(stream) == jetstream_stream_name(prod)
        end)

      case matching do
        [] ->
          :ok

        [stream] ->
          if !edge_record_stream_safe?(stream, prod),
            do:
              raise(
                ArgumentError,
                "unsafe #{name} stream: require WorkQueue, no age expiry, ordered drain, " <>
                  "a dead-letter threshold of 20, and at least 4 MiB"
              )

        _ ->
          raise ArgumentError, "#{name} requires one shared durable consumer"
      end
    end

    :ok
  end

  defp edge_record_stream_safe?(stream, prod) do
    fixed = [
      :name,
      :stream_name,
      :subject,
      :processor,
      :allow_stream_fallback,
      :batch_size,
      :stream_retention,
      :stream_storage,
      :stream_discard,
      :consumer_max_deliver
    ]

    Map.take(stream, fixed) == Map.take(prod, fixed) and
      is_integer(stream[:stream_max_bytes]) and stream.stream_max_bytes >= 4_194_304 and
      stream[:stream_max_age] === 0 and
      stream[:dead_letter_after_deliveries] == 20 and
      stream[:ensure_stream] != false and stream[:reconcile_stream_shape] != false and
      stream[:consumer_deliver_policy] in [nil, :all]
  end

  @doc """
  How many core replicas run EventWriter workers bound to the shared durables,
  from `EVENT_WRITER_WORKERS` (default 1). It is the configured replica count,
  not a live membership count: a replica that is down only leaves part of the
  budget unused.
  """
  @spec worker_count() :: pos_integer()
  def worker_count do
    case Integer.parse(System.get_env("EVENT_WRITER_WORKERS", "")) do
      {count, ""} when count > 0 -> count
      _ -> 1
    end
  end

  @doc """
  Whether a stream is consumed by the coordinator alone rather than by every
  worker replica.

  These streams feed processors that rely on one EventWriter processing a
  batcher's batches one at a time: they read current state and write a merge of
  it without a lock or a version fence, so two replicas processing the same key
  at once would lose or duplicate a transition. They stay on the coordinator
  until those processors serialize per key themselves.

    * `ANALYTICS_PREDICTIONS` - anomaly episodes merge `producer_states` from an
      unlocked read and have no unique open-episode index.
    * `BMP_CAUSAL`, `ARANCINI_CAUSAL`, `ARANCINI_PEERS`, `SIEM_CAUSAL` - causal
      prediction events decide "new transition" from a read of existing ids,
      then replace (`ARANCINI_PEERS` also projects `platform.bmp_peer_sessions`).
    * `ARANCINI_ROUTERS` - serializes router BMP connection lifecycle updates
      for `platform.bmp_router_connections` and `platform.bmp_peer_sessions`
      confidence transitions on the coordinator.
    * `K8S_INVENTORY` - public endpoint snapshots soft-delete rows missing from
      the snapshot with no fence against an older snapshot committing last.
    * `TRIVY` - report and finding upserts are last-arrival-wins with unsorted
      multi-row upserts.
  """
  @spec coordinator_stream?(map()) :: boolean()
  def coordinator_stream?(stream) when is_map(stream),
    do: Map.get(stream, :name) in @coordinator_streams

  @doc "The config a worker replica consumes: every stream not kept on the coordinator."
  @spec for_workers(t()) :: t()
  def for_workers(%__MODULE__{streams: streams} = config),
    do: %{config | streams: Enum.reject(streams, &coordinator_stream?/1)}

  @doc "The config the coordinator-only pipeline consumes: the streams kept on the coordinator."
  @spec for_coordinator(t()) :: t()
  def for_coordinator(%__MODULE__{streams: streams} = config),
    do: %{config | streams: Enum.filter(streams, &coordinator_stream?/1)}

  @doc """
  How many EventWriter pipelines bind a stream's durable: one for a coordinator
  stream, `workers` for every other stream.
  """
  @spec consumers_per_durable(t(), map()) :: pos_integer()
  def consumers_per_durable(%__MODULE__{} = config, stream) do
    if coordinator_stream?(stream), do: 1, else: max(config.workers || 1, 1)
  end

  @doc """
  Loads EventWriter config for the dedicated raw-flow Broadway pipeline.

  Flow subjects use an independent GenStage demand domain, long-poll JetStream
  pulls, and the dedicated `flows` stream retention stanza.
  """
  @spec load_flow() :: t()
  def load_flow do
    config = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])
    base = load()

    {pull_batch, pull_batch_override?} =
      load_flow_int(
        "EVENT_WRITER_FLOW_CONSUMER_PULL_BATCH_SIZE",
        config,
        :flow_consumer_pull_batch_size,
        @default_flow_pull_batch_size
      )

    {max_ack, max_ack_override?} =
      load_flow_int(
        "EVENT_WRITER_FLOW_MAX_ACK_PENDING",
        config,
        :flow_max_ack_pending,
        @default_flow_max_ack_pending
      )

    {pull_expires, _pull_expires_override?} =
      load_flow_int(
        "EVENT_WRITER_FLOW_PULL_EXPIRES_NS",
        config,
        :flow_pull_expires_ns,
        @default_flow_pull_expires_ns
      )

    # Precedence: env/top-level override > explicit per-stream > default.
    # put_new only when no explicit env/top-level override is present.
    streams =
      config
      |> load_flow_streams()
      |> Enum.map(fn stream ->
        stream
        |> put_flow_tuning(:consumer_pull_batch_size, pull_batch, pull_batch_override?)
        |> put_flow_tuning(:consumer_max_ack_pending, max_ack, max_ack_override?)
      end)
      |> apply_jetstream_sizes(load_jetstream_sizes(config))

    # Fail closed if two stream configs collapse to one durable/inbox after
    # durable_name/2 / pull-subject canonicalization.
    assert_no_canonical_consumer_collisions!(streams, base.consumer_name)

    %{
      base
      | streams: streams,
        consumer_pull_batch_size: pull_batch,
        max_ack_pending: max_ack,
        pull_expires_ns: pull_expires
    }
  end

  @doc """
  Returns true when a stream config is raw NetFlow/sFlow persistence (`flows.raw.*`).

  `flow.host-slice.*` must **not** become EventWriter flow consumers (attribution
  joining is currently unsupported/out of scope and would dilute Broadway pull
  budget).
  """
  @spec flow_stream?(stream_config() | map()) :: boolean()
  def flow_stream?(%{subject: subject}) when is_binary(subject),
    do: String.starts_with?(subject, "flows.raw.")

  def flow_stream?(%{name: name}) when name in ["NETFLOW_RAW", "SFLOW_RAW"], do: true
  def flow_stream?(_), do: false

  @attribution_observations_subject "flows.attribution.observations"

  @doc """
  Returns true for every EventWriter consumer bound to the dedicated `flows`
  stream: raw flows and flow process attribution observations.

  These share the flow demand domain and the `flows` stream's ownership rules
  (no fallback onto `events`, no shape reconciliation of a collector-owned
  stream). Only raw flows route to `Processors.Flows`; see `flow_stream?/1`.
  """
  @spec flows_stream_consumer?(stream_config() | map()) :: boolean()
  def flows_stream_consumer?(%{subject: @attribution_observations_subject}), do: true
  def flows_stream_consumer?(stream), do: flow_stream?(stream)

  @doc """
  JetStream stream a config entry should bind to.

  Logical names such as `SFLOW_RAW` / `NETFLOW_RAW` are consumer keys, not
  stream names. Creating a stream under that name with `flows.raw.*` subjects
  fails with JetStream 10065 (subjects overlap) against the dedicated `flows`
  stream.
  """
  @spec jetstream_stream_name(stream_config() | map()) :: String.t()
  def jetstream_stream_name(%{stream_name: name}) when is_binary(name) and name != "", do: name

  def jetstream_stream_name(stream) when is_map(stream) do
    if flows_stream_consumer?(stream), do: "flows", else: Map.get(stream, :name, "")
  end

  @doc """
  Default pull batch size for the dedicated flow EventWriter pipeline.
  """
  @spec default_flow_pull_batch_size() :: pos_integer()
  def default_flow_pull_batch_size, do: @default_flow_pull_batch_size

  @doc """
  Default max_ack_pending for the dedicated flow EventWriter pipeline.
  """
  @spec default_flow_max_ack_pending() :: pos_integer()
  def default_flow_max_ack_pending, do: @default_flow_max_ack_pending

  @doc """
  Default long-poll expires (ns) for the dedicated flow EventWriter pipeline.
  """
  @spec default_flow_pull_expires_ns() :: pos_integer()
  def default_flow_pull_expires_ns, do: @default_flow_pull_expires_ns

  @doc """
  Returns the default per-consumer `max_ack_pending` flow-control bound.
  """
  @spec default_max_ack_pending() :: pos_integer()
  def default_max_ack_pending, do: @default_max_ack_pending

  @doc """
  Returns the default JetStream pull batch size in messages.
  """
  @spec default_consumer_pull_batch_size() :: pos_integer()
  def default_consumer_pull_batch_size, do: @default_consumer_pull_batch_size

  @doc """
  Returns the default JetStream consumer lag poll interval in milliseconds.
  """
  @spec default_consumer_lag_poll_interval_ms() :: pos_integer()
  def default_consumer_lag_poll_interval_ms, do: @default_consumer_lag_poll_interval_ms

  @doc """
  Builds the durable consumer name used for a configured EventWriter stream.
  """
  @spec durable_name(String.t(), String.t()) :: String.t()
  # NATS JetStream consumer names are limited to 255 bytes (err 10102).
  @nats_max_consumer_name_bytes 255

  def durable_name(base, stream_name) when is_binary(base) and is_binary(stream_name) do
    suffix =
      stream_name
      |> sanitize_durable_token()
      |> then(fn s -> if s == "", do: "stream", else: s end)

    # Preferred form keeps backward-compatible durables for normal-length names
    # (e.g. serviceradar-event-writer-netflow-raw) so drain cursors still match.
    preferred = "#{base}-#{suffix}"

    if byte_size(preferred) <= @nats_max_consumer_name_bytes do
      preferred
    else
      # Over budget: reserve a stable hash of the stream key and shrink the base
      # (long EVENT_WRITER_CONSUMER_NAME), never prefix-slice the completed name.
      hash =
        :sha256
        |> :crypto.hash(stream_name)
        |> Base.encode16(case: :lower)
        |> binary_part(0, 8)

      base_token =
        base
        |> sanitize_durable_token()
        |> then(fn s -> if s == "", do: "ew", else: s end)

      # name = base_part-suffix_part-hash  (ASCII only → safe byte truncates)
      # budget for base+suffix+two hyphens = 255 - 8
      body_budget = @nats_max_consumer_name_bytes - 8 - 2

      {base_part, suffix_part} =
        if byte_size(suffix) + 1 <= body_budget do
          base_budget = max(body_budget - byte_size(suffix) - 1, 1)
          {binary_part(base_token, 0, min(byte_size(base_token), base_budget)), suffix}
        else
          base_budget = max(div(body_budget, 3), 1)
          suffix_budget = max(body_budget - base_budget - 1, 1)

          {
            binary_part(base_token, 0, min(byte_size(base_token), base_budget)),
            binary_part(suffix, 0, min(byte_size(suffix), suffix_budget))
          }
        end

      name = "#{base_part}-#{suffix_part}-#{hash}"

      if byte_size(name) <= @nats_max_consumer_name_bytes do
        name
      else
        # Last resort: short base + hash only (still unique per stream_name).
        "ew-#{hash}"
      end
    end
  end

  defp sanitize_durable_token(token) when is_binary(token) do
    token
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  @doc """
  Returns the default Broadway processor concurrency.
  """
  @spec default_processor_concurrency() :: pos_integer()
  def default_processor_concurrency, do: @default_processor_concurrency

  @doc """
  Returns the default consumer `ack_wait` in nanoseconds.
  """
  @spec default_ack_wait_ns() :: pos_integer()
  def default_ack_wait_ns, do: @default_ack_wait_ns

  @doc """
  Returns the effective consumer `ack_wait` in milliseconds.
  """
  @spec ack_wait_ms() :: pos_integer()
  def ack_wait_ms do
    config = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])
    div(load_ack_wait_ns(config), 1_000_000)
  end

  @doc """
  Returns the default `max_deliver`: how many times a message may fail for a
  reason of its own before EventWriter gives up on it. Failures of the store
  (`ServiceRadar.EventWriter.TransientFailure`) do not count, and the broker's
  consumers have no delivery limit.
  """
  @spec default_max_deliver() :: pos_integer()
  def default_max_deliver, do: @default_max_deliver

  @doc """
  Default interval of the consumer reconciler's ownership reconcile tick (5 minutes).
  """
  @spec default_ownership_reconcile_interval_ms() :: pos_integer()
  def default_ownership_reconcile_interval_ms, do: @default_ownership_reconcile_interval_ms

  @doc """
  The environment variable carrying a JetStream size for `stream_name`:
  `SERVICERADAR_JS_<STREAM>_<SUFFIX>`, where `<STREAM>` is the stream name
  upper-cased with every non-alphanumeric character replaced by `_` (design D7).
  """
  @spec jetstream_env_name(String.t(), String.t()) :: String.t()
  def jetstream_env_name(stream_name, suffix) when is_binary(stream_name) and is_binary(suffix) do
    token = stream_name |> String.upcase() |> String.replace(~r/[^A-Z0-9]/, "_")
    "SERVICERADAR_JS_#{token}_#{suffix}"
  end

  @doc """
  The compiled JetStream sizes, used when nothing is configured.
  """
  @spec default_jetstream_sizes() :: jetstream_sizes()
  def default_jetstream_sizes do
    %{
      max_bytes: @default_stream_max_bytes,
      replicas: @default_stream_replicas,
      fallbacks: @default_fallbacks
    }
  end

  @doc """
  Reads every EventWriter stream size from the environment (design D3, D7).

  * `SERVICERADAR_JS_<STREAM>_MAX_BYTES` for `metrics`, `k8s_inventory`,
    `analytics_predictions`, `mtr_results`, `scan_results`, `trivy_reports`,
    `TELEMETRY_EDGE_RECORD_V1_BULK`, `TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK`,
    `TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK` and
    `TELEMETRY_EDGE_RECORD_DLQ_V1_BULK`;
  * `SERVICERADAR_JS_<STREAM>_REPLICAS` for the same streams;
  * `SERVICERADAR_JS_<STREAM>_FALLBACK_MAX_BYTES` and `_FALLBACK_REPLICAS` for
    `events`, `flows` and `ARANCINI_CAUSAL`.

  An unset, empty or whitespace-only variable yields the compiled default. Any
  other value must be a positive integer, or this raises an `ArgumentError`
  naming the variable, so boot fails. `get_env` looks a variable up (defaults
  to `System.get_env/1`).
  """
  @spec jetstream_sizes_from_env!((String.t() -> String.t() | nil)) :: jetstream_sizes()
  def jetstream_sizes_from_env!(get_env \\ &System.get_env/1) when is_function(get_env, 1) do
    max_bytes =
      Map.new(@default_stream_max_bytes, fn {stream_name, default} ->
        env_name = jetstream_env_name(stream_name, "MAX_BYTES")
        {stream_name, StateBucketSizing.parse_bytes!(get_env.(env_name), env_name, default)}
      end)

    replicas =
      Map.new(@default_stream_replicas, fn {stream_name, default} ->
        env_name = jetstream_env_name(stream_name, "REPLICAS")
        {stream_name, parse_replicas!(get_env.(env_name), env_name, default)}
      end)

    fallbacks =
      Map.new(@default_fallbacks, fn {stream_name, default} ->
        bytes_env = jetstream_env_name(stream_name, "FALLBACK_MAX_BYTES")
        replicas_env = jetstream_env_name(stream_name, "FALLBACK_REPLICAS")

        {stream_name,
         %{
           max_bytes:
             StateBucketSizing.parse_bytes!(get_env.(bytes_env), bytes_env, default.max_bytes),
           replicas: parse_replicas!(get_env.(replicas_env), replicas_env, default.replicas)
         }}
      end)

    %{max_bytes: max_bytes, replicas: replicas, fallbacks: fallbacks}
  end

  defp parse_replicas!(value, env_name, default) do
    case value && String.trim(value) do
      nil ->
        default

      "" ->
        default

      trimmed ->
        case Integer.parse(trimmed) do
          {replicas, ""} when replicas > 0 ->
            replicas

          _ ->
            raise ArgumentError,
                  "#{env_name} must be a positive integer replica count, got: #{inspect(value)}"
        end
    end
  end

  @doc """
  Applies JetStream sizes to stream configs, by the JetStream stream each binds.

  A stream only EventWriter creates gets its `max_bytes`. Every consumer of a
  stream a collector may own (`events`, `flows`, `ARANCINI_CAUSAL`) gets the
  EventWriter fallback shape (discard-old, the fallback size, replicas and age) and
  the `event-writer` claim, which replaces `reconcile_stream_shape`: EventWriter
  creates the stream with that claim when it is absent and reconciles the shape
  only of a stream that carries it (design D6). A consumer that never creates
  its stream (`ensure_stream: false`) is left unchanged.
  """
  @spec apply_jetstream_sizes([stream_config()], jetstream_sizes()) :: [stream_config()]
  def apply_jetstream_sizes(streams, %{max_bytes: max_bytes, fallbacks: fallbacks} = sizes)
      when is_list(streams) do
    replicas = Map.get(sizes, :replicas, %{})

    Enum.map(streams, fn stream ->
      stream_name = jetstream_stream_name(stream)

      cond do
        Map.get(stream, :ensure_stream, true) == false ->
          stream

        Map.has_key?(fallbacks, stream_name) ->
          put_fallback_shape(stream, stream_name, Map.fetch!(fallbacks, stream_name))

        true ->
          stream
          |> maybe_put_stream_max_bytes(max_bytes, stream_name)
          |> maybe_put_stream_replicas(replicas, stream_name)
      end
    end)
  end

  defp maybe_put_stream_max_bytes(stream, max_bytes, stream_name) do
    case Map.fetch(max_bytes, stream_name) do
      {:ok, bytes} -> Map.put(stream, :stream_max_bytes, bytes)
      :error -> stream
    end
  end

  defp maybe_put_stream_replicas(stream, replicas, stream_name) do
    case Map.fetch(replicas, stream_name) do
      {:ok, count} -> Map.put(stream, :stream_replicas, count)
      :error -> stream
    end
  end

  defp put_fallback_shape(stream, stream_name, %{max_bytes: bytes, replicas: replicas}) do
    stream =
      stream
      |> Map.merge(%{
        stream_retention: "limits",
        stream_storage: "file",
        stream_discard: "old",
        stream_max_bytes: bytes,
        stream_replicas: replicas,
        stream_owner_claim: StreamOwnership.owner()
      })
      |> Map.delete(:reconcile_stream_shape)

    case Map.fetch(@fallback_max_age_ns, stream_name) do
      {:ok, max_age} -> Map.put_new(stream, :stream_max_age, max_age)
      :error -> stream
    end
  end

  defp load_jetstream_sizes(config) do
    case Keyword.get(config, :jetstream_sizes) do
      %{max_bytes: _, fallbacks: _} = sizes -> sizes
      _ -> default_jetstream_sizes()
    end
  end

  defp load_ownership_reconcile_interval_ms(config) do
    load_positive_int(
      "EVENT_WRITER_OWNERSHIP_RECONCILE_INTERVAL_MS",
      Keyword.get(
        config,
        :ownership_reconcile_interval_ms,
        @default_ownership_reconcile_interval_ms
      ),
      @default_ownership_reconcile_interval_ms
    )
  end

  defp load_ownership_grace_period_ms(config) do
    default = StreamOwnership.default_grace_period_ms()

    load_positive_int(
      "EVENT_WRITER_OWNERSHIP_GRACE_PERIOD_MS",
      Keyword.get(config, :ownership_grace_period_ms, default),
      default
    )
  end

  @doc "How long startup waits for a stream and durable to appear before logging an error."
  @spec startup_wait_bound_ms(t() | nil) :: non_neg_integer()
  def startup_wait_bound_ms(%__MODULE__{startup_wait_bound_ms: bound})
      when is_integer(bound) and bound >= 0, do: bound

  def startup_wait_bound_ms(_config) do
    :serviceradar_core
    |> Application.get_env(ServiceRadar.EventWriter, [])
    |> load_startup_wait_bound_ms()
  end

  defp load_startup_wait_bound_ms(config) when is_list(config) do
    case Keyword.get(config, :startup_wait_bound_ms) do
      bound when is_integer(bound) and bound >= 0 -> bound
      _ -> @default_startup_wait_bound_ms
    end
  end

  defp load_startup_wait_bound_ms(_config), do: @default_startup_wait_bound_ms

  @doc """
  Checks if the EventWriter is enabled.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    :serviceradar_core
    |> Application.get_env(ServiceRadar.EventWriter, [])
    |> Keyword.get(:enabled, false)
    |> enabled_from_env()
  end

  @doc """
  `EVENT_WRITER_ENABLED` as a boolean, or `default` when it is unset.
  """
  @spec enabled_from_env(boolean()) :: boolean()
  def enabled_from_env(default) do
    case System.get_env("EVENT_WRITER_ENABLED") do
      nil -> default
      value -> String.downcase(String.trim(value)) in ["1", "true", "yes", "on"]
    end
  end

  @spec k8s_nodes_stream() :: stream_config()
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
  @spec analytics_predictions_stream() :: stream_config()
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
  @spec analytics_inventory_stream() :: stream_config()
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
  @spec edge_record_stream() :: stream_config()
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
  @spec edge_record_recovery_stream() :: stream_config()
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
  @spec edge_record_audit_stream() :: stream_config()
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
  @spec edge_record_security_quarantine_stream() :: stream_config()
  def edge_record_security_quarantine_stream do
    %{
      name: "EDGE_RECORD_SECURITY_QUARANTINE",
      stream_name: "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK",
      subject: "telemetry.edge-record-security-quarantine.v1.bulk.>",
      allow_stream_fallback: false,
      processor: ServiceRadar.EventWriter.Processors.EdgeRecordQuarantine,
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

  @spec edge_record_dead_letter_stream() :: stream_config()
  def edge_record_dead_letter_stream do
    # Map.merge, not the | update: the quarantine map has no duplicate window,
    # and | raises KeyError on a key the source map does not already hold.
    Map.merge(edge_record_security_quarantine_stream(), %{
      name: "EDGE_RECORD_DLQ",
      stream_name: "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK",
      subject: "telemetry.edge-record-dlq.v1.bulk.>",
      processor: ServiceRadar.EventWriter.Processors.EdgeRecordDeadLetter,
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
  @spec scan_results_stream() :: stream_config()
  def scan_results_stream do
    %{
      name: "SCAN_RESULTS",
      stream_name: "scan_results",
      subject: "scans.results.>",
      processor: ServiceRadar.EventWriter.Processors.AdhocScan,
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
  @spec mtr_results_stream() :: stream_config()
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
  @spec availability_transitions_stream() :: stream_config()
  def availability_transitions_stream do
    %{
      name: "AVAILABILITY_TRANSITIONS",
      stream_name: "events",
      subject: "availability.transitions.>",
      processor: ServiceRadar.EventWriter.Processors.AvailabilityTransitions,
      batch_size: 100,
      batch_timeout: 1_000,
      consumer_max_deliver: 5
    }
  end

  @doc """
  Boomerang RUM beacons published by `log-collector` on `rum.beacons.>`.
  Shares the `events` JetStream stream to preserve tenant stream memory budgets.
  """
  @spec rum_beacons_stream() :: stream_config()
  def rum_beacons_stream do
    %{
      name: "RUM_BEACONS",
      stream_name: "events",
      subject: "rum.beacons.>",
      processor: ServiceRadar.EventWriter.Processors.RumBeacons,
      batch_size: 200,
      batch_timeout: 1_000,
      consumer_max_deliver: 5
    }
  end

  @doc "Agent-relayed webhook records on the ADDON_RECORDS stream owned by Edge.AddonRecordsStream."
  @spec webhook_records_stream() :: stream_config()
  def webhook_records_stream do
    %{
      name: "WEBHOOK_RECORDS",
      stream_name: "ADDON_RECORDS",
      subject: "addons.records.webhook.v1",
      processor: ServiceRadar.EventWriter.Processors.WebhookRecords,
      ensure_stream: false,
      allow_stream_fallback: false,
      batch_size: 10,
      batch_timeout: 500
    }
  end

  @doc "Assessment after-images on the stream owned by the transactional outbox relay."
  @spec exposure_transitions_stream() :: stream_config()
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
  @spec exposure_dimensions_stream() :: stream_config()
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
  @spec mqtt_events_stream() :: stream_config()
  def mqtt_events_stream do
    %{
      name: "MQTT_EVENTS",
      stream_name: "MQTT_EVENTS",
      subject: "mqtt.events.>",
      processor: AxisMqttEvents,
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
  @spec mqtt_events_enabled?() :: boolean()
  def mqtt_events_enabled? do
    Application.get_env(:serviceradar, :nats_mqtt_enabled, false) == true
  end

  @doc """
  Returns the default stream configurations.

  Subjects are unprefixed in single-deployment deployments.
  """
  @spec default_streams() :: [stream_config()]
  def default_streams do
    [
      # The shared `events` stream is owned by the otel log-collector when it
      # runs. Its bounded discard-old fallback shape (SERVICERADAR_JS_EVENTS_
      # FALLBACK_*, 24h) is applied by apply_jetstream_sizes/2 to every consumer
      # of `events`; EventWriter reconciles it only while it holds the claim.
      %{
        name: "EVENTS",
        stream_name: "events",
        subject: "events.>",
        processor: Events,
        batch_size: 100,
        batch_timeout: 1_000
      },
      webhook_records_stream(),
      %{
        name: "PDNS_OCSF",
        stream_name: "events",
        subject: "pdns.ocsf",
        processor: PowerDNS,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "FALCO",
        stream_name: "events",
        subject: "falco.logs",
        processor: ServiceRadar.EventWriter.Processors.FalcoEvents,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "TRIVY",
        stream_name: "trivy_reports",
        subject: "trivy.report.>",
        processor: ServiceRadar.EventWriter.Processors.TrivyReports,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "K8S_INVENTORY",
        stream_name: "k8s_inventory",
        # Must overlap stream subjects from k8s-inventory publisher
        # (inventory.k8s.public_endpoints[+.>] — not the broader inventory.k8s.>).
        subject: "inventory.k8s.public_endpoints",
        processor: ServiceRadar.EventWriter.Processors.K8sPublicEndpoints,
        # Full-cluster snapshots; process one message at a time.
        batch_size: 1,
        batch_timeout: 2_000,
        stream_retention: "limits",
        stream_storage: "file",
        stream_discard: "old",
        stream_max_bytes: 1_073_741_824,
        stream_max_age: 86_400_000_000_000
      },
      k8s_nodes_stream(),
      %{
        name: "OTEL_METRICS",
        stream_name: "events",
        subject: "otel.metrics.>",
        processor: ServiceRadar.EventWriter.Processors.OtelMetrics,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "OTEL_TRACES",
        stream_name: "events",
        subject: "otel.traces.>",
        processor: ServiceRadar.EventWriter.Processors.OtelTraces,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "LOGS",
        stream_name: "events",
        subject: "logs.>",
        processor: ServiceRadar.EventWriter.Processors.Logs,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "METRICS",
        stream_name: "metrics",
        subject: "metrics.>",
        processor: ServiceRadar.EventWriter.Processors.Metrics,
        batch_size: 500,
        batch_timeout: 500,
        stream_retention: "limits",
        stream_storage: "file",
        stream_discard: "old",
        stream_replicas: 3,
        stream_max_bytes: 1_073_741_824,
        stream_max_age: 1_800_000_000_000,
        # fj #3788 REC4: dedup exact redeliveries (consumer_max_deliver: 5) within a
        # 2-minute window, keyed on the Nats-Msg-Id (= ingress_id) the gateway stamps.
        stream_duplicate_window: 120_000_000_000,
        # Sized to fill the 500-msg Broadway batch in a few JetStream round-trips.
        # Was 4 (LOWER than the default 16) on the highest-volume stream, so the
        # producer did ~125 pull round-trips per batch — pure pull-request churn,
        # the dominant cost of EventWriter.Producer at idle-ish load. 64 is bounded
        # by max_ack_pending (256) and the producer's max_buffered overflow guard,
        # so back-pressure is unchanged.
        consumer_pull_batch_size: 64,
        consumer_max_deliver: 5
      },
      scan_results_stream(),
      mtr_results_stream(),
      mqtt_events_stream(),
      availability_transitions_stream(),
      rum_beacons_stream(),
      exposure_transitions_stream(),
      exposure_dimensions_stream(),
      exposure_snapshots_stream(),
      %{
        name: "BMP_CAUSAL",
        stream_name: "events",
        subject: "bmp.events.>",
        processor: AnalyticsSignals,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "ARANCINI_CAUSAL",
        stream_name: "ARANCINI_CAUSAL",
        subject: "arancini.updates.>",
        processor: AnalyticsSignals,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "ARANCINI_PEERS",
        stream_name: "ARANCINI_CAUSAL",
        subject: "arancini.peers.>",
        processor: AnalyticsSignals,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "ARANCINI_ROUTERS",
        stream_name: "ARANCINI_CAUSAL",
        subject: "arancini.routers.>",
        processor: BmpRouterState,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "SIEM_CAUSAL",
        stream_name: "events",
        subject: "siem.events.>",
        processor: AnalyticsSignals,
        batch_size: 100,
        batch_timeout: 1_000
      },
      analytics_predictions_stream(),
      analytics_inventory_stream(),
      edge_record_stream(),
      edge_record_audit_stream(),
      edge_record_security_quarantine_stream(),
      edge_record_dead_letter_stream(),
      edge_record_recovery_stream()
      # Raw flows live in default_flow_streams/0 (dedicated Broadway demand domain).
    ]
  end

  @doc """
  Default stream configurations for the dedicated raw-flow EventWriter pipeline.

  Publishes land on the dedicated JetStream stream `flows` (not shared `events`).
  """
  @spec default_flow_streams() :: [stream_config()]
  def default_flow_streams do
    # No per-stream pull/ack literals — load_flow/0 fills defaults via put_new.
    # The fallback size and the `event-writer` claim come from
    # apply_jetstream_sizes/2; once flow-collector claims `flows`, EventWriter
    # only merges subjects (design D6).
    base = flows_stream_base()

    [
      Map.merge(base, %{name: "SFLOW_RAW", subject: "flows.raw.sflow"}),
      Map.merge(base, %{name: "NETFLOW_RAW", subject: "flows.raw.netflow"})
    ]
  end

  defp flows_stream_base do
    %{
      stream_name: "flows",
      processor: Flows,
      batch_size: 100,
      batch_timeout: 500,
      stream_retention: "limits",
      stream_storage: "file",
      stream_discard: "old",
      stream_max_age: @default_flows_stream_max_age_ns,
      allow_stream_fallback: false
    }
  end

  # Shared source of truth for extension raw-flow subjects (live only:
  # the events-stream residual drains are removed).
  # EVENT_WRITER_FLOW_EXTRA_SUBJECTS is preferred; legacy
  # EVENT_WRITER_FLOW_DRAIN_EXTRA_SUBJECTS is still accepted.
  @doc false
  def extra_flow_subjects do
    primary =
      System.get_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS") ||
        System.get_env("EVENT_WRITER_FLOW_DRAIN_EXTRA_SUBJECTS") ||
        ""

    subjects =
      primary
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    # Whole-token NATS wildcards (`*` / `>`) are stream-ownership filters only —
    # EventWriter requires concrete leaves so consumers do not double-ACK or
    # silently miss live coverage. Fail closed rather than drop them quietly.
    wildcards = Enum.filter(subjects, &nats_filter_overlaps_flow_namespace?/1)

    if wildcards != [] do
      raise ArgumentError,
            "EVENT_WRITER_FLOW_EXTRA_SUBJECTS / EVENT_WRITER_FLOW_DRAIN_EXTRA_SUBJECTS " <>
              "reject NATS wildcard filters that intersect " <>
              "flows.raw.> / flow.host-slice.>: #{inspect(wildcards)}. " <>
              "Use concrete subjects (embedded */> in a token are literals)."
    end

    host_slices =
      Enum.filter(subjects, &String.starts_with?(&1, "flow.host-slice."))

    if host_slices != [] do
      raise ArgumentError,
            "EVENT_WRITER_FLOW_EXTRA_SUBJECTS rejects flow.host-slice.* subjects " <>
              "(host-slice attribution joining is currently unsupported/out of scope; " <>
              "subjects would be stored without a ServiceRadar consumer): #{inspect(host_slices)}"
    end

    subjects
    |> Enum.filter(&exact_raw_flow_subject?/1)
    # Defaults already have dedicated live/drain entries.
    |> Enum.reject(&(&1 in ["flows.raw.netflow", "flows.raw.sflow"]))
    |> Enum.uniq()
  end

  @doc """
  True when subject is a concrete NATS subject under `flows.raw.*` (no whole-token
  wildcards). Embedded `*`/`>` in a token (e.g. `vendor*name`) are literals.
  """
  @spec exact_raw_flow_subject?(String.t()) :: boolean()
  def exact_raw_flow_subject?(subject) when is_binary(subject) do
    String.starts_with?(subject, "flows.raw.") and exact_nats_subject?(subject)
  end

  @doc false
  def exact_nats_subject?(subject) when is_binary(subject) do
    protocol_valid_nats_subject?(subject) and
      subject
      |> String.split(".")
      |> Enum.all?(fn token -> token != "" and token != "*" and token != ">" end)
  end

  @doc false
  def protocol_valid_nats_subject?(subject) when is_binary(subject) do
    subject != "" and
      not String.starts_with?(subject, ".") and
      not String.ends_with?(subject, ".") and
      not String.contains?(subject, "..") and
      not String.contains?(subject, " ") and
      not String.contains?(subject, "\t") and
      not String.contains?(subject, "\r") and
      not String.contains?(subject, "\n")
  end

  @doc false
  def flow_subject_stream_name(subject) when is_binary(subject) do
    # Keep names short: final durable is "#{consumer}-#{downcase name}" and NATS
    # caps consumer names at 255 bytes. Hash disambiguates; readable prefix is budgeted.
    hash =
      :sha256
      |> :crypto.hash(subject)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 8)

    readable =
      subject
      |> String.replace_prefix("flows.raw.", "")
      |> String.upcase()
      |> String.replace(~r/[^A-Z0-9]+/, "_")
      |> String.trim("_")

    # "FLOW_" + readable + "_" + 8-char hash; total stream-name budget ~48 so
    # durable names stay well under the 255-byte JetStream limit.
    max_readable = 24

    readable =
      if byte_size(readable) > max_readable do
        binary_part(readable, 0, max_readable)
      else
        readable
      end

    "FLOW_#{readable}_#{hash}"
  end

  defp extra_live_flow_streams(existing) do
    existing_subjects = MapSet.new(existing, & &1.subject)

    extras =
      extra_flow_subjects()
      |> Enum.reject(&MapSet.member?(existing_subjects, &1))
      |> Enum.map(fn subject ->
        name = flow_subject_stream_name(subject)

        %{
          name: name,
          stream_name: "flows",
          subject: subject,
          processor: Flows,
          batch_size: 100,
          batch_timeout: 500,
          stream_retention: "limits",
          stream_storage: "file",
          stream_discard: "old",
          stream_max_age: @default_flows_stream_max_age_ns,
          allow_stream_fallback: false
        }
      end)

    extras
  end

  @doc false
  def assert_no_canonical_consumer_collisions!(streams, consumer_base)
      when is_list(streams) and is_binary(consumer_base) do
    # Durables are per JetStream stream: entries on different streams may
    # intentionally share durable_source_name so a pre-existing ACK cursor resumes.
    streams
    |> Enum.group_by(&jetstream_stream_name/1)
    |> Enum.each(fn {js_stream, group} ->
      durables =
        Enum.map(group, fn stream ->
          key = Map.get(stream, :durable_source_name) || stream.name
          durable_name(consumer_base, key)
        end)

      # Private functions

      if length(durables) != length(Enum.uniq(durables)) do
        raise ArgumentError,
              "colliding JetStream durable names on stream #{inspect(js_stream)} after canonicalization: #{inspect(durables)}"
      end
    end)

    # Pull inboxes are connection-global (one Gnat per producer).
    pull_keys =
      Enum.map(streams, fn stream ->
        suffix =
          stream.name
          |> String.downcase()
          |> String.replace(~r/[^a-z0-9]+/, "_")
          |> String.trim("_")

        "#{consumer_base}.#{suffix}"
      end)

    if length(pull_keys) != length(Enum.uniq(pull_keys)) do
      raise ArgumentError,
            "colliding pull inbox keys after canonicalization: #{inspect(pull_keys)}"
    end

    :ok
  end

  defp put_flow_tuning(stream, key, value, true = _override?), do: Map.put(stream, key, value)
  defp put_flow_tuning(stream, key, value, false), do: Map.put_new(stream, key, value)

  # Returns {value, override?} where override? is true when env is set OR the
  # application config keyword explicitly contains the key. Runtime must not
  # always inject default 64/1024 or those look like explicit overrides.
  defp load_flow_int(env_name, config, app_key, default)
       when is_binary(env_name) and is_atom(app_key) do
    case System.get_env(env_name) do
      nil ->
        case Keyword.fetch(config, app_key) do
          {:ok, app_value} ->
            # Explicit app key — but treat release defaults as non-override when
            # they equal the hard-coded default AND no env is set. Operators who
            # set the same value explicitly still get override behavior only when
            # the key was intentionally different; for true "always override"
            # they set the env. Here: only mark override when app value differs
            # from the module default OR when a dedicated origin marker is set.
            # Simpler contract: env wins; app key only overrides when present AND
            # we use put for app-only when env absent — still overwrites custom
            # streams. Review wants: omit app keys when env absent.
            # So app key present => override (runtime must omit defaults).
            {sanitize_non_neg_int(app_value, default), true}

          :error ->
            {sanitize_non_neg_int(default, default), false}
        end

      value ->
        case Integer.parse(value) do
          {int, _} -> {sanitize_non_neg_int(int, default), true}
          :error -> {sanitize_non_neg_int(default, default), false}
        end
    end
  end

  @doc false
  @spec build_nats_config(keyword() | map(), keyword()) :: nats_config()
  def build_nats_config(nats_config, opts \\ [])
      when is_list(nats_config) or is_map(nats_config) do
    url_env = Keyword.get(opts, :url_env, "EVENT_WRITER_NATS_URL")
    creds_file_env = Keyword.get(opts, :creds_file_env, "EVENT_WRITER_NATS_CREDS_FILE")

    # Check for NATS URL environment variable
    {host, port} = parse_nats_url(url_env)

    creds_file =
      normalize(System.get_env(creds_file_env)) ||
        nats_config |> config_get(:creds_file) |> resolve_value() |> normalize()

    jwt = nats_config |> config_get(:jwt) |> resolve_value() |> normalize()
    nkey_seed = nats_config |> config_get(:nkey_seed) |> resolve_value() |> normalize()
    {jwt, nkey_seed} = load_creds(creds_file, jwt, nkey_seed)

    %{
      host: host || config_get(nats_config, :host, "localhost"),
      port: port || config_get(nats_config, :port, 4222),
      user: resolve_value(config_get(nats_config, :user)),
      password: resolve_value(config_get(nats_config, :password)),
      tls: config_get(nats_config, :tls, false),
      creds_file: creds_file,
      jwt: jwt,
      nkey_seed: nkey_seed
    }
  end

  defp load_nats_config(config) do
    config
    |> Keyword.get(:nats, [])
    |> build_nats_config()
  end

  defp parse_nats_url(env_name) do
    case System.get_env(env_name) do
      nil ->
        {nil, nil}

      url ->
        uri = URI.parse(url)
        {uri.host, uri.port}
    end
  end

  defp load_batch_size(config) do
    case System.get_env("EVENT_WRITER_BATCH_SIZE") do
      nil -> Keyword.get(config, :batch_size, @default_batch_size)
      value -> String.to_integer(value)
    end
  end

  defp load_batch_timeout(config) do
    case System.get_env("EVENT_WRITER_BATCH_TIMEOUT") do
      nil -> Keyword.get(config, :batch_timeout, @default_batch_timeout)
      value -> String.to_integer(value)
    end
  end

  defp load_consumer_name(config) do
    case System.get_env("EVENT_WRITER_CONSUMER_NAME") do
      nil -> Keyword.get(config, :consumer_name, @default_consumer_name)
      value -> value
    end
  end

  defp load_max_ack_pending(config) do
    load_positive_int(
      "EVENT_WRITER_MAX_ACK_PENDING",
      Keyword.get(config, :max_ack_pending, @default_max_ack_pending),
      @default_max_ack_pending
    )
  end

  defp load_consumer_pull_batch_size(config) do
    load_positive_int(
      "EVENT_WRITER_CONSUMER_PULL_BATCH_SIZE",
      Keyword.get(config, :consumer_pull_batch_size, @default_consumer_pull_batch_size),
      @default_consumer_pull_batch_size
    )
  end

  defp load_consumer_lag_poll_interval_ms(config) do
    load_positive_int(
      "EVENT_WRITER_CONSUMER_LAG_POLL_INTERVAL_MS",
      Keyword.get(
        config,
        :consumer_lag_poll_interval_ms,
        @default_consumer_lag_poll_interval_ms
      ),
      @default_consumer_lag_poll_interval_ms
    )
  end

  defp load_processor_concurrency(config) do
    load_positive_int(
      "EVENT_WRITER_PROCESSOR_CONCURRENCY",
      Keyword.get(config, :processor_concurrency, @default_processor_concurrency),
      @default_processor_concurrency
    )
  end

  defp load_ack_wait_ns(config) do
    # Accept seconds via env for ergonomics; store nanoseconds internally.
    case System.get_env("EVENT_WRITER_ACK_WAIT_SECONDS") do
      nil ->
        sanitize_positive_int(
          Keyword.get(config, :ack_wait_ns, @default_ack_wait_ns),
          @default_ack_wait_ns
        )

      value ->
        case Integer.parse(value) do
          {seconds, _} when seconds > 0 -> seconds * 1_000_000_000
          _ -> @default_ack_wait_ns
        end
    end
  end

  defp load_max_deliver(config) do
    load_positive_int(
      "EVENT_WRITER_MAX_DELIVER",
      Keyword.get(config, :max_deliver, @default_max_deliver),
      @default_max_deliver
    )
  end

  defp load_positive_int(env_name, configured, default) do
    case System.get_env(env_name) do
      nil ->
        sanitize_positive_int(configured, default)

      value ->
        case Integer.parse(value) do
          {parsed, _} when parsed > 0 -> parsed
          _ -> default
        end
    end
  end

  defp sanitize_positive_int(value, _default) when is_integer(value) and value > 0, do: value
  defp sanitize_positive_int(_value, default), do: default

  defp load_streams(config) do
    streams =
      case Keyword.get(config, :streams) do
        nil -> default_streams()
        streams when is_list(streams) -> streams
      end

    # Apply the same subject guards as EXTRA env so custom :streams cannot
    # reintroduce wildcards or host-slice no-op consumers.
    Enum.each(streams, &assert_valid_event_writer_stream_subject!/1)
    streams
  end

  defp tune_events_consumer(%{name: "EVENTS"} = stream) do
    overrides = [
      consumer_pull_batch_size: "EVENT_WRITER_EVENTS_PULL_BATCH_SIZE",
      consumer_max_ack_pending: "EVENT_WRITER_EVENTS_MAX_ACK_PENDING"
    ]

    Enum.reduce(overrides, stream, fn {key, env}, acc ->
      case load_positive_int(env, nil, nil) do
        nil -> acc
        size -> Map.put(acc, key, size)
      end
    end)
  end

  defp tune_events_consumer(stream), do: stream

  defp load_non_flow_streams(config) do
    config
    |> load_streams()
    |> Enum.reject(&flow_stream?/1)
    |> Enum.reject(
      &(Map.get(&1, :name) in ["EXPOSURE_TRANSITIONS", "EXPOSURE_DIMENSIONS", "EXPOSURE_RECOVERY"] and
          not ServiceRadar.Analytics.StarRocks.Destination.enabled?())
    )
    |> Enum.reject(&(Map.get(&1, :name) == "MQTT_EVENTS" and not mqtt_events_enabled?()))
  end

  defp load_flow_streams(config) do
    base =
      case Keyword.get(config, :flow_streams) do
        streams when is_list(streams) and streams != [] ->
          streams

        _ ->
          from_main =
            config
            |> load_streams()
            |> Enum.filter(&flow_stream?/1)

          if from_main == [], do: default_flow_streams(), else: from_main
      end

    Enum.each(base, &assert_valid_flow_pipeline_subject!/1)
    base ++ extra_live_flow_streams(base) ++ [attribution_observations_stream()]
  end

  # Flow process attribution observations share the flow demand domain and the
  # `flows` stream with raw flows (openspec move-flow-attribution-to-starrocks,
  # Decision 1) but are loaded by their own processor.
  defp attribution_observations_stream do
    Map.merge(flows_stream_base(), %{
      name: "FLOW_ATTRIBUTION_OBSERVATIONS",
      subject: @attribution_observations_subject,
      processor: ServiceRadar.EventWriter.Processors.FlowAttributionObservations
    })
  end

  @doc false
  def assert_valid_event_writer_stream_subject!(stream) when is_map(stream) do
    subject = Map.get(stream, :subject) || Map.get(stream, "subject")

    cond do
      not is_binary(subject) or subject == "" ->
        :ok

      # Concrete flows.raw leaves are the only allowed EventWriter flow filters.
      exact_raw_flow_subject?(subject) ->
        :ok

      String.starts_with?(subject, "flow.host-slice.") ->
        raise ArgumentError,
              "EventWriter stream config rejects flow.host-slice.* subjects " <>
                "(host-slice attribution joining is currently unsupported/out of scope): #{inspect(subject)}"

      # Reject any NATS filter that intersects flows.raw.> or flow.host-slice.>
      # (symbolic intersection, not finite probe leaves).
      nats_filter_overlaps_flow_namespace?(subject) ->
        raise ArgumentError,
              "EventWriter stream config rejects filter #{inspect(subject)} that intersects " <>
                "flows.raw.> / flow.host-slice.> (would double-consume with NETFLOW/SFLOW leaves)"

      true ->
        :ok
    end
  end

  @doc false
  def assert_valid_flow_pipeline_subject!(stream) when is_map(stream) do
    assert_valid_event_writer_stream_subject!(stream)
    subject = Map.get(stream, :subject) || Map.get(stream, "subject")

    if is_binary(subject) and subject != "" and not exact_raw_flow_subject?(subject) do
      raise ArgumentError,
            "flow EventWriter pipeline only accepts concrete flows.raw.* subjects, got: #{inspect(subject)}"
    end

    :ok
  end

  @doc """
  True when a NATS **wildcard** filter intersects `flows.raw.>` or
  `flow.host-slice.>` (token language: `*` one token, `>` rest).
  Concrete leaves return false.
  """
  @spec nats_filter_overlaps_flow_namespace?(String.t()) :: boolean()
  def nats_filter_overlaps_flow_namespace?(filter) when is_binary(filter) do
    if exact_nats_subject?(filter) do
      false
    else
      nats_filters_intersect?(filter, "flows.raw.>") or
        nats_filters_intersect?(filter, "flow.host-slice.>")
    end
  end

  @doc false
  def nats_filters_intersect?(a, b) when is_binary(a) and is_binary(b) do
    filter_tokens_intersect?(String.split(a, "."), String.split(b, "."))
  end

  @doc false
  def nats_filter_covers?(broader, narrower) when is_binary(broader) and is_binary(narrower) do
    if broader == narrower do
      true
    else
      pattern_covers_tokens?(String.split(broader, "."), String.split(narrower, "."))
    end
  end

  defp filter_tokens_intersect?([], []), do: true
  defp filter_tokens_intersect?([], _), do: false
  defp filter_tokens_intersect?(_, []), do: false

  defp filter_tokens_intersect?([">"], b) when b != [], do: true
  defp filter_tokens_intersect?(a, [">"]) when a != [], do: true
  defp filter_tokens_intersect?([">" | _], _), do: false
  defp filter_tokens_intersect?(_, [">" | _]), do: false

  defp filter_tokens_intersect?(["*" | at], [_ | bt]), do: filter_tokens_intersect?(at, bt)
  defp filter_tokens_intersect?([_ | at], ["*" | bt]), do: filter_tokens_intersect?(at, bt)

  defp filter_tokens_intersect?([la | at], [lb | bt]) when la == lb,
    do: filter_tokens_intersect?(at, bt)

  defp filter_tokens_intersect?(_, _), do: false

  defp pattern_covers_tokens?(broader, narrower) do
    do_pattern_covers(broader, narrower)
  end

  defp do_pattern_covers([">"], narrower) when narrower != [], do: true
  defp do_pattern_covers([">"], []), do: false
  defp do_pattern_covers([], []), do: true
  defp do_pattern_covers([], _), do: false
  defp do_pattern_covers(_, []), do: false

  defp do_pattern_covers(["*" | bt], [nt | ntrest]) do
    if nt in ["*", ">"] do
      false
    else
      do_pattern_covers(bt, ntrest)
    end
  end

  defp do_pattern_covers([lit | bt], [nt | ntrest]) do
    cond do
      nt in ["*", ">"] -> false
      lit == nt -> do_pattern_covers(bt, ntrest)
      true -> false
    end
  end

  defp sanitize_non_neg_int(value, _default) when is_integer(value) and value >= 0, do: value

  defp sanitize_non_neg_int(_value, default) when is_integer(default) and default >= 0,
    do: default

  defp sanitize_non_neg_int(_value, _default), do: 0

  defp config_get(config, key, default \\ nil)

  defp config_get(config, key, default) when is_list(config) do
    Keyword.get(config, key, default)
  end

  defp config_get(config, key, default) when is_map(config) do
    Map.get(config, key, Map.get(config, to_string(key), default))
  end

  defp load_creds(nil, jwt, nkey_seed), do: {jwt, nkey_seed}
  defp load_creds("", jwt, nkey_seed), do: {jwt, nkey_seed}

  defp load_creds(creds_file, _jwt, _nkey_seed) do
    case ServiceRadar.NATS.Creds.read(creds_file) do
      {:ok, creds} ->
        {creds.jwt, creds.nkey_seed}

      {:error, reason} ->
        raise ArgumentError,
              "EventWriter NATS creds file #{creds_file} is unusable: #{inspect(reason)}"
    end
  end

  defp resolve_value({:system, env_var}), do: System.get_env(env_var)
  defp resolve_value(value), do: value

  defp normalize(nil), do: nil

  defp normalize(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize(value), do: value
end
