defmodule ServiceRadarCoreElx.CameraRelay.KeyframeCacheTee do
  @moduledoc """
  Push-output tee element that caches the latest H.264 parameter sets
  (SPS/PPS) and current GOP starting from the most recent IDR keyframe.

  When a dynamic output pad attaches to a warm relay stream, the element
  immediately emits the stream format followed by the cached
  `SPS + PPS + IDR` (and subsequent buffered GOP frames) on only the newly
  attached pad before resuming normal live forwarding. When a downstream
  consumer (such as `Membrane.WebRTC.Sink` after DTLS/SRTP setup completes)
  sends an upstream `%Membrane.KeyframeRequestEvent{}` (RTCP PLI), the element
  replays the cached `SPS + PPS + IDR` and current GOP onto only that
  requesting pad, rate-limited per pad by `pli_cooldown_ms`. This lets
  late-joining WebRTC viewers decode their first frame immediately instead of
  waiting for the camera's next natural IDR interval.

  The cache itself is `ServiceRadarCoreElx.CameraRelay.GopCache`, bounded by
  `max_gop_buffers` and `max_gop_bytes`.
  """

  use Membrane.Filter, flow_control_hints?: false

  alias Membrane.Buffer
  alias Membrane.KeyframeRequestEvent
  alias Membrane.Pad
  alias ServiceRadarCoreElx.CameraRelay.GopCache

  @default_pli_cooldown_ms 250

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
      description:
        "Minimum interval in milliseconds between cached GOP replays triggered by KeyframeRequestEvent per pad."
    ]
  )

  @impl true
  def handle_init(_ctx, opts) do
    state = %{
      cache: %GopCache{max_gop_buffers: opts.max_gop_buffers, max_gop_bytes: opts.max_gop_bytes},
      pli_cooldown_ms: opts.pli_cooldown_ms,
      last_pli_replay_ms: %{},
      stream_format: nil,
      end_of_stream?: false
    }

    {[], state}
  end

  @impl true
  def handle_pad_added(Pad.ref(:push_output, _id) = pad, %{playback: :playing}, state) do
    actions =
      case state.stream_format do
        nil ->
          if state.end_of_stream?, do: [end_of_stream: pad], else: []

        stream_format ->
          burst = Enum.map(GopCache.burst(state.cache), &{:buffer, {pad, &1}})
          eos = if state.end_of_stream?, do: [end_of_stream: pad], else: []
          [{:stream_format, {pad, stream_format}} | burst] ++ eos
      end

    {actions, state}
  end

  def handle_pad_added(Pad.ref(:push_output, _id), _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_pad_removed(Pad.ref(:push_output, _id) = pad, _ctx, state) do
    {[], %{state | last_pli_replay_ms: Map.delete(state.last_pli_replay_ms, pad)}}
  end

  @impl true
  def handle_stream_format(:input, stream_format, ctx, state) do
    actions = Enum.map(output_pads(ctx), &{:stream_format, {&1, stream_format}})
    {actions, %{state | stream_format: stream_format}}
  end

  @impl true
  def handle_buffer(:input, %Buffer{} = buffer, ctx, state) do
    next_state = %{state | cache: GopCache.put(state.cache, buffer)}
    actions = Enum.map(output_pads(ctx), &{:buffer, {&1, buffer}})
    {actions, next_state}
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
    case GopCache.burst(state.cache) do
      [] ->
        {[event: {:input, event}], state}

      burst ->
        replay_burst(pad, burst, state)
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
    if Map.has_key?(ctx.pads, pad) do
      case GopCache.burst(state.cache) do
        [] -> {[], state}
        burst -> replay_burst(pad, burst, state)
      end
    else
      {[], state}
    end
  end

  def handle_parent_notification({:replay_keyframe, _pad}, _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_end_of_stream(:input, ctx, state) do
    actions = Enum.map(output_pads(ctx), &{:end_of_stream, &1})
    {actions, %{state | end_of_stream?: true}}
  end

  defp replay_burst(pad, burst, state) do
    now_ms = System.monotonic_time(:millisecond)

    if pli_replay_allowed?(state, pad, now_ms) do
      actions = Enum.map(burst, &{:buffer, {pad, &1}})
      next_state = %{state | last_pli_replay_ms: Map.put(state.last_pli_replay_ms, pad, now_ms)}
      {actions, next_state}
    else
      {[], state}
    end
  end

  defp pli_replay_allowed?(state, pad, now_ms) do
    case Map.fetch(state.last_pli_replay_ms, pad) do
      :error -> true
      {:ok, last_ms} -> now_ms - last_ms >= state.pli_cooldown_ms
    end
  end

  defp output_pads(ctx) do
    for {pad_ref, %{direction: :output}} <- ctx.pads, do: pad_ref
  end
end
