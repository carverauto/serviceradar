defmodule ServiceRadarWebNGWeb.CameraMultiviewTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub
  alias ServiceRadarWebNGWeb.CameraMultiview

  @moduletag :db_free

  describe "format_error/1" do
    test "includes the assigned agent id for offline relay targets" do
      assert CameraMultiview.format_error({:agent_offline, "agent-sr-test-pve04"}) ==
               "Assigned agent agent-sr-test-pve04 is offline"
    end

    test "formats forbidden, retired, and unavailable camera refusals" do
      assert CameraMultiview.format_error(:forbidden) == "Not authorized for camera relay access"

      assert CameraMultiview.format_error(:camera_retired) ==
               "This camera was removed, so it has no live view. Its retained recordings stay available."

      assert CameraMultiview.format_error({:camera_unavailable, "offline"}) ==
               "This camera is offline, so it has no live view."
    end
  end

  describe "refresh_tile_session/2" do
    setup do
      previous_fetcher = Application.get_env(:serviceradar_web_ng, :camera_relay_session_fetcher)
      previous_manager = Application.get_env(:serviceradar_web_ng, :camera_relay_session_manager)
      previous_open_result = Application.get_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result)

      on_exit(fn ->
        restore_env(:camera_relay_session_fetcher, previous_fetcher)
        restore_env(:camera_relay_session_manager, previous_manager)
        restore_env(:camera_relay_session_manager_open_result, previous_open_result)
      end)

      :ok
    end

    test "refreshes relay session structs without Access lookups" do
      session_id = Ecto.UUID.generate()
      refreshed_session = %RelaySession{id: session_id, status: :active}

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_fetcher,
        fn ^session_id, _opts -> {:ok, refreshed_session} end
      )

      tile = %{label: "Camera", session: %RelaySession{id: session_id, status: :requested}}

      assert %{session: ^refreshed_session} = CameraMultiview.refresh_tile_session(nil, tile)
    end

    test "retries stale opening sessions once using the existing tile candidate" do
      session_id = Ecto.UUID.generate()
      retried_session = %{id: Ecto.UUID.generate(), status: :opening}

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_fetcher,
        fn ^session_id, _opts ->
          {:ok,
           %RelaySession{
             id: session_id,
             status: :opening,
             media_ingest_id: nil,
             updated_at: NaiveDateTime.add(NaiveDateTime.utc_now(), -60, :second)
           }}
        end
      )

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager,
        CameraRelaySessionManagerStub
      )

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        {:ok, retried_session}
      )

      camera_source_id = Ecto.UUID.generate()
      stream_profile_id = Ecto.UUID.generate()

      tile = %{
        camera_source_id: camera_source_id,
        stream_profile_id: stream_profile_id,
        label: "Front Door",
        detail: "Low",
        session: %RelaySession{id: session_id, status: :opening},
        relay_retry_attempted: false
      }

      assert %{
               relay_retry_attempted: true,
               session: %{id: new_session_id}
             } = CameraMultiview.refresh_tile_session(nil, tile)

      assert is_binary(new_session_id)
      assert new_session_id != session_id
    end

    test "surfaces an error after a stale opening session has already retried" do
      session_id = Ecto.UUID.generate()

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_fetcher,
        fn ^session_id, _opts ->
          {:ok,
           %RelaySession{
             id: session_id,
             status: :opening,
             media_ingest_id: nil,
             updated_at: NaiveDateTime.add(NaiveDateTime.utc_now(), -60, :second)
           }}
        end
      )

      tile = %{
        label: "Front Door",
        session: %RelaySession{id: session_id, status: :opening},
        relay_retry_attempted: true
      }

      assert %{session: nil, error: "Relay opening timed out"} =
               CameraMultiview.refresh_tile_session(nil, tile)
    end
  end

  describe "open_preview_tiles/2" do
    setup do
      previous_loader = Application.get_env(:serviceradar_web_ng, :camera_relay_candidate_loader)
      previous_manager = Application.get_env(:serviceradar_web_ng, :camera_relay_session_manager)
      previous_open_result = Application.get_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result)

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager,
        CameraRelaySessionManagerStub
      )

      on_exit(fn ->
        restore_env(:camera_relay_candidate_loader, previous_loader)
        restore_env(:camera_relay_session_manager, previous_manager)
        restore_env(:camera_relay_session_manager_open_result, previous_open_result)
      end)

      :ok
    end

    test "continues past offline agents until enough relay previews open" do
      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_candidate_loader,
        fn _scope, _limit ->
          [
            preview_candidate("offline-camera", "Offline front"),
            preview_candidate("online-camera", "Online front"),
            preview_candidate("side-camera", "Side yard")
          ]
        end
      )

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "offline-camera", _stream_profile_id, _opts ->
            {:error, {:agent_offline, "agent-sr-test-pve04"}}

          camera_source_id, _stream_profile_id, _opts ->
            {:ok, %{id: "session-#{camera_source_id}", status: :opening}}
        end
      )

      assert [
               %{
                 camera_source_id: "online-camera",
                 session: %{id: "session-online-camera"},
                 error: nil
               }
             ] = CameraMultiview.open_preview_tiles(nil, 1)
    end

    test "returns failures only when no relay previews can open" do
      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_candidate_loader,
        fn _scope, _limit ->
          [
            preview_candidate("offline-camera", "Offline front"),
            preview_candidate("offline-side", "Offline side")
          ]
        end
      )

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn _camera_source_id, _stream_profile_id, _opts ->
          {:error, {:agent_offline, "agent-sr-test-pve04"}}
        end
      )

      assert [
               %{
                 camera_source_id: "offline-camera",
                 session: nil,
                 error: "Assigned agent agent-sr-test-pve04 is offline"
               },
               %{camera_source_id: "offline-side", session: nil, error: "Assigned agent agent-sr-test-pve04 is offline"}
             ] = CameraMultiview.open_preview_tiles(nil, 2)
    end

    test "surfaces forbidden, retired camera, and offline agent refusals without spares and replaces retired tiles when a spare exists" do
      put_candidates(["forbidden-camera", "retired-camera", "offline-camera"])

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "forbidden-camera", _stream_profile_id, _opts -> {:error, :forbidden}
          "retired-camera", _stream_profile_id, _opts -> {:error, :camera_retired}
          "offline-camera", _stream_profile_id, _opts -> {:error, {:agent_offline, "agent-sr-test-pve04"}}
        end
      )

      assert [
               %{
                 camera_source_id: "forbidden-camera",
                 session: nil,
                 error: "Not authorized for camera relay access"
               },
               %{
                 camera_source_id: "retired-camera",
                 session: nil,
                 error: "This camera was removed, so it has no live view. Its retained recordings stay available."
               },
               %{
                 camera_source_id: "offline-camera",
                 session: nil,
                 error: "Assigned agent agent-sr-test-pve04 is offline"
               }
             ] = CameraMultiview.open_preview_tiles(nil, 3)

      put_candidates(["retired-camera", "spare-camera"])

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "retired-camera", _stream_profile_id, _opts -> {:error, :camera_retired}
          "spare-camera", _stream_profile_id, _opts -> {:ok, %{id: "session-spare-camera", status: :active}}
        end
      )

      assert [
               %{
                 camera_source_id: "spare-camera",
                 session: %{id: "session-spare-camera"},
                 error: nil
               }
             ] = CameraMultiview.open_preview_tiles(nil, 1)
    end

    test "surfaces unavailable camera refusals without retrying and replaces them when a spare exists" do
      put_candidates(["offline-camera", "disabled-camera"])

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "offline-camera", _stream_profile_id, _opts -> {:error, {:camera_unavailable, "offline"}}
          "disabled-camera", _stream_profile_id, _opts -> {:error, {:camera_unavailable, "disabled"}}
        end
      )

      assert [
               %{
                 camera_source_id: "offline-camera",
                 session: nil,
                 relay_retry: nil,
                 error: "This camera is offline, so it has no live view."
               },
               %{
                 camera_source_id: "disabled-camera",
                 session: nil,
                 relay_retry: nil,
                 error: "This camera is disabled, so it has no live view."
               }
             ] = CameraMultiview.open_preview_tiles(nil, 2)

      put_candidates(["offline-camera", "spare-camera"])

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "offline-camera", _stream_profile_id, _opts -> {:error, {:camera_unavailable, "offline"}}
          "spare-camera", _stream_profile_id, _opts -> {:ok, %{id: "session-spare-camera", status: :active}}
        end
      )

      assert [
               %{
                 camera_source_id: "spare-camera",
                 session: %{id: "session-spare-camera"},
                 error: nil
               }
             ] = CameraMultiview.open_preview_tiles(nil, 1)
    end

    test "passes selected quality and layout_count to arity-3 candidate loaders" do
      parent = self()

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_candidate_loader,
        fn _scope, _limit, opts ->
          send(parent, {:loaded_with_opts, opts})
          [preview_candidate("hd-camera", "HD front")]
        end
      )

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn camera_source_id, _stream_profile_id, _opts ->
          {:ok, %{id: "session-#{camera_source_id}", status: :opening}}
        end
      )

      assert [%{camera_source_id: "hd-camera"}] = CameraMultiview.open_preview_tiles(nil, 4, quality: "high")
      assert_received {:loaded_with_opts, opts}
      assert opts[:quality] == "high"
      assert opts[:layout_count] == 4
    end

    test "a camera whose relay open blocks does not hold back another viewport" do
      parent = self()
      put_candidates(["slow-camera", "fast-camera"])

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "slow-camera", _stream_profile_id, _opts ->
            send(parent, {:open_blocked, self()})

            receive do
              :go -> {:ok, %{id: "session-slow-camera", status: :opening}}
            end

          camera_source_id, _stream_profile_id, _opts ->
            {:ok, %{id: "session-#{camera_source_id}", status: :active}}
        end
      )

      layout =
        Task.async(fn ->
          CameraMultiview.open_preview_tiles(nil, 2, on_tile: &send(parent, {:tile_opened, &1}))
        end)

      assert_receive {:open_blocked, slow}
      assert_receive {:tile_opened, {1, %{camera_source_id: "fast-camera", session: %{id: "session-fast-camera"}}}}
      refute_received {:tile_opened, {0, _tile}}

      send(slow, :go)

      assert [%{camera_source_id: "slow-camera"}, %{camera_source_id: "fast-camera"}] = Task.await(layout)
      assert_received {:tile_opened, {0, %{camera_source_id: "slow-camera"}}}
    end

    test "reports the loaded cameras once, before any relay is requested" do
      parent = self()
      put_candidates(["slow-camera", "offline-camera", "fast-camera", "spare-camera"])

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "slow-camera", _stream_profile_id, _opts ->
            send(parent, {:open_blocked, self()})

            receive do
              :go -> {:ok, %{id: "session-slow-camera", status: :opening}}
            end

          "offline-camera", _stream_profile_id, _opts ->
            {:error, {:agent_offline, "agent-test-01"}}

          camera_source_id, _stream_profile_id, _opts ->
            {:ok, %{id: "session-#{camera_source_id}", status: :active}}
        end
      )

      layout =
        Task.async(fn ->
          CameraMultiview.open_preview_tiles(nil, 3,
            on_tile: &send(parent, {:tile_opened, &1}),
            on_candidates: fn candidates ->
              send(parent, {:candidates, Enum.map(candidates, & &1.camera_source_id), self()})

              receive do
                :open -> :ok
              end
            end
          )
        end)

      assert_receive {:candidates, ["slow-camera", "offline-camera", "fast-camera", "spare-camera"], opener}
      refute_receive {:open_blocked, _slow}, 50
      send(opener, :open)
      assert_receive {:open_blocked, slow}
      assert_receive {:tile_opened, {1, %{camera_source_id: "spare-camera"}}}
      assert_receive {:tile_opened, {2, %{camera_source_id: "fast-camera"}}}

      send(slow, :go)

      assert ["slow-camera", "spare-camera", "fast-camera"] = layout |> Task.await() |> Enum.map(& &1.camera_source_id)
      refute_received {:candidates, _ids, _opener}
    end

    test "a viewport whose camera fails is filled from the next unused camera, in its own slot" do
      put_candidates(["offline-camera", "online-camera", "spare-camera"])

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "offline-camera", _stream_profile_id, _opts -> {:error, {:agent_offline, "agent-test-01"}}
          camera_source_id, _stream_profile_id, _opts -> {:ok, %{id: "session-#{camera_source_id}", status: :active}}
        end
      )

      assert ["spare-camera", "online-camera"] =
               nil |> CameraMultiview.open_preview_tiles(2) |> Enum.map(& &1.camera_source_id)
    end

    test "reports the spare for the failed camera's slot before its relay is requested" do
      parent = self()
      put_candidates(["offline-camera", "online-camera", "spare-camera"])

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "offline-camera", _stream_profile_id, _opts ->
            {:error, {:agent_offline, "agent-test-01"}}

          camera_source_id, _stream_profile_id, _opts ->
            send(parent, {:open_requested, camera_source_id})
            {:ok, %{id: "session-#{camera_source_id}", status: :active}}
        end
      )

      layout =
        Task.async(fn ->
          CameraMultiview.open_preview_tiles(nil, 2,
            on_spare: fn {slot, spare} ->
              send(parent, {:spare, slot, spare.camera_source_id, self()})

              receive do
                :open -> :ok
              end
            end
          )
        end)

      assert_receive {:spare, 0, "spare-camera", opener}
      refute_receive {:open_requested, "spare-camera"}, 50
      send(opener, :open)
      assert_receive {:open_requested, "spare-camera"}
      assert ["spare-camera", "online-camera"] = layout |> Task.await() |> Enum.map(& &1.camera_source_id)
    end

    test "a viewport whose camera fails with no camera left is reported before a slow one opens" do
      parent = self()
      put_candidates(["slow-camera", "offline-camera"])

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "slow-camera", _stream_profile_id, _opts ->
            send(parent, {:open_blocked, self()})

            receive do
              :go -> {:ok, %{id: "session-slow-camera", status: :opening}}
            end

          _camera_source_id, _stream_profile_id, _opts ->
            {:error, {:agent_offline, "agent-invented-01"}}
        end
      )

      layout =
        Task.async(fn ->
          CameraMultiview.open_preview_tiles(nil, 2, on_tile: &send(parent, {:tile_opened, &1}))
        end)

      assert_receive {:open_blocked, slow}

      assert_receive {:tile_opened, {1, %{camera_source_id: "offline-camera", session: nil, error: error}}}
      assert error == "Assigned agent agent-invented-01 is offline"

      send(slow, :go)
      Task.await(layout)
    end

    test "an open that does not finish in time becomes a failed viewport without failing the others" do
      put_candidates(["stuck-camera", "fast-camera"])

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        fn
          "stuck-camera", _stream_profile_id, _opts -> Process.sleep(:infinity)
          camera_source_id, _stream_profile_id, _opts -> {:ok, %{id: "session-#{camera_source_id}", status: :active}}
        end
      )

      assert [
               %{camera_source_id: "stuck-camera", session: nil, error: "Relay open timed out"},
               %{camera_source_id: "fast-camera", session: %{id: "session-fast-camera"}}
             ] = CameraMultiview.open_preview_tiles(nil, 2, open_timeout_ms: 100)
    end
  end

  describe "select_profile_for_quality/4" do
    test "selects matching stream profile for high, medium, low, auto, and explicit profile id" do
      profiles = [
        %{id: "p-low", profile_name: "Low", relay_eligible: true},
        %{id: "p-med", profile_name: "Medium", relay_eligible: true},
        %{id: "p-high", profile_name: "High", relay_eligible: true},
        %{id: "p-disabled", profile_name: "High", relay_eligible: false}
      ]

      assert %{id: "p-high"} = CameraMultiview.select_profile_for_quality(profiles, "high", 4)
      assert %{id: "p-med"} = CameraMultiview.select_profile_for_quality(profiles, "medium", 4)
      assert %{id: "p-low"} = CameraMultiview.select_profile_for_quality(profiles, "low", 4)
      # Auto adapts: medium for <= 4 tiles, low for 8+ dense walls
      assert %{id: "p-med"} = CameraMultiview.select_profile_for_quality(profiles, "auto", 4)
      assert %{id: "p-low"} = CameraMultiview.select_profile_for_quality(profiles, "auto", 8)
      # Explicit profile id wins when eligible
      assert %{id: "p-low"} = CameraMultiview.select_profile_for_quality(profiles, "high", 1, "p-low")
    end

    test "shows a camera's default stream full size and its smaller stream in a grid" do
      profiles = [
        %{id: "p-tile", profile_name: "medium-1280x720", relay_eligible: true},
        %{id: "p-default", profile_name: "default", relay_eligible: true}
      ]

      assert %{id: "p-default"} = CameraMultiview.select_profile_for_quality(profiles, "high", 1)
      assert %{id: "p-tile"} = CameraMultiview.select_profile_for_quality(profiles, "auto", 4)
      assert %{id: "p-tile"} = CameraMultiview.select_profile_for_quality(profiles, "auto", 16)

      # Only an exact "default" label ranks as main; a name that merely contains "default" does not.
      named_default_low = [
        %{id: "p-tile", profile_name: "medium-1280x720", relay_eligible: true},
        %{id: "p-default-low", profile_name: "default-low", relay_eligible: true}
      ]

      assert %{id: "p-tile"} = CameraMultiview.select_profile_for_quality(named_default_low, "high", 1)
    end
  end

  describe "event_ingestion_summary/1" do
    test "maps Axis event_mode and MQTT connection status metadata to UI badges" do
      assert %{mode: "mqtt_push", label: "MQTT Connected", variant: "success"} =
               CameraMultiview.event_ingestion_summary(%{
                 metadata: %{"event_mode" => "mqtt_push", "mqtt_connection_status" => "connected"}
               })

      assert %{mode: "mqtt_push", label: "MQTT Disconnected", variant: "warning"} =
               CameraMultiview.event_ingestion_summary(%{
                 metadata: %{"event_mode" => "mqtt_push", "mqtt_connection_status" => "disconnected"}
               })

      assert %{mode: "mqtt_push", label: "MQTT Unsupported", variant: "warning"} =
               CameraMultiview.event_ingestion_summary(%{
                 metadata: %{"event_mode" => "mqtt_push", "mqtt_api_supported" => false}
               })

      assert %{mode: "pull_websocket", label: "VAPIX WebSocket", variant: "info"} =
               CameraMultiview.event_ingestion_summary(%{metadata: %{"event_mode" => "pull_websocket"}})

      for {listener, label, variant} <- [
            {"connected", "Live Events", "success"},
            {"connecting", "Live Events Connecting", "info"},
            {"disconnected", "Live Events Disconnected", "warning"},
            {"unknown", "Live Events", "info"}
          ] do
        assert %{mode: "listen_websocket", label: ^label, variant: ^variant} =
                 CameraMultiview.event_ingestion_summary(%{
                   metadata: %{"event_mode" => "listen_websocket", "event_listener" => listener}
                 })
      end

      assert %{detail: "invented reason"} =
               CameraMultiview.event_ingestion_summary(%{
                 metadata: %{
                   "event_mode" => "listen_websocket",
                   "event_listener" => "disconnected",
                   "event_listener_warning" => "invented reason"
                 }
               })

      assert %{mode: "disabled", label: "Events Disabled", variant: "ghost"} =
               CameraMultiview.event_ingestion_summary(%{metadata: %{"event_mode" => "disabled"}})

      assert nil == CameraMultiview.event_ingestion_summary(%{metadata: %{}})
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)

  defp put_candidates(camera_source_ids) do
    candidates = Enum.map(camera_source_ids, &preview_candidate(&1, &1))
    Application.put_env(:serviceradar_web_ng, :camera_relay_candidate_loader, fn _scope, _limit -> candidates end)
  end

  defp preview_candidate(camera_source_id, label) do
    %{
      camera_source_id: camera_source_id,
      stream_profile_id: "profile-#{camera_source_id}",
      label: label,
      detail: "Primary stream",
      session: nil,
      error: nil
    }
  end
end
