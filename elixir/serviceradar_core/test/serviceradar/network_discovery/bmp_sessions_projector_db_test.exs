defmodule ServiceRadar.NetworkDiscovery.BmpSessionsProjectorDbTest do
  use ServiceRadar.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Identity.MergeEngine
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

      # Soft-deleting the router device retires its BMP sessions on the maintenance pass.
      actor = SystemActor.system(:bmp_session_test)
      {:ok, device} = Device.get_by_uid(device_uid, false, actor: actor)

      delete_locks =
        capture_advisory_lock_keys(fn ->
          {:ok, _deleted} =
            device
            |> Ash.Changeset.for_update(:soft_delete, %{deleted_reason: "test_retired"},
              actor: actor
            )
            |> Ash.update(actor: actor)
        end)

      refute "serviceradar:bmp-router:#{router_ip}" in delete_locks

      reconciled_delete = start_recorder()

      assert {:ok, 1} =
               Projector.retire_sessions_for_deleted_devices(
                 reconcile_device_fun: record_fun(reconciled_delete)
               )

      assert sessions_for_router(router_ip) == []
      assert recorded(reconciled_delete) == [device_uid]
    end

    test "measures liveness by receive time, lapses once, and restores same-connection sessions on resume" do
      router_ip = "192.0.2.50"
      t_skewed_event = ~U[2026-12-08 09:50:00.000000Z]
      t0 = ~U[2026-12-08 10:00:00.000000Z]
      t_down = ~U[2026-12-08 10:00:10.000000Z]
      t_check_ok = ~U[2026-12-08 10:01:00.000000Z]
      t_lapsed = ~U[2026-12-08 10:05:00.000000Z]
      t_resumed = ~U[2026-12-08 10:06:00.000000Z]

      # Earlier connection conn-0 has a session that is never replayed on conn-1.
      assert {:ok, 1} =
               Projector.project_router_events(
                 [router_evt(router_ip, "conn-0", "connected", t_skewed_event, stream_seq: 1)],
                 now: t0
               )

      assert {:ok, 1} =
               Projector.project_peer_events(
                 [
                   peer_evt(router_ip, "198.51.100.20", 64_500, "up", "conn-0", t_skewed_event,
                     rd: "64500:old",
                     stream_seq: 2
                   )
                 ],
                 now: t0
               )

      # New connection conn-1 arrives with a collector timestamp 10 minutes behind core wall clock.
      assert {:ok, 1} =
               Projector.project_router_events(
                 [
                   router_evt(router_ip, "conn-1", "connected", t_skewed_event,
                     stream_seq: 10,
                     received_at: t0
                   )
                 ],
                 now: t0
               )

      assert {:ok, 2} =
               Projector.project_peer_events(
                 [
                   peer_evt(router_ip, "198.51.100.21", 64_500, "up", "conn-1", t0,
                     rd: "64500:up",
                     stream_seq: 11,
                     received_at: t0
                   ),
                   peer_evt(router_ip, "198.51.100.22", 64_500, "down", "conn-1", t_down,
                     rd: "64500:down",
                     stream_seq: 12,
                     received_at: t0
                   )
                 ],
                 now: t0
               )

      # Receive time t0 is within the 120s window at t_check_ok despite the 10-minute skewed event timestamp.
      assert {:ok, 0} =
               Projector.lapse_stale_connections(now: t_check_ok, liveness_timeout_seconds: 120)

      assert Repo.get!(RouterConnection, router_ip).state == "connected"

      # After the timeout elapses, router transitions to "lapsed" and a second tick is a no-op.
      assert {:ok, 3} =
               Projector.lapse_stale_connections(now: t_lapsed, liveness_timeout_seconds: 120)

      assert Repo.get!(RouterConnection, router_ip).state == "lapsed"

      assert {:ok, 0} =
               Projector.lapse_stale_connections(now: t_lapsed, liveness_timeout_seconds: 120)

      # Resumed heartbeat on conn-1 restores only conn-1 sessions, preserving down's clock and leaving conn-0 unknown.
      assert {:ok, 1} =
               Projector.project_router_events(
                 [
                   router_evt(router_ip, "conn-1", "connected", t_resumed,
                     stream_seq: 15,
                     received_at: t_resumed
                   )
                 ],
                 now: t_resumed
               )

      assert Repo.get!(RouterConnection, router_ip).state == "connected"

      by_rd = Map.new(sessions_for_router(router_ip), &{&1.peer_distinguisher, &1})
      assert by_rd["64500:up"].confidence == "live"
      assert is_nil(by_rd["64500:up"].unknown_or_down_since)
      assert by_rd["64500:down"].confidence == "live"
      assert by_rd["64500:down"].unknown_or_down_since == t_down
      assert by_rd["64500:old"].confidence == "unknown"
    end

    test "preserves and re-joins BMP sessions across device merge instead of deleting them" do
      router_ip = "192.0.2.60"
      from_uid = insert_device!(router_ip)
      to_uid = insert_device!(nil)
      insert_interface!(from_uid, router_ip, "if:wan0", ["198.51.100.33/30"])

      t0 = ~U[2026-12-08 10:00:00.000000Z]

      assert {:ok, 1} =
               Projector.project_router_events([router_evt(router_ip, "conn-1", "connected", t0)],
                 now: t0
               )

      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(router_ip, "198.51.100.34", 64_503, "up", "conn-1", t0)],
                 now: t0,
                 reconcile_device_fun: fn _ -> :ok end
               )

      [before_merge] = sessions_for_router(router_ip)
      assert before_merge.device_uid == from_uid
      assert before_merge.interface_uid == "if:wan0"

      actor = SystemActor.system(:bmp_session_merge_test)

      merge_locks =
        capture_advisory_lock_keys(fn ->
          assert :ok =
                   MergeEngine.merge_devices(from_uid, to_uid,
                     actor: actor,
                     reason: "bmp_session_merge_test"
                   )
        end)

      refute "serviceradar:bmp-router:#{router_ip}" in merge_locks

      [after_merge] = sessions_for_router(router_ip)
      assert after_merge.device_uid == from_uid

      assert {:ok, 0} = Projector.retire_sessions_for_deleted_devices()
      assert length(sessions_for_router(router_ip)) == 1

      reconciled_merge = start_recorder()

      assert {:ok, 1} =
               Joiner.reconcile_unmatched(reconcile_device_fun: record_fun(reconciled_merge))

      [healed] = sessions_for_router(router_ip)
      assert healed.device_uid == to_uid
      assert healed.interface_uid == "if:wan0"
      assert healed.interface_join_status == "matched"
      assert Enum.sort(recorded(reconciled_merge)) == Enum.sort([from_uid, to_uid])
    end

    test "reconciles the retired device when a peer upsert moves or unmatches an existing edge" do
      router_ip = "192.0.2.70"
      device_a = insert_device!(router_ip)
      device_b = insert_device!("192.0.2.71")
      insert_interface!(device_a, router_ip, "if:eth0", ["198.51.100.41/30"])
      insert_interface!(device_b, "192.0.2.71", "if:eth1", ["198.51.100.41/30"])

      t0 = ~U[2026-12-08 10:00:00.000000Z]
      t1 = ~U[2026-12-08 10:01:00.000000Z]
      reconciled = start_recorder()

      assert {:ok, 1} =
               Projector.project_router_events([router_evt(router_ip, "conn-1", "connected", t0)],
                 now: t0
               )

      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(router_ip, "198.51.100.42", 64_504, "up", "conn-1", t0)],
                 now: t0,
                 reconcile_device_fun: record_fun(reconciled)
               )

      assert recorded(reconciled) == [device_a]

      # Move router_ip ownership from device_a to device_b; next peer event must reconcile both device_a and device_b.
      Repo.query!("UPDATE platform.ocsf_devices SET ip = NULL WHERE uid = $1", [device_a])

      Repo.query!(
        "UPDATE platform.discovered_interfaces SET device_ip = NULL WHERE device_id = $1",
        [device_a]
      )

      Repo.query!("UPDATE platform.ocsf_devices SET ip = $1 WHERE uid = $2", [router_ip, device_b])

      reconciled_move = start_recorder()

      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(router_ip, "198.51.100.42", 64_504, "down", "conn-1", t1)],
                 now: t1,
                 reconcile_device_fun: record_fun(reconciled_move)
               )

      assert Enum.sort(recorded(reconciled_move)) == Enum.sort([device_a, device_b])
    end

    test "ignores stale redelivered peer events on the same connection" do
      router_ip = "192.0.2.80"
      t1 = ~U[2026-12-08 10:00:00.000000Z]
      t2 = ~U[2026-12-08 10:01:00.000000Z]

      assert {:ok, 1} =
               Projector.project_router_events(
                 [router_evt(router_ip, "conn-1", "connected", t1, stream_seq: 1)],
                 now: t1
               )

      assert {:ok, 2} =
               Projector.project_peer_events(
                 [
                   peer_evt(router_ip, "198.51.100.50", 64_505, "up", "conn-1", t1,
                     stream_seq: 10
                   ),
                   peer_evt(router_ip, "198.51.100.50", 64_505, "down", "conn-1", t1,
                     stream_seq: 11,
                     reason_code: 3,
                     reason: "Peer closed"
                   )
                 ],
                 now: t2
               )

      # Redelivered Peer Up with lower stream_seq (even same timestamp) must not overwrite Peer Down.
      assert {:ok, 0} =
               Projector.project_peer_events(
                 [
                   peer_evt(router_ip, "198.51.100.50", 64_505, "up", "conn-1", t1,
                     stream_seq: 10
                   )
                 ],
                 now: t2
               )

      [session] = sessions_for_router(router_ip)
      assert session.state == "down"
      assert session.last_stream_seq == 11
      assert session.unknown_or_down_since == t1

      # Without stream_seq, an older last_transition_at must also be ignored.
      router_ip_ts = "192.0.2.81"

      assert {:ok, 1} =
               Projector.project_router_events(
                 [router_evt(router_ip_ts, "conn-1", "connected", t1)],
                 now: t1
               )

      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(router_ip_ts, "198.51.100.51", 64_505, "down", "conn-1", t2)],
                 now: t2
               )

      assert {:ok, 0} =
               Projector.project_peer_events(
                 [peer_evt(router_ip_ts, "198.51.100.51", 64_505, "up", "conn-1", t1)],
                 now: t2
               )

      [ts_session] = sessions_for_router(router_ip_ts)
      assert ts_session.state == "down"
      assert ts_session.unknown_or_down_since == t2
    end

    test "scopes Joiner.reconcile_for_devices to the given devices and their addresses" do
      router_a_ip = "192.0.2.90"
      router_b_ip = "192.0.2.91"
      t0 = ~U[2026-12-08 10:00:00.000000Z]

      assert {:ok, 1} =
               Projector.project_router_events(
                 [router_evt(router_a_ip, "conn-1", "connected", t0)],
                 now: t0
               )

      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(router_a_ip, "198.51.100.62", 64_506, "up", "conn-1", t0)],
                 now: t0
               )

      device_a = insert_device!(router_a_ip)
      insert_interface!(device_a, router_a_ip, "if:xe-0/0/0", ["198.51.100.61/30"])
      device_b = insert_device!(router_b_ip)

      # Reconciling unrelated device_b must not scan/re-join router_a's globally unmatched session.
      assert {:ok, 0} =
               Joiner.reconcile_for_devices([device_b], reconcile_device_fun: fn _ -> :ok end)

      [still_unmatched] = sessions_for_router(router_a_ip)
      assert is_nil(still_unmatched.device_uid)

      # Reconciling device_a matches router_a's session via device_a's IP set.
      assert {:ok, 1} =
               Joiner.reconcile_for_devices([device_a], reconcile_device_fun: fn _ -> :ok end)

      [matched] = sessions_for_router(router_a_ip)
      assert matched.device_uid == device_a
      assert matched.interface_uid == "if:xe-0/0/0"
    end

    test "preserves distinct sessions across collector peer_type labels with identical peer keys" do
      router_ip = "192.0.2.95"
      t0 = ~U[2026-12-08 10:00:00.000000Z]

      assert {:ok, 1} =
               Projector.project_router_events(
                 [router_evt(router_ip, "conn-1", "connected", t0)],
                 now: t0
               )

      assert {:ok, 4} =
               Projector.project_peer_events(
                 [
                   peer_evt(router_ip, "198.51.100.70", 64_507, "up", "conn-1", t0,
                     peer_type: "global"
                   ),
                   peer_evt(router_ip, "198.51.100.70", 64_507, "down", "conn-1", t0,
                     peer_type: "rd"
                   ),
                   peer_evt(router_ip, "198.51.100.70", 64_507, "up", "conn-1", t0,
                     peer_type: "local"
                   ),
                   peer_evt(router_ip, "198.51.100.70", 64_507, "down", "conn-1", t0,
                     peer_type: "local_rib"
                   )
                 ],
                 now: t0
               )

      by_type =
        router_ip
        |> sessions_for_router()
        |> Map.new(&{&1.peer_type, &1.state})

      assert by_type == %{0 => "up", 1 => "down", 2 => "up", 3 => "down"}
    end

    test "records router_ambiguous for duplicate primary or interface router IPs and heals when cleared" do
      t0 = ~U[2026-12-08 10:00:00.000000Z]

      # Primary IP ambiguity across two active devices in distinct partitions.
      primary_router_ip = "192.0.2.96"
      dev_p1 = insert_device!(primary_router_ip, partition: "partition-a")
      dev_p2 = insert_device!(primary_router_ip, partition: "partition-b")
      insert_interface!(dev_p1, primary_router_ip, "if:eth0", ["198.51.100.81/30"])

      assert {:ok, 1} =
               Projector.project_router_events(
                 [router_evt(primary_router_ip, "conn-1", "connected", t0)],
                 now: t0
               )

      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(primary_router_ip, "198.51.100.82", 64_508, "up", "conn-1", t0)],
                 now: t0
               )

      [primary_ambiguous] = sessions_for_router(primary_router_ip)
      assert is_nil(primary_ambiguous.device_uid)
      assert is_nil(primary_ambiguous.interface_uid)
      assert primary_ambiguous.interface_join_status == "router_ambiguous"
      assert primary_ambiguous.interface_join_candidates == Enum.sort([dev_p1, dev_p2])

      # Clearing dev_p2's IP and reconciling dev_p2 resolves the router_ambiguous session to dev_p1.
      Repo.query!("UPDATE platform.ocsf_devices SET ip = NULL WHERE uid = $1", [dev_p2])

      assert {:ok, 1} =
               Joiner.reconcile_for_devices([dev_p2], reconcile_device_fun: fn _ -> :ok end)

      [primary_resolved] = sessions_for_router(primary_router_ip)
      assert primary_resolved.device_uid == dev_p1
      assert primary_resolved.interface_uid == "if:eth0"
      assert primary_resolved.interface_join_status == "matched"
      assert primary_resolved.interface_join_candidates == []

      # Interface IP ambiguity (shared VIP on discovered_interfaces across two active devices).
      vip_router_ip = "192.0.2.97"
      dev_v1 = insert_device!("192.0.2.98")
      dev_v2 = insert_device!("192.0.2.99")
      insert_interface!(dev_v1, "192.0.2.98", "if:lo0", ["#{vip_router_ip}/32"])
      insert_interface!(dev_v1, "192.0.2.98", "if:wan0", ["198.51.100.85/30"])
      insert_interface!(dev_v2, "192.0.2.99", "if:lo0", ["#{vip_router_ip}/32"])

      assert {:ok, 1} =
               Projector.project_router_events(
                 [router_evt(vip_router_ip, "conn-1", "connected", t0)],
                 now: t0
               )

      assert {:ok, 1} =
               Projector.project_peer_events(
                 [peer_evt(vip_router_ip, "198.51.100.86", 64_509, "up", "conn-1", t0)],
                 now: t0
               )

      [vip_ambiguous] = sessions_for_router(vip_router_ip)
      assert is_nil(vip_ambiguous.device_uid)
      assert is_nil(vip_ambiguous.interface_uid)
      assert vip_ambiguous.interface_join_status == "router_ambiguous"
      assert vip_ambiguous.interface_join_candidates == Enum.sort([dev_v1, dev_v2])

      Repo.query!("DELETE FROM platform.discovered_interfaces WHERE device_id = $1", [dev_v2])

      assert {:ok, 1} = Joiner.reconcile_unmatched(reconcile_device_fun: fn _ -> :ok end)

      [vip_resolved] = sessions_for_router(vip_router_ip)
      assert vip_resolved.device_uid == dev_v1
      assert vip_resolved.interface_uid == "if:wan0"
      assert vip_resolved.interface_join_status == "matched"
      assert vip_resolved.interface_join_candidates == []
    end

    test "acquires router advisory locks in canonical sorted order across router, peer, and lapse batches" do
      router_a = "192.0.2.101"
      router_b = "192.0.2.102"
      t0 = ~U[2026-12-08 10:00:00.000000Z]
      t1 = ~U[2026-12-08 10:00:10.000000Z]
      t_lapsed = ~U[2026-12-08 10:05:00.000000Z]

      expected_keys = [
        "serviceradar:bmp-router:#{router_a}",
        "serviceradar:bmp-router:#{router_b}"
      ]

      # Reverse-ordered router batch must acquire locks in ascending router_ip order
      # while preserving per-router event sequence.
      router_locks =
        capture_advisory_lock_keys(fn ->
          assert {:ok, 3} =
                   Projector.project_router_events(
                     [
                       router_evt(router_b, "conn-b1", "connected", t0, stream_seq: 1),
                       router_evt(router_a, "conn-a1", "connected", t0, stream_seq: 1),
                       router_evt(router_b, "conn-b2", "connected", t1, stream_seq: 2)
                     ],
                     now: t0
                   )
        end)

      assert router_locks == expected_keys
      assert Repo.get!(RouterConnection, router_b).connection_id == "conn-b2"

      # Reverse-ordered peer batch must acquire locks in ascending router_ip order
      # while preserving per-router event sequence.
      peer_locks =
        capture_advisory_lock_keys(fn ->
          assert {:ok, 3} =
                   Projector.project_peer_events(
                     [
                       peer_evt(router_b, "198.51.100.90", 64_510, "up", "conn-b2", t0,
                         stream_seq: 10
                       ),
                       peer_evt(router_a, "198.51.100.91", 64_510, "up", "conn-a1", t0,
                         stream_seq: 10
                       ),
                       peer_evt(router_b, "198.51.100.90", 64_510, "down", "conn-b2", t1,
                         stream_seq: 11
                       )
                     ],
                     now: t0
                   )
        end)

      assert peer_locks == expected_keys
      assert [%{state: "down"}] = sessions_for_router(router_b)

      # Lapse cron must acquire locks in ascending router_ip order across stale routers.
      lapse_locks =
        capture_advisory_lock_keys(fn ->
          assert {:ok, count} =
                   Projector.lapse_stale_connections(
                     now: t_lapsed,
                     liveness_timeout_seconds: 120
                   )

          assert count >= 2
        end)

      assert Enum.filter(lapse_locks, &(&1 in expected_keys)) == expected_keys
    end
  end

  defp insert_device!(ip, opts \\ []) do
    uid = "sr:bmp-router-#{Ecto.UUID.generate()}"
    partition = Keyword.get(opts, :partition, "default")
    now = DateTime.utc_now()

    Repo.query!(
      """
      INSERT INTO platform.ocsf_devices (
        uid, ip, partition, hostname, type_id, is_available, created_time, modified_time, first_seen_time, last_seen_time
      )
      VALUES ($1, $2, $3, $4, 12, true, $5, $5, $5, $5)
      """,
      [uid, ip, partition, "router-#{ip}", now]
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

  defp router_evt(router_ip, conn_id, kind, ts, opts \\ []) do
    %{
      router_ip: router_ip,
      connection_id: conn_id,
      event: kind,
      timestamp: ts,
      stream_seq: Keyword.get(opts, :stream_seq),
      received_at: Keyword.get(opts, :received_at)
    }
  end

  defp peer_evt(router_ip, peer_ip, peer_asn, state, conn_id, ts, opts \\ []) do
    payload = %{
      "router_addr" => router_ip,
      "peer_type" => Keyword.get(opts, :peer_type, "global"),
      "peer_distinguisher" => Keyword.get(opts, :rd, ""),
      "peer_addr" => peer_ip,
      "peer_bgp_id" => peer_ip,
      "peer_asn" => peer_asn,
      "local_asn" => 64_510,
      "state" => state,
      "reason_code" => Keyword.get(opts, :reason_code),
      "reason" => Keyword.get(opts, :reason),
      "timestamp" => DateTime.to_iso8601(ts),
      "connection_id" => conn_id
    }

    {:ok, event} =
      Projector.parse_peer_event(payload,
        stream_seq: Keyword.get(opts, :stream_seq),
        received_at: Keyword.get(opts, :received_at)
      )

    event
  end

  defp capture_advisory_lock_keys(fun) when is_function(fun, 0) do
    owner = self()
    handler_id = "bmp-lock-order-#{System.unique_integer([:positive])}"
    {:ok, collector} = Agent.start_link(fn -> [] end)

    :ok =
      :telemetry.attach(
        handler_id,
        [:service_radar, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == owner and is_binary(metadata[:query]) and
               String.contains?(metadata[:query], "pg_advisory_xact_lock") do
            keys =
              case metadata[:params] do
                [keys, _shared] when is_list(keys) -> keys
                [key] when is_binary(key) -> [key]
                _ -> []
              end

            Agent.update(collector, &(&1 ++ keys))
          end
        end,
        nil
      )

    try do
      fun.()
      Agent.get(collector, & &1)
    after
      :telemetry.detach(handler_id)
      Agent.stop(collector)
    end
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
