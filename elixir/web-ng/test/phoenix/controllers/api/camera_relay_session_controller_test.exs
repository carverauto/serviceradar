defmodule ServiceRadarWebNGWeb.Api.CameraRelaySessionControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.AshTestHelpers,
    only: [admin_user_fixture: 0, viewer_user_fixture: 0]

  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    previous_manager =
      Application.get_env(:serviceradar_web_ng, :camera_relay_session_manager)

    previous_open_result =
      Application.get_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result)

    previous_close_result =
      Application.get_env(:serviceradar_web_ng, :camera_relay_session_manager_close_result)

    previous_fetcher =
      Application.get_env(:serviceradar_web_ng, :camera_relay_session_fetcher)

    previous_test_pid =
      Application.get_env(:serviceradar_web_ng, :camera_relay_session_manager_test_pid)

    previous_webrtc_enabled =
      Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled)

    previous_webrtc_ice_servers =
      Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_ice_servers)

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_session_manager,
      CameraRelaySessionManagerStub
    )

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_session_manager_test_pid,
      self()
    )

    Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled, true)

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_webrtc_ice_servers,
      [%{urls: ["stun:stun.example.com:3478"]}]
    )

    on_exit(fn ->
      restore_env(:camera_relay_session_manager, previous_manager)
      restore_env(:camera_relay_session_manager_open_result, previous_open_result)
      restore_env(:camera_relay_session_manager_close_result, previous_close_result)
      restore_env(:camera_relay_session_fetcher, previous_fetcher)
      restore_env(:camera_relay_session_manager_test_pid, previous_test_pid)
      restore_env(:camera_relay_webrtc_enabled, previous_webrtc_enabled)
      restore_env(:camera_relay_webrtc_ice_servers, previous_webrtc_ice_servers)
    end)

    user = admin_user_fixture()
    {:ok, token, _claims} = Guardian.create_access_token(user)

    conn = Plug.Conn.put_req_header(conn, "authorization", "Bearer #{token}")

    %{conn: conn}
  end

  describe "POST /api/camera-relay-sessions" do
    test "opens a relay session for a viewer-scoped device view", %{conn: _conn} do
      viewer = viewer_user_fixture()
      {:ok, token, _claims} = Guardian.create_access_token(viewer)

      camera_source_id = Ecto.UUID.generate()
      stream_profile_id = Ecto.UUID.generate()
      relay_session_id = Ecto.UUID.generate()

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        {:ok,
         %{
           id: relay_session_id,
           camera_source_id: camera_source_id,
           stream_profile_id: stream_profile_id,
           agent_id: "agent-1",
           gateway_id: "gateway-1",
           status: :opening,
           viewer_count: 0,
           lease_expires_at: DateTime.from_unix!(1_800_000_000),
           media_ingest_id: nil,
           close_reason: nil,
           failure_reason: nil,
           inserted_at: DateTime.from_unix!(1_800_000_000),
           updated_at: DateTime.from_unix!(1_800_000_000)
         }}
      )

      conn =
        build_conn()
        |> Plug.Conn.put_req_header("authorization", "Bearer #{token}")
        |> post(~p"/api/camera-relay-sessions", %{
          "camera_source_id" => camera_source_id,
          "stream_profile_id" => stream_profile_id
        })

      body = json_response(conn, 201)

      assert body["data"]["id"] == relay_session_id
      assert body["data"]["status"] == "opening"
      assert body["data"]["playback_state"] == "pending"
      assert body["data"]["viewer_count"] == 0
      assert body["data"]["agent_id"] == "agent-1"
      assert body["data"]["termination_kind"] == nil
      assert body["data"]["preferred_playback_transport"] == "membrane_webrtc"

      assert body["data"]["available_playback_transports"] == [
               "membrane_webrtc",
               "websocket_h264_annexb_webcodecs",
               "websocket_h264_annexb_jmuxer_mse"
             ]

      assert body["data"]["playback_codec_hint"] == "h264"
      assert body["data"]["playback_container_hint"] == "annexb"

      assert body["data"]["viewer_stream_path"] ==
               "/v1/camera-relay-sessions/#{relay_session_id}/stream"

      assert body["data"]["webrtc_enabled"] == true
      assert body["data"]["webrtc_playback_transport"] == "membrane_webrtc"

      assert body["data"]["webrtc_signaling_path"] ==
               "/api/camera-relay-sessions/#{relay_session_id}/webrtc/session"

      assert body["data"]["webrtc_ice_servers"] == [%{"urls" => ["stun:stun.example.com:3478"]}]

      assert_receive {:open_session, ^camera_source_id, ^stream_profile_id, opts}
      assert match?(%Scope{}, opts[:scope])
      refute Map.has_key?(body["data"], "webrtc_session")
    end

    test "preloads webrtc_session when include_webrtc_offer is true and relay is already ready", %{conn: conn} do
      previous_webrtc_manager =
        Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_signaling_manager)

      previous_webrtc_create =
        Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_create_result)

      previous_webrtc_test_pid =
        Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_test_pid)

      on_exit(fn ->
        restore_env(:camera_relay_webrtc_signaling_manager, previous_webrtc_manager)
        restore_env(:camera_relay_webrtc_create_result, previous_webrtc_create)
        restore_env(:camera_relay_webrtc_test_pid, previous_webrtc_test_pid)
      end)

      camera_source_id = Ecto.UUID.generate()
      stream_profile_id = Ecto.UUID.generate()
      relay_session_id = Ecto.UUID.generate()
      viewer_session_id = Ecto.UUID.generate()

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_webrtc_signaling_manager,
        ServiceRadarWebNG.TestSupport.CameraRelayWebRTCSignalingManagerStub
      )

      Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_test_pid, self())

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_webrtc_create_result,
        {:ok,
         %{
           viewer_session_id: viewer_session_id,
           signaling_state: "offer_created",
           ice_gathering_state: "gathering",
           offer_sdp: "v=0\r\ns=preloaded\r\n",
           remote_ice_candidates: [],
           expires_at: DateTime.to_iso8601(DateTime.from_unix!(1_800_000_060))
         }}
      )

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        {:ok,
         %{
           id: relay_session_id,
           camera_source_id: camera_source_id,
           stream_profile_id: stream_profile_id,
           agent_id: "agent-1",
           gateway_id: "gateway-1",
           status: :active,
           viewer_count: 1,
           lease_expires_at: DateTime.from_unix!(1_800_000_000),
           media_ingest_id: "core-media-1",
           close_reason: nil,
           failure_reason: nil,
           inserted_at: DateTime.from_unix!(1_800_000_000),
           updated_at: DateTime.from_unix!(1_800_000_000)
         }}
      )

      conn =
        post(conn, ~p"/api/camera-relay-sessions", %{
          "camera_source_id" => camera_source_id,
          "stream_profile_id" => stream_profile_id,
          "include_webrtc_offer" => true
        })

      body = json_response(conn, 201)
      assert body["data"]["id"] == relay_session_id
      assert body["data"]["playback_state"] == "ready"
      assert body["data"]["webrtc_session"]["viewer_session_id"] == viewer_session_id
      assert body["data"]["webrtc_session"]["offer_sdp"] == "v=0\r\ns=preloaded\r\n"
      assert body["data"]["webrtc_session"]["relay_session_id"] == relay_session_id
    end

    test "returns 400 when camera_source_id is missing", %{conn: conn} do
      conn = post(conn, ~p"/api/camera-relay-sessions", %{"stream_profile_id" => Ecto.UUID.generate()})
      body = json_response(conn, 400)

      assert body["error"] == "invalid_request"
      assert body["message"] =~ "camera_source_id"
    end

    test "returns 409 when the assigned agent is offline", %{conn: conn} do
      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        {:error, {:agent_offline, "agent-1"}}
      )

      conn =
        post(conn, ~p"/api/camera-relay-sessions", %{
          "camera_source_id" => Ecto.UUID.generate(),
          "stream_profile_id" => Ecto.UUID.generate()
        })

      body = json_response(conn, 409)
      assert body["error"] == "agent_offline"
    end

    test "returns 409 camera_retired when the camera was removed", %{conn: conn} do
      Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result, {:error, :camera_retired})

      conn =
        post(conn, ~p"/api/camera-relay-sessions", %{
          "camera_source_id" => Ecto.UUID.generate(),
          "stream_profile_id" => Ecto.UUID.generate()
        })

      body = json_response(conn, 409)
      assert body["error"] == "camera_retired"
      assert body["message"] =~ "removed"
    end

    test "returns 409 camera_unavailable when the camera is offline", %{conn: conn} do
      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        {:error, {:camera_unavailable, "offline"}}
      )

      conn =
        post(conn, ~p"/api/camera-relay-sessions", %{
          "camera_source_id" => Ecto.UUID.generate(),
          "stream_profile_id" => Ecto.UUID.generate()
        })

      body = json_response(conn, 409)
      assert body["error"] == "camera_unavailable"
      assert body["message"] =~ "offline"
    end

    test "opens the profile that fits the tile when none is named", %{conn: conn} do
      opts = [actor: AshTestHelpers.system_actor()]
      suffix = System.unique_integer([:positive])

      source =
        Source.create_source!(
          %{device_uid: "sr:tile-#{suffix}", vendor: "synthetic-nvr", vendor_camera_id: "cam-#{suffix}"},
          opts
        )

      [low, _high] =
        for {name, width, height} <- [{"low", 640, 360}, {"high", 1920, 1080}] do
          StreamProfile.create_profile!(
            %{camera_source_id: source.id, profile_name: name, metadata: %{"width" => width, "height" => height}},
            opts
          )
        end

      Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result, {:error, :camera_retired})

      post(conn, ~p"/api/camera-relay-sessions", %{
        "camera_source_id" => source.id,
        "tile" => %{"width" => 320, "height" => 180}
      })

      low_id = low.id
      assert_receive {:open_session, _camera_source_id, ^low_id, _opts}
    end

    test "takes no TLS verification choice from the request", %{conn: conn} do
      camera_source_id = Ecto.UUID.generate()
      stream_profile_id = Ecto.UUID.generate()
      relay_session_id = Ecto.UUID.generate()

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_open_result,
        {:ok,
         %{
           id: relay_session_id,
           camera_source_id: camera_source_id,
           stream_profile_id: stream_profile_id,
           agent_id: "agent-1",
           gateway_id: "gateway-1",
           status: :opening,
           viewer_count: 0,
           lease_expires_at: DateTime.from_unix!(1_800_000_000),
           media_ingest_id: nil,
           close_reason: nil,
           failure_reason: nil,
           inserted_at: DateTime.from_unix!(1_800_000_000),
           updated_at: DateTime.from_unix!(1_800_000_000)
         }}
      )

      conn =
        post(conn, ~p"/api/camera-relay-sessions", %{
          "camera_source_id" => camera_source_id,
          "stream_profile_id" => stream_profile_id,
          "insecure_skip_verify" => true
        })

      _body = json_response(conn, 201)

      assert_receive {:open_session, ^camera_source_id, ^stream_profile_id, opts}
      refute Keyword.has_key?(opts, :insecure_skip_verify)
    end
  end

  for operation <- [:open, :close] do
    describe "#{operation} recovery API" do
      setup do
        operation = unquote(operation)
        {:ok, recovery_operation: operation}
      end

      test "submits a query and reads its retained observation through scoped routes", %{
        conn: conn,
        recovery_operation: operation
      } do
        {reconcile, observation} =
          case operation do
            :open -> {:reconcile_open, :open_observation}
            :close -> {:reconcile_close, :close_observation}
          end

        id = Ecto.UUID.generate()
        query_id = Ecto.UUID.generate()
        Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_close_result, {:ok, query_id})

        response = post(conn, "/api/camera-relay-sessions/#{id}/reconcile-#{operation}", %{})
        assert json_response(response, 202) == %{"data" => %{"command_id" => query_id}}
        assert_receive {^reconcile, ^id, opts}
        assert %Scope{} = opts[:scope]

        result = %{
          command_id: query_id,
          query_status: :completed,
          observation: %{"state" => "unknown"},
          retirement_proven: false
        }

        Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_close_result, {:ok, result})
        response = get(conn, "/api/camera-relay-sessions/#{id}/#{operation}-observations/#{query_id}")

        assert %{
                 "data" => %{
                   "query_status" => "completed",
                   "observation" => %{"state" => "unknown"},
                   "retirement_proven" => false
                 }
               } = json_response(response, 200)

        assert_receive {^observation, ^id, ^query_id, opts}
        assert %Scope{} = opts[:scope]
      end

      test "rejects invalid identifiers and reports unavailable recovery evidence", %{
        conn: conn,
        recovery_operation: operation
      } do
        {reconcile, observation} =
          case operation do
            :open -> {:reconcile_open, :open_observation}
            :close -> {:reconcile_close, :close_observation}
          end

        id = Ecto.UUID.generate()
        query_id = Ecto.UUID.generate()

        assert json_response(post(conn, "/api/camera-relay-sessions/invalid/reconcile-#{operation}", %{}), 400)["error"] ==
                 "invalid_request"

        assert json_response(get(conn, "/api/camera-relay-sessions/#{id}/#{operation}-observations/invalid"), 400)[
                 "error"
               ] ==
                 "invalid_request"

        refute_received {^reconcile, _, _}
        refute_received {^observation, _, _, _}

        errors =
          case operation do
            :open -> [{:unknown_open_identity, 409}, {:invalid_open_observation, 409}, {:not_found, 404}]
            :close -> [{:unknown_stop_identity, 409}, {:invalid_stop_observation, 409}, {:not_found, 404}]
          end

        for {reason, status} <- errors do
          Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_close_result, {:error, reason})
          assert get(conn, "/api/camera-relay-sessions/#{id}/#{operation}-observations/#{query_id}").status == status
        end
      end

      test "requires authentication and camera view permission before recovery dispatch or reads", %{
        recovery_operation: operation
      } do
        {reconcile, observation} =
          case operation do
            :open -> {:reconcile_open, :open_observation}
            :close -> {:reconcile_close, :close_observation}
          end

        id = Ecto.UUID.generate()
        query_id = Ecto.UUID.generate()
        user = grant_permissions(AshTestHelpers.user_fixture(), ["devices.view"])
        {:ok, token, _claims} = Guardian.create_access_token(user)

        for {headers, status} <- [{[], 401}, {[{"authorization", "Bearer " <> token}], 403}] do
          conn = %{build_conn() | req_headers: headers}
          assert post(conn, "/api/camera-relay-sessions/#{id}/reconcile-#{operation}", %{}).status == status
          assert get(conn, "/api/camera-relay-sessions/#{id}/#{operation}-observations/#{query_id}").status == status
        end

        refute_received {^reconcile, _, _}
        refute_received {^observation, _, _, _}
      end
    end
  end

  describe "POST /api/camera-relay-sessions/:id/close" do
    test "closes a relay session", %{conn: conn} do
      relay_session_id = Ecto.UUID.generate()

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_manager_close_result,
        {:ok,
         %{
           id: relay_session_id,
           camera_source_id: Ecto.UUID.generate(),
           stream_profile_id: Ecto.UUID.generate(),
           agent_id: "agent-2",
           gateway_id: "gateway-2",
           status: :closing,
           termination_kind: "manual_stop",
           viewer_count: 0,
           lease_expires_at: DateTime.from_unix!(1_800_000_100),
           media_ingest_id: nil,
           close_reason: "viewer disconnected",
           failure_reason: nil,
           inserted_at: DateTime.from_unix!(1_800_000_100),
           updated_at: DateTime.from_unix!(1_800_000_100)
         }}
      )

      conn =
        post(conn, ~p"/api/camera-relay-sessions/#{relay_session_id}/close", %{
          "reason" => "viewer disconnected"
        })

      body = json_response(conn, 200)

      assert body["data"]["id"] == relay_session_id
      assert body["data"]["status"] == "closing"
      assert body["data"]["playback_state"] == "closing"
      assert body["data"]["viewer_count"] == 0
      assert body["data"]["close_reason"] == "viewer disconnected"
      assert body["data"]["termination_kind"] == "manual_stop"
      assert body["data"]["preferred_playback_transport"] == "membrane_webrtc"

      assert body["data"]["viewer_stream_path"] ==
               "/v1/camera-relay-sessions/#{relay_session_id}/stream"

      assert body["data"]["webrtc_enabled"] == true
      assert body["data"]["webrtc_playback_transport"] == "membrane_webrtc"

      assert_receive {:close_session, ^relay_session_id, opts}
      assert opts[:reason] == "viewer disconnected"
      assert match?(%Scope{}, opts[:scope])
    end

    test "returns 400 for an invalid relay session id", %{conn: conn} do
      conn = post(conn, ~p"/api/camera-relay-sessions/not-a-uuid/close", %{})
      body = json_response(conn, 400)

      assert body["error"] == "invalid_request"
      assert body["message"] =~ "valid UUID"
    end
  end

  describe "GET /api/camera-relay-sessions/:id" do
    test "returns relay session status for authenticated viewers", %{conn: _conn} do
      viewer = viewer_user_fixture()
      {:ok, token, _claims} = Guardian.create_access_token(viewer)

      relay_session_id = Ecto.UUID.generate()
      camera_source_id = Ecto.UUID.generate()
      stream_profile_id = Ecto.UUID.generate()

      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_fetcher,
        fn session_id, opts ->
          send(self(), {:fetch_session, session_id, opts})

          {:ok,
           %{
             id: relay_session_id,
             camera_source_id: camera_source_id,
             stream_profile_id: stream_profile_id,
             agent_id: "agent-3",
             gateway_id: "gateway-3",
             status: :active,
             viewer_count: 2,
             lease_expires_at: DateTime.from_unix!(1_800_000_200),
             media_ingest_id: "core-media-1",
             close_reason: nil,
             failure_reason: nil,
             inserted_at: DateTime.from_unix!(1_800_000_200),
             updated_at: DateTime.from_unix!(1_800_000_200)
           }}
        end
      )

      conn =
        build_conn()
        |> Plug.Conn.put_req_header("authorization", "Bearer #{token}")
        |> get(~p"/api/camera-relay-sessions/#{relay_session_id}")

      body = json_response(conn, 200)

      assert body["data"]["id"] == relay_session_id
      assert body["data"]["status"] == "active"
      assert body["data"]["playback_state"] == "ready"
      assert body["data"]["viewer_count"] == 2
      assert body["data"]["agent_id"] == "agent-3"
      assert body["data"]["termination_kind"] == nil
      assert body["data"]["preferred_playback_transport"] == "membrane_webrtc"

      assert body["data"]["available_playback_transports"] == [
               "membrane_webrtc",
               "websocket_h264_annexb_webcodecs",
               "websocket_h264_annexb_jmuxer_mse"
             ]

      assert body["data"]["viewer_stream_path"] ==
               "/v1/camera-relay-sessions/#{relay_session_id}/stream"

      assert body["data"]["webrtc_enabled"] == true
      assert body["data"]["webrtc_playback_transport"] == "membrane_webrtc"

      assert_receive {:fetch_session, ^relay_session_id, opts}
      assert match?(%Scope{}, opts[:scope])
    end

    test "returns 400 for an invalid relay session id", %{conn: conn} do
      conn = get(conn, ~p"/api/camera-relay-sessions/not-a-uuid")
      body = json_response(conn, 400)

      assert body["error"] == "invalid_request"
      assert body["message"] =~ "valid UUID"
    end

    test "returns 404 when the relay session is missing", %{conn: conn} do
      Application.put_env(
        :serviceradar_web_ng,
        :camera_relay_session_fetcher,
        fn _session_id, _opts -> {:ok, nil} end
      )

      conn = get(conn, ~p"/api/camera-relay-sessions/#{Ecto.UUID.generate()}")
      body = json_response(conn, 404)

      assert body["error"] == "relay_session_not_found"
    end
  end

  # Inventory access (devices.view) no longer implies live video. The viewer test
  # above is the control: a built-in viewer holds devices.cameras.view and opens.
  describe "live camera permission" do
    for {label, method, path} <- [
          {"opening a relay", :post, "/api/camera-relay-sessions"},
          {"reading a relay", :get, "/api/camera-relay-sessions/:id"},
          {"closing a relay", :post, "/api/camera-relay-sessions/:id/close"},
          {"starting WebRTC signaling", :post, "/api/camera-relay-sessions/:id/webrtc/session"},
          {"polling WebRTC candidates", :get, "/api/camera-relay-sessions/:id/webrtc/session/:viewer_session_id"}
        ] do
      test "refuses #{label} without devices.cameras.view" do
        user = grant_permissions(AshTestHelpers.user_fixture(), ["devices.view"])
        {:ok, token, _claims} = Guardian.create_access_token(user)
        path = Regex.replace(~r/:[a-z_]+/, unquote(path), fn _ -> Ecto.UUID.generate() end)

        conn =
          build_conn()
          |> Plug.Conn.put_req_header("authorization", "Bearer #{token}")
          |> dispatch(@endpoint, unquote(method), path, %{
            "camera_source_id" => Ecto.UUID.generate(),
            "stream_profile_id" => Ecto.UUID.generate()
          })

        assert conn.status == 403
      end
    end
  end

  describe "authentication" do
    test "requires authentication for create" do
      conn =
        post(build_conn(), ~p"/api/camera-relay-sessions", %{
          "camera_source_id" => Ecto.UUID.generate(),
          "stream_profile_id" => Ecto.UUID.generate()
        })

      assert conn.status == 401
    end

    test "requires authentication for show" do
      conn = get(build_conn(), ~p"/api/camera-relay-sessions/#{Ecto.UUID.generate()}")
      assert conn.status == 401
    end
  end

  describe "archive discovery and metadata authorization" do
    test "requires authentication before exposing recording metadata" do
      path = "/api/cameras/#{Ecto.UUID.generate()}/recordings/#{Ecto.UUID.generate()}"

      for route <- [path, Path.dirname(path)] do
        conn = get(build_conn(), route)
        assert conn.status == 401
      end
    end

    test "live video permission does not grant historical metadata" do
      user = viewer_user_fixture()
      {:ok, token, _claims} = Guardian.create_access_token(user)
      path = "/api/cameras/#{Ecto.UUID.generate()}/recordings/#{Ecto.UUID.generate()}"

      for route <- [path, Path.dirname(path)] do
        conn = build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get(route)

        assert conn.status == 403
        assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      end
    end

    test "recording permission is enough on its own, and an unknown camera is not found" do
      user = grant_permissions(AshTestHelpers.user_fixture(), ["devices.cameras.recordings.view"])
      {:ok, token, _claims} = Guardian.create_access_token(user)
      path = "/api/cameras/#{Ecto.UUID.generate()}/recordings/#{Ecto.UUID.generate()}"

      for route <- [path, Path.dirname(path)] do
        conn = build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get(route)

        assert json_response(conn, 404)["error"] == "recording_not_found"
        assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      end
    end

    test "rereads persisted permission when an authenticated token retains stale cached authority" do
      permissions = ["devices.view", "devices.cameras.recordings.view"]
      user = grant_permissions(AshTestHelpers.user_fixture(), permissions)
      {:ok, token, _claims} = Guardian.create_access_token(user)
      path = "/api/cameras/#{Ecto.UUID.generate()}/recordings/#{Ecto.UUID.generate()}"

      for route <- [path, Path.dirname(path)] do
        allowed = build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get(route)
        assert json_response(allowed, 404)["error"] == "recording_not_found"
        assert get_resp_header(allowed, "cache-control") == ["private, no-store"]
      end

      actor = AshTestHelpers.system_actor()
      profile = Ash.get!(RoleProfile, user.role_profile_id, actor: actor)

      profile
      |> Ash.Changeset.for_update(:update, %{permissions: ["devices.view"]},
        actor: actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.update!()

      RBAC.clear_process_cache()
      RBAC.Cache.put(user.id, %AuthorizationContext{permissions: MapSet.new(permissions)})

      for route <- [path, Path.dirname(path)] do
        revoked = build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get(route)
        assert revoked.status == 403
        assert get_resp_header(revoked, "cache-control") == ["private, no-store"]
      end
    end

    for {source_id, block_id} <- [{"not-a-uuid", "valid"}, {"valid", "not-a-uuid"}] do
      test "rejects malformed archive identity #{source_id}/#{block_id}", %{conn: conn} do
        source_id = if unquote(source_id) == "valid", do: Ecto.UUID.generate(), else: unquote(source_id)
        block_id = if unquote(block_id) == "valid", do: Ecto.UUID.generate(), else: unquote(block_id)
        conn = get(conn, "/api/cameras/#{source_id}/recordings/#{block_id}")

        assert json_response(conn, 400)["error"] == "invalid_request"
        assert get_resp_header(conn, "cache-control") == ["private, no-store"]

        if source_id == "not-a-uuid" do
          collection = get(recycle(conn), "/api/cameras/#{source_id}/recordings")
          assert json_response(collection, 400)["error"] == "invalid_request"
          assert get_resp_header(collection, "cache-control") == ["private, no-store"]
        end
      end
    end
  end

  defp grant_permissions(user, permissions) do
    actor = AshTestHelpers.system_actor()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Camera relay permission #{System.unique_integer([:positive])}",
          description: "Test profile with inventory access but no live video",
          permissions: permissions
        },
        actor: actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    updated =
      user
      |> Ash.Changeset.for_update(:update_role_profile, %{role_profile_id: profile.id}, actor: actor)
      |> Ash.update!()

    RBAC.clear_process_cache()
    RBAC.Cache.put(updated.id, %AuthorizationContext{permissions: MapSet.new(permissions)})

    updated
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
