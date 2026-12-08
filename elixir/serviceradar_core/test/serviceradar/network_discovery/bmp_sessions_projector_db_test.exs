defmodule ServiceRadar.NetworkDiscovery.BmpSessionsProjectorDbTest do
  use ServiceRadar.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Joiner
  alias ServiceRadar.NetworkDiscovery.BmpSessions.PeerSession
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector
  alias ServiceRadar.NetworkDiscovery.BmpSessions.RouterConnection
  alias ServiceRadar.Repo

  @moduletag :integration

  describe "BMP peer session lifecycle and connection-based confidence" do
    test "projects Peer Up/Down, deduplicates replayed Peer Up, separates VRFs, and fires egress stitch on first edge" do
      router_ip = "192.0.2.10"
      device_uid = insert_device!(router_ip)
      insert_interface!(device_uid, router_ip, "if:wan0", ["198.51.100.1/30"])

      t0 = ~U[2026-12-08 10:00:00.000000Z]
      t1 = ~U[2026-12-08 10:00:05.000000Z]
      t2 = ~U[2026-12-08 10:01:00.000000Z]
      reconciled = start_recorder()

      assert {:ok, 1} =
               Projector.project_router_events(
                 [router_evt(router_ip, "conn-1", "connected", t0)],
                 now: t0
               )

      peer_up_vrf_a =
        peer_evt(router_ip, "198.51.100.2", 64_500, "up", "conn-1", t1, rd: "64500:1")

      peer_up_vrf_b =
        peer_evt(router_ip, "198.51.100.2", 64_500, "up", "conn-1", t1, rd: "64500:2")

      assert {:ok, 1} =
               Projector.project_peer_events([peer_up_vrf_a],
                 now: t1,
                 reconcile_device_fun: record_fun(reconciled)
               )

      assert recorded(reconciled) == [device_uid]

      # Replayed Peer Up is idempotent and does not re-trigger egress stitch.
      assert {:ok, 1} =
               Projector.project_peer_events([peer_up_vrf_a],
                 now: t2,
                 reconcile_device_fun: record_fun(reconciled)
               )

      assert recorded(reconciled) == [device_uid]

      # Same neighbour in a second VRF creates a separate row without re-triggering
      # because the (device, interface, peer_asn) edge already exists.
      assert {:ok, 1} =
               Projector.project_peer_events([peer_up_vrf_b],
                 now: t2,
                 reconcile_device_fun: record_fun(reconciled)
               )

      sessions = sessions_for_router(router_ip)
      assert length(sessions) == 2

      assert Enum.all?(sessions, fn s ->
               s.state == "up" and s.confidence == "live" and s.device_uid == device_uid and
                 s.interface_uid == "if:wan0" and s.interface_join_status == "matched" and
                 is_nil(s.unknown_or_down_since)
             end)

      # Peer Down updates state, transition time, reason, and starts the down clock.
      peer_down =
        peer_evt(router_ip, "198.51.100.2", 64_500, "down", "conn-1", t2,
          rd: "64500:1",
          reason_code: 1,
          reason: "Local system closed"
        )

      assert {:ok, 1} = Projector.project_peer_events([peer_down], now: t2)

      [vrf_a] = Enum.filter(sessions_for_router(router_ip), &(&1.peer_distinguisher == "64500:1"))
      assert vrf_a.state == "down"
      assert vrf_a.confidence == "live"
      assert vrf_a.last_reason_code == 1
      assert vrf_a.last_reason == "Local system closed"
      assert vrf_a.unknown_or_down_since == t2
    end

    test "enforces heartbeat no-op, disconnect/reconnect unknown confidence, and discards earlier connection events" do
      router_ip = "192.0.2.20"
      t0 = ~U[2026-12-08 10:00:00.000000Z]
      t1 = ~U[2026-12-08 10:00:30.000000Z]
      t2 = ~U[2026-12-08 10:01:00.000000Z]
      t3 = ~U[2026-12-08 10:02:00.000000Z]

      assert {:ok, 1} =
               Projector.project_router_events([router_evt(router_ip, "conn-1", "connected", t0)],
                 now: t0
               )

      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(router_ip, "198.51.100.2", 64_500, "up", "conn-1", t0)],
                 now: t0
               )

      # Heartbeat refreshes router liveness and leaves session unchanged.
      assert {:ok, 1} =
               Projector.project_router_events([router_evt(router_ip, "conn-1", "heartbeat", t1)],
                 now: t1
               )

      assert Repo.get!(RouterConnection, router_ip).last_seen_at == t1
      [s1] = sessions_for_router(router_ip)
      assert s1.state == "up" and s1.confidence == "live"

      # Reconnect with a new connection_id WITHOUT a prior disconnected marks sessions unknown.
      assert {:ok, 1} =
               Projector.project_router_events([router_evt(router_ip, "conn-2", "connected", t2)],
                 now: t2
               )

      [s2] = sessions_for_router(router_ip)
      assert s2.state == "up"
      assert s2.confidence == "unknown"
      assert s2.unknown_or_down_since == t2

      # Heartbeat on conn-2 does NOT restore live confidence.
      assert {:ok, 1} =
               Projector.project_router_events([router_evt(router_ip, "conn-2", "heartbeat", t3)],
                 now: t3
               )

      [s3] = sessions_for_router(router_ip)
      assert s3.confidence == "unknown"

      # Earlier connection's Peer Up and disconnected are both discarded.
      assert {:ok, 0} =
               Projector.project_peer_events(
                 [peer_evt(router_ip, "198.51.100.2", 64_500, "up", "conn-1", t3)],
                 now: t3
               )

      assert {:ok, 0} =
               Projector.project_router_events(
                 [router_evt(router_ip, "conn-1", "disconnected", t3)],
                 now: t3
               )

      assert Repo.get!(RouterConnection, router_ip).state == "connected"
      assert Repo.get!(RouterConnection, router_ip).connection_id == "conn-2"

      # Replayed Peer Up on current conn-2 restores confidence to live and clears unknown_or_down_since.
      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(router_ip, "198.51.100.2", 64_500, "up", "conn-2", t3)],
                 now: t3
               )

      [s4] = sessions_for_router(router_ip)
      assert s4.confidence == "live"
      assert is_nil(s4.unknown_or_down_since)

      # Disconnected on current conn-2 marks sessions unknown keeping last state.
      assert {:ok, 1} =
               Projector.project_router_events(
                 [router_evt(router_ip, "conn-2", "disconnected", t3)],
                 now: t3
               )

      [s5] = sessions_for_router(router_ip)
      assert s5.state == "up"
      assert s5.confidence == "unknown"
    end

    test "lapses stale liveness, retires sessions after 7 days down/unknown, and reconciles on retirement" do
      router_ip = "192.0.2.30"
      device_uid = insert_device!(router_ip)
      insert_interface!(device_uid, router_ip, "if:eth0", ["203.0.113.1/30"])

      t0 = ~U[2026-12-01 00:00:00.000000Z]
      t_lapsed = ~U[2026-12-01 00:05:00.000000Z]
      t_before_7d = ~U[2026-12-07 23:00:00.000000Z]
      t_after_7d = ~U[2026-12-08 00:06:00.000000Z]
      reconciled = start_recorder()

      assert {:ok, 1} =
               Projector.project_router_events([router_evt(router_ip, "conn-1", "connected", t0)],
                 now: t0
               )

      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(router_ip, "203.0.113.2", 64_501, "up", "conn-1", t0)],
                 now: t0,
                 reconcile_device_fun: fn _ -> :ok end
               )

      # Liveness timeout lapses -> session becomes unknown at t_lapsed.
      assert {:ok, 1} =
               Projector.lapse_stale_connections(now: t_lapsed, liveness_timeout_seconds: 120)

      [lapsed] = sessions_for_router(router_ip)
      assert lapsed.state == "up"
      assert lapsed.confidence == "unknown"
      assert lapsed.unknown_or_down_since == t_lapsed

      # Before 7 days: kept.
      assert {:ok, 0} =
               Projector.retire_expired_sessions(
                 now: t_before_7d,
                 reconcile_device_fun: record_fun(reconciled)
               )

      assert length(sessions_for_router(router_ip)) == 1

      # After 7 days: retired and triggers egress stitch reconciliation for device_uid.
      assert {:ok, 1} =
               Projector.retire_expired_sessions(
                 now: t_after_7d,
                 reconcile_device_fun: record_fun(reconciled)
               )

      assert sessions_for_router(router_ip) == []
      assert recorded(reconciled) == [device_uid]
    end

    test "re-joins stored unmatched sessions when inventory learns the router and interface subnet, and retires on device delete" do
      router_ip = "192.0.2.40"
      t0 = ~U[2026-12-08 10:00:00.000000Z]
      reconciled = start_recorder()

      assert {:ok, 1} =
               Projector.project_router_events([router_evt(router_ip, "conn-1", "connected", t0)],
                 now: t0
               )

      # Peer Up arrives before router or interfaces exist in inventory.
      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(router_ip, "198.51.100.14", 64_502, "up", "conn-1", t0)],
                 now: t0,
                 reconcile_device_fun: record_fun(reconciled)
               )

      [unmatched] = sessions_for_router(router_ip)
      assert is_nil(unmatched.device_uid)
      assert unmatched.interface_join_status == "unmatched"
      assert recorded(reconciled) == []

      # Inventory discovers the router and an interface whose subnet contains peer_ip.
      device_uid = insert_device!(router_ip)
      insert_interface!(device_uid, router_ip, "if:xe-0/0/1", ["198.51.100.13/30"])

      assert {:ok, 1} =
               Joiner.reconcile_for_devices([device_uid],
                 now: t0,
                 reconcile_device_fun: record_fun(reconciled)
               )

      [matched] = sessions_for_router(router_ip)
      assert matched.device_uid == device_uid
      assert matched.interface_uid == "if:xe-0/0/1"
      assert matched.interface_join_status == "matched"
      assert recorded(reconciled) == [device_uid]

      # Soft-deleting the router device retires its BMP sessions.
      actor = SystemActor.system(:bmp_session_test)
      {:ok, device} = Device.get_by_uid(device_uid, actor: actor)

      {:ok, _deleted} =
        device
        |> Ash.Changeset.for_update(:soft_delete, %{deleted_reason: "test_retired"}, actor: actor)
        |> Ash.update()

      assert sessions_for_router(router_ip) == []
    end
  end

  defp insert_device!(ip) do
    uid = "sr:bmp-router-#{Ecto.UUID.generate()}"
    now = DateTime.utc_now()

    Repo.query!(
      """
      INSERT INTO platform.ocsf_devices (
        uid, ip, hostname, type_id, is_available, created_time, modified_time, first_seen_time, last_seen_time
      )
      VALUES ($1, $2, $3, 12, true, $4, $4, $4, $4)
      """,
      [uid, ip, "router-#{ip}", now]
    )

    uid
  end

  defp insert_interface!(device_uid, device_ip, interface_uid, ip_addresses) do
    now = DateTime.utc_now()

    Repo.query!(
      """
      INSERT INTO platform.discovered_interfaces (
        timestamp, device_id, interface_uid, device_ip, if_name, ip_addresses, metadata, created_at
      )
      VALUES ($1, $2, $3, $4, $3, $5, '{}'::jsonb, $1)
      """,
      [now, device_uid, interface_uid, device_ip, ip_addresses]
    )
  end

  defp router_evt(router_ip, conn_id, kind, ts) do
    %{
      router_ip: router_ip,
      connection_id: conn_id,
      event: kind,
      timestamp: ts,
      stream_seq: nil
    }
  end

  defp peer_evt(router_ip, peer_ip, peer_asn, state, conn_id, ts, opts \\ []) do
    %{
      router_ip: router_ip,
      peer_type: Keyword.get(opts, :peer_type, 0),
      peer_distinguisher: Keyword.get(opts, :rd, ""),
      peer_ip: peer_ip,
      peer_asn: peer_asn,
      peer_bgp_id: peer_ip,
      local_asn: 64_510,
      state: state,
      reason_code: Keyword.get(opts, :reason_code),
      reason: Keyword.get(opts, :reason),
      timestamp: ts,
      connection_id: conn_id,
      stream_seq: nil
    }
  end

  defp sessions_for_router(router_ip) do
    Repo.all(
      from(s in PeerSession,
        where: s.router_ip == ^router_ip,
        order_by: [asc: s.peer_distinguisher]
      )
    )
  end

  defp start_recorder do
    {:ok, pid} = Agent.start_link(fn -> [] end)
    pid
  end

  defp record_fun(pid) do
    fn device_uid ->
      Agent.update(pid, fn acc -> acc ++ [device_uid] end)
      :ok
    end
  end

  defp recorded(pid), do: Agent.get(pid, & &1)
end
