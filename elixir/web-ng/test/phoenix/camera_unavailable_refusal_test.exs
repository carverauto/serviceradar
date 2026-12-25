defmodule ServiceRadarWebNGWeb.CameraUnavailableRefusalTest do
  @moduledoc """
  Database-free coverage for camera_unavailable refusal handling across the
  lifecycle view, device relay runtime, topology God View relay, and HTTP relay
  session controller.
  """
  use ExUnit.Case, async: false

  import Plug.Test, only: [conn: 3]

  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub
  alias ServiceRadarWebNGWeb.Api.CameraRelaySessionController
  alias ServiceRadarWebNGWeb.CameraLifecycleView
  alias ServiceRadarWebNGWeb.DeviceLive.CameraRelayRuntime
  alias ServiceRadarWebNGWeb.TopologyLive.GodViewCameraRelay

  @moduletag :db_free

  @env [
    :camera_relay_session_manager,
    :camera_relay_session_manager_open_result
  ]

  setup do
    previous = Map.new(@env, &{&1, Application.fetch_env(:serviceradar_web_ng, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:serviceradar_web_ng, key, value)
        {key, :error} -> Application.delete_env(:serviceradar_web_ng, key)
      end)
    end)

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager, CameraRelaySessionManagerStub)
    :ok
  end

  describe "CameraLifecycleView.unavailable_message/1" do
    test "formats offline, disabled, unavailable, whitespace, and empty/nil statuses" do
      assert CameraLifecycleView.unavailable_message("offline") ==
               "This camera is offline, so it has no live view."

      assert CameraLifecycleView.unavailable_message("disabled") ==
               "This camera is disabled, so it has no live view."

      assert CameraLifecycleView.unavailable_message("unavailable") ==
               "This camera is unavailable, so it has no live view."

      assert CameraLifecycleView.unavailable_message("  OFFLINE  ") ==
               "This camera is offline, so it has no live view."

      assert CameraLifecycleView.unavailable_message("") ==
               "This camera is unavailable, so it has no live view."

      assert CameraLifecycleView.unavailable_message("   ") ==
               "This camera is unavailable, so it has no live view."

      assert CameraLifecycleView.unavailable_message(nil) ==
               "This camera is unavailable, so it has no live view."
    end
  end

  describe "DeviceLive.CameraRelayRuntime.format_error/2" do
    test "formats camera_unavailable tuples without invoking the fallback" do
      fallback = fn _reason -> flunk("expected camera_unavailable to be handled before fallback") end

      assert CameraRelayRuntime.format_error({:camera_unavailable, "offline"}, fallback) ==
               "This camera is offline, so it has no live view."

      assert CameraRelayRuntime.format_error({:camera_unavailable, "disabled"}, fallback) ==
               "This camera is disabled, so it has no live view."

      assert CameraRelayRuntime.format_error({:camera_unavailable, "unavailable"}, fallback) ==
               "This camera is unavailable, so it has no live view."
    end
  end

  describe "TopologyLive.GodViewCameraRelay" do
    test "open/2 maps camera_unavailable to Camera Unavailable viewer state and error flash" do
      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        {:error, {:camera_unavailable, "offline"}}
      )

      socket =
        GodViewCameraRelay.open(topology_socket(scope()), %{
          "camera_source_id" => Ecto.UUID.generate(),
          "stream_profile_id" => Ecto.UUID.generate(),
          "camera_label" => "North Gate"
        })

      assert socket.assigns.active_camera_relay_session == nil

      assert socket.assigns.camera_relay_viewer_state == %{
               kind: :unavailable,
               title: "Camera Unavailable",
               detail: "This camera is offline, so it has no live view.",
               hint: "Check camera connectivity and power status before retrying."
             }

      assert Phoenix.Flash.get(socket.assigns.flash, :error) ==
               "This camera is offline, so it has no live view."
    end

    test "open_cluster/3 marks unavailable tiles without blocking healthy tiles" do
      offline_id = Ecto.UUID.generate()
      online_id = Ecto.UUID.generate()
      profile_id = Ecto.UUID.generate()
      session_id = Ecto.UUID.generate()

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          ^offline_id, ^profile_id, _opts -> {:error, {:camera_unavailable, "disabled"}}
          ^online_id, ^profile_id, _opts -> {:ok, %{id: session_id, status: :opening}}
        end
      )

      socket =
        GodViewCameraRelay.open_cluster(
          topology_socket(scope()),
          [
            %{"camera_source_id" => offline_id, "stream_profile_id" => profile_id, "camera_label" => "Gate"},
            %{"camera_source_id" => online_id, "stream_profile_id" => profile_id, "camera_label" => "Lobby"}
          ],
          %{"cluster_label" => "Building A"}
        )

      [offline_tile, online_tile] = socket.assigns.camera_relay_tiles

      assert offline_tile.relay_session == nil

      assert offline_tile.viewer_state == %{
               kind: :unavailable,
               title: "Camera Unavailable",
               detail: "This camera is disabled, so it has no live view.",
               hint: "Check camera connectivity and power status before retrying."
             }

      assert online_tile.relay_session == %{id: session_id, status: :opening}
      assert online_tile.viewer_state == nil
    end
  end

  describe "Api.CameraRelaySessionController.create/2" do
    test "returns HTTP 409 camera_unavailable for offline, disabled, and unavailable cameras" do
      current_scope = scope()

      for status <- ["offline", "disabled", "unavailable"] do
        Application.put_env(
          :serviceradar_web_ng,
          :camera_relay_session_manager_open_result,
          {:error, {:camera_unavailable, status}}
        )

        params = %{
          "camera_source_id" => Ecto.UUID.generate(),
          "stream_profile_id" => Ecto.UUID.generate()
        }

        resp =
          :post
          |> conn("/api/camera-relay-sessions", params)
          |> Plug.Conn.assign(:current_scope, current_scope)
          |> CameraRelaySessionController.create(params)

        assert resp.status == 409

        assert Jason.decode!(resp.resp_body) == %{
                 "error" => "camera_unavailable",
                 "message" => "This camera is #{status}, so it has no live view."
               }
      end
    end
  end

  defp topology_socket(current_scope) do
    %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: current_scope,
        active_camera_relay_session: nil,
        last_camera_relay_session: nil,
        selected_camera_context: nil,
        camera_relay_viewer_state: nil,
        camera_relay_tiles: [],
        camera_relay_tile_notice: nil
      }
    }
  end

  defp scope do
    permissions = MapSet.new(["devices.view", "devices.cameras.view"])
    user_id = "00000000-0000-4000-8000-000000000899"
    if !Process.whereis(Cache), do: start_supervised!(Cache)
    Cache.put(user_id, %AuthorizationContext{permissions: permissions})
    on_exit(fn -> Cache.invalidate(user_id) end)

    %Scope{
      user: %{id: user_id, email: "camera-unavailable@example.test", role: :admin, timezone: "Etc/UTC"},
      permissions: permissions
    }
  end
end
