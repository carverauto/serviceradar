defmodule ServiceRadarWebNGWeb.Api.RemoteDesktopWebRTCControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.AshTestHelpers,
    only: [admin_user_fixture: 0, remote_access_session_fixture: 2, viewer_user_fixture: 0]

  alias ServiceRadar.Edge.RemoteAccessSession
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.TestSupport.RemoteDesktopWebRTCSignalingManagerStub

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    previous_enabled = Application.get_env(:serviceradar_web_ng, :remote_access_desktop_rdp_enabled)

    previous_ice_servers =
      Application.get_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_ice_servers)

    previous_manager =
      Application.get_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_signaling_manager)

    previous_create_result =
      Application.get_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_create_result)

    previous_answer_result =
      Application.get_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_answer_result)

    previous_candidate_result =
      Application.get_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_candidate_result)

    previous_close_result =
      Application.get_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_close_result)

    previous_get_result =
      Application.get_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_get_result)

    previous_fetcher = Application.get_env(:serviceradar_web_ng, :remote_access_session_fetcher)
    previous_test_pid = Application.get_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_test_pid)

    Application.put_env(:serviceradar_web_ng, :remote_access_desktop_rdp_enabled, true)

    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_desktop_webrtc_ice_servers,
      [%{urls: ["stun:stun.example.com:3478"]}]
    )

    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_desktop_webrtc_signaling_manager,
      RemoteDesktopWebRTCSignalingManagerStub
    )

    Application.put_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_test_pid, self())

    on_exit(fn ->
      restore_env(:remote_access_desktop_rdp_enabled, previous_enabled)
      restore_env(:remote_access_desktop_webrtc_ice_servers, previous_ice_servers)
      restore_env(:remote_access_desktop_webrtc_signaling_manager, previous_manager)
      restore_env(:remote_access_desktop_webrtc_create_result, previous_create_result)
      restore_env(:remote_access_desktop_webrtc_answer_result, previous_answer_result)
      restore_env(:remote_access_desktop_webrtc_candidate_result, previous_candidate_result)
      restore_env(:remote_access_desktop_webrtc_close_result, previous_close_result)
      restore_env(:remote_access_desktop_webrtc_get_result, previous_get_result)
      restore_env(:remote_access_session_fetcher, previous_fetcher)
      restore_env(:remote_access_desktop_webrtc_test_pid, previous_test_pid)
    end)

    user = admin_user_fixture()
    Process.put(:remote_desktop_webrtc_test_user_id, user.id)
    {:ok, token, _claims} = Guardian.create_access_token(user)
    conn = Plug.Conn.put_req_header(conn, "authorization", "Bearer #{token}")

    session_id = Ecto.UUID.generate()

    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_session_fetcher,
      fn requested_id, _opts ->
        {:ok, desktop_session(requested_id, status: :active, requested_by: user.id)}
      end
    )

    %{conn: conn, session_id: session_id, user: user, token: token}
  end

  test "creates a desktop webrtc signaling session", %{conn: conn, session_id: session_id, user: user} do
    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_desktop_webrtc_create_result,
      fn _requested_id, opts ->
        {:ok,
         %{
           viewer_session_id: opts[:viewer_session_id],
           signaling_state: "offer_created",
           offer_sdp: "v=0\r\n..."
         }}
      end
    )

    conn = post(conn, ~p"/api/remote-access/sessions/#{session_id}/webrtc/session", %{})
    body = json_response(conn, 201)

    assert body["data"]["session_id"] == session_id
    assert {:ok, _viewer_session_id} = Ecto.UUID.cast(body["data"]["viewer_session_id"])
    assert body["data"]["transport"] == "webrtc_desktop_media"
    assert body["data"]["signaling_state"] == "offer_created"
    assert body["data"]["offer_sdp"] == "v=0\r\n..."
    assert body["data"]["signaling_path"] == "/api/remote-access/sessions/#{session_id}/webrtc/session"
    assert body["data"]["ice_servers"] == [%{"urls" => ["stun:stun.example.com:3478"]}]

    assert_receive {:desktop_webrtc_create_session, ^session_id, opts}
    assert opts[:actor_id] == user.id
    refute Keyword.has_key?(opts, :scope)
    assert opts[:viewer_session_id] == body["data"]["viewer_session_id"]
    assert opts[:ice_servers] == [%{urls: ["stun:stun.example.com:3478"]}]
  end

  test "returns 429 when desktop viewer capacity is exhausted", %{conn: conn, session_id: session_id} do
    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_desktop_webrtc_create_result,
      {:error, {:viewer_limit_exceeded, :session, 2}}
    )

    conn = post(conn, ~p"/api/remote-access/sessions/#{session_id}/webrtc/session", %{})
    body = json_response(conn, 429)

    assert body == %{
             "error" => "desktop_webrtc_viewer_limit_exceeded",
             "message" => "desktop WebRTC viewer capacity is exhausted",
             "scope" => "session",
             "limit" => 2
           }
  end

  test "returns a capacity error when core-elx has no media port left", %{conn: conn, session_id: session_id} do
    Application.put_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_create_result, {:error, :webrtc_capacity})

    conn = post(conn, ~p"/api/remote-access/sessions/#{session_id}/webrtc/session", %{})
    body = json_response(conn, 503)

    assert body["error"] == "webrtc_capacity"
    assert body["message"] =~ "no free WebRTC port"
  end

  test "submits a desktop webrtc answer", %{conn: conn, session_id: session_id, user: user} do
    viewer_session_id = Ecto.UUID.generate()

    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_desktop_webrtc_answer_result,
      {:ok, %{signaling_state: "answer_applied"}}
    )

    conn =
      post(
        conn,
        ~p"/api/remote-access/sessions/#{session_id}/webrtc/session/#{viewer_session_id}/answer",
        %{"sdp" => "v=0\r\nanswer"}
      )

    body = json_response(conn, 200)

    assert body["data"]["session_id"] == session_id
    assert body["data"]["signaling_state"] == "answer_applied"

    assert_receive {:desktop_webrtc_submit_answer, ^session_id, ^viewer_session_id, "v=0\r\nanswer", opts}
    assert opts[:actor_id] == user.id
    refute Keyword.has_key?(opts, :scope)
  end

  test "adds a desktop webrtc ice candidate", %{conn: conn, session_id: session_id, user: user} do
    viewer_session_id = Ecto.UUID.generate()

    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_desktop_webrtc_candidate_result,
      {:ok, %{signaling_state: "candidate_buffered"}}
    )

    conn =
      post(
        conn,
        ~p"/api/remote-access/sessions/#{session_id}/webrtc/session/#{viewer_session_id}/candidates",
        %{"candidate" => "candidate:1 1 UDP 1234 10.0.0.1 4000 typ host"}
      )

    body = json_response(conn, 200)

    assert body["data"]["session_id"] == session_id
    assert body["data"]["signaling_state"] == "candidate_buffered"

    assert_receive {:desktop_webrtc_add_candidate, ^session_id, ^viewer_session_id,
                    %{"candidate" => "candidate:1 1 UDP 1234 10.0.0.1 4000 typ host"}, opts}

    assert opts[:actor_id] == user.id
    refute Keyword.has_key?(opts, :scope)
  end

  test "returns 404 when RDP remote access is disabled", %{conn: conn, session_id: session_id} do
    Application.put_env(:serviceradar_web_ng, :remote_access_desktop_rdp_enabled, false)

    conn = post(conn, ~p"/api/remote-access/sessions/#{session_id}/webrtc/session", %{})
    body = json_response(conn, 404)

    assert body["error"] == "not_found"
    refute_receive {:desktop_webrtc_create_session, _session_id, _opts}
  end

  test "returns 422 for a non-RDP remote-access session", %{conn: conn, session_id: session_id} do
    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_session_fetcher,
      fn requested_id, _opts -> {:ok, desktop_session(requested_id, protocol: :ssh, adapter: :ssh)} end
    )

    conn = post(conn, ~p"/api/remote-access/sessions/#{session_id}/webrtc/session", %{})
    body = json_response(conn, 422)

    assert body["error"] == "unsupported_remote_desktop_session"
    refute_receive {:desktop_webrtc_create_session, _session_id, _opts}
  end

  test "returns 409 while the desktop session is still activating", %{
    conn: conn,
    session_id: session_id
  } do
    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_session_fetcher,
      fn requested_id, _opts -> {:ok, desktop_session(requested_id, status: :opening)} end
    )

    Application.put_env(:serviceradar_web_ng, :remote_access_desktop_webrtc_create_result, {:error, :not_found})

    conn = post(conn, ~p"/api/remote-access/sessions/#{session_id}/webrtc/session", %{})
    body = json_response(conn, 409)

    assert body["error"] == "remote_desktop_session_activating"
    assert body["message"] == "remote desktop session is still activating"
  end

  test "returns the viewer session with every ICE candidate core-elx has gathered", %{
    conn: conn,
    session_id: session_id,
    user: user
  } do
    viewer_session_id = Ecto.UUID.generate()
    host = %{"candidate" => "candidate:1 1 UDP 2122252543 192.0.2.20 40000 typ host", "sdpMid" => "0"}
    relay = %{"candidate" => "candidate:2 1 UDP 16777215 198.51.100.30 49200 typ relay", "sdpMid" => "0"}

    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_desktop_webrtc_get_result,
      {:ok,
       %{viewer_session_id: viewer_session_id, signaling_state: "answer_applied", remote_ice_candidates: [host, relay]}}
    )

    conn = get(conn, "/api/remote-access/sessions/#{session_id}/webrtc/session/#{viewer_session_id}")

    body = json_response(conn, 200)

    assert body["data"]["session_id"] == session_id
    assert body["data"]["remote_ice_candidates"] == [host, relay]
    assert_receive {:desktop_webrtc_get_session, ^session_id, ^viewer_session_id, opts}
    assert opts[:actor_id] == user.id
    refute Keyword.has_key?(opts, :scope)
  end

  test "returns 404 when polling a viewer session core-elx no longer holds", %{
    conn: conn,
    session_id: session_id
  } do
    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_desktop_webrtc_get_result,
      {:error, :viewer_session_not_found}
    )

    conn = get(conn, "/api/remote-access/sessions/#{session_id}/webrtc/session/#{Ecto.UUID.generate()}")

    assert json_response(conn, 404)["error"] == "viewer_session_not_found"
  end

  test "closes a desktop webrtc signaling session", %{conn: conn, session_id: session_id, user: user} do
    viewer_session_id = Ecto.UUID.generate()

    Application.put_env(
      :serviceradar_web_ng,
      :remote_access_desktop_webrtc_close_result,
      {:ok, %{viewer_session_id: viewer_session_id, signaling_state: "closed"}}
    )

    conn =
      delete(
        conn,
        ~p"/api/remote-access/sessions/#{session_id}/webrtc/session/#{viewer_session_id}"
      )

    body = json_response(conn, 200)

    assert body["data"]["session_id"] == session_id
    assert body["data"]["viewer_session_id"] == viewer_session_id
    assert body["data"]["signaling_state"] == "closed"

    assert_receive {:desktop_webrtc_close_session, ^session_id, ^viewer_session_id, opts}
    assert opts[:actor_id] == user.id
    refute Keyword.has_key?(opts, :scope)
  end

  test "every signaling operation answers for another user's session as for one that does not exist", %{
    token: token
  } do
    # The sessions are stored rows, so the controller reads them as it does in production.
    Application.delete_env(:serviceradar_web_ng, :remote_access_session_fetcher)

    other_user = viewer_user_fixture()
    desktop_session = remote_access_session_fixture(other_user, :rdp)
    ssh_session = remote_access_session_fixture(other_user, :ssh)

    for {method, path, params} <- signaling_operations() do
      [missing, desktop, ssh] =
        for id <- [Ecto.UUID.generate(), desktop_session.id, ssh_session.id] do
          build_conn()
          |> Plug.Conn.put_req_header("authorization", "Bearer #{token}")
          |> dispatch_request(method, "/api/remote-access/sessions/#{id}#{path}", params)
          |> json_response(404)
        end

      assert missing["error"] == "remote_access_session_not_found"
      assert desktop == missing
      assert ssh == missing
    end

    refute_receive {:desktop_webrtc_create_session, _session_id, _opts}
    refute_receive {:desktop_webrtc_submit_answer, _session_id, _viewer_id, _sdp, _opts}
    refute_receive {:desktop_webrtc_add_candidate, _session_id, _viewer_id, _candidate, _opts}
    refute_receive {:desktop_webrtc_get_session, _session_id, _viewer_id, _opts}
    refute_receive {:desktop_webrtc_close_session, _session_id, _viewer_id, _opts}
  end

  test "with RDP disabled, every signaling operation checks permission and visibility before the switch", %{
    token: token,
    user: user
  } do
    Application.put_env(:serviceradar_web_ng, :remote_access_desktop_rdp_enabled, false)
    # The sessions are stored rows, so the controller reads them as it does in production.
    Application.delete_env(:serviceradar_web_ng, :remote_access_session_fetcher)

    other_user = viewer_user_fixture()
    {:ok, other_token, _claims} = Guardian.create_access_token(other_user)
    own_session = remote_access_session_fixture(user, :rdp)
    hidden_session = remote_access_session_fixture(other_user, :rdp)

    for {method, path, params} <- signaling_operations() do
      request = fn bearer, id ->
        build_conn()
        |> Plug.Conn.put_req_header("authorization", "Bearer #{bearer}")
        |> dispatch_request(method, "/api/remote-access/sessions/#{id}#{path}", params)
      end

      assert other_token |> request.(own_session.id) |> json_response(403)

      missing = token |> request.(Ecto.UUID.generate()) |> json_response(404)
      assert missing["error"] == "remote_access_session_not_found"
      assert token |> request.(hidden_session.id) |> json_response(404) == missing

      assert token |> request.(own_session.id) |> json_response(404) == %{
               "error" => "not_found",
               "message" => "RDP remote access is not enabled"
             }
    end

    refute_receive {:desktop_webrtc_create_session, _session_id, _opts}
    refute_receive {:desktop_webrtc_submit_answer, _session_id, _viewer_id, _sdp, _opts}
    refute_receive {:desktop_webrtc_add_candidate, _session_id, _viewer_id, _candidate, _opts}
    refute_receive {:desktop_webrtc_get_session, _session_id, _viewer_id, _opts}
    refute_receive {:desktop_webrtc_close_session, _session_id, _viewer_id, _opts}
  end

  defp signaling_operations do
    viewer_path = "/webrtc/session/#{Ecto.UUID.generate()}"

    [
      {:post, "/webrtc/session", %{}},
      {:post, viewer_path <> "/answer", %{"sdp" => "v=0\r\nanswer"}},
      {:post, viewer_path <> "/candidates", %{"candidate" => "candidate:1 1 UDP 1234 203.0.113.10 4000 typ host"}},
      {:get, viewer_path, %{}},
      {:delete, viewer_path, %{}}
    ]
  end

  defp desktop_session(session_id, overrides) do
    defaults = %{
      id: session_id,
      device_uid: "windows-1",
      target_kind: :inventory_device,
      target_host: "windows-1.example.com",
      target_port: 3389,
      protocol: :rdp,
      adapter: :rdp,
      agent_id: "agent-1",
      gateway_id: "gateway-1",
      credential_custody_mode: :user_present,
      requested_by: Process.get(:remote_desktop_webrtc_test_user_id),
      status: :active,
      rbac_decision: :allowed,
      attach_expires_at: DateTime.shift(DateTime.utc_now(), minute: 1),
      idle_timeout_seconds: 900,
      absolute_timeout_seconds: 3600,
      inserted_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now()
    }

    struct!(RemoteAccessSession, Map.merge(defaults, Map.new(overrides)))
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)

  defp dispatch_request(conn, :get, path, _params), do: get(conn, path)
  defp dispatch_request(conn, :post, path, params), do: post(conn, path, params)
  defp dispatch_request(conn, :delete, path, params), do: delete(conn, path, params)
end
