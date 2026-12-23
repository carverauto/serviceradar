defmodule ServiceRadarCoreElx.CameraRelay.KeyframeCacheTee do
  @moduledoc """
  Push-output tee element that caches the latest H.264 parameter sets
  (SPS/PPS) and current GOP starting from the most recent IDR keyframe.

  A pad that attaches to a warm relay stream is sent the stream format and the
  cached GOP or its keyframe alone (using the same catch-up rule as a replay),
  then the live stream, so a late-joining viewer decodes a picture at once. If a
  WebRTC viewer attaches before DTLS completes and drops that burst, the
  pipeline also asks for a replay when it connects.

  Replays are bounded because a viewer asks for a keyframe
  (`Membrane.KeyframeRequestEvent`, an RTCP PLI) when it loses packets, and
  answering with megabytes makes it lose more:

    * A request is not answered while the camera's own next keyframe is at most
      `@recovery_interval` away, or when the cached GOP has a gap. Otherwise a
      pad gets one replay per `pli_cooldown_ms`.
    * A connecting viewer gets the whole GOP only when the cache has no gap and
      the GOP is small or the next keyframe may be far away. Otherwise it gets
      the keyframe alone.

  Live deltas that refer to pictures a pad never got cannot be decoded, so a pad
  that was sent an incomplete GOP is held until the next keyframe.

  The cache itself is `ServiceRadarCoreElx.CameraRelay.GopCache`, bounded by
  `max_gop_buffers` and `max_gop_bytes`.
  """

  use Membrane.Filter, flow_control_hints?: false

  alias Membrane.Buffer
  alias Membrane.KeyframeRequestEvent
  alias Membrane.Pad
  alias ServiceRadarCoreElx.CameraRelay.GopCache

  # Longer than the keyframe interval cameras normally use (1 to 2 seconds), and
  # short enough to wait for.
  @recovery_interval Membrane.Time.seconds(4)
  @default_pli_cooldown_ms 4_000
  @max_catch_up_bytes 1024 * 1024

  def_input_pad(:input,
    accepted_format: _any,
    flow_control: :auto
  )

  def_output_pad(:push_output,
    accepted_format: _any,
    availability: :on_request,
    flow_control: :push
  )

  def_options(
    max_gop_buffers: [
      spec: pos_integer(),
      default: GopCache.default_max_gop_buffers(),
      description: "Maximum number of buffers retained in the cached GOP."
    ],
    max_gop_bytes: [
      spec: pos_integer(),
      default: GopCache.default_max_gop_bytes(),
      description: "Maximum total payload bytes retained in the cached GOP."
    ],
    pli_cooldown_ms: [
      spec: non_neg_integer(),
      default: @default_pli_cooldown_ms,
      description: "Minimum interval in milliseconds between cached replays per pad."
    ]
  )

  @impl true
  def handle_init(_ctx, opts) do
    state = %{
      cache: %GopCache{max_gop_buffers: opts.max_gop_buffers, max_gop_bytes: opts.max_gop_bytes},
      pli_cooldown_ms: opts.pli_cooldown_ms,
      last_replay_ms: %{},
      held: MapSet.new(),
      stream_format: nil,
      end_of_stream?: false
    }

    {[], state}
  end

  @impl true
  def handle_pad_added(Pad.ref(:push_output, _id) = pad, %{playback: :playing}, state) do
    eos = if state.end_of_stream?, do: [end_of_stream: pad], else: []

    if state.stream_format do
      {burst, state} = send_initial_burst(pad, state)
      {[{:stream_format, {pad, state.stream_format}} | burst] ++ eos, state}
    else
      {eos, state}
    end
  end

  def handle_pad_added(Pad.ref(:push_output, _id), _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_pad_removed(Pad.ref(:push_output, _id) = pad, _ctx, state) do
    {[], %{state | last_replay_ms: Map.delete(state.last_replay_ms, pad), held: MapSet.delete(state.held, pad)}}
  end

  @impl true
  def handle_stream_format(:input, stream_format, ctx, state) do
    actions = Enum.map(output_pads(ctx), &{:stream_format, {&1, stream_format}})
    {actions, %{state | stream_format: stream_format}}
  end

  @impl true
  def handle_buffer(:input, %Buffer{} = buffer, ctx, state) do
    cache = GopCache.put(state.cache, buffer)
    new_gop? = cache.gop_id != state.cache.gop_id

    actions =
      Enum.flat_map(output_pads(ctx), fn pad ->
        cond do
          pad not in state.held -> [buffer: {pad, buffer}]
          new_gop? -> resume(pad, cache, buffer)
          true -> []
        end
      end)

    {actions, %{state | cache: cache, held: if(new_gop?, do: MapSet.new(), else: state.held)}}
  end

  @impl true
  def handle_event(:input, event, ctx, state) do
    actions = Enum.map(output_pads(ctx), &{:event, {&1, event}})
    {actions, state}
  end

  def handle_event(
        Pad.ref(:push_output, _id) = pad,
        %KeyframeRequestEvent{} = event,
        %{playback: :playing},
        %{end_of_stream?: false} = state
      ) do
    cond do
      GopCache.empty?(state.cache) -> {[event: {:input, event}], state}
      GopCache.truncated?(state.cache) or keyframe_due_soon?(state.cache) -> {[], state}
      true -> replay(pad, state)
    end
  end

  def handle_event(Pad.ref(:push_output, _id), event, _ctx, state) do
    {[event: {:input, event}], state}
  end

  @impl true
  def handle_parent_notification(
        {:replay_keyframe, Pad.ref(:push_output, _id) = pad},
        %{playback: :playing} = ctx,
        %{end_of_stream?: false} = state
      ) do
    if Map.has_key?(ctx.pads, pad) and not GopCache.empty?(state.cache),
      do: replay(pad, state),
      else: {[], state}
  end

  def handle_parent_notification({:replay_keyframe, _pad}, _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_end_of_stream(:input, ctx, state) do
    actions = Enum.map(output_pads(ctx), &{:end_of_stream, &1})
    {actions, %{state | end_of_stream?: true}}
  end

  defp replay(pad, state) do
    now_ms = System.monotonic_time(:millisecond)

    if replay_allowed?(state, pad, now_ms) do
      send_initial_burst(pad, replayed(state, pad, now_ms))
    else
      {[], state}
    end
  end

  defp send_initial_burst(pad, %{cache: cache} = state) do
    if catch_up?(cache) do
      send_burst(pad, GopCache.burst(cache), true, state)
    else
      send_burst(pad, GopCache.keyframe(cache), false, state)
    end
  end

  defp replayed(state, pad, now_ms), do: %{state | last_replay_ms: Map.put(state.last_replay_ms, pad, now_ms)}

  defp replay_allowed?(state, pad, now_ms) do
    case Map.fetch(state.last_replay_ms, pad) do
      :error -> true
      {:ok, last_ms} -> now_ms - last_ms >= state.pli_cooldown_ms
    end
  end

  defp catch_up?(cache) do
    not GopCache.truncated?(cache) and
      (cache.gop_count == cache.idr_count or cache.gop_bytes <= @max_catch_up_bytes or not keyframe_due_soon?(cache))
  end

  defp keyframe_due_soon?(cache) do
    interval = GopCache.keyframe_interval(cache)
    interval != nil and interval <= @recovery_interval
  end

  # `complete?` says whether the next live buffer follows the burst without a gap.
  defp send_burst(pad, burst, complete?, state) do
    held = if burst == [] or complete?, do: MapSet.delete(state.held, pad), else: MapSet.put(state.held, pad)
    {Enum.map(burst, &{:buffer, {pad, &1}}), %{state | held: held}}
  end

  # The parameter sets may have passed while the pad was held, so it gets the
  # cached start of the new GOP. A keyframe too large to cache is sent as it is.
  defp resume(pad, cache, buffer) do
    case GopCache.burst(cache) do
      [] -> [buffer: {pad, buffer}]
      burst -> Enum.map(burst, &{:buffer, {pad, &1}})
    end
  end

  defp output_pads(ctx) do
    for {pad_ref, %{direction: :output}} <- ctx.pads, do: pad_ref
  end
end
