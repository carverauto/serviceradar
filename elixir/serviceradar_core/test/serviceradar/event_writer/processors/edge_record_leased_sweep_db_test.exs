defmodule ServiceRadar.EventWriter.Processors.EdgeRecordLeasedSweepDbTest do
  @moduledoc """
  Real-Postgres coverage for the idempotent CNPG transaction (task 0.12 group
  C): a forced redelivery of the same stored frame must be a no-op replay
  (never a duplicate row), and a conflicting frame that reuses the same
  delivery slot with different bytes must fail with a distinct outcome while
  leaving the first binding immutable.

  Synthetic scheduled leases and wire-encoded records drive the EventWriter
  ingestion boundary against a real database, including sweep history,
  execution progress, discovery and availability. The composed transport path
  is owned by integration_tests/edge_record.
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.PublicationIdentity
  alias ServiceRadar.Edge.SweepHostGauges
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Infrastructure.Partition
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Observability.ServiceState
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepExecutionSlot
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepHostResult
  alias ServiceRadar.TestSupport.EdgeRecord.Lease
  alias ServiceRadar.TestSupport.EdgeRecord.Ledger

  require Ecto.Query

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "ingest/3" do
    test "a fresh frame commits one ledger row, one delivery-slot binding, one sweep-batch-slot binding, and its sweep domain rows" do
      %{record_bytes: record_bytes, headers: headers, record: record, batch: batch} =
        Lease.build_frame()

      assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)

      assert Ledger.ledger_row(record) == %{
               semantic_envelope_sha256: record.semantic_envelope_sha256,
               record_sha256: :crypto.hash(:sha256, record_bytes)
             }

      assert Ledger.delivery_slot_count(record) == 1
      assert Ledger.sweep_batch_slot_count(record, batch) == 1

      execution_id = Ecto.UUID.cast!(batch.execution_id)

      assert [%{ip: "192.0.2.1", status: :available, open_ports: [443], scanned_ports: [443]}] =
               Repo.all(
                 Ecto.Query.from(h in SweepHostResult, where: h.execution_id == ^execution_id)
               )

      assert %{status: :completed, hosts_total: 1, hosts_available: 1, hosts_failed: 0} =
               Repo.get!(SweepGroupExecution, execution_id)

      partition = Repo.get!(Partition, Ecto.UUID.cast!(record.network_scope_id)).slug

      device =
        Repo.one!(
          Ecto.Query.from(d in Device, where: d.partition == ^partition and d.ip == "192.0.2.1")
        )

      assert device.is_available
      assert "sweep" in device.discovery_sources

      assert %{is_available: true, open_ports: [443], execution_id: ^execution_id} =
               Repo.one!(
                 Ecto.Query.from(a in DeviceAgentAvailability, where: a.device_uid == ^device.uid)
               )
    end

    test "a leased sweep batch records the agent's network_sweep service state" do
      %{record_bytes: record_bytes, headers: headers, batch: batch, slot: slot} =
        Lease.build_frame(gateway_header: "gw-sweep-publish")

      assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)

      agent_id = slot.authenticated_agent_id

      assert [
               %ServiceState{
                 gateway_id: "gw-sweep-publish",
                 available: true,
                 message: "1 of 1 swept hosts available; sweep complete",
                 details: details
               }
             ] =
               Repo.all(
                 Ecto.Query.from(s in ServiceState,
                   where:
                     s.agent_id == ^agent_id and s.service_type == "sweep" and
                       s.service_name == "network_sweep"
                 )
               )

      assert %{
               "execution_id" => execution_id,
               "total_hosts" => 1,
               "swept_hosts" => 1,
               "available_hosts" => 1,
               "completed" => true
             } = Jason.decode!(details)

      assert execution_id == Ecto.UUID.cast!(batch.execution_id)
    end

    # Lease.build_frame/1's host answers ICMP and has 443 open.
    @host_gauges [
      {"sweep.host.available", 1.0},
      {"sweep.host.icmp_available", 1.0},
      {"sweep.host.port.available", 1.0}
    ]

    test "a projected leased batch publishes its per-host gauges and clears its marker" do
      %{record_bytes: record_bytes, headers: headers, record: record, slot: slot} =
        Lease.build_frame(gateway_header: "gw-sweep-publish")

      assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)

      refute Ledger.gauge_marker?(record)

      assert Ledger.host_gauge_rows(slot.authenticated_agent_id, "192.0.2.1") == @host_gauges
    end

    # The gap the marker closes: the ledger transaction committed, and the node died before
    # the committed publish ran. Without the marker the gauges were never published.
    test "a crash between commit and publish leaves the marker, and the sweeper republishes it once" do
      %{record_bytes: record_bytes, headers: headers, record: record, slot: slot} =
        Lease.build_frame(gateway_header: "gw-sweep-publish")

      crash = fn
        :transaction_result, _event_id, {:ok, :inserted} -> raise "injected crash after commit"
        _point, _event_id, _result -> :ok
      end

      assert_raise RuntimeError, "injected crash after commit", fn ->
        EdgeRecord.ingest(record_bytes, headers, Repo, test_hook: crash)
      end

      agent_id = slot.authenticated_agent_id
      assert Ledger.gauge_marker?(record)
      assert Ledger.host_gauge_rows(agent_id, "192.0.2.1") == []

      # Inside the grace period the committed publish may still be running.
      SweepHostGauges.republish_stale()
      assert Ledger.gauge_marker?(record)
      assert Ledger.host_gauge_rows(agent_id, "192.0.2.1") == []

      assert SweepHostGauges.republish_stale(grace_seconds: 0) >= 1
      refute Ledger.gauge_marker?(record)
      assert Ledger.host_gauge_rows(agent_id, "192.0.2.1") == @host_gauges

      # The marker is gone, so a later pass publishes nothing for this batch again.
      SweepHostGauges.republish_stale(grace_seconds: 0)
      assert Ledger.host_gauge_rows(agent_id, "192.0.2.1") == @host_gauges
    end

    test "a batch that commits after the slot was marked missed reopens the slot" do
      %{record_bytes: record_bytes, headers: headers, batch: batch} = Lease.build_frame()
      execution_id = Ecto.UUID.cast!(batch.execution_id)
      Ledger.set_slot_state!(execution_id, "missed_offline")

      assert {:ok, :inserted} = EdgeRecord.ingest(record_bytes, headers, Repo)
      assert Repo.get!(SweepExecutionSlot, execution_id).state == :scheduled
      assert Repo.get!(SweepGroupExecution, execution_id).status == :completed
    end

    # A dropped slot was withdrawn, and a refused slot is the agent's report that it did not
    # run it. Neither reopens the way a missed slot does.
    for state <- ["dropped", "refused"] do
      test "a batch for a #{state} slot is refused" do
        %{record_bytes: record_bytes, headers: headers, batch: batch} = Lease.build_frame()
        execution_id = Ecto.UUID.cast!(batch.execution_id)
        Ledger.set_slot_state!(execution_id, unquote(state))

        assert {:error, :sweep_slot_mismatch} = EdgeRecord.ingest(record_bytes, headers, Repo)
        refute Repo.get(SweepGroupExecution, execution_id)

        assert Repo.get!(SweepExecutionSlot, execution_id).state ==
                 String.to_existing_atom(unquote(state))
      end
    end

    test "a late-fenced batch records its batch coordinate and does not project" do
      frame = Lease.build_frame(delivery_mode: PublicationIdentity.mode_late_fenced())
      execution_id = Ecto.UUID.cast!(frame.batch.execution_id)

      assert {:ok, :inserted} = EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Ledger.sweep_batch_slot_count(frame.record, frame.batch) == 1
      refute Repo.get(SweepGroupExecution, execution_id)
      assert Repo.get!(SweepExecutionSlot, execution_id).state == :scheduled
    end

    test "the audit route records a late-fenced batch and refuses one that is not late-fenced" do
      late = Lease.build_frame(delivery_mode: PublicationIdentity.mode_late_fenced())

      assert {:ok, :inserted} =
               EdgeRecord.ingest(late.record_bytes, late.headers, Repo, publication: :audit)

      assert Ledger.ledger_count(late.record) == 1
      refute Repo.get(SweepGroupExecution, Ecto.UUID.cast!(late.batch.execution_id))

      fresh = Lease.build_frame()

      assert {:error, :audit_delivery_mode} =
               EdgeRecord.ingest(fresh.record_bytes, fresh.headers, Repo, publication: :audit)

      assert Ledger.ledger_count(fresh.record) == 0
      refute Repo.get(SweepGroupExecution, Ecto.UUID.cast!(fresh.batch.execution_id))
    end

    # openspec add-edge-production-time-admission, Decision 7: a late record is stored under the
    # decision core signed, and its ledger row says so.
    test "a late-admission record is stored under its grant's decision, with the late audit trail" do
      {:ok, key} = IssuerKey.configured()

      audit =
        Lease.build_frame(
          delivery_mode: PublicationIdentity.mode_late_admission(),
          late_grant: {:audit, :fenced_at_production},
          gateway_header: "gateway-late-a"
        )

      assert {:ok, :inserted} =
               EdgeRecord.ingest(audit.record_bytes, audit.headers, Repo, publication: :audit)

      refute Repo.get(SweepGroupExecution, Ecto.UUID.cast!(audit.batch.execution_id))

      assert Ledger.ledger_admission(audit.record) ==
               [
                 "late",
                 Ledger.produced_at(audit.record),
                 "audit",
                 "fenced_at_production",
                 key.key_id,
                 "gateway-late-a"
               ]

      primary =
        Lease.build_frame(
          delivery_mode: PublicationIdentity.mode_late_admission(),
          late_grant: {:primary, :admitted},
          gateway_header: "gateway-late-b"
        )

      assert {:ok, :inserted} = EdgeRecord.ingest(primary.record_bytes, primary.headers, Repo)
      assert Repo.get(SweepGroupExecution, Ecto.UUID.cast!(primary.batch.execution_id))

      assert Ledger.ledger_admission(primary.record) ==
               [
                 "late",
                 Ledger.produced_at(primary.record),
                 "primary",
                 "admitted",
                 key.key_id,
                 "gateway-late-b"
               ]

      live = Lease.build_frame(gateway_header: "gateway-live")
      assert {:ok, :inserted} = EdgeRecord.ingest(live.record_bytes, live.headers, Repo)
      assert Ledger.ledger_admission(live.record) == ["live", nil, nil, nil, nil, nil]
    end

    test "a late-admission record is refused unless core's grant authorizes it on its route" do
      late = PublicationIdentity.mode_late_admission()

      for {frame_opts, route, reason} <- [
            {[delivery_mode: late], :primary, :late_admission_grant_missing},
            {[delivery_mode: late, late_grant: {:audit, :history_unknown}], :primary,
             :late_admission_publication_route},
            {[delivery_mode: late, late_grant: {:primary, :admitted}], :audit,
             :late_admission_publication_route}
          ] do
        frame = Lease.build_frame(frame_opts)

        assert {:error, ^reason} =
                 EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, publication: route)

        assert Ledger.ledger_count(frame.record) == 0
        refute Repo.get(SweepGroupExecution, Ecto.UUID.cast!(frame.batch.execution_id))
      end

      # A grant travels only with the LATE_ADMISSION delivery it authorizes.
      granted = Lease.build_frame(delivery_mode: late, late_grant: {:primary, :admitted})
      fresh = Lease.build_frame()

      headers =
        Map.put(
          fresh.headers,
          "Sr-Edge-Late-Admission-Grant",
          granted.headers["Sr-Edge-Late-Admission-Grant"]
        )

      assert {:error, :late_admission_grant_unexpected} =
               EdgeRecord.ingest(fresh.record_bytes, headers, Repo)

      assert Ledger.ledger_count(fresh.record) == 0

      # A header that is not a grant is refused, not retried.
      garbled = %{granted.headers | "Sr-Edge-Late-Admission-Grant" => "bm90LWEtZ3JhbnQ"}

      assert {:error, :late_admission_grant} =
               EdgeRecord.ingest(granted.record_bytes, garbled, Repo)

      assert Ledger.ledger_count(granted.record) == 0
    end

    # Decision 6: a revocation recorded after the grant was issued beats it, as a revoked grant
    # beats a live record.
    test "a late PRIMARY record whose interval a certificate revocation has since ended is refused" do
      frame =
        Lease.build_frame(
          delivery_mode: PublicationIdentity.mode_late_admission(),
          late_grant: {:primary, :admitted}
        )

      context = frame.record.producer_context

      Repo.query!(
        """
        INSERT INTO platform.edge_authority_history
          (assignment_id, assignment_kind, agent_id, network_scope_id, run_shard,
           authority_epoch, active_from, active_until, ended_reason)
        VALUES ($1::uuid, 'sweep', $2, $3::uuid, 0, $4, now() - interval '2 days',
                now() - interval '1 day', 'certificate_revoked')
        """,
        [
          context.producer_assignment_id,
          context.origin_principal_id,
          frame.record.network_scope_id,
          context.authority_epoch
        ]
      )

      assert {:error, :certificate_revoked_interval} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo)

      assert Ledger.ledger_count(frame.record) == 0
      refute Repo.get(SweepGroupExecution, Ecto.UUID.cast!(frame.batch.execution_id))
    end
  end
end
