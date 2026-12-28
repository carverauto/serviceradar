defmodule ServiceRadar.EventWriter.Processors.EdgeRecordRollbackDbTest do
  use ServiceRadar.DataCase, async: true

  alias Ash.Error.Unknown.UnknownError
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.TestSupport.EdgeRecord.Common
  alias ServiceRadar.TestSupport.EdgeRecord.Lease
  alias ServiceRadar.TestSupport.EdgeRecord.Ledger

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "ingest/4 test hook" do
    # The projection records the sweep group's execution and creates the device
    # for an unknown answering host with Ash actions. Their notifications reach
    # the notifiers once the ledger transaction commits, and never from an
    # attempt that rolled back.
    test "a :before_commit hook that raises rolls the whole transaction back, notifications included" do
      %{record_bytes: record_bytes, headers: headers, record: record, batch: batch} =
        Lease.build_frame()

      hook = fn
        :before_commit, _event_id, _result -> raise "injected rollback"
        _point, _event_id, _result -> :ok
      end

      test_pid = self()

      notified = fn
        _event, _measurements, %{resource: resource, action: action}, _config
        when self() == test_pid and resource in [SweepGroup, Device] ->
          send(test_pid, {:notified, resource, action, Repo.in_transaction?()})

        _event, _measurements, _metadata, _config ->
          :ok
      end

      Common.with_telemetry([[:ash, :notifier, :stop]], notified, fn ->
        rollback_log =
          Common.capture_own_log(fn ->
            assert_raise RuntimeError, "injected rollback", fn ->
              EdgeRecord.ingest(record_bytes, headers, Repo, test_hook: hook)
            end
          end)

        refute rollback_log =~ "Missed"
        refute_received {:notified, _resource, _action, _in_transaction?}

        assert Ledger.ledger_count(record) == 0
        assert Ledger.delivery_slot_count(record) == 0
        assert Ledger.sweep_batch_slot_count(record, batch) == 0
        assert Repo.get(SweepGroupExecution, Ecto.UUID.cast!(batch.execution_id)) == nil

        # Nothing of the rolled-back attempt survives, so a redelivery commits.
        commit_log =
          Common.capture_own_log(fn ->
            assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)
          end)

        refute commit_log =~ "Missed"
        assert_received {:notified, SweepGroup, :record_execution, false}
        assert_received {:notified, Device, :create, false}
      end)

      assert Ledger.ledger_count(record) == 1

      assert %{last_run_at: %DateTime{}} =
               Repo.get!(SweepGroup, Ecto.UUID.cast!(batch.sweep_group_id))
    end

    test "inside an enclosing Ash transaction, notifications wait for that transaction to commit" do
      %{record_bytes: record_bytes, headers: headers, record: record, batch: batch} =
        Lease.build_frame()

      test_pid = self()

      notified = fn
        _event, _measurements, %{resource: resource, action: action}, _config
        when self() == test_pid and resource in [SweepGroup, Device] ->
          send(test_pid, {:notified, resource, action, Repo.in_transaction?()})

        _event, _measurements, _metadata, _config ->
          :ok
      end

      Common.with_telemetry([[:ash, :notifier, :stop]], notified, fn ->
        rollback_log =
          Common.capture_own_log(fn ->
            # Ash.transact/3 rolls back on {:error, reason} and returns the reason wrapped
            # as an Ash error.
            assert {:error, %UnknownError{error: abort_reason}} =
                     Ash.transact([SweepGroup], fn ->
                       assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)
                       refute_received {:notified, _resource, _action, _in_transaction?}
                       {:error, :outer_abort}
                     end)

            assert abort_reason =~ "outer_abort"
          end)

        refute rollback_log =~ "Missed"
        refute rollback_log =~ "dropped"
        refute_received {:notified, _resource, _action, _in_transaction?}
        assert Ledger.ledger_count(record) == 0

        commit_log =
          Common.capture_own_log(fn ->
            assert {:ok, _result} =
                     Ash.transact([SweepGroup], fn ->
                       assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)
                       refute_received {:notified, _resource, _action, _in_transaction?}
                       {:ok, :committed}
                     end)
          end)

        refute commit_log =~ "Missed"
        refute commit_log =~ "dropped"
        assert_received {:notified, SweepGroup, :record_execution, false}
        assert_received {:notified, Device, :create, false}
      end)

      assert Ledger.ledger_count(record) == 1
      assert Ledger.sweep_batch_slot_count(record, batch) == 1
    end

    test "the :transaction_result hook observes the committed outcome and the delivery-slot conflict" do
      %{record_bytes: record_bytes, headers: headers, record: record, slot: slot} =
        Lease.build_frame()

      test_pid = self()

      hook = fn point, event_id, result ->
        send(test_pid, {:edge_record_hook, point, event_id, result})
      end

      assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo, test_hook: hook)

      event_id = record.event_id
      assert_received {:edge_record_hook, :before_commit, ^event_id, {:ok, :inserted}}
      assert_received {:edge_record_hook, :transaction_result, ^event_id, {:ok, :inserted}}

      %{record_bytes: conflicting_bytes, headers: conflicting_headers, record: conflicting} =
        Lease.build_frame(slot: slot, host_octet: 42)

      assert {:error, {:delivery_slot_conflict, _existing}} =
               EdgeRecord.ingest(conflicting_bytes, conflicting_headers, Repo, test_hook: hook)

      conflicting_event_id = conflicting.event_id
      first_sha256 = :crypto.hash(:sha256, record_bytes)

      assert_received {:edge_record_hook, :transaction_result, ^conflicting_event_id,
                       {:error, {:delivery_slot_conflict, %{record_sha256: ^first_sha256}}}}

      refute_received {:edge_record_hook, :before_commit, ^conflicting_event_id, _result}
    end

    # A unique violation inside the transaction makes Ash roll the caller's transaction back with
    # the failed changeset as its value. That is a failed write, not a refusal: returned as an
    # `{:error, reason}` the record was acknowledged and its batch lost.
    test "a write an Ash action rolled the transaction back with raises, so the record is redelivered" do
      %{record_bytes: record_bytes, headers: headers, record: record} = Lease.build_frame()
      actor = SystemActor.system(:edge_record_test)
      uid = "sr:" <> Ash.UUID.generate()

      Device
      |> Ash.Changeset.for_create(:create, %{uid: uid}, actor: actor)
      |> Ash.create!()

      hook = fn
        :before_commit, _event_id, _result ->
          Device
          |> Ash.Changeset.for_create(:create, %{uid: uid}, actor: actor)
          |> Ash.create()

        _point, _event_id, _result ->
          :ok
      end

      assert_raise RuntimeError, ~r/^edge record transaction .* failed: /, fn ->
        EdgeRecord.ingest(record_bytes, headers, Repo, test_hook: hook)
      end

      assert Ledger.ledger_count(record) == 0
      assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)
    end
  end
end
