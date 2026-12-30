defmodule ServiceRadar.Observability.CapacityForecasting.InterfaceCapacityTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Observability.CapacityForecasting.InterfaceCapacity

  defmodule RepoSpy do
    @moduledoc false

    def one(query) do
      send(Process.get(:interface_capacity_test_pid), {:interface_capacity_query, query})

      %{
        device_id: "device-a",
        device_ip: "10.0.0.10",
        if_index: 7,
        if_name: "uplink",
        if_alias: "core",
        speed_bps: 1_000_000_000,
        if_speed: nil,
        timestamp: ~U[2026-06-12 12:00:00Z],
        partition: "edge-a"
      }
    end
  end

  setup do
    Process.put(:interface_capacity_test_pid, self())

    on_exit(fn ->
      Process.delete(:interface_capacity_test_pid)
    end)
  end

  test "lookup is constrained to the forecast row partition" do
    row = %{
      "partition" => "edge-a",
      "target_device_ip" => "10.0.0.10",
      "if_index" => 7
    }

    assert {:ok, %{speed_bps: 1_000_000_000, partition: "edge-a"}} =
             InterfaceCapacity.resolve(row, repo: RepoSpy)

    assert_receive {:interface_capacity_query, query}

    assert Enum.any?(query.wheres, fn where ->
             where.expr |> Macro.to_string() |> String.contains?("partition")
           end)
  end

  test "missing partition skips instead of running an unscoped lookup" do
    assert {:ok, %{skip_reason: :missing_partition}} =
             InterfaceCapacity.resolve(%{"target_device_ip" => "10.0.0.10", "if_index" => 7},
               repo: RepoSpy
             )

    refute_receive {:interface_capacity_query, _query}
  end

  defmodule ConfigurableRepoSpy do
    @moduledoc false

    def one(query) do
      send(Process.get(:interface_capacity_test_pid), {:interface_capacity_query, query})
      Process.get(:interface_capacity_repo_result)
    end
  end

  test "falls back to discovered_interfaces.if_name when if_index is missing" do
    cases = [
      {%{"partition" => "edge-a", "device_id" => "switch-core-01", "if_name" => "Ethernet1/1"},
       "Ethernet1/1"},
      {%{
         "partition" => "edge-a",
         "device_id" => "switch-core-01",
         "interface" => "ethernet-1/1"
       }, "ethernet-1/1"},
      {%{
         "partition" => "edge-a",
         "device_id" => "switch-core-01",
         "if_index" => nil,
         "tags" => %{"interface" => "Ethernet1/1"}
       }, "Ethernet1/1"},
      {%{
         "partition" => "edge-a",
         "device_id" => "switch-core-01",
         "tags" => ~s({"interface":"ethernet-1/2"})
       }, "ethernet-1/2"}
    ]

    for {row, expected_name} <- cases do
      Process.put(:interface_capacity_repo_result, %{
        device_id: "switch-core-01",
        device_ip: "192.0.2.10",
        if_index: 7,
        if_name: expected_name,
        if_alias: "uplink",
        speed_bps: nil,
        if_speed: 10_000_000_000,
        timestamp: ~U[2026-06-12 12:00:00Z],
        partition: "edge-a"
      })

      assert {:ok, %{speed_bps: 10_000_000_000, if_name: ^expected_name}} =
               InterfaceCapacity.resolve(row, repo: ConfigurableRepoSpy)

      assert_receive {:interface_capacity_query, query}
      wheres = Enum.map(query.wheres, &Macro.to_string(&1.expr))
      assert Enum.any?(wheres, &String.contains?(&1, "if_name"))
      refute Enum.any?(wheres, &String.contains?(&1, "if_index"))

      assert Enum.any?(
               query.wheres,
               &Enum.any?(&1.params, fn {val, _} -> val == expected_name end)
             )
    end
  after
    Process.delete(:interface_capacity_repo_result)
  end

  test "if_index takes precedence over if_name and tags.interface when present" do
    Process.put(:interface_capacity_repo_result, %{
      device_id: "switch-core-01",
      device_ip: "192.0.2.10",
      if_index: 7,
      if_name: "Ethernet1/1",
      if_alias: "uplink",
      speed_bps: 10_000_000_000,
      if_speed: nil,
      timestamp: ~U[2026-06-12 12:00:00Z],
      partition: "edge-a"
    })

    row = %{
      "partition" => "edge-a",
      "device_id" => "switch-core-01",
      "if_index" => 7,
      "if_name" => "Ethernet9/9",
      "tags" => %{"interface" => "Ethernet9/9"}
    }

    assert {:ok, %{speed_bps: 10_000_000_000, if_index: 7}} =
             InterfaceCapacity.resolve(row, repo: ConfigurableRepoSpy)

    assert_receive {:interface_capacity_query, query}
    wheres = Enum.map(query.wheres, &Macro.to_string(&1.expr))
    assert Enum.any?(wheres, &String.contains?(&1, "if_index"))
    refute Enum.any?(wheres, &String.contains?(&1, "if_name"))
  after
    Process.delete(:interface_capacity_repo_result)
  end

  test "if_name fallback marks missing speed and skips when neither if_index nor if_name is set" do
    Process.put(:interface_capacity_repo_result, %{
      device_id: "switch-core-01",
      device_ip: "192.0.2.10",
      if_index: nil,
      if_name: "Ethernet1/1",
      if_alias: nil,
      speed_bps: nil,
      if_speed: nil,
      timestamp: ~U[2026-06-12 12:00:00Z],
      partition: "edge-a"
    })

    assert {:ok, %{speed_bps: nil, skip_reason: :missing_interface_capacity}} =
             InterfaceCapacity.resolve(
               %{
                 "partition" => "edge-a",
                 "device_id" => "switch-core-01",
                 "tags" => %{"interface" => "Ethernet1/1"}
               },
               repo: ConfigurableRepoSpy
             )

    assert_receive {:interface_capacity_query, _query}

    assert {:ok, %{skip_reason: :missing_if_index}} =
             InterfaceCapacity.resolve(
               %{"partition" => "edge-a", "device_id" => "switch-core-01", "tags" => %{}},
               repo: ConfigurableRepoSpy
             )

    refute_receive {:interface_capacity_query, _query}
  after
    Process.delete(:interface_capacity_repo_result)
  end
end
