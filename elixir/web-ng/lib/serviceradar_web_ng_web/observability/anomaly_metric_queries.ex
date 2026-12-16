defmodule ServiceRadarWebNGWeb.Observability.AnomalyMetricQueries do
  @moduledoc """
  Build a single event-centred chart. Never substitute a different time window,
  host-wide average or raw counter when the selected series is unavailable.
  """

  alias ServiceRadarWebNGWeb.AnomalySeriesKey
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries

  require Logger

  @network ~w(network.bytes_sent network.bytes_recv network.packets_sent network.packets_recv)
  @interface_counter ~r/^if(?:HC)?(?:In|Out)(?:Octets|(?:Ucast|NUcast|Multicast|Broadcast)?Pkts|Errors|Discards|UnknownProtos)$/i

  def snmp_like_anomaly?("sysmon." <> _, _, _, _, _), do: false
  def snmp_like_anomaly?(_, "network." <> _, _, _, _), do: false

  def snmp_like_anomaly?(metric_class, metric_name, if_index, series_key, interface_label) do
    text =
      [metric_class, metric_name, series_key, interface_label]
      |> Enum.reject(&is_nil/1)
      |> Enum.map_join(" ", &to_string/1)
      |> String.downcase()

    is_integer(if_index) or
      String.contains?(text, "snmp") or
      String.contains?(text, "interface") or
      String.contains?(text, "if_") or
      String.contains?(text, "ifhc") or
      String.contains?(text, "ifinoctets") or
      String.contains?(text, "ifoutoctets") or
      String.contains?(text, "ifout") or
      String.contains?(text, "ifin")
  end

  def anomaly_metric_class(decoded) do
    class = AnomalySeriesKey.component(decoded, "class")
    family = AnomalySeriesKey.component(decoded, "family")

    cond do
      is_binary(class) and is_binary(family) -> "#{class}/#{family}"
      is_binary(class) -> class
      is_binary(family) -> family
      true -> nil
    end
  end

  def parse_if_index(value) when is_integer(value) and value > 0, do: value

  def parse_if_index(value) when is_float(value) and value > 0 do
    trunc(value)
  end

  def parse_if_index(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  def parse_if_index(_), do: nil

  def alert_context(decoded, attrs) do
    index = parse_if_index(AnomalySeriesKey.component(decoded, "if_index"))
    class = anomaly_metric_class(decoded)
    tags = AnomalySeriesKey.tags(decoded)
    snmp = snmp_like_anomaly?(class, attrs.metric_name, index, attrs.series_key, tags["label"])

    Map.merge(attrs, %{
      tags: tags,
      if_index: index,
      metric_class: class,
      snmp?: snmp,
      interface_label: if(index, do: tags["if_name"] || tags["label"] || "Interface #{index}")
    })
  end

  def time_range(time, seconds) do
    start_dt = DateTime.shift(time, second: -seconds)
    end_dt = DateTime.shift(time, second: seconds)
    "[#{DateTime.to_iso8601(start_dt)},#{DateTime.to_iso8601(end_dt)}]"
  end

  def resolve_device(_srql, %{device_uid: "sr:" <> _} = ctx, _scope), do: ctx
  def resolve_device(_srql, %{snmp?: true} = ctx, _scope), do: ctx

  def resolve_device(srql, %{device_uid: host} = ctx, scope) when is_binary(host) and host != "" do
    agent = ctx[:reporting_agent] || source_agent(srql, ctx, scope)
    suffix = if is_binary(agent) and agent != "", do: " " <> filter("agent_id", agent), else: ""
    query = "in:devices " <> filter("hostname", host) <> suffix <> " limit:2"

    case srql.query(query, %{scope: scope}) do
      {:ok, %{"results" => [%{"uid" => "sr:" <> _ = uid}]}} -> %{ctx | device_uid: uid}
      _ -> %{ctx | device_uid: nil}
    end
  end

  def resolve_device(_, ctx, _), do: ctx

  # An alert can link to a rule event wrapping the original measurement.
  # Follow only that explicit link and verify the complete series identity.
  defp source_agent(srql, %{event_id: id, series_key: key} = ctx, scope) when is_binary(id) do
    time =
      case ctx[:source_time] do
        %DateTime{} = dt -> dt
        _ -> ctx.event_time
      end

    range = time_range(time, 7200)
    event = linked_event(srql, id, range, scope)

    source =
      case get_in(event, ["unmapped", "source_event_id"]) do
        source_id when is_binary(source_id) -> linked_event(srql, source_id, range, scope)
        _ -> event
      end

    case get_in(source, ["unmapped", "source_identity"]) do
      %{"series_key" => ^key, "agent_id" => agent} -> agent
      _ -> nil
    end
  end

  defp source_agent(_, _, _), do: nil

  defp linked_event(srql, id, range, scope) do
    query = "in:events " <> filter("id", id) <> " time:" <> range <> " limit:1"

    case srql.query(query, %{scope: scope, limit: 1}) do
      {:ok, %{"results" => [event]}} -> event
      _ -> nil
    end
  end

  def load(srql, ctx, range, scope) when is_map(ctx) do
    case queries(ctx, range) do
      [query] -> query_anomaly_metric_panels(srql, query, scope, ctx)
      [] -> {:ok, []}
    end
  rescue
    error ->
      Logger.warning("anomaly metric panel load crashed: #{Exception.message(error)}")
      {:error, "Could not load the measurement history."}
  end

  defp query_anomaly_metric_panels(srql, query, scope, ctx) do
    limit = if kind(ctx) == :gauge, do: 5000, else: 500

    case srql.query(query, %{scope: scope, limit: limit}) do
      {:ok, %{"results" => rows}} when is_list(rows) ->
        {:ok, metric_panel(rows, ctx)}

      {:error, reason} ->
        Logger.warning("Anomaly measurement query failed: #{inspect(reason, limit: 3)}")
        {:error, "Could not load the measurement history."}

      _ ->
        {:error, "Unexpected response while loading measurements."}
    end
  end

  defp metric_panel(rows, ctx) do
    points =
      for %{"timestamp" => stamp, "value" => value} <- rows,
          is_binary(stamp),
          is_number(value),
          {:ok, time, _} <- [DateTime.from_iso8601(stamp)],
          do: {time, value * 1.0}

    keys = rows |> Enum.map(&{&1["series_key"], &1["unit"]}) |> Enum.uniq()

    if length(points) >= 2 and length(keys) == 1 do
      {unit, suffix} = measurement_unit(ctx, hd(rows)["unit"])
      label = measurement_name(ctx) <> suffix

      assigns = %{
        series_points: [{label, Enum.sort_by(points, &elem(&1, 0), DateTime)}],
        spec: %{series_units: %{label => unit}},
        chart_mode: :single,
        rate_mode: :none
      }

      [%{title: label, plugin: Timeseries, assigns: assigns}]
    else
      []
    end
  end

  def measurement_unit(ctx, unit) do
    name = ctx.metric_name

    cond do
      kind(ctx) == :rate ->
        if String.ends_with?(name, "Octets") or String.starts_with?(name, "network.bytes"),
          do: {:bytes_per_sec, ""},
          else: {:count_per_sec, ""}

      unit in ["%", "percent"] or String.ends_with?(name, "percent") ->
        {:percent, ""}

      unit == "Hz" or String.ends_with?(name, "_hz") ->
        {:hz, ""}

      unit in ["By", "bytes"] ->
        {:bytes, ""}

      is_binary(unit) and unit != "" ->
        {:number, " (#{unit})"}

      true ->
        {:number, ""}
    end
  end

  def measurement_name(ctx) do
    tags = ctx[:tags] || %{}

    detail =
      Enum.find(
        [
          tags["mount_point"],
          tags["sensor_name"],
          tags["sensor"],
          tags["sensor_id"],
          ctx[:interface_label],
          if(tags["core_id"], do: "Core #{tags["core_id"]}")
        ],
        &(&1 not in [nil, false, ""])
      )

    [metric_label(ctx[:metric_name]), detail] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
  end

  def metric_label("cpu.usage_percent"), do: "CPU usage"
  def metric_label("cpu.frequency_hz"), do: "CPU frequency"
  def metric_label("memory.used_percent"), do: "Memory usage"
  def metric_label("disk.used_percent"), do: "Disk usage"
  def metric_label(name) when name in ~w(network.bytes_sent ifOutOctets ifHCOutOctets), do: "Outbound traffic"
  def metric_label(name) when name in ~w(network.bytes_recv ifInOctets ifHCInOctets), do: "Inbound traffic"
  def metric_label(name) when name in ~w(network.packets_sent ifOutUcastPkts ifHCOutUcastPkts), do: "Outbound packets"
  def metric_label(name) when name in ~w(network.packets_recv ifInUcastPkts ifHCInUcastPkts), do: "Inbound packets"
  def metric_label("temperature"), do: "Temperature"
  def metric_label("humidity"), do: "Humidity"
  def metric_label("voltage"), do: "Voltage"
  def metric_label("fan_speed"), do: "Fan speed"
  def metric_label("power"), do: "Power"
  def metric_label(metric), do: metric

  def variants(uid, index, metric, snmp?, range) do
    queries(%{device_uid: uid, if_index: index, metric_name: metric, snmp?: snmp?, tags: %{}, metric_class: nil}, range)
  end

  def queries(%{device_uid: uid, metric_name: name} = ctx, range)
      when is_binary(uid) and uid != "" and is_binary(name) and name != "" and is_binary(range) do
    kind = kind(ctx)
    index = ctx.if_index
    tags = dimensions(ctx)

    cond do
      kind == :rate and not (is_integer(index) and index > 0) ->
        []

      name == "disk.used_percent" and tags["mount_point"] in [nil, ""] ->
        []

      not Enum.all?(tags, &valid_tag?/1) ->
        []

      true ->
        [
          entity(ctx),
          filter("device_id", uid),
          type_filter(ctx),
          filter("metric_name", name),
          if(is_integer(index) and index > 0, do: "if_index:#{index}"),
          Enum.map_join(tags, " ", fn {k, v} -> filter("tags." <> k, v) end),
          "time:#{range}",
          aggregation(kind)
        ]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(" ")
        |> List.wrap()
    end
  end

  def queries(_, _), do: []

  def kind(%{metric_name: name}) when name in @network, do: :rate
  def kind(%{metric_name: "cpu.usage_percent", tags: tags}) when not is_map_key(tags, "core_id"), do: :host_cpu

  def kind(%{metric_name: name, snmp?: true}) when is_binary(name) do
    if Regex.match?(@interface_counter, name), do: :rate, else: :gauge
  end

  def kind(_), do: :gauge

  defp aggregation(:rate), do: "bucket:1m agg:rate series:metric_name limit:500"
  defp aggregation(:host_cpu), do: "bucket:30s agg:avg series:metric_name limit:500"
  defp aggregation(:gauge), do: "sort:timestamp:asc limit:5000"

  defp entity(%{snmp?: true, metric_name: name}) do
    if Regex.match?(@interface_counter, name), do: "in:snmp_metrics", else: "in:timeseries_metrics"
  end

  defp entity(_), do: "in:timeseries_metrics"

  defp type_filter(%{metric_name: name}) when name in @network, do: filter("metric_type", "sysmon.network")
  defp type_filter(%{metric_class: "sysmon." <> _ = class}), do: filter("metric_type", class)

  defp type_filter(%{snmp?: true} = ctx) do
    if kind(ctx) == :gauge, do: filter("metric_type", "snmp")
  end

  defp type_filter(_), do: nil

  defp dimensions(%{snmp?: true} = ctx) do
    if kind(ctx) == :rate, do: %{}, else: Map.drop(ctx.tags, ~w(host target interface_uid))
  end

  defp dimensions(ctx), do: ctx.tags

  defp valid_tag?({key, value}) do
    is_binary(key) and Regex.match?(~r/^[a-zA-Z0-9_-]+$/, key) and (is_binary(value) or is_number(value))
  end

  defp filter(key, value) do
    escaped = value |> to_string() |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
    ~s|#{key}:"#{escaped}"|
  end
end
