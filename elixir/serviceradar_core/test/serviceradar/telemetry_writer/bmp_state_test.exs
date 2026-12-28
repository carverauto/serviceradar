defmodule ServiceRadar.TelemetryWriter.BmpStateTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.Bmp
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.Persist
  alias ServiceRadar.TelemetryWriter.StateOwners.Router
  alias ServiceRadar.TelemetryWriter.StateOwners.Wire

  @ns 1_750_000_000_123_456_789
  @router "192.0.2.40"

  test "router heartbeats retain the connection and the writer sequence" do
    event = %Wire.BmpRouterEvent{
      router_addr: @router,
      state: "connected",
      event: "heartbeat",
      connection_id: "example-link",
      timestamp_ns: @ns
    }

    input = %Wire.BmpRouterStateInput{
      router_id: @router,
      router_ip: @router,
      state: "heartbeat",
      observed_at_ns: @ns,
      stream_sequence: 42,
      event: event
    }

    payload = decode(:STATE_FAMILY_BMP_ROUTER_STATE, :bmp_router_state_input, input)
    assert {:ok, heartbeat} = Bmp.router(payload.event, payload.stream_sequence)
    assert heartbeat.router_ip == @router
    assert heartbeat.connection_id == "example-link"
    assert heartbeat.event == "heartbeat"
    assert heartbeat.stream_seq == 42
    assert DateTime.to_unix(heartbeat.timestamp, :microsecond) == div(@ns, 1000)
  end

  test "peer-down carries its RD and distinguishes reason code zero from an absent field" do
    event = %Wire.BmpPeerEvent{
      router_addr: @router,
      peer_type: "rd",
      peer_distinguisher: "42",
      peer_addr: "198.51.100.33",
      peer_bgp_id: "192.0.2.13",
      peer_asn: 64_501,
      state: "down",
      reason_code: 0,
      reason: "reserved",
      connection_id: "example-link",
      timestamp_ns: @ns
    }

    input = %Wire.BmpPeerSessionInput{
      router_id: @router,
      peer_ip: event.peer_addr,
      peer_as: event.peer_asn,
      observed_at_ns: @ns,
      session_state: event.state,
      event: event
    }

    payload = decode(:STATE_FAMILY_BMP_PEER_SESSION, :bmp_peer_session_input, input)
    assert {:ok, peer} = Bmp.peer(payload.event, 43)
    assert peer.peer_type == 1
    assert peer.peer_distinguisher == "42"
    assert peer.peer_asn == 64_501
    assert peer.peer_ip == event.peer_addr
    assert peer.stream_seq == 43
    assert peer.reason_code == 0
    assert peer.reason == "reserved"
    assert peer.local_asn == nil
    assert peer.state == "down"
    assert peer.connection_id == "example-link"
    assert DateTime.to_unix(peer.timestamp, :microsecond) == div(@ns, 1000)
  end

  test "missing typed events are rejected before the projector touches storage" do
    assert {:error, :invalid_event} = Persist.bmp_router_state(%{payload_json: "{}"})
    assert {:error, :invalid_event} = Persist.bmp_peer_session(%{payload_json: "{}"}, 1)
    assert {:error, :invalid_event} = Bmp.peer(%{timestamp_ns: 0}, 1)
  end

  defp decode(family, field, payload) do
    encoded =
      Wire.StateInput.encode(%Wire.StateInput{
        family: family,
        contract_version: 1,
        idempotency_key: "example-bmp",
        source_stream: "ARANCINI_CAUSAL",
        source_sequence: 43,
        payload: {field, payload}
      })

    assert {:ok, %{payload: decoded}} = Router.decode_state_input(encoded)
    decoded
  end
end
