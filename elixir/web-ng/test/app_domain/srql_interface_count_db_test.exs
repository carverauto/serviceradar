defmodule ServiceRadarWebNG.SRQLInterfaceCountDbTest do
  @moduledoc """
  `in:interfaces ... stats:count()` as Postgres answers it, for each clause that changes
  the shape of the statement: `latest:true`, a filter, a time range, the settings join.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SRQL

  @moduletag :web_ng_shared_fixture_db

  @scope %Scope{user: nil, permissions: MapSet.new(["devices.view"])}

  @counts [
    {"", 3},
    {"latest:true", 3},
    {"if_oper_status:2", 2},
    {"latest:true if_oper_status:2", 2},
    {~s(latest:true !if_alias:""), 2},
    {"time:last_7d", 2},
    {"latest:true time:last_7d", 2},
    {"favorited:true", 2},
    {"latest:true favorited:true", 2},
    {"latest:true favorited:false", 1},
    {"time:last_7d favorited:true if_oper_status:1", 1},
    {"latest:true time:last_7d favorited:true if_oper_status:1", 1}
  ]

  setup do
    :ok = Sandbox.checkout(Repo)
    Sandbox.mode(Repo, {:shared, self()})

    now = DateTime.utc_now(:second)
    long_ago = DateTime.shift(now, day: -10)
    [first, second] = devices = for n <- 1..2, do: "interface-count-#{n}-#{System.unique_integer([:positive])}"

    # Both devices have a "port-1": a port is a device and an interface together.
    interfaces = [
      %{device_id: first, interface_uid: "port-1", if_oper_status: 1, if_alias: "uplink", timestamp: now},
      %{device_id: first, interface_uid: "port-2", if_oper_status: 2, if_alias: "", timestamp: now},
      %{device_id: second, interface_uid: "port-1", if_oper_status: 2, if_alias: "spare", timestamp: long_ago}
    ]

    settings = for device <- devices, do: %{device_id: device, interface_uid: "port-1", favorited: true}

    insert("ocsf_devices", Enum.map(devices, &%{uid: &1}))
    insert("discovered_interfaces", interfaces)
    insert("interface_settings", settings)

    %{ports: ~s|in:interfaces device_id:("#{first}","#{second}")|}
  end

  test "the count is the number of ports that match", %{ports: ports} do
    answers =
      for {filters, _count} <- @counts do
        {filters, SRQL.query(~s|#{ports} #{filters} stats:"count() as ports"|, %{scope: @scope})}
      end

    assert for({filters, {:ok, %{"results" => [%{"ports" => count}]}}} <- answers, do: {filters, count}) == @counts,
           inspect(answers, pretty: true)
  end

  defp insert(table, rows) do
    count = length(rows)
    {^count, _} = Repo.insert_all(table, rows, prefix: "platform")
  end
end
