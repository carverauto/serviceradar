defmodule ServiceRadar.NetworkDiscovery.BmpSessionsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.EventWriter.Processors.BmpRouterState
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Joiner
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector
  alias ServiceRadar.NetworkDiscovery.BmpSessions.RouterConnection

  describe "Joiner.match_peer_interface/2" do
    test "matches a peer IPv4 address inside exactly one interface subnet" do
      interfaces = [
        %{interface_uid: "if:eth0", ip_addresses: ["198.51.100.1/30"], metadata: %{}},
        %{interface_uid: "if:eth1", ip_addresses: ["203.0.113.1/30"], metadata: %{}}
      ]

      assert Joiner.match_peer_interface("198.51.100.2", interfaces) == %{
               interface_uid: "if:eth0",
               interface_join_status: "matched",
               interface_join_candidates: []
             }
    end

    test "matches an IPv4-mapped IPv6 peer address and metadata subnets" do
      interfaces = [
        %{
          interface_uid: "if:wan0",
          ip_addresses: ["198.51.100.5"],
          metadata: %{"subnet" => "198.51.100.4/30"}
        }
      ]

      assert Joiner.match_peer_interface("::ffff:198.51.100.6", interfaces) == %{
               interface_uid: "if:wan0",
               interface_join_status: "matched",
               interface_join_candidates: []
             }
    end

    test "matches a peer IPv6 address inside an IPv6 interface subnet" do
      interfaces = [
        %{interface_uid: "if:eth0", ip_addresses: ["2001:db8:1::1/64"], metadata: %{}},
        %{interface_uid: "if:eth1", ip_addresses: ["2001:db8:2::1/64"], metadata: %{}}
      ]

      assert Joiner.match_peer_interface("2001:db8:2::2", interfaces) == %{
               interface_uid: "if:eth1",
               interface_join_status: "matched",
               interface_join_candidates: []
             }
    end

    test "records ambiguity instead of guessing when multiple interfaces cover peer_ip" do
      interfaces = [
        %{interface_uid: "if:eth2", ip_addresses: ["198.51.100.1/24"], metadata: %{}},
        %{interface_uid: "if:eth1", ip_addresses: ["198.51.100.9/30"], metadata: %{}}
      ]

      assert Joiner.match_peer_interface("198.51.100.10", interfaces) == %{
               interface_uid: nil,
               interface_join_status: "ambiguous",
               interface_join_candidates: ["if:eth1", "if:eth2"]
             }
    end

    test "ignores /0 default prefixes and returns unmatched when no subnet covers peer_ip" do
      interfaces = [
        %{interface_uid: "if:default", ip_addresses: ["0.0.0.0/0", "::/0"], metadata: %{}},
        %{interface_uid: "if:eth0", ip_addresses: ["192.0.2.1/30"], metadata: %{}}
      ]

      assert Joiner.match_peer_interface("203.0.113.10", interfaces) == %{
               interface_uid: nil,
               interface_join_status: "unmatched",
               interface_join_candidates: []
             }
    end
  end

  describe "Joiner.join_with_context/2" do
    test "records router_ambiguous with candidate device UIDs when multiple devices own router_ip" do
      assert Joiner.join_with_context(
               {:ambiguous, ["sr:router-a", "sr:router-b"]},
               "198.51.100.2"
             ) ==
               %{
                 device_uid: nil,
                 interface_uid: nil,
                 interface_join_status: "router_ambiguous",
                 interface_join_candidates: ["sr:router-a", "sr:router-b"]
               }
    end
  end

  describe "Projector.decide_router_event/2" do
    test "accepts first connected event as new_connection" do
      event = router_event("conn-1", "connected", 10)
      assert Projector.decide_router_event(nil, event) == :new_connection
    end

    test "refreshes liveness on repeated connected or heartbeat for current active connection" do
      current = current_conn("conn-1", "connected", 10)

      assert Projector.decide_router_event(current, router_event("conn-1", "connected", 11)) ==
               :refresh_liveness

      assert Projector.decide_router_event(current, router_event("conn-1", "heartbeat", 12)) ==
               :refresh_liveness
    end

    test "accepts connected with a new connection_id and discards stale sequence redelivery" do
      current = current_conn("conn-2", "connected", 20)

      assert Projector.decide_router_event(current, router_event("conn-3", "connected", 25)) ==
               :new_connection

      assert Projector.decide_router_event(current, router_event("conn-1", "connected", 10)) ==
               :discard
    end

    test "resumes liveness on non-stale same-connection connected/heartbeat after lapse and discards stale seq" do
      lapsed = current_conn("conn-1", "lapsed", 15)

      assert Projector.decide_router_event(lapsed, router_event("conn-1", "connected", 16)) ==
               :resume_liveness

      assert Projector.decide_router_event(lapsed, router_event("conn-1", "heartbeat", 16)) ==
               :resume_liveness

      assert Projector.decide_router_event(lapsed, router_event("conn-1", "heartbeat", 15)) ==
               :discard

      assert Projector.decide_router_event(lapsed, router_event("conn-1", "disconnected", 16)) ==
               :disconnect

      assert Projector.decide_router_event(lapsed, router_event("conn-2", "connected", 20)) ==
               :new_connection
    end

    test "discards stale stream_seq heartbeats and duplicate disconnects" do
      active = current_conn("conn-2", "connected", 20)
      closed = current_conn("conn-2", "disconnected", 22)

      assert Projector.decide_router_event(active, router_event("conn-2", "heartbeat", 20)) ==
               :discard

      assert Projector.decide_router_event(closed, router_event("conn-2", "disconnected", 23)) ==
               :discard
    end

    test "discards heartbeat and disconnected events from non-current connections" do
      current = current_conn("conn-2", "connected", 20)

      assert Projector.decide_router_event(current, router_event("conn-1", "heartbeat", 21)) ==
               :discard

      assert Projector.decide_router_event(current, router_event("conn-1", "disconnected", 21)) ==
               :discard

      assert Projector.decide_router_event(current, router_event("conn-2", "disconnected", 22)) ==
               :disconnect
    end
  end

  describe "Projector.decide_peer_event/2" do
    test "accepts peer event on active current connection and discards on disconnected or stale id" do
      active = current_conn("conn-2", "connected", 20)
      closed = current_conn("conn-2", "disconnected", 22)

      assert Projector.decide_peer_event(active, peer_event("conn-2", 21)) == :accept
      assert Projector.decide_peer_event(closed, peer_event("conn-2", 23)) == :discard
      assert Projector.decide_peer_event(active, peer_event("conn-1", nil)) == :discard
      assert Projector.decide_peer_event(active, peer_event("conn-1", 15)) == :discard
    end

    test "resumes a lapsed connection on non-stale same-connection peer event and discards stale seq" do
      lapsed = current_conn("conn-2", "lapsed", 20)

      assert Projector.decide_peer_event(lapsed, peer_event("conn-2", 21)) ==
               :accept_and_resume_connection

      assert Projector.decide_peer_event(lapsed, peer_event("conn-2", 20)) == :discard
      assert Projector.decide_peer_event(lapsed, peer_event("conn-2", 19)) == :discard
    end

    test "seeds or advances connection when peer consumer observes a newer JetStream sequence first" do
      assert Projector.decide_peer_event(nil, peer_event("conn-1", 10)) ==
               :accept_and_seed_connection

      current = current_conn("conn-1", "connected", 10)

      assert Projector.decide_peer_event(current, peer_event("conn-2", 21)) ==
               :accept_and_advance_connection
    end
  end

  describe "BmpRouterState.parse_message/1" do
    test "parses connected, heartbeat, and disconnected payloads and canonicalizes mapped IPv4" do
      now = "2026-12-08T12:00:00Z"
      received_at = ~U[2026-12-08 12:05:00.000000Z]

      for {event_kind, state} <- [
            {"connected", "connected"},
            {"heartbeat", "connected"},
            {"disconnected", "disconnected"}
          ] do
        msg = %{
          data:
            Jason.encode!(%{
              "router_addr" => "::ffff:192.0.2.10",
              "connection_id" => "conn-abc",
              "event" => event_kind,
              "state" => state,
              "timestamp" => now
            }),
          metadata: %{
            subject: "arancini.routers.192_0_2_10",
            received_at: received_at,
            jetstream_ack: %{stream_sequence: 42}
          }
        }

        assert {:ok, parsed} = BmpRouterState.parse_message(msg)
        assert parsed.router_ip == "192.0.2.10"
        assert parsed.connection_id == "conn-abc"
        assert parsed.event == event_kind
        assert parsed.stream_seq == 42
        assert parsed.received_at == received_at
      end
    end

    test "rejects malformed payloads missing connection_id or router_addr" do
      assert {:error, :invalid_event} =
               BmpRouterState.parse_message(%{
                 data: Jason.encode!(%{"router_addr" => "192.0.2.10", "state" => "connected"}),
                 metadata: %{subject: "arancini.routers.192_0_2_10"}
               })
    end
  end

  describe "Projector.parse_peer_event/2" do
    test "maps collector peer_type labels and integer codes to RFC 7854/9069 peer types" do
      base = %{
        "router_addr" => "::ffff:192.0.2.10",
        "peer_distinguisher" => "64500:1",
        "peer_addr" => "198.51.100.2",
        "peer_bgp_id" => "198.51.100.2",
        "peer_asn" => 64_500,
        "local_asn" => 64_510,
        "state" => "up",
        "timestamp" => "2026-12-08T12:00:00Z",
        "connection_id" => "conn-1"
      }

      for {raw_type, expected_code} <- [
            {"global", 0},
            {"rd", 1},
            {"local", 2},
            {"local_rib", 3},
            {0, 0},
            {1, 1},
            {2, 2},
            {3, 3},
            {nil, 0}
          ] do
        payload =
          if is_nil(raw_type), do: base, else: Map.put(base, "peer_type", raw_type)

        assert {:ok, parsed} = Projector.parse_peer_event(payload)
        assert parsed.peer_type == expected_code
        assert parsed.router_ip == "192.0.2.10"
      end

      assert {:error, :invalid_event} =
               Projector.parse_peer_event(Map.put(base, "peer_type", "unknown_type"))
    end
  end

  defp current_conn(conn_id, state, seq) do
    now = DateTime.utc_now()

    %RouterConnection{
      router_ip: "192.0.2.1",
      connection_id: conn_id,
      state: state,
      connected_at: now,
      last_seen_at: now,
      last_stream_seq: seq,
      updated_at: now
    }
  end

  defp router_event(conn_id, kind, seq) do
    %{
      router_ip: "192.0.2.1",
      connection_id: conn_id,
      event: kind,
      timestamp: DateTime.utc_now(),
      stream_seq: seq
    }
  end

  defp peer_event(conn_id, seq) do
    %{
      router_ip: "192.0.2.1",
      peer_type: 0,
      peer_distinguisher: "",
      peer_ip: "198.51.100.2",
      peer_asn: 64_500,
      peer_bgp_id: "198.51.100.2",
      local_asn: 64_510,
      state: "up",
      reason_code: nil,
      reason: nil,
      timestamp: DateTime.utc_now(),
      connection_id: conn_id,
      stream_seq: seq
    }
  end
end
