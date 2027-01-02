defmodule ServiceRadarWebNGWeb.DeviceLive.OverviewRefreshPreservationTest do
  use ExUnit.Case, async: true

  alias Phoenix.LiveView.Lifecycle
  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.DeviceLive.Show

  @moduletag :db_free

  @device_uid "sr:leaf-lon1-01"

  defp loaded_summary do
    %{
      device_uid: @device_uid,
      uptime_seconds: 90_061,
      last_reboot_at: "2026-12-30T12:00:00Z",
      cve_summary: %{total: 3, critical: 1, high: 2, medium: 0, low: 0, kev: 1, max_epss_score: 0.85},
      cve_summary_available: true,
      open_alerts_count: 4,
      open_alerts_available: true,
      cpu_trends: [%{label: "Core 0", current_pct: 12.5, series: [10.0, 12.5]}],
      memory_trends: [%{label: "DRAM", current_pct: 52.0, series: [50.0, 52.0]}],
      memory_breakdown: %{used_pct: 40.0, buffers_pct: 5.0, cached_pct: 20.0, free_pct: 30.0, swap_pct: 5.0},
      sensors: [],
      entities: [],
      resources: []
    }
  end

  defp loaded_heatmap do
    %{
      aggregate_uptime_pct: 99.94,
      total_downtime_seconds: 3240,
      covered_days: 60,
      unknown_days: 305,
      buckets: [%{date: "2026-12-30", band: "100", uptime_pct: 100.0}]
    }
  end

  defp device_socket(load_mode, request_ref, extra_assigns \\ %{}) do
    base_assigns = %{
      __changed__: %{},
      flash: %{},
      current_scope: nil,
      device_uid: @device_uid,
      active_tab: "details",
      device_load_mode: load_mode,
      device_details_request_ref: request_ref,
      details_loading: true,
      hardware_health_summary: loaded_summary(),
      availability_heatmap: loaded_heatmap(),
      has_hardware_health: false,
      has_hardware_inventory: false,
      camera_sources: [],
      camera_relay_session: nil,
      camera_access_recheck_timer: nil
    }

    %Socket{
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      router: ServiceRadarWebNGWeb.Router,
      private: %{live_temp: %{}, lifecycle: %Lifecycle{}},
      assigns: Map.merge(base_assigns, extra_assigns)
    }
  end

  test "refresh preserves hardware_health_summary and availability_heatmap when incoming batch returns nil" do
    ref = make_ref()
    socket = device_socket(:refresh, ref)

    incoming = %{
      __requested_tab__: "details",
      hardware_health_summary: nil,
      availability_heatmap: nil,
      has_hardware_health: false,
      has_hardware_inventory: false
    }

    assert {:noreply, updated} =
             Show.handle_info({:device_details_loaded, @device_uid, ref, incoming}, socket)

    assert updated.assigns.hardware_health_summary == loaded_summary()
    assert updated.assigns.availability_heatmap == loaded_heatmap()
    assert updated.assigns.details_loading == false
  end

  test "refresh preserves transiently failed overview sub-fields while applying fresh available values" do
    ref = make_ref()
    socket = device_socket(:refresh, ref)

    partial_incoming = %{
      __requested_tab__: "details",
      hardware_health_summary: %{
        device_uid: @device_uid,
        uptime_seconds: nil,
        last_reboot_at: nil,
        cve_summary: nil,
        cve_summary_available: false,
        open_alerts_count: 0,
        open_alerts_available: true,
        cpu_trends: [],
        memory_trends: [],
        memory_breakdown: nil,
        sensors: [],
        entities: [],
        resources: []
      },
      availability_heatmap: %{loaded_heatmap() | covered_days: 61},
      has_hardware_health: false,
      has_hardware_inventory: false
    }

    assert {:noreply, updated} =
             Show.handle_info({:device_details_loaded, @device_uid, ref, partial_incoming}, socket)

    summary = updated.assigns.hardware_health_summary
    assert summary.uptime_seconds == 90_061
    assert summary.last_reboot_at == "2026-12-30T12:00:00Z"
    assert summary.cve_summary == loaded_summary().cve_summary
    assert summary.cve_summary_available == true
    assert summary.open_alerts_count == 0
    assert summary.open_alerts_available == true
    assert summary.cpu_trends == loaded_summary().cpu_trends
    assert summary.memory_trends == loaded_summary().memory_trends
    assert summary.memory_breakdown == loaded_summary().memory_breakdown
    assert updated.assigns.availability_heatmap.covered_days == 61
  end

  test "full load replaces hardware_health_summary and availability_heatmap wholesale" do
    ref = make_ref()
    socket = device_socket(:full, ref)

    incoming = %{
      __requested_tab__: "details",
      hardware_health_summary: nil,
      availability_heatmap: nil,
      has_hardware_health: false,
      has_hardware_inventory: false
    }

    assert {:noreply, updated} =
             Show.handle_info({:device_details_loaded, @device_uid, ref, incoming}, socket)

    assert updated.assigns.hardware_health_summary == nil
    assert updated.assigns.availability_heatmap == nil
  end
end
