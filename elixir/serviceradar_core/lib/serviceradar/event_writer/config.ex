defmodule ServiceRadar.EventWriter.Config do
  @moduledoc """
  Core's JetStream declarations and consumer sizing for the Rust telemetry writer.

  Core provisions streams, reconciles ownership and reports lag. These settings
  do not start an Elixir ingestion pipeline.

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
        ]

  Omit `:streams` to use `default_streams/0`. The runtime entry points select
  their profiles through `ServiceRadar.EventWriter.Config.Subscriptions.runtime_streams/1`.

  ## Environment Variables

  - `EVENT_WRITER_ENABLED` - Enable Core stream management (default: false)
  - `EVENT_WRITER_NATS_URL` - NATS connection URL (e.g., nats://localhost:4222)
  - `EVENT_WRITER_NATS_CREDS_FILE` - Path to NATS .creds file (JWT auth)
  - `EVENT_WRITER_CONSUMER_LAG_POLL_INTERVAL_MS` - JetStream consumer lag poll interval (default: 30000)
  - `EVENT_WRITER_OWNERSHIP_RECONCILE_INTERVAL_MS` - stream ownership reconcile tick (default: 300000)
  - `EVENT_WRITER_OWNERSHIP_GRACE_PERIOD_MS` - how long a stream with no `serviceradar.owner`
    claim stays unclaimed before Core claims it (default: 900000)
  - `EVENT_WRITER_WORKERS` - replica count used to size shared durables (default: 1)
  - `SERVICERADAR_JS_<STREAM>_MAX_BYTES`, `SERVICERADAR_JS_<STREAM>_FALLBACK_MAX_BYTES` and
    `_FALLBACK_REPLICAS` - JetStream stream sizes, see `jetstream_sizes_from_env!/1`
  """

  alias ServiceRadar.EventWriter.Config.Flows
  alias ServiceRadar.EventWriter.Config.Options
  alias ServiceRadar.EventWriter.Config.Sizing
  alias ServiceRadar.EventWriter.Config.Streams
  alias ServiceRadar.EventWriter.Config.Subscriptions
  alias ServiceRadar.EventWriter.Config.Validation

  @default_flow_max_ack_pending 1024

  @coordinator_streams ~w(ANALYTICS_PREDICTIONS ARANCINI_CAUSAL ARANCINI_PEERS ARANCINI_ROUTERS SIEM_CAUSAL K8S_INVENTORY TRIVY)

  defstruct [
    :enabled,
    :nats,
    :consumer_name,
    :streams,
    :max_ack_pending,
    :ack_wait_ns,
    :consumer_lag_poll_interval_ms,
    :ownership_reconcile_interval_ms,
    :ownership_grace_period_ms,
    workers: 1,
    retired_consumers: []
  ]

  @type t :: %__MODULE__{
          enabled: boolean(),
          nats: nats_config(),
          consumer_name: String.t(),
          streams: [stream_config()],
          max_ack_pending: pos_integer(),
          ack_wait_ns: pos_integer(),
          consumer_lag_poll_interval_ms: pos_integer(),
          ownership_reconcile_interval_ms: pos_integer() | nil,
          ownership_grace_period_ms: non_neg_integer() | nil,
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
          optional(:stream_name) => String.t() | nil,
          optional(:stream_retention) => String.t() | nil,
          optional(:stream_storage) => String.t() | nil,
          optional(:stream_discard) => String.t() | nil,
          optional(:stream_replicas) => pos_integer() | nil,
          optional(:stream_max_bytes) => pos_integer() | nil,
          optional(:stream_max_age) => non_neg_integer() | nil,
          optional(:stream_duplicate_window) => pos_integer() | nil,
          optional(:dead_letter_after_deliveries) => pos_integer() | nil,
          optional(:consumer_max_ack_pending) => pos_integer() | nil,
          optional(:consumer_ack_wait_ns) => pos_integer() | nil,
          optional(:consumer_deliver_policy) => atom() | nil,
          optional(:consumer_inactive_threshold) => non_neg_integer() | nil,
          optional(:allow_stream_fallback) => boolean() | nil,
          optional(:reconcile_stream_shape) => boolean() | nil,
          optional(:stream_owner_claim) => String.t() | nil
        }

  @typedoc """
  JetStream sizes for the streams Core creates: `max_bytes` and optional
  `replicas` for the streams only Core creates, and the fallback size and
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
  Loads the stream configuration from the application environment.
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
      consumer_name: consumer_name,
      streams: streams,
      max_ack_pending: Options.load_max_ack_pending(config),
      ack_wait_ns: Options.load_ack_wait_ns(config),
      consumer_lag_poll_interval_ms: Options.load_consumer_lag_poll_interval_ms(config),
      ownership_reconcile_interval_ms: Options.load_ownership_reconcile_interval_ms(config),
      ownership_grace_period_ms: Options.load_ownership_grace_period_ms(config),
      workers: worker_count(),
      retired_consumers: Validation.retired_consumers_for(consumer_name)
    }
  end

  @doc """
  Configured replica count for sizing shared consumer limits.
  """
  @spec worker_count() :: pos_integer()
  def worker_count do
    case Integer.parse(System.get_env("EVENT_WRITER_WORKERS", "")) do
      {count, ""} when count > 0 -> count
      _ -> 1
    end
  end

  @doc """
  Whether Core budgets one durable for this stream across all replicas.
  The Rust writer manages ordered consumption and leases. This classification
  is used to size the consumer, independently of the worker that owns it.
  """
  @spec coordinator_stream?(map()) :: boolean()
  def coordinator_stream?(stream) when is_map(stream),
    do: Map.get(stream, :name) in @coordinator_streams

  @doc """
  Number of consumers to budget for a stream when sizing its durable.
  """
  @spec consumers_per_durable(t(), map()) :: pos_integer()
  def consumers_per_durable(%__MODULE__{} = config, stream) do
    if coordinator_stream?(stream), do: 1, else: max(config.workers || 1, 1)
  end

  @doc """
  Loads the raw flow declarations and JetStream acknowledgement limits.
  """
  @spec load_flow() :: t()
  def load_flow do
    config = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])
    base = load()

    # A configured limit applies to every flow durable. Without an override,
    # preserve a stream-specific limit before falling back to the flow default.
    override =
      Options.load_positive_int(
        "EVENT_WRITER_FLOW_MAX_ACK_PENDING",
        Keyword.get(config, :flow_max_ack_pending),
        nil
      )

    streams =
      config
      |> Subscriptions.load_flow_streams()
      |> Enum.map(fn stream ->
        limit = override || stream[:consumer_max_ack_pending] || @default_flow_max_ack_pending
        Map.put(stream, :consumer_max_ack_pending, limit)
      end)
      |> Sizing.apply_jetstream_sizes(Sizing.load_jetstream_sizes(config))

    Validation.assert_no_canonical_consumer_collisions!(streams, base.consumer_name)
    %{base | streams: streams, max_ack_pending: override || @default_flow_max_ack_pending}
  end

  @spec flow_stream?(stream_config() | map()) :: boolean()
  defdelegate flow_stream?(stream), to: Flows

  @spec flows_stream_consumer?(stream_config() | map()) :: boolean()
  defdelegate flows_stream_consumer?(stream), to: Flows

  @spec jetstream_stream_name(stream_config() | map()) :: String.t()
  defdelegate jetstream_stream_name(stream), to: Sizing

  @doc """
  Default max_ack_pending for raw flow consumers.
  """
  @spec default_flow_max_ack_pending() :: pos_integer()
  def default_flow_max_ack_pending, do: @default_flow_max_ack_pending

  @spec default_max_ack_pending() :: pos_integer()
  defdelegate default_max_ack_pending(), to: Options

  @spec default_consumer_lag_poll_interval_ms() :: pos_integer()
  defdelegate default_consumer_lag_poll_interval_ms(), to: Options

  defdelegate durable_name(base, stream_name), to: Sizing

  @spec default_ack_wait_ns() :: pos_integer()
  defdelegate default_ack_wait_ns(), to: Options

  @spec ack_wait_ms() :: pos_integer()
  defdelegate ack_wait_ms(), to: Options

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

  @doc """
  Checks the Core stream management flag.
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
