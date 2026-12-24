defmodule ServiceRadarWebNGWeb.Api.CameraRelayWebRTCControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.AshTestHelpers,
    only: [admin_user_fixture: 0, system_actor: 0]

  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.TestSupport.CameraRelayWebRTCSignalingManagerStub

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    previous_enabled = Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled)
    previous_ice_servers = Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_ice_servers)

    previous_manager =
      Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_signaling_manager)

    previous_create_result =
      Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_create_result)

    previous_answer_result =
      Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_answer_result)

    previous_candidate_result =
      Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_candidate_result)

    previous_close_result =
      Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_close_result)

    previous_get_result =
      Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_get_result)

    previous_fetcher = Application.get_env(:serviceradar_web_ng, :camera_relay_session_fetcher)
    previous_test_pid = Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_test_pid)

    Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled, true)

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_webrtc_ice_servers,
      [%{urls: ["stun:stun.example.com:3478"]}]
    )

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_webrtc_signaling_manager,
      CameraRelayWebRTCSignalingManagerStub
    )

    Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_test_pid, self())

    on_exit(fn ->
      restore_env(:camera_relay_webrtc_enabled, previous_enabled)
      restore_env(:camera_relay_webrtc_ice_servers, previous_ice_servers)
      restore_env(:camera_relay_webrtc_signaling_manager, previous_manager)
      restore_env(:camera_relay_webrtc_create_result, previous_create_result)
      restore_env(:camera_relay_webrtc_answer_result, previous_answer_result)
      restore_env(:camera_relay_webrtc_candidate_result, previous_candidate_result)
      restore_env(:camera_relay_webrtc_close_result, previous_close_result)
      restore_env(:camera_relay_webrtc_get_result, previous_get_result)
      restore_env(:camera_relay_session_fetcher, previous_fetcher)
      restore_env(:camera_relay_webrtc_test_pid, previous_test_pid)
    end)

    user = admin_user_fixture()
    {:ok, token, _claims} = Guardian.create_access_token(user)
    conn = Plug.Conn.put_req_header(conn, "authorization", "Bearer #{token}")

    relay_session_id = Ecto.UUID.generate()

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_session_fetcher,
      fn session_id, _opts ->
        {:ok,
         %{
           id: session_id,
           camera_source_id: Ecto.UUID.generate(),
           stream_profile_id: Ecto.UUID.generate(),
           status: :active,
           media_ingest_id: "core-media-1",
           viewer_count: 1
         }}
      end
    )

    %{conn: conn, relay_session_id: relay_session_id}
  end

  test "creates a relay-scoped webrtc signaling session", %{conn: conn, relay_session_id: relay_session_id} do
    viewer_session_id = Ecto.UUID.generate()

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_webrtc_create_result,
      {:ok,
       %{
         viewer_session_id: viewer_session_id,
         signaling_state: "offer_created",
         offer_sdp: "v=0\r\n..."
       }}
    )

    conn = post(conn, ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session", %{})
    body = json_response(conn, 201)

    assert body["data"]["relay_session_id"] == relay_session_id
    assert body["data"]["viewer_session_id"] == viewer_session_id
    assert body["data"]["transport"] == "membrane_webrtc"
    assert body["data"]["signaling_state"] == "offer_created"
    assert body["data"]["offer_sdp"] == "v=0\r\n..."
    assert body["data"]["signaling_path"] == "/api/camera-relay-sessions/#{relay_session_id}/webrtc/session"
    assert body["data"]["ice_servers"] == [%{"urls" => ["stun:stun.example.com:3478"]}]

    assert_receive {:webrtc_create_session, ^relay_session_id, opts}
    assert opts[:scope]
    assert opts[:ice_servers] == [%{urls: ["stun:stun.example.com:3478"]}]
  end

  test "submits a relay-scoped webrtc answer", %{conn: conn, relay_session_id: relay_session_id} do
    viewer_session_id = Ecto.UUID.generate()

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_webrtc_answer_result,
      {:ok, %{signaling_state: "answer_applied"}}
    )

    conn =
      post(
        conn,
        ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session/#{viewer_session_id}/answer",
        %{"sdp" => "v=0\r\nanswer"}
      )

    body = json_response(conn, 200)

    assert body["data"]["relay_session_id"] == relay_session_id
    assert body["data"]["signaling_state"] == "answer_applied"

    assert_receive {:webrtc_submit_answer, ^relay_session_id, ^viewer_session_id, "v=0\r\nanswer", opts}
    assert opts[:scope]
  end

  test "adds a relay-scoped webrtc ice candidate", %{conn: conn, relay_session_id: relay_session_id} do
    viewer_session_id = Ecto.UUID.generate()

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_webrtc_candidate_result,
      {:ok, %{signaling_state: "candidate_buffered"}}
    )

    conn =
      post(
        conn,
        ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session/#{viewer_session_id}/candidates",
        %{"candidate" => "candidate:1 1 UDP 1234 10.0.0.1 4000 typ host"}
      )

    body = json_response(conn, 200)

    assert body["data"]["relay_session_id"] == relay_session_id
    assert body["data"]["signaling_state"] == "candidate_buffered"

    assert_receive {:webrtc_add_candidate, ^relay_session_id, ^viewer_session_id,
                    %{"candidate" => "candidate:1 1 UDP 1234 10.0.0.1 4000 typ host"}, opts}

    assert opts[:scope]
  end

  test "adds a batch of relay-scoped webrtc ice candidates in one request", %{
    conn: conn,
    relay_session_id: relay_session_id
  } do
    viewer_session_id = Ecto.UUID.generate()

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_webrtc_candidate_result,
      {:ok, %{signaling_state: "candidate_buffered"}}
    )

    c1 = %{"candidate" => "candidate:1 1 UDP 1234 192.0.2.10 4000 typ host", "sdpMid" => "0"}
    c2 = %{"candidate" => "candidate:2 1 UDP 5678 198.51.100.20 5000 typ relay", "sdpMid" => "0"}

    conn =
      post(
        conn,
        ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session/#{viewer_session_id}/candidates",
        %{"candidates" => [c1, c2]}
      )

    body = json_response(conn, 200)

    assert body["data"]["relay_session_id"] == relay_session_id
    assert body["data"]["signaling_state"] == "candidate_buffered"

    assert_receive {:webrtc_add_candidate, ^relay_session_id, ^viewer_session_id, ^c1, opts1}
    assert_receive {:webrtc_add_candidate, ^relay_session_id, ^viewer_session_id, ^c2, opts2}
    assert opts1[:scope]
    assert opts2[:scope]
  end

  test "rejects empty or oversized webrtc ice candidate batches", %{
    conn: conn,
    relay_session_id: relay_session_id
  } do
    viewer_session_id = Ecto.UUID.generate()

    empty_conn =
      post(
        conn,
        ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session/#{viewer_session_id}/candidates",
        %{"candidates" => []}
      )

    assert json_response(empty_conn, 400)["error"] == "invalid_request"

    oversized =
      for i <- 1..33 do
        %{"candidate" => "candidate:#{i} 1 UDP 1234 192.0.2.10 #{4000 + i} typ host", "sdpMid" => "0"}
      end

    oversized_conn =
      post(
        conn,
        ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session/#{viewer_session_id}/candidates",
        %{"candidates" => oversized}
      )

    assert json_response(oversized_conn, 400)["error"] == "invalid_request"
  end

  test "a viewer whose sign-in ends while it starts is closed", %{conn: conn, relay_session_id: relay_session_id} do
    user = admin_user_fixture()
    {:ok, token, _claims} = Guardian.create_access_token(user, claims: Guardian.password_claims())
    viewer_session_id = Ecto.UUID.generate()

    Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_create_result, fn _relay_session_id, _opts ->
      User.deactivate!(user, %{}, actor: system_actor())
      {:ok, %{viewer_session_id: viewer_session_id, signaling_state: "offer_created", offer_sdp: "v=0\r\n..."}}
    end)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> post(~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session", %{})

    assert json_response(conn, 401)
    assert_received {:webrtc_close_session, ^relay_session_id, ^viewer_session_id, _opts}
  end

  test "returns 422 when webrtc playback is disabled", %{conn: conn, relay_session_id: relay_session_id} do
    Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled, false)

    conn = post(conn, ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session", %{})
    body = json_response(conn, 422)

    assert body["error"] == "webrtc_unavailable"
  end

  # The player falls back to websocket playback with this message.
  test "returns a capacity error when core-elx has no media port left", %{
    conn: conn,
    relay_session_id: relay_session_id
  } do
    Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_create_result, {:error, :webrtc_capacity})

    conn = post(conn, ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session", %{})
    body = json_response(conn, 503)

    assert body["error"] == "webrtc_capacity"
    assert body["message"] =~ "no free WebRTC port"
  end

  test "returns 409 while the relay session is still activating", %{
    conn: conn,
    relay_session_id: relay_session_id
  } do
    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_session_fetcher,
      fn session_id, _opts ->
        {:ok,
         %{
           id: session_id,
           camera_source_id: Ecto.UUID.generate(),
           stream_profile_id: Ecto.UUID.generate(),
           status: :opening,
           media_ingest_id: nil,
           viewer_count: 0
         }}
      end
    )

    Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_create_result, {:error, :not_found})

    conn = post(conn, ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session", %{})
    body = json_response(conn, 409)

    assert body["error"] == "relay_session_activating"
    assert body["message"] == "relay session is still activating"
  end

  test "returns the viewer session with every ICE candidate core-elx has gathered", %{
    conn: conn,
    relay_session_id: relay_session_id
  } do
    viewer_session_id = Ecto.UUID.generate()
    host = %{"candidate" => "candidate:1 1 UDP 2122252543 192.0.2.20 40000 typ host", "sdpMid" => "0"}
    relay = %{"candidate" => "candidate:2 1 UDP 16777215 198.51.100.30 49200 typ relay", "sdpMid" => "0"}

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_webrtc_get_result,
      {:ok,
       %{viewer_session_id: viewer_session_id, signaling_state: "answer_applied", remote_ice_candidates: [host, relay]}}
    )

    conn = get(conn, ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session/#{viewer_session_id}")

    body = json_response(conn, 200)

    assert body["data"]["relay_session_id"] == relay_session_id
    assert body["data"]["remote_ice_candidates"] == [host, relay]
    assert_receive {:webrtc_get_session, ^relay_session_id, ^viewer_session_id, opts}
    assert opts[:scope]
  end

  test "returns 404 when polling a viewer session core-elx no longer holds", %{
    conn: conn,
    relay_session_id: relay_session_id
  } do
    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_webrtc_get_result,
      {:error, :viewer_session_not_found}
    )

    conn = get(conn, ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session/#{Ecto.UUID.generate()}")

    assert json_response(conn, 404)["error"] == "viewer_session_not_found"
  end

  test "closes a relay-scoped webrtc signaling session", %{conn: conn, relay_session_id: relay_session_id} do
    viewer_session_id = Ecto.UUID.generate()

    Application.put_env(
      :serviceradar_web_ng,
      :camera_relay_webrtc_close_result,
      {:ok, %{viewer_session_id: viewer_session_id, signaling_state: "closed"}}
    )

    conn =
      delete(
        conn,
        ~p"/api/camera-relay-sessions/#{relay_session_id}/webrtc/session/#{viewer_session_id}"
      )

    body = json_response(conn, 200)

    assert body["data"]["relay_session_id"] == relay_session_id
    assert body["data"]["viewer_session_id"] == viewer_session_id
    assert body["data"]["signaling_state"] == "closed"

    assert_receive {:webrtc_close_session, ^relay_session_id, ^viewer_session_id, opts}
    assert opts[:scope]
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
