defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceDataMetricsTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData

  @moduletag :db_free

  defmodule RecordingSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query(query, _opts) do
      send(self(), {:srql, query})
      {:ok, %{"results" => []}}
    end

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})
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

  test "interface detail preserves the time window and gives discovered SNMP counters priority" do
    host =
      Map.merge(@iface, %{
        "metadata" => %{"source" => "sysmon"},
        "metrics_selected" => ["network.packets_recv"]
      })

    assert {:empty, query} =
             InterfaceData.load_interface_metric_section(RecordingSRQL, "node-c", host, [host], %{},
               time_range: "last_1h",
               bucket: "1m",
               limit: 100
             )

    assert query =~ "metric_type:sysmon.network"
    assert query =~ ~s(metric_name:["network.packets_recv"])
    assert query =~ "time:last_1h bucket:1m agg:rate series:metric_name limit:100"

    dual =
      Map.merge(host, %{
        "available_metrics" => [%{"name" => "ifInOctets"}],
        "metrics_selected" => ["ifInOctets"]
      })

    assert {:empty, query} =
             InterfaceData.load_interface_metric_section(RecordingSRQL, "node-c", dual, [dual], %{})

    assert query =~ "in:snmp_metrics"
    assert query =~ ~s(metric_name:["ifHCInOctets","ifInOctets"])
    refute query =~ "sysmon"
  end

  test "favorited interfaces still query SNMP even when collection is off" do
    metrics =
      InterfaceData.load_interface_metrics(
        RecordingSRQL,
        "sr:udm",
        MapSet.new(["br0"]),
        MapSet.new(),
        [@iface],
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
