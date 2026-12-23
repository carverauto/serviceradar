defmodule ServiceRadarCoreElx.CameraRelay.RTPPacerTest.OpenRTP do
  @moduledoc """
  Pushes RTP only when told, and does not end the stream. Ending it would flush
  the pacer's queue in the same breath and hide whether the timer ever fired.
  """

  use Membrane.Source

  def_output_pad(:output, flow_control: :push, accepted_format: Membrane.RTP)

  @impl true
  def handle_init(_ctx, _opts), do: {[], %{queued: [], format_sent?: false, eos?: false}}

  @impl true
  def handle_playing(_ctx, state), do: flush(state)

  @impl true
  def handle_parent_notification({:packets, payloads}, ctx, state) do
    state = %{state | queued: state.queued ++ payloads}
    if ctx.playback == :playing, do: flush(state), else: {[], state}
  end

  def handle_parent_notification(:end_of_stream, ctx, state) do
    state = %{state | eos?: true}
    if ctx.playback == :playing, do: flush(state), else: {[], state}
  end

  defp flush(state) do
    buffers = Enum.map(state.queued, &%Membrane.Buffer{payload: &1})
    buffer_actions = if buffers == [], do: [], else: [buffer: {:output, buffers}]
    {format, state} = ensure_format(state)
    eos = if state.eos?, do: [end_of_stream: :output], else: []
    {format ++ buffer_actions ++ eos, %{state | queued: []}}
  end

  defp ensure_format(%{format_sent?: true} = state), do: {[], state}

  defp ensure_format(state) do
    {[stream_format: {:output, %Membrane.RTP{}}], %{state | format_sent?: true}}
  end
end

defmodule ServiceRadarCoreElx.CameraRelay.RTPPacerTest.StampSink do
  @moduledoc """
  Stamps each buffer in the sink process. The test process's mailbox can lag
  and make a burst look paced.
  """

  use Membrane.Sink

  # The pacer's output pad is :auto. A :push input cannot link to it.
  def_input_pad(:input, flow_control: :auto, accepted_format: Membrane.RTP)

  def_options(owner: [spec: pid()])

  @impl true
  def handle_init(_ctx, opts), do: {[], %{owner: opts.owner}}

  @impl true
  def handle_stream_format(:input, _format, _ctx, state), do: {[], state}

  @impl true
  def handle_buffer(:input, %Membrane.Buffer{payload: payload}, _ctx, state) do
    send(state.owner, {:paced, payload, System.monotonic_time(:microsecond)})
    {[], state}
  end

  @impl true
  def handle_end_of_stream(:input, _ctx, state) do
    send(state.owner, :paced_eos)
    {[], state}
  end
end

