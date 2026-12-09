defmodule ServiceRadarWebNGWeb.TopologyLive.GodViewHorizonEgressOverlay do
  @moduledoc false

  import Ecto.Query, only: [from: 2]
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3, put_flash: 3]

  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.NetworkDiscovery.BmpSessions.PeerSession
  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressHealth
  alias ServiceRadar.Repo

  require Logger

  @cache_ttl_ms 10_000
  @default_max_hops 4
  @default_limit 200
  @max_external_nodes 500
  @max_edges 500

  @empty_payload %{
    egress_devices: [],
    external_nodes: [],
    edges: [],
    max_hops: 0,
    truncated: false
  }

  def empty_payload, do: @empty_payload

  def clear_egress_data(socket) do
    push_event(socket, "god_view:horizon_egress_data", @empty_payload)
  end

  @doc """
  Pushes the current inside-to-outside Internet egress graph to the God View
  hook, caching the normalized payload for 10 seconds on the LiveView socket.
  Returns a graceful empty payload when the graph store is unavailable, and
  surfaces unexpected graph read errors via flash.
  """
  def push_egress_data(socket, opts \\ []) when is_list(opts) do
    case cached_egress_data(socket, opts) do
      {:ok, payload, socket} ->
        push_event(socket, "god_view:horizon_egress_data", payload)

      {:error, socket} ->
        socket
        |> put_flash(
          :error,
          "Internet Egress / Horizon topology is unavailable: the topology graph could not be read."
        )
        |> clear_egress_data()
    end
  end

  defp cached_egress_data(socket, opts) do
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)
    ttl_ms = Keyword.get(opts, :ttl_ms, @cache_ttl_ms)
    force? = Keyword.get(opts, :force, false)

    case {force?, socket.assigns} do
      {false, %{horizon_egress_cache: %{at_ms: at_ms, data: data}}}
      when is_integer(at_ms) and now_ms - at_ms < ttl_ms and is_map(data) ->
        {:ok, data, socket}

      _ ->
        case load_egress_data(opts) do
          {:ok, data} ->
            {:ok, data, assign(socket, :horizon_egress_cache, %{at_ms: now_ms, data: data})}

          :error ->
            {:error, assign(socket, :horizon_egress_cache, nil)}
        end
    end
  end

  defp load_egress_data(opts) do
    max_hops = Keyword.get(opts, :max_hops, @default_max_hops)
    limit = Keyword.get(opts, :limit, @default_limit)

    egress_topology_fun =
      Keyword.get(opts, :egress_topology_fun) ||
        Application.get_env(
          :serviceradar_web_ng,
          :horizon_egress_topology_fun,
          &TopologyGraph.egress_topology/1
        )

    bmp_sessions_fun =
      Keyword.get(opts, :bmp_sessions_fun) ||
        Application.get_env(
          :serviceradar_web_ng,
          :horizon_egress_bmp_sessions_fun,
          &load_bmp_sessions_for_devices/1
        )

    case egress_topology_fun.(max_hops: max_hops, limit: limit) do
      {:ok, raw} when is_map(raw) ->
        {:ok, normalize_payload(raw, limit, bmp_sessions_fun)}

      {:error, :graph_store_unavailable} ->
        {:ok, @empty_payload}

      {:error, reason} ->
        Logger.warning("God View Horizon egress read failed: #{inspect(reason)}")
        :error
    end
  rescue
    error ->
      Logger.warning("God View Horizon egress read raised: #{Exception.message(error)}")
      :error
  end

  defp normalize_payload(raw, limit, bmp_sessions_fun) do
    device_cap = min(max(limit, 1), @default_limit)
    node_cap = min(max(limit * 2, @default_limit), @max_external_nodes)
    edge_cap = min(max(limit * 2, @default_limit), @max_edges)

    raw_devices = raw |> field("egress_devices", :egress_devices, []) |> List.wrap()
    raw_nodes = raw |> field("external_nodes", :external_nodes, []) |> List.wrap()
    raw_edges = raw |> field("edges", :edges, []) |> List.wrap()

    egress_devices =
      raw_devices
      |> Enum.take(device_cap)
      |> Enum.flat_map(&normalize_egress_device/1)

    all_external_nodes =
      raw_nodes
      |> Enum.take(node_cap)
      |> Enum.flat_map(&normalize_external_node/1)

    all_edges =
      raw_edges
      |> Enum.take(edge_cap)
      |> Enum.flat_map(&normalize_edge/1)

    device_ids = MapSet.new(egress_devices, & &1.id)
    nodes_by_id = Map.new(all_external_nodes, &{&1.id, &1})
    prefixes_by_device_asn = index_device_prefixes(all_edges, nodes_by_id, device_ids)

    # Render only router -> egress interface -> upstream ASN edges.
    direct_egress_edges =
      all_edges
      |> Enum.filter(fn edge ->
        edge.kind == "EGRESSES_TO" and
          MapSet.member?(device_ids, edge.src_id) and
          match?(%{kind: "ASN"}, Map.get(nodes_by_id, edge.dst_id))
      end)
      |> deduplicate_egress_edges()

    bmp_sessions =
      egress_devices
      |> Enum.map(& &1.id)
      |> Enum.uniq()
      |> safe_load_bmp_sessions(bmp_sessions_fun)

    enriched_edges =
      Enum.map(direct_egress_edges, fn edge ->
        asn_node = Map.get(nodes_by_id, edge.dst_id)
        upstream_asn = edge.border_asn || asn_node.asn || parse_asn_id(edge.dst_id)
        matched_sessions = match_edge_bmp_sessions(bmp_sessions, edge.src_id, edge.if_name, upstream_asn)
        prefixes = Map.get(prefixes_by_device_asn, {edge.src_id, upstream_asn}, [])

        horizon_status = %{
          outage_state: asn_node.outage_state,
          rpki_state: asn_node.rpki_state,
          rtbh_active: asn_node.rtbh_active,
          prefixes: prefixes
        }

        health_result = EgressHealth.compute(matched_sessions, horizon_status)

        edge
        |> Map.put(:border_asn, upstream_asn)
        |> Map.merge(health_result)
      end)

    referenced_asn_ids = MapSet.new(enriched_edges, & &1.dst_id)
    edges_by_asn_id = Enum.group_by(enriched_edges, & &1.dst_id)

    external_nodes =
      all_external_nodes
      |> Enum.filter(&(&1.kind == "ASN" and MapSet.member?(referenced_asn_ids, &1.id)))
      |> Enum.map(fn asn_node ->
        incident_edges = Map.get(edges_by_asn_id, asn_node.id, [])
        aggregate_health = incident_edges |> Enum.map(& &1.health) |> EgressHealth.aggregate_health()
        has_bmp? = Enum.any?(incident_edges, & &1.has_bmp_session_data)

        last_transition_at =
          incident_edges
          |> Enum.map(& &1.last_transition_at)
          |> Enum.reject(&is_nil/1)
          |> Enum.max(fn -> nil end)

        health_sources =
          incident_edges
          |> Enum.flat_map(& &1.health_sources)
          |> Enum.uniq()

        Map.merge(asn_node, %{
          health: aggregate_health,
          has_bmp_session_data: has_bmp?,
          last_transition_at: last_transition_at,
          health_sources: health_sources
        })
      end)

    truncated? =
      truthy_bool(field(raw, "truncated", :truncated, false)) or
        length(raw_devices) > device_cap or
        length(raw_nodes) > node_cap or
        length(raw_edges) > edge_cap

    %{
      egress_devices: egress_devices,
      external_nodes: external_nodes,
      edges: enriched_edges,
      max_hops: normalize_int(field(raw, "max_hops", :max_hops, 0)) || 0,
      truncated: truncated?
    }
  end

  defp deduplicate_egress_edges(edges) do
    {ordered_keys, by_key} =
      Enum.reduce(edges, {[], %{}}, fn edge, {keys, acc} ->
        key = {edge.src_id, edge.if_name || "", edge.dst_id}

        if Map.has_key?(acc, key) do
          {keys, acc}
        else
          {[key | keys], Map.put(acc, key, edge)}
        end
      end)

    ordered_keys
    |> Enum.reverse()
    |> Enum.map(&Map.fetch!(by_key, &1))
  end

  defp index_device_prefixes(edges, nodes_by_id, device_ids) do
    origin_asns_by_prefix =
      Enum.reduce(edges, %{}, fn edge, acc ->
        if edge.kind == "ORIGIN_PREFIX" do
          {asn_id, prefix_id} =
            case {Map.get(nodes_by_id, edge.src_id), Map.get(nodes_by_id, edge.dst_id)} do
              {%{kind: "ASN"}, %{kind: "Prefix"}} -> {edge.src_id, edge.dst_id}
              {%{kind: "Prefix"}, %{kind: "ASN"}} -> {edge.dst_id, edge.src_id}
              _ -> {nil, nil}
            end

          asn = asn_id && (get_in(nodes_by_id, [asn_id, :asn]) || parse_asn_id(asn_id))

          if is_integer(asn) and is_binary(prefix_id) do
            Map.update(acc, prefix_id, MapSet.new([asn]), &MapSet.put(&1, asn))
          else
            acc
          end
        else
          acc
        end
      end)

    Enum.reduce(edges, %{}, fn edge, acc ->
      if edge.kind == "INTERFACE_PREFIX" and MapSet.member?(device_ids, edge.src_id) do
        case Map.get(nodes_by_id, edge.dst_id) do
          %{kind: "Prefix"} = prefix_node ->
            asns =
              origin_asns_by_prefix
              |> Map.get(prefix_node.id, MapSet.new())
              |> then(fn set ->
                if is_integer(prefix_node.asn) and prefix_node.asn > 0 do
                  MapSet.put(set, prefix_node.asn)
                else
                  set
                end
              end)

            Enum.reduce(asns, acc, fn asn, inner ->
              Map.update(inner, {edge.src_id, asn}, [prefix_node], &[prefix_node | &1])
            end)

          _ ->
            acc
        end
      else
        acc
      end
    end)
  end

  defp safe_load_bmp_sessions([], _loader), do: []

  defp safe_load_bmp_sessions(device_ids, loader) when is_function(loader, 1) do
    case loader.(device_ids) do
      sessions when is_list(sessions) -> sessions
      {:ok, sessions} when is_list(sessions) -> sessions
      _ -> []
    end
  rescue
    error ->
      Logger.warning("God View BMP session load raised: #{Exception.message(error)}")
      []
  end

  defp load_bmp_sessions_for_devices([]), do: []

  defp load_bmp_sessions_for_devices(device_ids) when is_list(device_ids) do
    if Process.whereis(Repo) == nil do
      []
    else
      sessions =
        Repo.all(
          from(s in PeerSession,
            where:
              s.device_uid in ^device_ids and not is_nil(s.interface_uid) and
                s.interface_join_status == "matched",
            select: %{
              device_uid: s.device_uid,
              interface_uid: s.interface_uid,
              peer_asn: s.peer_asn,
              state: s.state,
              confidence: s.confidence,
              last_transition_at: s.last_transition_at,
              last_reason: s.last_reason
            }
          )
        )

      if sessions == [] do
        []
      else
        iface_names =
          from(i in Interface,
            where: i.device_id in ^device_ids,
            select: {{i.device_id, i.interface_uid}, i.if_name}
          )
          |> Repo.all()
          |> Map.new()

        Enum.map(sessions, fn s ->
          if_name = Map.get(iface_names, {s.device_uid, s.interface_uid})
          Map.put(s, :if_name, if_name)
        end)
      end
    end
  end

  defp match_edge_bmp_sessions(sessions, device_id, edge_if_name, upstream_asn)
       when is_list(sessions) and is_integer(upstream_asn) do
    Enum.filter(sessions, fn session ->
      s_dev = normalize_str(field(session, "device_uid", :device_uid))
      s_asn = normalize_int(field(session, "peer_asn", :peer_asn))
      s_if_name = normalize_str(field(session, "if_name", :if_name))
      s_if_uid = normalize_str(field(session, "interface_uid", :interface_uid))

      s_dev == device_id and s_asn == upstream_asn and
        (is_nil(edge_if_name) or s_if_name == edge_if_name or s_if_uid == edge_if_name)
    end)
  end

  defp match_edge_bmp_sessions(_sessions, _device_id, _edge_if_name, _upstream_asn), do: []

  defp parse_asn_id("asn:" <> rest), do: normalize_int(rest)
  defp parse_asn_id(_), do: nil

  defp normalize_egress_device(device) when is_map(device) do
    case normalize_str(field(device, "id", :id)) do
      nil ->
        []

      id ->
        [
          %{
            id: id,
            kind: normalize_str(field(device, "kind", :kind)) || "Device",
            label: normalize_str(field(device, "label", :label)),
            ip: normalize_str(field(device, "ip", :ip)),
            if_name: normalize_str(field(device, "if_name", :if_name)),
            if_index: normalize_int(field(device, "if_index", :if_index)),
            egress_source: normalize_str(field(device, "egress_source", :egress_source)),
            port_speed_mbps: normalize_int(field(device, "port_speed_mbps", :port_speed_mbps))
          }
        ]
    end
  end

  defp normalize_egress_device(_), do: []

  defp normalize_external_node(node) when is_map(node) do
    case normalize_str(field(node, "id", :id)) do
      nil ->
        []

      id ->
        [
          %{
            id: id,
            kind: normalize_str(field(node, "kind", :kind)) || "External",
            label: normalize_str(field(node, "label", :label)),
            asn: normalize_int(field(node, "asn", :asn)),
            region: normalize_str(field(node, "region", :region)),
            ip: normalize_str(field(node, "ip", :ip)),
            rpki_state: normalize_str(field(node, "rpki_state", :rpki_state)),
            rtbh_active: normalize_bool(field(node, "rtbh_active", :rtbh_active)),
            outage_state: normalize_str(field(node, "outage_state", :outage_state)),
            port_speed_mbps: normalize_int(field(node, "port_speed_mbps", :port_speed_mbps)),
            metro: normalize_str(field(node, "metro", :metro)),
            iata: normalize_str(field(node, "iata", :iata)),
            country_code: normalize_str(field(node, "country_code", :country_code)),
            irr_status: normalize_str(field(node, "irr_status", :irr_status))
          }
        ]
    end
  end

  defp normalize_external_node(_), do: []

  defp normalize_edge(edge) when is_map(edge) do
    with src_id when is_binary(src_id) <- normalize_str(field(edge, "src_id", :src_id)),
         dst_id when is_binary(dst_id) <- normalize_str(field(edge, "dst_id", :dst_id)) do
      egress_primary =
        case normalize_bool(field(edge, "egress_primary", :egress_primary)) do
          nil -> true
          val -> val
        end

      [
        %{
          src_id: src_id,
          dst_id: dst_id,
          kind: normalize_str(field(edge, "kind", :kind)) || "EGRESSES_TO",
          border_asn: normalize_int(field(edge, "border_asn", :border_asn)),
          as_boundary_confidence: normalize_float(field(edge, "as_boundary_confidence", :as_boundary_confidence)),
          avg_rtt_us: normalize_int(field(edge, "avg_rtt_us", :avg_rtt_us)),
          loss_pct: normalize_float(field(edge, "loss_pct", :loss_pct)),
          port_speed_mbps: normalize_int(field(edge, "port_speed_mbps", :port_speed_mbps)),
          if_name: normalize_str(field(edge, "if_name", :if_name)),
          if_index: normalize_int(field(edge, "if_index", :if_index)),
          egress_source: normalize_str(field(edge, "egress_source", :egress_source)),
          egress_primary: egress_primary,
          last_seen: normalize_str(field(edge, "last_seen", :last_seen))
        }
      ]
    else
      _ -> []
    end
  end

  defp normalize_edge(_), do: []

  defp field(map, str_key, atom_key, default \\ nil) do
    case Map.fetch(map, str_key) do
      {:ok, val} -> val
      :error -> Map.get(map, atom_key, default)
    end
  end

  defp normalize_str(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_str(val) when is_atom(val) and not is_nil(val), do: Atom.to_string(val)
  defp normalize_str(_), do: nil

  defp normalize_int(val) when is_integer(val), do: val

  defp normalize_int(val) when is_float(val) do
    if val == Float.round(val), do: trunc(val)
  end

  defp normalize_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp normalize_int(_), do: nil

  defp normalize_float(val) when is_float(val), do: val
  defp normalize_float(val) when is_integer(val), do: val / 1.0

  defp normalize_float(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp normalize_float(_), do: nil

  defp normalize_bool(val) when is_boolean(val), do: val
  defp normalize_bool(_), do: nil

  defp truthy_bool(true), do: true
  defp truthy_bool(_), do: false
end
