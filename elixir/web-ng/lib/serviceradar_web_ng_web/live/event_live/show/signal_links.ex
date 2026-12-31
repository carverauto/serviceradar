defmodule ServiceRadarWebNGWeb.EventLive.Show.SignalLinks do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Inventory.Device
  alias ServiceRadarWebNG.Observability.SignalDisplay
  alias ServiceRadarWebNGWeb.EventLive.Show.Presentation

  @netflow_time_window "last_24h"

  @netflow_dst_port_paths ~w(
    dst_endpoint.port
    metadata.security_signal.diagnostics.network.destination_port
  )

  @netflow_src_port_paths ~w(
    src_endpoint.port
    metadata.security_signal.diagnostics.network.source_port
  )

  @netflow_dst_ip_paths ~w(
    dst_endpoint.ip
    metadata.security_signal.diagnostics.network.destination_ip
  )

  @netflow_src_ip_paths ~w(
    src_endpoint.ip
    metadata.security_signal.diagnostics.network.source_ip
  )

  @device_ip_paths ~w(
    metadata.security_signal.diagnostics.network.source_ip
    metadata.security_signal.diagnostics.network.destination_ip
    src_endpoint.ip
    dst_endpoint.ip
  )

  def build_signal_display(event, scope) when is_map(event) do
    case SignalDisplay.render_record(event) do
      {:ok, widgets} ->
        widgets =
          widgets
          |> Enum.map(&add_device_ip_links(&1, scope))
          |> Enum.map(&add_netflow_endpoint_links/1)
          |> maybe_append_related_netflow_fact(event)
          # Drop empty json sections; non-empty ones render as fact grids in the UI.
          |> Enum.reject(fn
            %{type: :json_section, sections: sections} -> sections == []
            %{type: :summary} = w -> Presentation.blank?(Map.get(w, :message)) and Presentation.blank?(Map.get(w, :title))
            _ -> false
          end)

        if widgets == [], do: nil, else: widgets

      :error ->
        nil
    end
  end

  def build_signal_display(_event, _scope), do: nil

  defp add_device_ip_links(%{type: type, fields: fields} = widget, scope)
       when type in [:facts, :timeline] and is_list(fields) do
    Map.put(widget, :fields, Enum.map(fields, &add_device_ip_link(&1, scope)))
  end

  defp add_device_ip_links(widget, _scope), do: widget

  defp add_device_ip_link(%{path: path, value: ip} = field, scope) when path in @device_ip_paths and is_binary(ip) do
    if valid_ip?(ip) do
      field
      |> Map.put(:href, device_ip_path(ip, scope))
      |> Map.put(:href_label, "Open device inventory for #{ip}")
    else
      field
    end
  end

  defp add_device_ip_link(field, _scope), do: field

  # Netflow links for ports (and IPs that didn't already resolve to a device link).
  defp add_netflow_endpoint_links(%{type: type, fields: fields} = widget)
       when type in [:facts, :timeline] and is_list(fields) do
    Map.put(widget, :fields, Enum.map(fields, &add_netflow_endpoint_link/1))
  end

  defp add_netflow_endpoint_links(widget), do: widget

  defp add_netflow_endpoint_link(%{path: path, value: value} = field)
       when path in @netflow_src_port_paths or path in @netflow_dst_port_paths do
    case normalize_port(value) do
      port when is_integer(port) and port > 0 ->
        field_name = if path in @netflow_src_port_paths, do: "src_endpoint_port", else: "dst_endpoint_port"

        field
        |> Map.put(:href, netflow_observability_path([{field_name, port}]))
        |> Map.put(:href_label, "Open netflow for #{field_name} #{port}")

      _ ->
        field
    end
  end

  defp add_netflow_endpoint_link(%{path: path, value: ip, href: nil} = field)
       when path in @netflow_src_ip_paths or path in @netflow_dst_ip_paths do
    if valid_ip?(to_string(ip)) do
      field_name = if path in @netflow_src_ip_paths, do: "src_endpoint_ip", else: "dst_endpoint_ip"

      field
      |> Map.put(:href, netflow_observability_path([{field_name, to_string(ip)}]))
      |> Map.put(:href_label, "Open netflow for #{field_name} #{ip}")
    else
      field
    end
  end

  # Prefer device inventory when we already attached an inventory href for the IP.
  defp add_netflow_endpoint_link(field), do: field

  defp maybe_append_related_netflow_fact(widgets, event) when is_list(widgets) do
    filters = netflow_filters_from_event(event)

    if filters == [] do
      widgets
    else
      related = %{
        label: "Related netflow",
        path: "related_netflow",
        value: netflow_filters_label(filters),
        href: netflow_observability_path(filters),
        href_label: "Open related netflow conversation"
      }

      case Enum.split_with(widgets, &(&1.type == :facts)) do
        {[], rest} ->
          [%{type: :facts, fields: [related]} | rest]

        {[facts | more_facts], rest} ->
          fields = Map.get(facts, :fields, []) ++ [related]
          [Map.put(facts, :fields, fields) | more_facts] ++ rest
      end
    end
  end

  defp maybe_append_related_netflow_fact(widgets, _event), do: widgets

  defp netflow_filters_from_event(event) when is_map(event) do
    Enum.flat_map(
      [
        {"src_endpoint_ip", dig_event_value(event, ["src_endpoint", "ip"])},
        {"dst_endpoint_ip", dig_event_value(event, ["dst_endpoint", "ip"])},
        {"dst_endpoint_port", dig_event_value(event, ["dst_endpoint", "port"])}
      ],
      fn
        {field, value} when field in ["src_endpoint_ip", "dst_endpoint_ip"] ->
          if is_binary(value) and valid_ip?(value), do: [{field, value}], else: []

        {"dst_endpoint_port", value} ->
          case normalize_port(value) do
            port when is_integer(port) and port > 0 -> [{"dst_endpoint_port", port}]
            _ -> []
          end
      end
    )
  end

  defp netflow_filters_from_event(_event), do: []

  defp netflow_filters_label(filters) do
    Enum.map_join(filters, " · ", fn
      {"src_endpoint_ip", ip} -> "src #{ip}"
      {"dst_endpoint_ip", ip} -> "dst #{ip}"
      {"src_endpoint_port", port} -> "sport #{port}"
      {"dst_endpoint_port", port} -> "dport #{port}"
      {field, value} -> "#{field}=#{value}"
    end)
  end

  defp netflow_observability_path(filters) when is_list(filters) and filters != [] do
    tokens =
      Enum.map(filters, fn
        {field, value} when is_binary(value) -> ~s|#{field}:"#{Presentation.escape_value(value)}"|
        {field, value} when is_integer(value) -> "#{field}:#{value}"
      end)

    query =
      Enum.join(
        ["in:flows"] ++ tokens ++ ["time:#{@netflow_time_window}", "sort:time:desc"],
        " "
      )

    ~p"/observability/netflows?#{%{q: query}}"
  end

  defp dig_event_value(map, [key]) when is_map(map) do
    Map.get(map, key) || Map.get(map, endpoint_atom_key(key))
  end

  defp dig_event_value(map, [key | rest]) when is_map(map) do
    case Map.get(map, key) || Map.get(map, endpoint_atom_key(key)) do
      %{} = nested -> dig_event_value(nested, rest)
      _ -> nil
    end
  end

  defp dig_event_value(_map, _path), do: nil

  # Avoid String.to_atom/1 on arbitrary paths; only known endpoint keys.
  defp endpoint_atom_key("src_endpoint"), do: :src_endpoint
  defp endpoint_atom_key("dst_endpoint"), do: :dst_endpoint
  defp endpoint_atom_key("ip"), do: :ip
  defp endpoint_atom_key("port"), do: :port
  defp endpoint_atom_key(_), do: :__unknown__

  defp normalize_port(value) when is_integer(value) and value > 0 and value <= 65_535, do: value

  defp normalize_port(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {port, ""} when port > 0 and port <= 65_535 -> port
      _ -> nil
    end
  end

  defp normalize_port(_), do: nil

  defp device_ip_path(ip, scope) do
    case lookup_device_by_ip(ip, scope) do
      %Device{uid: uid} when is_binary(uid) and uid != "" ->
        ~p"/devices/#{uid}"

      _ ->
        ~p"/devices?#{%{q: ~s(in:devices ip:\"#{Presentation.escape_value(ip)}\"), limit: 50}}"
    end
  end

  defp lookup_device_by_ip(_ip, nil), do: nil

  defp lookup_device_by_ip(ip, scope) do
    case Device.get_by_ip(ip, false, scope: scope) do
      {:ok, [%Device{} = device | _]} -> device
      {:ok, %{results: [%Device{} = device | _]}} -> device
      _ -> nil
    end
  end

  defp valid_ip?(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(String.trim(ip))) do
      {:ok, _address} -> true
      {:error, _reason} -> false
    end
  end

  defp valid_ip?(_), do: false

  def event_timestamp_value(event) do
    Map.get(event, "time") || Map.get(event, "event_timestamp") || Map.get(event, "timestamp")
  end
end
