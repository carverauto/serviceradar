defmodule ServiceRadarCoreElx.CameraRelay.WebRTCResendHistoryTest do
  @moduledoc """
  The pinned ex_webrtc must be able to resend a long burst of lost packets. The Hex
  release remembers 200, which a 20 Mbit/s camera sends in a tenth of a second, and
  records its own retransmissions in that history.
  """

  use ExUnit.Case, async: true

  alias ExRTCP.Packet.TransportFeedback.NACK
  alias ExSDP.Attribute.Extmap
  alias ExWebRTC.MediaStreamTrack
  alias ExWebRTC.RTPCodecParameters
  alias ExWebRTC.RTPSender

  @ssrc 354_947
  @rtx_ssrc 123_455

  @vp8 %RTPCodecParameters{payload_type: 96, mime_type: "video/VP8", clock_rate: 90_000}

  @rtx %RTPCodecParameters{
    payload_type: 124,
    mime_type: "video/rtx",
    clock_rate: 90_000,
    sdp_fmtp_line: %ExSDP.Attribute.FMTP{pt: 124, apt: 96}
  }

  @rtp_hdr_exts [%Extmap{id: 1, uri: "urn:ietf:params:rtp-hdrext:sdes:mid"}]

  test "resends every packet of a 1500 packet burst reported in several NACKs" do
    sender =
      :video
      |> MediaStreamTrack.new()
      |> RTPSender.new(@ssrc, @rtx_ssrc, [:outbound_rtx])
      |> RTPSender.update("1", [@vp8, @rtx], @rtp_hdr_exts)

    lost = Enum.to_list(1000..2499)
    packet = ExRTP.Packet.new(<<1, 2, 3, 4>>, ssrc: @ssrc)

    sender =
      Enum.reduce(lost, sender, fn sequence_number, sender ->
        {_data, sender} = RTPSender.send_packet(sender, %{packet | sequence_number: sequence_number}, false)
        sender
      end)

    [first | _] = chunks = Enum.chunk_every(lost, 500)

    # The retransmissions answering one NACK are sent before the next NACK arrives. By the
    # last NACK they would have overwritten the first chunk from any starting sequence number.
    {resent, _sender} =
      Enum.flat_map_reduce(chunks ++ [first], sender, fn sequence_numbers, sender ->
        {packets, sender} = RTPSender.receive_nack(sender, NACK.from_sequence_numbers(2, @ssrc, sequence_numbers))

        sender =
          Enum.reduce(packets, sender, fn packet, sender ->
            {_data, sender} = RTPSender.send_packet(sender, packet, true)
            sender
          end)

        {packets, sender}
      end)

    # RFC 4588: a retransmission carries the original sequence number, then the original payload.
    assert Enum.map(resent, & &1.payload) == Enum.map(lost ++ first, &<<&1::16, 1, 2, 3, 4>>)
  end
end
