defmodule ServiceRadarWebNGWeb.Settings.GnmiProfilesLiveUnitTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadar.Gnmi.Presets
  alias ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.MetricsPresets
  alias ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.ProfilesPanel

  @moduletag :db_free

  test "AI fabric preset keys compile expected subscriptions/mappings and round-trip checkbox selection" do
    for {preset, expected_keys} <- [
          {"standard_interface", ~w(in_octets out_octets mtu errors_discards_fcs)},
          {"spectrum_x_roce", ~w(in_octets out_octets mtu errors_discards_fcs roce_qos optics_dom wjh_events)},
          {"arista_sonic_optics", ~w(in_octets out_octets mtu errors_discards_fcs optics_dom bgp_state)},
          {"routing_control_plane", ~w(routing_bgp_counters routing_bgp_state routing_igp_state routing_bfd_state)}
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

  test "routing_control_plane preset compiles canonical keyed OpenConfig subscriptions and mappings across create and edit" do
    opts = [sample_interval_seconds: 15, heartbeat_interval_seconds: 90]
    canonical = Presets.for_preset(:routing_control_plane, opts)

    selected = MetricsPresets.selected_keys_for_preset("routing_control_plane")
    compiled = MetricsPresets.compile_selection(selected, opts)

    assert compiled.subscriptions == canonical.subscriptions
    assert compiled.metric_mappings == canonical.metric_mappings
    assert length(compiled.subscriptions) == 9
    assert length(compiled.metric_mappings) == 9

    # Editing an existing routing_control_plane profile must preserve all 9 canonical subscriptions and mappings
    edit_keys = MetricsPresets.selected_keys_from_profile(:routing_control_plane, compiled.metric_mappings)
    recompiled = MetricsPresets.compile_selection(edit_keys, opts)

    assert recompiled.subscriptions == canonical.subscriptions
    assert recompiled.metric_mappings == canonical.metric_mappings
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

  test "profiles_panel omits manual NATS KV sync button and renders compact 5-column tables with hostnames" do
    profiles = [
      %{
        id: "11111111-1111-4111-8111-111111111111",
        name: "Leaf Switch Telemetry",
        description: "OpenConfig interface and optics streaming for rack switches",
        enabled: true,
        preset: :arista_sonic_optics,
        connection_mode: :dial_in,
        port: 6030,
        pool_id: "pool-core-01",
        sample_interval_seconds: 10,
        target_query: "in:devices vendor:Arista",
        credential_secret_id: nil,
        credential_rule_id: nil
      },
      %{
        id: "22222222-2222-4222-8222-222222222222",
        name: "NAT Fabric Tunnel",
        description: nil,
        enabled: false,
        preset: :spectrum_x_roce,
        connection_mode: :dial_out_grpctunnel,
        port: 9339,
        pool_id: "pool-edge-02",
        sample_interval_seconds: 30,
        target_query: "in:devices tags.role:spine",
        credential_secret_id: "33333333-3333-4333-8333-333333333333",
        credential_rule_id: nil
      }
    ]

    assignments = [
      %{
        profile_id: "11111111-1111-4111-8111-111111111111",
        device_uid: "sr:synth-leaf-01",
        endpoint: "192.0.2.11:6030",
        pool_id: "pool-core-01",
        block_id: 7,
        connection_mode: :dial_in,
        sync_status: :synced,
        enabled: true,
        redacted_error: nil,
        gap_count: 0
      },
      %{
        profile_id: "11111111-1111-4111-8111-111111111111",
        override_id: "44444444-4444-4444-8444-444444444444",
        device_uid: "sr:synth-leaf-02",
        endpoint: "192.0.2.12:6030",
        pool_id: "pool-core-01",
        block_id: 8,
        connection_mode: :dial_in,
        sync_status: :pending,
        enabled: true,
        redacted_error: nil,
        gap_count: 0
      },
      %{
        profile_id: nil,
        override_id: "55555555-5555-4555-8555-555555555555",
        device_uid: "sr:synth-leaf-03",
        endpoint: "192.0.2.13:9339",
        pool_id: "pool-edge-02",
        block_id: 9,
        connection_mode: :dial_out_grpctunnel,
        sync_status: :disabled,
        enabled: true,
        redacted_error: nil,
        gap_count: 2
      }
    ]

    assignment_devices = %{
      "sr:synth-leaf-01" => %{uid: "sr:synth-leaf-01", hostname: "leaf-01.example.com", ip: "192.0.2.11"},
      "sr:synth-leaf-02" => %{uid: "sr:synth-leaf-02", hostname: nil, ip: "192.0.2.12"}
    }

    html =
      render_component(&ProfilesPanel.profiles_panel/1,
        profiles: profiles,
        assignments: assignments,
        assignment_devices: assignment_devices,
        profile_target_counts: %{
          "11111111-1111-4111-8111-111111111111" => {:ok, 2},
          "22222222-2222-4222-8222-222222222222" => {:ok, 1}
        }
      )

    doc = LazyHTML.from_fragment(html)

    refute has_selector?(doc, "#gnmi-sync-kv-button")
    refute html =~ "Sync to NATS KV"
    refute html =~ "serviceradar-gnmi-desired"
    refute html =~ "128-block"
    assert html =~ "Changes sync automatically to gNMI collectors"
    assert html =~ "2 active of 3 target assignment(s)"
    assert has_selector?(doc, "#gnmi-new-profile-button")

    profile_headers =
      doc
      |> LazyHTML.query("table.sr-gnmi-profiles-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert profile_headers == ["Profile", "Collector / Transport", "Target Query", "Targets", "Actions"]

    assert has_selector?(doc, "a[href='/settings/networks/gnmi/11111111-1111-4111-8111-111111111111/edit']")
    assert has_selector?(doc, "button[phx-click='toggle_profile'][aria-label='Disable Leaf Switch Telemetry']")
    assert has_selector?(doc, "button[phx-click='toggle_profile'][aria-label='Enable NAT Fabric Tunnel']")
    assert has_selector?(doc, "button[phx-click='delete_profile'][data-confirm='Delete this gNMI profile?']")

    toggle_text =
      doc
      |> LazyHTML.query("button[phx-click='toggle_profile']")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert toggle_text == ["", ""]

    assignment_headers =
      doc
      |> LazyHTML.query("table.sr-gnmi-assignments-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert assignment_headers == ["Device", "Endpoint", "Pool / Mode", "Sync", "Gaps"]

    assert doc |> LazyHTML.query("a[href='/devices/sr%3Asynth-leaf-01']") |> LazyHTML.text() |> String.trim() ==
             "leaf-01.example.com"

    assert has_selector?(doc, "table.sr-gnmi-assignments-table [title='sr:synth-leaf-01']")

    assert doc |> LazyHTML.query("a[href='/devices/sr%3Asynth-leaf-02']") |> LazyHTML.text() |> String.trim() ==
             "192.0.2.12"

    assert doc |> LazyHTML.query("a[href='/devices/sr%3Asynth-leaf-03']") |> LazyHTML.text() |> String.trim() ==
             "sr:synth-leaf-03"

    refute has_selector?(doc, "table.sr-gnmi-assignments-table div[title='sr:synth-leaf-03']")

    assert has_selector?(doc, "[data-testid='assignment-source-profile']")
    assert has_selector?(doc, "[data-testid='assignment-source-override']")
    assert has_selector?(doc, "[data-testid='assignment-source-standalone']")
  end

  test "profiles_panel empty state spans 5 columns" do
    html = render_component(&ProfilesPanel.profiles_panel/1, profiles: [], assignments: [])
    doc = LazyHTML.from_fragment(html)

    assert has_selector?(doc, "table.sr-gnmi-profiles-table td[colspan='5']")
  end

  defp has_selector?(doc, selector) do
    doc |> LazyHTML.query(selector) |> LazyHTML.to_tree() != []
  end
end
