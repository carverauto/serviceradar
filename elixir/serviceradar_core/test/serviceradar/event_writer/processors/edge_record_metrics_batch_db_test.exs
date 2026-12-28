defmodule ServiceRadar.EventWriter.Processors.EdgeRecordMetricsBatchDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.EventWriter.EdgeRecordDeadLetter
  alias ServiceRadar.EventWriter.EdgeRecordDeadLetter.Replay
  alias ServiceRadar.EventWriter.EdgeRecordTransientError
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias Serviceradar.Metric.V1.MetricBatch
  alias ServiceRadar.NATS.PublishDeniedError
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport.EdgeRecord.Batches
  alias ServiceRadar.TestSupport.EdgeRecord.Common
  alias ServiceRadar.TestSupport.EdgeRecord.Ledger

  @metrics_contract "serviceradar.metrics.batch"

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "ingest/4 of metrics batch records" do
    for {source, family, expected_producer_kind} <- [
          {"sysmon-metrics", "sysmon", "agent"},
          {"snmp-metrics", "snmp", "agent"},
          {"icmp-metrics", "icmp", "agent"},
          {"rperf-metrics", "rperf", "agent"},
          {"mtr-metrics", "mtr", "mtr-checker"},
          {"sweep-metrics", "sweep", "sweep"}
        ] do
      test "a fresh #{source} record is published once to metrics.#{family} under the authenticated agent" do
        frame = Common.with_source(Batches.build_metrics_frame(), unquote(source))

        assert {:ok, :inserted} =
                 EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                   request: Common.stored_ack()
                 )

        assert_received {:metrics_published, subject, body, request_opts}
        assert subject == "metrics.#{unquote(family)}.cpu.cpu_usage_percent"
        assert {"Nats-Msg-Id", Ecto.UUID.load!(frame.record.event_id)} in request_opts[:headers]

        published = MetricBatch.decode(body)
        assert published.resource.agent_id == frame.agent_id
        assert published.ingest_identity.producer_id == frame.agent_id
        assert published.ingest_identity.producer_kind == unquote(expected_producer_kind)
        assert length(published.metrics) == 2
        assert Ledger.ledger_count(frame.record) == 1
      end
    end

    test "a redelivered record is a replay and is not published again" do
      frame = Batches.build_metrics_frame()

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert_received {:metrics_published, _subject, _body, _opts}

      assert {:ok, :replay} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      refute_received {:metrics_published, _subject, _body, _opts}
    end

    test "a record whose grant was revoked is refused and not published" do
      frame = Batches.build_metrics_frame()

      assert {:ok, 1} = OutputGrants.revoke_agent(frame.agent_id, :identity_superseded)

      assert {:error, :output_grant_not_current} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      refute_received {:metrics_published, _subject, _body, _opts}
      assert Ledger.ledger_count(frame.record) == 0
    end

    test "a record naming a contract the catalog does not know is refused" do
      frame = Batches.build_metrics_frame()
      id = "serviceradar.example.uncataloged"
      {:production, claims} = frame.record.production_capability.claims

      production =
        IssuerKey.sign(
          %{
            frame.record.production_capability
            | claims: {:production, %{claims | contract_id: id}}
          },
          IssuerKey.from_seed(:binary.copy(<<0x5A>>, 32))
        )

      record = %{
        frame.record
        | output_contract: %{frame.record.output_contract | contract_id: id},
          production_capability: production
      }

      refused = Common.encode_frame(record, frame.batch, frame.slot)

      assert {:error, :unsupported_payload_family} =
               EdgeRecord.ingest(refused.record_bytes, refused.headers, Repo,
                 request: Common.stored_ack()
               )

      refute_received {:metrics_published, _subject, _body, _opts}
      assert Ledger.ledger_count(refused.record) == 0
    end

    test "an unknown source is refused and not published" do
      refused = Common.with_source(Batches.build_metrics_frame(), "plugin-metrics")

      assert {:error, :metrics_batch_source} =
               EdgeRecord.ingest(refused.record_bytes, refused.headers, Repo,
                 request: Common.stored_ack()
               )

      refute_received {:metrics_published, _subject, _body, _opts}
      assert Ledger.ledger_count(refused.record) == 0
    end

    test "a refused publish leaves no ledger row, so the redelivery publishes once" do
      frame = Batches.build_metrics_frame()
      refused = fn _subject, _body, _opts -> {:error, :timeout} end

      assert_raise EdgeRecordTransientError, ~r/metrics_publish_failed/, fn ->
        EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: refused)
      end

      refute_received {:metrics_published, _subject, _body, _opts}
      assert Ledger.ledger_count(frame.record) == 0

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert_received {:metrics_published, _subject, _body, _opts}
      refute_received {:metrics_published, _subject, _body, _opts}
      assert Ledger.ledger_count(frame.record) == 1
    end

    test "a republish the broker denied raises the denial, so the pipeline dead-letters it" do
      frame = Batches.build_metrics_frame()
      denied = fn subject, _body, _opts -> {:error, %PublishDeniedError{subject: subject}} end

      assert_raise PublishDeniedError, fn ->
        EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: denied)
      end

      assert Ledger.ledger_count(frame.record) == 0
    end

    test "a dead-lettered record replays from its dead-letter copy once, through the ledger" do
      frame = Batches.build_metrics_frame()
      refused = fn _subject, _body, _opts -> {:error, :timeout} end

      error =
        assert_raise EdgeRecordTransientError, fn ->
          EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo, request: refused)
        end

      # The delivery as the broker hands it over: lower-cased header names.
      delivered = %{
        data: frame.record_bytes,
        metadata: %{
          subject: "telemetry.edge-record.v1.bulk.p07",
          headers: Enum.map(frame.headers, fn {k, v} -> {String.downcase(k), v} end),
          jetstream_ack: %{
            stream: "TELEMETRY_EDGE_RECORD_V1_BULK",
            stream_sequence: 7,
            delivery_count: 20
          }
        },
        status: {:failed, error}
      }

      letter = EdgeRecordDeadLetter.build(delivered, DateTime.utc_now())
      event_id = Ecto.UUID.load!(frame.record.event_id)

      assert letter.subject ==
               "telemetry.edge-record-dlq.v1.bulk.p07.serviceradar_metrics_batch.v1"

      failure = Map.new(letter.headers)
      assert failure["Sr-Edge-Dlq-Contract"] == "#{@metrics_contract}/1"
      assert failure["Sr-Edge-Dlq-Event-Id"] == event_id
      assert failure["Sr-Edge-Dlq-Agent-Id"] == frame.agent_id

      # The copy as the dead-letter stream returns it, then as replay republishes it.
      stored =
        Enum.map([{"Nats-Msg-Id", letter.msg_id} | letter.headers], fn {k, v} ->
          {String.downcase(k), v}
        end)

      assert {:ok, republished} = Replay.republication(%{data: letter.body, headers: stored})
      assert republished.subject == "telemetry.edge-record.v1.bulk.p07"
      replayed = [{"Nats-Msg-Id", republished.msg_id} | republished.headers]

      assert {:ok, :inserted} =
               EdgeRecord.ingest(republished.body, replayed, Repo, request: Common.stored_ack())

      assert_received {:metrics_published, _subject, _body, _opts}

      assert {:ok, :replay} =
               EdgeRecord.ingest(republished.body, replayed, Repo, request: Common.stored_ack())

      refute_received {:metrics_published, _subject, _body, _opts}
      assert Ledger.ledger_count(frame.record) == 1
    end
  end
end
