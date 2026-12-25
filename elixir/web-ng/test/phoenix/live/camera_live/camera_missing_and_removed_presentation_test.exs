defmodule ServiceRadarWebNGWeb.CameraLive.CameraMissingAndRemovedPresentationTest do
  @moduledoc """
  How a missing or removed camera, or a radar, reads where it is shown outside its own page:
  the device page's camera section, the recording pickers, and a retained-footage
  result.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.CameraRecordingSettings
  alias ServiceRadarWebNGWeb.CameraLive.LifecycleComponents
  alias ServiceRadarWebNGWeb.DeviceLive.CameraComponents

  @moduletag :db_free

  @missing_since ~U[2026-03-02 09:00:00Z]
  @retired_at ~U[2026-03-04 10:30:00Z]

  describe "device camera section" do
    test "a source last reported available but now missing reads Missing and offers no relay" do
      active = source("cam-active", "Lobby Camera", nil)
      missing = source("cam-missing", "Dock Camera", @missing_since)

      document =
        (&CameraComponents.camera_streams_section/1)
        |> render_component(camera_sources: [active, missing])
        |> LazyHTML.from_fragment()

      relay_sources =
        document
        |> LazyHTML.query("[phx-click='open_camera_relay']")
        |> LazyHTML.attribute("phx-value-camera_source_id")
        |> Enum.uniq()

      assert relay_sources == ["cam-active"]

      text = LazyHTML.text(document)
      assert text =~ "Available"
      assert text =~ "Missing"
      assert text =~ "Its vendor no longer reports this camera"
    end

    test "offline, disabled, and unavailable sources show status badges and offer no relay while openable statuses do" do
      blocked = [
        source_with_status("cam-offline", "Gate Offline", "offline"),
        source_with_status("cam-offline-ws", "Gate Offline Whitespace", " OFFLINE "),
        source_with_status("cam-disabled", "Gate Disabled", "disabled"),
        source_with_status("cam-unavailable", "Gate Unavailable", "unavailable")
      ]

      openable = [
        source_with_status("cam-available", "Lobby Available", "available"),
        source_with_status("cam-degraded", "Lobby Degraded", "degraded"),
        source_with_status("cam-unknown", "Lobby Unknown", "unknown"),
        source_with_status("cam-nil", "Lobby Unset", nil)
      ]

      document =
        (&CameraComponents.camera_streams_section/1)
        |> render_component(camera_sources: blocked ++ openable)
        |> LazyHTML.from_fragment()

      relay_sources =
        document
        |> LazyHTML.query("[phx-click='open_camera_relay']")
        |> LazyHTML.attribute("phx-value-camera_source_id")
        |> Enum.sort()

      assert relay_sources == ["cam-available", "cam-degraded", "cam-nil", "cam-unknown"]

      text = LazyHTML.text(document)
      assert text =~ "Offline"
      assert text =~ "Disabled"
      assert text =~ "Unavailable"
      assert text =~ "Relay unavailable"

      assert CameraComponents.camera_source_status_label(%{availability_status: "offline"}) == "Offline"
      assert CameraComponents.camera_source_status_variant(%{availability_status: "offline"}) == "error"
      assert CameraComponents.camera_source_status_label(%{availability_status: "disabled"}) == "Disabled"
      assert CameraComponents.camera_source_status_variant(%{availability_status: "disabled"}) == "ghost"
    end
  end

  describe "recording pickers" do
    test "mark a missing camera and leave an active one unmarked" do
      assert CameraRecordingSettings.camera_source_option_label(source("a", "Lobby Camera", nil)) ==
               "Lobby Camera (sr:device-a)"

      assert CameraRecordingSettings.camera_source_option_label(source("b", "Dock Camera", @missing_since)) ==
               "Dock Camera (sr:device-b) · Missing"
    end

    test "mark a radar, also when it is missing" do
      radar = "a" |> source("Yard", nil) |> Map.put(:sensor_kind, :radar)

      assert CameraRecordingSettings.camera_source_option_label(radar) == "Yard (sr:device-a) · Radar"

      assert CameraRecordingSettings.camera_source_option_label(%{radar | missing_since: @missing_since}) ==
               "Yard (sr:device-a) · Radar · Missing"
    end
  end

  describe "removed_detail/1" do
    test "shows when and why the camera was removed" do
      document =
        (&LifecycleComponents.removed_detail/1)
        |> render_component(
          id: "hit-removed",
          source: %{retired_at: @retired_at, retired_reason: "vendor_removed"}
        )
        |> LazyHTML.from_fragment()

      assert document |> LazyHTML.query("#hit-removed-retired-at") |> LazyHTML.attribute("datetime") ==
               [DateTime.to_iso8601(@retired_at)]

      assert LazyHTML.text(document) =~ "its vendor stopped reporting it"
    end

    test "renders nothing for a camera that was not removed" do
      html =
        render_component(&LifecycleComponents.removed_detail/1,
          id: "hit-removed",
          source: %{retired_at: nil, retired_reason: nil}
        )

      assert String.trim(html) == ""
    end
  end

  defp source(id, name, missing_since) do
    source_with_status(id, name, "available", missing_since)
  end

  defp source_with_status(id, name, availability_status, missing_since \\ nil) do
    %{
      id: id,
      vendor: "acme",
      vendor_camera_id: "vendor-#{id}",
      display_name: name,
      device_uid: "sr:device-#{id}",
      assigned_agent_id: "agent-01",
      assigned_gateway_id: nil,
      availability_status: availability_status,
      availability_reason: nil,
      retired_at: nil,
      missing_since: missing_since,
      stream_profiles: [
        %{
          id: "profile-#{id}",
          profile_name: "Main",
          relay_eligible: true,
          codec_hint: "h264",
          container_hint: nil,
          rtsp_transport: "tcp",
          source_scheme: "rtsp"
        }
      ]
    }
  end
end
