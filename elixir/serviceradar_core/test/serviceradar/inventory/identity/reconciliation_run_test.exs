defmodule ServiceRadar.Inventory.Identity.ReconciliationRunTest do
  @moduledoc """
  Integration coverage for the reconciliation run record (GitHub #4229).

  The stats map existed before this record did; it was logged and dropped. What
  these tests hold in place is the part that made the drop expensive:

  - a run that completes is recorded, with the configured cap and whether it was
    reached -- neither of which is derivable afterwards from anything else
  - a run that RAISES is recorded too. The rescue clause used to leave one
    `Logger.warning` and a `{:error, reason}` return, which in a restarted pod is
    no trace at all
  - a failure to write the record never fails the sweep. An audit that can reject
    the operation it observes gives somebody a motive to switch it off
  - retention prunes only what is outside the window
  """

  use ServiceRadar.DataCase, async: false

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.DuplicateSweep
  alias ServiceRadar.Inventory.Identity.ReconciliationRun
  alias ServiceRadar.Jobs.JobSchedule
  alias ServiceRadar.Repo

  require Ash.Query

  @moduletag :integration

  defp actor, do: SystemActor.system(:identity_reconciliation)

  defp runs do
    ReconciliationRun
    |> Ash.Query.for_read(:recent, %{}, actor: actor())
    |> Ash.read!()
  end

  defp insert_run(attrs) do
    ReconciliationRun.record!(
      Map.merge(
        %{
          run_id: Ash.UUID.generate(),
          started_at: DateTime.utc_now(),
          completed_at: DateTime.utc_now(),
          duration_ms: 10,
          status: :completed,
          max_merges_configured: 200
        },
        attrs
      ),
      actor: actor()
    )
  end

  describe "a completed run" do
    test "is recorded with the counters the run computed" do
      before = length(runs())

      assert {:ok, stats} = DuplicateSweep.reconcile_duplicates(actor: actor())

      recorded = runs()
      assert length(recorded) == before + 1

      [run | _] = recorded
      assert run.status == :completed
      assert run.merges == stats.merges
      assert run.errors == stats.errors
      assert run.duplicate_identifier_count == stats.duplicate_identifier_count
      assert run.blocked_components == stats.blocked_components
      assert run.largest_blocked_component == stats.largest_blocked_component
      assert run.blocked_merges == stats.blocked_merges
      assert run.blocked_unchanged == stats.blocked_unchanged
      assert run.succession_merges == stats.succession_merges
      assert run.succession_reviews == stats.succession_reviews
      assert run.successions_skipped == stats.successions_skipped
      assert run.successions_deferred == stats.successions_deferred
      assert run.max_successions_configured == stats.max_successions_configured
      assert is_integer(run.duration_ms)
      assert run.trigger == :scheduled
    end

    test "records the configured caps and that the run stayed under the merge cap" do
      opts = [actor: actor(), max_merges: 5, max_successions: 3]
      assert {:ok, stats} = DuplicateSweep.reconcile_duplicates(opts)

      [run | _] = runs()
      assert run.max_merges_configured == 5
      assert stats.max_merges_configured == 5
      assert run.max_successions_configured == 3
      # An empty fixture performs no merges, so the cap cannot have been hit.
      refute run.merge_cap_reached
      refute stats.merge_cap_reached
    end

    test "carries the trigger and job schedule the caller supplied" do
      assert {:ok, _stats} =
               DuplicateSweep.reconcile_duplicates(
                 actor: actor(),
                 trigger: :manual,
                 job_schedule_id: 99
               )

      [run | _] = runs()
      assert run.trigger == :manual
      assert run.job_schedule_id == 99
    end
  end

  describe "a run that raises" do
    test "is recorded as failed with an error summary, not silently absent" do
      before = length(runs())
      handler_id = "reconciliation-stage-error-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach(
        handler_id,
        [:serviceradar, :identity_reconciler, :stage],
        fn event, measurements, metadata, _config ->
          send(parent, {:stage_event, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      # Force the collection stage to raise the way a database error would.
      assert {:error, reason} =
               with_failing_collection(fn ->
                 DuplicateSweep.reconcile_duplicates(actor: actor())
               end)

      assert reason.stage == :collect_duplicate_candidates
      assert reason.scan == :duplicate_identifier_groups
      assert reason.sqlstate == "42P01"
      assert is_integer(reason.duration_ms)

      assert_receive {:stage_event, [:serviceradar, :identity_reconciler, :stage],
                      %{duration_ms: scan_ms},
                      %{
                        stage: :collect_duplicate_candidates,
                        scan: :duplicate_identifier_groups,
                        status: :error,
                        sqlstate: "42P01"
                      }}

      assert is_integer(scan_ms)

      assert_receive {:stage_event, [:serviceradar, :identity_reconciler, :stage],
                      %{duration_ms: stage_ms},
                      %{stage: :collect_duplicate_candidates, status: :error} = stage_metadata}

      refute Map.has_key?(stage_metadata, :scan)
      assert stage_metadata.sqlstate == "42P01"
      assert is_integer(stage_ms)

      refute_received {:stage_event, _, _, %{scan: :duplicate_identifier_groups, status: :error}}

      recorded = runs()
      assert length(recorded) == before + 1

      [run | _] = recorded
      assert run.status == :failed
      assert is_binary(run.error_summary)
      assert run.error_summary =~ "stage=collect_duplicate_candidates.duplicate_identifier_groups"
      assert run.error_summary =~ "sqlstate=42P01"
      assert run.error_summary =~ "duration_ms="
    end

    test "JobSchedule returns an error and does not advance last_enqueued_at on failure" do
      previous_ts = DateTime.utc_now() |> DateTime.shift(hour: -1) |> DateTime.truncate(:second)
      job_key = "device_identity_reconciliation"

      case_result =
        case JobSchedule.get_by_job_key(job_key, actor: actor()) do
          {:ok, %JobSchedule{} = existing} ->
            existing

          _ ->
            JobSchedule
            |> Ash.Changeset.for_create(:create, %{
              job_key: job_key,
              cron: "*/5 * * * *",
              enabled: true
            })
            |> Ash.create!(actor: actor())
        end

      schedule =
        case_result
        |> Ash.Changeset.for_update(:update_last_enqueued, %{last_enqueued_at: previous_ts})
        |> Ash.update!(actor: actor())

      before = length(runs())

      assert {:error, _error} =
               with_failing_collection(fn ->
                 schedule
                 |> Ash.Changeset.for_update(:run_identity_reconciliation, %{})
                 |> Ash.update(actor: actor())
               end)

      assert {:ok, reloaded} = JobSchedule.get_by_job_key(job_key, actor: actor())
      assert DateTime.compare(reloaded.last_enqueued_at, previous_ts) == :eq

      recorded = runs()
      assert length(recorded) == before + 1
      assert hd(recorded).status == :failed
    end
  end

  describe "recording never fails the sweep" do
    test "a run still returns its stats when the record cannot be written" do
      # Drop the table out from under the writer. The sweep must still succeed;
      # a missing diagnostic beats a blocked reconciliation.
      # try/after, not on_exit: the sandbox transaction rolls back before
      # on_exit runs, so the rename would already be undone and the restore
      # would fail against a table that is no longer renamed.
      Repo.query!("ALTER TABLE platform.identity_reconciliation_runs RENAME TO _runs_hidden")

      try do
        assert {:ok, stats} = DuplicateSweep.reconcile_duplicates(actor: actor())
        assert is_integer(stats.merges)
      after
        Repo.query!("ALTER TABLE platform._runs_hidden RENAME TO identity_reconciliation_runs")
      end
    end
  end

  describe "retention" do
    test "prunes runs outside the window and keeps the ones inside it" do
      old_id = Ash.UUID.generate()
      recent_id = Ash.UUID.generate()

      insert_run(%{run_id: old_id, started_at: DateTime.shift(DateTime.utc_now(), day: -90)})
      insert_run(%{run_id: recent_id, started_at: DateTime.shift(DateTime.utc_now(), day: -1)})

      assert {:ok, _stats} = DuplicateSweep.reconcile_duplicates(actor: actor())

      remaining =
        Repo.all(
          from(r in "identity_reconciliation_runs",
            prefix: "platform",
            select: type(r.run_id, :binary_id)
          )
        )

      refute old_id in remaining, "a run older than the retention window survived"
      assert recent_id in remaining, "a run inside the retention window was pruned"
    end
  end

  # Each candidate query is executed against seeded rows. The expected pairs come from the
  # DIRE identity rules: an agent runs on exactly one host and a tombstone is not an anchor;
  # a hardware MAC sibling differs only in the IEEE U/L bit (0x02 of the first octet), never
  # pairs a device with itself or across partitions, and never uses an all-zero or broadcast
  # address; an interface-table MAC proves a chassis only when both devices claim each
  # other's anchor in one partition with universally administered MACs; a column MAC
  # corroborates only when it is universal, not reserved, and current on its owner.
  describe "candidate queries against seeded rows" do
    test "agent anchors group live siblings and skip single or tombstoned anchors" do
      shared = "dire-agent-#{unique()}"
      tombstoned = "dire-agent-#{unique()}"
      single = "dire-agent-#{unique()}"

      first = device!(agent_id: shared)
      second = device!(agent_id: shared)
      _live = device!(agent_id: tombstoned)
      _dead = device!(agent_id: tombstoned, deleted: true)
      _alone = device!(agent_id: single)

      rows =
        DuplicateSweep.agent_anchor_sibling_groups_query()
        |> Repo.all()
        |> Enum.filter(fn {agent_id, _uids} -> agent_id in [shared, tombstoned, single] end)
        |> Enum.map(fn {agent_id, uids} -> {agent_id, Enum.sort(uids)} end)

      assert rows == [{shared, Enum.sort([first, second])}]
    end

    test "hardware MAC siblings pair across the U/L bit once, within one partition" do
      partition = partition()
      other_partition = partition()
      station = station()

      universal = device!(partition: partition)
      local = device!(partition: partition)
      register_mac!(universal, "00" <> station, partition)
      register_mac!(local, "02" <> station, partition)

      both_sides = device!(partition: partition)
      own_station = station()
      register_mac!(both_sides, "00" <> own_station, partition)
      register_mac!(both_sides, "02" <> own_station, partition)

      split_station = station()
      here = device!(partition: partition)
      there = device!(partition: other_partition)
      register_mac!(here, "00" <> split_station, partition)
      register_mac!(there, "02" <> split_station, other_partition)

      zero = device!(partition: partition)
      zero_sibling = device!(partition: partition)
      register_mac!(zero, "000000000000", partition)
      register_mac!(zero_sibling, "020000000000", partition)

      broadcast_sibling = device!(partition: partition)
      broadcast = device!(partition: partition)
      register_mac!(broadcast_sibling, "FDFFFFFFFFFF", partition)
      register_mac!(broadcast, "FFFFFFFFFFFF", partition)

      rows =
        DuplicateSweep.hardware_mac_sibling_groups_query()
        |> Repo.all()
        |> Enum.filter(fn {row_partition, _mac, _a, _b} ->
          row_partition in [partition, other_partition]
        end)

      assert rows == [{partition, "00" <> station, universal, local}]
    end

    test "interface MACs prove a chassis only through a reciprocal universal claim" do
      partition = partition()
      other_partition = partition()

      {lan, lan_mac} = anchored!(partition, "00")
      {wan, wan_mac} = anchored!(partition, "00")
      interface_mac!(lan, wan_mac, partition)
      interface_mac!(wan, lan_mac, partition)

      {reporter, _reporter_mac} = anchored!(partition, "00")
      {_target, target_mac} = anchored!(partition, "00")
      interface_mac!(reporter, target_mac, partition)

      {host, host_mac} = anchored!(partition, "02")
      {guest, guest_mac} = anchored!(partition, "02")
      interface_mac!(host, guest_mac, partition)
      interface_mac!(guest, host_mac, partition)

      {near, near_mac} = anchored!(partition, "00")
      {far, far_mac} = anchored!(other_partition, "00")
      interface_mac!(near, far_mac, partition)
      interface_mac!(far, near_mac, other_partition)

      partitions = [partition, other_partition]

      rows =
        DuplicateSweep.interface_mac_chassis_groups_query()
        |> Repo.all()
        |> Enum.filter(fn row -> elem(row, 3) in partitions or elem(row, 4) in partitions end)

      assert Enum.sort(rows) ==
               Enum.sort([
                 {wan_mac, lan, wan, partition, partition, partition, partition},
                 {lan_mac, wan, lan, partition, partition, partition, partition}
               ])

      groups = DuplicateSweep.interface_mac_chassis_groups_from_rows(rows)

      assert [{{^partition, :interface_mac_chassis, evidence}, members}] = groups
      assert evidence == Enum.min([lan_mac, wan_mac])
      assert MapSet.equal?(members, MapSet.new([lan, wan]))
    end

    test "column MACs corroborate only universal, unreserved, current owner MACs" do
      partition = partition()

      current = "00" <> station()
      carrier = device!(partition: partition, mac: colon(current))
      owner = device!(partition: partition, mac: colon(current))
      register_mac!(owner, current, partition)

      _zero_carrier = device!(partition: partition, mac: "00:00:00:00:00:00")
      zero_owner = device!(partition: partition, mac: "00:00:00:00:00:00")
      register_mac!(zero_owner, "000000000000", partition)

      local = "02" <> station()
      _local_carrier = device!(partition: partition, mac: colon(local))
      local_owner = device!(partition: partition, mac: colon(local))
      register_mac!(local_owner, local, partition)

      historical = "00" <> station()
      _historical_carrier = device!(partition: partition, mac: colon(historical))
      moved_owner = device!(partition: partition, mac: colon("00" <> station()))
      register_mac!(moved_owner, historical, partition)

      rows =
        DuplicateSweep.column_mac_groups_query()
        |> Repo.all()
        |> Enum.filter(fn row -> elem(row, 3) == partition end)

      assert [{^current, ^carrier, ^owner, ^partition, ^partition, ^partition, _owner_mac}] =
               rows

      groups = DuplicateSweep.column_mac_groups_from_rows(rows)

      assert [{{^partition, :mac_column, ^current}, members}] = groups
      assert MapSet.equal?(members, MapSet.new([carrier, owner]))
    end
  end

  defp unique, do: System.unique_integer([:positive, :monotonic])

  defp partition, do: "dire-test-#{unique()}"

  # Ten hex digits under the IANA OUI (00-00-5E); the caller supplies the first octet, which
  # carries the U/L bit.
  defp station do
    "005E" <> String.pad_leading(Integer.to_string(rem(unique(), 0xFFFFFF), 16), 6, "0")
  end

  defp colon(mac) do
    mac
    |> String.graphemes()
    |> Enum.chunk_every(2)
    |> Enum.map_join(":", &Enum.join/1)
  end

  defp device!(opts) do
    uid = "sr:" <> Ecto.UUID.generate()

    Device
    |> Ash.Changeset.for_create(:create, %{
      uid: uid,
      hostname: "dire-candidate-test",
      partition: Keyword.get(opts, :partition, "default"),
      mac: Keyword.get(opts, :mac)
    })
    |> Ash.create!(actor: actor())

    Repo.query!(
      """
      UPDATE platform.ocsf_devices
      SET agent_id = $2, deleted_at = CASE WHEN $3 THEN now() ELSE NULL END
      WHERE uid = $1
      """,
      [uid, Keyword.get(opts, :agent_id), Keyword.get(opts, :deleted, false)]
    )

    uid
  end

  defp register_mac!(uid, mac, partition) do
    DeviceIdentifier
    |> Ash.Changeset.for_create(:register, %{
      device_id: uid,
      identifier_type: :mac,
      identifier_value: mac,
      partition: partition,
      source: "test"
    })
    |> Ash.create!(actor: actor())
  end

  defp anchored!(partition, first_octet) do
    mac = first_octet <> station()
    uid = device!(partition: partition)
    register_mac!(uid, mac, partition)
    {uid, mac}
  end

  defp interface_mac!(uid, mac, partition) do
    Repo.query!(
      """
      INSERT INTO platform.device_interface_macs (device_id, mac, partition, first_seen, last_seen)
      VALUES ($1, $2, $3, now(), now())
      """,
      [uid, mac, partition]
    )
  end

  # The sweep's first stage reads `device_identifiers`; renaming it makes that
  # read raise, which is the closest honest stand-in for the database errors the
  # rescue clause exists to catch.
  defp with_failing_collection(fun) do
    Repo.query!("ALTER TABLE platform.device_identifiers RENAME TO _identifiers_hidden")

    try do
      fun.()
    after
      Repo.query!("ALTER TABLE platform._identifiers_hidden RENAME TO device_identifiers")
    end
  end
end
