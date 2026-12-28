defmodule ServiceRadar.EventWriter.Processors.EdgeRecordOtlpRelayDbTest do
  use ServiceRadar.DataCase, async: true

  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.Edge.PublicationIdentity
  alias ServiceRadar.EventWriter.EdgeRecordTransientError
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport.EdgeRecord.Common
  alias ServiceRadar.TestSupport.EdgeRecord.Flows
  alias ServiceRadar.TestSupport.EdgeRecord.Ledger

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "ingest/4 of otlp relay records" do
    test "a fresh record routes all four OTLP payload kinds with attested Sr-* headers, Nats-Msg-Id, spool telemetry, and non-duplicate signal telemetry" do
      frame = Flows.build_otlp_relay_frame()
      test_pid = self()

      Common.with_telemetry(
        [
          [:serviceradar, :otlp_relay, :spool],
          [:serviceradar, :event_writer, :signal]
        ],
        fn
          [:serviceradar, :otlp_relay, :spool], measurements, metadata, _config ->
            if self() == test_pid do
              send(test_pid, {:otlp_spool, measurements, metadata})
            end

          [:serviceradar, :event_writer, :signal], measurements, metadata, _config ->
            if self() == test_pid and metadata.outcome == :relayed do
              send(test_pid, {:otlp_signal_relayed, metadata.signal, measurements.count})
            end
        end,
        fn ->
          assert {:ok, :inserted} =
                   EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                     request: Common.stored_ack(:otlp_published, "otel")
                   )

          assert_received {:otlp_spool,
                           %{
                             received: 14,
                             filtered: 2,
                             emitted: 12,
                             dropped: 3,
                             queue_depth: 5
                           }, %{partition_id: partition_slug, agent_id: agent_id}}

          assert partition_slug == frame.partition_slug
          assert agent_id == frame.agent_id

          expected_routes = [
            {"otel.traces.raw", "trace-chunk-bytes", "otlp-rec-1", :traces},
            {"logs.otel", "log-chunk-bytes", "otlp-rec-2", :logs},
            {"otel.metrics.raw", "metric-chunk-bytes", "otlp-rec-3", :metric_points},
            {"otel.metrics.derived", "derived-chunk-bytes", "otlp-rec-4", :metrics}
          ]

          for {expected_subject, expected_payload, expected_msg_id, expected_signal} <-
                expected_routes do
            assert_received {:otlp_published, ^expected_subject, ^expected_payload, request_opts}
            headers = Map.new(request_opts[:headers])

            assert headers["Nats-Msg-Id"] == expected_msg_id
            assert headers["Sr-Agent-Id"] == frame.agent_id
            assert headers["Sr-Partition"] == frame.partition_slug
            assert headers["Sr-Ingest-Identity"] == "agent:" <> frame.agent_id

            assert is_binary(headers["Sr-Ingress-Id"]) and
                     byte_size(headers["Sr-Ingress-Id"]) == 36

            assert is_binary(headers["Sr-Ingress-Time-Unix-Nano"])

            assert_received {:otlp_signal_relayed, ^expected_signal, 1}
          end

          assert Ledger.ledger_count(frame.record) == 1
        end
      )
    end

    test "spool counters are emitted once after ledger commit and not when publish or commit fails" do
      frame = Flows.build_otlp_relay_frame()
      test_pid = self()

      Common.with_telemetry(
        [[:serviceradar, :otlp_relay, :spool]],
        fn _event, measurements, metadata, _config ->
          if self() == test_pid do
            send(test_pid, {:otlp_spool, measurements, metadata})
          end
        end,
        fn ->
          refused_request = fn _subject, _body, _opts -> {:error, :timeout} end

          assert_raise EdgeRecordTransientError, ~r/otlp_relay_publish_failed/, fn ->
            EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: refused_request)
          end

          refute_received {:otlp_spool, _measurements, _metadata}
          assert Ledger.ledger_count(frame.record) == 0

          rollback_hook = fn
            :before_commit, _event_id, _result -> raise "injected rollback"
            _point, _event_id, _result -> :ok
          end

          assert_raise RuntimeError, "injected rollback", fn ->
            EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
              request: Common.stored_ack(:otlp_published, "otel"),
              test_hook: rollback_hook
            )
          end

          refute_received {:otlp_spool, _measurements, _metadata}
          assert Ledger.ledger_count(frame.record) == 0

          assert {:ok, :inserted} =
                   EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                     request: Common.stored_ack(:otlp_published, "otel")
                   )

          assert_received {:otlp_spool, %{received: 14, dropped: 3},
                           %{partition_id: partition_slug, agent_id: agent_id}}

          assert partition_slug == frame.partition_slug
          assert agent_id == frame.agent_id
          refute_received {:otlp_spool, _measurements, _metadata}
          assert Ledger.ledger_count(frame.record) == 1
        end
      )
    end

    test "duplicate PubAck suppresses the relayed signal counter while unroutable payload kinds emit record_rejected without failing the batch" do
      records = [
        %TelemetryRecord{
          event_id: "otlp-dup-1",
          payload_kind: :TELEMETRY_PAYLOAD_KIND_OTLP_TRACES,
          payload: "trace-dup-bytes"
        },
        %TelemetryRecord{
          event_id: "otlp-unroutable-2",
          payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
          payload: "ocsf-bytes"
        },
        %TelemetryRecord{
          event_id: "otlp-fresh-3",
          payload_kind: :TELEMETRY_PAYLOAD_KIND_OTLP_LOGS,
          payload: "log-fresh-bytes"
        }
      ]

      frame = Flows.build_otlp_relay_frame(records: records)
      test_pid = self()

      Common.with_telemetry(
        [
          [:serviceradar, :otlp_relay, :record_rejected],
          [:serviceradar, :event_writer, :signal]
        ],
        fn
          [:serviceradar, :otlp_relay, :record_rejected], measurements, metadata, _config ->
            if self() == test_pid do
              send(test_pid, {:otlp_rejected, measurements, metadata})
            end

          [:serviceradar, :event_writer, :signal], measurements, metadata, _config ->
            if self() == test_pid and metadata.outcome == :relayed do
              send(test_pid, {:otlp_signal_relayed, metadata.signal, measurements.count})
            end
        end,
        fn ->
          request = fn subject, body, request_opts ->
            send(test_pid, {:otlp_published, subject, body, request_opts})

            if subject == "otel.traces.raw" do
              {:ok, %{body: ~s({"stream":"otel","seq":1,"duplicate":true})}}
            else
              {:ok, %{body: ~s({"stream":"otel","seq":2})}}
            end
          end

          assert {:ok, :inserted} =
                   EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: request)

          assert_received {:otlp_published, "otel.traces.raw", "trace-dup-bytes", _opts}
          assert_received {:otlp_published, "logs.otel", "log-fresh-bytes", _opts}

          refute_received {:otlp_signal_relayed, :traces, _count}
          assert_received {:otlp_signal_relayed, :logs, 1}

          assert_received {:otlp_rejected, %{count: 1},
                           %{partition_id: partition_slug, agent_id: agent_id}}

          assert partition_slug == frame.partition_slug
          assert agent_id == frame.agent_id
          assert Ledger.ledger_count(frame.record) == 1
        end
      )
    end

    test "replays, late-fenced deliveries, revoked grants, missing partitions, and publish failures follow the edge-record contract" do
      frame = Flows.build_otlp_relay_frame()

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack(:otlp_published, "otel")
               )

      for _ <- 1..4, do: assert_received({:otlp_published, _subject, _body, _opts})

      assert {:ok, :replay} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack(:otlp_published, "otel")
               )

      refute_received {:otlp_published, _subject, _body, _opts}

      late_frame =
        Flows.build_otlp_relay_frame(delivery_mode: PublicationIdentity.mode_late_fenced())

      assert {:ok, :inserted} =
               EdgeRecord.ingest(late_frame.record_bytes, late_frame.headers, Repo,
                 request: Common.stored_ack(:otlp_published, "otel")
               )

      refute_received {:otlp_published, _subject, _body, _opts}
      assert Ledger.ledger_count(late_frame.record) == 1

      revoked_frame = Flows.build_otlp_relay_frame()

      assert {:ok, 1} = OutputGrants.revoke_agent(revoked_frame.agent_id, :identity_superseded)

      assert {:error, :output_grant_not_current} =
               EdgeRecord.ingest(revoked_frame.record_bytes, revoked_frame.headers, Repo,
                 request: Common.stored_ack(:otlp_published, "otel")
               )

      refute_received {:otlp_published, _subject, _body, _opts}
      assert Ledger.ledger_count(revoked_frame.record) == 0

      missing_partition_frame = Flows.build_otlp_relay_frame()

      Repo.query!("DELETE FROM platform.partitions WHERE id = $1::uuid", [
        Ecto.UUID.dump!(missing_partition_frame.partition_id)
      ])

      assert {:error, :otlp_relay_partition_not_found} =
               EdgeRecord.ingest(
                 missing_partition_frame.record_bytes,
                 missing_partition_frame.headers,
                 Repo,
                 request: Common.stored_ack(:otlp_published, "otel")
               )

      refute_received {:otlp_published, _subject, _body, _opts}
      assert Ledger.ledger_count(missing_partition_frame.record) == 0

      retry_frame = Flows.build_otlp_relay_frame()
      refused_request = fn _subject, _body, _opts -> {:error, :timeout} end

      assert_raise EdgeRecordTransientError, ~r/otlp_relay_publish_failed/, fn ->
        EdgeRecord.ingest(retry_frame.record_bytes, retry_frame.headers, Repo,
          request: refused_request
        )
      end

      assert Ledger.ledger_count(retry_frame.record) == 0

      assert {:ok, :inserted} =
               EdgeRecord.ingest(retry_frame.record_bytes, retry_frame.headers, Repo,
                 request: Common.stored_ack(:otlp_published, "otel")
               )

      assert Ledger.ledger_count(retry_frame.record) == 1

      bad_write_bytes =
        Common.encode_frame(
          %{retry_frame.record | projected_write_bytes: retry_frame.record.uncompressed_size + 1},
          retry_frame.batch,
          retry_frame.slot
        )

      assert {:error, :otlp_relay_write_bytes} =
               EdgeRecord.ingest(bad_write_bytes.record_bytes, bad_write_bytes.headers, Repo)
    end
  end
end
