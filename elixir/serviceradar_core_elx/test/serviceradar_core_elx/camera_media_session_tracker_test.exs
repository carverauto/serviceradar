defmodule ServiceRadarCoreElx.CameraMediaSessionTrackerTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadarCoreElx.CameraMediaSessionTracker
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager
  alias ServiceRadarCoreElx.CameraRelay.ViewerRegistry
  alias ServiceRadarCoreElx.CameraRelay.WebRTCSignalingManager
  alias ServiceRadarCoreElx.TestSupport.CameraMediaSessions

  defmodule RelaySessionLifecycleStub do
    @moduledoc false
    def activate_session(relay_session_id, media_ingest_id, attrs, opts) do
      send(opts[:test_pid], {:activate_session, relay_session_id, media_ingest_id, attrs})
      {:ok, %{id: relay_session_id, media_ingest_id: media_ingest_id}}
    end

    def heartbeat_session(relay_session_id, media_ingest_id, attrs, opts) do
      send(opts[:test_pid], {:heartbeat_session, relay_session_id, media_ingest_id, attrs})

      # Holds the write open, as a stalled database does, until the test lets go.
      if opts[:gate] == relay_session_id do
        send(opts[:test_pid], {:write_blocked, self()})

        receive do
          :release -> :ok
        end
      end

      Keyword.get(opts, :heartbeat_result, {:ok, %{id: relay_session_id, media_ingest_id: media_ingest_id}})
    end

    def close_session(relay_session_id, media_ingest_id, attrs, opts) do
      send(opts[:test_pid], {:close_session, relay_session_id, media_ingest_id, attrs})

      {:ok,
       %{
         id: relay_session_id,
         media_ingest_id: media_ingest_id,
         close_reason:
           Keyword.get(opts, :persisted_close_reason) || Map.get(attrs, :close_reason) ||
             "viewer idle timeout",
         failure_reason: Map.get(attrs, :failure_reason)
       }}
    end
  end

  defmodule IngressNotifierStub do
    @moduledoc false
    def notify_lease_expired(relay_session_id) do
      send(
        Application.fetch_env!(:serviceradar_core_elx, :camera_media_tracker_test_pid),
        {:lease_expired, relay_session_id}
      )

      :ok
    end
  end

  defmodule ExitingViewerRegistryStub do
    @moduledoc false

    # The shape of a viewer-count call that timed out behind a busy mailbox.
    def viewer_count(_relay_session_id),
      do: exit({:timeout, {GenServer, :call, [:viewer_registry, :viewer_count, 5_000]}})

    def relay_started(_relay_session_id), do: :ok
  end

  # Stands in for the relay pipeline's WebRTC sink: answers a viewer with an offer.
  defmodule OfferingPipelineManagerStub do
    @moduledoc false
    alias Membrane.WebRTC.Signaling

    def add_webrtc_viewer(_relay_session_id, _viewer_session_id, signaling, _opts) do
      :ok = Signaling.register_peer(signaling, message_format: :json_data, pid: self())
      offer = %{"type" => "sdp_offer", "data" => %{"type" => "offer", "sdp" => "v=0\r\nstub-offer"}}
      :ok = Signaling.signal(signaling, offer)
    end

    def remove_webrtc_viewer(_relay_session_id, _viewer_session_id), do: :ok
  end

  defmodule AcceptingPipelineManagerStub do
    @moduledoc false

    def open_session(attrs), do: {:ok, %{relay_session_id: attrs.relay_session_id}}

    def record_chunk(relay_session_id, attrs) do
      send(
        Application.fetch_env!(:serviceradar_core_elx, :camera_media_tracker_test_pid),
        {:pipeline_chunk, relay_session_id, attrs}
      )

      :ok
    end
  end

  setup do
    test_pid = self()

    CameraMediaSessions.configure(
      camera_relay_session_lifecycle: RelaySessionLifecycleStub,
      camera_relay_session_lifecycle_opts: [test_pid: test_pid],
      camera_media_session_timings: [renew_interval_ms: 0],
      camera_media_ingress_notifier: IngressNotifierStub,
      camera_media_tracker_test_pid: test_pid,
      camera_relay_viewer_registry: ViewerRegistry,
      camera_relay_pipeline_manager: PipelineManager
    )

    on_exit(fn -> :telemetry.detach(telemetry_handler_id(test_pid)) end)
    :ok = attach_telemetry_handler(test_pid)
  end

  # credo:disable-for-next-line Jump.CredoChecks.TooManyAssertions
  test "opens, tracks, heartbeats, and closes a core relay session" do
    relay_session_id = unique_relay_session_id()
    viewer_id = unique_viewer_id()
    :ok = RelayPubSub.subscribe(relay_session_id)
    :ok = RelayPubSub.subscribe_viewer(relay_session_id, viewer_id)
    :ok = RelayPubSub.viewer_join(relay_session_id, viewer_id)
    _ = :sys.get_state(ViewerRegistry)

    assert {:ok, session} =
             CameraMediaSessionTracker.open_session(%{
               relay_session_id: relay_session_id,
               agent_id: "agent-1",
               gateway_id: "gateway-1",
               camera_source_id: "camera-1",
               stream_profile_id: "main"
             })

    assert String.starts_with?(session.media_ingest_id, "core-media-")

    assert_receive {:activate_session, ^relay_session_id, media_ingest_id,
                    %{
                      agent_id: "agent-1",
                      gateway_id: "gateway-1",
                      camera_source_id: "camera-1",
                      stream_profile_id: "main",
                      viewer_count: 1,
                      viewer_ids: [^viewer_id]
                    }}

    assert_receive_telemetry(
      [:serviceradar, :camera_relay, :session, :opened],
      %{relay_boundary: "core_elx", relay_session_id: relay_session_id, viewer_count: 1},
      %{viewer_count: 1}
    )

    assert_receive {:camera_relay_state,
                    %{
                      relay_session_id: ^relay_session_id,
                      status: "active",
                      playback_state: "ready",
                      preferred_playback_transport: "websocket_h264_annexb_webcodecs",
                      available_playback_transports: [
                        "websocket_h264_annexb_webcodecs",
                        "websocket_h264_annexb_jmuxer_mse"
                      ],
                      termination_kind: nil,
                      viewer_count: 1
                    }}

    assert media_ingest_id == session.media_ingest_id

    assert {:ok, updated} =
             CameraMediaSessionTracker.record_chunk(session.relay_session_id, session.media_ingest_id, %{
               sequence: 7,
               codec: "h264",
               payload_format: "annexb",
               payload: <<1, 2, 3, 4>>
             })

    assert updated.last_sequence == 7
    assert updated.sent_bytes == 4

    assert_receive {:camera_relay_viewer_chunk,
                    %{
                      relay_session_id: ^relay_session_id,
                      viewer_id: ^viewer_id,
                      sequence: 7,
                      payload: <<1, 2, 3, 4>>
                    }}

    :ok = RelayPubSub.viewer_leave(relay_session_id, viewer_id)
    _ = :sys.get_state(ViewerRegistry)

    assert_receive_telemetry(
      [:serviceradar, :camera_relay, :session, :viewer_count_changed],
      %{
        relay_boundary: "core_elx",
        relay_session_id: relay_session_id,
        previous_viewer_count: 1,
        viewer_count: 0
      },
      %{viewer_count: 0}
    )

    assert_receive {
      :heartbeat_session,
      ^relay_session_id,
      ^media_ingest_id,
      %{renew_ingest?: false, viewer_count: 0, viewer_ids: [], released_viewer_id: ^viewer_id}
    }

    assert_receive {:camera_relay_state, %{relay_session_id: ^relay_session_id, viewer_count: 0, termination_kind: nil}}

    assert {:ok, heartbeated} =
             CameraMediaSessionTracker.heartbeat(session.relay_session_id, session.media_ingest_id, %{
               last_sequence: 8,
               sent_bytes: 20
             })

    assert heartbeated.last_sequence == 8
    assert heartbeated.sent_bytes == 20

    assert_receive {:heartbeat_session, ^relay_session_id, ^media_ingest_id,
                    %{renew_ingest?: true, viewer_count: 0, viewer_ids: []}}

    assert :ok = CameraMediaSessionTracker.close_session(session.relay_session_id, session.media_ingest_id)
    assert_receive {:close_session, ^relay_session_id, ^media_ingest_id, %{close_reason: nil, viewer_count: 0}}

    assert_receive_telemetry(
      [:serviceradar, :camera_relay, :session, :closed],
      %{relay_boundary: "core_elx", relay_session_id: relay_session_id, termination_kind: "viewer_idle", viewer_count: 0},
      %{viewer_count: 0}
    )

    assert_receive {:camera_relay_state,
                    %{
                      relay_session_id: ^relay_session_id,
                      status: "closed",
                      playback_state: "closed",
                      preferred_playback_transport: "websocket_h264_annexb_webcodecs",
                      termination_kind: "viewer_idle",
                      viewer_count: 0,
                      close_reason: "viewer idle timeout",
                      failure_reason: nil
                    }}
  end

  test "forwards camera UTC and uncertainty to the pipeline only when present" do
    CameraMediaSessions.put(camera_relay_pipeline_manager: AcceptingPipelineManagerStub)
    {relay, ingest} = open_relay()
    timing = %{camera_utc_usec: 1_700_000_000_123_456, camera_utc_uncertainty_usec: 2_500}

    for {sequence, present, expected} <- [{1, true, timing}, {2, false, %{}}] do
      attrs = sequence |> chunk() |> Map.merge(timing) |> Map.put(:has_camera_utc, present)
      assert {:ok, _} = CameraMediaSessionTracker.record_chunk(relay, ingest, attrs)
      assert_receive {:pipeline_chunk, ^relay, %{sequence: ^sequence} = forwarded}
      assert Map.take(forwarded, [:camera_utc_usec, :camera_utc_uncertainty_usec]) == expected
    end
  end

  test "a failing viewer-count source does not end the relay" do
    CameraMediaSessions.put(
      camera_relay_viewer_registry: ExitingViewerRegistryStub,
      camera_relay_pipeline_manager: AcceptingPipelineManagerStub
    )

    sessions =
      for camera <- ["camera-a", "camera-b"] do
        assert {:ok, session} =
                 CameraMediaSessionTracker.open_session(%{
                   relay_session_id: unique_relay_session_id(),
                   agent_id: "agent-1",
                   gateway_id: "gateway-1",
                   camera_source_id: camera,
                   stream_profile_id: "main"
                 })

        session
      end

    for session <- sessions do
      assert {:ok, %{viewer_count: 0}} =
               CameraMediaSessionTracker.record_chunk(session.relay_session_id, session.media_ingest_id, %{
                 sequence: 1,
                 payload: <<1, 2, 3>>
               })
    end

    for session <- sessions do
      assert %{relay_session_id: id} = CameraMediaSessionTracker.fetch_session(session.relay_session_id)
      assert id == session.relay_session_id
    end
  end

  test "rejects duplicate relay session ids" do
    relay_session_id = unique_relay_session_id()

    assert {:ok, _session} =
             CameraMediaSessionTracker.open_session(%{
               relay_session_id: relay_session_id,
               agent_id: "agent-1",
               gateway_id: "gateway-1",
               camera_source_id: "camera-1",
               stream_profile_id: "main"
             })

    assert {:error, :already_exists} =
             CameraMediaSessionTracker.open_session(%{
               relay_session_id: relay_session_id,
               agent_id: "agent-1",
               gateway_id: "gateway-1",
               camera_source_id: "camera-1",
               stream_profile_id: "main"
             })
  end

  test "uses a provided media ingest id when reopening a relay session" do
    relay_session_id = unique_relay_session_id()
    media_ingest_id = "core-media-reused"

    assert {:ok, session} =
             CameraMediaSessionTracker.open_session(%{
               relay_session_id: relay_session_id,
               media_ingest_id: media_ingest_id,
               agent_id: "agent-1",
               gateway_id: "gateway-1",
               camera_source_id: "camera-1",
               stream_profile_id: "main"
             })

    assert session.media_ingest_id == media_ingest_id

    assert_receive {
      :activate_session,
      ^relay_session_id,
      ^media_ingest_id,
      # lease present, no viewers
      %{viewer_count: 0, viewer_ids: []}
    }
  end

  test "marks an in-memory relay session closing before terminal teardown" do
    relay_session_id = unique_relay_session_id()
    :ok = RelayPubSub.subscribe(relay_session_id)

    assert {:ok, session} =
             CameraMediaSessionTracker.open_session(%{
               relay_session_id: relay_session_id,
               agent_id: "agent-1",
               gateway_id: "gateway-1",
               camera_source_id: "camera-1",
               stream_profile_id: "main"
             })

    assert_receive {:camera_relay_state, %{relay_session_id: ^relay_session_id, status: "active", termination_kind: nil}}

    :ok =
      CameraMediaSessionTracker.mark_closing(relay_session_id, %{
        close_reason: "viewer idle timeout",
        viewer_count: 0
      })

    assert_receive_telemetry(
      [:serviceradar, :camera_relay, :session, :closing],
      %{relay_boundary: "core_elx", relay_session_id: relay_session_id, termination_kind: "viewer_idle", viewer_count: 0},
      %{viewer_count: 0}
    )

    assert_receive {:camera_relay_state,
                    %{
                      relay_session_id: ^relay_session_id,
                      status: "closing",
                      playback_state: "closing",
                      termination_kind: "viewer_idle",
                      close_reason: "viewer idle timeout",
                      viewer_count: 0
                    }}

    media_ingest_id = session.media_ingest_id

    assert :ok =
             CameraMediaSessionTracker.close_session(
               session.relay_session_id,
               session.media_ingest_id,
               %{reason: "camera relay drain acknowledged"}
             )

    assert_receive {:close_session, ^relay_session_id, ^media_ingest_id,
                    %{close_reason: "camera relay drain acknowledged", viewer_count: 0}}
  end

  test "accepts late heartbeats for a closing relay session without lifecycle churn" do
    relay_session_id = unique_relay_session_id()
    :ok = RelayPubSub.subscribe(relay_session_id)

    assert {:ok, session} =
             CameraMediaSessionTracker.open_session(%{
               relay_session_id: relay_session_id,
               agent_id: "agent-1",
               gateway_id: "gateway-1",
               camera_source_id: "camera-1",
               stream_profile_id: "main"
             })

    assert_receive {:activate_session, ^relay_session_id, media_ingest_id, _attrs}
    assert_receive {:camera_relay_state, %{relay_session_id: ^relay_session_id, status: "active", termination_kind: nil}}

    :ok =
      CameraMediaSessionTracker.mark_closing(relay_session_id, %{
        close_reason: "viewer closed device details",
        viewer_count: 0
      })

    assert_receive {:camera_relay_state,
                    %{
                      relay_session_id: ^relay_session_id,
                      status: "closing",
                      playback_state: "closing",
                      termination_kind: "manual_stop",
                      close_reason: "viewer closed device details"
                    }}

    assert {:ok, updated} =
             CameraMediaSessionTracker.heartbeat(
               relay_session_id,
               media_ingest_id,
               %{last_sequence: 9, sent_bytes: 42}
             )

    assert updated.last_sequence == 9
    assert updated.sent_bytes == 42
    assert updated.status == "closing"

    refute_receive {:heartbeat_session, ^relay_session_id, ^media_ingest_id, _attrs}, 50

    assert_receive {:camera_relay_state,
                    %{
                      relay_session_id: ^relay_session_id,
                      status: "closing",
                      playback_state: "closing"
                    }}

    assert :ok =
             CameraMediaSessionTracker.close_session(
               session.relay_session_id,
               session.media_ingest_id,
               %{reason: "viewer closed device details"}
             )
  end

  test "a renewal that finds the relay closing starts the drain without a failure event" do
    CameraMediaSessions.put(
      camera_relay_session_lifecycle_opts: [
        test_pid: self(),
        heartbeat_result: {:error, {:invalid_status, :closing}}
      ]
    )

    {relay_session_id, media_ingest_id} = open_relay()
    :ok = RelayPubSub.subscribe(relay_session_id)

    assert {:ok, %{status: "active"}} = CameraMediaSessionTracker.heartbeat(relay_session_id, media_ingest_id)
    assert_receive {:camera_relay_state, %{relay_session_id: ^relay_session_id, status: "closing"}}

    assert {:ok, %{status: "closing"}} =
             CameraMediaSessionTracker.record_chunk(relay_session_id, media_ingest_id, chunk(1))

    refute_received {:telemetry_event, [:serviceradar, :camera_relay, :session, :failed], _, _}
  end

  for {label, result, reported, failure_event?} <- [
        {"a relay the database already closed", {:error, {:invalid_status, :closed}}, :relay_closed, false},
        {"a relay whose ownership moved", {:error, :ownership_lost}, :ownership_lost, true}
      ] do
    test "a renewal reports #{label} to the agent's uploads and heartbeats" do
      CameraMediaSessions.put(
        camera_relay_session_lifecycle_opts: [test_pid: self(), heartbeat_result: unquote(Macro.escape(result))]
      )

      {relay_session_id, media_ingest_id} = open_relay()
      assert {:ok, _session} = CameraMediaSessionTracker.heartbeat(relay_session_id, media_ingest_id)

      assert {:error, unquote(reported)} =
               until_error(fn ->
                 CameraMediaSessionTracker.record_chunk(relay_session_id, media_ingest_id, chunk(1))
               end)

      assert {:error, unquote(reported)} = CameraMediaSessionTracker.heartbeat(relay_session_id, media_ingest_id)

      failed = [:serviceradar, :camera_relay, :session, :failed]

      if unquote(failure_event?),
        do: assert_received({:telemetry_event, ^failed, _, %{stage: "heartbeat"}}),
        else: refute_received({:telemetry_event, ^failed, _, _})

      assert :ok = CameraMediaSessionTracker.close_session(relay_session_id, media_ingest_id)
    end
  end

  test "media and viewers keep moving while a relay's database write is stalled" do
    gated = unique_relay_session_id()
    CameraMediaSessions.put(camera_relay_session_lifecycle_opts: [test_pid: self(), gate: gated])
    {^gated, gated_ingest} = open_relay(gated)
    {other, other_ingest} = open_relay()

    assert {:ok, _session} = CameraMediaSessionTracker.heartbeat(gated, gated_ingest)
    assert_receive {:write_blocked, writer}

    calls =
      Task.async(fn ->
        [
          CameraMediaSessionTracker.record_chunk(gated, gated_ingest, chunk(1)),
          CameraMediaSessionTracker.heartbeat(gated, gated_ingest, %{last_sequence: 1}),
          CameraMediaSessionTracker.record_chunk(other, other_ingest, chunk(1))
        ]
      end)

    assert {:ok, [{:ok, _}, {:ok, _}, {:ok, _}]} = Task.yield(calls, 1_000) || Task.shutdown(calls)
    assert %{relay_session_id: ^gated, last_sequence: 1} = CameraMediaSessionTracker.fetch_session(gated)

    release_writers(writer)
  end

  test "a viewer of another relay gets its offer while a relay's database write is stalled" do
    gated = unique_relay_session_id()
    CameraMediaSessions.put(camera_relay_session_lifecycle_opts: [test_pid: self(), gate: gated])
    {^gated, gated_ingest} = open_relay(gated)
    {other, _other_ingest} = open_relay()

    assert {:ok, _session} = CameraMediaSessionTracker.heartbeat(gated, gated_ingest)
    assert_receive {:write_blocked, writer}

    server = :"camera_media_tracker_signaling_#{System.unique_integer([:positive])}"

    start_supervised!(
      {WebRTCSignalingManager,
       name: server,
       session_tracker: CameraMediaSessionTracker,
       pipeline_manager: OfferingPipelineManagerStub,
       session_ttl_ms: 5_000}
    )

    viewer = Task.async(fn -> WebRTCSignalingManager.create_session(other, server: server) end)

    assert {:ok, {:ok, %{offer_sdp: "v=0\r\nstub-offer", viewer_session_id: viewer_session_id}}} =
             Task.yield(viewer, 1_000) || Task.shutdown(viewer)

    release_writers(writer)
    assert {:ok, _closed} = WebRTCSignalingManager.close_session(other, viewer_session_id, server: server)
  end

  test "renewals asked for while one is running collapse into a single further renewal" do
    relay_session_id = unique_relay_session_id()
    CameraMediaSessions.put(camera_relay_session_lifecycle_opts: [test_pid: self(), gate: relay_session_id])
    {^relay_session_id, media_ingest_id} = open_relay(relay_session_id)

    for sequence <- 1..5 do
      assert {:ok, _} =
               CameraMediaSessionTracker.heartbeat(relay_session_id, media_ingest_id, %{last_sequence: sequence})
    end

    assert_receive {:write_blocked, first}
    refute_received {:write_blocked, _second}
    release(first)
    assert_receive {:write_blocked, second}
    release(second)
    refute_receive {:write_blocked, _third}, 50
  end

  test "an agent that heartbeats with every upload does not renew the database lease each time" do
    CameraMediaSessions.put(camera_media_session_timings: [])
    {relay_session_id, media_ingest_id} = open_relay()

    for sequence <- 1..10 do
      assert {:ok, %{last_sequence: ^sequence}} =
               CameraMediaSessionTracker.heartbeat(relay_session_id, media_ingest_id, %{last_sequence: sequence})
    end

    refute_receive {:heartbeat_session, ^relay_session_id, _, _}, 50
  end

  test "drops late media chunks for a closing relay session" do
    relay_session_id = unique_relay_session_id()
    viewer_id = unique_viewer_id()
    :ok = RelayPubSub.subscribe(relay_session_id)
    :ok = RelayPubSub.subscribe_viewer(relay_session_id, viewer_id)
    :ok = RelayPubSub.viewer_join(relay_session_id, viewer_id)
    _ = :sys.get_state(ViewerRegistry)

    assert {:ok, session} =
             CameraMediaSessionTracker.open_session(%{
               relay_session_id: relay_session_id,
               agent_id: "agent-1",
               gateway_id: "gateway-1",
               camera_source_id: "camera-1",
               stream_profile_id: "main"
             })

    assert_receive {:activate_session, ^relay_session_id, media_ingest_id, _attrs}
    assert_receive {:camera_relay_state, %{relay_session_id: ^relay_session_id, status: "active", termination_kind: nil}}

    :ok =
      CameraMediaSessionTracker.mark_closing(relay_session_id, %{
        close_reason: "viewer closed device details",
        viewer_count: 0
      })

    assert_receive {:camera_relay_state,
                    %{relay_session_id: ^relay_session_id, status: "closing", termination_kind: "manual_stop"}}

    assert {:ok, updated} =
             CameraMediaSessionTracker.record_chunk(relay_session_id, media_ingest_id, %{
               sequence: 10,
               codec: "h264",
               payload_format: "annexb",
               payload: <<5, 6, 7, 8>>
             })

    assert updated.last_sequence == 10
    assert updated.sent_bytes == 4
    assert updated.status == "closing"

    refute_receive {:camera_relay_viewer_chunk, %{relay_session_id: ^relay_session_id, viewer_id: ^viewer_id}},
                   50

    assert :ok =
             CameraMediaSessionTracker.close_session(
               session.relay_session_id,
               session.media_ingest_id,
               %{reason: "viewer closed device details"}
             )
  end

  test "broadcasts the persisted close reason when drain acknowledgement closes a requested shutdown" do
    relay_session_id = unique_relay_session_id()
    :ok = RelayPubSub.subscribe(relay_session_id)
    test_pid = self()

    CameraMediaSessions.put(
      camera_relay_session_lifecycle_opts: [test_pid: test_pid, persisted_close_reason: "viewer idle timeout"]
    )

    assert {:ok, session} =
             CameraMediaSessionTracker.open_session(%{
               relay_session_id: relay_session_id,
               agent_id: "agent-1",
               gateway_id: "gateway-1",
               camera_source_id: "camera-1",
               stream_profile_id: "main"
             })

    assert_receive {:activate_session, ^relay_session_id, media_ingest_id, _attrs}
    assert_receive {:camera_relay_state, %{relay_session_id: ^relay_session_id, status: "active", termination_kind: nil}}

    :ok =
      CameraMediaSessionTracker.mark_closing(relay_session_id, %{
        close_reason: "viewer idle timeout",
        viewer_count: 0
      })

    assert_receive {:camera_relay_state,
                    %{
                      relay_session_id: ^relay_session_id,
                      status: "closing",
                      termination_kind: "viewer_idle",
                      close_reason: "viewer idle timeout"
                    }}

    assert :ok =
             CameraMediaSessionTracker.close_session(
               session.relay_session_id,
               session.media_ingest_id,
               %{reason: "camera relay drain acknowledged"}
             )

    assert_receive {:close_session, ^relay_session_id, ^media_ingest_id,
                    %{close_reason: "camera relay drain acknowledged", viewer_count: 0}}

    assert_receive {:camera_relay_state,
                    %{
                      relay_session_id: ^relay_session_id,
                      status: "closed",
                      playback_state: "closed",
                      termination_kind: "viewer_idle",
                      close_reason: "viewer idle timeout"
                    }}
  end

  test "drains the relay when its media pipeline dies instead of failing the next upload" do
    relay_session_id = unique_relay_session_id()
    :ok = RelayPubSub.subscribe(relay_session_id)

    assert {:ok, _session} =
             CameraMediaSessionTracker.open_session(%{
               relay_session_id: relay_session_id,
               agent_id: "agent-1",
               gateway_id: "gateway-1",
               camera_source_id: "camera-1",
               stream_profile_id: "main"
             })

    assert_receive {:activate_session, ^relay_session_id, media_ingest_id, _attrs}
    assert_receive {:camera_relay_state, %{relay_session_id: ^relay_session_id, status: "active"}}

    %{pipeline_pid: pipeline_pid} = :sys.get_state(PipelineManager).sessions[relay_session_id]
    Process.exit(pipeline_pid, :kill)

    assert_receive {:camera_relay_state, %{relay_session_id: ^relay_session_id, status: "closing"}}, 1_000

    assert {:ok, %{status: "closing"}} =
             CameraMediaSessionTracker.record_chunk(relay_session_id, media_ingest_id, %{
               sequence: 3,
               codec: "h264",
               payload_format: "annexb",
               payload: <<1, 2, 3>>
             })
  end

  test "a relay whose agent stopped renewing is closed and releases its ingress" do
    {live_id, _live_ingest} = open_relay()

    CameraMediaSessions.put(
      camera_media_session_timings: [lease_seconds: -60, lease_grace_seconds: 30, lease_sweep_interval_ms: 1]
    )

    {expired_id, expired_ingest} = open_relay()

    assert_receive {:lease_expired, ^expired_id}
    assert_receive {:close_session, ^expired_id, ^expired_ingest, %{close_reason: "relay lease expired"}}

    assert CameraMediaSessionTracker.fetch_session(expired_id) == nil
    refute Map.has_key?(:sys.get_state(PipelineManager).sessions, expired_id)

    assert %{relay_session_id: ^live_id} = CameraMediaSessionTracker.fetch_session(live_id)
    refute_received {:lease_expired, ^live_id}
  end

  defp open_relay(relay_session_id \\ unique_relay_session_id()) do
    assert {:ok, session} =
             CameraMediaSessionTracker.open_session(%{
               relay_session_id: relay_session_id,
               agent_id: "agent-1",
               gateway_id: "gateway-1",
               camera_source_id: "camera-1",
               stream_profile_id: "main"
             })

    {relay_session_id, session.media_ingest_id}
  end

  defp chunk(sequence), do: %{sequence: sequence, codec: "h264", payload_format: "annexb", payload: <<1, 2, 3>>}

  # The outcome of a background renewal reaches the session a moment after the
  # write returns, so ask until it shows, up to a deadline.
  defp until_error(fun, deadline \\ System.monotonic_time(:millisecond) + 2_000) do
    case fun.() do
      {:error, _reason} = error -> error
      other -> if System.monotonic_time(:millisecond) < deadline, do: until_error(fun, deadline), else: other
    end
  end

  defp unique_relay_session_id do
    "relay-#{System.unique_integer([:positive])}"
  end

  defp unique_viewer_id do
    "viewer-#{System.unique_integer([:positive])}"
  end

  defp attach_telemetry_handler(test_pid) do
    :telemetry.attach_many(
      telemetry_handler_id(test_pid),
      [
        [:serviceradar, :camera_relay, :session, :opened],
        [:serviceradar, :camera_relay, :session, :viewer_count_changed],
        [:serviceradar, :camera_relay, :session, :closing],
        [:serviceradar, :camera_relay, :session, :closed],
        [:serviceradar, :camera_relay, :session, :failed]
      ],
      &__MODULE__.handle_telemetry_event/4,
      test_pid
    )
  end

  def handle_telemetry_event(event, measurements, metadata, test_pid) do
    send(test_pid, {:telemetry_event, event, measurements, metadata})
  end

  defp assert_receive_telemetry(event, expected_metadata, expected_measurements) do
    assert_receive {:telemetry_event, ^event, measurements, metadata}

    Enum.each(expected_metadata, fn {key, value} ->
      assert Map.get(metadata, key) == value
    end)

    Enum.each(expected_measurements, fn {key, value} ->
      assert Map.get(measurements, key) == value
    end)
  end

  defp telemetry_handler_id(test_pid), do: {:camera_media_session_tracker_test, test_pid}

  defp release(writer) do
    ref = Process.monitor(writer)
    send(writer, :release)
    assert_receive {:DOWN, ^ref, :process, ^writer, _reason}, 1_000
  end

  defp release_writers(writer) do
    release(writer)

    receive do
      {:write_blocked, next} -> release_writers(next)
    after
      100 -> :ok
    end
  end
end
