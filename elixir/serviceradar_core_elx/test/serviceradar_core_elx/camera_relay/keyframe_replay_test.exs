defmodule ServiceRadarCoreElx.CameraRelay.KeyframeReplayTest do
  @moduledoc """
  What a viewer is sent beyond the live stream. Each case calls the tee's
  callbacks, so what one request triggers is exact and no test waits.
  """

  use ExUnit.Case, async: true

  alias Membrane.Buffer
  alias Membrane.KeyframeRequestEvent
  alias Membrane.Pad
  alias ServiceRadarCoreElx.CameraRelay.KeyframeCacheTee

  require Pad

  @megabyte 1024 * 1024

  describe "a viewer that lost packets and asks for a keyframe" do
    test "gets nothing extra when the camera sends one every two seconds" do
      tee = play(new(), [idr(0), p(1), idr(2), p(3)])

      {sent, tee} = request(tee)
      assert sent == []

      {sent, _tee} = live(tee, [p(3.5)])
      assert sent == [p(3.5)]
    end

    test "gets the picture again when the next keyframe may be far away" do
      {sent, _tee} = new() |> play([idr(0), p(1), idr(30), p(31)]) |> request()
      assert sent == [idr(30), p(31)]
    end

    test "gets it once per cooldown, however often it asks" do
      tee = play(new(pli_cooldown_ms: 3_600_000), [idr(0), idr(30), p(31)])

      {sent, tee} = request(tee)
      assert sent == [idr(30), p(31)]

      {sent, _tee} = request(tee)
      assert sent == []
    end

    test "gets it again after the cooldown" do
      tee = play(new(pli_cooldown_ms: 0), [idr(0), idr(30), p(31)])

      {_sent, tee} = request(tee)
      {sent, _tee} = request(tee)
      assert sent == [idr(30), p(31)]
    end

    test "gets nothing from a cache with a gap, which would only make it ask again" do
      tee = play(new(max_gop_buffers: 2), [idr(0), idr(30), p(31), p(32), p(33)])

      {sent, tee} = request(tee)
      assert sent == []

      {sent, _tee} = live(tee, [p(34)])
      assert sent == [p(34)]
    end
  end

  describe "a viewer that connects" do
    test "gets the pictures so far and then the live ones" do
      {sent, tee} = new() |> play([idr(0), idr(2), p(3)]) |> connect()
      assert sent == [idr(2), p(3)]

      {sent, _tee} = live(tee, [p(3.5)])
      assert sent == [p(3.5)]
    end

    test "gets only the keyframe of a heavy stream, then waits for the next one" do
      {sent, tee} = new() |> play([idr(0), idr(2), p(2.5, @megabyte), p(3)]) |> connect()
      assert sent == [idr(2)]

      {sent, _tee} = live(tee, [p(3.5), idr(4), p(4.5)])
      assert sent == [idr(4), p(4.5)]
    end

    test "is not sent live pictures that follow a gap in the cache" do
      {sent, tee} = [max_gop_buffers: 2] |> new() |> play([idr(0), p(1), p(2), p(3)]) |> connect()
      assert sent == [idr(0)]

      {sent, _tee} = live(tee, [p(4), idr(5), p(6)])
      assert sent == [idr(5), p(6)]
    end

    test "gets only the keyframe of a truncated stream without timestamps" do
      untimed = for buffer <- [idr(0), p(1), p(2), p(3)], do: %{buffer | pts: nil, dts: nil}
      {sent, _tee} = [max_gop_buffers: 2] |> new() |> play(untimed) |> connect()
      assert sent == [hd(untimed)]
    end

    test "gets only the keyframe when its pad attaches to a heavy stream, then waits for the next one" do
      {sent, tee} = new() |> play([idr(0), idr(2), p(2.5, @megabyte), p(3)]) |> attach()
      assert sent == [idr(2)]

      {sent, _tee} = live(tee, [p(3.5), idr(4), p(4.5)])
      assert sent == [idr(4), p(4.5)]
    end

    test "is not held after its pad attaches to a large keyframe that is the whole GOP" do
      {sent, tee} = new() |> play([idr(0), idr(2, 2 * @megabyte)]) |> attach()
      assert sent == [idr(2, 2 * @megabyte)]

      {sent, _tee} = live(tee, [p(2.5)])
      assert sent == [p(2.5)]
    end

    test "gets only the keyframe when its pad attaches to a truncated stream, then waits for the next one" do
      {sent, tee} = [max_gop_buffers: 2] |> new() |> play([idr(0), p(1), p(2), p(3)]) |> attach()
      assert sent == [idr(0)]

      {sent, _tee} = live(tee, [p(4), idr(5), p(6)])
      assert sent == [idr(5), p(6)]
    end

    test "gets the parameter sets that passed while it waited" do
      {_sent, tee} = [max_gop_buffers: 2] |> new() |> play([idr(0), p(1), p(2), p(3)]) |> connect()

      {sent, _tee} = live(tee, [nal(0x67, 5), nal(0x68, 5), idr(5)])
      assert for(%Buffer{payload: <<1::32, header, _::binary>>} <- sent, do: header) == [0x67, 0x68, 0x65]
    end
  end

  defp new(opts \\ []) do
    {[], tee} = KeyframeCacheTee.handle_init(%{}, struct(KeyframeCacheTee, opts))
    {[], tee} = KeyframeCacheTee.handle_stream_format(:input, :h264, %{pads: %{}}, tee)
    tee
  end

  defp play(tee, buffers) do
    {_sent, tee} = live(tee, buffers)
    tee
  end

  defp live(tee, buffers) do
    Enum.flat_map_reduce(buffers, tee, fn buffer, tee ->
      :input |> KeyframeCacheTee.handle_buffer(buffer, ctx(), tee) |> sent()
    end)
  end

  defp request(tee), do: viewer() |> KeyframeCacheTee.handle_event(%KeyframeRequestEvent{}, ctx(), tee) |> sent()

  defp connect(tee), do: {:replay_keyframe, viewer()} |> KeyframeCacheTee.handle_parent_notification(ctx(), tee) |> sent()

  defp attach(tee), do: viewer() |> KeyframeCacheTee.handle_pad_added(ctx(), tee) |> sent()

  defp sent({actions, tee}) do
    buffers = for {:buffer, {_pad, buffer}} <- actions, do: buffer
    {buffers, tee}
  end

  defp ctx, do: %{playback: :playing, pads: %{viewer() => %{direction: :output}}}
  defp viewer, do: Pad.ref(:push_output, :viewer)

  defp idr(seconds, bytes \\ 4), do: nal(0x65, seconds, bytes)
  defp p(seconds, bytes \\ 4), do: nal(0x41, seconds, bytes)

  defp nal(header, seconds, bytes \\ 4) do
    pts = round(seconds * Membrane.Time.second())
    %Buffer{payload: <<1::32, header, 0::size(bytes)-unit(8)>>, pts: pts, dts: pts, metadata: %{payload_format: "nalu"}}
  end
end
