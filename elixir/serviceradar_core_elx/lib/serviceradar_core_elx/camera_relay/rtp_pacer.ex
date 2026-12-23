defmodule ServiceRadarCoreElx.CameraRelay.RTPPacer do
  @moduledoc """
  Spreads a frame's RTP packets over a few milliseconds instead of sending them
  all at once.

  A keyframe is hundreds of packets. Sent back to back they overflow a socket
  buffer on the way to the browser, usually the TURN server's, which then drops
  packets of every camera it relays at that moment.

  A frame of up to `@burst` packets leaves at once, so small frames gain no
  delay. The rest leave every `@interval`, at a rate that empties the queue
  within `@max_ticks` intervals of the newest packet, so the added delay is
  bounded at any bitrate.
  """

  use Membrane.Filter

  @interval Membrane.Time.milliseconds(5)
  @max_ticks 10
  @burst 8

  def_input_pad(:input, accepted_format: Membrane.RTP)
  def_output_pad(:output, accepted_format: Membrane.RTP)

  @impl true
  def handle_init(_ctx, _opts),
    do: {[], %{queue: :queue.new(), size: 0, per_tick: @burst, budget: @burst, pacing?: false}}

  @impl true
  def handle_buffer(:input, buffer, _ctx, %{budget: budget, size: 0} = state) when budget > 0 do
    {timer, state} = start_pacing(state)
    {[buffer: {:output, buffer}] ++ timer, %{state | budget: budget - 1}}
  end

  def handle_buffer(:input, buffer, _ctx, state) do
    size = state.size + 1
    per_tick = max(state.per_tick, ceil(size / @max_ticks))
    {[], %{state | queue: :queue.in(buffer, state.queue), size: size, per_tick: per_tick}}
  end

  # A tick with nothing queued ends the pacing: the next frame may burst again.
  @impl true
  def handle_tick(:pace, _ctx, %{size: 0} = state) do
    {[stop_timer: :pace], %{state | pacing?: false, per_tick: @burst, budget: @burst}}
  end

  def handle_tick(:pace, _ctx, state) do
    count = min(state.per_tick, state.size)
    {due, queue} = :queue.split(count, state.queue)
    {[buffer: {:output, :queue.to_list(due)}], %{state | queue: queue, size: state.size - count, budget: 0}}
  end

  @impl true
  def handle_end_of_stream(:input, _ctx, state) do
    rest = if state.size > 0, do: [buffer: {:output, :queue.to_list(state.queue)}], else: []
    timer = if state.pacing?, do: [stop_timer: :pace], else: []

    {rest ++ timer ++ [end_of_stream: :output], %{state | queue: :queue.new(), size: 0, pacing?: false}}
  end

  defp start_pacing(%{pacing?: true} = state), do: {[], state}
  defp start_pacing(state), do: {[start_timer: {:pace, @interval}], %{state | pacing?: true}}
end
