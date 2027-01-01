defmodule ServiceRadar.NetworkDiscovery.L2Inventory.Queries do
  @moduledoc """
  Shared read/query service for persisted L2 switching inventory.

  Provides fleet VLAN matrix aggregation with cross-switch `name_variation`
  detection, distinct fleet-wide MAC counting from `platform.device_fdb_entries`,
  and inline LAG member lookup for Device Ports views.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias ServiceRadar.NetworkDiscovery.L2Inventory.DeviceArpEntry
  alias ServiceRadar.NetworkDiscovery.L2Inventory.DeviceFdbEntry
  alias ServiceRadar.NetworkDiscovery.L2Inventory.DeviceStpPort
  alias ServiceRadar.NetworkDiscovery.L2Inventory.DeviceVlan
  alias ServiceRadar.NetworkDiscovery.L2Inventory.InterfaceLagMember
  alias ServiceRadar.NetworkDiscovery.L2Inventory.Mac
  alias ServiceRadar.NetworkDiscovery.TopologyLink
  alias ServiceRadar.Repo

  @default_limit 200
  @max_limit 2_000

  @doc """
  Groups per-device VLAN rows into a fleet VLAN matrix, flagging
  `name_variation: true` whenever the same `vlan_id` carries more than one
  distinct non-empty name across switches.

  Supply distinct learned MAC counts by VLAN or FDB rows to count a MAC
  seen on multiple switches only once per VLAN. Missing VLANs count as zero.
  Without either source, the largest per-switch count is a lower bound.
  """
  @spec build_vlan_matrix([map()], map() | [map()] | nil) :: [map()]
  def build_vlan_matrix(vlan_rows, distinct_source \\ nil) when is_list(vlan_rows) do
    has_distinct_source? = is_map(distinct_source) or is_list(distinct_source)
    distinct_counts = normalize_distinct_mac_counts(distinct_source)

    vlan_rows
    |> Enum.group_by(& &1.vlan_id)
    |> Enum.sort_by(fn {vlan_id, _} -> vlan_id end)
    |> Enum.map(fn {vlan_id, entries} ->
      names =
        entries
        |> Enum.map(&String.trim(to_string(&1.name || "")))
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
        |> Enum.sort()

      unique_macs =
        if has_distinct_source? do
          Map.get(distinct_counts, vlan_id, 0)
        else
          entries
          |> Enum.map(&(&1.unique_mac_count || 0))
          |> Enum.max(fn -> 0 end)
        end

      %{
        vlan_id: vlan_id,
        names: names,
        name: List.first(names) || "VLAN #{vlan_id}",
        name_variation: length(names) > 1,
        switch_count: entries |> Enum.map(& &1.device_uid) |> Enum.uniq() |> length(),
        unique_mac_count: unique_macs,
        switches:
          entries
          |> Enum.sort_by(& &1.device_uid)
          |> Enum.map(fn e ->
            %{
              device_uid: e.device_uid,
              name: e.name,
              status: e.status,
              tagged_ports: e.tagged_ports || [],
              untagged_ports: e.untagged_ports || [],
              unique_mac_count: e.unique_mac_count || 0,
              observed_at: e.observed_at
            }
          end)
      }
    end)
  end

  @doc """
  Applies `offset` and `limit` to distinct VLAN IDs so a page boundary
  never splits a VLAN's switches or its learned MAC count.
  """
  @spec list_vlan_matrix(keyword() | map(), keyword()) :: [map()]
  def list_vlan_matrix(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))
    offset = clamp_offset(get_param(filters, :offset))
    device_uid = get_param(filters, :device_uid)
    vlan_id = parse_opt_int(get_param(filters, :vlan_id))

    vlan_id_query =
      from(v in DeviceVlan,
        select: v.vlan_id,
        distinct: true,
        order_by: [asc: v.vlan_id],
        limit: ^limit,
        offset: ^offset
      )
      |> maybe_eq(:device_uid, device_uid)
      |> maybe_int_eq(:vlan_id, vlan_id)

    page_vlan_ids = repo.all(vlan_id_query)

    if page_vlan_ids == [] do
      []
    else
      rows_query =
        maybe_eq(
          from(v in DeviceVlan,
            where: v.vlan_id in ^page_vlan_ids,
            order_by: [asc: v.vlan_id, asc: v.device_uid]
          ),
          :device_uid,
          device_uid
        )

      rows = repo.all(rows_query)
      distinct_macs = fetch_distinct_fdb_mac_counts(repo, page_vlan_ids, device_uid)
      build_vlan_matrix(rows, distinct_macs)
    end
  end

  @spec list_vlans(keyword() | map(), keyword()) :: [map()]
  def list_vlans(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))
    offset = clamp_offset(get_param(filters, :offset))

    query =
      from(v in DeviceVlan,
        order_by: [asc: v.vlan_id, asc: v.device_uid, asc: v.id],
        limit: ^limit,
        offset: ^offset
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_int_eq(:vlan_id, get_param(filters, :vlan_id))

    query |> repo.all() |> Enum.map(&vlan_to_map/1)
  end

  @spec list_stp_ports(keyword() | map(), keyword()) :: [map()]
  def list_stp_ports(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))
    offset = clamp_offset(get_param(filters, :offset))

    query =
      from(s in DeviceStpPort,
        order_by: [asc: s.device_uid, asc: s.instance_id, asc: s.if_name, asc: s.id],
        limit: ^limit,
        offset: ^offset
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_eq(:port_state, get_param(filters, :port_state))
      |> maybe_eq(:port_role, get_param(filters, :port_role))

    query |> repo.all() |> Enum.map(&stp_to_map/1)
  end

  @spec list_arp_entries(keyword() | map(), keyword()) :: [map()]
  def list_arp_entries(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))
    offset = clamp_offset(get_param(filters, :offset))

    query =
      from(a in DeviceArpEntry,
        order_by: [asc: a.device_uid, asc: a.vrf, asc: a.ip_address, asc: a.id],
        limit: ^limit,
        offset: ^offset
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_eq(:ip_address, get_param(filters, :ip_address))
      |> maybe_mac_eq(:mac_address, get_param(filters, :mac_address) || get_param(filters, :mac))
      |> maybe_int_eq(:ip_version, get_param(filters, :ip_version))

    query |> repo.all() |> Enum.map(&arp_to_map/1)
  end

  @spec list_fdb_entries(keyword() | map(), keyword()) :: [map()]
  def list_fdb_entries(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))
    offset = clamp_offset(get_param(filters, :offset))

    query =
      from(f in DeviceFdbEntry,
        order_by: [
          asc: f.device_uid,
          asc: f.vlan_id,
          asc: f.if_name,
          asc: f.mac_address,
          asc: f.id
        ],
        limit: ^limit,
        offset: ^offset
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_int_eq(:vlan_id, get_param(filters, :vlan_id))
      |> maybe_mac_eq(:mac_address, get_param(filters, :mac_address) || get_param(filters, :mac))
      |> maybe_eq(:if_name, get_param(filters, :if_name))

    query |> repo.all() |> Enum.map(&fdb_to_map/1)
  end

  @spec list_lag_members(keyword() | map(), keyword()) :: [map()]
  def list_lag_members(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))
    offset = clamp_offset(get_param(filters, :offset))

    query =
      from(m in InterfaceLagMember,
        order_by: [asc: m.device_uid, asc: m.lag_if_name, asc: m.member_if_name, asc: m.id],
        limit: ^limit,
        offset: ^offset
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_eq(:lag_if_name, get_param(filters, :lag_if_name))

    query |> repo.all() |> Enum.map(&lag_to_map/1)
  end

  @doc "Returns a map `lag_if_name => [member_map]` for inline Device Ports display."
  @spec lag_members_by_interface(String.t(), keyword()) :: %{String.t() => [map()]}
  def lag_members_by_interface(device_uid, opts \\ []) when is_binary(device_uid) do
    %{device_uid: device_uid, limit: @max_limit}
    |> list_lag_members(opts)
    |> Enum.group_by(& &1.lag_if_name)
  end

  @doc "Returns LLDP/CDP/L2 topology neighbours observed for `device_uid`."
  @spec list_device_neighbours(String.t(), keyword()) :: [map()]
  def list_device_neighbours(device_uid, opts \\ []) when is_binary(device_uid) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(Keyword.get(opts, :limit, @default_limit))

    from(l in TopologyLink,
      where: l.local_device_id == ^device_uid,
      order_by: [desc: l.timestamp],
      limit: ^limit
    )
    |> repo.all()
    |> Enum.map(fn l ->
      %{
        protocol: l.protocol || "l2",
        local_if_name: l.local_if_name,
        neighbor_name: l.neighbor_system_name,
        neighbor_id: l.neighbor_device_id || l.neighbor_chassis_id,
        neighbor_port: l.neighbor_port_id || l.neighbor_port_descr,
        neighbor_ip: l.neighbor_mgmt_addr
      }
    end)
  end

  defp fetch_distinct_fdb_mac_counts(repo, vlan_ids, device_uid) do
    base =
      from(f in DeviceFdbEntry,
        where: f.vlan_id in ^vlan_ids and f.entry_status == "learned",
        group_by: f.vlan_id,
        select: {f.vlan_id, count(f.mac_address, :distinct)}
      )

    query = maybe_eq(base, :device_uid, device_uid)
    zeros = Map.new(vlan_ids, &{&1, 0})
    Map.merge(zeros, query |> repo.all() |> Map.new())
  end

  defp normalize_distinct_mac_counts(map) when is_map(map), do: map

  defp normalize_distinct_mac_counts(fdb_rows) when is_list(fdb_rows) do
    fdb_rows
    |> Enum.filter(&learned_fdb_row?/1)
    |> Enum.group_by(&(&1[:vlan_id] || &1["vlan_id"]))
    |> Map.new(fn {vlan_id, rows} ->
      count =
        rows
        |> Enum.map(&Mac.canonicalize(&1[:mac_address] || &1["mac_address"]))
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
        |> length()

      {vlan_id, count}
    end)
  end

  defp normalize_distinct_mac_counts(_), do: %{}

  defp learned_fdb_row?(row) when is_map(row) do
    status = row[:entry_status] || row["entry_status"] || ""
    status |> to_string() |> String.trim() |> String.downcase() == "learned"
  end

  defp learned_fdb_row?(_), do: false

  defp vlan_to_map(v) do
    %{
      id: v.id,
      device_uid: v.device_uid,
      vlan_id: v.vlan_id,
      name: v.name,
      status: v.status,
      tagged_ports: v.tagged_ports,
      untagged_ports: v.untagged_ports,
      unique_mac_count: v.unique_mac_count,
      last_seen_generation: v.last_seen_generation,
      observed_at: v.observed_at
    }
  end

  defp stp_to_map(s) do
    %{
      id: s.id,
      device_uid: s.device_uid,
      instance_id: s.instance_id,
      if_index: s.if_index,
      if_name: s.if_name,
      bridge_port: s.bridge_port,
      port_role: s.port_role,
      port_state: s.port_state,
      path_cost: s.path_cost,
      priority: s.priority,
      designated_root: s.designated_root,
      designated_bridge: s.designated_bridge,
      is_root_bridge: s.is_root_bridge,
      observed_at: s.observed_at
    }
  end

  defp arp_to_map(a) do
    %{
      id: a.id,
      device_uid: a.device_uid,
      vrf: a.vrf,
      ip_address: a.ip_address,
      ip_version: a.ip_version,
      mac_address: a.mac_address,
      if_index: a.if_index,
      if_name: a.if_name,
      vlan_id: a.vlan_id,
      entry_type: a.entry_type,
      observed_at: a.observed_at
    }
  end

  defp fdb_to_map(f) do
    %{
      id: f.id,
      device_uid: f.device_uid,
      vlan_id: f.vlan_id,
      mac_address: f.mac_address,
      if_index: f.if_index,
      if_name: f.if_name,
      bridge_port: f.bridge_port,
      entry_status: f.entry_status,
      observed_at: f.observed_at
    }
  end

  defp lag_to_map(m) do
    %{
      id: m.id,
      device_uid: m.device_uid,
      lag_if_index: m.lag_if_index,
      lag_if_name: m.lag_if_name,
      member_if_index: m.member_if_index,
      member_if_name: m.member_if_name,
      lacp_state: m.lacp_state,
      oper_state: m.oper_state,
      source: m.source,
      observed_at: m.observed_at
    }
  end

  defp maybe_eq(query, _field, nil), do: query
  defp maybe_eq(query, _field, ""), do: query
  defp maybe_eq(query, field, value), do: where(query, [r], field(r, ^field) == ^to_string(value))

  defp maybe_mac_eq(query, _field, nil), do: query
  defp maybe_mac_eq(query, _field, ""), do: query

  defp maybe_mac_eq(query, field, value) do
    normalized = value |> to_string() |> Mac.canonicalize()
    where(query, [r], field(r, ^field) == ^normalized)
  end

  defp maybe_int_eq(query, _field, nil), do: query
  defp maybe_int_eq(query, _field, ""), do: query

  defp maybe_int_eq(query, field, value) when is_integer(value) do
    where(query, [r], field(r, ^field) == ^value)
  end

  defp maybe_int_eq(query, field, value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> where(query, [r], field(r, ^field) == ^int)
      _ -> query
    end
  end

  defp parse_opt_int(val) when is_integer(val), do: val

  defp parse_opt_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_opt_int(_), do: nil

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

  defp get_param(filters, key) when is_list(filters), do: Keyword.get(filters, key)

  defp get_param(filters, key) when is_map(filters),
    do: Map.get(filters, key) || Map.get(filters, Atom.to_string(key))
end
