defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceDataMetricsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData

  @moduletag :db_free

  defmodule RecordingSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query(query, _opts) do
      send(owner_pid(), {:srql, query})
      {:ok, %{"results" => []}}
    end

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})

    defp owner_pid do
      case Process.get(:"$callers") do
        [_ | _] = callers -> List.last(callers)
        _ -> self()
      end
    end
  end

  defmodule SampleSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query(_query, _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "metric_name" => "ifInOctets",
             "timestamp" => DateTime.to_iso8601(~U[2026-08-16 00:00:00Z]),
             "value" => 100.0
           }
         ],
         "viz" => %{
           "suggestions" => [
             %{"kind" => "timeseries", "x" => "timestamp", "y" => "value", "series" => "metric_name"}
           ]
         }
       }}
    end

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})
  end

  @iface %{
    "interface_uid" => "br0",
    "if_index" => 29,
    "if_name" => "br0",
    "metrics_selected" => []
  }
  @discovered Map.put(@iface, "available_metrics", [%{"name" => "ifInOctets", "oid" => "1.3.6.1.2.1.2.2.1.10"}])

  test "enabled host favorites use the same Sysmon byte counters as interface history" do
    host = Map.merge(@iface, %{"metadata" => %{"source" => "host_inventory"}, "available_metrics" => nil})
    favorites = MapSet.new(["br0"])

    metrics =
      InterfaceData.load_interface_metrics(
        RecordingSRQL,
        "node-b",
        favorites,
        favorites,
        [host],
        %{}
      )

    assert_received {:srql, query}
    assert query =~ "in:timeseries_metrics metric_type:sysmon.network"
    assert query =~ ~s(device_id:"node-b" if_index:29)
    assert query =~ ~s(metric_name:["network.bytes_recv","network.bytes_sent"])
    assert metrics.message =~ "Sysmon"
    refute metrics.message =~ "SNMP"
  end

  test "explicitly hidden Sysmon favorites stay hidden without issuing a fallback query" do
    host = Map.merge(@iface, %{"metadata" => %{"source" => "sysmon"}, "metrics_enabled" => false})

    metrics =
      InterfaceData.load_interface_metrics(RecordingSRQL, "node-d", MapSet.new(["br0"]), MapSet.new(), [host], %{})

    refute_received {:srql, _}
    assert metrics.has_favorited
    assert metrics.panels == []
    assert metrics.message =~ "hidden"
    refute metrics.message =~ "SNMP"
  end

  test "a favorite with a discovered catalog ignores its earlier agent selection" do
    dual =
      Map.merge(@iface, %{
        "metadata" => %{"source" => "sysmon"},
        "available_metrics" => [%{"name" => "ifInOctets", "oid" => "1.3.6.1.2.1.2.2.1.10"}]
      })

    setting = %InterfaceSettings{
      interface_uid: "br0",
      favorited: true,
      metrics_enabled: false,
      metrics_selected: [],
      sysmon_metrics_selected: ["network.packets_recv"]
    }

    rows = InterfaceData.apply_interface_settings([dual], %{"br0" => setting})
    enabled = InterfaceData.metrics_enabled_uids(rows)
    metrics = InterfaceData.load_interface_metrics(RecordingSRQL, "node-c", MapSet.new(["br0"]), enabled, rows, %{})

    assert_received {:srql, "in:snmp_metrics " <> query}
    assert query =~ ~s("ifInOctets")
    assert query =~ ~s("ifOutOctets")
    refute query =~ "network."
    assert metrics.action == :enable_favorited_metrics
  end

  test "a favorite that lost its catalog charts its own selection, not the SNMP one" do
    host = Map.put(@iface, "metadata", %{"source" => "sysmon"})

    setting = %InterfaceSettings{
      interface_uid: "br0",
      favorited: true,
      metrics_enabled: true,
      metrics_selected: ["ifInErrors", "ifInOctets"]
    }

    load = fn setting ->
      rows = InterfaceData.apply_interface_settings([host], %{"br0" => setting})
      enabled = InterfaceData.metrics_enabled_uids(rows)
      {enabled, InterfaceData.load_interface_metrics(RecordingSRQL, "node-c", MapSet.new(["br0"]), enabled, rows, %{})}
    end

    {_, _} = load.(%{setting | sysmon_metrics_selected: ["network.packets_sent"]})
    assert_received {:srql, query}
    assert query =~ ~s(metric_name:["network.packets_sent"])

    {_, _} = load.(setting)
    assert_received {:srql, query}
    assert query =~ ~s(metric_name:["network.bytes_recv"])

    {enabled, metrics} = load.(%{setting | sysmon_metrics_selected: []})
    refute_received {:srql, _}
    assert enabled == MapSet.new()
    assert metrics.message =~ "hidden"
  end

  test "a hidden Sysmon favorite does not mask the state of an SNMP favorite" do
    host =
      Map.merge(@iface, %{
        "interface_uid" => "br1",
        "if_index" => 31,
        "metadata" => %{"source" => "sysmon"},
        "metrics_enabled" => false
      })

    favorites = MapSet.new(["br0", "br1"])
    load = &InterfaceData.load_interface_metrics(RecordingSRQL, "node-d", favorites, &1, [host, @discovered], %{})

    off = load.(MapSet.new())
    assert off.action == :enable_favorited_metrics
    assert off.message =~ "SNMP collection is off"

    on = load.(MapSet.new(["br0"]))
    assert is_nil(on.action)
    assert on.message =~ "No SNMP samples yet"
  end

  test "favorited interfaces still query SNMP even when collection is off" do
    metrics =
      InterfaceData.load_interface_metrics(
        RecordingSRQL,
        "sr:udm",
        MapSet.new(["br0"]),
        MapSet.new(),
        [@discovered],
        %{}
      )

    assert metrics.has_favorited
    assert metrics.favorited_count == 1
    assert metrics.action == :enable_favorited_metrics
    assert metrics.message =~ "collection is off"
    assert_received {:srql, query}
    assert query =~ "in:snmp_metrics"
    assert query =~ "if_index:29"
  end

  test "favorites without discovered counters point at discovery and keep the charts they have" do
    inferred = Map.put(@iface, "inferred_from_metrics", true)
    load = &InterfaceData.load_interface_metrics(&1, "sr:udm", MapSet.new(["br0"]), MapSet.new(), [&2], %{})

    for row <- [@iface, inferred] do
      empty = load.(RecordingSRQL, row)
      assert empty.action == :discover
      assert empty.message =~ "run interface discovery"
      assert [_ | _] = load.(SampleSRQL, row).panels
    end
  end

  test "existing SNMP samples render for favorites without a settings flag" do
    metrics =
      InterfaceData.load_interface_metrics(
        SampleSRQL,
        "sr:udm",
        MapSet.new(["br0"]),
        MapSet.new(),
        [@iface],
        %{}
      )

    assert metrics.panels != []
    assert is_nil(metrics.action)
  end

  test "enabled favorites with no samples point at the polling agent" do
    metrics =
      InterfaceData.load_interface_metrics(
        RecordingSRQL,
        "sr:udm",
        MapSet.new(["br0"]),
        MapSet.new(["br0"]),
        [@iface],
        %{}
      )

    assert metrics.action == nil
    assert metrics.message =~ "No SNMP samples yet"
  end
end
