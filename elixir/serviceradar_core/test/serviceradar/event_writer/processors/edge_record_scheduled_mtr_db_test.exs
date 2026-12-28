defmodule ServiceRadar.EventWriter.Processors.EdgeRecordScheduledMtrDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.Edge.PublicationIdentity
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Observability.MtrMetricsIngestor
  alias ServiceRadar.Observability.ServiceStateRegistry
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport.EdgeRecord.Common
  alias ServiceRadar.TestSupport.EdgeRecord.Ledger
  alias ServiceRadar.TestSupport.EdgeRecord.ScheduledMtr
  alias ServiceRadar.TestSupport.EdgeRecord.TraceFrame

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "ingest/4 of scheduled MTR trace records" do
    test "a fresh record ingests its trace and hops under the authenticated agent and updates service state" do
      frame = TraceFrame.build_scheduled_mtr_frame(gateway_header: "gw-mtr-publish")

      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Ledger.ledger_count(frame.record) == 1
      assert ScheduledMtr.mtr_trace_gateway(frame.agent_id) == "gw-mtr-publish"

      assert [
               %{
                 id: trace_id,
                 agent_id: agent_id,
                 gateway_id: "gw-mtr-publish",
                 check_id: "mtr-check-01",
                 check_name: "Synthetic Edge Core Link",
                 device_id: "sr:0197f8a0-0000-7000-8000-000000000001",
                 target: "target.example.com",
                 target_ip: "192.0.2.10",
                 target_reached: true,
                 total_hops: 2,
                 probed_hops: 4,
                 last_responding_hop: 2,
                 protocol: "tcp",
                 tcp_port: 443,
                 tcp_handshake_ttl: 64,
                 tcp_handshake_attempts: 3,
                 tcp_syn_sent: 4,
                 tcp_synack_received: 3,
                 tcp_server_response_us: 3100
               }
             ] = ScheduledMtr.mtr_traces_for(frame.trace_uuid)

      assert trace_id == frame.trace_uuid
      assert agent_id == frame.agent_id

      assert [
               %{hop_number: 1, addr: "198.51.100.1", reply_time_exceeded: 10, reply_synack: 0},
               %{
                 hop_number: 2,
                 addr: "192.0.2.10",
                 unreachable_code: 3,
                 reply_unreachable: 1,
                 reply_synack: 8
               }
             ] = ScheduledMtr.mtr_hops_for(frame.trace_uuid)
    end

    test "a redelivered record is a replay and ingests no duplicate trace or hop rows" do
      frame = TraceFrame.build_scheduled_mtr_frame(gateway_header: "gw-mtr-publish")

      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)
      assert {:ok, :replay} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert length(ScheduledMtr.mtr_traces_for(frame.trace_uuid)) == 1
      assert length(ScheduledMtr.mtr_hops_for(frame.trace_uuid)) == 2
      assert Ledger.ledger_count(frame.record) == 1
    end

    test "a late-fenced record is recorded and ingests nothing" do
      frame =
        TraceFrame.build_scheduled_mtr_frame(
          delivery_mode: PublicationIdentity.mode_late_fenced()
        )

      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Ledger.ledger_count(frame.record) == 1
      assert ScheduledMtr.mtr_traces_for(frame.trace_uuid) == []
      assert ScheduledMtr.mtr_hops_for(frame.trace_uuid) == []
    end

    test "a record whose grant was revoked is refused and ingests nothing" do
      frame = TraceFrame.build_scheduled_mtr_frame(gateway_header: "gw-mtr-publish")

      assert {:ok, 1} = OutputGrants.revoke_agent(frame.agent_id, :identity_superseded)

      assert {:error, :output_grant_not_current} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert ScheduledMtr.mtr_traces_for(frame.trace_uuid) == []
      assert ScheduledMtr.mtr_hops_for(frame.trace_uuid) == []
      assert Ledger.ledger_count(frame.record) == 0
    end

    test "a projected row count that disagrees with the traces is refused" do
      frame = TraceFrame.build_scheduled_mtr_frame(gateway_header: "gw-mtr-publish")

      refused =
        Common.encode_frame(%{frame.record | projected_row_count: 2}, frame.batch, frame.slot)

      assert {:error, :scheduled_mtr_row_count} =
               EdgeRecord.ingest(refused.record_bytes, refused.headers, Repo)

      assert ScheduledMtr.mtr_traces_for(frame.trace_uuid) == []
      assert Ledger.ledger_count(refused.record) == 0
    end

    test "a record with no gateway header and no agent gateway is refused" do
      frame = TraceFrame.build_scheduled_mtr_frame()

      assert {:error, :gateway_unknown} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert ScheduledMtr.mtr_traces_for(frame.trace_uuid) == []
      assert Ledger.ledger_count(frame.record) == 0
    end
  end

  describe "scheduled MTR trace fidelity" do
    test "a scheduled MTR trace batch and the legacy JSON ingestor write identical trace and hop rows" do
      frame = TraceFrame.build_scheduled_mtr_frame(gateway?: true)

      status = %{
        service_name: "mtr_traces",
        service_type: "mtr",
        available: true,
        message: Jason.encode!(frame.legacy_payload),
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
      }

      legacy =
        ScheduledMtr.mtr_fidelity_rows(frame, fn ->
          assert :ok =
                   MtrMetricsIngestor.ingest(frame.legacy_payload, status, skip_existing: true)

          assert :ok = ServiceStateRegistry.upsert_from_status_strict(status)
        end)

      edge =
        ScheduledMtr.mtr_fidelity_rows(frame, fn ->
          assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)
        end)

      assert length(legacy.traces) == 1
      assert length(legacy.hops) == 2
      assert [_ | _] = legacy.service_states
      assert edge == legacy
    end
  end
end
