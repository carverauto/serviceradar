defmodule ServiceRadarCoreElx.CameraRelay.PubSubSink do
  @moduledoc """
  Membrane sink that republishes processed relay chunks to websocket viewers.

  A viewer that joined since the last chunk is first sent the cached GOP, so it
  can decode a picture at once instead of waiting for the camera's next
  keyframe. The live chunks then follow in order. When the GOP was too long to
  cache whole, live deltas would refer to pictures the viewer never got, so it
  holds the cached picture until the next keyframe instead.
  """

  use Membrane.Sink

  alias ServiceRadarCoreElx.CameraRelay.GopCache
  alias ServiceRadarCoreElx.CameraRelay.ViewerRegistry

  def_options(
    relay_session_id: [
      spec: String.t(),
      description: "Relay session id for downstream browser fan-out"
    ]
  )

  def_input_pad(:input,
    flow_control: :push,
    accepted_format: _any
  )

  @impl true
  def handle_init(_ctx, opts) do
    {[], %{relay_session_id: opts.relay_session_id, cache: %GopCache{}, viewers: %{}}}
  end

  @impl true
  def handle_buffer(:input, buffer, _ctx, state) do
    state = %{state | cache: GopCache.put(state.cache, buffer)}
    chunk = chunk(buffer, state.relay_session_id)

    viewers =
      for {viewer_id, _node} = viewer <- ViewerRegistry.media_viewers(state.relay_session_id), into: %{} do
        {viewer_id, deliver(viewer, chunk, Map.get(state.viewers, viewer_id, :joining), state)}
      end

    {[], %{state | viewers: viewers}}
  end

  defp deliver(_viewer, _chunk, :holding, %{cache: %GopCache{gop_truncated?: true}}), do: :holding

  defp deliver(viewer, chunk, :joining, state) do
    case GopCache.burst(state.cache) do
      [] ->
        ViewerRegistry.send_chunk(state.relay_session_id, viewer, chunk)
        :joining

      # The burst ends with the buffer being handled.
      burst ->
        Enum.each(burst, &ViewerRegistry.send_chunk(state.relay_session_id, viewer, chunk(&1, state.relay_session_id)))
        if GopCache.truncated?(state.cache), do: :holding, else: :live
    end
  end

  defp deliver(viewer, chunk, _live, state) do
    ViewerRegistry.send_chunk(state.relay_session_id, viewer, chunk)
    :live
  end

  defp chunk(buffer, relay_session_id) do
    metadata = Map.get(buffer, :metadata, %{})

    %{
      relay_session_id: relay_session_id,
      media_ingest_id: Map.get(metadata, :media_ingest_id),
      sequence: Map.get(metadata, :sequence),
      pts: normalize_timestamp(buffer.pts),
      dts: normalize_timestamp(buffer.dts),
      codec: Map.get(metadata, :codec),
      payload_format: Map.get(metadata, :payload_format),
      track_id: Map.get(metadata, :track_id),
      keyframe: Map.get(metadata, :keyframe, false) == true,
      payload: buffer.payload
    }
  end

  defp normalize_timestamp(value) when is_integer(value), do: value
  defp normalize_timestamp(_value), do: nil
end
