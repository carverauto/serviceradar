defmodule ServiceRadar.EventWriter.Processors.EdgeRecordFlowAttributionDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Edge.ContractBundle
  alias ServiceRadar.Edge.ContractCatalog
  alias ServiceRadar.Edge.OutputContract
  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.Edge.PublicationIdentity
  alias ServiceRadar.EventWriter.EdgeRecordTransientError
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.FlowAttribution
  alias ServiceRadar.FlowAttribution.Observations
  alias ServiceRadar.Repo
  alias ServiceRadar.StatusHandler
  alias ServiceRadar.TestSupport.EdgeRecord.Common
  alias ServiceRadar.TestSupport.EdgeRecord.Flows
  alias ServiceRadar.TestSupport.EdgeRecord.Ledger

  @flow_attribution_contract "serviceradar.netprobe.flow_attribution"
  @otlp_relay_contract "serviceradar.otlp.relay"

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "ingest/4 of flow attribution records" do
    test "standing grant catalog and output contract bounds match the flow attribution and otlp relay contracts" do
      refs = ContractCatalog.standing_grant_refs()
      assert {@flow_attribution_contract, 1} in refs
      assert {@otlp_relay_contract, 1} in refs

      epoch = %{
        epoch: 1_000_001,
        snapshot_sha256: :binary.copy(<<0xCD>>, 32),
        contracts: ContractBundle.local().contracts
      }

      assert {:ok, flow_contract} =
               OutputContract.from_epoch(epoch, {@flow_attribution_contract, 1})

      assert {:ok, otlp_contract} =
               OutputContract.from_epoch(epoch, {@otlp_relay_contract, 1})

      assert flow_contract.max_projected_row_count == 4_096
      assert flow_contract.max_projected_write_bytes == 4_096 * 983_029

      assert otlp_contract.max_projected_row_count == 1_024
      assert otlp_contract.max_projected_write_bytes == 524_288
    end

    test "a fresh record publishes identical observation rows and emits batch_received after ledger commit like StatusHandler" do
      frame = Flows.build_flow_attribution_frame()
      test_pid = self()

      Common.with_telemetry(
        [[:serviceradar, :event_writer, :attributed_flow, :batch_received]],
        fn _event, measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:flow_batch_received, measurements, metadata})
          end
        end,
        fn ->
          assert :ok =
                   FlowAttribution.publish_observations(
                     frame.batch.events,
                     frame.partition_slug,
                     frame.agent_id,
                     enabled: true,
                     publish: fn subject, body, msg_id ->
                       send(test_pid, {:legacy_flow_published, subject, body, msg_id})
                       :ok
                     end
                   )

          StatusHandler.emit_flow_attribution_committed(%{
            count: 1,
            event_count: length(frame.batch.events),
            dropped_since_last: frame.batch.dropped_since_last,
            partition_id: frame.partition_slug,
            agent_id: frame.agent_id
          })

          assert_received {:legacy_flow_published, legacy_subject, legacy_body, nil}
          assert_received {:flow_batch_received, legacy_measurements, legacy_metadata}

          assert {:ok, :inserted} =
                   EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                     flow_attribution_publisher:
                       {FlowAttribution, :publish_observations, [[enabled: true]]},
                     request: Common.stored_ack(:edge_flow_published, "flows")
                   )

          assert_received {:edge_flow_published, edge_subject, edge_body, edge_request_opts}
          assert_received {:flow_batch_received, edge_measurements, edge_metadata}

          assert edge_subject == legacy_subject
          assert edge_subject == Observations.subject()
          assert Observations.decode(edge_body) == Observations.decode(legacy_body)
          assert edge_measurements == legacy_measurements
          assert edge_measurements == %{count: 1, event_count: 2, dropped_since_last: 7}
          assert edge_metadata == legacy_metadata
          assert edge_metadata == %{partition_id: frame.partition_slug, agent_id: frame.agent_id}

          expected_msg_id = Ecto.UUID.load!(frame.record.event_id) <> ":0"
          assert {"Nats-Msg-Id", expected_msg_id} in edge_request_opts[:headers]
          assert Ledger.ledger_count(frame.record) == 1
        end
      )
    end

    test "a redelivered or late-fenced record does not republish observations or emit batch_received" do
      frame = Flows.build_flow_attribution_frame()
      test_pid = self()

      Common.with_telemetry(
        [[:serviceradar, :event_writer, :attributed_flow, :batch_received]],
        fn _event, measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:flow_batch_received, measurements, metadata})
          end
        end,
        fn ->
          opts = [
            flow_attribution_publisher:
              {FlowAttribution, :publish_observations, [[enabled: true]]},
            request: Common.stored_ack(:edge_flow_published, "flows")
          ]

          assert {:ok, :inserted} =
                   EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, opts)

          assert_received {:edge_flow_published, _subject, _body, _opts}
          assert_received {:flow_batch_received, _measurements, _metadata}

          assert {:ok, :replay} =
                   EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, opts)

          refute_received {:edge_flow_published, _subject, _body, _opts}
          refute_received {:flow_batch_received, _measurements, _metadata}

          late_frame =
            Flows.build_flow_attribution_frame(
              delivery_mode: PublicationIdentity.mode_late_fenced()
            )

          assert {:ok, :inserted} =
                   EdgeRecord.ingest(late_frame.record_bytes, late_frame.headers, Repo, opts)

          refute_received {:edge_flow_published, _subject, _body, _opts}
          refute_received {:flow_batch_received, _measurements, _metadata}
          assert Ledger.ledger_count(late_frame.record) == 1
        end
      )
    end

    test "a rolled-back ledger transaction does not emit batch_received, and a failed publish leaves no ledger row" do
      frame = Flows.build_flow_attribution_frame()
      test_pid = self()

      Common.with_telemetry(
        [[:serviceradar, :event_writer, :attributed_flow, :batch_received]],
        fn _event, measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:flow_batch_received, measurements, metadata})
          end
        end,
        fn ->
          refused_request = fn _subject, _body, _opts -> {:error, :timeout} end

          assert_raise EdgeRecordTransientError, ~r/flow_attribution_publish_failed/, fn ->
            EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
              flow_attribution_publisher:
                {FlowAttribution, :publish_observations, [[enabled: true]]},
              request: refused_request
            )
          end

          refute_received {:flow_batch_received, _measurements, _metadata}
          assert Ledger.ledger_count(frame.record) == 0

          rollback_hook = fn
            :before_commit, _event_id, _result -> raise "injected rollback"
            _point, _event_id, _result -> :ok
          end

          assert_raise RuntimeError, "injected rollback", fn ->
            EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
              flow_attribution_publisher:
                {FlowAttribution, :publish_observations, [[enabled: true]]},
              request: Common.stored_ack(:edge_flow_published, "flows"),
              test_hook: rollback_hook
            )
          end

          assert_received {:edge_flow_published, _subject, _body, _opts}
          refute_received {:flow_batch_received, _measurements, _metadata}
          assert Ledger.ledger_count(frame.record) == 0

          assert {:ok, :inserted} =
                   EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                     flow_attribution_publisher:
                       {FlowAttribution, :publish_observations, [[enabled: true]]},
                     request: Common.stored_ack(:edge_flow_published, "flows")
                   )

          assert_received {:edge_flow_published, _subject, _body, _opts}
          assert_received {:flow_batch_received, %{count: 1, event_count: 2}, _metadata}
          assert Ledger.ledger_count(frame.record) == 1
        end
      )
    end

    test "revoked grants, missing partitions, and malformed batch bounds are refused without publishing" do
      frame = Flows.build_flow_attribution_frame()

      assert {:ok, 1} = OutputGrants.revoke_agent(frame.agent_id, :identity_superseded)

      assert {:error, :output_grant_not_current} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 flow_attribution_publisher:
                   {FlowAttribution, :publish_observations, [[enabled: true]]},
                 request: Common.stored_ack(:edge_flow_published, "flows")
               )

      refute_received {:edge_flow_published, _subject, _body, _opts}
      assert Ledger.ledger_count(frame.record) == 0

      missing_partition_frame = Flows.build_flow_attribution_frame()

      Repo.query!("DELETE FROM platform.partitions WHERE id = $1::uuid", [
        Ecto.UUID.dump!(missing_partition_frame.partition_id)
      ])

      assert {:error, :flow_attribution_partition_not_found} =
               EdgeRecord.ingest(
                 missing_partition_frame.record_bytes,
                 missing_partition_frame.headers,
                 Repo,
                 flow_attribution_publisher:
                   {FlowAttribution, :publish_observations, [[enabled: true]]},
                 request: Common.stored_ack(:edge_flow_published, "flows")
               )

      refute_received {:edge_flow_published, _subject, _body, _opts}
      assert Ledger.ledger_count(missing_partition_frame.record) == 0

      bad_rows =
        Common.encode_frame(
          %{frame.record | projected_row_count: 1, projected_write_bytes: 983_029},
          frame.batch,
          frame.slot
        )

      assert {:error, :flow_attribution_row_count} =
               EdgeRecord.ingest(bad_rows.record_bytes, bad_rows.headers, Repo)

      bad_write_bytes =
        Common.encode_frame(
          %{frame.record | projected_write_bytes: 1_024},
          frame.batch,
          frame.slot
        )

      assert {:error, :flow_attribution_write_bytes} =
               EdgeRecord.ingest(bad_write_bytes.record_bytes, bad_write_bytes.headers, Repo)

      inverted_window =
        Flows.build_flow_attribution_frame(
          batch_start_unix_nano: 2_000_000_000,
          batch_end_unix_nano: 1_000_000_000
        )

      assert {:error, :flow_attribution_batch_window} =
               EdgeRecord.ingest(inverted_window.record_bytes, inverted_window.headers, Repo)
    end
  end
end
