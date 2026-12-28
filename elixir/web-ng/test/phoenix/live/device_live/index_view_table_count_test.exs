defmodule ServiceRadarWebNGWeb.DeviceLive.IndexViewTableCountTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadarWebNGWeb.DeviceLive.IndexView.Stats
  alias ServiceRadarWebNGWeb.DeviceLive.IndexView.Table

  @moduletag :db_free

  test "Matching Devices header renders exact comma-formatted counts without compacting" do
    for {count, expected} <- [
          {0, "0 total results"},
          {1, "1 total result"},
          {999, "999 total results"},
          {1_000, "1,000 total results"},
          {51_100, "51,100 total results"},
          {1_234_567, "1,234,567 total results"}
        ] do
      assert matching_devices_subtitle(count) == expected
    end

    assert matching_devices_subtitle(nil) == "Counting total results…"
  end

  test "format_stat_number stays compact while format_exact_count preserves full integer precision" do
    assert Stats.format_stat_number(51_100) == "51.1k"
    assert Stats.format_exact_count(51_100) == "51,100"
    assert Stats.format_exact_count(-12_345) == "-12,345"
    assert Stats.format_exact_count(nil) == "0"
  end

  defp matching_devices_subtitle(total_device_count) do
    html =
      render_component(&Table.render/1,
        devices: [],
        selected_devices: MapSet.new(),
        all_selected: false,
        icmp_sparklines: %{},
        icmp_error: nil,
        availability_by_device: %{},
        composite_verdicts_by_device: %{},
        snmp_presence: %{},
        sysmon_presence: %{},
        sysmon_profiles_by_device: %{},
        agent_device_uids: MapSet.new(),
        total_device_count: total_device_count,
        current_page: 1,
        pagination: %{},
        srql: %{query: "in:devices"},
        limit: 20,
        devices_return_path: "/devices",
        current_scope: %{user: %{timezone: "Etc/UTC"}}
      )

    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("header .text-xs.text-sr-muted")
    |> LazyHTML.text()
    |> String.trim()
  end
end
