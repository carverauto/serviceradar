defmodule ServiceRadar.EventWriter.Processors.EdgeRecordUnleasedSweepDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.Edge.Projectors.UnleasedSweepResults
  alias ServiceRadar.Edge.PublicationIdentity
  alias Serviceradar.Edge.V1.UnleasedSweepResultsBatchV1
  alias ServiceRadar.EventWriter.EdgeRecordDeadLetter
  alias ServiceRadar.EventWriter.EdgeRecordRefusedError
  alias ServiceRadar.EventWriter.EdgeRecordTransientError
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Ingestion.ResultIngestor
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.TestSupport.EdgeRecord.Common
  alias ServiceRadar.TestSupport.EdgeRecord.Ledger
  alias ServiceRadar.TestSupport.EdgeRecord.Sweep
  alias ServiceRadar.TestSupport.EdgeRecord.SweepFrame

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  defmodule FailingExecutionLookupRepo do
    @moduledoc false
    defdelegate get(queryable, id), to: Repo
    defdelegate query(sql, params), to: Repo
    defdelegate query!(sql, params), to: Repo
    defdelegate transaction(fun), to: Repo
    defdelegate rollback(value), to: Repo
    defdelegate insert_all(schema, entries, opts), to: Repo

    def one(%Ecto.Query{from: %{source: {"sweep_group_executions", _}}}) do
      raise DBConnection.ConnectionError, message: "transient execution lookup failure"
    end

    def one(queryable), do: Repo.one(queryable)
  end

  describe "ingest/4 of unleased sweep results records" do
    test "a fresh record ingests its hosts through the sweep results ingest under the authenticated agent" do
      frame = SweepFrame.build_unleased_sweep_frame(gateway_header: "gw-at-publish")

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      refute_received {:metrics_published, _subject, _body, _opts}
      assert Ledger.ledger_count(frame.record) == 1

      assert [
               %{
                 ip: "192.0.2.10",
                 status: :available,
                 open_ports: [22],
                 agent_id: agent_id,
                 sweep_group_id: group_id
               },
               %{ip: "192.0.2.11", status: unreached, open_ports: []}
             ] = Sweep.unleased_host_results(frame.execution_id)

      assert agent_id == frame.agent_id
      assert group_id == frame.group_id
      assert unreached != :available

      assert %{hosts_total: 2, hosts_available: 1} =
               Repo.get!(SweepGroupExecution, frame.execution_id)
    end

    test "a primary delivery holds its execution's lock until the transaction ends" do
      frame = SweepFrame.build_unleased_sweep_frame(gateway_header: "gw-at-publish")
      key = UnleasedSweepResults.execution_lock_key(Ecto.UUID.dump!(frame.execution_id))

      other_key =
        UnleasedSweepResults.execution_lock_key(Ecto.UUID.dump!(Ecto.UUID.generate()))

      refute Sweep.holds_advisory_xact_lock?(key)

      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Sweep.holds_advisory_xact_lock?(key)
      refute Sweep.holds_advisory_xact_lock?(other_key)
    end

    test "a redelivered record is a replay and ingests nothing again" do
      frame = SweepFrame.build_unleased_sweep_frame(gateway_header: "gw-at-publish")

      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)
      before = Repo.get!(SweepGroupExecution, frame.execution_id)

      assert {:ok, :replay} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert length(Sweep.unleased_host_results(frame.execution_id)) == 2
      assert Repo.get!(SweepGroupExecution, frame.execution_id) == before
      assert Ledger.ledger_count(frame.record) == 1
    end

    test "a late-fenced record is recorded and ingests nothing" do
      frame =
        SweepFrame.build_unleased_sweep_frame(
          delivery_mode: PublicationIdentity.mode_late_fenced()
        )

      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Ledger.ledger_count(frame.record) == 1
      assert Sweep.unleased_host_results(frame.execution_id) == []
      assert Repo.get(SweepGroupExecution, frame.execution_id) == nil
    end

    test "a record whose grant was revoked is refused and ingests nothing" do
      frame = SweepFrame.build_unleased_sweep_frame()

      assert {:ok, 1} = OutputGrants.revoke_agent(frame.agent_id, :identity_superseded)

      assert {:error, :output_grant_not_current} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Sweep.unleased_host_results(frame.execution_id) == []
      assert Repo.get(SweepGroupExecution, frame.execution_id) == nil
      assert Ledger.ledger_count(frame.record) == 0
    end

    test "a refused record is failed for the dead-letter on its first delivery, not acknowledged" do
      frame = SweepFrame.build_unleased_sweep_frame()
      assert {:ok, 1} = OutputGrants.revoke_agent(frame.agent_id, :identity_superseded)

      message = %{
        data: frame.record_bytes,
        metadata: %{
          headers: frame.headers,
          subject: "telemetry.edge-record.v1.bulk.p07",
          dead_letter_after: 20,
          max_deliver: -1
        }
      }

      assert {:incomplete, 0,
              [{^message, %EdgeRecordRefusedError{reason: :output_grant_not_current} = refused}]} =
               EdgeRecord.process_batch([message])

      assert EdgeRecordDeadLetter.due?(Map.put(message, :status, {:failed, refused}))
      assert Ledger.ledger_count(frame.record) == 0
    end

    test "a projected row count that disagrees with the hosts is refused" do
      frame = SweepFrame.build_unleased_sweep_frame()

      refused =
        Common.encode_frame(%{frame.record | projected_row_count: 1}, frame.batch, frame.slot)

      assert {:error, :unleased_sweep_row_count} =
               EdgeRecord.ingest(refused.record_bytes, refused.headers, Repo)

      assert Sweep.unleased_host_results(frame.execution_id) == []
      assert Ledger.ledger_count(refused.record) == 0
    end

    test "the publishing gateway header is the service state gateway id" do
      frame =
        SweepFrame.build_unleased_sweep_frame(gateway?: true, gateway_header: "gw-at-publish")

      assert frame.gateway_id != "gw-at-publish"

      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Sweep.network_sweep_gateway(frame.agent_id) == "gw-at-publish"
    end

    test "a record with no publishing gateway header uses the agent gateway column" do
      frame = SweepFrame.build_unleased_sweep_frame(gateway?: true)

      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Sweep.network_sweep_gateway(frame.agent_id) == frame.gateway_id
    end

    test "a record with no gateway header and no agent gateway is refused" do
      frame = SweepFrame.build_unleased_sweep_frame()

      assert {:error, :gateway_unknown} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Sweep.network_sweep_gateway(frame.agent_id) == nil
      assert Sweep.unleased_host_results(frame.execution_id) == []
      assert Repo.get(SweepGroupExecution, frame.execution_id) == nil
      assert Ledger.ledger_count(frame.record) == 0
    end

    test "a lookup that raises leaves the delivery failed for redelivery with no ledger row, and dead-letters at the stream threshold" do
      frame = SweepFrame.build_unleased_sweep_frame(gateway_header: "gw-at-publish")

      Repo.query!(
        "UPDATE platform.sweep_groups SET schedule_type = $1 WHERE id = $2::uuid",
        ["corrupt_schedule_type_for_6416_lookup_failure", Ecto.UUID.dump!(frame.group_id)]
      )

      message = %{
        data: frame.record_bytes,
        metadata: %{
          headers: frame.headers,
          subject: "telemetry.edge-record.v1.bulk.p07",
          dead_letter_after: 20,
          max_deliver: -1,
          jetstream_ack: %{
            stream: "TELEMETRY_EDGE_RECORD_V1_BULK",
            stream_sequence: 1,
            delivery_count: 1
          }
        }
      }

      assert {:incomplete, 0, [{^message, %RuntimeError{} = failure}]} =
               EdgeRecord.process_batch([message])

      assert failure.message =~ "corrupt_schedule_type_for_6416_lookup_failure"
      refute EdgeRecordDeadLetter.due?(Map.put(message, :status, {:failed, failure}))

      threshold_message = put_in(message, [:metadata, :jetstream_ack, :delivery_count], 20)
      assert EdgeRecordDeadLetter.due?(Map.put(threshold_message, :status, {:failed, failure}))

      assert Ledger.ledger_count(frame.record) == 0
      assert Ledger.delivery_slot_count(frame.record) == 0
      assert Sweep.unleased_host_results(frame.execution_id) == []
      assert Repo.get(SweepGroupExecution, frame.execution_id) == nil

      Repo.query!(
        "UPDATE platform.sweep_groups SET schedule_type = 'interval' WHERE id = $1::uuid",
        [Ecto.UUID.dump!(frame.group_id)]
      )

      exec_failure =
        assert_raise RuntimeError, ~r/transient execution lookup failure/, fn ->
          EdgeRecord.ingest(frame.record_bytes, frame.headers, FailingExecutionLookupRepo)
        end

      refute EdgeRecordDeadLetter.due?(Map.put(message, :status, {:failed, exec_failure}))
      assert Ledger.ledger_count(frame.record) == 0
      assert Ledger.delivery_slot_count(frame.record) == 0

      assert {:ok, 1} = EdgeRecord.process_batch([message])
      assert Ledger.ledger_count(frame.record) == 1
      assert length(Sweep.unleased_host_results(frame.execution_id)) == 2
    end

    test "quarantine-writing declines commit the ledger row, unresolved sweep groups retry, and permanent failures dead-letter on first delivery" do
      conflict_frame = SweepFrame.build_unleased_sweep_frame(gateway_header: "gw-at-publish")

      # An execution with this id already belongs to another agent, so the ingest declines
      # it as :conflicting_execution_reporter and writes a quarantine row instead.
      Ash.Seed.seed!(SweepGroupExecution, %{
        id: conflict_frame.execution_id,
        sweep_group_id: conflict_frame.group_id,
        agent_id: "conflicting-agent-#{System.unique_integer([:positive])}",
        status: :running,
        started_at: DateTime.utc_now()
      })

      conflict_message = %{
        data: conflict_frame.record_bytes,
        metadata: %{
          headers: conflict_frame.headers,
          subject: "telemetry.edge-record.v1.bulk.p07",
          dead_letter_after: 20,
          max_deliver: -1
        }
      }

      assert {:ok, 1} = EdgeRecord.process_batch([conflict_message])
      assert Ledger.ledger_count(conflict_frame.record) == 1
      assert Ledger.delivery_slot_count(conflict_frame.record) == 1
      assert Sweep.unleased_host_results(conflict_frame.execution_id) == []

      unresolved_frame = SweepFrame.build_unleased_sweep_frame(gateway_header: "gw-at-publish")

      Repo.query!(
        "DELETE FROM platform.sweep_groups WHERE id = $1::uuid",
        [Ecto.UUID.dump!(unresolved_frame.group_id)]
      )

      unresolved_message = %{
        data: unresolved_frame.record_bytes,
        metadata: %{
          headers: unresolved_frame.headers,
          subject: "telemetry.edge-record.v1.bulk.p07",
          dead_letter_after: 20,
          max_deliver: -1,
          jetstream_ack: %{
            stream: "TELEMETRY_EDGE_RECORD_V1_BULK",
            stream_sequence: 1,
            delivery_count: 1
          }
        }
      }

      assert {:incomplete, 0,
              [
                {^unresolved_message,
                 %EdgeRecordTransientError{reason: :unresolved_sweep_group} = transient}
              ]} = EdgeRecord.process_batch([unresolved_message])

      refute EdgeRecordDeadLetter.due?(Map.put(unresolved_message, :status, {:failed, transient}))
      assert Ledger.ledger_count(unresolved_frame.record) == 0
      assert Ledger.delivery_slot_count(unresolved_frame.record) == 0

      refused_frame = SweepFrame.build_unleased_sweep_frame(gateway_header: "gw-at-publish")

      Repo.query!(
        "DELETE FROM platform.partitions WHERE id = $1::uuid",
        [refused_frame.record.network_scope_id]
      )

      refused_message = %{
        data: refused_frame.record_bytes,
        metadata: %{
          headers: refused_frame.headers,
          subject: "telemetry.edge-record.v1.bulk.p07",
          dead_letter_after: 20,
          max_deliver: -1
        }
      }

      assert {:incomplete, 0,
              [
                {^refused_message,
                 %EdgeRecordRefusedError{reason: :sweep_partition_not_found} = refused}
              ]} = EdgeRecord.process_batch([refused_message])

      assert EdgeRecordDeadLetter.due?(Map.put(refused_message, :status, {:failed, refused}))
      assert Ledger.ledger_count(refused_frame.record) == 0
      assert Ledger.delivery_slot_count(refused_frame.record) == 0
    end
  end

  describe "unleased sweep results fidelity" do
    # The agent test TestUnleasedSweepFidelityFixture writes both fixtures: one legacy results
    # response and the unleased batch the agent converts it to. Its hosts: one ICMP reached with
    # an open and a closed port, one unreached, one TCP-only, and one the agent calls available
    # although no check it reports reached it.
    test "the legacy results JSON and its unleased batch write identical rows" do
      json = File.read!(Sweep.fidelity_fixture("unleased_sweep_fidelity_results.json"))

      batch =
        UnleasedSweepResultsBatchV1.decode(
          File.read!(Sweep.fidelity_fixture("unleased_sweep_fidelity_body.bin"))
        )

      assert UnleasedSweepResults.legacy_json(batch) == json

      frame = SweepFrame.build_unleased_sweep_frame(batch: batch, gateway?: true)

      legacy =
        Sweep.fidelity_rows(frame, fn ->
          assert :ok =
                   ResultIngestor.process_and_publish(%{
                     service_name: "network_sweep",
                     service_type: "sweep",
                     available: true,
                     message: json,
                     response_time: 0,
                     agent_id: frame.agent_id,
                     gateway_id: frame.gateway_id,
                     partition: frame.partition_slug,
                     authenticated_partition: frame.partition_slug,
                     source: "results",
                     kv_store_id: "",
                     timestamp: System.os_time(:second),
                     agent_timestamp: 1_780_000_000,
                     chunk_index: 0,
                     total_chunks: 1,
                     is_final: true
                   })
        end)

      edge =
        Sweep.fidelity_rows(frame, fn ->
          assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)
        end)

      assert length(legacy.hosts) == 4
      assert [_ | _] = legacy.service_states

      assert %{"192.0.2.12" => :available, "192.0.2.13" => :available} =
               Map.new(legacy.hosts, &{&1.ip, &1.status})

      assert edge == legacy
    end
  end
end
