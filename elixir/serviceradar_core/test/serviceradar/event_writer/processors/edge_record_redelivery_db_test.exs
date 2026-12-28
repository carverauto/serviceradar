defmodule ServiceRadar.EventWriter.Processors.EdgeRecordRedeliveryDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Edge.PipelineStats
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepHostResult
  alias ServiceRadar.SweepJobs.SweepProducerAssignment
  alias ServiceRadar.TestSupport.EdgeRecord.Common
  alias ServiceRadar.TestSupport.EdgeRecord.Lease
  alias ServiceRadar.TestSupport.EdgeRecord.Ledger

  require Ecto.Query

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "ingest/3" do
    test "a ZSTD-compressed frame passes gateway admission and projects its decoded batch" do
      plain = Lease.build_frame()
      body = plain.record.payload
      frame_bytes = body |> :zstd.compress() |> IO.iodata_to_binary()

      compressed =
        Common.encode_frame(
          %{
            plain.record
            | compression: :EDGE_RECORD_COMPRESSION_ZSTD,
              payload: frame_bytes,
              encoded_size: byte_size(frame_bytes),
              uncompressed_size: byte_size(body),
              payload_sha256: :crypto.hash(:sha256, frame_bytes)
          },
          plain.batch,
          plain.slot
        )

      assert {:ok, :inserted} =
               EdgeRecord.ingest(compressed.record_bytes, compressed.headers, Repo)

      assert Ledger.sweep_batch_slot_count(compressed.record, compressed.batch) == 1

      execution_id = Ecto.UUID.cast!(compressed.batch.execution_id)

      assert [%{ip: "192.0.2.1", status: :available, open_ports: [443]}] =
               Repo.all(
                 Ecto.Query.from(h in SweepHostResult, where: h.execution_id == ^execution_id)
               )
    end

    test "forced redelivery of the exact same stored frame is an idempotent replay: no duplicate rows" do
      %{record_bytes: record_bytes, headers: headers, record: record, batch: batch} =
        Lease.build_frame()

      assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)
      before_versions = Ledger.host_result_versions(batch)
      assert [_] = before_versions

      # Force redelivery of the SAME stored bytes twice.
      assert {:ok, :replay} = EdgeRecord.ingest(record_bytes, headers, Repo)
      assert {:ok, :replay} = EdgeRecord.ingest(record_bytes, headers, Repo)

      assert Ledger.delivery_slot_count(record) == 1
      assert Ledger.ledger_count(record) == 1
      assert Ledger.sweep_batch_slot_count(record, batch) == 1
      assert Ledger.host_result_versions(batch) == before_versions

      assert %{hosts_total: 1, hosts_available: 1, hosts_failed: 0} =
               Repo.get!(SweepGroupExecution, Ecto.UUID.cast!(batch.execution_id))
    end

    test "microbatches finish only after all distinct planned hosts have results" do
      frame = Lease.build_frame(targets: ["192.0.2.0/30"])
      execution_id = Ecto.UUID.cast!(frame.batch.execution_id)

      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert %{status: :running, hosts_total: 4, hosts_available: 1} =
               Repo.get!(SweepGroupExecution, execution_id)

      repeated = Common.next_frame(frame, %{frame.batch | batch_sequence: 2})
      assert {:ok, :inserted} = EdgeRecord.ingest(repeated.record_bytes, repeated.headers, Repo)

      assert %{status: :running, hosts_available: 1, hosts_failed: 0} =
               Repo.get!(SweepGroupExecution, execution_id)

      [host] = frame.batch.hosts

      unavailable = %{
        host
        | address: <<192, 0, 2, 2>>,
          icmp: %{
            host.icmp
            | outcome: :SWEEP_MODE_OUTCOME_TIMED_OUT,
              target_reached: false,
              received: 0
          },
          tcp: %{host.tcp | outcome: :SWEEP_MODE_OUTCOME_FAILURE, open_count: 0},
          open_ports: []
      }

      hosts = [
        %{host | address: <<192, 0, 2, 0>>},
        unavailable,
        %{host | address: <<192, 0, 2, 3>>}
      ]

      finished = Common.next_frame(repeated, %{frame.batch | batch_sequence: 3, hosts: hosts})

      assert {:ok, :inserted} = EdgeRecord.ingest(finished.record_bytes, finished.headers, Repo)

      assert %{status: :completed, hosts_total: 4, hosts_available: 3, hosts_failed: 1} =
               Repo.get!(SweepGroupExecution, execution_id)

      assert %{status: :unavailable, open_ports: [], scanned_ports: [443]} =
               Repo.one!(
                 Ecto.Query.from(h in SweepHostResult,
                   where: h.execution_id == ^execution_id and h.ip == "192.0.2.2"
                 )
               )
    end

    test "source correlation and a changed assignment fence reject before domain writes" do
      frame = Lease.build_frame()
      mismatched = Common.next_frame(frame, %{frame.batch | execution_id: Common.random_uuid(7)})

      assert {:error, {:correlation, :context_id}} =
               EdgeRecord.ingest(mismatched.record_bytes, mismatched.headers, Repo)

      assert Ledger.ledger_count(mismatched.record) == 0

      assignment_id = Ecto.UUID.cast!(frame.record.producer_context.producer_assignment_id)

      Repo.update_all(
        Ecto.Query.from(a in SweepProducerAssignment, where: a.id == ^assignment_id),
        inc: [authority_epoch: 1]
      )

      assert {:error, :sweep_assignment_fenced} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Ledger.ledger_count(frame.record) == 0
      assert Repo.get(SweepGroupExecution, Ecto.UUID.cast!(frame.batch.execution_id)) == nil
    end

    test "signed range authority rejects changed targets and checks despite valid envelope hashes" do
      frame = Lease.build_frame(targets: ["192.0.2.0/30"])
      [host] = frame.batch.hosts
      [icmp, tcp] = frame.batch.tested_checks

      for {batch, reason} <- [
            {%{frame.batch | hosts: [%{host | address: <<192, 0, 2, 4>>}]},
             :sweep_target_outside_range},
            {%{frame.batch | tested_checks: [icmp, %{tcp | port: 8443}]},
             :sweep_check_set_mismatch}
          ] do
        altered = Common.next_frame(frame, batch)
        assert altered.record.production_capability == frame.record.production_capability
        assert altered.record.source_authorization == frame.record.source_authorization

        assert {:error, ^reason} = EdgeRecord.ingest(altered.record_bytes, altered.headers, Repo)
        assert Ledger.ledger_count(altered.record) == 0
        assert Ledger.delivery_slot_count(altered.record) == 0
        assert Repo.get(SweepGroupExecution, Ecto.UUID.cast!(batch.execution_id)) == nil
      end

      # The same persisted authority still admits its actual scheduled work.
      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert %{hosts_total: 4, hosts_available: 1} =
               Repo.get!(SweepGroupExecution, Ecto.UUID.cast!(frame.batch.execution_id))
    end

    test "an ingest failure fails only its own record, with nothing committed, and the redelivery projects once" do
      start_supervised!(PipelineStats)
      frame = Lease.build_frame()
      other = Lease.build_frame()
      execution_id = Ecto.UUID.cast!(frame.batch.execution_id)
      now = DateTime.utc_now()

      # The ingestor refuses an execution another reporter already owns. The
      # signed slot passed, so this stands in for any database-side ingest error.
      Repo.insert_all(SweepGroupExecution, [
        %{
          id: execution_id,
          sweep_group_id: Ecto.UUID.cast!(frame.batch.sweep_group_id),
          agent_id: "agent-other-#{System.unique_integer([:positive])}",
          status: :running,
          inserted_at: now,
          updated_at: now
        }
      ])

      message = %{data: frame.record_bytes, metadata: %{headers: frame.headers}}
      other_message = %{data: other.record_bytes, metadata: %{headers: other.headers}}

      # The record after the failing one is ingested and is not handed back for redelivery.
      assert {:incomplete, 1, [{^message, %RuntimeError{}}]} =
               EdgeRecord.process_batch([message, other_message])

      assert %{failed: 1, projected: 1} = Ledger.contract_counts(frame.record)

      assert Ledger.ledger_count(other.record) == 1
      assert Ledger.ledger_count(frame.record) == 0
      assert Ledger.delivery_slot_count(frame.record) == 0
      assert Ledger.sweep_batch_slot_count(frame.record, frame.batch) == 0

      assert Repo.all(
               Ecto.Query.from(a in DeviceAgentAvailability,
                 where: a.execution_id == ^execution_id
               )
             ) == []

      Repo.delete_all(Ecto.Query.from(e in SweepGroupExecution, where: e.id == ^execution_id))

      assert {:ok, 1} = EdgeRecord.process_batch([message])
      assert Ledger.ledger_count(frame.record) == 1
      assert %{failed: 1, projected: 2} = Ledger.contract_counts(frame.record)

      assert %{status: :completed, hosts_total: 1, hosts_available: 1, hosts_failed: 0} =
               Repo.get!(SweepGroupExecution, execution_id)

      assert {:ok, :replay} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      # A redelivered record the ledger already holds writes no domain rows, so it is not projected.
      assert {:ok, 1} = EdgeRecord.process_batch([message])
      assert %{failed: 1, projected: 2} = Ledger.contract_counts(frame.record)

      assert [%{ip: "192.0.2.1"}] =
               Repo.all(
                 Ecto.Query.from(h in SweepHostResult, where: h.execution_id == ^execution_id)
               )
    end

    test "a conflicting frame that reuses the same delivery slot with different bytes fails distinctly and leaves the first binding immutable" do
      %{record_bytes: record_bytes, headers: headers, record: record, slot: slot} =
        Lease.build_frame()

      assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)
      original_binding = Ledger.delivery_slot_row(record)

      # Same slot (network scope/agent/spool/sequence), different host content
      # -> different payload -> different semantic digest -> different
      # record_sha256, exactly the "differs only in record content" fixture
      # group C describes.
      %{record_bytes: conflicting_bytes, headers: conflicting_headers} =
        Lease.build_frame(slot: slot, host_octet: 42)

      assert {:error, {:delivery_slot_conflict, existing}} =
               EdgeRecord.ingest(conflicting_bytes, conflicting_headers, Repo)

      assert existing.record_sha256 == :crypto.hash(:sha256, record_bytes)
      assert Ledger.delivery_slot_row(record) == original_binding
      assert Ledger.delivery_slot_count(record) == 1
      assert Ledger.ledger_count(record) == 1
    end

    test "a different event_id with a different digest bound to the same event_id fails as an event_id conflict" do
      %{record_bytes: record_bytes, headers: headers, record: record, slot: slot} =
        Lease.build_frame()

      assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)

      # A distinct delivery slot (fresh spool/sequence) from the same agent
      # claiming the SAME event_id, but with different content -> different
      # semantic digest.
      %{record_bytes: reused_event_bytes, headers: reused_event_headers} =
        Lease.build_frame(
          network_scope_id: record.network_scope_id,
          agent_id: slot.authenticated_agent_id,
          event_id: record.event_id,
          host_octet: 7
        )

      assert {:error, {:event_id_conflict, existing}} =
               EdgeRecord.ingest(reused_event_bytes, reused_event_headers, Repo)

      assert existing.semantic_envelope_sha256 == record.semantic_envelope_sha256
      assert Ledger.ledger_count(record) == 1
      # The rejected frame's own (fresh) delivery slot is rolled back along
      # with the rest of its transaction -- it never becomes an orphaned
      # binding for content that was never admitted.
      assert Ledger.delivery_slot_count(record) == 1
    end
  end
end
