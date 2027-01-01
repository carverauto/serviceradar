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

  import Bitwise

  alias ServiceRadar.NetworkDiscovery.L2Inventory.Mac
  alias ServiceRadar.Repo

  @default_limit 100
  @max_limit 500

  @type cidr_info :: %{
          cidr: String.t(),
          family: 4 | 6,
          prefix_len: non_neg_integer(),
          network_address: String.t(),
          broadcast_address: String.t() | nil,
          first_host: String.t(),
          last_host: String.t(),
          total_addresses: non_neg_integer(),
          usable_hosts: non_neg_integer(),
          network_bits: String.t(),
          netmask: String.t() | nil
        }

  @doc """
  Pure binary CIDR calculator supporting IPv4 and IPv6 prefixes.
  """
  @spec calculate_cidr(String.t()) :: {:ok, cidr_info()} | {:error, :invalid_cidr}
  def calculate_cidr(raw) when is_binary(raw) do
    with [ip_str, len_str] <- raw |> String.trim() |> String.split("/", parts: 2),
         {:ok, ip_tuple} <- :inet.parse_address(String.to_charlist(ip_str)),
         {prefix_len, ""} <- Integer.parse(len_str) do
      case ip_tuple do
        {_, _, _, _} when prefix_len in 0..32 ->
          {:ok, ipv4_cidr_info(ip_tuple, prefix_len)}

        {_, _, _, _, _, _, _, _} when prefix_len in 0..128 ->
          {:ok, ipv6_cidr_info(ip_tuple, prefix_len)}

        _ ->
          {:error, :invalid_cidr}
      end
    else
      _ -> {:error, :invalid_cidr}
    end
  end

  def calculate_cidr(_), do: {:error, :invalid_cidr}

  @doc "Returns true when `ip_str` falls within `cidr_str`."
  @spec ip_in_cidr?(String.t(), String.t()) :: boolean()
  def ip_in_cidr?(ip_str, cidr_str) when is_binary(ip_str) and is_binary(cidr_str) do
    with [net_str, len_str] <- cidr_str |> String.trim() |> String.split("/", parts: 2),
         {:ok, ip_tuple} <- :inet.parse_address(String.to_charlist(String.trim(ip_str))),
         {:ok, net_tuple} <- :inet.parse_address(String.to_charlist(String.trim(net_str))),
         {prefix_len, ""} <- Integer.parse(len_str),
         true <- tuple_size(ip_tuple) == tuple_size(net_tuple) do
      bits = if tuple_size(ip_tuple) == 4, do: 32, else: 128

      if prefix_len in 0..bits do
        mask = mask_int(bits, prefix_len)
        (tuple_to_int(ip_tuple) &&& mask) == (tuple_to_int(net_tuple) &&& mask)
      else
        false
      end
    else
      _ -> false
    end
  end

  def ip_in_cidr?(_, _), do: false

  @doc """
  Correlates a CIDR track against assigned interface IPs, observed ARP/NDP
  entries, FDB switchports (list or pre-built MAC index map), and routing peers,
  separating allocated interface addresses from ARP-only hosts.
  """
  @spec classify_subnet(String.t(), [map()], [map()], [map()] | map(), [map()]) ::
          {:ok, map()} | {:error, :invalid_cidr}
  def classify_subnet(cidr, interface_rows, arp_rows, fdb_rows_or_index \\ [], routing_rows \\ []) do
    with {:ok, info} <- calculate_cidr(cidr) do
      in_iface =
        interface_rows
        |> Enum.filter(fn row ->
          ip = row[:ip_address] || row["ip_address"]
          usable_host_address?(ip, info)
        end)
        |> Enum.uniq_by(
          &{&1[:device_uid] || &1["device_uid"], &1[:if_name] || &1["if_name"],
           &1[:ip_address] || &1["ip_address"]}
        )

      iface_ips = MapSet.new(in_iface, &(&1[:ip_address] || &1["ip_address"]))

      fdb_by_mac =
        if is_map(fdb_rows_or_index) do
          fdb_rows_or_index
        else
          index_fdb_by_mac(fdb_rows_or_index)
        end

      in_arp =
        Enum.filter(arp_rows, fn row ->
          ip = row[:ip_address] || row["ip_address"]
          usable_host_address?(ip, info)
        end)

      arp_only_hosts =
        in_arp
        |> Enum.reject(fn row ->
          ip = row[:ip_address] || row["ip_address"]
          MapSet.member?(iface_ips, ip)
        end)
        |> Enum.uniq_by(&(&1[:ip_address] || &1["ip_address"]))
        |> Enum.map(fn row ->
          mac = Mac.canonicalize(row[:mac_address] || row["mac_address"] || "")
          switchports = Map.get(fdb_by_mac, mac, [])

          %{
            ip_address: row[:ip_address] || row["ip_address"],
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
          usable_host_address?(ip, info)
        end)
        |> Enum.uniq_by(
          &{&1[:protocol] || &1["protocol"], &1[:device_uid] || &1["device_uid"],
           &1[:peer_ip] || &1["peer_ip"] || &1[:neighbor_ip] || &1["neighbor_ip"]}
        )

      observed_ips =
        iface_ips
        |> MapSet.union(MapSet.new(in_arp, &(&1[:ip_address] || &1["ip_address"])))
        |> MapSet.union(
          MapSet.new(in_routing, fn r ->
            r[:peer_ip] || r["peer_ip"] || r[:neighbor_ip] || r["neighbor_ip"]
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
      explore_single_cidr(
        repo,
        String.trim(target_cidr),
        search_query,
        include_routing_details?
      )
    else
      explore_fleet_cidrs(repo, search_query, limit, offset, include_routing_details?)
    end
  end

  defp explore_single_cidr(repo, raw_cidr, search_query, include_routing_details?) do
    with {:ok, info} <- calculate_cidr(raw_cidr),
         {:ok, iface_ips} <- fetch_discovered_interface_ips(repo, info.cidr),
         {:ok, arp_rows} <- fetch_arp_rows_for_cidr(repo, info.cidr),
         macs =
           arp_rows
           |> Enum.map(&Mac.canonicalize(&1["mac_address"]))
           |> Enum.reject(&(&1 == ""))
           |> Enum.uniq(),
         {:ok, fdb_rows} <- fetch_fdb_rows_for_macs(repo, macs),
         {:ok, routing_rows} <-
           maybe_fetch_routing_rows_for_cidr(repo, info.cidr, include_routing_details?),
         {:ok, counts_by_cidr} <- fetch_utilization_counts_for_cidrs(repo, [info.cidr]),
         {:ok, track} <-
           classify_subnet(
             info.cidr,
             iface_ips,
             arp_rows,
             index_fdb_by_mac(fdb_rows),
             routing_rows
           ) do
      {:ok, filter_tracks([apply_authoritative_counts(track, counts_by_cidr)], search_query)}
    end
  end

  defp explore_fleet_cidrs(repo, search_query, limit, offset, include_routing_details?) do
    with {:ok, cidrs} <- fetch_current_cidrs(repo, search_query, limit, offset),
         {:ok, iface_ips} <- fetch_discovered_interface_ips_for_cidrs(repo, cidrs),
         {:ok, arp_rows} <- fetch_arp_rows_for_cidrs(repo, cidrs),
         macs =
           arp_rows
           |> Enum.map(&Mac.canonicalize(&1["mac_address"]))
           |> Enum.reject(&(&1 == ""))
           |> Enum.uniq(),
         {:ok, fdb_rows} <- fetch_fdb_rows_for_macs(repo, macs),
         {:ok, routing_rows} <-
           maybe_fetch_routing_rows_for_cidrs(repo, cidrs, include_routing_details?),
         {:ok, counts_by_cidr} <- fetch_utilization_counts_for_cidrs(repo, cidrs) do
      fdb_index = index_fdb_by_mac(fdb_rows)

      tracks =
        cidrs
        |> Enum.flat_map(fn cidr ->
          case classify_subnet(cidr, iface_ips, arp_rows, fdb_index, routing_rows) do
            {:ok, track} -> [apply_authoritative_counts(track, counts_by_cidr)]
            {:error, :invalid_cidr} -> []
          end
        end)
        |> filter_tracks(search_query)

      {:ok, tracks}
    end
  end

  defp maybe_fetch_routing_rows_for_cidr(_repo, _cidr, false), do: {:ok, []}

  defp maybe_fetch_routing_rows_for_cidr(repo, cidr, true),
    do: fetch_routing_rows_for_cidr(repo, cidr)

  defp maybe_fetch_routing_rows_for_cidrs(_repo, _cidrs, false), do: {:ok, []}

  defp maybe_fetch_routing_rows_for_cidrs(repo, cidrs, true),
    do: fetch_routing_rows_for_cidrs(repo, cidrs)

  @doc "Traces an IP or MAC address to its ARP, FDB switchport, VLAN, and device records."
  @spec trace_endpoint(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def trace_endpoint(query, opts \\ []) when is_binary(query) do
    repo = Keyword.get(opts, :repo, Repo)
    trimmed = String.trim(query)
    ip_needle = String.downcase(trimmed)
    mac_needle = Mac.canonicalize(trimmed)

    sql_arp = """
    SELECT a.device_uid, d.hostname, a.vrf, a.ip_address, a.mac_address, a.if_name, a.vlan_id, a.observed_at
    FROM platform.device_arp_entries a
    LEFT JOIN platform.ocsf_devices d ON d.uid = a.device_uid
    WHERE lower(a.ip_address) = $1 OR lower(a.mac_address) = $2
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
         SELECT lower(mac_address) FROM platform.device_arp_entries WHERE lower(ip_address) = $1
       )
    ORDER BY f.observed_at DESC
    LIMIT 100
    """

    with {:ok, arp_res} <- repo.query(sql_arp, [ip_needle, mac_needle]),
         {:ok, fdb_res} <- repo.query(sql_fdb, [ip_needle, mac_needle]) do
      {:ok,
       %{
         query: trimmed,
         arp_entries: rows_to_maps(arp_res),
         switchports: rows_to_maps(fdb_res)
       }}
    end
  end

  defp fetch_current_cidrs(repo, search_query, limit, offset) do
    trimmed =
      if is_binary(search_query) do
        String.trim(search_query)
      else
        ""
      end

    q_filter = if trimmed != "", do: "%#{String.downcase(trimmed)}%"

    mac_filter =
      case mac_search_hex(trimmed) do
        nil -> nil
        hex -> "%#{hex}%"
      end

    sql = """
    WITH latest_revisions AS (
      SELECT DISTINCT ON (device_uid) id
      FROM platform.network_config_revisions
      ORDER BY device_uid, retrieved_at DESC NULLS LAST, inserted_at DESC
    ),
    raw_prefixes AS (
      SELECT ipv4_prefix AS prefix
      FROM platform.network_config_interface_facts f
      JOIN latest_revisions r ON r.id = f.revision_id
      WHERE ipv4_prefix IS NOT NULL AND ipv4_prefix <> ''
        AND ipv4_prefix ~ '^([0-9]{1,3}\\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$'
      UNION
      SELECT ipv6_prefix AS prefix
      FROM platform.network_config_interface_facts f
      JOIN latest_revisions r ON r.id = f.revision_id
      WHERE ipv6_prefix IS NOT NULL AND ipv6_prefix <> ''
        AND ipv6_prefix ~ '^[0-9a-fA-F:]+/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$'
    ),
    normalized_cidrs AS (
      SELECT DISTINCT network(prefix::inet)::text AS cidr, network(prefix::inet) AS net
      FROM raw_prefixes
    )
    SELECT nc.cidr
    FROM normalized_cidrs nc
    WHERE (
      $1::text IS NULL
      OR lower(nc.cidr) LIKE $1
      OR EXISTS (
        SELECT 1
        FROM platform.device_arp_entries a
        WHERE a.ip_address ~ '^[0-9a-fA-F:.]+$'
          AND a.ip_address::inet <<= nc.net
          AND (
            lower(a.ip_address) LIKE $1
            OR ($2::text IS NOT NULL AND replace(lower(a.mac_address), ':', '') LIKE $2)
          )
      )
    )
    ORDER BY nc.cidr ASC
    LIMIT $3 OFFSET $4
    """

    case repo.query(sql, [q_filter, mac_filter, limit, offset]) do
      {:ok, %{rows: rows}} ->
        cidrs =
          rows
          |> Enum.map(fn [prefix] -> prefix end)
          |> Enum.flat_map(fn prefix ->
            case calculate_cidr(prefix) do
              {:ok, info} -> [info.cidr]
              _ -> []
            end
          end)
          |> Enum.uniq()

        {:ok, cidrs}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_discovered_interface_ips(repo, target_cidr) when is_binary(target_cidr) do
    sql = """
    WITH latest_interfaces AS (
      SELECT DISTINCT ON (di.device_id, di.interface_uid)
        di.device_id,
        di.if_name,
        di.if_descr,
        di.ip_addresses
      FROM platform.discovered_interfaces di
      ORDER BY di.device_id, di.interface_uid, di.timestamp DESC, di.created_at DESC
    )
    SELECT DISTINCT
      li.device_id AS device_uid,
      COALESCE(li.if_name, li.if_descr, '') AS if_name,
      ip_addr AS ip_address
    FROM latest_interfaces li,
         LATERAL unnest(COALESCE(li.ip_addresses, ARRAY[]::text[])) AS ip_addr
    WHERE ip_addr ~ '^[0-9a-fA-F:.]+$'
      AND ip_addr::inet <<= $1::text::cidr
    ORDER BY device_uid, if_name, ip_address
    LIMIT 5000
    """

    case repo.query(sql, [target_cidr]) do
      {:ok, res} -> {:ok, rows_to_maps(res)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_discovered_interface_ips_for_cidrs(_repo, []), do: {:ok, []}

  defp fetch_discovered_interface_ips_for_cidrs(repo, cidrs) do
    sql = """
    WITH latest_interfaces AS (
      SELECT DISTINCT ON (di.device_id, di.interface_uid)
        di.device_id,
        di.if_name,
        di.if_descr,
        di.ip_addresses
      FROM platform.discovered_interfaces di
      ORDER BY di.device_id, di.interface_uid, di.timestamp DESC, di.created_at DESC
    )
    SELECT DISTINCT
      li.device_id AS device_uid,
      COALESCE(li.if_name, li.if_descr, '') AS if_name,
      ip_addr AS ip_address
    FROM latest_interfaces li,
         LATERAL unnest(COALESCE(li.ip_addresses, ARRAY[]::text[])) AS ip_addr
    WHERE ip_addr ~ '^[0-9a-fA-F:.]+$'
      AND EXISTS (
        SELECT 1 FROM unnest($1::text[]) AS c(net)
        WHERE ip_addr::inet <<= c.net::cidr
      )
    ORDER BY device_uid, if_name, ip_address
    LIMIT 20000
    """

    case repo.query(sql, [cidrs]) do
      {:ok, res} -> {:ok, rows_to_maps(res)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_utilization_counts_for_cidrs(_repo, []), do: {:ok, %{}}

  defp fetch_utilization_counts_for_cidrs(repo, cidrs) do
    sql = """
    WITH target_cidrs AS (
      SELECT DISTINCT net::cidr AS net, net::cidr::text AS cidr
      FROM unnest($1::text[]) AS t(net)
    ),
    latest_interfaces AS (
      SELECT DISTINCT ON (di.device_id, di.interface_uid)
        di.device_id,
        di.if_name,
        di.if_descr,
        di.ip_addresses
      FROM platform.discovered_interfaces di
      ORDER BY di.device_id, di.interface_uid, di.timestamp DESC, di.created_at DESC
    ),
    iface_rows AS (
      SELECT DISTINCT
        tc.cidr,
        li.device_id,
        COALESCE(li.if_name, li.if_descr, '') AS if_name,
        host(ip_addr::inet) AS ip
      FROM target_cidrs tc
      JOIN latest_interfaces li ON true
      CROSS JOIN LATERAL unnest(COALESCE(li.ip_addresses, ARRAY[]::text[])) AS ip_addr
      WHERE ip_addr ~ '^[0-9a-fA-F:.]+$'
        AND ip_addr::inet <<= tc.net
        AND (
          family(tc.net) = 6
          OR masklen(tc.net) >= 31
          OR (ip_addr::inet <> network(tc.net)::inet AND ip_addr::inet <> broadcast(tc.net)::inet)
        )
    ),
    iface_ips AS (
      SELECT DISTINCT cidr, ip FROM iface_rows
    ),
    arp_rows AS (
      SELECT
        tc.cidr,
        host(a.ip_address::inet) AS ip
      FROM target_cidrs tc
      JOIN platform.device_arp_entries a
        ON a.ip_address ~ '^[0-9a-fA-F:.]+$'
       AND a.ip_address::inet <<= tc.net
       AND (
         family(tc.net) = 6
         OR masklen(tc.net) >= 31
         OR (a.ip_address::inet <> network(tc.net)::inet AND a.ip_address::inet <> broadcast(tc.net)::inet)
       )
    ),
    arp_ips AS (
      SELECT DISTINCT cidr, ip FROM arp_rows
    ),
    routing_rows AS (
      SELECT DISTINCT
        tc.cidr,
        r.protocol,
        r.device_uid,
        host(r.ip::inet) AS ip
      FROM target_cidrs tc
      JOIN (
        SELECT 'bgp'::text AS protocol, device_uid, peer_ip AS ip
        FROM platform.routing_bgp_peers
        WHERE peer_ip ~ '^[0-9a-fA-F:.]+$'
        UNION ALL
        SELECT protocol, device_uid, neighbor_ip AS ip
        FROM platform.routing_igp_adjacencies
        WHERE neighbor_ip IS NOT NULL AND neighbor_ip ~ '^[0-9a-fA-F:.]+$'
      ) r
        ON r.ip::inet <<= tc.net
       AND (
         family(tc.net) = 6
         OR masklen(tc.net) >= 31
         OR (r.ip::inet <> network(tc.net)::inet AND r.ip::inet <> broadcast(tc.net)::inet)
       )
    ),
    observed_ips AS (
      SELECT cidr, ip FROM iface_ips
      UNION
      SELECT cidr, ip FROM arp_ips
      UNION
      SELECT DISTINCT cidr, ip FROM routing_rows
    )
    SELECT
      tc.cidr,
      COALESCE((SELECT COUNT(*)::bigint FROM iface_rows ir WHERE ir.cidr = tc.cidr), 0) AS interface_count,
      COALESCE((SELECT COUNT(*)::bigint FROM arp_rows ar WHERE ar.cidr = tc.cidr), 0) AS arp_count,
      COALESCE((
        SELECT COUNT(*)::bigint
        FROM arp_ips ai
        WHERE ai.cidr = tc.cidr
          AND NOT EXISTS (SELECT 1 FROM iface_ips ii WHERE ii.cidr = tc.cidr AND ii.ip = ai.ip)
      ), 0) AS arp_only_count,
      COALESCE((SELECT COUNT(*)::bigint FROM routing_rows rr WHERE rr.cidr = tc.cidr), 0) AS routing_count,
      COALESCE((SELECT COUNT(*)::bigint FROM observed_ips oi WHERE oi.cidr = tc.cidr), 0) AS observed_count
    FROM target_cidrs tc
    """

    case repo.query(sql, [cidrs]) do
      {:ok, %{rows: rows}} ->
        counts =
          Enum.reduce(rows, %{}, fn
            [cidr, iface_c, arp_c, arp_only_c, routing_c, observed_c], acc ->
              Map.put(acc, cidr, %{
                interface_count: iface_c || 0,
                arp_count: arp_c || 0,
                arp_only_count: arp_only_c || 0,
                routing_count: routing_c || 0,
                observed_count: observed_c || 0
              })

            _, acc ->
              acc
          end)

        {:ok, counts}

      {:error, reason} ->
        {:error, reason}
    end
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

  defp fetch_arp_rows_for_cidr(repo, cidr) do
    sql = """
    SELECT device_uid, ip_address, mac_address, if_name, vlan_id
    FROM platform.device_arp_entries
    WHERE ip_address ~ '^[0-9a-fA-F:.]+$'
      AND ip_address::inet <<= $1::text::cidr
    ORDER BY observed_at DESC
    LIMIT 10000
    """

    case repo.query(sql, [cidr]) do
      {:ok, res} -> {:ok, rows_to_maps(res)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_arp_rows_for_cidrs(_repo, []), do: {:ok, []}

  defp fetch_arp_rows_for_cidrs(repo, cidrs) do
    sql = """
    SELECT a.device_uid, a.ip_address, a.mac_address, a.if_name, a.vlan_id
    FROM platform.device_arp_entries a
    WHERE a.ip_address ~ '^[0-9a-fA-F:.]+$'
      AND EXISTS (
        SELECT 1 FROM unnest($1::text[]) AS c(net)
        WHERE a.ip_address::inet <<= c.net::cidr
      )
    ORDER BY a.observed_at DESC
    LIMIT 20000
    """

    case repo.query(sql, [cidrs]) do
      {:ok, res} -> {:ok, rows_to_maps(res)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_fdb_rows_for_macs(_repo, []), do: {:ok, []}

  defp fetch_fdb_rows_for_macs(repo, macs) do
    sql = """
    SELECT device_uid, vlan_id, mac_address, if_name
    FROM platform.device_fdb_entries
    WHERE lower(mac_address) = ANY($1)
    ORDER BY observed_at DESC
    LIMIT 20000
    """

    case repo.query(sql, [macs]) do
      {:ok, res} -> {:ok, rows_to_maps(res)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_routing_rows_for_cidr(repo, cidr) do
    fetch_routing_rows_for_cidrs(repo, [cidr])
  end

  defp fetch_routing_rows_for_cidrs(_repo, []), do: {:ok, []}

  defp fetch_routing_rows_for_cidrs(repo, cidrs) do
    sql = """
    SELECT 'bgp' AS protocol, device_uid, vrf, peer_ip, state
    FROM platform.routing_bgp_peers p
    WHERE p.peer_ip ~ '^[0-9a-fA-F:.]+$'
      AND EXISTS (SELECT 1 FROM unnest($1::text[]) AS c(net) WHERE p.peer_ip::inet <<= c.net::cidr)
    UNION ALL
    SELECT protocol, device_uid, level_or_area AS vrf, neighbor_ip AS peer_ip, state
    FROM platform.routing_igp_adjacencies a
    WHERE a.neighbor_ip IS NOT NULL
      AND a.neighbor_ip ~ '^[0-9a-fA-F:.]+$'
      AND EXISTS (SELECT 1 FROM unnest($1::text[]) AS c(net) WHERE a.neighbor_ip::inet <<= c.net::cidr)
    LIMIT 5000
    """

    case repo.query(sql, [cidrs]) do
      {:ok, res} -> {:ok, rows_to_maps(res)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp index_fdb_by_mac(fdb_rows) when is_list(fdb_rows) do
    Enum.group_by(fdb_rows, fn row ->
      Mac.canonicalize(row[:mac_address] || row["mac_address"] || "")
    end)
  end

  defp usable_host_address?(ip, %{
         family: 4,
         prefix_len: len,
         network_address: net,
         broadcast_address: bcast,
         cidr: cidr
       })
       when is_binary(ip) and len < 31 do
    ip != net and ip != bcast and ip_in_cidr?(ip, cidr)
  end

  defp usable_host_address?(ip, %{cidr: cidr}) when is_binary(ip), do: ip_in_cidr?(ip, cidr)
  defp usable_host_address?(_ip, _info), do: false

  defp rows_to_maps(%{columns: cols, rows: rows}) do
    Enum.map(rows, fn row ->
      cols
      |> Enum.zip(row)
      |> Map.new()
    end)
  end

  defp filter_tracks(tracks, nil), do: tracks
  defp filter_tracks(tracks, ""), do: tracks

  defp filter_tracks(tracks, q) do
    needle = q |> String.trim() |> String.downcase()
    hex_needle = mac_search_hex(q)

    Enum.filter(tracks, fn track ->
      String.contains?(String.downcase(track.cidr), needle) or
        Enum.any?(track.arp_only_hosts, fn h ->
          String.contains?(String.downcase(h.ip_address), needle) or
            (is_binary(hex_needle) and
               String.contains?(
                 String.replace(String.downcase(h.mac_address), ":", ""),
                 hex_needle
               ))
        end)
    end)
  end

  defp mac_search_hex(raw) when is_binary(raw) do
    trimmed = raw |> String.trim() |> String.downcase()

    cond do
      trimmed == "" ->
        nil

      String.contains?(trimmed, "/") ->
        nil

      String.contains?(trimmed, ".") and not (trimmed =~ ~r/^[0-9a-f]{4}(\.[0-9a-f]{1,4}){1,2}$/) ->
        nil

      true ->
        hex = String.replace(trimmed, [":", "-", "."], "")

        if hex != "" and hex =~ ~r/^[0-9a-f]+$/ and String.length(hex) <= 12 do
          hex
        end
    end
  end

  defp mac_search_hex(_), do: nil

  defp ipv4_cidr_info(ip_tuple, prefix_len) do
    mask = mask_int(32, prefix_len)
    ip_int = tuple_to_int(ip_tuple)
    net_int = ip_int &&& mask
    host_mask = bxor(mask, 0xFFFFFFFF)
    bcast_int = net_int ||| host_mask
    total = 1 <<< (32 - prefix_len)

    {first_int, last_int, usable} =
      cond do
        prefix_len == 32 -> {net_int, net_int, 1}
        prefix_len == 31 -> {net_int, bcast_int, 2}
        true -> {net_int + 1, bcast_int - 1, max(total - 2, 0)}
      end

    net_str = format_ipv4(net_int)

    %{
      cidr: "#{net_str}/#{prefix_len}",
      family: 4,
      prefix_len: prefix_len,
      network_address: net_str,
      broadcast_address: format_ipv4(bcast_int),
      first_host: format_ipv4(first_int),
      last_host: format_ipv4(last_int),
      total_addresses: total,
      usable_hosts: usable,
      network_bits: format_ipv4_binary(net_int),
      netmask: format_ipv4(mask)
    }
  end

  defp ipv6_cidr_info(ip_tuple, prefix_len) do
    mask = mask_int(128, prefix_len)
    ip_int = tuple_to_int(ip_tuple)
    net_int = ip_int &&& mask
    host_mask = bxor(mask, (1 <<< 128) - 1)
    last_int = net_int ||| host_mask
    total = 1 <<< (128 - prefix_len)
    net_str = format_ipv6(net_int)

    %{
      cidr: "#{net_str}/#{prefix_len}",
      family: 6,
      prefix_len: prefix_len,
      network_address: net_str,
      broadcast_address: nil,
      first_host: net_str,
      last_host: format_ipv6(last_int),
      total_addresses: total,
      usable_hosts: total,
      network_bits: net_int |> Integer.to_string(2) |> String.pad_leading(128, "0"),
      netmask: nil
    }
  end

  defp mask_int(_bits, 0), do: 0

  defp mask_int(bits, prefix_len) do
    ((1 <<< prefix_len) - 1) <<< (bits - prefix_len)
  end

  defp tuple_to_int({a, b, c, d}) do
    a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d
  end

  defp tuple_to_int({a, b, c, d, e, f, g, h}) do
    a <<< 112 ||| b <<< 96 ||| c <<< 80 ||| d <<< 64 |||
      e <<< 48 ||| f <<< 32 ||| g <<< 16 ||| h
  end

  defp format_ipv4(int) do
    tuple = {int >>> 24 &&& 0xFF, int >>> 16 &&& 0xFF, int >>> 8 &&& 0xFF, int &&& 0xFF}
    tuple |> :inet.ntoa() |> List.to_string()
  end

  defp format_ipv4_binary(int) do
    for_result =
      for shift <- [24, 16, 8, 0], into: [] do
        (int >>> shift &&& 0xFF) |> Integer.to_string(2) |> String.pad_leading(8, "0")
      end

    Enum.join(for_result, ".")
  end

  defp format_ipv6(int) do
    for_result =
      for shift <- [112, 96, 80, 64, 48, 32, 16, 0] do
        int >>> shift &&& 0xFFFF
      end

    tuple = List.to_tuple(for_result)
    tuple |> :inet.ntoa() |> List.to_string()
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
