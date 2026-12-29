defmodule ServiceRadar.SweepJobs.SweepResultsSeedContentionE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias ExUnit.CaptureLog
  alias ServiceRadar.Identity.IdentityCache
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  @tag sandbox: :unboxed
  test "competing sweeps cannot rewind heads or advance them on a conflicting IP owner", %{
    actor: actor,
    agent_id: agent_id
  } do
    ip = TestSupport.unique_device_ip()
    group = seed_sweep_group!(actor, "Sweep Concurrent Seed #{Ash.UUID.generate()}", ip, false)
    root = address_seed_uid(ip)
    second = Ids.reseeded_device_id(root)
    third = Ids.reseeded_device_id(second)
    fourth = Ids.reseeded_device_id(third)
    other = "sr:concurrent-owner-#{Ash.UUID.generate()}"

    on_exit(fn ->
      Repo.query!(
        """
        DELETE FROM platform.sweep_group_execution_versions
        WHERE version_source_id IN (
          SELECT id FROM platform.sweep_group_executions WHERE sweep_group_id = $1::text::uuid
        )
        """,
        [group.id]
      )

      Repo.query!(
        "DELETE FROM platform.sweep_group_versions WHERE version_source_id = $1::text::uuid",
        [group.id]
      )

      TestSupport.delete_device_fixtures!([root, second, third, fourth, other])
      Repo.query!("DELETE FROM platform.sweep_groups WHERE id = $1::text::uuid", [group.id])
      IdentityCache.delete(ip)
    end)

    seed = sweep_seed!(actor, group, agent_id, ip)
    retire_and_purge!(actor, seed)
    writers = for _ <- 1..2, do: start_sweep_writer!(actor, group, agent_id, ip)
    tasks = Enum.map(writers, &elem(&1, 0))
    backends = Enum.map(writers, &elem(&1, 1))

    assert {:ok, :ok} =
             Repo.transaction(fn ->
               Repo.query!(
                 "SELECT uid FROM platform.ocsf_devices WHERE uid = $1 FOR NO KEY UPDATE",
                 [root]
               )

               Enum.each(tasks, &send(&1.pid, :go))
               await_blocked_sweeps!(backends, System.monotonic_time(:millisecond) + 10_000)
               winner = sweep_seed!(actor, group, agent_id, ip)
               assert winner.uid == second
               retire_and_purge!(actor, winner)
               assert sweep_seed!(actor, group, agent_id, ip).uid == third
               :ok
             end)

    for task <- tasks, do: assert({:ok, _} = Task.await(task, 60_000))
    assert [device] = devices_at(actor, ip)
    assert device.uid == third
    assert include_deleted_device!(actor, root).metadata["_seed_successor"] == third

    ordinals =
      for uid <- [root, second, third] do
        %{rows: [[ordinal]]} =
          Repo.query!("SELECT ordinal FROM platform.device_fleet_ordinals WHERE uid = $1", [uid])

        ordinal
      end

    assert ordinals |> Enum.uniq() |> length() == 3
    assert revival_audit_rows(root) == []

    retire_and_purge!(actor, device)
    revision = identity_revision!(root)
    {loser, backend} = start_sweep_writer!(actor, group, agent_id, ip)

    assert {:ok, :ok} =
             Repo.transaction(fn ->
               Repo.query!(
                 "SELECT uid FROM platform.ocsf_devices WHERE uid = $1 FOR NO KEY UPDATE",
                 [root]
               )

               send(loser.pid, :go)
               await_blocked_sweeps!([backend], System.monotonic_time(:millisecond) + 10_000)

               Device
               |> Ash.Changeset.for_create(
                 :create,
                 %{uid: other, ip: ip, discovery_sources: ["netbox"]},
                 actor: actor
               )
               |> Ash.create!()

               :ok
             end)

    assert {:ok, _} = Task.await(loser, 60_000)
    assert [winner] = devices_at(actor, ip)
    assert winner.uid == other
    assert include_deleted_device!(actor, root).metadata["_seed_successor"] == third
    assert identity_revision!(root) == revision
    assert devices_with_uids(actor, [fourth]) == []

    assert %{rows: []} =
             Repo.query!("SELECT ordinal FROM platform.device_fleet_ordinals WHERE uid = $1", [
               fourth
             ])
  end

  test "a sweep logs and counts a seed uid collision with a moved live device once per state change",
       %{
         actor: actor,
         agent_id: agent_id
       } do
    unique_id = Ash.UUID.generate()
    old_ip = unique_ip("seed-collision-old-#{unique_id}")
    new_ip = unique_ip("seed-collision-new-#{unique_id}")
    group = seed_sweep_group!(actor, "Sweep Seed Collision #{unique_id}", old_ip)

    seed = sweep_seed!(actor, group, agent_id, old_ip)
    seed_uid = seed.uid
    assert seed_uid == address_seed_uid(old_ip)

    assert {:ok, _moved} =
             seed
             |> Ash.Changeset.for_update(:update, %{ip: new_ip}, actor: actor)
             |> Ash.update()

    handler_id = "seed-uid-collision-#{unique_id}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:serviceradar, :sweep, :seed, :uid_collision],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:seed_uid_collision, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {first_stats, first_log} =
      CaptureLog.with_log([level: :warning], fn ->
        assert {:ok, first_stats} = ingest_seed(actor, group, agent_id, old_ip)
        assert first_stats.devices_created == 0
        first_stats
      end)

    assert first_log =~
             "Seed uid #{seed_uid} derived for available unknown host #{old_ip} (partition default) " <>
               "collides with live device #{seed_uid} at #{new_ip}"

    assert Map.get(first_stats, :seed_uid_collisions, 0) == 1

    assert_receive {:seed_uid_collision, %{count: 1},
                    %{
                      ip: ^old_ip,
                      partition: "default",
                      seed_uid: ^seed_uid,
                      colliding_device_uid: ^seed_uid,
                      colliding_device_ip: ^new_ip
                    }}

    assert devices_at(actor, old_ip) == []

    {repeat_stats, repeat_log} =
      CaptureLog.with_log([level: :warning], fn ->
        assert {:ok, repeat_stats} = ingest_seed(actor, group, agent_id, old_ip)
        assert repeat_stats.devices_created == 0
        repeat_stats
      end)

    assert Map.get(repeat_stats, :seed_uid_collisions, 0) == 0
    refute repeat_log =~ "collides with live device"
    refute_receive {:seed_uid_collision, _, _}

    assert {:ok, down_stats} =
             ingest_report(actor, group.id, agent_id, unavailable_result(old_ip))

    assert Map.get(down_stats, :seed_uid_collisions, 0) == 0

    {retriggered_stats, retriggered_log} =
      CaptureLog.with_log([level: :warning], fn ->
        assert {:ok, retriggered_stats} = ingest_seed(actor, group, agent_id, old_ip)
        assert retriggered_stats.devices_created == 0
        retriggered_stats
      end)

    assert retriggered_log =~
             "Seed uid #{seed_uid} derived for available unknown host #{old_ip} (partition default) " <>
               "collides with live device #{seed_uid} at #{new_ip}"

    assert Map.get(retriggered_stats, :seed_uid_collisions, 0) == 1

    assert_receive {:seed_uid_collision, %{count: 1},
                    %{
                      ip: ^old_ip,
                      seed_uid: ^seed_uid,
                      colliding_device_uid: ^seed_uid,
                      colliding_device_ip: ^new_ip
                    }}
  end

  defp start_sweep_writer!(actor, group, agent_id, ip) do
    parent = self()

    task =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)

        try do
          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:sweep_backend, self(), backend})

          receive do
            :go -> ingest_seed(actor, group, agent_id, ip)
          end
        after
          Sandbox.checkin(Repo)
        end
      end)

    on_exit(fn ->
      ref = Process.monitor(task.pid)
      Process.exit(task.pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    end)

    pid = task.pid
    assert_receive {:sweep_backend, ^pid, backend}, 5_000
    {task, backend}
  end

  # A queued writer can wait behind another writer's tuple lock while that
  # writer waits for our transaction. Follow only these writers to our backend.
  defp await_blocked_sweeps!(backends, deadline) do
    %{rows: [[blocked]]} =
      Repo.query!(
        """
        WITH RECURSIVE waits(writer, pid, path) AS (
          SELECT pid, pid, ARRAY[pid]
          FROM unnest($1::int[]) AS writers(pid)
          UNION ALL
          SELECT waits.writer, blocker.pid, waits.path || blocker.pid
          FROM waits
          CROSS JOIN LATERAL unnest(pg_blocking_pids(waits.pid)) AS blocker(pid)
          WHERE blocker.pid = ANY($1::int[] || ARRAY[pg_backend_pid()])
            AND NOT blocker.pid = ANY(waits.path)
        )
        SELECT count(DISTINCT writer) = cardinality($1::int[])
        FROM waits
        WHERE pid = pg_backend_pid()
        """,
        [backends]
      )

    if !blocked do
      assert System.monotonic_time(:millisecond) < deadline,
             "sweep writers never reached the held identity fence"

      Process.sleep(10)
      await_blocked_sweeps!(backends, deadline)
    end
  end
end
