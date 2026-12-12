defmodule ServiceRadar.Inventory.NormalizeInterfaceMetricsConfigTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.Changes.NormalizeInterfaceMetricsConfig
  alias ServiceRadar.Inventory.InterfaceMetrics

  test "only indexed host inventory without a discovered catalog uses agent chart selections" do
    for source <- ["host_inventory", "sysmon"] do
      host = %{if_index: 31, metadata: %{"source" => source}, available_metrics: nil}
      assert InterfaceMetrics.sysmon?(host)
      assert InterfaceMetrics.sysmon?(%{host | available_metrics: []})

      refute InterfaceMetrics.sysmon?(%{host | if_index: 0})
      refute InterfaceMetrics.sysmon?(%{host | metadata: %{}})
      refute InterfaceMetrics.sysmon?(%{host | available_metrics: [%{"name" => "ifInOctets"}]})
    end
  end

  test "enabling with no selected metrics applies the default counters" do
    assert NormalizeInterfaceMetricsConfig.normalize([], true) ==
             {InterfaceMetrics.default_selected(), true}

    assert NormalizeInterfaceMetricsConfig.normalize(nil, true) ==
             {InterfaceMetrics.default_selected(), true}
  end

  test "keeps an explicit selection when collection is enabled" do
    assert NormalizeInterfaceMetricsConfig.normalize(["ifHCInOctets"], true) ==
             {["ifHCInOctets"], true}
  end

  test "disabling clears the selection" do
    assert NormalizeInterfaceMetricsConfig.normalize(["ifInOctets"], false) == {[], false}
  end

  test "nil enabled follows whether any metrics are selected" do
    assert NormalizeInterfaceMetricsConfig.normalize(["ifOutOctets"], nil) ==
             {["ifOutOctets"], true}

    assert NormalizeInterfaceMetricsConfig.normalize([], nil) == {[], false}
  end
end
