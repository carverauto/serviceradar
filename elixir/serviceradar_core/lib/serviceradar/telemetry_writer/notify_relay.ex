defmodule ServiceRadar.TelemetryWriter.NotifyRelay do
  @moduledoc """
  Subscribes to plain NATS `notify.v1.>` and relays per-flush
  `serviceradar.writer.v1.FlushNotification` messages to the existing Phoenix
  PubSub topics so LiveViews require no changes (add-rust-telemetry-writer
  task 6.5).

  Supports both protobuf wire format (matching
  `proto/writer/telemetry_writer.proto`) and JSON payloads for testing/tooling.

  The writer names each flush by its StarRocks table
  (`starrocks_table_name/1` in `rust/telemetry-writer/src/tables/starrocks.rs`);
  `dataset_routes/0` maps those tokens, and the legacy dataset names, to the
  PubSub channel they refresh. A known table with no live subscribers (or one
  whose sibling table already triggers the refresh) is acknowledged without a
  broadcast rather than counted as unknown.
  """

  use GenServer

  import Bitwise

  alias ServiceRadar.Events.PubSub, as: EventsPubSub
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Observability.FlowPubSub
  alias ServiceRadar.Observability.LogPubSub
  alias ServiceRadar.Observability.MtrPubSub
  alias ServiceRadar.Observability.OtelPubSub
  alias ServiceRadar.TelemetryWriter.NatsSubscription

  require Logger

  @subject "notify.v1.>"

  @dataset_routes %{
    "logs" => "logs",
    "events" => "events",
    "ocsf_events" => "events",
    "otel_traces" => "otel_traces",
    "otel_metrics" => "otel_metrics",
    "otel_metric_points" => "otel_metrics",
    "flows" => "flows",
    "ocsf_network_activity" => "flows",
    "mtr" => "mtr",
    "mtr_traces" => "mtr",
    "mtr_hops" => :none,
    "availability" => "availability",
    "device_availability_transitions" => "availability",
    "timeseries_metrics" => :none,
    "flow_process_attribution_observations" => :none,
    "rum_beacons" => :none,
    "bmp_routing_events" => :none,
    "exposure_facts" => :none,
    "exposure_transitions_log" => :none,
    "exposure_retired_ordinals" => :none,
    "exposure_cve_dim" => :none,
    "exposure_package_dim" => :none,
    "horizon_outages" => :none,
    "horizon_bgp_events" => :none,
    "horizon_bgp_zombies" => :none,
    "horizon_path_hops" => :none
  }

  @count_channels ~w(logs events otel_traces otel_metrics flows)

  @event_row_keys Map.new(
                    ~w(id time device metadata class_uid category_uid type_uid activity_id
                       activity_name severity_id severity message status_id status
                       status_code log_name log_provider)a,
                    &{Atom.to_string(&1), &1}
                  )

  defstruct [
    :conn,
    :sid,
    :broadcaster,
    :subscribe_fun,
    :connect_fun,
    relayed: 0,
    dropped: 0,
    unknown_dataset: 0
  ]

  @doc "Flush dataset token to PubSub channel, or `:none` for a known table without one."
  @spec dataset_routes() :: %{String.t() => String.t() | :none}
  def dataset_routes, do: @dataset_routes

  @doc "NATS wildcard subject for writer flush notifications."
  @spec subject() :: String.t()
  def subject, do: @subject

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns relay counters."
  @spec stats(GenServer.server()) :: map()
  def stats(server \\ __MODULE__) do
    GenServer.call(server, :stats)
  end

  @impl true
  def init(opts) do
    state = %__MODULE__{
      conn: Keyword.get(opts, :conn),
      broadcaster: Keyword.get(opts, :broadcaster, &default_broadcast/2),
      subscribe_fun: Keyword.get(opts, :subscribe_fun),
      connect_fun: Keyword.get(opts, :connect_fun)
    }

    {:ok, NatsSubscription.start(state, @subject)}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       relayed: state.relayed,
       dropped: state.dropped,
       unknown_dataset: state.unknown_dataset
     }, state}
  end

  @impl true
  def handle_info({:msg, %{body: body} = msg}, state) do
    fallback_dataset = dataset_from_subject(Map.get(msg, :topic))
    {:noreply, handle_payload(body, fallback_dataset, state)}
  end

  def handle_info({:flush_notification, body}, state) do
    {:noreply, handle_payload(body, nil, state)}
  end

  def handle_info(:subscribe, state) do
    {:noreply, NatsSubscription.handle_subscribe(state, @subject)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply, NatsSubscription.handle_down(state, pid, @subject)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @doc """
  Decodes a `FlushNotification` from protobuf wire bytes or JSON.
  """
  @spec decode_notification(binary(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def decode_notification(body, fallback_dataset \\ nil)

  def decode_notification(body, fallback_dataset) when is_binary(body) do
    trimmed = String.trim_leading(body)

    result =
      if String.starts_with?(trimmed, "{") do
        decode_json(body)
      else
        decode_protobuf(body)
      end

    with {:ok, notification} <- result do
      dataset =
        case notification.dataset do
          value when is_binary(value) and value != "" -> value
          _ -> fallback_dataset || ""
        end

      if dataset == "" do
        {:error, :missing_dataset}
      else
        {:ok, %{notification | dataset: dataset}}
      end
    end
  end

  def decode_notification(_body, _fallback), do: {:error, :invalid_payload}

  @doc """
  Dispatches a decoded `FlushNotification` map to the matching PubSub topic.
  """
  @spec dispatch(map(), (String.t(), map() -> any())) ::
          {:ok, String.t()} | {:ignored, atom() | String.t()}
  def dispatch(notification, broadcaster \\ &default_broadcast/2)
      when is_map(notification) and is_function(broadcaster, 2) do
    dataset = Map.get(notification, :dataset, "")
    row_count = Map.get(notification, :row_count, 0)

    case Map.get(@dataset_routes, dataset) do
      nil ->
        {:ignored, dataset}

      :none ->
        {:ignored, :no_subscribers}

      channel when channel in @count_channels and row_count <= 0 ->
        {:ignored, :empty_flush}

      channel ->
        broadcaster.(channel, notification)
        {:ok, channel}
    end
  end

  @doc """
  Converts string-keyed event rows from a flush summary into the atom-keyed
  rows `ServiceRadar.Events.PubSub.event_summary/1` reads. Only the keys that
  function reads are converted; any other key is dropped.
  """
  @spec atomize_event_rows([term()]) :: [map()]
  def atomize_event_rows(rows) when is_list(rows) do
    for %{} = row <- rows do
      for {key, value} <- row, atom = event_row_key(key), into: %{}, do: {atom, value}
    end
  end

  defp event_row_key(key) when is_atom(key), do: if(key in Map.values(@event_row_keys), do: key)
  defp event_row_key(key) when is_binary(key), do: Map.get(@event_row_keys, key)
  defp event_row_key(_key), do: nil

  @doc "Maps a `notify.v1.<dataset>` subject to its dataset token."
  @spec dataset_from_subject(String.t() | nil) :: String.t() | nil
  def dataset_from_subject("notify.v1." <> rest) when rest != "" do
    rest |> String.split(".", parts: 2) |> hd()
  end

  def dataset_from_subject(_), do: nil

  defp handle_payload(body, fallback_dataset, state) do
    case decode_notification(body, fallback_dataset) do
      {:ok, notification} ->
        case dispatch(notification, state.broadcaster) do
          {:ok, _dataset} ->
            %{state | relayed: state.relayed + 1}

          {:ignored, reason} when reason in [:empty_flush, :no_subscribers] ->
            state

          {:ignored, _dataset} ->
            %{state | unknown_dataset: state.unknown_dataset + 1}
        end

      {:error, reason} ->
        Logger.debug("NotifyRelay dropped undecodable notification: #{inspect(reason)}")
        %{state | dropped: state.dropped + 1}
    end
  end

  defp default_broadcast("logs", %{row_count: count}) do
    LogPubSub.broadcast_ingest(%{count: count})
  end

  defp default_broadcast("events", %{row_count: count, summary_json: summary_json}) do
    case decode_summary(summary_json) do
      %{"rows" => rows} when is_list(rows) ->
        EventsPubSub.broadcast_event(%{count: count})
        rows |> atomize_event_rows() |> EventsPubSub.broadcast_event_rows()

      _ ->
        EventsPubSub.broadcast_event(%{count: count})
    end
  end

  defp default_broadcast("otel_traces", %{row_count: count}) do
    OtelPubSub.broadcast_traces(%{count: count})
  end

  defp default_broadcast("otel_metrics", %{row_count: count}) do
    OtelPubSub.broadcast_metrics(%{count: count})
  end

  defp default_broadcast("flows", %{row_count: count}) do
    FlowPubSub.broadcast_ingest(%{count: count})
  end

  defp default_broadcast("mtr", %{summary_json: summary_json}) do
    summary = decode_summary(summary_json)

    MtrPubSub.broadcast_ingest(%{
      command_id: Map.get(summary, "command_id"),
      target: Map.get(summary, "target"),
      agent_id: Map.get(summary, "agent_id")
    })
  end

  defp default_broadcast("availability", %{summary_json: summary_json}) do
    summary = decode_summary(summary_json)
    uids = Map.get(summary, "device_uids", [])

    if is_list(uids) do
      DevicePubSub.broadcast_availability_history_stored(uids)
    end
  end

  defp decode_summary(json) when is_binary(json) and json != "" do
    case Jason.decode(json) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp decode_summary(_), do: %{}

  defp decode_json(body) do
    case Jason.decode(body) do
      {:ok, %{} = map} ->
        {:ok,
         %{
           dataset: to_string(Map.get(map, "dataset", "")),
           row_count: normalize_non_neg_int(Map.get(map, "row_count", 0)),
           flushed_at_ns: normalize_int(Map.get(map, "flushed_at_ns", 0)),
           replica_id: to_string(Map.get(map, "replica_id", "")),
           summary_json: to_string(Map.get(map, "summary_json", ""))
         }}

      {:error, reason} ->
        {:error, {:invalid_json, reason}}
    end
  end

  # Minimal proto3 decoder for serviceradar.writer.v1.FlushNotification:
  #   1: string dataset
  #   2: uint64 row_count
  #   3: int64 flushed_at_ns
  #   4: string replica_id
  #   5: string summary_json
  defp decode_protobuf(bin) do
    initial = %{dataset: "", row_count: 0, flushed_at_ns: 0, replica_id: "", summary_json: ""}
    decode_fields(bin, initial)
  end

  defp decode_fields(<<>>, acc), do: {:ok, acc}

  defp decode_fields(bin, acc) do
    with {:ok, tag, rest} <- decode_varint(bin),
         field_number = tag >>> 3,
         wire_type = tag &&& 0x07,
         {:ok, next_acc, remaining} <- decode_field(field_number, wire_type, rest, acc) do
      decode_fields(remaining, next_acc)
    end
  end

  defp decode_field(1, 2, rest, acc) do
    with {:ok, value, rem} <- decode_bytes(rest), do: {:ok, %{acc | dataset: value}, rem}
  end

  defp decode_field(2, 0, rest, acc) do
    with {:ok, value, rem} <- decode_varint(rest), do: {:ok, %{acc | row_count: value}, rem}
  end

  defp decode_field(3, 0, rest, acc) do
    with {:ok, value, rem} <- decode_varint(rest),
         do: {:ok, %{acc | flushed_at_ns: to_signed_64(value)}, rem}
  end

  defp decode_field(4, 2, rest, acc) do
    with {:ok, value, rem} <- decode_bytes(rest), do: {:ok, %{acc | replica_id: value}, rem}
  end

  defp decode_field(5, 2, rest, acc) do
    with {:ok, value, rem} <- decode_bytes(rest), do: {:ok, %{acc | summary_json: value}, rem}
  end

  defp decode_field(_field, 0, rest, acc) do
    with {:ok, _skip, rem} <- decode_varint(rest), do: {:ok, acc, rem}
  end

  defp decode_field(_field, 1, <<_::binary-size(8), rem::binary>>, acc), do: {:ok, acc, rem}

  defp decode_field(_field, 2, rest, acc) do
    with {:ok, _skip, rem} <- decode_bytes(rest), do: {:ok, acc, rem}
  end

  defp decode_field(_field, 5, <<_::binary-size(4), rem::binary>>, acc), do: {:ok, acc, rem}
  defp decode_field(_field, _wire, _rest, _acc), do: {:error, :malformed_protobuf}

  defp decode_bytes(rest) do
    with {:ok, len, after_len} <- decode_varint(rest) do
      if byte_size(after_len) >= len do
        <<value::binary-size(^len), rem::binary>> = after_len
        {:ok, value, rem}
      else
        {:error, :truncated_protobuf}
      end
    end
  end

  defp decode_varint(bin), do: do_decode_varint(bin, 0, 0)

  defp do_decode_varint(<<byte, rest::binary>>, shift, acc) when shift < 70 do
    value = acc ||| (byte &&& 0x7F) <<< shift

    if (byte &&& 0x80) == 0 do
      {:ok, value, rest}
    else
      do_decode_varint(rest, shift + 7, value)
    end
  end

  defp do_decode_varint(_, _, _), do: {:error, :invalid_varint}

  defp to_signed_64(value) when value >= 0x8000000000000000, do: value - 0x10000000000000000
  defp to_signed_64(value), do: value

  defp normalize_non_neg_int(v) when is_integer(v) and v >= 0, do: v
  defp normalize_non_neg_int(_), do: 0

  defp normalize_int(v) when is_integer(v), do: v
  defp normalize_int(_), do: 0
end
