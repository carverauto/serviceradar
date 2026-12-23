defmodule ServiceRadarWebNGWeb.Channels.CameraRelayStreamHandlerTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.TestSupport.CameraLiveBudgetStub
  alias ServiceRadarWebNGWeb.Channels.CameraRelayStreamHandler

  @moduletag :db_free

  setup do
    # The :db_free lane runs without the application supervision tree, so
    # ServiceRadar.PubSub is absent. Start the real PubSub (house pattern
    # from config_cache_test) so the relay subscribe/broadcast boundary
    # exercises actual delivery instead of raising on an unknown registry.
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    case Process.whereis(ServiceRadar.PubSub) do
      nil -> start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
      _pid -> :ok
    end

    previous_enabled = Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled)

    previous_ice_servers =
      Application.get_env(:serviceradar_web_ng, :camera_relay_webrtc_ice_servers)

    Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled, true)

    Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_ice_servers, [
      %{urls: ["stun:stun.example.com:3478"]}
    ])

    previous_budget = Application.get_env(:serviceradar_web_ng, :camera_live_budget)
    Application.put_env(:serviceradar_web_ng, :camera_live_budget, CameraLiveBudgetStub)

    on_exit(fn ->
      if is_nil(previous_budget),
        do: Application.delete_env(:serviceradar_web_ng, :camera_live_budget),
        else: Application.put_env(:serviceradar_web_ng, :camera_live_budget, previous_budget)

      if is_nil(previous_enabled) do
        Application.delete_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled)
      else
        Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled, previous_enabled)
      end

      if is_nil(previous_ice_servers) do
        Application.delete_env(:serviceradar_web_ng, :camera_relay_webrtc_ice_servers)
      else
        Application.put_env(
          :serviceradar_web_ng,
          :camera_relay_webrtc_ice_servers,
          previous_ice_servers
        )
      end
    end)

    :ok
  end

  @tag :web_ng_shared_fixture_db

  test "pushes an initial relay snapshot and subsequent state changes" do
    relay_session_id = Ecto.UUID.generate()

    {:ok, session_agent} =
      Agent.start_link(fn ->
        %{
          id: relay_session_id,
          camera_source_id: Ecto.UUID.generate(),
          stream_profile_id: Ecto.UUID.generate(),
          status: :opening,
          viewer_count: 0,
          media_ingest_id: nil,
          close_reason: nil,
          failure_reason: nil,
          termination_kind: nil,
          lease_expires_at: DateTime.from_unix!(1_800_000_000),
          updated_at: DateTime.from_unix!(1_800_000_000)
        }
      end)

    fetcher = fn ^relay_session_id, _opts ->
      {:ok, Agent.get(session_agent, & &1)}
    end

    scope = Scope.for_user(%{id: "viewer-1", email: "viewer@example.com", role: :viewer})

    assert {:push, {:text, payload}, state} =
             CameraRelayStreamHandler.init(
               relay_session_id: relay_session_id,
               scope: scope,
               fetcher: fetcher,
               poll_interval_ms: 10_000
             )

    assert %{
             "type" => "camera_relay_snapshot",
             "relay_session_id" => ^relay_session_id,
             "status" => "opening",
             "playback_state" => "pending",
             "preferred_playback_transport" => "membrane_webrtc",
             "available_playback_transports" => [
               "membrane_webrtc",
               "websocket_h264_annexb_webcodecs",
               "websocket_h264_annexb_jmuxer_mse"
             ],
             "playback_codec_hint" => "h264",
             "playback_container_hint" => "annexb",
             "webrtc_enabled" => true,
             "webrtc_playback_transport" => "membrane_webrtc",
             "webrtc_signaling_path" => webrtc_path,
             "webrtc_ice_servers" => [%{"urls" => ["stun:stun.example.com:3478"]}],
             "termination_kind" => nil,
             "viewer_count" => 0
           } = Jason.decode!(payload)

    assert webrtc_path == "/api/camera-relay-sessions/#{relay_session_id}/webrtc/session"

    Agent.update(session_agent, fn session ->
      %{session | status: :active, media_ingest_id: "core-media-1", viewer_count: 2}
    end)

    assert {:push, {:text, payload}, state} = CameraRelayStreamHandler.handle_info(:poll, state)

    assert %{
             "status" => "active",
             "playback_state" => "ready",
             "media_ingest_id" => "core-media-1",
             "viewer_count" => 2,
             "preferred_playback_transport" => "membrane_webrtc",
             "available_playback_transports" => [
               "membrane_webrtc",
               "websocket_h264_annexb_webcodecs",
               "websocket_h264_annexb_jmuxer_mse"
             ]
           } = Jason.decode!(payload)

    Agent.update(session_agent, fn session ->
      %{
        session
        | status: :closed,
          termination_kind: "viewer_idle",
          close_reason: "viewer idle timeout"
      }
    end)

    assert {:stop, :normal, 1000, [{:text, payload}], _state} =
             CameraRelayStreamHandler.handle_info(:poll, state)

    assert %{
             "status" => "closed",
             "playback_state" => "closed",
             "termination_kind" => "viewer_idle",
             "close_reason" => "viewer idle timeout",
             "preferred_playback_transport" => "membrane_webrtc"
           } = Jason.decode!(payload)
  end

  test "forwards relay-scoped WebRTC closures without stopping the relay stream" do
    relay_session_id = Ecto.UUID.generate()
    viewer_session_id = Ecto.UUID.generate()
    state = %{relay_session_id: relay_session_id}
    :ok = RelayPubSub.subscribe(relay_session_id)

    :ok =
      RelayPubSub.viewer_leave(relay_session_id, viewer_session_id, %{
        transport: "membrane_webrtc",
        reason: "webrtc viewer connection failed"
      })

    assert_receive {:camera_relay_webrtc_closed, payload}

    assert {:push, {:text, json}, ^state} =
             CameraRelayStreamHandler.handle_info({:camera_relay_webrtc_closed, payload}, state)

    assert %{
             "type" => "camera_relay_webrtc_closed",
             "relay_session_id" => ^relay_session_id,
             "viewer_session_id" => ^viewer_session_id,
             "reason" => "webrtc viewer connection failed"
           } = Jason.decode!(json)

    unrelated = %{payload | relay_session_id: Ecto.UUID.generate()}

    assert {:ok, ^state} =
             CameraRelayStreamHandler.handle_info({:camera_relay_webrtc_closed, unrelated}, state)

    :ok = RelayPubSub.viewer_leave(relay_session_id, Ecto.UUID.generate())
    refute_receive {:camera_relay_webrtc_closed, _}
  end

  test "forwards relay-scoped WebRTC ICE candidates and gathering completion over the websocket" do
    relay_session_id = Ecto.UUID.generate()
    viewer_session_id = Ecto.UUID.generate()
    state = %{relay_session_id: relay_session_id}
    :ok = RelayPubSub.subscribe(relay_session_id)

    candidate = %{
      "candidate" => "candidate:1 1 UDP 2122252543 192.0.2.20 40000 typ host",
      "sdpMid" => "0"
    }

    :ok =
      RelayPubSub.broadcast_webrtc_candidate(relay_session_id, %{
        viewer_session_id: viewer_session_id,
        candidate: candidate,
        ice_gathering_state: "gathering"
      })

    assert_receive {:camera_relay_webrtc_candidate, payload}

    assert {:push, {:text, json}, ^state} =
             CameraRelayStreamHandler.handle_info({:camera_relay_webrtc_candidate, payload}, state)

    assert %{
             "type" => "webrtc_ice_candidate",
             "relay_session_id" => ^relay_session_id,
             "viewer_session_id" => ^viewer_session_id,
             "candidate" => ^candidate,
             "ice_gathering_state" => "gathering"
           } = Jason.decode!(json)

    :ok =
      RelayPubSub.broadcast_webrtc_candidate(relay_session_id, %{
        viewer_session_id: viewer_session_id,
        candidate: nil,
        ice_gathering_state: "complete"
      })

    assert_receive {:camera_relay_webrtc_candidate, complete_payload}

    assert {:push, {:text, complete_json}, ^state} =
             CameraRelayStreamHandler.handle_info({:camera_relay_webrtc_candidate, complete_payload}, state)

    assert %{
             "type" => "webrtc_ice_candidate",
             "relay_session_id" => ^relay_session_id,
             "viewer_session_id" => ^viewer_session_id,
             "candidate" => nil,
             "ice_gathering_state" => "complete"
           } = Jason.decode!(complete_json)

    unrelated = %{payload | relay_session_id: Ecto.UUID.generate()}

    assert {:ok, ^state} =
             CameraRelayStreamHandler.handle_info({:camera_relay_webrtc_candidate, unrelated}, state)
  end

  @tag :db_free

  test "a failed relay snapshot tells the viewer why the camera source failed" do
    relay_session_id = Ecto.UUID.generate()
    scope = Scope.for_user(%{id: "viewer-1", email: "viewer@example.com", role: :viewer})

    fetcher = fn ^relay_session_id, _opts ->
      {:ok,
       %{
         id: relay_session_id,
         camera_source_id: Ecto.UUID.generate(),
         stream_profile_id: Ecto.UUID.generate(),
         status: :active,
         viewer_count: 1,
         media_ingest_id: "core-media-1",
         close_reason: nil,
         failure_reason: nil,
         lease_expires_at: DateTime.from_unix!(1_800_000_000),
         updated_at: DateTime.from_unix!(1_800_000_000)
       }}
    end

    for {failure_reason, summary} <- [
          {"authentication_failed: describe rtsp stream: bad status code: 401 (Unauthorized)",
           "The camera refused the stream: authentication failed (describe rtsp stream: bad status code: 401 (Unauthorized))."},
          {"unsupported_codec", "The camera's video codec is not supported; the relay requires H.264."},
          # Core refuses before dispatch; the agent reports resolver failures.
          {"agent_upgrade_required",
           "The agent assigned to this camera must be upgraded before it can open camera streams."},
          {"source_not_found: camera invented-cam-01 has no rtsps stream for quality high",
           "The camera controller has no such camera or stream, or RTSP is turned off for it " <>
             "(camera invented-cam-01 has no rtsps stream for quality high)."},
          # Core's own failures are free text: the viewer keeps showing them as-is.
          {"relay session failed", nil}
        ] do
      assert {:push, {:text, _payload}, state} =
               CameraRelayStreamHandler.init(
                 relay_session_id: relay_session_id,
                 scope: scope,
                 fetcher: fetcher,
                 poll_interval_ms: 10_000
               )

      assert {:stop, :normal, 1000, [{:text, payload}], _state} =
               CameraRelayStreamHandler.handle_info(
                 {:camera_relay_state,
                  %{
                    relay_session_id: relay_session_id,
                    status: "failed",
                    playback_state: "failed",
                    termination_kind: "failure",
                    viewer_count: 0,
                    close_reason: "source_start_failed",
                    failure_reason: failure_reason,
                    updated_at_unix: 1_800_000_010
                  }},
                 state
               )

      assert %{"failure_reason" => ^failure_reason, "failure_summary" => ^summary} = Jason.decode!(payload)
    end
  end

  describe "the viewer's live budget" do
    setup do
      relay_session_id = Ecto.UUID.generate()

      snapshot = %{
        id: relay_session_id,
        camera_source_id: Ecto.UUID.generate(),
        stream_profile_id: Ecto.UUID.generate(),
        status: :active,
        viewer_count: 1,
        media_ingest_id: "core-media-1",
        close_reason: nil,
        failure_reason: nil,
        lease_expires_at: DateTime.from_unix!(1_800_000_000),
        updated_at: DateTime.from_unix!(1_800_000_000)
      }

      options = [
        relay_session_id: relay_session_id,
        viewer_id: "viewer-socket-1",
        scope: Scope.for_user(%{id: "viewer-1", email: "viewer@example.com", role: :viewer}),
        fetcher: fn ^relay_session_id, _opts -> {:ok, snapshot} end,
        poll_interval_ms: 10_000
      ]

      %{relay_session_id: relay_session_id, options: options}
    end

    test "is claimed on connect, renewed while open and released at the end", ctx do
      %{relay_session_id: id} = ctx
      options = Keyword.put(ctx.options, :budget_renew_interval_ms, 0)

      assert {:push, {:text, _payload}, state} = CameraRelayStreamHandler.init(options)
      assert_received {:hold, ^id, "viewer-socket-1"}

      assert {:ok, state} = CameraRelayStreamHandler.handle_info(:poll, state)
      assert_received {:hold, ^id, "viewer-socket-1"}

      CameraRelayStreamHandler.terminate(:remote, state)
      assert_received {:release, ^id, "viewer-socket-1"}
    end

    test "closes the socket when it is used up, on connect and on renewal", ctx do
      options = Keyword.put(ctx.options, :budget_renew_interval_ms, 0)
      assert {:push, {:text, _payload}, state} = CameraRelayStreamHandler.init(options)

      CameraLiveBudgetStub.answer({:error, :live_budget_exhausted})

      assert {:stop, :normal, {1008, "live_budget_exhausted"}, _state} =
               CameraRelayStreamHandler.handle_info(:poll, state)

      assert {:stop, :normal, {1008, "live_budget_exhausted"}, _state} = CameraRelayStreamHandler.init(options)
    end

    test "keeps playing when the claim cannot be written", ctx do
      CameraLiveBudgetStub.answer({:error, :unavailable})
      assert {:push, {:text, _payload}, _state} = CameraRelayStreamHandler.init(ctx.options)
    end
  end

  @tag :db_free

  test "stops when the relay session no longer exists" do
    relay_session_id = Ecto.UUID.generate()
    scope = Scope.for_user(%{id: "viewer-1", email: "viewer@example.com", role: :viewer})

    fetcher = fn ^relay_session_id, _opts -> {:ok, nil} end

    assert {:stop, :normal, {1008, "relay session not found"}, _state} =
             CameraRelayStreamHandler.init(
               relay_session_id: relay_session_id,
               scope: scope,
               fetcher: fetcher,
               poll_interval_ms: 10_000
             )
  end

  @tag :web_ng_shared_fixture_db

  test "stops on poll when an already-open relay session goes stale" do
    relay_session_id = Ecto.UUID.generate()
    scope = Scope.for_user(%{id: "viewer-1", email: "viewer@example.com", role: :viewer})

    {:ok, session_agent} =
      Agent.start_link(fn ->
        %{
          id: relay_session_id,
          camera_source_id: Ecto.UUID.generate(),
          stream_profile_id: Ecto.UUID.generate(),
          status: :active,
          viewer_count: 1,
          media_ingest_id: "core-media-stale-1",
          close_reason: nil,
          failure_reason: nil,
          lease_expires_at: DateTime.from_unix!(1_800_000_000),
          updated_at: DateTime.from_unix!(1_800_000_000)
        }
      end)

    fetcher = fn ^relay_session_id, _opts -> {:ok, Agent.get(session_agent, & &1)} end

    assert {:push, {:text, _payload}, state} =
             CameraRelayStreamHandler.init(
               relay_session_id: relay_session_id,
               scope: scope,
               fetcher: fetcher,
               poll_interval_ms: 10_000
             )

    Agent.update(session_agent, fn _session -> nil end)

    assert {:stop, :normal, {1008, "relay session not found"}, _state} =
             CameraRelayStreamHandler.handle_info(:poll, state)
  end

  @tag :web_ng_shared_fixture_db

  test "forwards media chunks as websocket binary frames" do
    relay_session_id = Ecto.UUID.generate()
    viewer_id = Ecto.UUID.generate()
    scope = Scope.for_user(%{id: "viewer-1", email: "viewer@example.com", role: :viewer})

    fetcher = fn ^relay_session_id, _opts ->
      {:ok,
       %{
         id: relay_session_id,
         camera_source_id: Ecto.UUID.generate(),
         stream_profile_id: Ecto.UUID.generate(),
         status: :active,
         viewer_count: 1,
         media_ingest_id: "core-media-1",
         close_reason: nil,
         failure_reason: nil,
         lease_expires_at: DateTime.from_unix!(1_800_000_000),
         updated_at: DateTime.from_unix!(1_800_000_000)
       }}
    end

    assert {:push, {:text, _payload}, state} =
             CameraRelayStreamHandler.init(
               relay_session_id: relay_session_id,
               viewer_id: viewer_id,
               scope: scope,
               fetcher: fetcher,
               poll_interval_ms: 10_000
             )

    assert {:push, {:binary, frame}, ^state} =
             CameraRelayStreamHandler.handle_info(
               {:camera_relay_viewer_chunk,
                %{
                  relay_session_id: relay_session_id,
                  viewer_id: viewer_id,
                  media_ingest_id: "core-media-1",
                  sequence: 3,
                  pts: 33_000_000,
                  dts: 33_000_000,
                  keyframe: true,
                  codec: "h264",
                  payload_format: "annexb",
                  track_id: "video",
                  payload: <<1, 2, 3, 4>>
                }},
               state
             )

    assert <<
             "SRCM",
             1,
             flags,
             3::unsigned-big-64,
             33_000_000::signed-big-64,
             33_000_000::signed-big-64,
             codec_len::unsigned-big-16,
             payload_format_len::unsigned-big-16,
             track_len::unsigned-big-16,
             rest::binary
           >> = frame

    assert flags == 0x01
    assert codec_len == 4
    assert payload_format_len == 6
    assert track_len == 5

    assert <<
             "h264",
             "annexb",
             "video",
             1,
             2,
             3,
             4
           >> = rest
  end

  @tag :web_ng_shared_fixture_db

  test "ignores regressive active snapshots after a relay enters closing" do
    relay_session_id = Ecto.UUID.generate()
    scope = Scope.for_user(%{id: "viewer-1", email: "viewer@example.com", role: :viewer})

    fetcher = fn ^relay_session_id, _opts ->
      {:ok,
       %{
         id: relay_session_id,
         camera_source_id: Ecto.UUID.generate(),
         stream_profile_id: Ecto.UUID.generate(),
         status: :active,
         viewer_count: 1,
         media_ingest_id: "core-media-1",
         close_reason: nil,
         failure_reason: nil,
         lease_expires_at: DateTime.from_unix!(1_800_000_000),
         updated_at: DateTime.from_unix!(1_800_000_000)
       }}
    end

    assert {:push, {:text, _payload}, state} =
             CameraRelayStreamHandler.init(
               relay_session_id: relay_session_id,
               scope: scope,
               fetcher: fetcher,
               poll_interval_ms: 10_000
             )

    assert {:push, {:text, payload}, state} =
             CameraRelayStreamHandler.handle_info(
               {:camera_relay_state,
                %{
                  relay_session_id: relay_session_id,
                  status: "closing",
                  playback_state: "closing",
                  termination_kind: "manual_stop",
                  viewer_count: 0,
                  close_reason: "viewer closed device details",
                  updated_at_unix: 1_800_000_010
                }},
               state
             )

    assert %{
             "status" => "closing",
             "playback_state" => "closing",
             "termination_kind" => "manual_stop",
             "preferred_playback_transport" => "websocket_h264_annexb_webcodecs"
           } = Jason.decode!(payload)

    assert {:ok, state} =
             CameraRelayStreamHandler.handle_info(
               {:camera_relay_state,
                %{
                  relay_session_id: relay_session_id,
                  status: "active",
                  playback_state: "ready",
                  viewer_count: 1,
                  updated_at_unix: 1_800_000_011
                }},
               state
             )
  end

  @tag :web_ng_shared_fixture_db

  test "ignores normal linked process exits while the websocket stays open" do
    relay_session_id = Ecto.UUID.generate()
    scope = Scope.for_user(%{id: "viewer-1", email: "viewer@example.com", role: :viewer})

    fetcher = fn ^relay_session_id, _opts ->
      {:ok,
       %{
         id: relay_session_id,
         camera_source_id: Ecto.UUID.generate(),
         stream_profile_id: Ecto.UUID.generate(),
         status: :active,
         viewer_count: 1,
         media_ingest_id: "core-media-1",
         close_reason: nil,
         failure_reason: nil,
         lease_expires_at: DateTime.from_unix!(1_800_000_000),
         updated_at: DateTime.from_unix!(1_800_000_000)
       }}
    end

    assert {:push, {:text, _payload}, state} =
             CameraRelayStreamHandler.init(
               relay_session_id: relay_session_id,
               scope: scope,
               fetcher: fetcher,
               poll_interval_ms: 10_000
             )

    assert {:ok, ^state} =
             CameraRelayStreamHandler.handle_info({:EXIT, self(), :normal}, state)
  end

  test "a browser playing over WebRTC stops this socket's media once and keeps its state updates" do
    {relay_session_id, viewer_id, state} = open_active_stream()
    :ok = RelayPubSub.subscribe_viewer_control()

    assert {:ok, state} = CameraRelayStreamHandler.handle_in({"media:stop", [opcode: :text]}, state)
    assert_receive {:camera_relay_viewer_leave, %{relay_session_id: ^relay_session_id, viewer_id: ^viewer_id}}

    in_flight = %{relay_session_id: relay_session_id, viewer_id: viewer_id, payload: <<1, 2, 3>>}
    assert {:ok, state} = CameraRelayStreamHandler.handle_info({:camera_relay_viewer_chunk, in_flight}, state)

    assert {:push, {:text, _snapshot}, state} =
             CameraRelayStreamHandler.handle_info(
               {:camera_relay_state,
                %{relay_session_id: relay_session_id, status: "closing", playback_state: "closing", viewer_count: 0}},
               state
             )

    assert :ok = CameraRelayStreamHandler.terminate(:normal, state)
    refute_received {:camera_relay_viewer_leave, %{viewer_id: ^viewer_id}}
  end

  test "records when the browser showed a picture, and logs a slow start once" do
    {relay_session_id, _viewer_id, state} = open_active_stream()
    handler_id = {__MODULE__, relay_session_id}

    :ok =
      :telemetry.attach(
        handler_id,
        [:serviceradar, :camera_relay, :viewer, :start],
        &__MODULE__.forward_picture/4,
        {self(), relay_session_id}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        state = report_picture(state, "websocket_h264_annexb_webcodecs", 1_400)
        state = report_picture(state, "websocket_h264_annexb_webcodecs", 9_000)
        state = report_picture(state, "membrane_webrtc", 2_200)
        # Not something this browser code sends.
        state = report_picture(state, "invented", 5)
        report_picture(state, "websocket_h264_annexb_jmuxer_mse", "soon")
      end)

    assert_received {:picture, "websocket_h264_annexb_webcodecs", 1_400}
    assert_received {:picture, "membrane_webrtc", 2_200}
    refute_received {:picture, _transport, _elapsed_ms}

    assert [_before, line] = String.split(log, "Slow camera picture")
    assert line =~ "transport=websocket_h264_annexb_webcodecs relay_session_id=#{relay_session_id}"
    assert line =~ "picture_ms=1400"
  end

  def forward_picture(_event, %{elapsed_ms: elapsed_ms}, metadata, {test_pid, relay_session_id}) do
    if metadata.relay_session_id == relay_session_id,
      do: send(test_pid, {metadata.stage, metadata.transport, elapsed_ms})
  end

  defp report_picture(state, transport, elapsed_ms) do
    message = Jason.encode!(%{type: "viewer_picture", transport: transport, elapsed_ms: elapsed_ms})
    assert {:ok, state} = CameraRelayStreamHandler.handle_in({message, [opcode: :text]}, state)
    state
  end

  defp open_active_stream do
    relay_session_id = Ecto.UUID.generate()
    viewer_id = Ecto.UUID.generate()

    session = %{
      id: relay_session_id,
      camera_source_id: Ecto.UUID.generate(),
      stream_profile_id: Ecto.UUID.generate(),
      status: :active,
      viewer_count: 1,
      media_ingest_id: "core-media-1",
      close_reason: nil,
      failure_reason: nil,
      lease_expires_at: DateTime.from_unix!(1_800_000_000),
      updated_at: DateTime.from_unix!(1_800_000_000)
    }

    assert {:push, {:text, _payload}, state} =
             CameraRelayStreamHandler.init(
               relay_session_id: relay_session_id,
               viewer_id: viewer_id,
               scope: Scope.for_user(%{id: "viewer-1", email: "viewer@example.com", role: :viewer}),
               fetcher: fn ^relay_session_id, _opts -> {:ok, session} end,
               poll_interval_ms: 10_000
             )

    {relay_session_id, viewer_id, state}
  end
end
