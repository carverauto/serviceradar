defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.EgressScope do
  @moduledoc """
  Loads this deployment's Internet egress scope (upstream ASNs, global egress
  interface prefixes/addresses, and ASN/prefix-to-device mappings) from CNPG and
  stitched Dgraph `EGRESSES_TO` and `INTERFACE_PREFIX` edges.

  Used server-side by `HorizonProxy` for scoped Horizon egress analyses and by
  the egress-only Horizon topology projector and prune sweep.
  """

  import Bitwise
  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Identity.Address
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.NetworkDiscovery.BmpSessions.PeerSession
  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadar.Repo

  require Logger

  @max_scope_entries 64

  @type t :: %{
          asns: [pos_integer()],
          prefixes: [String.t()],
          addresses: [String.t()],
          devices_by_asn: %{pos_integer() => [String.t()]},
          devices_by_prefix: %{String.t() => [String.t()]}
        }

  @spec empty() :: t()
  def empty do
    %{
      asns: [],
      prefixes: [],
      addresses: [],
      devices_by_asn: %{},
      devices_by_prefix: %{}
    }
  end

  @doc """
  Loads the current deployment egress scope from CNPG (`interface_settings`,
  matched `bmp_peer_sessions`, `discovered_interfaces`, `ocsf_devices` tags)
  and stitched Dgraph `EGRESSES_TO` edges when available.
  """
  @spec load(keyword()) :: {:ok, t()} | {:error, :egress_scope_unavailable}
  def load(opts \\ []) when is_list(opts) do
    case Keyword.get(opts, :scope_loader) do
      loader when is_function(loader, 0) ->
        run_scope_loader(loader)

      _ ->
        load_from_sources()
    end
  end

  @doc """
  Normalizes an egress scope map (sorting, deduplicating, and bounding lists to
  Horizon's 64-entry per-list limit).
  """
  @spec normalize(map()) :: t()
  def normalize(scope) when is_map(scope) do
    devices_by_asn =
      scope
      |> get_field(:devices_by_asn, %{})
      |> normalize_devices_by_asn()

    devices_by_prefix =
      scope
      |> get_field(:devices_by_prefix, %{})
      |> normalize_devices_by_prefix()

    asns =
      (get_field(scope, :asns, []) ++ Map.keys(devices_by_asn))
      |> Enum.flat_map(&parse_pos_asn/1)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.take(@max_scope_entries)

    prefixes =
      (get_field(scope, :prefixes, []) ++ Map.keys(devices_by_prefix))
      |> Enum.flat_map(&normalize_global_cidr/1)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.take(@max_scope_entries)

    addresses =
      scope
      |> get_field(:addresses, [])
      |> Enum.flat_map(&normalize_global_ip/1)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.take(@max_scope_entries)

    %{
      asns: asns,
      prefixes: prefixes,
      addresses: addresses,
      devices_by_asn: devices_by_asn,
      devices_by_prefix: devices_by_prefix
    }
  end

  def normalize(_), do: empty()

  @doc """
  Builds an egress scope from raw candidate collections (used by CNPG loading
  and unit tests).
  """
  @spec build_from_candidates(map()) :: t()
  def build_from_candidates(candidates) when is_map(candidates) do
    devices = Map.get(candidates, :devices, [])
    interfaces = Map.get(candidates, :interfaces, [])
    settings = Map.get(candidates, :interface_settings, [])
    bmp_sessions = Map.get(candidates, :bmp_sessions, [])

    acc = %{
      asns: MapSet.new(),
      prefixes: MapSet.new(),
      addresses: MapSet.new(),
      devices_by_asn: %{},
      devices_by_prefix: %{},
      egress_interfaces: MapSet.new(),
      egress_devices: MapSet.new()
    }

    acc =
      Enum.reduce(settings, acc, fn setting, state ->
        if get_field(setting, :internet_egress) == true do
          device_id = non_blank(get_field(setting, :device_id))
          interface_uid = non_blank(get_field(setting, :interface_uid))

          state
          |> put_egress_interface(device_id, interface_uid)
          |> put_device_asn(device_id, get_field(setting, :egress_upstream_asn))
        else
          state
        end
      end)

    acc =
      Enum.reduce(bmp_sessions, acc, fn session, state ->
        join_status = non_blank(get_field(session, :interface_join_status))
        device_uid = non_blank(get_field(session, :device_uid))
        interface_uid = non_blank(get_field(session, :interface_uid))

        if device_uid != nil and interface_uid != nil and
             (is_nil(join_status) or join_status == "matched") do
          state
          |> put_egress_interface(device_uid, interface_uid)
          |> put_device_asn(device_uid, get_field(session, :peer_asn))
        else
          state
        end
      end)

    acc =
      Enum.reduce(devices, acc, fn device, state ->
        device_id = non_blank(get_field(device, :uid))
        tags = get_field(device, :tags) || %{}

        if truthy_tag?(map_field(tags, "internet_egress")) do
          state
          |> put_egress_device(device_id)
          |> put_device_asn(device_id, map_field(tags, "egress_upstream_asn"))
        else
          state
        end
      end)

    acc =
      Enum.reduce(interfaces, acc, fn iface, state ->
        device_id = non_blank(get_field(iface, :device_id))
        interface_uid = non_blank(get_field(iface, :interface_uid))

        if egress_interface?(
             device_id,
             interface_uid,
             state.egress_interfaces,
             state.egress_devices
           ) do
          raw_ips = interface_ip_candidates(iface)

          Enum.reduce(raw_ips, state, fn raw, inner ->
            inner =
              case normalize_global_ip(raw) do
                [ip] -> %{inner | addresses: MapSet.put(inner.addresses, ip)}
                [] -> inner
              end

            case normalize_global_cidr(raw) do
              [cidr] ->
                inner
                |> Map.update!(:prefixes, &MapSet.put(&1, cidr))
                |> put_device_prefix(device_id, cidr)

              [] ->
                inner
            end
          end)
        else
          state
        end
      end)

    normalize(%{
      asns: MapSet.to_list(acc.asns),
      prefixes: MapSet.to_list(acc.prefixes),
      addresses: MapSet.to_list(acc.addresses),
      devices_by_asn: acc.devices_by_asn,
      devices_by_prefix: acc.devices_by_prefix
    })
  end

  defp run_scope_loader(loader) do
    case loader.() do
      {:ok, %{} = scope} ->
        {:ok, normalize(scope)}

      {:error, reason} ->
        Logger.warning("EgressScope loader failed: #{inspect(reason)}")
        {:error, :egress_scope_unavailable}

      %{} = scope ->
        {:ok, normalize(scope)}

      other ->
        Logger.warning("EgressScope loader returned unexpected value: #{inspect(other)}")
        {:error, :egress_scope_unavailable}
    end
  rescue
    e ->
      Logger.warning("EgressScope loader raised: #{Exception.message(e)}")
      {:error, :egress_scope_unavailable}
  end

  defp load_from_sources do
    case load_from_cnpg() do
      {:ok, cnpg_scope} ->
        case load_from_graph() do
          {:ok, graph_scope} -> {:ok, merge(cnpg_scope, graph_scope)}
          {:error, _reason} -> {:ok, cnpg_scope}
        end

      {:error, _reason} ->
        {:error, :egress_scope_unavailable}
    end
  end

  defp load_from_cnpg do
    if Process.whereis(Repo) == nil do
      Logger.warning("EgressScope CNPG load failed: Repo is not running")
      {:error, :repo_not_started}
    else
      interface_settings =
        Repo.all(
          from(s in InterfaceSettings,
            where: s.internet_egress == true,
            select: %{
              device_id: s.device_id,
              interface_uid: s.interface_uid,
              internet_egress: s.internet_egress,
              egress_upstream_asn: s.egress_upstream_asn
            }
          )
        )

      bmp_sessions =
        Repo.all(
          from(s in PeerSession,
            where:
              not is_nil(s.device_uid) and not is_nil(s.interface_uid) and
                s.interface_join_status == "matched",
            select: %{
              device_uid: s.device_uid,
              interface_uid: s.interface_uid,
              peer_asn: s.peer_asn,
              interface_join_status: s.interface_join_status
            }
          )
        )

      devices =
        Repo.all(
          from(d in Device,
            where:
              is_nil(d.deleted_at) and
                fragment("? ->> 'internet_egress' IN ('true', '1', 'yes', 'on')", d.tags),
            select: %{uid: d.uid, tags: d.tags}
          )
        )

      egress_device_ids =
        devices
        |> Enum.map(&non_blank(&1.uid))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      egress_interface_pairs =
        (Enum.map(interface_settings, &{non_blank(&1.device_id), non_blank(&1.interface_uid)}) ++
           Enum.map(bmp_sessions, &{non_blank(&1.device_uid), non_blank(&1.interface_uid)}))
        |> Enum.filter(fn {device_id, interface_uid} ->
          device_id != nil and interface_uid != nil
        end)
        |> Enum.uniq()

      interfaces = load_egress_interfaces(egress_device_ids, egress_interface_pairs)

      {:ok,
       build_from_candidates(%{
         devices: devices,
         interfaces: interfaces,
         interface_settings: interface_settings,
         bmp_sessions: bmp_sessions
       })}
    end
  rescue
    e ->
      Logger.warning("EgressScope CNPG load failed: #{Exception.message(e)}")
      {:error, :cnpg_unavailable}
  catch
    :exit, reason ->
      Logger.warning("EgressScope CNPG load exited: #{inspect(reason)}")
      {:error, :cnpg_unavailable}
  end

  defp load_egress_interfaces([], []), do: []

  defp load_egress_interfaces(egress_device_ids, egress_interface_pairs) do
    pair_device_ids = Enum.map(egress_interface_pairs, &elem(&1, 0))
    pair_interface_uids = Enum.map(egress_interface_pairs, &elem(&1, 1))
    all_device_ids = Enum.uniq(egress_device_ids ++ pair_device_ids)

    base =
      from(i in Interface,
        where: i.device_id in ^all_device_ids,
        select: %{
          device_id: i.device_id,
          interface_uid: i.interface_uid,
          ip_addresses: i.ip_addresses,
          metadata: i.metadata
        }
      )

    query =
      cond do
        egress_device_ids != [] and egress_interface_pairs != [] ->
          from(i in base,
            where:
              i.device_id in ^egress_device_ids or
                fragment(
                  "(?, ?) IN (SELECT * FROM unnest(?::text[], ?::text[]))",
                  i.device_id,
                  i.interface_uid,
                  ^pair_device_ids,
                  ^pair_interface_uids
                )
          )

        egress_device_ids != [] ->
          base

        true ->
          from(i in base,
            where:
              fragment(
                "(?, ?) IN (SELECT * FROM unnest(?::text[], ?::text[]))",
                i.device_id,
                i.interface_uid,
                ^pair_device_ids,
                ^pair_interface_uids
              )
          )
      end

    Repo.all(query)
  end

  defp load_from_graph do
    case TopologyGraph.egress_topology(max_hops: 1, limit: 200) do
      {:ok, raw} when is_map(raw) ->
        edges = raw |> get_field(:edges, []) |> List.wrap()
        nodes = raw |> get_field(:external_nodes, []) |> List.wrap()
        nodes_by_id = Map.new(nodes, fn n -> {non_blank(get_field(n, :id)), n} end)

        acc = %{
          asns: [],
          prefixes: [],
          addresses: [],
          devices_by_asn: %{},
          devices_by_prefix: %{}
        }

        acc =
          Enum.reduce(edges, acc, fn edge, state ->
            src_id = non_blank(get_field(edge, :src_id))
            dst_id = non_blank(get_field(edge, :dst_id))
            kind = non_blank(get_field(edge, :kind))

            cond do
              kind == "EGRESSES_TO" and src_id != nil and dst_id != nil ->
                asn =
                  get_field(edge, :border_asn) ||
                    parse_asn_id(dst_id) ||
                    get_field(Map.get(nodes_by_id, dst_id, %{}), :asn)

                put_device_asn_list(state, src_id, asn)

              kind == "INTERFACE_PREFIX" and src_id != nil and dst_id != nil ->
                put_device_prefix_list(state, src_id, dst_id)

              true ->
                state
            end
          end)

        {:ok, normalize(acc)}

      {:error, :graph_store_unavailable} ->
        {:error, :graph_store_unavailable}

      {:error, reason} ->
        Logger.warning("EgressScope graph load failed: #{inspect(reason)}")
        {:error, reason}

      other ->
        Logger.warning("EgressScope graph load returned unexpected result: #{inspect(other)}")
        {:error, :invalid_graph_response}
    end
  rescue
    e ->
      Logger.warning("EgressScope graph load raised: #{Exception.message(e)}")
      {:error, :graph_unavailable}
  catch
    :exit, reason ->
      Logger.warning("EgressScope graph load exited: #{inspect(reason)}")
      {:error, :graph_unavailable}
  end

  defp put_egress_interface(state, device_id, interface_uid)
       when is_binary(device_id) and is_binary(interface_uid) do
    %{state | egress_interfaces: MapSet.put(state.egress_interfaces, {device_id, interface_uid})}
  end

  defp put_egress_interface(state, _device_id, _interface_uid), do: state

  defp put_egress_device(state, device_id) when is_binary(device_id) do
    %{state | egress_devices: MapSet.put(state.egress_devices, device_id)}
  end

  defp put_egress_device(state, _device_id), do: state

  defp egress_interface?(device_id, interface_uid, egress_interfaces, egress_devices)
       when is_binary(device_id) do
    MapSet.member?(egress_devices, device_id) or
      (is_binary(interface_uid) and MapSet.member?(egress_interfaces, {device_id, interface_uid}))
  end

  defp egress_interface?(_device_id, _interface_uid, _egress_interfaces, _egress_devices),
    do: false

  defp merge(a, b) do
    normalize(%{
      asns: a.asns ++ b.asns,
      prefixes: a.prefixes ++ b.prefixes,
      addresses: a.addresses ++ b.addresses,
      devices_by_asn:
        Map.merge(a.devices_by_asn, b.devices_by_asn, fn _k, v1, v2 -> v1 ++ v2 end),
      devices_by_prefix:
        Map.merge(a.devices_by_prefix, b.devices_by_prefix, fn _k, v1, v2 -> v1 ++ v2 end)
    })
  end

  defp put_device_asn(state, device_id, raw_asn) do
    case parse_pos_asn(raw_asn) do
      [asn] ->
        state = %{state | asns: MapSet.put(state.asns, asn)}

        if is_binary(device_id) and device_id != "" do
          %{
            state
            | devices_by_asn:
                Map.update(state.devices_by_asn, asn, [device_id], &[device_id | &1])
          }
        else
          state
        end

      [] ->
        state
    end
  end

  defp put_device_asn_list(state, device_id, raw_asn) do
    case parse_pos_asn(raw_asn) do
      [asn] ->
        %{
          state
          | asns: [asn | state.asns],
            devices_by_asn: Map.update(state.devices_by_asn, asn, [device_id], &[device_id | &1])
        }

      [] ->
        state
    end
  end

  defp put_device_prefix(state, device_id, cidr) when is_binary(device_id) and device_id != "" do
    %{
      state
      | devices_by_prefix:
          Map.update(state.devices_by_prefix, cidr, [device_id], &[device_id | &1])
    }
  end

  defp put_device_prefix(state, _device_id, _cidr), do: state

  defp put_device_prefix_list(state, device_id, raw_cidr) do
    case normalize_global_cidr(raw_cidr) do
      [cidr] ->
        %{
          state
          | prefixes: [cidr | state.prefixes],
            devices_by_prefix:
              Map.update(state.devices_by_prefix, cidr, [device_id], &[device_id | &1])
        }

      [] ->
        state
    end
  end

  defp normalize_devices_by_asn(map) when is_map(map) do
    Enum.reduce(map, %{}, fn {k, vals}, acc ->
      case parse_pos_asn(k) do
        [asn] ->
          ids =
            vals
            |> List.wrap()
            |> Enum.map(&non_blank/1)
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()
            |> Enum.sort()

          if ids == [], do: acc, else: Map.put(acc, asn, ids)

        [] ->
          acc
      end
    end)
  end

  defp normalize_devices_by_asn(_), do: %{}

  defp normalize_devices_by_prefix(map) when is_map(map) do
    Enum.reduce(map, %{}, fn {k, vals}, acc ->
      case normalize_global_cidr(k) do
        [cidr] ->
          ids =
            vals
            |> List.wrap()
            |> Enum.map(&non_blank/1)
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()
            |> Enum.sort()

          if ids == [], do: acc, else: Map.put(acc, cidr, ids)

        [] ->
          acc
      end
    end)
  end

  defp normalize_devices_by_prefix(_), do: %{}

  defp parse_pos_asn(asn) when is_integer(asn) and asn > 0 and asn <= 4_294_967_295, do: [asn]

  defp parse_pos_asn(raw) when is_binary(raw) do
    cleaned =
      raw
      |> String.trim()
      |> String.replace(~r/^(?:asn:|as)/i, "")
      |> String.trim()

    case Integer.parse(cleaned) do
      {asn, ""} when asn > 0 and asn <= 4_294_967_295 -> [asn]
      _ -> []
    end
  end

  defp parse_pos_asn(_), do: []

  defp parse_asn_id("asn:" <> rest), do: rest |> parse_pos_asn() |> List.first()
  defp parse_asn_id(_), do: nil

  defp interface_ip_candidates(iface) do
    ips =
      case get_field(iface, :ip_addresses) do
        list when is_list(list) -> list
        _ -> []
      end

    meta_cidrs =
      case get_field(iface, :metadata) do
        %{} = meta ->
          case Map.get(meta, "ip_cidrs") || Map.get(meta, :ip_cidrs) do
            str when is_binary(str) -> String.split(str, ",", trim: true)
            list when is_list(list) -> list
            _ -> []
          end

        _ ->
          []
      end

    ips ++ meta_cidrs
  end

  defp normalize_global_ip(raw) when is_binary(raw) do
    ip =
      raw
      |> String.trim()
      |> String.split("/", parts: 2)
      |> hd()
      |> String.split("%", parts: 2)
      |> hd()
      |> String.trim()

    if ip != "" and Address.classify(ip) == :global do
      case :inet.parse_strict_address(String.to_charlist(ip)) do
        {:ok, addr} -> [addr |> :inet.ntoa() |> to_string()]
        _ -> []
      end
    else
      []
    end
  end

  defp normalize_global_ip(_), do: []

  defp normalize_global_cidr(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    with [ip_part, len_part] <- String.split(trimmed, "/", parts: 2),
         clean_ip = ip_part |> String.split("%", parts: 2) |> hd() |> String.trim(),
         true <- clean_ip != "" and Address.classify(clean_ip) == :global,
         {len, ""} <- Integer.parse(String.trim(len_part)),
         {:ok, addr} <- :inet.parse_strict_address(String.to_charlist(clean_ip)),
         {:ok, masked} <- mask_cidr(addr, len) do
      [masked]
    else
      _ -> []
    end
  end

  defp normalize_global_cidr(_), do: []

  defp mask_cidr({a, b, c, d}, len) when len >= 1 and len <= 32 do
    int = a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d
    mask = bnot((1 <<< (32 - len)) - 1) &&& 0xFFFFFFFF
    net = int &&& mask
    addr = {net >>> 24 &&& 0xFF, net >>> 16 &&& 0xFF, net >>> 8 &&& 0xFF, net &&& 0xFF}
    {:ok, "#{:inet.ntoa(addr)}/#{len}"}
  end

  defp mask_cidr(v6, len) when tuple_size(v6) == 8 and len >= 1 and len <= 128 do
    int =
      v6
      |> Tuple.to_list()
      |> Enum.reduce(0, fn word, acc -> acc <<< 16 ||| word end)

    all_ones = (1 <<< 128) - 1
    mask = bnot((1 <<< (128 - len)) - 1) &&& all_ones
    net = int &&& mask

    for_result =
      for shift <- [112, 96, 80, 64, 48, 32, 16, 0] do
        net >>> shift &&& 0xFFFF
      end

    addr = List.to_tuple(for_result)

    {:ok, "#{:inet.ntoa(addr)}/#{len}"}
  end

  defp mask_cidr(_, _), do: :error

  defp truthy_tag?(val) when val in [true, "true", "1", "yes", "on"], do: true
  defp truthy_tag?(_), do: false

  defp map_field(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(map, key)
  end

  defp map_field(_, _), do: nil

  defp get_field(map, key, default \\ nil) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end

  defp non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_), do: nil
end
