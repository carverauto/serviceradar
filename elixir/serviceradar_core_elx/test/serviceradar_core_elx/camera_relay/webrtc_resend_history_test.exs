defmodule ServiceRadarCoreElx.CameraRelay.WebRTCResendHistoryTest do
  @moduledoc """
  The pinned ex_webrtc must be able to resend a long burst of lost packets. The Hex
  release remembers 200, which a 20 Mbit/s camera sends in a tenth of a second.
  """

  use ExUnit.Case, async: true

  alias ExRTCP.Packet.TransportFeedback.NACK
  alias ExWebRTC.RTPSender.NACKResponder

  test "resends every packet of a 1500 packet burst" do
    lost = Enum.to_list(1000..2499)
    packet = ExRTP.Packet.new(<<1, 2, 3, 4>>, ssrc: 1)

    responder =
      Enum.reduce(lost, %NACKResponder{}, fn sequence_number, responder ->
        NACKResponder.record_packet(responder, %{packet | sequence_number: sequence_number})
      end)

    {resent, _responder} = NACKResponder.get_rtx(responder, NACK.from_sequence_numbers(2, 1, lost))

    # RFC 4588: a retransmission carries the original sequence number first.
    assert Enum.map(resent, fn %{payload: <<sequence_number::16, _rest::binary>>} -> sequence_number end) == lost
  end
end
