defmodule ServiceRadarWebNGWeb.Components.CameraRadarLabelTest do
  @moduledoc """
  A radar reads as a radar on the device page, the operations dashboard and
  the recording policies; a camera, and a source whose plugin reported no kind,
  carry no label.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DashboardLive.Index.CameraPanel
  alias ServiceRadarWebNGWeb.DeviceLive.CameraComponents
  alias ServiceRadarWebNGWeb.Settings.RecordingLive.PolicyComponents

  @moduletag :db_free

  setup do
    # Both surfaces link through verified routes, which need the endpoint.
    if is_nil(Process.whereis(ServiceRadarWebNGWeb.Endpoint)) do
      start_supervised!(ServiceRadarWebNGWeb.Endpoint)
    end

    :ok
  end

  test "the device page labels only the radar" do
    for {kind, expected} <- [radar: 1, camera: 0, nil: 0] do
      source = %{
        id: "source-yard",
        vendor: "axis",
        display_name: "Yard",
        sensor_kind: kind,
        stream_profiles: []
      }

      assert radar_labels(&CameraComponents.camera_streams_section/1, camera_sources: [source]) == expected,
             "sensor_kind #{inspect(kind)}"
    end
  end

  test "the operations dashboard labels a radar in live previews and in inventory tiles" do
    preview = %{
      camera_source_id: "radar-preview",
      sensor_kind: :radar,
      label: "Yard radar",
      detail: "Primary stream",
      source_status: "available",
      session: nil,
      error: nil
    }

    tiles = [
      %{id: "radar-inventory", sensor_kind: :radar, label: "Gate radar", status: "available"},
      %{id: "camera-inventory", sensor_kind: :camera, label: "Gate camera", status: "available"}
    ]

    dashboard = %{
      camera_summary: %{total: 3, online: 3, offline: 0, recording: 0, tiles: tiles},
      camera_preview_tiles: [preview],
      camera_recording_ids: MapSet.new()
    }

    assert radar_labels(&CameraPanel.render/1, dashboard: dashboard) == 2
  end

  test "the recording policies label a radar, read with the policy or from the camera list" do
    policies = [
      %{id: "with-camera", camera_source_id: "radar-a", camera_source: %{display_name: "Yard", sensor_kind: :radar}},
      %{id: "from-list", camera_source_id: "radar-b"},
      %{id: "unloaded", camera_source_id: "radar-b", camera_source: %Ash.NotLoaded{field: :camera_source}},
      %{id: "camera", camera_source_id: "camera-a"},
      %{id: "unknown", camera_source_id: "not-listed"}
    ]

    sources = [
      %{id: "radar-b", display_name: "Gate", device_uid: "sr:gate", sensor_kind: :radar},
      %{id: "camera-a", display_name: "Door", device_uid: "sr:door", sensor_kind: :camera}
    ]

    assigns = [policies: policies, sources: sources, can_manage?: false]
    assert radar_labels(&PolicyComponents.policies_table_card/1, assigns) == 3
  end

  defp radar_labels(component, assigns) do
    component
    |> render_component(assigns)
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-role='camera-radar-badge']")
    |> Enum.count()
  end
end
