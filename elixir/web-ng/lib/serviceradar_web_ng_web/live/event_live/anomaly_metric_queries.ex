defmodule ServiceRadarWebNGWeb.EventLive.AnomalyMetricQueries do
  @moduledoc """
  Build a single event-centred chart. Never substitute a different time window,
  host-wide average or raw counter when the selected series is unavailable.
  """

  @network ~w(network.bytes_sent network.bytes_recv network.packets_sent network.packets_recv)
  @interface_counter ~r/^if(?:HC)?(?:In|Out)(?:Octets|(?:Ucast|NUcast|Multicast|Broadcast)?Pkts|Errors|Discards|UnknownProtos)$/i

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