defmodule ServiceRadarCoreElx.CameraRelay.RTPPacerTest do
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.Buffer
  alias Membrane.H264
  alias Membrane.RTP.H264.Payloader
  alias Membrane.Testing
  alias ServiceRadarCoreElx.CameraRelay.RTPPacer
  alias ServiceRadarCoreElx.CameraRelay.RTPPacerTest.OpenRTP
  alias ServiceRadarCoreElx.CameraRelay.RTPPacerTest.StampSink
  alias ServiceRadarCoreElx.CameraRelay.WebRTCViewerBin

  require Membrane.Pad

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

  # The callback tests above call the element directly, so a timer that was never
  # started would still pass. These drive the running filter: an open stream
  # (no end-of-stream) can only emit the tail when Membrane fires the 5 ms timer.
  test "an open keyframe leaves in order, across several real timer gaps" do
    stamps = push_open(800)
    assert_order(stamps, 800)
    assert_spread(stamps, 800)
  end

  test "eight packets leave in one burst, and the next eight do too once the timer has gone quiet" do
    pipeline = open_pipeline()
    first = push_and_collect(pipeline, 1..8)
    assert_order(first, 1..8)
    # One 5 ms tick would already separate a paced packet. A single scheduling
    # gap inside the sink can exceed 3 ms without being a timer tick.
    assert span_us(first) < 15_000
    report("burst-1", first)

    Process.sleep(100)

    second = push_and_collect(pipeline, 9..16)
    assert_order(second, 9..16)
    assert span_us(second) < 15_000
    report("burst-2", second)
  end

  test "ending the stream flushes a queued keyframe in one burst" do
    pipeline = open_pipeline()
    notify_packets(pipeline, 1..300)
    Testing.Pipeline.notify_child(pipeline, :source, :end_of_stream)
    stamps = collect(300)

    assert_order(stamps, 1..300)
    assert wide_gaps(stamps) <= 1
    assert_receive :paced_eos, 5_000
    report("eos-flush", stamps)
  end

  # Ten intervals of the 5 ms timer is the whole delay budget. A rate stuck at
  # the 8-packet burst would take hundreds of those gaps to clear 2 000 packets.
  test "a two-thousand packet frame still clears in a handful of timer gaps" do
    stamps = push_open(2_000)
    assert_order(stamps, 2_000)
    assert_spread(stamps, 2_000)
  end

  # The viewer bin has no hook in the sink library, so it repeats the H264
  # payloader spec itself. This is the action that spec returns.
  test "an H264 stream format on the viewer connector places the pacer after the payloader" do
    pad_ref = Membrane.Pad.ref(:input, :video)

    {actions, _state} =
      WebRTCViewerBin.handle_child_notification(
        {:stream_format, :output, %H264{alignment: :nalu}},
        {:connector, pad_ref},
        %{children: %{}},
        %{}
      )

    assert [{:spec, {_spec, opts}}] = actions
    assert opts[:group] == :webrtc_viewer_internal
    assert opts[:crash_group_mode] == :temporary
    assert RTPPacer in spec_modules(actions)

    assert %Payloader{max_payload_size: 1000} =
             Enum.find(spec_terms(actions), &match?(%Payloader{}, &1))
  end

  test "a frame that arrives while a keyframe is still queued leaves behind it, in order" do
    pipeline = open_pipeline()
    notify_packets(pipeline, 1..400)
    head = collect(50)
    notify_packets(pipeline, 401..440)
    tail = collect(390)
    stamps = head ++ tail

    assert_order(stamps, 1..440)
    assert_spread(stamps, 440)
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

  defp push_open(count) do
    pipeline = open_pipeline()
    push_and_collect(pipeline, 1..count)
  end

  defp open_pipeline do
    Testing.Pipeline.start_link_supervised!(
      spec:
        :source
        |> child(OpenRTP)
        |> child(:pacer, RTPPacer)
        |> child(:sink, %StampSink{owner: self()})
    )
  end

  defp push_and_collect(pipeline, range) do
    notify_packets(pipeline, range)
    collect(Enum.count(range))
  end

  defp notify_packets(pipeline, range) do
    payloads = for i <- range, do: <<i::32>>
    Testing.Pipeline.notify_child(pipeline, :source, {:packets, payloads})
  end

  defp collect(count) do
    Enum.map(1..count, fn i ->
      receive do
        {:paced, payload, at} -> {payload, at}
      after
        5_000 -> flunk("timed out waiting for paced packet #{i} of #{count}")
      end
    end)
  end

  defp assert_order(stamps, count) when is_integer(count), do: assert_order(stamps, 1..count)

  defp assert_order(stamps, range) do
    expected = for i <- range, do: <<i::32>>
    assert Enum.map(stamps, &elem(&1, 0)) == expected
  end

  # A back-to-back dump has no multi-millisecond gaps. The pacer's timer opens
  # about one gap per 5 ms tick, and the delay bound is ten ticks at any size.
  defp assert_spread(stamps, count) do
    wide = wide_gaps(stamps)
    span = span_us(stamps)
    IO.puts("pacer spread count=#{count} wide_gaps=#{wide} span_us=#{span}")

    assert wide in 4..20,
           "#{count} packets produced #{wide} gaps of at least 3 ms over #{span} µs; the 5 ms timer should open a handful, not zero and not one per 8 packets"

    assert span < 2_000_000, "frame of #{count} took #{span} µs; the queue should have drained"
  end

  defp wide_gaps(stamps) do
    stamps
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.count(fn [{_, a}, {_, b}] -> b - a >= 3_000 end)
  end

  defp spec_modules(term), do: term |> spec_terms() |> Enum.filter(&is_atom/1)

  defp spec_terms(term) when is_atom(term) or is_number(term) or is_binary(term) or is_function(term), do: [term]
  defp spec_terms(%_{} = struct), do: [struct | spec_terms(Map.from_struct(struct))]
  defp spec_terms(map) when is_map(map), do: Enum.flat_map(map, fn {k, v} -> spec_terms(k) ++ spec_terms(v) end)
  defp spec_terms(list) when is_list(list), do: Enum.flat_map(list, &spec_terms/1)
  defp spec_terms(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> spec_terms()
  defp spec_terms(_other), do: []

  defp report(label, stamps) do
    IO.puts("pacer #{label} count=#{length(stamps)} wide_gaps=#{wide_gaps(stamps)} span_us=#{span_us(stamps)}")
  end

  defp span_us([{_, first} | _] = stamps) do
    {_, last} = List.last(stamps)
    last - first
  end
end
