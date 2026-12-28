defmodule ServiceRadar.TelemetryWriter.StateStreamSpec do
  @moduledoc """
  Stream and durable-consumer specifications for `STATE_V1` and
  `TELEMETRY_DLQ_V1` (add-rust-telemetry-writer task 6.2).

  Family tokens match `StateFamily::subject_token` in
  `rust/telemetry-proto/src/writer/mod.rs` and block tokens match
  `partition::state_input_subject` (`b{:03}`), so core's consumer reconciler
  and the Rust writer agree on every `state.v1.<family>.b<block>` subject.
  """

  alias ServiceRadar.TelemetryWriter.OtlpLogSubjects

  @health_stream "TELEMETRY_WRITER_HEALTH"
  @health_filter "serviceradar.telemetry_writer.health.>"
  @state_stream_name "STATE_V1"
  @dlq_stream_name "TELEMETRY_DLQ_V1"
  @snmp_traps_stream_name "SNMP_TRAPS"
  @alert_candidates_stream_name "ALERT_CANDIDATES_V1_S0"
  @state_subject_prefix "state.v1"
  @dlq_subject_filter "telemetry.dlq.v1.>"
  @snmp_traps_subject_prefix "traps.snmp.v1"
  @alert_candidates_subject_filter "alerts.candidates.v1.>"
  @snmp_traps_durable_prefix "serviceradar-event-writer-snmp-traps"
  @block_count 128
  @ordered_shard_count 16
  @ordered_blocks_per_shard div(@block_count, @ordered_shard_count)
  @max_filter_subjects 64

  @gib 1_073_741_824

  # Profile code defaults used when CNPG `state_stream_max_bytes` is unset.
  @profile_max_bytes %{
    compact: 268_435_456,
    standard: @gib,
    high_scale: 8 * @gib
  }

  @profile_dlq_max_bytes %{
    compact: 134_217_728,
    standard: 536_870_912,
    high_scale: 4 * @gib
  }

  @profile_candidates_max_bytes %{
    compact: 67_108_864,
    standard: 268_435_456,
    high_scale: 2 * @gib
  }

  @profile_replicas %{
    compact: 1,
    standard: 3,
    high_scale: 3
  }

  @families [
    {1, "service_catalog", :shared, 10, :service_catalog_observation},
    {2, "promotion_alert", :shared, 11, :promotion_alert_request},
    {3, "device_snmp_fact", :shared, 12, :device_snmp_fact},
    {4, "interface_host_observation", :shared, 13, :interface_host_observation},
    {5, "trace_summary_refresh", :shared, 14, :trace_summary_refresh_request},
    {6, "netflow_interface_cache", :shared, 15, :netflow_interface_cache_entry},
    {7, "bgp_routing_observation", :shared, 16, :bgp_routing_observation},
    {8, "mtr_path_observation", :shared, 17, :mtr_path_observation},
    {9, "adhoc_scan_result", :shared, 18, :adhoc_scan_result},
    {10, "exposure_delivery", :shared, 19, :exposure_delivery_input},
    {11, "trivy_report", :leased_block, 20, :trivy_report_input},
    {12, "k8s_node_snapshot", :shared, 21, :k8s_node_snapshot_input},
    {13, "k8s_public_endpoints", :leased_block, 22, :k8s_public_endpoints_input},
    {14, "bmp_router_state", :leased_block, 23, :bmp_router_state_input},
    {15, "bmp_peer_session", :leased_block, 24, :bmp_peer_session_input},
    {16, "analytics_prediction", :leased_block, 25, :analytics_prediction_input},
    {17, "analytics_inventory", :leased_block, 26, :analytics_inventory_input},
    {18, "edge_record_ledger", :shared, 27, :edge_record_ledger_input}
  ]

  @leased_families for {_, token, :leased_block, _, _} <- @families, do: token
  @shared_families for {_, token, :shared, _, _} <- @families, do: token
  @enum_to_token Map.new(@families, fn {enum, token, _, _, _} -> {enum, token} end)
  @payload_to_token Map.new(@families, fn {_, token, _, _, field} -> {field, token} end)
  @token_to_payload Map.new(@families, fn {_, token, _, _, field} -> {token, field} end)

  # Default retry backoff schedule in nanoseconds (5s, 15s, 30s, 60s, 300s).
  @default_backoff_ns [
    5_000_000_000,
    15_000_000_000,
    30_000_000_000,
    60_000_000_000,
    300_000_000_000
  ]

  @default_ack_wait_ns 30_000_000_000

  def source_backoff(wait), do: [wait | Enum.map(tl(@default_backoff_ns), &max(&1, wait))]

  def health_stream_config(replicas) do
    %{
      name: @health_stream,
      subjects: [@health_filter],
      storage: "file",
      retention: "limits",
      discard: "old",
      max_bytes: 16_777_216,
      max_msgs_per_subject: 1,
      max_age: 90_000_000_000,
      num_replicas: replicas
    }
  end

  def health_delivery_subject, do: "serviceradar.telemetry_writer.heartbeat_delivery"

  def health_consumer do
    %{
      stream: @health_stream,
      durable_name: "writer-health",
      filter_subject: @health_filter,
      deliver_subject: health_delivery_subject(),
      deliver_policy: "last_per_subject",
      ack_policy: "none"
    }
  end

  @doc "Canonical JetStream stream name for core-owned state inputs."
  @spec state_stream_name() :: String.t()
  def state_stream_name, do: @state_stream_name

  @doc "Canonical JetStream stream name for dead-lettered telemetry messages."
  @spec dlq_stream_name() :: String.t()
  def dlq_stream_name, do: @dlq_stream_name

  @doc "Canonical JetStream stream name for normalized SNMP trap batches."
  @spec snmp_traps_stream_name() :: String.t()
  def snmp_traps_stream_name, do: @snmp_traps_stream_name

  @doc "Number of frozen `v1` blocks (`0..127`)."
  @spec block_count() :: pos_integer()
  def block_count, do: @block_count

  @doc "Number of ordered shard consumers per high-volume alert-feeding stream."
  @spec ordered_shard_count() :: pos_integer()
  def ordered_shard_count, do: @ordered_shard_count

  @doc "Maximum filter_subjects allowed per JetStream consumer (NATS 2.14 limit)."
  @spec max_filter_subjects() :: pos_integer()
  def max_filter_subjects, do: @max_filter_subjects

  @doc "State families using per-block leased durables."
  @spec leased_families() :: [String.t()]
  def leased_families, do: @leased_families

  @doc "Commuting state families using a single shared durable."
  @spec shared_families() :: [String.t()]
  def shared_families, do: @shared_families

  @doc "All known `STATE_V1` family subject tokens."
  @spec all_families() :: [String.t()]
  def all_families, do: @leased_families ++ @shared_families

  @doc """
  The single definition of every `STATE_V1` family: `{StateFamily enum value,
  subject token, durable mode, StateInput oneof field number, oneof field name}`.
  """
  @spec families() :: [
          {pos_integer(), String.t(), :shared | :leased_block, pos_integer(), atom()}
        ]
  def families, do: @families

  @doc "Maps a `StateFamily` enum value to its subject token."
  @spec token_for_enum(integer()) :: {:ok, String.t()} | :error
  def token_for_enum(value), do: Map.fetch(@enum_to_token, value)

  @doc "Maps a `StateInput` payload oneof field name to its family subject token."
  @spec token_for_payload(atom()) :: {:ok, String.t()} | :error
  def token_for_payload(field), do: Map.fetch(@payload_to_token, field)

  @doc "Maps a family subject token to its `StateInput` payload oneof field name."
  @spec payload_for_token(String.t()) :: {:ok, atom()} | :error
  def payload_for_token(token), do: Map.fetch(@token_to_payload, token)

  @doc "Returns `:leased_block`, `:shared`, or `:error` for `family`."
  @spec family_mode(String.t()) :: :leased_block | :shared | :error
  def family_mode(family) when is_binary(family) do
    cond do
      family in @leased_families -> :leased_block
      family in @shared_families -> :shared
      true -> :error
    end
  end

  @doc """
  Returns the `state.v1.<family>.b<block>` subject for a state input, with the
  block zero-padded to three digits exactly as `partition::state_input_subject`
  formats it in Rust (`b007`, `b042`, `b127`).
  """
  @spec subject_for(String.t(), non_neg_integer()) :: String.t()
  def subject_for(family, block)
      when is_binary(family) and is_integer(block) and block >= 0 and block < @block_count do
    "#{@state_subject_prefix}.#{family}.#{block_token(block)}"
  end

  @doc "Formats a block as its three-digit zero-padded subject token (`b007`)."
  @spec block_token(non_neg_integer()) :: String.t()
  def block_token(block) when is_integer(block) and block >= 0 and block < @block_count do
    "b" <> String.pad_leading(Integer.to_string(block), 3, "0")
  end

  @doc "Code-default `STATE_V1` max_bytes for a JetStream sizing profile."
  @spec profile_default_max_bytes(atom() | String.t()) :: pos_integer()
  def profile_default_max_bytes(profile) do
    Map.get(
      @profile_max_bytes,
      normalize_profile(profile),
      Map.fetch!(@profile_max_bytes, :standard)
    )
  end

  @doc "Code-default stream replica count for a JetStream sizing profile."
  @spec profile_default_replicas(atom() | String.t()) :: pos_integer()
  def profile_default_replicas(profile) do
    Map.get(
      @profile_replicas,
      normalize_profile(profile),
      Map.fetch!(@profile_replicas, :standard)
    )
  end

  @doc """
  Builds the `STATE_V1` JetStream stream configuration.

  `:max_bytes` (from CNPG `Settings.state_stream_max_bytes`) overrides the
  profile default when set to a positive integer.
  """
  @spec state_stream_config(keyword()) :: map()
  def state_stream_config(opts \\ []) do
    profile = normalize_profile(Keyword.get(opts, :profile, :standard))
    max_bytes = positive_or(Keyword.get(opts, :max_bytes), profile_default_max_bytes(profile))
    replicas = positive_or(Keyword.get(opts, :replicas), profile_default_replicas(profile))

    %{
      name: @state_stream_name,
      subjects: ["#{@state_subject_prefix}.>"],
      retention: "workqueue",
      discard: "new",
      storage: "file",
      num_replicas: replicas,
      max_bytes: max_bytes,
      max_age: 0
    }
  end

  @doc "Builds the `ALERT_CANDIDATES_V1_S0` JetStream stream configuration."
  @spec alert_candidates_stream_config(keyword()) :: map()
  def alert_candidates_stream_config(opts \\ []) do
    profile = normalize_profile(Keyword.get(opts, :profile, :standard))

    default_max =
      Map.get(
        @profile_candidates_max_bytes,
        profile,
        Map.fetch!(@profile_candidates_max_bytes, :standard)
      )

    max_bytes = positive_or(Keyword.get(opts, :max_bytes), default_max)
    replicas = positive_or(Keyword.get(opts, :replicas), profile_default_replicas(profile))

    %{
      name: @alert_candidates_stream_name,
      subjects: [@alert_candidates_subject_filter],
      retention: "limits",
      discard: "new",
      storage: "file",
      compression: "s2",
      num_replicas: replicas,
      max_bytes: max_bytes,
      max_age: 0
    }
  end

  @doc "Builds the `TELEMETRY_DLQ_V1` JetStream stream configuration."
  @spec dlq_stream_config(keyword()) :: map()
  def dlq_stream_config(opts \\ []) do
    profile = normalize_profile(Keyword.get(opts, :profile, :standard))

    default_max =
      Map.get(@profile_dlq_max_bytes, profile, Map.fetch!(@profile_dlq_max_bytes, :standard))

    max_bytes = positive_or(Keyword.get(opts, :max_bytes), default_max)
    replicas = positive_or(Keyword.get(opts, :replicas), profile_default_replicas(profile))

    %{
      name: @dlq_stream_name,
      subjects: [@dlq_subject_filter],
      retention: "limits",
      discard: "old",
      storage: "file",
      num_replicas: replicas,
      max_bytes: max_bytes
    }
  end

  @doc """
  Builds the durable consumer spec for one family (or one leased block).

  All `STATE_V1` durables set `max_deliver: -1` with a retry backoff list,
  carrying forward the #7823/#7833 durability guarantee.
  """
  @spec durable_spec(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def durable_spec(family, opts \\ []) when is_binary(family) do
    ack_wait = positive_or(Keyword.get(opts, :ack_wait_ns), @default_ack_wait_ns)
    backoff = Keyword.get(opts, :backoff_ns, @default_backoff_ns)
    max_ack_pending = positive_or(Keyword.get(opts, :max_ack_pending), 1_024)

    case family_mode(family) do
      :shared ->
        {:ok,
         %{
           stream: @state_stream_name,
           family: family,
           mode: :shared,
           durable_name: "state-v1-#{family}",
           filter_subject: "#{@state_subject_prefix}.#{family}.>",
           ack_policy: "explicit",
           deliver_policy: "all",
           ack_wait: ack_wait,
           max_deliver: -1,
           backoff: backoff,
           max_ack_pending: max_ack_pending
         }}

      :leased_block ->
        {:ok,
         %{
           stream: @state_stream_name,
           family: family,
           mode: :leased_block,
           block: 0,
           family_wide: true,
           durable_name: "state-v1-#{family}",
           filter_subject: "#{@state_subject_prefix}.#{family}.>",
           ack_policy: "explicit",
           deliver_policy: "all",
           ack_wait: ack_wait,
           max_deliver: -1,
           backoff: backoff,
           max_ack_pending: 1
         }}

      :error ->
        {:error, {:unknown_family, family}}
    end
  end

  @doc "Returns the single durable spec for a family (1 for shared, 1 family-wide for leased)."
  @spec durable_specs_for_family(String.t(), keyword()) :: [map()]
  def durable_specs_for_family(family, opts \\ []) do
    case family_mode(family) do
      mode when mode in [:shared, :leased_block] ->
        {:ok, spec} = durable_spec(family, opts)
        [spec]

      :error ->
        []
    end
  end

  @doc """
  Builds the `SNMP_TRAPS` JetStream stream configuration (streams.md).

  Finite in every profile (`compact` included), `workqueue` retention so stored
  batches free space immediately, `discard: "new"`, and no age limit.
  """
  @spec snmp_traps_stream_config(keyword()) :: map()
  def snmp_traps_stream_config(opts \\ []) do
    profile = normalize_profile(Keyword.get(opts, :profile, :standard))
    max_bytes = positive_or(Keyword.get(opts, :max_bytes), profile_default_max_bytes(profile))
    replicas = positive_or(Keyword.get(opts, :replicas), profile_default_replicas(profile))

    %{
      name: @snmp_traps_stream_name,
      subjects: ["#{@snmp_traps_subject_prefix}.>"],
      retention: "workqueue",
      discard: "new",
      storage: "file",
      num_replicas: replicas,
      max_bytes: max_bytes,
      max_age: 0
    }
  end

  @doc """
  Builds the single family-wide leased durable consumer spec for `SNMP_TRAPS`.
  """
  @spec snmp_traps_durable_spec(keyword()) :: {:ok, map()}
  def snmp_traps_durable_spec(opts \\ []) when is_list(opts) do
    ack_wait = positive_or(Keyword.get(opts, :ack_wait_ns), @default_ack_wait_ns)
    backoff = Keyword.get(opts, :backoff_ns, source_backoff(ack_wait))

    {:ok,
     %{
       stream: @snmp_traps_stream_name,
       family: "snmp_traps",
       mode: :leased_block,
       block: 0,
       durable_name: @snmp_traps_durable_prefix,
       filter_subject: "#{@snmp_traps_subject_prefix}.>",
       ack_policy: "explicit",
       deliver_policy: "all",
       ack_wait: ack_wait,
       max_deliver: -1,
       backoff: backoff,
       max_ack_pending: positive_or(Keyword.get(opts, :max_ack_pending), 1_024)
     }}
  end

  @doc "Returns the single leased durable spec for `SNMP_TRAPS`."
  @spec all_snmp_traps_durable_specs(keyword()) :: [map()]
  def all_snmp_traps_durable_specs(opts \\ []) do
    {:ok, spec} = snmp_traps_durable_spec(opts)
    [spec]
  end

  @sharded_ordered ~w(EVENTS LOGS METRICS)
  @single_leased_ordered ~w(PDNS_OCSF FALCO BMP_CAUSAL SIEM_CAUSAL TRIVY
                            ARANCINI_CAUSAL ARANCINI_PEERS ANALYTICS_PREDICTIONS
                            ANALYTICS_INVENTORY MQTT_EVENTS)
  @ordered @sharded_ordered ++ @single_leased_ordered

  @doc "All source stream config names owned by `StateStreamReconciler`."
  @spec ordered_stream_names() :: [String.t()]
  def ordered_stream_names, do: @ordered

  @doc "High-volume ordered stream config names sharded across `ordered_shard_count/0` consumers."
  @spec sharded_ordered_names() :: [String.t()]
  def sharded_ordered_names, do: @sharded_ordered

  @doc "Low-volume ordered stream config names collapsed onto a single leased consumer."
  @spec single_leased_ordered_names() :: [String.t()]
  def single_leased_ordered_names, do: @single_leased_ordered

  def writer_durables(cutover_open) do
    config = ServiceRadar.EventWriter.ConsumerReconciler.default_config()

    shared =
      for stream <- config.streams,
          stream.name not in @ordered,
          stream.name != "EDGE_RECORD_DLQ",
          cutover_open or stream.name not in ~w(EDGE_RECORD EDGE_RECORD_RECOVERY) do
        ServiceRadar.EventWriter.ConsumerSetup.durable_name(config, stream)
      end

    if cutover_open do
      ordered = ordered_specs(config.streams, []) ++ all_snmp_traps_durable_specs()
      shared ++ Enum.map(ordered, & &1.durable_name)
    else
      shared
    end
  end

  def ordered_specs(opts), do: ordered_specs(ServiceRadar.EventWriter.Config.load().streams, opts)

  defp ordered_specs(streams, opts) do
    subjects =
      opts
      |> Keyword.get_lazy(:otlp_subjects, &OtlpLogSubjects.configured/0)
      |> OtlpLogSubjects.filters()

    {:ok, base_spec} = snmp_traps_durable_spec(opts)

    for source <- streams,
        source.name in @ordered,
        spec <- build_ordered_specs(source, base_spec, subjects) do
      spec
    end
  end

  defp build_ordered_specs(source, base_spec, subjects) do
    family = String.downcase(source.name)
    suffix = String.replace(family, "_", "-")

    prefix =
      if family == "logs", do: "logs", else: String.replace_suffix(source.subject, ".>", "")

    if source.name in @sharded_ordered do
      for shard <- 0..(@ordered_shard_count - 1) do
        token = block_token(shard)
        first_block = shard * @ordered_blocks_per_shard
        last_block = first_block + @ordered_blocks_per_shard - 1
        partitioned = for b <- first_block..last_block, do: "#{prefix}.v1.#{block_token(b)}.>"

        filters =
          if shard == 0 do
            Enum.uniq(partitioned ++ legacy_filters(prefix, subjects))
          else
            partitioned
          end

        %{
          base_spec
          | stream: source.stream_name,
            family: family,
            block: shard,
            durable_name: "serviceradar-event-writer-#{suffix}-#{token}",
            filter_subject: filters
        }
      end
    else
      filters =
        if prefix == source.subject do
          [source.subject, "#{source.subject}.v1.>"]
        else
          source.subject
        end

      [
        %{
          base_spec
          | stream: source.stream_name,
            family: family,
            block: 0,
            durable_name: "serviceradar-event-writer-#{suffix}",
            filter_subject: filters
        }
      ]
    end
  end

  defp legacy_filters(prefix, subjects) do
    roots =
      case prefix do
        "logs" ->
          ~w(auth internal normalized otel snmp syslog)

        "events" ->
          ~w(analytics edge flow horizon internal ocsf otlp snmp syslog trivy vantage)

        "metrics" ->
          ~w(edge event_writer icmp mtr rperf rum snmp sweep sysmon telemetry timeseries)

        "mqtt.events" ->
          ~w(axis)

        _ ->
          []
      end

    deep = Enum.map(roots, &"#{prefix}.#{&1}.*.>")

    extra =
      case prefix do
        "arancini.updates" ->
          ["arancini.updates.*.*.*"]

        family when family in ["logs", "events"] ->
          for name <- Map.get(subjects, family, []),
              not ServiceRadar.Edge.DirectLeafScope.partitioned?(name),
              extra_filter?(String.split(name, "."), family, roots),
              do: name

        _ ->
          []
      end

    ["#{prefix}.*", "#{prefix}.*.*"] ++ deep ++ extra
  end

  defp extra_filter?([head, root, _, _ | _], head, roots), do: root not in roots
  defp extra_filter?([head, _ | _], head, _), do: false
  defp extra_filter?(_, _, _), do: true

  @doc "Returns the complete list of durable specs across every `STATE_V1` family."
  @spec all_durable_specs(keyword()) :: [map()]
  def all_durable_specs(opts \\ []) do
    Enum.flat_map(all_families(), &durable_specs_for_family(&1, opts))
  end

  defp normalize_profile(profile) when profile in [:compact, :standard, :high_scale], do: profile
  defp normalize_profile("compact"), do: :compact
  defp normalize_profile("tenant-2g"), do: :compact
  defp normalize_profile("standard"), do: :standard
  defp normalize_profile("small"), do: :standard
  defp normalize_profile("medium"), do: :standard
  defp normalize_profile("high_scale"), do: :high_scale
  defp normalize_profile("large"), do: :high_scale
  defp normalize_profile("ha"), do: :standard
  defp normalize_profile(_), do: :standard

  defp positive_or(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_or(_value, default), do: default
end
