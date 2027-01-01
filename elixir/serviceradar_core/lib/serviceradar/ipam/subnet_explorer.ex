defmodule ServiceRadar.IPAM.SubnetExplorer do
  @moduledoc """
  Correlates current configured interface CIDRs (`network_config_interface_facts`
  on the latest revision per device), actual assigned interface IPs
  (`platform.discovered_interfaces`), observed ARP/NDP-only hosts
  (`platform.device_arp_entries`), FDB switchport observations
  (`platform.device_fdb_entries`), and routing peer evidence
  (`platform.routing_bgp_peers`, `platform.routing_igp_adjacencies`) into
  observed IPv4/IPv6 address-space tracks with an exact binary CIDR calculator.
  """

  alias ServiceRadar.IPAM.SubnetExplorer.Cidr
  alias ServiceRadar.IPAM.SubnetExplorer.Store
  alias ServiceRadar.NetworkDiscovery.L2Inventory.Mac
  alias ServiceRadar.Repo

  @default_limit 100
  @max_limit 500

  @type cidr_info :: Cidr.cidr_info()

  @doc "Pure binary CIDR calculator supporting IPv4 and IPv6 prefixes."
  defdelegate calculate_cidr(raw), to: Cidr

  @doc "Returns true when `ip_str` falls within `cidr_str`."
  defdelegate ip_in_cidr?(ip_str, cidr_str), to: Cidr

  @doc """
  Correlates a CIDR track against assigned interface IPs, observed ARP/NDP
  entries, FDB switchports (list or pre-built MAC index map), and routing peers,
  separating allocated interface addresses from ARP-only hosts.
  """
  @spec classify_subnet(String.t(), [map()], [map()], [map()] | map(), [map()]) ::
          {:ok, map()} | {:error, :invalid_cidr}
  def classify_subnet(cidr, interface_rows, arp_rows, fdb_rows_or_index \\ [], routing_rows \\ []) do
    with {:ok, info} <- Cidr.calculate_cidr(cidr) do
      in_iface =
        interface_rows
        |> Enum.filter(fn row ->
          ip = row[:ip_address] || row["ip_address"]
          Cidr.usable_host_address?(ip, info)
        end)
        |> Enum.uniq_by(
          &{&1[:device_uid] || &1["device_uid"], &1[:if_name] || &1["if_name"],
           canonical_ip_key(&1[:ip_address] || &1["ip_address"])}
        )

      iface_ips = MapSet.new(in_iface, &canonical_ip_key(&1[:ip_address] || &1["ip_address"]))

      fdb_by_mac =
        if is_map(fdb_rows_or_index),
          do: fdb_rows_or_index,
          else: index_fdb_by_mac(fdb_rows_or_index)

      in_arp =
        Enum.filter(arp_rows, fn row ->
          ip = row[:ip_address] || row["ip_address"]
          Cidr.usable_host_address?(ip, info)
        end)

      arp_only_hosts =
        in_arp
        |> Enum.reject(fn row ->
          MapSet.member?(iface_ips, canonical_ip_key(row[:ip_address] || row["ip_address"]))
        end)
        |> Enum.uniq_by(&canonical_ip_key(&1[:ip_address] || &1["ip_address"]))
        |> Enum.map(fn row ->
          mac = Mac.canonicalize(row[:mac_address] || row["mac_address"] || "")
          switchports = Map.get(fdb_by_mac, mac, [])

          %{
            ip_address: canonical_ip_key(row[:ip_address] || row["ip_address"]),
            mac_address: mac,
            device_uid: row[:device_uid] || row["device_uid"],
            if_name: row[:if_name] || row["if_name"],
            vlan_id: row[:vlan_id] || row["vlan_id"],
            switchports:
              Enum.map(switchports, fn f ->
                %{
                  device_uid: f[:device_uid] || f["device_uid"],
                  if_name: f[:if_name] || f["if_name"],
                  vlan_id: f[:vlan_id] || f["vlan_id"]
                }
              end)
          }
        end)
        |> Enum.sort_by(& &1.ip_address)

      in_routing =
        routing_rows
        |> Enum.filter(fn row ->
          ip = row[:peer_ip] || row["peer_ip"] || row[:neighbor_ip] || row["neighbor_ip"]
          Cidr.usable_host_address?(ip, info)
        end)
        |> Enum.uniq_by(
          &{&1[:protocol] || &1["protocol"], &1[:device_uid] || &1["device_uid"],
           canonical_ip_key(
             &1[:peer_ip] || &1["peer_ip"] || &1[:neighbor_ip] || &1["neighbor_ip"]
           )}
        )

      observed_ips =
        iface_ips
        |> MapSet.union(
          MapSet.new(in_arp, &canonical_ip_key(&1[:ip_address] || &1["ip_address"]))
        )
        |> MapSet.union(
          MapSet.new(in_routing, fn r ->
            canonical_ip_key(r[:peer_ip] || r["peer_ip"] || r[:neighbor_ip] || r["neighbor_ip"])
          end)
        )

      observed_count = MapSet.size(observed_ips)

      utilization_pct =
        if info.usable_hosts > 0 do
          Float.round(min(observed_count / info.usable_hosts * 100.0, 100.0), 2)
        else
          0.0
        end

      {:ok,
       Map.merge(info, %{
         interface_count: length(in_iface),
         arp_count: length(in_arp),
         arp_only_count: length(arp_only_hosts),
         routing_count: length(in_routing),
         observed_count: observed_count,
         utilization_pct: utilization_pct,
         interfaces: in_iface,
         arp_only_hosts: arp_only_hosts,
         routing_entries: in_routing
       })}
    end
  end

  @doc """
  Explores observed subnets from CNPG using current config revisions, actual
  discovered interface IP addresses, ARP/NDP caches, FDB switchports, and
  routing peers. Keep the utilization aggregate separate from the bounded
  detail queries so their row limits do not cap host counts.
  """
  @spec explore(map() | keyword(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def explore(params \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    include_routing_details? = Keyword.get(opts, :include_routing_details, false) == true
    target_cidr = get_param(params, :cidr)
    search_query = get_param(params, :q)
    limit = clamp_limit(get_param(params, :limit))
    offset = clamp_offset(get_param(params, :offset))

    if is_binary(target_cidr) and String.trim(target_cidr) != "" do
      explore_single_cidr(repo, String.trim(target_cidr), search_query, include_routing_details?)
    else
      explore_fleet_cidrs(repo, search_query, limit, offset, include_routing_details?)
    end
  end

  @doc "Traces an IP or MAC address to its ARP, FDB switchport, VLAN, and device records."
  @spec trace_endpoint(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def trace_endpoint(query, opts \\ []) when is_binary(query) do
    repo = Keyword.get(opts, :repo, Repo)
    trimmed = String.trim(query)
    canonical_ip = Cidr.canonical_ip(trimmed)
    ip_needle = canonical_ip || String.downcase(trimmed)
    mac_needle = Mac.canonicalize(trimmed)

    sql_arp = """
    SELECT a.device_uid, d.hostname, a.vrf, a.ip_address, a.mac_address, a.if_name, a.vlan_id, a.observed_at
    FROM platform.device_arp_entries a
    LEFT JOIN platform.ocsf_devices d ON d.uid = a.device_uid
    WHERE lower(a.ip_address) = $1
       OR lower(a.mac_address) = $2
       OR (CASE WHEN $3::text IS NOT NULL AND a.ip_address ~ '^[0-9a-fA-F:.]+$'
                THEN a.ip_address::inet = $3::text::inet
                ELSE false END)
    ORDER BY a.observed_at DESC
    LIMIT 100
    """

    sql_fdb = """
    SELECT f.device_uid, d.hostname, f.vlan_id, v.name AS vlan_name, f.mac_address, f.if_name, f.observed_at
    FROM platform.device_fdb_entries f
    LEFT JOIN platform.ocsf_devices d ON d.uid = f.device_uid
    LEFT JOIN platform.device_vlans v ON v.device_uid = f.device_uid AND v.vlan_id = f.vlan_id
    WHERE lower(f.mac_address) = $2
       OR lower(f.mac_address) IN (
         SELECT lower(mac_address)
         FROM platform.device_arp_entries
         WHERE lower(ip_address) = $1
            OR (CASE WHEN $3::text IS NOT NULL AND ip_address ~ '^[0-9a-fA-F:.]+$'
                     THEN ip_address::inet = $3::text::inet
                     ELSE false END)
       )
    ORDER BY f.observed_at DESC
    LIMIT 100
    """

    with {:ok, arp_res} <- repo.query(sql_arp, [ip_needle, mac_needle, canonical_ip]),
         {:ok, fdb_res} <- repo.query(sql_fdb, [ip_needle, mac_needle, canonical_ip]) do
      {:ok,
       %{
         query: trimmed,
         arp_entries: Store.rows_to_maps(arp_res),
         switchports: Store.rows_to_maps(fdb_res)
       }}
    end
  end

  defp explore_single_cidr(repo, raw_cidr, search_query, include_routing_details?) do
    with {:ok, info} <- Cidr.calculate_cidr(raw_cidr),
         {:ok, matched?} <- Store.cidr_matches_search?(repo, info.cidr, search_query) do
      if matched? do
        with {:ok, iface_ips} <- Store.fetch_discovered_interface_ips(repo, info.cidr),
             {:ok, arp_rows} <- Store.fetch_arp_rows_for_cidr(repo, info.cidr),
             macs = extract_macs(arp_rows),
             {:ok, fdb_rows} <- Store.fetch_fdb_rows_for_macs(repo, macs),
             {:ok, routing_rows} <-
               maybe_fetch_routing_rows_for_cidr(repo, info.cidr, include_routing_details?),
             {:ok, counts_by_cidr} <- Store.fetch_utilization_counts_for_cidrs(repo, [info.cidr]),
             {:ok, track} <-
               classify_subnet(
                 info.cidr,
                 iface_ips,
                 arp_rows,
                 index_fdb_by_mac(fdb_rows),
                 routing_rows
               ) do
          {:ok, [apply_authoritative_counts(track, counts_by_cidr)]}
        end
      else
        {:ok, []}
      end
    end
  end

  defp explore_fleet_cidrs(repo, search_query, limit, offset, include_routing_details?) do
    with {:ok, cidrs} <- Store.fetch_current_cidrs(repo, search_query, limit, offset),
         {:ok, iface_ips} <- Store.fetch_discovered_interface_ips_for_cidrs(repo, cidrs),
         {:ok, arp_rows} <- Store.fetch_arp_rows_for_cidrs(repo, cidrs),
         macs = extract_macs(arp_rows),
         {:ok, fdb_rows} <- Store.fetch_fdb_rows_for_macs(repo, macs),
         {:ok, routing_rows} <-
           maybe_fetch_routing_rows_for_cidrs(repo, cidrs, include_routing_details?),
         {:ok, counts_by_cidr} <- Store.fetch_utilization_counts_for_cidrs(repo, cidrs) do
      fdb_index = index_fdb_by_mac(fdb_rows)

      tracks =
        Enum.flat_map(cidrs, fn cidr ->
          case classify_subnet(cidr, iface_ips, arp_rows, fdb_index, routing_rows) do
            {:ok, track} -> [apply_authoritative_counts(track, counts_by_cidr)]
            {:error, :invalid_cidr} -> []
          end
        end)

      {:ok, tracks}
    end
  end

  defp maybe_fetch_routing_rows_for_cidr(_repo, _cidr, false), do: {:ok, []}

  defp maybe_fetch_routing_rows_for_cidr(repo, cidr, true),
    do: Store.fetch_routing_rows_for_cidr(repo, cidr)

  defp maybe_fetch_routing_rows_for_cidrs(_repo, _cidrs, false), do: {:ok, []}

  defp maybe_fetch_routing_rows_for_cidrs(repo, cidrs, true),
    do: Store.fetch_routing_rows_for_cidrs(repo, cidrs)

  defp extract_macs(arp_rows) do
    arp_rows
    |> Enum.map(&Mac.canonicalize(&1["mac_address"]))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp apply_authoritative_counts(track, counts_by_cidr) do
    case Map.get(counts_by_cidr, track.cidr) do
      nil ->
        track

      counts ->
        utilization_pct =
          if track.usable_hosts > 0 do
            Float.round(min(counts.observed_count / track.usable_hosts * 100.0, 100.0), 2)
          else
            0.0
          end

        track
        |> Map.merge(counts)
        |> Map.put(:utilization_pct, utilization_pct)
    end
  end

  defp canonical_ip_key(ip) when is_binary(ip) do
    Cidr.canonical_ip(ip) || String.downcase(String.trim(ip))
  end

  defp canonical_ip_key(_), do: ""

  defp index_fdb_by_mac(fdb_rows) when is_list(fdb_rows) do
    Enum.group_by(fdb_rows, fn row ->
      Mac.canonicalize(row[:mac_address] || row["mac_address"] || "")
    end)
  end

  defp clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)

  defp clamp_limit(limit) when is_binary(limit) do
    case Integer.parse(String.trim(limit)) do
      {int, ""} when int > 0 -> min(int, @max_limit)
      _ -> @default_limit
    end
  end

  defp clamp_limit(_), do: @default_limit

  defp clamp_offset(offset) when is_integer(offset) and offset >= 0, do: offset

  defp clamp_offset(offset) when is_binary(offset) do
    case Integer.parse(String.trim(offset)) do
      {int, ""} when int >= 0 -> int
      _ -> 0
    end
  end

  defp clamp_offset(_), do: 0

  defp get_param(params, key) when is_list(params), do: Keyword.get(params, key)

  defp get_param(params, key) when is_map(params),
    do: Map.get(params, key) || Map.get(params, Atom.to_string(key))
end
