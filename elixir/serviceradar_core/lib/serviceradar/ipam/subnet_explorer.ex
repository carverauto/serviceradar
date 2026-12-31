defmodule ServiceRadar.IPAM.SubnetExplorer do
  @moduledoc """
  Correlates configured interface CIDRs, `network_config_interface_facts`,
  observed ARP/NDP-only hosts (`platform.device_arp_entries`), FDB switchport
  observations (`platform.device_fdb_entries`), and routing prefixes into
  observed IPv4/IPv6 address-space tracks with an exact binary CIDR calculator.
  """

  import Bitwise

  alias ServiceRadar.Repo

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
  Correlates a CIDR track against interface-assigned IPs and observed ARP/NDP
  entries, separating allocated interface addresses from ARP-only hosts.
  """
  @spec classify_subnet(String.t(), [map()], [map()], [map()]) ::
          {:ok, map()} | {:error, :invalid_cidr}
  def classify_subnet(cidr, interface_rows, arp_rows, fdb_rows \\ []) do
    with {:ok, info} <- calculate_cidr(cidr) do
      in_iface =
        Enum.filter(interface_rows, fn row ->
          ip = row[:ip_address] || row["ip_address"]
          is_binary(ip) and ip_in_cidr?(ip, info.cidr)
        end)

      iface_ips = MapSet.new(in_iface, &(&1[:ip_address] || &1["ip_address"]))

      fdb_by_mac =
        Enum.group_by(fdb_rows, fn row ->
          String.downcase(row[:mac_address] || row["mac_address"] || "")
        end)

      in_arp =
        Enum.filter(arp_rows, fn row ->
          ip = row[:ip_address] || row["ip_address"]
          is_binary(ip) and ip_in_cidr?(ip, info.cidr)
        end)

      arp_only_hosts =
        in_arp
        |> Enum.reject(fn row ->
          ip = row[:ip_address] || row["ip_address"]
          MapSet.member?(iface_ips, ip)
        end)
        |> Enum.uniq_by(&(&1[:ip_address] || &1["ip_address"]))
        |> Enum.map(fn row ->
          mac = String.downcase(row[:mac_address] || row["mac_address"] || "")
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

      observed_count =
        iface_ips
        |> MapSet.union(MapSet.new(in_arp, &(&1[:ip_address] || &1["ip_address"])))
        |> MapSet.size()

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
         observed_count: observed_count,
         utilization_pct: utilization_pct,
         interfaces: in_iface,
         arp_only_hosts: arp_only_hosts
       })}
    end
  end

  @doc """
  Explores observed subnets from CNPG (`network_config_interface_facts`,
  `device_arp_entries`, `device_fdb_entries`, and `device_vlans`), optionally
  filtering to a single `cidr` or searching by IP/MAC.
  """
  @spec explore(map() | keyword(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def explore(params \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    target_cidr = get_param(params, :cidr)
    search_query = get_param(params, :q)

    with {:ok, iface_rows} <- fetch_interface_facts(repo),
         {:ok, arp_rows} <- fetch_arp_rows(repo),
         {:ok, fdb_rows} <- fetch_fdb_rows(repo) do
      cidrs =
        if is_binary(target_cidr) and String.trim(target_cidr) != "" do
          [String.trim(target_cidr)]
        else
          iface_rows
          |> Enum.flat_map(&List.wrap(&1.prefixes))
          |> Enum.uniq()
          |> Enum.sort()
        end

      flat_interfaces =
        Enum.flat_map(iface_rows, fn row ->
          for prefix <- row.prefixes, ip = extract_ip(prefix), ip != nil do
            %{
              device_uid: row.device_uid,
              if_name: row.if_name,
              ip_address: ip,
              prefix: prefix,
              vrf: row.vrf,
              vlan: row.vlan
            }
          end
        end)

      tracks =
        cidrs
        |> Enum.flat_map(fn cidr ->
          case classify_subnet(cidr, flat_interfaces, arp_rows, fdb_rows) do
            {:ok, track} -> [track]
            {:error, :invalid_cidr} -> []
          end
        end)
        |> filter_tracks(search_query)

      {:ok, tracks}
    end
  end

  @doc "Traces an IP or MAC address to its ARP, FDB switchport, VLAN, and device records."
  @spec trace_endpoint(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def trace_endpoint(query, opts \\ []) when is_binary(query) do
    repo = Keyword.get(opts, :repo, Repo)
    needle = query |> String.trim() |> String.downcase()

    sql_arp = """
    SELECT a.device_uid, d.hostname, a.vrf, a.ip_address, a.mac_address, a.if_name, a.vlan_id, a.observed_at
    FROM platform.device_arp_entries a
    LEFT JOIN platform.ocsf_devices d ON d.uid = a.device_uid
    WHERE lower(a.ip_address) = $1 OR lower(a.mac_address) = $1
    ORDER BY a.observed_at DESC
    LIMIT 100
    """

    sql_fdb = """
    SELECT f.device_uid, d.hostname, f.vlan_id, v.name AS vlan_name, f.mac_address, f.if_name, f.observed_at
    FROM platform.device_fdb_entries f
    LEFT JOIN platform.ocsf_devices d ON d.uid = f.device_uid
    LEFT JOIN platform.device_vlans v ON v.device_uid = f.device_uid AND v.vlan_id = f.vlan_id
    WHERE lower(f.mac_address) = $1
       OR lower(f.mac_address) IN (
         SELECT lower(mac_address) FROM platform.device_arp_entries WHERE lower(ip_address) = $1
       )
    ORDER BY f.observed_at DESC
    LIMIT 100
    """

    with {:ok, arp_res} <- repo.query(sql_arp, [needle]),
         {:ok, fdb_res} <- repo.query(sql_fdb, [needle]) do
      {:ok,
       %{
         query: needle,
         arp_entries: rows_to_maps(arp_res),
         switchports: rows_to_maps(fdb_res)
       }}
    end
  end

  defp fetch_interface_facts(repo) do
    sql = """
    SELECT device_uid, if_name, ipv4_prefix, ipv6_prefix, vlan, vrf
    FROM platform.network_config_interface_facts
    WHERE ipv4_prefix IS NOT NULL OR ipv6_prefix IS NOT NULL
    ORDER BY device_uid, if_name
    LIMIT 5000
    """

    case repo.query(sql, []) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [device_uid, if_name, ipv4, ipv6, vlan, vrf] ->
           prefixes = Enum.reject([ipv4, ipv6], &(is_nil(&1) or &1 == ""))
           %{device_uid: device_uid, if_name: if_name, prefixes: prefixes, vlan: vlan, vrf: vrf}
         end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_arp_rows(repo) do
    sql = """
    SELECT device_uid, ip_address, mac_address, if_name, vlan_id
    FROM platform.device_arp_entries
    ORDER BY observed_at DESC
    LIMIT 10000
    """

    case repo.query(sql, []) do
      {:ok, res} -> {:ok, rows_to_maps(res)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_fdb_rows(repo) do
    sql = """
    SELECT device_uid, vlan_id, mac_address, if_name
    FROM platform.device_fdb_entries
    ORDER BY observed_at DESC
    LIMIT 10000
    """

    case repo.query(sql, []) do
      {:ok, res} -> {:ok, rows_to_maps(res)}
      {:error, reason} -> {:error, reason}
    end
  end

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

    Enum.filter(tracks, fn track ->
      String.contains?(String.downcase(track.cidr), needle) or
        Enum.any?(track.arp_only_hosts, fn h ->
          String.contains?(String.downcase(h.ip_address), needle) or
            String.contains?(String.downcase(h.mac_address), needle)
        end)
    end)
  end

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

  defp extract_ip(prefix) when is_binary(prefix) do
    case String.split(String.trim(prefix), "/", parts: 2) do
      [ip | _] when ip != "" -> ip
      _ -> nil
    end
  end

  defp get_param(params, key) when is_list(params), do: Keyword.get(params, key)

  defp get_param(params, key) when is_map(params),
    do: Map.get(params, key) || Map.get(params, Atom.to_string(key))
end
