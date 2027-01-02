defmodule ServiceRadar.IPAM.SubnetExplorer.Store do
  @moduledoc false

  alias ServiceRadar.IPAM.SubnetExplorer.Cidr

  def fetch_current_cidrs(repo, search_query, limit, offset) do
    {q_filter, mac_filter} = search_filters(search_query)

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
            case Cidr.calculate_cidr(prefix) do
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

  def cidr_matches_search?(_repo, _cidr, nil), do: {:ok, true}

  def cidr_matches_search?(repo, cidr, search_query) when is_binary(cidr) do
    case search_filters(search_query) do
      {nil, nil} ->
        {:ok, true}

      {q_filter, mac_filter} ->
        trimmed = search_query |> String.trim() |> String.downcase()

        if String.contains?(String.downcase(cidr), trimmed) do
          {:ok, true}
        else
          sql = """
          SELECT EXISTS (
            SELECT 1
            FROM platform.device_arp_entries a
            WHERE a.ip_address ~ '^[0-9a-fA-F:.]+$'
              AND a.ip_address::inet <<= $1::text::cidr
              AND (
                lower(a.ip_address) LIKE $2
                OR ($3::text IS NOT NULL AND replace(lower(a.mac_address), ':', '') LIKE $3)
              )
          )
          """

          case repo.query(sql, [cidr, q_filter, mac_filter]) do
            {:ok, %{rows: [[matched]]}} -> {:ok, matched == true}
            {:ok, _} -> {:ok, false}
            {:error, reason} -> {:error, reason}
          end
        end
    end
  end

  defp search_filters(search_query) do
    trimmed = if is_binary(search_query), do: String.trim(search_query), else: ""

    q_filter =
      if trimmed != "" do
        normalized = Cidr.canonical_ip(trimmed) || String.downcase(trimmed)
        "%#{normalized}%"
      end

    mac_filter =
      case Cidr.mac_search_hex(trimmed) do
        nil -> nil
        hex -> "%#{hex}%"
      end

    {q_filter, mac_filter}
  end

  def fetch_discovered_interface_ips(repo, target_cidr) when is_binary(target_cidr) do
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

    query_maps(repo, sql, [target_cidr])
  end

  def fetch_discovered_interface_ips_for_cidrs(_repo, []), do: {:ok, []}

  def fetch_discovered_interface_ips_for_cidrs(repo, cidrs) do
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

    query_maps(repo, sql, [cidrs])
  end

  def fetch_utilization_counts_for_cidrs(_repo, []), do: {:ok, %{}}

  def fetch_utilization_counts_for_cidrs(repo, cidrs) do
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
          OR host(ip_addr::inet) NOT IN (host(network(tc.net)), host(broadcast(tc.net)))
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
         OR host(a.ip_address::inet) NOT IN (host(network(tc.net)), host(broadcast(tc.net)))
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
         OR host(r.ip::inet) NOT IN (host(network(tc.net)), host(broadcast(tc.net)))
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

  def fetch_arp_rows_for_cidr(repo, cidr) do
    sql = """
    SELECT device_uid, ip_address, mac_address, if_name, vlan_id
    FROM platform.device_arp_entries
    WHERE ip_address ~ '^[0-9a-fA-F:.]+$'
      AND ip_address::inet <<= $1::text::cidr
    ORDER BY observed_at DESC
    LIMIT 10000
    """

    query_maps(repo, sql, [cidr])
  end

  def fetch_arp_rows_for_cidrs(_repo, []), do: {:ok, []}

  def fetch_arp_rows_for_cidrs(repo, cidrs) do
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

    query_maps(repo, sql, [cidrs])
  end

  def fetch_fdb_rows_for_macs(_repo, []), do: {:ok, []}

  def fetch_fdb_rows_for_macs(repo, macs) do
    sql = """
    SELECT device_uid, vlan_id, mac_address, if_name
    FROM platform.device_fdb_entries
    WHERE lower(mac_address) = ANY($1)
    ORDER BY observed_at DESC
    LIMIT 20000
    """

    query_maps(repo, sql, [macs])
  end

  def fetch_routing_rows_for_cidr(repo, cidr), do: fetch_routing_rows_for_cidrs(repo, [cidr])

  def fetch_routing_rows_for_cidrs(_repo, []), do: {:ok, []}

  def fetch_routing_rows_for_cidrs(repo, cidrs) do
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

    query_maps(repo, sql, [cidrs])
  end

  def query_maps(repo, sql, params) do
    case repo.query(sql, params) do
      {:ok, res} -> {:ok, rows_to_maps(res)}
      {:error, reason} -> {:error, reason}
    end
  end

  def rows_to_maps(%{columns: cols, rows: rows}) do
    Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)
  end
end
