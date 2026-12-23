defmodule ServiceRadarCoreElx.CameraRelay.RTPPacerTest do
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.Buffer
  alias Membrane.Testing
  alias ServiceRadarCoreElx.CameraRelay.RTPPacer

  # The delay bound the pacer promises: ten 5 ms intervals after a frame.
  @max_ticks 10

  test "a keyframe leaves in order and spread evenly, within the delay bound" do
    {first, state} = send_frame(new(), 1..800)
    {ticks, _state} = drain(state)

    assert first ++ List.flatten(ticks) == Enum.to_list(1..800)
    assert length(ticks) <= @max_ticks
    assert ticks |> Enum.map(&length/1) |> Enum.max() <= 80
  end

  test "a small frame leaves at once, and so does the next one after a quiet interval" do
    {sent, state} = send_frame(new(), 1..8)
    assert sent == Enum.to_list(1..8)

    {[], state} = drain(state)
    {sent, _state} = send_frame(state, 9..16)
    assert sent == Enum.to_list(9..16)
  end

  test "a frame arriving behind a keyframe waits its turn and does not stretch the bound" do
    {first, state} = send_frame(new(), 1..400)
    {second, state} = tick(state)
    {[], state} = send_frame(state, 401..440)
    {ticks, _state} = drain(state)

    assert first ++ second ++ List.flatten(ticks) == Enum.to_list(1..440)
    assert length(ticks) <= @max_ticks
  end

  test "the end of the stream delivers what is still queued" do
    packets = for payload <- 1..300, do: %Buffer{payload: <<payload::16>>}

    pipeline =
      Testing.Pipeline.start_link_supervised!(
        spec:
          :source
          |> child(%Testing.Source{output: packets, stream_format: %Membrane.RTP{}})
          |> child(:pacer, RTPPacer)
          |> child(:sink, Testing.Sink)
      )

    for packet <- packets do
      payload = packet.payload
      assert_sink_buffer(pipeline, :sink, %Buffer{payload: ^payload})
    end

    assert_end_of_stream(pipeline, :sink)
  end

  defp new do
    {[], state} = RTPPacer.handle_init(nil, nil)
    state
  end

  defp send_frame(state, packets) do
    Enum.reduce(packets, {[], state}, fn packet, {sent, state} ->
      {actions, state} = RTPPacer.handle_buffer(:input, packet, nil, state)
      {sent ++ output(actions), state}
    end)
  end

  defp tick(state) do
    {actions, state} = RTPPacer.handle_tick(:pace, nil, state)
    {output(actions), state}
  end

  # The packets of each interval, until the pacer stops its timer.
  defp drain(state, ticks \\ []) do
    case RTPPacer.handle_tick(:pace, nil, state) do
      {[stop_timer: :pace], state} -> {Enum.reverse(ticks), state}
      {actions, state} -> drain(state, [output(actions) | ticks])
    end
  end

  defp output(actions), do: for({:buffer, {:output, buffers}} <- actions, buffer <- List.wrap(buffers), do: buffer)
end
