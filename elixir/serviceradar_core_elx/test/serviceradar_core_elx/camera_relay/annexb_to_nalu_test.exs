defmodule ServiceRadarCoreElx.CameraRelay.AnnexBToNALUTest do
  # The WebRTC viewer branch feeds this element into Membrane's H264 RTP
  # payloader. The payloader needs `metadata.h264` to set the RTP marker, and
  # the WebRTC sink turns `pts` into the RTP timestamp as Membrane.Time.
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.Buffer
  alias Membrane.RTP.H264.Payloader
  alias Membrane.Testing
  alias ServiceRadarCoreElx.CameraRelay.AnnexBToNALU

  # One relay chunk per access unit, timestamps in the 90 kHz RTP clock.
  @idr_access_unit <<0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1E>> <>
                     <<0, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80>> <>
                     <<0, 0, 0, 1, 0x65>> <> :binary.copy(<<0x88>>, 2_000)
  @slice_access_unit <<0, 0, 0, 1, 0x41>> <> :binary.copy(<<0x9A>>, 300)

  test "relay chunks payload as RTP marked at each access unit end, timed in Membrane.Time" do
    chunks = [
      %Buffer{payload: @idr_access_unit, pts: 900_000, dts: 900_000, metadata: %{keyframe: true}},
      %Buffer{payload: @slice_access_unit, pts: 906_000, dts: 906_000, metadata: %{keyframe: false}}
    ]

    pipeline =
      Testing.Pipeline.start_link_supervised!(
        spec:
          :source
          |> child(%Testing.Source{output: chunks})
          |> child(:nalu, AnnexBToNALU)
          |> child(:payloader, Payloader)
          |> child(:sink, Testing.Sink)
      )

    assert_end_of_stream(pipeline, :sink)
    packets = collect_sink_buffers(pipeline)

    by_access_unit = Enum.chunk_by(packets, & &1.pts)

    assert Enum.map(by_access_unit, &hd(&1).pts) == [
             Membrane.Time.seconds(10),
             Membrane.Time.seconds(10) + div(Membrane.Time.second(), 15)
           ]

    for access_unit <- by_access_unit do
      markers = Enum.map(access_unit, & &1.metadata.rtp.marker)
      assert List.last(markers)
      refute Enum.any?(Enum.drop(markers, -1))
    end
  end

  test "splits mixed 3-byte and 4-byte Annex B start codes without leaking trailing zero bytes" do
    sps = <<0x67, 0x42, 0xC0, 0x1E>>
    pps = <<0x68, 0xCE, 0x3C, 0x80>>
    idr = <<0x65, 0x88, 0x84, 0x21>>

    mixed =
      <<0, 0, 0, 1>> <>
        sps <>
        <<0, 0, 1>> <>
        pps <>
        <<0, 0, 0, 1>> <>
        idr

    chunks = [
      %Buffer{payload: mixed, pts: 90_000, dts: 90_000, metadata: %{keyframe: true}}
    ]

    pipeline =
      Testing.Pipeline.start_link_supervised!(
        spec:
          :source
          |> child(%Testing.Source{output: chunks})
          |> child(:nalu, AnnexBToNALU)
          |> child(:sink, Testing.Sink)
      )

    assert_end_of_stream(pipeline, :sink)
    nalus = collect_sink_buffers(pipeline)

    assert Enum.map(nalus, & &1.payload) == [
             <<0, 0, 0, 1>> <> sps,
             <<0, 0, 0, 1>> <> pps,
             <<0, 0, 0, 1>> <> idr
           ]

    assert Enum.map(nalus, & &1.metadata.h264.end_access_unit) == [false, false, true]
  end

  test "handles leading 3-byte start codes, emulation bytes, and empty or consecutive start codes" do
    sps = <<0x67, 0x42, 0xC0, 0x1E, 0x00, 0x01, 0xAA>>
    pps = <<0x68, 0xCE, 0x00, 0x00, 0x03, 0x01, 0x80>>
    idr = <<0x65, 0x88, 0x84, 0x21>> <> :binary.copy(<<0x5A>>, 32_768)

    leading_three_byte =
      <<0, 0, 1>> <>
        sps <>
        <<0, 0, 0, 1>> <>
        pps <>
        <<0, 0, 1>> <>
        idr

    consecutive_and_trailing =
      <<0, 0, 1, 0, 0, 1, 0, 0, 0, 1>> <>
        <<0x41, 0x9A, 0x00, 0x01, 0x02>> <>
        <<0, 0, 1>>

    chunks = [
      %Buffer{payload: <<>>, pts: 90_000, dts: 90_000, metadata: %{keyframe: false}},
      %Buffer{payload: <<0, 0, 0, 1>>, pts: 93_000, dts: 93_000, metadata: %{keyframe: false}},
      %Buffer{payload: leading_three_byte, pts: 96_000, dts: 96_000, metadata: %{keyframe: true}},
      %Buffer{payload: consecutive_and_trailing, pts: 99_000, dts: 99_000, metadata: %{keyframe: false}}
    ]

    pipeline =
      Testing.Pipeline.start_link_supervised!(
        spec:
          :source
          |> child(%Testing.Source{output: chunks})
          |> child(:nalu, AnnexBToNALU)
          |> child(:sink, Testing.Sink)
      )

    assert_end_of_stream(pipeline, :sink)
    nalus = collect_sink_buffers(pipeline)

    assert Enum.map(nalus, & &1.payload) == [
             <<0, 0, 0, 1>> <> sps,
             <<0, 0, 0, 1>> <> pps,
             <<0, 0, 0, 1>> <> idr,
             <<0, 0, 0, 1, 0x41, 0x9A, 0x00, 0x01, 0x02>>
           ]

    assert Enum.map(nalus, & &1.metadata.h264.end_access_unit) == [false, false, true, true]
  end

  test "payloads mixed 3-byte and 4-byte Annex B access units into marked RTP packets" do
    sps = <<0x67, 0x42, 0xC0, 0x1E>>
    pps = <<0x68, 0xCE, 0x3C, 0x80>>
    idr = <<0x65, 0x88, 0x84, 0x21>> <> :binary.copy(<<0x5A>>, 32_768)
    slice = <<0x41, 0x9A, 0x00, 0x01, 0x02>>

    chunks = [
      %Buffer{
        payload: <<0, 0, 1>> <> sps <> <<0, 0, 0, 1>> <> pps <> <<0, 0, 1>> <> idr,
        pts: 96_000,
        dts: 96_000,
        metadata: %{keyframe: true}
      },
      %Buffer{
        payload: <<0, 0, 1>> <> slice,
        pts: 99_000,
        dts: 99_000,
        metadata: %{keyframe: false}
      }
    ]

    pipeline =
      Testing.Pipeline.start_link_supervised!(
        spec:
          :source
          |> child(%Testing.Source{output: chunks})
          |> child(:nalu, AnnexBToNALU)
          |> child(:payloader, Payloader)
          |> child(:sink, Testing.Sink)
      )

    assert_end_of_stream(pipeline, :sink)
    packets = collect_sink_buffers(pipeline)
    by_access_unit = Enum.chunk_by(packets, & &1.pts)

    assert length(by_access_unit) == 2
    assert length(hd(by_access_unit)) > 1

    for access_unit <- by_access_unit do
      markers = Enum.map(access_unit, & &1.metadata.rtp.marker)
      assert List.last(markers)
      refute Enum.any?(Enum.drop(markers, -1))
    end
  end

  defp collect_sink_buffers(pipeline, acc \\ []) do
    receive do
      {Testing.Pipeline, ^pipeline, {:handle_child_notification, {{:buffer, buffer}, :sink}}} ->
        collect_sink_buffers(pipeline, [buffer | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
