defmodule ServiceRadar.EventWriter.Config do
  @moduledoc """
  Configuration management for the EventWriter.

  Loads configuration from application environment and environment variables,
  with support for multi-stream configurations.

  ## Configuration

  Example application configuration:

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
        batch_timeout: 1000

  Omit `:streams` to use `default_streams/0`. See that list for which
  streams have an in-process Elixir processor. The runtime entry points select
  their profiles through `ServiceRadar.EventWriter.Config.Subscriptions.runtime_streams/1`.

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

  alias ServiceRadar.EventWriter.Config.Flows
  alias ServiceRadar.EventWriter.Config.Options
  alias ServiceRadar.EventWriter.Config.Sizing
  alias ServiceRadar.EventWriter.Config.Streams
  alias ServiceRadar.EventWriter.Config.Subscriptions
  alias ServiceRadar.EventWriter.Config.Validation

  # Flow pipeline long-poll window (2s). Zero disables expires (legacy no_wait).
  @default_flow_pull_expires_ns 2_000_000_000
  @default_flow_pull_batch_size 64
  @default_flow_max_ack_pending 1024

  # See coordinator_stream?/1 for why each stays on the coordinator.
  @coordinator_streams ~w(ANALYTICS_PREDICTIONS BMP_CAUSAL ARANCINI_CAUSAL ARANCINI_PEERS ARANCINI_ROUTERS SIEM_CAUSAL K8S_INVENTORY TRIVY)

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
          optional(:processor) => module() | nil,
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
    consumer_name = Options.load_consumer_name(config)

    streams =
      config
      |> Subscriptions.load_non_flow_streams()
      |> Enum.map(&Subscriptions.tune_events_consumer/1)
      |> Sizing.apply_jetstream_sizes(Sizing.load_jetstream_sizes(config))

    # Non-flow streams must also fail closed on durable/inbox collisions after
    # canonicalization (long EVENT_WRITER_CONSUMER_NAME prefixes included).
    Validation.assert_no_canonical_consumer_collisions!(streams, consumer_name)
    Validation.assert_recovery_stream!(streams)
    Validation.assert_edge_record_stream!(streams)

    %__MODULE__{
      enabled: enabled?(),
      nats: Options.load_nats_config(config),
      batch_size: Options.load_batch_size(config),
      batch_timeout: Options.load_batch_timeout(config),
      consumer_name: consumer_name,
      producer_name: Keyword.get(config, :producer_name),
      streams: streams,
      consumer_pull_batch_size: Options.load_consumer_pull_batch_size(config),
      max_ack_pending: Options.load_max_ack_pending(config),
      processor_concurrency: Options.load_processor_concurrency(config),
      ack_wait_ns: Options.load_ack_wait_ns(config),
      max_deliver: Options.load_max_deliver(config),
      consumer_lag_poll_interval_ms: Options.load_consumer_lag_poll_interval_ms(config),
      # Non-flow pipelines keep the legacy no_wait + timer path (pull_expires_ns nil/0).
      pull_expires_ns: 0,
      ownership_reconcile_interval_ms: Options.load_ownership_reconcile_interval_ms(config),
      ownership_grace_period_ms: Options.load_ownership_grace_period_ms(config),
      startup_wait_bound_ms: Options.load_startup_wait_bound_ms(config),
      workers: worker_count(),
      retired_consumers: Validation.retired_consumers_for(consumer_name)
    }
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
      Flows.load_flow_int(
        "EVENT_WRITER_FLOW_CONSUMER_PULL_BATCH_SIZE",
        config,
        :flow_consumer_pull_batch_size,
        @default_flow_pull_batch_size
      )

    {max_ack, max_ack_override?} =
      Flows.load_flow_int(
        "EVENT_WRITER_FLOW_MAX_ACK_PENDING",
        config,
        :flow_max_ack_pending,
        @default_flow_max_ack_pending
      )

    {pull_expires, _pull_expires_override?} =
      Flows.load_flow_int(
        "EVENT_WRITER_FLOW_PULL_EXPIRES_NS",
        config,
        :flow_pull_expires_ns,
        @default_flow_pull_expires_ns
      )

    # Precedence: env/top-level override > explicit per-stream > default.
    # put_new only when no explicit env/top-level override is present.
    streams =
      config
      |> Subscriptions.load_flow_streams()
      |> Enum.map(fn stream ->
        stream
        |> Flows.put_flow_tuning(:consumer_pull_batch_size, pull_batch, pull_batch_override?)
        |> Flows.put_flow_tuning(:consumer_max_ack_pending, max_ack, max_ack_override?)
      end)
      |> Sizing.apply_jetstream_sizes(Sizing.load_jetstream_sizes(config))

    # Fail closed if two stream configs collapse to one durable/inbox after
    # durable_name/2 / pull-subject canonicalization.
    Validation.assert_no_canonical_consumer_collisions!(streams, base.consumer_name)

    %{
      base
      | streams: streams,
        consumer_pull_batch_size: pull_batch,
        max_ack_pending: max_ack,
        pull_expires_ns: pull_expires
    }
  end

  @spec flow_stream?(stream_config() | map()) :: boolean()
  defdelegate flow_stream?(stream), to: Flows

  @spec flows_stream_consumer?(stream_config() | map()) :: boolean()
  defdelegate flows_stream_consumer?(stream), to: Flows

  @spec jetstream_stream_name(stream_config() | map()) :: String.t()
  defdelegate jetstream_stream_name(stream), to: Sizing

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

  @spec default_max_ack_pending() :: pos_integer()
  defdelegate default_max_ack_pending(), to: Options

  @spec default_consumer_pull_batch_size() :: pos_integer()
  defdelegate default_consumer_pull_batch_size(), to: Options

  @spec default_consumer_lag_poll_interval_ms() :: pos_integer()
  defdelegate default_consumer_lag_poll_interval_ms(), to: Options

  defdelegate durable_name(base, stream_name), to: Sizing

  @spec default_processor_concurrency() :: pos_integer()
  defdelegate default_processor_concurrency(), to: Options

  @spec default_ack_wait_ns() :: pos_integer()
  defdelegate default_ack_wait_ns(), to: Options

  @spec ack_wait_ms() :: pos_integer()
  defdelegate ack_wait_ms(), to: Options

  @spec default_max_deliver() :: pos_integer()
  defdelegate default_max_deliver(), to: Options

  @spec default_ownership_reconcile_interval_ms() :: pos_integer()
  defdelegate default_ownership_reconcile_interval_ms(), to: Options

  @spec jetstream_env_name(String.t(), String.t()) :: String.t()
  defdelegate jetstream_env_name(stream_name, suffix), to: Sizing

  @spec default_jetstream_sizes() :: jetstream_sizes()
  defdelegate default_jetstream_sizes(), to: Sizing

  @spec jetstream_sizes_from_env!((String.t() -> String.t() | nil)) :: jetstream_sizes()
  defdelegate jetstream_sizes_from_env!(get_env \\ &System.get_env/1), to: Sizing

  @spec apply_jetstream_sizes([stream_config()], jetstream_sizes()) :: [stream_config()]
  defdelegate apply_jetstream_sizes(streams, sizes), to: Sizing

  @doc "How long startup waits for a stream and durable to appear before logging an error."
  @spec startup_wait_bound_ms(t() | nil) :: non_neg_integer()
  def startup_wait_bound_ms(%__MODULE__{startup_wait_bound_ms: bound})
      when is_integer(bound) and bound >= 0, do: bound

  def startup_wait_bound_ms(_config) do
    :serviceradar_core
    |> Application.get_env(ServiceRadar.EventWriter, [])
    |> Options.load_startup_wait_bound_ms()
  end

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
  defdelegate k8s_nodes_stream(), to: Streams

  @spec analytics_predictions_stream() :: stream_config()
  defdelegate analytics_predictions_stream(), to: Streams

  @spec analytics_inventory_stream() :: stream_config()
  defdelegate analytics_inventory_stream(), to: Streams

  @spec edge_record_stream() :: stream_config()
  defdelegate edge_record_stream(), to: Streams

  @spec edge_record_recovery_stream() :: stream_config()
  defdelegate edge_record_recovery_stream(), to: Streams

  @spec edge_record_audit_stream() :: stream_config()
  defdelegate edge_record_audit_stream(), to: Streams

  @spec edge_record_security_quarantine_stream() :: stream_config()
  defdelegate edge_record_security_quarantine_stream(), to: Streams

  @spec edge_record_dead_letter_stream() :: stream_config()
  defdelegate edge_record_dead_letter_stream(), to: Streams

  @spec scan_results_stream() :: stream_config()
  defdelegate scan_results_stream(), to: Streams

  @spec mtr_results_stream() :: stream_config()
  defdelegate mtr_results_stream(), to: Streams

  @spec availability_transitions_stream() :: stream_config()
  defdelegate availability_transitions_stream(), to: Streams

  @spec rum_beacons_stream() :: stream_config()
  defdelegate rum_beacons_stream(), to: Streams

  @spec exposure_transitions_stream() :: stream_config()
  defdelegate exposure_transitions_stream(), to: Streams

  @spec exposure_dimensions_stream() :: stream_config()
  defdelegate exposure_dimensions_stream(), to: Streams

  defdelegate exposure_snapshots_stream(), to: Streams

  @spec mqtt_events_stream() :: stream_config()
  defdelegate mqtt_events_stream(), to: Streams

  @spec mqtt_events_enabled?() :: boolean()
  defdelegate mqtt_events_enabled?(), to: Streams

  @doc "Returns the default stream configurations with unprefixed subjects."
  @spec default_streams() :: [stream_config()]
  defdelegate default_streams(), to: Subscriptions

  @spec default_flow_streams() :: [stream_config()]
  defdelegate default_flow_streams(), to: Flows

  defdelegate extra_flow_subjects(), to: Flows

  @spec exact_raw_flow_subject?(String.t()) :: boolean()
  defdelegate exact_raw_flow_subject?(subject), to: Flows

  defdelegate exact_nats_subject?(subject), to: Flows

  defdelegate protocol_valid_nats_subject?(subject), to: Flows

  defdelegate flow_subject_stream_name(subject), to: Flows

  defdelegate assert_no_canonical_consumer_collisions!(streams, consumer_base), to: Validation

  @spec build_nats_config(keyword() | map(), keyword()) :: nats_config()
  defdelegate build_nats_config(nats_config, opts \\ []), to: Options

  defdelegate assert_valid_event_writer_stream_subject!(stream), to: Validation

  defdelegate assert_valid_flow_pipeline_subject!(stream), to: Validation

  @spec nats_filter_overlaps_flow_namespace?(String.t()) :: boolean()
  defdelegate nats_filter_overlaps_flow_namespace?(filter), to: Flows

  defdelegate nats_filters_intersect?(a, b), to: Flows

  defdelegate nats_filter_covers?(broader, narrower), to: Flows
end
