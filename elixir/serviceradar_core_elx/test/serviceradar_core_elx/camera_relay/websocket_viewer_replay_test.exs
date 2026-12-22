defmodule ServiceRadarCoreElx.CameraRelay.WebsocketViewerReplayTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager
  alias ServiceRadarCoreElx.CameraRelay.ViewerRegistry

  # Invented access units: SPS + PPS + IDR slice, and a non-IDR slice.
  @keyframe <<0, 0, 0, 1, 0x67, 100, 0, 31, 0, 0, 0, 1, 0x68, 1, 2, 0, 0, 0, 1, 0x65, 9, 9>>
  @delta <<0, 0, 0, 1, 0x41, 7, 7>>
  @longer_than_the_cache 200

  setup do
    relay_session_id = "relay-replay-#{System.unique_integer([:positive])}"
    assert {:ok, _session} = PipelineManager.open_session(%{relay_session_id: relay_session_id})
    on_exit(fn -> PipelineManager.close_session(relay_session_id) end)

    # Present from the start, so the test knows when the pipeline has handled a chunk.
    observer = join(relay_session_id, "observer")
    %{relay: relay_session_id, observer: observer}
  end

  test "a viewer joining mid-GOP gets the keyframe and every frame since, then live media, in order", ctx do
    feed(ctx, 1..4)
    viewer = join(ctx.relay, "late")
    refute_received {:camera_relay_viewer_chunk, %{viewer_id: ^viewer}}

    feed(ctx, 5..6)

    assert received(viewer, 6) == [{1, @keyframe}, {2, @delta}, {3, @delta}, {4, @delta}, {5, @delta}, {6, @delta}]
    assert drain(viewer) == []
  end

  test "a GOP too long to cache whole shows its picture and resumes at the next keyframe", ctx do
    feed(ctx, 1..@longer_than_the_cache)
    viewer = join(ctx.relay, "late")
    next = @longer_than_the_cache + 1
    feed(ctx, next..next)

    # The cached run is contiguous from the keyframe; the gap after it is never sent.
    burst = drain(viewer)
    assert [{1, @keyframe} | _] = burst
    assert Enum.map(burst, &elem(&1, 0)) == Enum.to_list(1..length(burst))
    assert length(burst) < next

    feed(ctx, [next + 1])
    assert drain(viewer) == []

    record(ctx.relay, next + 2, @keyframe)
    await_observer(next + 2)
    feed(ctx, [next + 3])
    assert drain(viewer) == [{next + 2, @keyframe}, {next + 3, @delta}]
  end

  test "a WebRTC viewer is counted but takes no websocket media", ctx do
    viewer = join(ctx.relay, "webrtc", %{transport: "membrane_webrtc"})
    feed(ctx, 1..2)

    assert ViewerRegistry.viewer_count(ctx.relay) == 2
    assert Enum.sort(ViewerRegistry.viewer_ids(ctx.relay)) == ["observer", viewer]
    assert drain(viewer) == []
  end

  defp join(relay_session_id, viewer_id, payload \\ %{}) do
    :ok = RelayPubSub.subscribe_viewer(relay_session_id, viewer_id)
    :ok = RelayPubSub.viewer_join(relay_session_id, viewer_id, payload)
    _ = :sys.get_state(ViewerRegistry)
    viewer_id
  end

  defp feed(ctx, sequences) do
    for sequence <- sequences do
      record(ctx.relay, sequence, if(sequence == 1, do: @keyframe, else: @delta))
      await_observer(sequence)
    end
  end

  defp await_observer(sequence) do
    assert_receive {:camera_relay_viewer_chunk, %{viewer_id: "observer", sequence: ^sequence}}, 1_000
  end

  defp record(relay_session_id, sequence, payload) do
    assert :ok =
             PipelineManager.record_chunk(relay_session_id, %{
               media_ingest_id: "synthetic-replay",
               sequence: sequence,
               pts: sequence * 33_000_000,
               dts: sequence * 33_000_000,
               codec: "h264",
               payload_format: "annexb",
               track_id: "video",
               keyframe: payload == @keyframe,
               payload: payload
             })
  end

  defp received(viewer_id, count) do
    for _index <- 1..count do
      assert_receive {:camera_relay_viewer_chunk, %{viewer_id: ^viewer_id} = chunk}, 1_000
      {chunk.sequence, chunk.payload}
    end
  end

  defp drain(viewer_id) do
    receive do
      {:camera_relay_viewer_chunk, %{viewer_id: ^viewer_id} = chunk} ->
        [{chunk.sequence, chunk.payload} | drain(viewer_id)]
    after
      50 -> []
    end
  end
end
