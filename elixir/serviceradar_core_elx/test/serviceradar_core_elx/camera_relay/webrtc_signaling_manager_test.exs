defmodule ServiceRadarCoreElx.CameraRelay.WebRTCSignalingManagerTest do
  use ExUnit.Case, async: false

  alias Membrane.WebRTC.Signaling
  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.WebRTC.IceCredentials
  alias ServiceRadar.WebRTC.IceCredentials.MintLimiter
  alias ServiceRadar.WebRTC.IceCredentials.StaticSecret
  alias ServiceRadarCoreElx.CameraRelay.ViewerStartTiming
  alias ServiceRadarCoreElx.CameraRelay.WebRTCSignalingManager

  defmodule SessionTrackerStub do
    @moduledoc false
    def fetch_session(relay_session_id) do
      send(test_pid(), {:fetch_session, relay_session_id})

      case Application.get_env(:serviceradar_core_elx, :camera_relay_webrtc_fetch_result, :ok) do
        :ok -> {:ok, %{relay_session_id: relay_session_id, media_ingest_id: "core-media-1"}}
        other -> other
      end
    end

    defp test_pid do
      Application.fetch_env!(:serviceradar_core_elx, :camera_relay_webrtc_test_pid)
    end
  end

  defmodule BareSessionTrackerStub do
    @moduledoc false

    def fetch_session(relay_session_id) do
      send(test_pid(), {:fetch_session, relay_session_id})
      %{relay_session_id: relay_session_id, media_ingest_id: "core-media-1"}
    end

    defp test_pid do
      Application.fetch_env!(:serviceradar_core_elx, :camera_relay_webrtc_test_pid)
    end
  end

  defmodule MissingSessionTrackerStub do
    @moduledoc false

    def fetch_session(relay_session_id) do
      send(test_pid(), {:fetch_session, relay_session_id})
      nil
    end

    defp test_pid do
      Application.fetch_env!(:serviceradar_core_elx, :camera_relay_webrtc_test_pid)
    end
  end

  defmodule PipelineManagerStub do
    @moduledoc false

    def add_webrtc_viewer(relay_session_id, viewer_session_id, signaling, opts) do
      send(test_pid(), {:add_webrtc_viewer, relay_session_id, viewer_session_id})
      send(test_pid(), {:webrtc_sink_ice_servers, viewer_session_id, Keyword.fetch!(opts, :ice_servers)})
      send(test_pid(), {:viewer_owner, viewer_session_id, Keyword.fetch!(opts, :notify)})
      :ok = Signaling.register_peer(signaling, message_format: :json_data, pid: self())

      :ok =
        Signaling.signal(
          signaling,
          %{"type" => "sdp_offer", "data" => %{"type" => "offer", "sdp" => "v=0\r\nstub-offer"}}
        )

      :ok
    end

    def remove_webrtc_viewer(relay_session_id, viewer_session_id) do
      send(test_pid(), {:remove_webrtc_viewer, relay_session_id, viewer_session_id})
      :ok
    end

    defp test_pid do
      Application.fetch_env!(:serviceradar_core_elx, :camera_relay_webrtc_test_pid)
    end
  end

  # A pipeline too busy to answer: Membrane.Pipeline.call exits on its timeout.
  defmodule BusyPipelineManagerStub do
    @moduledoc false

    def add_webrtc_viewer(relay_session_id, viewer_session_id, signaling, opts) do
      if Application.get_env(:serviceradar_core_elx, :camera_relay_webrtc_test_add_exits, false) do
        exit({:timeout, {Membrane.Pipeline, :call, [relay_session_id]}})
      else
        PipelineManagerStub.add_webrtc_viewer(relay_session_id, viewer_session_id, signaling, opts)
      end
    end

    def remove_webrtc_viewer(relay_session_id, viewer_session_id) do
      test_pid = Application.fetch_env!(:serviceradar_core_elx, :camera_relay_webrtc_test_pid)
      send(test_pid, {:remove_webrtc_viewer, relay_session_id, viewer_session_id})
      exit({:timeout, {Membrane.Pipeline, :call, [relay_session_id]}})
    end
  end

  # Stands in for the WebRTC sink on the far side of the signaling channel:
  # sends the offer and reports every message the manager signals to it.
  defmodule SinkPeerPipelineManagerStub do
    @moduledoc false

    def add_webrtc_viewer(relay_session_id, viewer_session_id, signaling, _opts) do
      test_pid = Application.fetch_env!(:serviceradar_core_elx, :camera_relay_webrtc_test_pid)
      send(test_pid, {:add_webrtc_viewer, relay_session_id, viewer_session_id})

      spawn(fn ->
        :ok = Signaling.register_peer(signaling, message_format: :json_data, pid: self())

        :ok =
          Signaling.signal(
            signaling,
            %{"type" => "sdp_offer", "data" => %{"type" => "offer", "sdp" => "v=0\r\nstub-offer"}}
          )

        send(test_pid, {:sink_peer, self()})
        forward_signals(test_pid, signaling)
      end)

      :ok
    end

    def remove_webrtc_viewer(relay_session_id, viewer_session_id) do
      test_pid = Application.fetch_env!(:serviceradar_core_elx, :camera_relay_webrtc_test_pid)
      send(test_pid, {:remove_webrtc_viewer, relay_session_id, viewer_session_id})
      :ok
    end

    def webrtc_viewer_alive?(_relay_session_id, _viewer_session_id) do
      Application.get_env(:serviceradar_core_elx, :camera_relay_webrtc_test_viewer_alive, false)
    end

    defp forward_signals(test_pid, signaling) do
      receive do
        {:membrane_webrtc_signaling, _pid, message, _metadata} ->
          send(test_pid, {:sink_received, message})
          forward_signals(test_pid, signaling)

        # Trickles candidates the way the real sink does after its offer. The
        # :sys round trip returns once Signaling has forwarded them, so the
        # manager holds them before the test's next call.
        {:trickle, candidates} ->
          Enum.each(candidates, &Signaling.signal(signaling, %{"type" => "ice_candidate", "data" => &1}))
          _ = :sys.get_state(signaling.pid)
          send(test_pid, :trickled)
          forward_signals(test_pid, signaling)
      end
    end
  end

  # One relay's pipeline does not answer until the test lets it.
  defmodule StalledPipelineManagerStub do
    @moduledoc false

    def add_webrtc_viewer("relay-stalled" = relay_session_id, viewer_session_id, signaling, opts) do
      send(Application.fetch_env!(:serviceradar_core_elx, :camera_relay_webrtc_test_pid), {:stalled, self()})

      receive do
        :release -> PipelineManagerStub.add_webrtc_viewer(relay_session_id, viewer_session_id, signaling, opts)
      end
    end

    defdelegate add_webrtc_viewer(relay_session_id, viewer_session_id, signaling, opts), to: PipelineManagerStub
    defdelegate remove_webrtc_viewer(relay_session_id, viewer_session_id), to: PipelineManagerStub
  end

  # Registers like the real WebRTC sink (an element peer), so when this process
  # dies the Signaling process stops with its crash reason, exactly as it does
  # when a viewer's sink crashes in the relay pipeline.
  defmodule ElementPeerPipelineManagerStub do
    @moduledoc false

    def add_webrtc_viewer(relay_session_id, viewer_session_id, signaling, _opts) do
      test_pid = Application.fetch_env!(:serviceradar_core_elx, :camera_relay_webrtc_test_pid)

      element =
        spawn(fn ->
          :ok = Signaling.register_element(signaling)

          :ok =
            Signaling.signal(signaling, %ExWebRTC.SessionDescription{type: :offer, sdp: "v=0\r\nstub-offer"})

          receive do
            :never -> :ok
          end
        end)

      send(test_pid, {:element_peer, viewer_session_id, element})
      send(test_pid, {:add_webrtc_viewer, relay_session_id, viewer_session_id})
      :ok
    end

    def remove_webrtc_viewer(relay_session_id, viewer_session_id) do
      test_pid = Application.fetch_env!(:serviceradar_core_elx, :camera_relay_webrtc_test_pid)
      send(test_pid, {:remove_webrtc_viewer, relay_session_id, viewer_session_id})
      :ok
    end
  end

  setup do
    previous_fetch_result = Application.get_env(:serviceradar_core_elx, :camera_relay_webrtc_fetch_result)
    previous_test_pid = Application.get_env(:serviceradar_core_elx, :camera_relay_webrtc_test_pid)
    previous_viewer_alive = Application.get_env(:serviceradar_core_elx, :camera_relay_webrtc_test_viewer_alive)

    Application.put_env(:serviceradar_core_elx, :camera_relay_webrtc_test_pid, self())
    :ok = RelayPubSub.subscribe_viewer_control()

    on_exit(fn ->
      restore_env(:camera_relay_webrtc_fetch_result, previous_fetch_result)
      restore_env(:camera_relay_webrtc_test_pid, previous_test_pid)
      restore_env(:camera_relay_webrtc_test_viewer_alive, previous_viewer_alive)
    end)

    :ok
  end

  test "creates and closes relay-scoped viewer sessions owned by core-elx" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: PipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok,
            %{viewer_session_id: viewer_session_id, signaling_state: "offer_created", offer_sdp: "v=0\r\nstub-offer"}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert_receive {:fetch_session, ^relay_session_id}
    assert_receive {:add_webrtc_viewer, ^relay_session_id, ^viewer_session_id}

    assert_receive {:camera_relay_viewer_join,
                    %{relay_session_id: ^relay_session_id, viewer_id: ^viewer_session_id, transport: "membrane_webrtc"}}

    assert {:ok, %{viewer_session_id: ^viewer_session_id, signaling_state: "closed"}} =
             WebRTCSignalingManager.close_session(relay_session_id, viewer_session_id, server: server_name)

    assert_receive {:camera_relay_viewer_leave,
                    %{relay_session_id: ^relay_session_id, viewer_id: ^viewer_session_id, reason: reason}}

    assert_receive {:remove_webrtc_viewer, ^relay_session_id, ^viewer_session_id}
    assert reason == "viewer closed webrtc signaling session"
  end

  test "a viewer whose pipeline does not answer still leaves and closes its signaling" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: BusyPipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok, %{viewer_session_id: viewer_session_id}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert {:ok, %{signaling_state: "closed"}} =
             WebRTCSignalingManager.close_session(relay_session_id, viewer_session_id, server: server_name)

    assert_receive {:remove_webrtc_viewer, ^relay_session_id, ^viewer_session_id}
    assert_receive {:camera_relay_viewer_leave, %{relay_session_id: ^relay_session_id, viewer_id: ^viewer_session_id}}
  end

  test "an add the pipeline does not answer is removed again and reported as an error" do
    previous = Application.get_env(:serviceradar_core_elx, :camera_relay_webrtc_test_add_exits)
    Application.put_env(:serviceradar_core_elx, :camera_relay_webrtc_test_add_exits, true)
    on_exit(fn -> restore_env(:camera_relay_webrtc_test_add_exits, previous) end)

    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: BusyPipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :pipeline_unavailable} =
                 WebRTCSignalingManager.create_session(relay_session_id, server: server_name)
      end)

    assert length(String.split(log, "Camera viewer start failed: reason=add_timeout")) == 2
    assert_receive {:remove_webrtc_viewer, ^relay_session_id, _viewer_session_id}
    refute_receive {:camera_relay_viewer_join, %{relay_session_id: ^relay_session_id}}, 50
  end

  test "configures the viewer's sink with TURN credentials minted for this peer" do
    secret = String.duplicate("p", 32)
    previous_ice_config = Application.get_env(:serviceradar_core, IceCredentials)

    Application.put_env(:serviceradar_core, IceCredentials,
      backend: :static_secret,
      turn_urls: ["turn:serviceradar-turn.example.svc:3478?transport=udp"],
      static_secret: [secret: secret]
    )

    on_exit(fn -> restore_core_env(IceCredentials, previous_ice_config) end)
    # `elixir -r` runs leave serviceradar_core, whose tree owns the limiter, down.
    if is_nil(Process.whereis(MintLimiter)), do: start_supervised!(MintLimiter)

    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()
    stun = %{urls: ["stun:stun.example.com:3478"]}

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: PipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok, %{viewer_session_id: viewer_session_id}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name, ice_servers: [stun])

    assert_receive {:webrtc_sink_ice_servers, ^viewer_session_id, [^stun, turn]}
    assert turn.urls == ["turn:serviceradar-turn.example.svc:3478?transport=udp"]
    assert [_expiry, digest] = String.split(turn.username, ":")
    assert digest == IceCredentials.subject_digest({"camera_relay_peer", relay_session_id, viewer_session_id})
    assert turn.credential == StaticSecret.turn_credential(secret, turn.username)
  end

  test "mints a peer credential for every viewer of one relay when the shared actor would otherwise share a bucket" do
    secret = String.duplicate("p", 32)
    previous_ice_config = Application.get_env(:serviceradar_core, IceCredentials)

    Application.put_env(:serviceradar_core, IceCredentials,
      backend: :static_secret,
      turn_urls: ["turn:serviceradar-turn.example.svc:3478?transport=udp"],
      rate_limit: %{max_mints: 1, window_seconds: 60},
      static_secret: [secret: secret]
    )

    on_exit(fn -> restore_core_env(IceCredentials, previous_ice_config) end)
    if is_nil(Process.whereis(MintLimiter)), do: start_supervised!(MintLimiter)

    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()
    stun = %{urls: ["stun:stun.example.com:3478"]}

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: PipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok, %{viewer_session_id: first_viewer}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name, ice_servers: [stun])

    assert {:ok, %{viewer_session_id: second_viewer}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name, ice_servers: [stun])

    assert_receive {:webrtc_sink_ice_servers, ^first_viewer, [^stun, first_turn]}
    assert_receive {:webrtc_sink_ice_servers, ^second_viewer, [^stun, second_turn]}
    assert first_turn.urls == ["turn:serviceradar-turn.example.svc:3478?transport=udp"]
    assert second_turn.urls == ["turn:serviceradar-turn.example.svc:3478?transport=udp"]

    assert [_expiry, first_digest] = String.split(first_turn.username, ":")
    assert [_expiry, second_digest] = String.split(second_turn.username, ":")

    assert first_digest ==
             IceCredentials.subject_digest({"camera_relay_peer", relay_session_id, first_viewer})

    assert second_digest ==
             IceCredentials.subject_digest({"camera_relay_peer", relay_session_id, second_viewer})

    refute first_digest == second_digest
  end

  # A connected browser makes no more signaling calls, so a viewer session
  # follows its sink once answered: kept while the sink lives, closed when it is
  # gone. Before the answer no ICE runs, so idle signaling still expires it.
  for {label, answered?, sink_alive?, outcome} <- [
        {"expires an unanswered viewer session even while its sink lingers", false, true, :expired},
        {"expires an answered viewer session once its sink is gone", true, false, :expired},
        {"keeps an answered viewer session while its sink is alive", true, true, :kept}
      ] do
    test "#{label}" do
      Application.put_env(:serviceradar_core_elx, :camera_relay_webrtc_test_viewer_alive, unquote(sink_alive?))
      relay_session_id = Ecto.UUID.generate()
      server_name = unique_server_name()

      start_supervised!(
        {WebRTCSignalingManager,
         name: server_name,
         session_tracker: SessionTrackerStub,
         pipeline_manager: SinkPeerPipelineManagerStub,
         session_ttl_ms: 100}
      )

      assert {:ok, %{viewer_session_id: viewer_session_id}} =
               WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

      if unquote(answered?) do
        assert {:ok, _session} =
                 WebRTCSignalingManager.submit_answer(relay_session_id, viewer_session_id, "v=0\r\nanswer",
                   server: server_name
                 )
      end

      case unquote(outcome) do
        :expired ->
          assert_receive {:camera_relay_viewer_leave,
                          %{relay_session_id: ^relay_session_id, viewer_id: ^viewer_session_id, reason: reason}},
                         500

          assert reason == "webrtc signaling session expired"
          assert_receive {:remove_webrtc_viewer, ^relay_session_id, ^viewer_session_id}

        :kept ->
          refute_receive {:camera_relay_viewer_leave, %{viewer_id: ^viewer_session_id}}, 600

          assert {:ok, _session} =
                   WebRTCSignalingManager.get_session(relay_session_id, viewer_session_id, server: server_name)
      end
    end
  end

  test "rejects signaling sessions for missing relay sessions" do
    Application.put_env(:serviceradar_core_elx, :camera_relay_webrtc_fetch_result, {:error, :not_found})
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: PipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:error, :not_found} =
             WebRTCSignalingManager.create_session(Ecto.UUID.generate(), server: server_name)
  end

  test "rejects nil relay sessions from the real tracker contract" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: MissingSessionTrackerStub,
       pipeline_manager: PipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:error, :not_found} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert_receive {:fetch_session, ^relay_session_id}
  end

  test "accepts relay sessions from the real tracker contract" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: BareSessionTrackerStub,
       pipeline_manager: PipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok,
            %{viewer_session_id: viewer_session_id, signaling_state: "offer_created", offer_sdp: "v=0\r\nstub-offer"}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert_receive {:fetch_session, ^relay_session_id}
    assert_receive {:add_webrtc_viewer, ^relay_session_id, ^viewer_session_id}
  end

  test "holds browser ICE candidates until the SDP answer and forwards them after it, in order" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: SinkPeerPipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok, %{viewer_session_id: viewer_session_id}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    first = %{"candidate" => "candidate:1 1 UDP 2122252543 192.0.2.10 49152 typ host", "sdpMid" => "0"}
    second = %{"candidate" => "candidate:2 1 UDP 2122252542 192.0.2.11 49153 typ host", "sdpMid" => "0"}

    assert {:ok, _session} =
             WebRTCSignalingManager.add_ice_candidate(relay_session_id, viewer_session_id, first, server: server_name)

    assert {:ok, _session} =
             WebRTCSignalingManager.add_ice_candidate(relay_session_id, viewer_session_id, second, server: server_name)

    # The sink cannot apply a candidate without a remote description.
    refute_receive {:sink_received, %{"type" => "ice_candidate"}}, 100

    assert {:ok, %{signaling_state: "answer_applied"}} =
             WebRTCSignalingManager.submit_answer(relay_session_id, viewer_session_id, "v=0\r\nanswer",
               server: server_name
             )

    assert_receive {:sink_received, %{"type" => "sdp_answer"}}
    assert_receive {:sink_received, %{"type" => "ice_candidate", "data" => ^first}}
    assert_receive {:sink_received, %{"type" => "ice_candidate", "data" => ^second}}

    third = %{"candidate" => "candidate:3 1 UDP 2122252541 192.0.2.12 49154 typ host", "sdpMid" => "0"}

    assert {:ok, _session} =
             WebRTCSignalingManager.add_ice_candidate(relay_session_id, viewer_session_id, third, server: server_name)

    assert_receive {:sink_received, %{"type" => "ice_candidate", "data" => ^third}}
  end

  test "returns every ICE candidate the sink trickles after the offer, not only the latest" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: SinkPeerPipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok, %{viewer_session_id: viewer_session_id, remote_ice_candidates: []}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert_receive {:sink_peer, sink}

    host = %{"candidate" => "candidate:1 1 UDP 2122252543 192.0.2.20 40000 typ host", "sdpMid" => "0"}

    relay = %{
      "candidate" => "candidate:2 1 UDP 16777215 198.51.100.30 49200 typ relay raddr 192.0.2.20 rport 40000",
      "sdpMid" => "0"
    }

    send(sink, {:trickle, [host, relay]})
    assert_receive :trickled

    # A browser behind TURN can only reach the relay candidate, so losing it to
    # a later candidate leaves the viewer unable to connect.
    assert {:ok, %{remote_ice_candidates: [^host, ^relay]}} =
             WebRTCSignalingManager.get_session(relay_session_id, viewer_session_id, server: server_name)

    assert {:ok, %{remote_ice_candidates: [^host, ^relay]}} =
             WebRTCSignalingManager.submit_answer(relay_session_id, viewer_session_id, "v=0\r\nanswer",
               server: server_name
             )

    assert {:error, :viewer_session_not_found} =
             WebRTCSignalingManager.get_session(relay_session_id, Ecto.UUID.generate(), server: server_name)
  end

  test "broadcasts trickled server ICE candidates and gathering completion via RelayPubSub" do
    relay_session_id = Ecto.UUID.generate()
    :ok = RelayPubSub.subscribe(relay_session_id)
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: SinkPeerPipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok, %{viewer_session_id: viewer_session_id, ice_gathering_state: "gathering"}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert_receive {:sink_peer, sink}

    host = %{"candidate" => "candidate:1 1 UDP 2122252543 192.0.2.20 40000 typ host", "sdpMid" => "0"}
    end_of_candidates = %{"candidate" => "", "sdpMid" => "0"}

    send(sink, {:trickle, [host, end_of_candidates]})
    assert_receive :trickled

    assert_receive {:camera_relay_webrtc_candidate,
                    %{
                      relay_session_id: ^relay_session_id,
                      viewer_session_id: ^viewer_session_id,
                      candidate: ^host,
                      ice_gathering_state: "gathering"
                    }}

    assert_receive {:camera_relay_webrtc_candidate,
                    %{
                      relay_session_id: ^relay_session_id,
                      viewer_session_id: ^viewer_session_id,
                      candidate: nil,
                      ice_gathering_state: "complete"
                    }}

    assert {:ok, %{remote_ice_candidates: [^host], ice_gathering_state: "complete"}} =
             WebRTCSignalingManager.get_session(relay_session_id, viewer_session_id, server: server_name)
  end

  test "a relay whose pipeline does not answer holds up only its own viewer" do
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: StalledPipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    stalled = Task.async(fn -> WebRTCSignalingManager.create_session("relay-stalled", server: server_name) end)
    assert_receive {:stalled, viewer}

    other = Task.async(fn -> WebRTCSignalingManager.create_session("relay-other", server: server_name) end)
    assert {:ok, {:ok, %{signaling_state: "offer_created"}}} = Task.yield(other, 1_000) || Task.shutdown(other)

    send(viewer, :release)
    assert {:ok, %{signaling_state: "offer_created"}} = Task.await(stalled)
  end

  test "times each stage of a viewer start" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()
    handler_id = {__MODULE__, server_name}
    event = [:serviceradar, :camera_relay, :viewer, :start]
    :ok = :telemetry.attach(handler_id, event, &__MODULE__.forward_stage/4, self())
    on_exit(fn -> :telemetry.detach(handler_id) end)

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: PipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok, %{viewer_session_id: viewer_session_id}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert {:ok, _session} =
             WebRTCSignalingManager.submit_answer(relay_session_id, viewer_session_id, "v=0\r\nanswer",
               server: server_name
             )

    assert_receive {:viewer_owner, ^viewer_session_id, owner}
    send(owner, {:camera_relay_webrtc_connected, viewer_session_id})

    for stage <- [:sink_added, :offered, :answered, :connected] do
      assert_receive {:stage, ^stage, elapsed_ms, ^viewer_session_id}
      assert is_integer(elapsed_ms) and elapsed_ms >= 0
    end
  end

  test "logs one line with every stage when a start takes longer than a second, and none when it does not" do
    now = System.monotonic_time(:millisecond)
    viewer = %{relay_session_id: "relay-slow", viewer_session_id: "viewer-slow", started_at: now - 1_500}

    slow =
      ExUnit.CaptureLog.capture_log(fn ->
        viewer
        |> ViewerStartTiming.new()
        |> ViewerStartTiming.mark(:offered)
        |> ViewerStartTiming.mark(:connected)
        |> ViewerStartTiming.finished()
      end)

    assert slow =~ ~r/Slow camera viewer start.*relay_session_id=relay-slow.*offered_ms=\d+ connected_ms=\d+/
    assert length(String.split(slow, "Slow camera viewer start")) == 2

    quick =
      ExUnit.CaptureLog.capture_log(fn ->
        %{viewer | started_at: now}
        |> ViewerStartTiming.new()
        |> ViewerStartTiming.mark(:connected)
        |> ViewerStartTiming.finished()
      end)

    refute quick =~ "viewer start"
  end

  test "a viewer the browser closes before it connected is recorded once as a failed start" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: PipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok, %{viewer_session_id: viewer_session_id}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{signaling_state: "closed"}} =
                 WebRTCSignalingManager.close_session(relay_session_id, viewer_session_id, server: server_name)
      end)

    assert length(String.split(log, "Camera viewer start failed: reason=closed_before_connected")) == 2
  end

  test "a start that already connected is not reported as failed when it ends" do
    viewer = %{relay_session_id: "relay-ended", viewer_session_id: "viewer-ended", started_at: 0}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        viewer
        |> ViewerStartTiming.new()
        |> ViewerStartTiming.mark(:connected)
        |> ViewerStartTiming.failed("connection_failed")
      end)

    refute log =~ "start failed"
  end

  test "a viewer ends when the sign-ins of its user end, and only then" do
    relay_session_id = Ecto.UUID.generate()
    user_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: PipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok, %{viewer_session_id: viewer_session_id}} =
             WebRTCSignalingManager.create_session(relay_session_id,
               server: server_name,
               scope: %{user: %{id: user_id}}
             )

    RelayPubSub.end_user_viewers(Ecto.UUID.generate())

    # The viewer has handled every message sent to it before it answers this.
    assert {:ok, %{viewer_session_id: ^viewer_session_id}} =
             WebRTCSignalingManager.get_session(relay_session_id, viewer_session_id, server: server_name)

    RelayPubSub.end_user_viewers(user_id)

    assert_receive {:camera_relay_viewer_leave, %{viewer_id: ^viewer_session_id, reason: "sign-in ended"}}
    assert_received {:remove_webrtc_viewer, ^relay_session_id, ^viewer_session_id}

    assert {:error, :viewer_session_not_found} =
             WebRTCSignalingManager.get_session(relay_session_id, viewer_session_id, server: server_name)
  end

  test "releases a viewer whose sink crashed inside the relay pipeline" do
    relay_session_id = Ecto.UUID.generate()
    :ok = RelayPubSub.subscribe(relay_session_id)
    server_name = unique_server_name()

    _supervisor =
      start_supervised!(
        {WebRTCSignalingManager,
         name: server_name,
         session_tracker: SessionTrackerStub,
         pipeline_manager: PipelineManagerStub,
         session_ttl_ms: 5_000}
      )

    assert {:ok, %{viewer_session_id: viewer_session_id}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert_receive {:viewer_owner, ^viewer_session_id, owner}

    send(
      owner,
      {:camera_relay_member_crashed, :webrtc_viewer, relay_session_id, viewer_session_id,
       {:membrane_child_crash, :webrtc, {:shutdown, :connection_failed}}}
    )

    assert_receive {:camera_relay_viewer_leave,
                    %{relay_session_id: ^relay_session_id, viewer_id: ^viewer_session_id, reason: reason}}

    assert reason == "webrtc viewer connection failed"

    assert_receive {:camera_relay_webrtc_closed,
                    %{
                      relay_session_id: ^relay_session_id,
                      viewer_id: ^viewer_session_id,
                      reason: "webrtc viewer connection failed"
                    }}

    assert {:error, :viewer_session_not_found} =
             WebRTCSignalingManager.close_session(relay_session_id, viewer_session_id, server: server_name)
  end

  test "survives a viewer whose signaling peer crashed and releases only that viewer" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    manager =
      start_supervised!(
        {WebRTCSignalingManager,
         name: server_name,
         session_tracker: SessionTrackerStub,
         pipeline_manager: ElementPeerPipelineManagerStub,
         session_ttl_ms: 5_000}
      )

    assert {:ok, %{viewer_session_id: crashed_viewer}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert {:ok, %{viewer_session_id: other_viewer}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert_receive {:element_peer, ^crashed_viewer, element}
    Process.exit(element, :sink_crashed)

    assert_receive {:camera_relay_viewer_leave,
                    %{relay_session_id: ^relay_session_id, viewer_id: ^crashed_viewer, reason: reason}}

    assert reason == "webrtc viewer connection failed"
    # Same process: one viewer's crash must not restart the manager and drop
    # every other viewer's session.
    assert GenServer.whereis(server_name) == manager

    assert {:error, :viewer_session_not_found} =
             WebRTCSignalingManager.close_session(relay_session_id, crashed_viewer, server: server_name)

    assert {:ok, %{viewer_session_id: ^other_viewer, signaling_state: "closed"}} =
             WebRTCSignalingManager.close_session(relay_session_id, other_viewer, server: server_name)
  end

  test "strips external STUN and single-hop TURN URLs from peer ice_servers when single-hop TURN is configured" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: PipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    stun = %{urls: ["stun:stun.example.net:3478"]}

    mixed = %{
      urls: [
        "turn:turn.example.net:3478?transport=udp",
        "turn:external-relay.example.net:3478?transport=udp"
      ]
    }

    assert {:ok, %{viewer_session_id: viewer_session_id}} =
             WebRTCSignalingManager.create_session(relay_session_id,
               server: server_name,
               ice_servers: [stun, mixed],
               single_hop_turn_host: "turn.example.net"
             )

    assert_receive {:webrtc_sink_ice_servers, ^viewer_session_id,
                    [%{urls: ["turn:external-relay.example.net:3478?transport=udp"]}]}
  end

  test "drops browser .local mDNS ICE candidates while forwarding routable candidates" do
    relay_session_id = Ecto.UUID.generate()
    server_name = unique_server_name()

    start_supervised!(
      {WebRTCSignalingManager,
       name: server_name,
       session_tracker: SessionTrackerStub,
       pipeline_manager: SinkPeerPipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    assert {:ok, %{viewer_session_id: viewer_session_id}} =
             WebRTCSignalingManager.create_session(relay_session_id, server: server_name)

    assert_receive {:sink_peer, _sink_pid}

    mdns_before = %{
      "candidate" => "candidate:1 1 udp 2122260223 11111111-2222-3333-4444-555555555555.local 54321 typ host",
      "sdpMid" => "0"
    }

    routable_before = %{
      "candidate" => "candidate:2 1 udp 1686052607 198.51.100.10 54322 typ srflx raddr 0.0.0.0 rport 0",
      "sdpMid" => "0"
    }

    mdns_after = %{
      "candidate" => "candidate:3 1 udp 2122260223 66666666-7777-8888-9999-aaaaaaaaaaaa.local 54323 typ host",
      "sdpMid" => "0"
    }

    routable_after = %{
      "candidate" => "candidate:4 1 udp 41885439 203.0.113.20 54324 typ relay raddr 198.51.100.10 rport 54322",
      "sdpMid" => "0"
    }

    assert {:ok, _} =
             WebRTCSignalingManager.add_ice_candidate(relay_session_id, viewer_session_id, mdns_before,
               server: server_name
             )

    assert {:ok, _} =
             WebRTCSignalingManager.add_ice_candidate(relay_session_id, viewer_session_id, routable_before,
               server: server_name
             )

    assert {:ok, _} =
             WebRTCSignalingManager.submit_answer(relay_session_id, viewer_session_id, "v=0\r\nstub-answer",
               server: server_name
             )

    assert {:ok, _} =
             WebRTCSignalingManager.add_ice_candidate(relay_session_id, viewer_session_id, mdns_after,
               server: server_name
             )

    assert {:ok, _} =
             WebRTCSignalingManager.add_ice_candidate(relay_session_id, viewer_session_id, routable_after,
               server: server_name
             )

    assert_receive {:sink_received, %{"type" => "sdp_answer"}}
    assert_receive {:sink_received, %{"type" => "ice_candidate", "data" => ^routable_before}}
    assert_receive {:sink_received, %{"type" => "ice_candidate", "data" => ^routable_after}}
    refute_receive {:sink_received, %{"type" => "ice_candidate", "data" => ^mdns_before}}, 100
    refute_receive {:sink_received, %{"type" => "ice_candidate", "data" => ^mdns_after}}, 100
  end

  def forward_stage(_event, %{elapsed_ms: elapsed_ms}, metadata, test_pid) do
    send(test_pid, {:stage, metadata.stage, elapsed_ms, metadata.viewer_session_id})
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_core_elx, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_core_elx, key, value)
  defp restore_core_env(key, nil), do: Application.delete_env(:serviceradar_core, key)
  defp restore_core_env(key, value), do: Application.put_env(:serviceradar_core, key, value)
  defp unique_server_name, do: :"camera_relay_webrtc_core_test_#{System.unique_integer([:positive])}"
end
