defmodule ServiceRadar.EventWriter.Config.Sizing do
  @moduledoc false

  alias ServiceRadar.EventWriter.Config.Flows
  alias ServiceRadar.EventWriter.StreamOwnership
  alias ServiceRadar.NATS.StateBucketSizing

  @gib 1_073_741_824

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
    "flows" => Flows.default_max_age_ns(),
    "ARANCINI_CAUSAL" => @default_arancini_stream_max_age_ns
  }

  @doc """
  JetStream stream a config entry should bind to.

  Logical names such as `SFLOW_RAW` / `NETFLOW_RAW` are consumer keys, not
  stream names. Creating a stream under that name with `flows.raw.*` subjects
  fails with JetStream 10065 (subjects overlap) against the dedicated `flows`
  stream.
  """
  def jetstream_stream_name(%{stream_name: name}) when is_binary(name) and name != "", do: name

  def jetstream_stream_name(stream) when is_map(stream) do
    if Flows.flows_stream_consumer?(stream), do: "flows", else: Map.get(stream, :name, "")
  end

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
  The environment variable carrying a JetStream size for `stream_name`:
  `SERVICERADAR_JS_<STREAM>_<SUFFIX>`, where `<STREAM>` is the stream name
  upper-cased with every non-alphanumeric character replaced by `_` (design D7).
  """
  def jetstream_env_name(stream_name, suffix) when is_binary(stream_name) and is_binary(suffix) do
    token = stream_name |> String.upcase() |> String.replace(~r/[^A-Z0-9]/, "_")
    "SERVICERADAR_JS_#{token}_#{suffix}"
  end

  @doc """
  The compiled JetStream sizes, used when nothing is configured.
  """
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

  def load_jetstream_sizes(config) do
    case Keyword.get(config, :jetstream_sizes) do
      %{max_bytes: _, fallbacks: _} = sizes -> sizes
      _ -> default_jetstream_sizes()
    end
  end
end
