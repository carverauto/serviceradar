defmodule ServiceRadarWebNGWeb.Settings.GnmiProfilesLiveUnitTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.MetricsPresets

  @moduletag :db_free

  test "AI fabric preset keys compile expected subscriptions/mappings and round-trip checkbox selection" do
    for {preset, expected_keys} <- [
          {"standard_interface", ~w(in_octets out_octets mtu errors_discards_fcs)},
          {"spectrum_x_roce", ~w(in_octets out_octets mtu errors_discards_fcs roce_qos optics_dom wjh_events)},
          {"arista_sonic_optics", ~w(in_octets out_octets mtu errors_discards_fcs optics_dom bgp_state)}
        ] do
      defaults = MetricsPresets.selected_keys_for_preset(preset)
      for key <- expected_keys, do: assert(key in defaults)

      %{subscriptions: subscriptions, metric_mappings: metric_mappings} =
        MetricsPresets.compile_selection(defaults)

      assert subscriptions != []
      assert metric_mappings != []

      round_tripped = MetricsPresets.selected_keys_from_profile(preset, metric_mappings)
      for key <- expected_keys, do: assert(key in round_tripped)
    end
  end

  test "compile_selection keeps ON_CHANGE oper-status when interface counters are selected and formats labels" do
    %{subscriptions: subscriptions, metric_mappings: _mappings} =
      MetricsPresets.compile_selection(~w(in_octets roce_qos))

    assert Enum.any?(subscriptions, fn sub ->
             sub["path"] == "/interfaces/interface[name=*]/state/oper-status" and
               sub["mode"] == "ON_CHANGE"
           end)

    assert Enum.any?(subscriptions, &String.contains?(&1["path"], "qos"))
    assert MetricsPresets.preset_label("spectrum_x_roce") == "Spectrum-X RoCEv2"
    assert MetricsPresets.preset_label(nil) == "Custom"
  end
end
