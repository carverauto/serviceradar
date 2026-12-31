defmodule ServiceRadar.NetworkDiscovery.L2Inventory.Queries do
  @moduledoc """
  Shared read/query service for persisted L2 switching inventory.

  Provides fleet VLAN matrix aggregation with cross-switch `name_variation`
  detection and inline LAG member lookup for Device Ports views.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias ServiceRadar.NetworkDiscovery.L2Inventory.DeviceArpEntry
  alias ServiceRadar.NetworkDiscovery.L2Inventory.DeviceFdbEntry
  alias ServiceRadar.NetworkDiscovery.L2Inventory.DeviceStpPort
  alias ServiceRadar.NetworkDiscovery.L2Inventory.DeviceVlan
  alias ServiceRadar.NetworkDiscovery.L2Inventory.InterfaceLagMember
  alias ServiceRadar.Repo

  @default_limit 200
  @max_limit 2_000

  @doc """
  Groups per-device VLAN rows into a fleet VLAN matrix, flagging
  `name_variation: true` whenever the same `vlan_id` carries more than one
  distinct non-empty name across switches.
  """
  @spec build_vlan_matrix([map()]) :: [map()]
  def build_vlan_matrix(vlan_rows) when is_list(vlan_rows) do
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

      %{
        vlan_id: vlan_id,
        names: names,
        name: List.first(names) || "VLAN #{vlan_id}",
        name_variation: length(names) > 1,
        switch_count: entries |> Enum.map(& &1.device_uid) |> Enum.uniq() |> length(),
        unique_mac_count: Enum.reduce(entries, 0, &((&1.unique_mac_count || 0) + &2)),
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

  @spec list_vlan_matrix(keyword() | map(), keyword()) :: [map()]
  def list_vlan_matrix(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))

    query =
      from(v in DeviceVlan,
        order_by: [asc: v.vlan_id, asc: v.device_uid],
        limit: ^limit
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_int_eq(:vlan_id, get_param(filters, :vlan_id))

    rows = repo.all(query)
    build_vlan_matrix(rows)
  end

  @spec list_vlans(keyword() | map(), keyword()) :: [map()]
  def list_vlans(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))

    query =
      from(v in DeviceVlan,
        order_by: [asc: v.vlan_id, asc: v.device_uid],
        limit: ^limit
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_int_eq(:vlan_id, get_param(filters, :vlan_id))

    query |> repo.all() |> Enum.map(&vlan_to_map/1)
  end

  @spec list_stp_ports(keyword() | map(), keyword()) :: [map()]
  def list_stp_ports(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))

    query =
      from(s in DeviceStpPort,
        order_by: [asc: s.device_uid, asc: s.instance_id, asc: s.if_name],
        limit: ^limit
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

    query =
      from(a in DeviceArpEntry,
        order_by: [asc: a.device_uid, asc: a.ip_address],
        limit: ^limit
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

    query =
      from(f in DeviceFdbEntry,
        order_by: [asc: f.device_uid, asc: f.vlan_id, asc: f.if_name, asc: f.mac_address],
        limit: ^limit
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

    query =
      from(m in InterfaceLagMember,
        order_by: [asc: m.device_uid, asc: m.lag_if_name, asc: m.member_if_name],
        limit: ^limit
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
    normalized = value |> to_string() |> String.trim() |> String.downcase()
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

  defp clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)

  defp clamp_limit(limit) when is_binary(limit) do
    case Integer.parse(String.trim(limit)) do
      {int, ""} when int > 0 -> min(int, @max_limit)
      _ -> @default_limit
    end
  end

  defp clamp_limit(_), do: @default_limit

  defp get_param(filters, key) when is_list(filters), do: Keyword.get(filters, key)

  defp get_param(filters, key) when is_map(filters),
    do: Map.get(filters, key) || Map.get(filters, Atom.to_string(key))
end
