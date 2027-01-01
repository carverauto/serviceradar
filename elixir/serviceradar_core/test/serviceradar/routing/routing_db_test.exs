defmodule ServiceRadar.Routing.RoutingDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector
  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.BgpPrecedence
  alias ServiceRadar.Routing.Queries
  alias ServiceRadar.Routing.SnapshotIngestor

  @moduletag :integration

  defp noop_publish(_subject, _body, _opts), do: :ok

  test "BGP precedence enforces bmp > gnmi > snmp, freshness tie-breaking, and counter resets in CNPG" do
    dev = "sr:bgp-db-#{System.unique_integer([:positive])}"
    t1 = ~U[2026-12-31 10:00:00.000000Z]
    t2 = ~U[2026-12-31 10:05:00.000000Z]
    t0 = ~U[2026-12-31 09:55:00.000000Z]

    # Seed SNMP observation
    assert {:ok, 1} =
             BgpPrecedence.upsert_peers(
               [
                 %{
                   device_uid: dev,
                   vrf: "default",
                   peer_ip: "198.51.100.2",
                   local_asn: 64_496,
                   remote_asn: 64_500,
                   state: "active",
                   source: "snmp",
                   updates_in: 500,
                   observed_at: t1
                 }
               ],
               now: t1
             )

    # BMP overrides SNMP while preserving SNMP's local_asn
    assert {:ok, 1} =
             BgpPrecedence.upsert_peers(
               [
                 %{
                   device_uid: dev,
                   vrf: "default",
                   peer_ip: "198.51.100.2",
                   remote_asn: 64_500,
                   state: "established",
                   source: "bmp",
                   updates_in: 200,
                   address_families: %{"ipv4_unicast" => %{"received" => 42}},
                   observed_at: t1
                 }
               ],
               now: t1
             )

    # Stale BMP observation (t0 < t1) must leave newer state and counters unchanged
    assert {:ok, 1} =
             BgpPrecedence.upsert_peers(
               [
                 %{
                   device_uid: dev,
                   vrf: "default",
                   peer_ip: "198.51.100.2",
                   remote_asn: 64_500,
                   state: "idle",
                   source: "bmp",
                   updates_in: 999,
                   observed_at: t0
                 }
               ],
               now: t1
             )

    # Lower-precedence gNMI at t2 cannot overwrite BMP state
    assert {:ok, 1} =
             BgpPrecedence.upsert_peers(
               [
                 %{
                   device_uid: dev,
                   vrf: "default",
                   peer_ip: "198.51.100.2",
                   remote_asn: 64_500,
                   state: "idle",
                   source: "gnmi",
                   observed_at: t2
                 }
               ],
               now: t2
             )

    [peer] = Queries.list_bgp_peers(%{device_uid: dev}, telemetry_backend: :cnpg)
    assert peer.source == "bmp"
    assert peer.state == "established"
    assert peer.local_asn == 64_496
    assert peer.updates_in == 200
    assert peer.address_families == %{"ipv4_unicast" => %{"received" => 42}}
    assert peer.observed_at == t1

    # Fresher BMP observation resets counters cleanly
    assert {:ok, 1} =
             BgpPrecedence.upsert_peers(
               [
                 %{
                   device_uid: dev,
                   vrf: "default",
                   peer_ip: "198.51.100.2",
                   remote_asn: 64_500,
                   state: "idle",
                   source: "bmp",
                   updates_in: 7,
                   observed_at: t2
                 }
               ],
               now: t2
             )

    [updated] = Queries.list_bgp_peers(%{device_uid: dev}, telemetry_backend: :cnpg)
    assert updated.state == "idle"
    assert updated.updates_in == 7
    assert updated.observed_at == t2
  end

  test "BMP disconnect, lapse, resume, and retirement reconcile canonical BGP peers while preserving live peers" do
    uniq = rem(System.unique_integer([:positive]), 200) + 10
    router_ip = "192.0.2.#{uniq}"
    peer_ip = "198.51.100.#{uniq}"
    t0 = ~U[2026-12-20 10:00:00.000000Z]
    t1 = ~U[2026-12-20 10:01:00.000000Z]
    t2 = ~U[2026-12-20 10:05:00.000000Z]
    t_lapse = ~U[2026-12-20 10:30:00.000000Z]
    t_retire = ~U[2026-12-28 10:30:00.000000Z]

    assert {:ok, 1} =
             Projector.project_router_events(
               [%{router_ip: router_ip, connection_id: "conn-1", event: "connected", timestamp: t0}],
               now: t0
             )

    assert {:ok, 1} =
             Projector.project_peer_events(
               [
                 %{
                   router_ip: router_ip,
                   connection_id: "conn-1",
                   peer_type: 0,
                   peer_distinguisher: "",
                   peer_ip: peer_ip,
                   peer_asn: 64_500,
                   state: "up",
                   timestamp: t0
                 }
               ],
               now: t0,
               publish: &noop_publish/3
             )

    [live_peer] = Queries.list_bgp_peers(%{device_uid: router_ip}, telemetry_backend: :cnpg)
    assert live_peer.source == "bmp"
    assert live_peer.state == "established"

    # Liveness lapse retires BMP claim so stale established row does not block gNMI/SNMP
    assert {:ok, 1} = Projector.lapse_stale_connections(now: t_lapse, liveness_timeout_seconds: 60)
    assert Queries.list_bgp_peers(%{device_uid: router_ip}, telemetry_backend: :cnpg) == []

    # Subsequent SNMP observation can now govern current state
    assert {:ok, 1} =
             BgpPrecedence.upsert_peers(
               [
                 %{
                   device_uid: router_ip,
                   vrf: "default",
                   peer_ip: peer_ip,
                   remote_asn: 64_500,
                   state: "idle",
                   source: "snmp",
                   observed_at: t_lapse
                 }
               ],
               now: t_lapse
             )

    [snmp_peer] = Queries.list_bgp_peers(%{device_uid: router_ip}, telemetry_backend: :cnpg)
    assert snmp_peer.source == "snmp"
    assert snmp_peer.state == "idle"

    # Resuming liveness on conn-1 restores the live BMP session
    assert {:ok, 1} =
             Projector.project_router_events(
               [%{router_ip: router_ip, connection_id: "conn-1", event: "heartbeat", timestamp: t1}],
               now: t1
             )

    [resumed] = Queries.list_bgp_peers(%{device_uid: router_ip}, telemetry_backend: :cnpg)
    assert resumed.source == "bmp"
    assert resumed.state == "established"

    # Add a second live BMP session for the same (device_uid, vrf, peer_ip) with peer_type=2
    assert {:ok, 1} =
             Projector.project_peer_events(
               [
                 %{
                   router_ip: router_ip,
                   connection_id: "conn-1",
                   peer_type: 2,
                   peer_distinguisher: "",
                   peer_ip: peer_ip,
                   peer_asn: 64_500,
                   state: "up",
                   timestamp: t1
                 }
               ],
               now: t1,
               publish: &noop_publish/3
             )

    # Bring peer_type=0 down and expire it after 7 days; peer_type=2 stays live and preserves BMP peer
    assert {:ok, 1} =
             Projector.project_peer_events(
               [
                 %{
                   router_ip: router_ip,
                   connection_id: "conn-1",
                   peer_type: 0,
                   peer_distinguisher: "",
                   peer_ip: peer_ip,
                   peer_asn: 64_500,
                   state: "down",
                   timestamp: t2
                 }
               ],
               now: t2,
               publish: &noop_publish/3
             )

    assert {:ok, 1} = Projector.retire_expired_sessions(now: t_retire)

    [preserved] = Queries.list_bgp_peers(%{device_uid: router_ip}, telemetry_backend: :cnpg)
    assert preserved.source == "bmp"
    assert preserved.state == "established"
    assert preserved.metadata["bmp_peer_type"] == 2

    # Disconnecting the router removes the last live BMP claim
    assert {:ok, 1} =
             Projector.project_router_events(
               [
                 %{
                   router_ip: router_ip,
                   connection_id: "conn-1",
                   event: "disconnected",
                   timestamp: t_retire
                 }
               ],
               now: t_retire
             )

    assert Queries.list_bgp_peers(%{device_uid: router_ip}, telemetry_backend: :cnpg) == []
  end

  test "IGP uptime derives elapsed duration, zeroes down adjacencies, and ignores stale observations" do
    dev = "sr:igp-db-#{System.unique_integer([:positive])}"
    t1 = ~U[2026-12-31 12:00:00.000000Z]
    t2 = ~U[2026-12-31 12:02:00.000000Z]
    t3 = ~U[2026-12-31 12:03:00.000000Z]
    t0 = ~U[2026-12-31 11:55:00.000000Z]

    assert :ok =
             SnapshotIngestor.ingest_snapshot(
               %{
                 device_uid: dev,
                 observed_at: t1,
                 igp_adjacencies: [
                   %{
                     protocol: "ospf",
                     level_or_area: "0.0.0.0",
                     interface_name: "Ethernet1/1",
                     neighbor_id: "192.0.2.2",
                     state: "full"
                   }
                 ]
               },
               now: t1,
               publish: &noop_publish/3
             )

    assert :ok =
             SnapshotIngestor.ingest_snapshot(
               %{
                 device_uid: dev,
                 observed_at: t2,
                 igp_adjacencies: [
                   %{
                     protocol: "ospf",
                     level_or_area: "0.0.0.0",
                     interface_name: "Ethernet1/1",
                     neighbor_id: "192.0.2.2",
                     state: "full"
                   }
                 ]
               },
               now: t2,
               publish: &noop_publish/3
             )

    [up_adj] = Queries.list_igp_adjacencies(%{device_uid: dev})
    assert up_adj.state == "full"
    assert up_adj.uptime_seconds == 120

    # Down adjacency must zero uptime even when payload supplies uptime_seconds > 0
    assert :ok =
             SnapshotIngestor.ingest_snapshot(
               %{
                 device_uid: dev,
                 observed_at: t3,
                 igp_adjacencies: [
                   %{
                     protocol: "ospf",
                     level_or_area: "0.0.0.0",
                     interface_name: "Ethernet1/1",
                     neighbor_id: "192.0.2.2",
                     state: "down",
                     uptime_seconds: 600
                   }
                 ]
               },
               now: t3,
               publish: &noop_publish/3
             )

    # Stale full observation (t0 < t3) must leave down state and 0 uptime untouched
    assert :ok =
             SnapshotIngestor.ingest_snapshot(
               %{
                 device_uid: dev,
                 observed_at: t0,
                 igp_adjacencies: [
                   %{
                     protocol: "ospf",
                     level_or_area: "0.0.0.0",
                     interface_name: "Ethernet1/1",
                     neighbor_id: "192.0.2.2",
                     state: "full",
                     uptime_seconds: 900
                   }
                 ]
               },
               now: t3,
               publish: &noop_publish/3
             )

    [down_adj] = Queries.list_igp_adjacencies(%{device_uid: dev})
    assert down_adj.state == "down"
    assert down_adj.uptime_seconds == 0
    assert down_adj.observed_at == t3
  end

  test "L2VPN stale observation leaves service_id, vrf_rd, metadata, and updated_at unchanged" do
    dev = "sr:l2vpn-db-#{System.unique_integer([:positive])}"
    t_old = ~U[2026-12-31 10:00:00.000000Z]
    t_new = ~U[2026-12-31 11:00:00.000000Z]

    assert :ok =
             SnapshotIngestor.ingest_snapshot(
               %{
                 device_uid: dev,
                 observed_at: t_new,
                 l2vpn_services: [
                   %{
                     service_type: "vrf",
                     service_name: "corp",
                     service_id: "svc-2",
                     vrf_rd: "64500:2",
                     oper_state: "up",
                     admin_state: "up",
                     pe_count: 0,
                     metadata: %{"rev" => "new"}
                   }
                 ]
               },
               now: t_new,
               publish: &noop_publish/3
             )

    assert :ok =
             SnapshotIngestor.ingest_snapshot(
               %{
                 device_uid: dev,
                 observed_at: t_old,
                 l2vpn_services: [
                   %{
                     service_type: "vrf",
                     service_name: "corp",
                     service_id: "svc-1",
                     vrf_rd: "64500:1",
                     oper_state: "down",
                     admin_state: "down",
                     pe_count: 5,
                     metadata: %{"rev" => "stale", "extra" => true}
                   }
                 ]
               },
               now: DateTime.shift(t_new, minute: 5),
               publish: &noop_publish/3
             )

    [svc] = Queries.list_l2vpn_services(%{device_uid: dev})
    assert svc.service_id == "svc-2"
    assert svc.vrf_rd == "64500:2"
    assert svc.oper_state == "up"
    assert svc.pe_count == 0
    assert svc.observed_at == t_new
    assert svc.metadata == %{"rev" => "new"}
  end

  test "BFD parallel 5-tuple sessions stay isolated and rolling flap counters expire at read time" do
    dev = "sr:bfd-db-#{System.unique_integer([:positive])}"
    t0 = ~U[2026-12-31 10:00:00.000000Z]

    # Parallel sessions to the same remote_ip on Ethernet1/1 with distinct local_ip
    for {minute_offset, state_a} <- [{0, "up"}, {1, "down"}, {2, "up"}, {3, "down"}] do
      ts = DateTime.shift(t0, minute: minute_offset)

      assert :ok =
               SnapshotIngestor.ingest_snapshot(
                 %{
                   device_uid: dev,
                   observed_at: ts,
                   bfd_sessions: [
                     %{
                       vrf: "default",
                       local_ip: "192.0.2.1",
                       remote_ip: "192.0.2.2",
                       interface_name: "Ethernet1/1",
                       state: state_a
                     },
                     %{
                       vrf: "default",
                       local_ip: "192.0.2.9",
                       remote_ip: "192.0.2.2",
                       interface_name: "Ethernet1/1",
                       state: "up"
                     }
                   ]
                 },
                 now: ts,
                 publish: &noop_publish/3
               )
    end

    t_active = DateTime.shift(t0, minute: 10)
    sessions_active = Queries.list_bfd_sessions(%{device_uid: dev}, now: t_active)
    assert length(sessions_active) == 2

    [flapping_sess, stable_sess] = sessions_active
    assert flapping_sess.local_ip == "192.0.2.1"
    assert flapping_sess.flaps_1h == 3
    assert flapping_sess.flaps_24h == 3
    assert flapping_sess.is_flapping == true

    assert stable_sess.local_ip == "192.0.2.9"
    assert stable_sess.flaps_1h == 0
    assert stable_sess.is_flapping == false

    # After 2 hours with NO new sample, flaps_1h expires to 0 and is_flapping becomes false
    t_after_1h = DateTime.shift(t0, hour: 2)

    assert Queries.list_bfd_sessions(%{device_uid: dev, flapping: true}, now: t_after_1h) == []

    summary_after_1h =
      Queries.bfd_health_summary(%{device_uid: dev}, now: t_after_1h, telemetry_backend: :cnpg)

    assert summary_after_1h.totals.flapping == 0
    assert summary_after_1h.totals.flaps_1h == 0
    assert summary_after_1h.totals.flaps_24h == 3

    # After 25 hours with NO new sample, flaps_24h also expires to 0
    t_after_24h = DateTime.shift(t0, hour: 25)

    summary_after_24h =
      Queries.bfd_health_summary(%{device_uid: dev}, now: t_after_24h, telemetry_backend: :cnpg)

    assert summary_after_24h.totals.flaps_1h == 0
    assert summary_after_24h.totals.flaps_24h == 0
  end

  test "BGP sparklines keep most recent per-direction deltas without interleaving in/out counters" do
    dev = "sr:spark-db-#{System.unique_integer([:positive])}"
    base_ts = DateTime.shift(DateTime.utc_now(), minute: -30)

    # Insert 15 samples per direction; stable high inbound (~10,000) vs low outbound (~10)
    for i <- 0..14 do
      ts = DateTime.shift(base_ts, minute: i)
      in_val = 10_000.0 + i * 5.0
      out_val = 10.0 + i * 1.0

      for {metric_name, val} <- [
            {"routing.bgp.updates_in", in_val},
            {"routing.bgp.updates_out", out_val}
          ] do
        Repo.query!(
          """
          INSERT INTO platform.timeseries_metrics (
            "timestamp", gateway_id, agent_id, metric_name, metric_type,
            device_id, value, tags, target_device_ip, created_at
          )
          VALUES ($1, 'routing-telemetry', 'core', $2, 'routing_bgp', $3, $4, $5::jsonb, '198.51.100.2', $1)
          """,
          [
            ts,
            metric_name,
            dev,
            val,
            %{"vrf" => "default", "peer_ip" => "198.51.100.2"}
          ]
        )
      end
    end

    sparklines =
      Queries.bgp_update_sparklines(
        [%{device_uid: dev, vrf: "default", peer_ip: "198.51.100.2"}],
        telemetry_backend: :cnpg
      )

    series = Map.fetch!(sparklines, {dev, "default", "198.51.100.2"})
    assert length(series.in) == 12
    assert length(series.out) == 12
    assert Enum.all?(series.in, &(&1 == 5.0))
    assert Enum.all?(series.out, &(&1 == 1.0))
  end
end
