defmodule ServiceRadar.Routing.RoutingDomainTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.EventWriter.Processors.RoutingTelemetry
  alias ServiceRadar.Routing.BgpPrecedence
  alias ServiceRadar.Routing.Queries
  alias ServiceRadar.Routing.TelemetryPublisher

  describe "BgpPrecedence" do
    test "merges BMP, gNMI, and SNMP with bmp > gnmi > snmp precedence without duplication" do
      t1 = ~U[2026-12-31 10:00:00Z]
      t2 = ~U[2026-12-31 10:05:00Z]

      observations = [
        %{
          device_uid: "sr:edge-1",
          vrf: "default",
          peer_ip: "198.51.100.2",
          remote_asn: 64_500,
          local_asn: 64_496,
          state: "idle",
          source: "snmp",
          prefixes_received: 100,
          observed_at: t2
        },
        %{
          device_uid: "sr:edge-1",
          vrf: "default",
          peer_ip: "198.51.100.2",
          remote_asn: 64_500,
          state: "established",
          source: "bmp",
          address_families: %{"ipv4_unicast" => %{"received" => 42}},
          prefixes_received: 42,
          observed_at: t1
        },
        %{
          device_uid: "sr:edge-1",
          vrf: "default",
          peer_ip: "198.51.100.2",
          remote_asn: 64_500,
          state: "active",
          source: "gnmi",
          prefixes_received: 55,
          observed_at: t2
        }
      ]

      [merged] = BgpPrecedence.merge_observations(observations)

      assert merged.device_uid == "sr:edge-1"
      assert merged.peer_ip == "198.51.100.2"
      assert merged.source == "bmp"
      assert merged.state == "established"
      assert merged.local_asn == 64_496
      assert merged.remote_asn == 64_500
      assert merged.address_families == %{"ipv4_unicast" => %{"received" => 42}}
    end

    test "prefers gnmi over snmp and honors fresher timestamp on equal source" do
      older = ~U[2026-12-31 09:00:00Z]
      newer = ~U[2026-12-31 09:10:00Z]

      assert BgpPrecedence.replace?("snmp", newer, "gnmi", older)
      refute BgpPrecedence.replace?("bmp", older, "gnmi", newer)
      assert BgpPrecedence.replace?("snmp", older, "snmp", newer)
      refute BgpPrecedence.replace?("snmp", newer, "snmp", older)
    end
  end

  describe "RoutingTelemetry processor and publisher" do
    test "flags BFD flapping over 1h window and emits OCSF event on IGP loss" do
      now = ~U[2026-12-31 12:00:00Z]

      transitions = [
        ~U[2026-12-31 11:51:00Z],
        ~U[2026-12-31 11:53:00Z],
        ~U[2026-12-31 11:55:00Z],
        ~U[2026-12-31 11:57:00Z],
        ~U[2026-12-31 11:59:00Z],
        ~U[2026-12-31 08:00:00Z]
      ]

      summary = RoutingTelemetry.evaluate_bfd_flaps(transitions, now, flap_threshold_1h: 3)
      assert summary.flaps_1h == 5
      assert summary.flaps_24h == 6
      assert summary.is_flapping == true

      {:ok, igp_out} =
        RoutingTelemetry.process_message(
          %{
            "event_type" => "igp_adjacency_transition",
            "protocol" => "isis",
            "device_uid" => "sr:core-1",
            "interface_name" => "Ethernet1/1",
            "neighbor_id" => "192.0.2.2",
            "old_state" => "up",
            "new_state" => "down",
            "observed_at" => now
          },
          backend: :cnpg
        )

      assert igp_out.backend == :cnpg
      assert [event] = igp_out.events
      assert event["class_uid"] == 4001
      assert event["severity_id"] == 4
      assert event["unmapped"]["protocol"] == "isis"
      assert event["unmapped"]["new_state"] == "down"
    end

    test "publishes BGP telemetry to routing.telemetry.bgp via injected publisher" do
      parent = self()

      assert :ok ==
               TelemetryPublisher.publish_bgp_sample(
                 %{
                   "device_uid" => "sr:edge-1",
                   "peer_ip" => "198.51.100.2",
                   "prefixes_received" => 128
                 },
                 publish: fn subject, body, opts ->
                   send(parent, {:published, subject, body, opts})
                   :ok
                 end
               )

      assert_receive {:published, "routing.telemetry.bgp", body, _opts}
      decoded = Jason.decode!(body)
      assert decoded["peer_ip"] == "198.51.100.2"
      assert decoded["prefixes_received"] == 128
    end

    test "computes L2VPN MAC FDB utilization percentage" do
      assert Queries.mac_fdb_utilization_pct(950, 1000) == 95.0
      assert Queries.mac_fdb_utilization_pct(950, nil) == nil
      assert Queries.mac_fdb_utilization_pct(1200, 1000) == 100.0
    end
  end
end
