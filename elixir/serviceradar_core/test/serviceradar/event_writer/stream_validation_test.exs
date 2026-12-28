defmodule ServiceRadar.EventWriter.StreamValidationTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.Observability.MtrResultPublisher

  describe "default_streams/0" do
    test "load_flow rejects wildcard and host-slice in custom flow_streams" do
      previous = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])

      Application.put_env(
        :serviceradar_core,
        ServiceRadar.EventWriter,
        Keyword.put(previous, :flow_streams, [
          %{
            name: "NETFLOW_RAW",
            stream_name: "flows",
            subject: "flows.raw.>"
          }
        ])
      )

      on_exit(fn ->
        if previous == [] do
          Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
        else
          Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, previous)
        end
      end)

      assert_raise ArgumentError, ~r/intersects|concrete flows\.raw/, fn ->
        Config.load_flow()
      end
    end

    test "load rejects broader filters that cover flows.raw namespace" do
      previous = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])

      on_exit(fn ->
        if previous == [] do
          Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
        else
          Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, previous)
        end
      end)

      for subject <- ["flows.>", "*.>", "*.raw.>", "flow.>", ">"] do
        Application.put_env(
          :serviceradar_core,
          ServiceRadar.EventWriter,
          Keyword.put(previous, :streams, [
            %{name: "FLOWS_RAW", subject: subject}
          ])
        )

        assert_raise ArgumentError, ~r/intersects/, fn ->
          Config.load()
        end

        # Restore immediately so parallel/async tests do not observe poisoned app config.
        if previous == [] do
          Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
        else
          Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, previous)
        end
      end
    end

    test "nats_filter_covers? token language" do
      assert Config.nats_filter_covers?("flows.>", "flows.raw.netflow")
      assert Config.nats_filter_covers?("*.>", "flows.raw.netflow")
      assert Config.nats_filter_covers?("*.raw.>", "flows.raw.ipfix")
      assert Config.nats_filter_covers?(">", "flows.raw.netflow")
      refute Config.nats_filter_covers?("logs.>", "flows.raw.netflow")
      refute Config.nats_filter_covers?("events.>", "flows.raw.netflow")
    end

    test "nats_filters_intersect? catches non-probe extension wildcards" do
      assert Config.nats_filters_intersect?("flows.*.vendor", "flows.raw.>")
      assert Config.nats_filters_intersect?("flows.raw.custom.>", "flows.raw.>")
      assert Config.nats_filters_intersect?("flow.*.vendor", "flow.host-slice.>")
      assert Config.nats_filter_overlaps_flow_namespace?("flows.*.vendor")
      assert Config.nats_filter_overlaps_flow_namespace?("flows.raw.custom.>")
      refute Config.nats_filter_overlaps_flow_namespace?("flows.raw.vendor")
      refute Config.nats_filter_overlaps_flow_namespace?("logs.>")
    end

    test "load rejects shared FLOWS_RAW with mid-token wildcard filter" do
      previous = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])

      on_exit(fn ->
        if previous == [] do
          Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
        else
          Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, previous)
        end
      end)

      Application.put_env(
        :serviceradar_core,
        ServiceRadar.EventWriter,
        Keyword.put(previous, :streams, [
          %{name: "FLOWS_RAW", subject: "flows.*.vendor"}
        ])
      )

      assert_raise ArgumentError, ~r/intersects/, fn ->
        Config.load()
      end

      if previous == [] do
        Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
      else
        Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, previous)
      end
    end

    test "load rejects host-slice in main streams list" do
      previous = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])

      Application.put_env(
        :serviceradar_core,
        ServiceRadar.EventWriter,
        Keyword.put(previous, :streams, [
          %{
            name: "HOST_SLICE",
            subject: "flow.host-slice.agent-1"
          }
        ])
      )

      on_exit(fn ->
        if previous == [] do
          Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
        else
          Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, previous)
        end
      end)

      assert_raise ArgumentError, ~r/flow\.host-slice/, fn ->
        Config.load()
      end
    end

    test "assert_no_canonical_consumer_collisions! catches case/punct durable collapse" do
      streams = [
        %{name: "FLOW_RAW_IPFIX_84c80497", stream_name: "flows", subject: "flows.raw.a"},
        %{name: "flow-raw-ipfix-84c80497", stream_name: "flows", subject: "flows.raw.b"}
      ]

      assert_raise ArgumentError, ~r/colliding JetStream durable names/, fn ->
        Config.assert_no_canonical_consumer_collisions!(streams, "serviceradar-event-writer")
      end
    end

    test "load/0 collision guard rejects long base collapsing distinct streams" do
      previous = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])
      long_base = String.duplicate("c", 250)

      Application.put_env(
        :serviceradar_core,
        ServiceRadar.EventWriter,
        Keyword.merge(previous,
          consumer_name: long_base,
          streams: [
            %{
              name: "OTEL_METRICS",
              subject: "otel.metrics.>"
            },
            %{
              name: "OTEL_TRACES",
              subject: "otel.traces.>"
            }
          ]
        )
      )

      on_exit(fn ->
        if previous == [] do
          Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
        else
          Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, previous)
        end
      end)

      # With hash-reserved durable_name, long base no longer collapses — load succeeds
      # and durables remain distinct.
      config = Config.load()
      assert config.consumer_name == long_base
      a = Config.durable_name(long_base, "OTEL_METRICS")
      b = Config.durable_name(long_base, "OTEL_TRACES")
      assert a != b
      assert byte_size(a) <= 255
    end

    test "EVENT_WRITER_FLOW_EXTRA_SUBJECTS creates live flows only, no events drain" do
      System.put_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS", "flows.raw.ipfix")
      on_exit(fn -> System.delete_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS") end)

      flow = Config.load_flow()

      live =
        Enum.filter(
          flow.streams,
          &(&1.subject == "flows.raw.ipfix" and &1.stream_name == "flows")
        )

      assert length(live) == 1
      assert hd(live).name == Config.flow_subject_stream_name("flows.raw.ipfix")
      refute Enum.any?(flow.streams, &(&1.stream_name == "events"))
      refute Enum.any?(flow.streams, &String.ends_with?(&1.name, "_EVENTS_DRAIN"))
    end

    test "EVENT_WRITER_FLOW_DRAIN_EVENTS is ignored" do
      System.put_env("EVENT_WRITER_FLOW_DRAIN_EVENTS", "true")
      on_exit(fn -> System.delete_env("EVENT_WRITER_FLOW_DRAIN_EVENTS") end)

      flow = Config.load_flow()
      refute Enum.any?(flow.streams, &(&1.stream_name == "events"))
      refute Enum.any?(flow.streams, &String.ends_with?(&1.name, "_EVENTS_DRAIN"))
    end

    test "load_flow preserves explicit per-stream pull/ack tuning without env override" do
      previous = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])

      Application.put_env(
        :serviceradar_core,
        ServiceRadar.EventWriter,
        Keyword.put(previous, :flow_streams, [
          %{
            name: "NETFLOW_RAW",
            stream_name: "flows",
            subject: "flows.raw.netflow",
            consumer_pull_batch_size: 256,
            consumer_max_ack_pending: 2048,
            allow_stream_fallback: false,
            reconcile_stream_shape: false
          },
          %{
            name: "SFLOW_RAW",
            stream_name: "flows",
            subject: "flows.raw.sflow",
            allow_stream_fallback: false,
            reconcile_stream_shape: false
          }
        ])
      )

      on_exit(fn ->
        if previous == [] do
          Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
        else
          Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, previous)
        end
      end)

      System.delete_env("EVENT_WRITER_FLOW_CONSUMER_PULL_BATCH_SIZE")
      System.delete_env("EVENT_WRITER_FLOW_MAX_ACK_PENDING")

      flow = Config.load_flow()
      netflow = Enum.find(flow.streams, &(&1.name == "NETFLOW_RAW"))
      sflow = Enum.find(flow.streams, &(&1.name == "SFLOW_RAW"))

      assert netflow.consumer_pull_batch_size == 256
      assert netflow.consumer_max_ack_pending == 2048
      assert sflow.consumer_pull_batch_size == flow.consumer_pull_batch_size
      assert sflow.consumer_max_ack_pending == flow.max_ack_pending
    end

    test "EVENT_WRITER_FLOW_* env overrides win over custom per-stream tuning" do
      previous = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])

      Application.put_env(
        :serviceradar_core,
        ServiceRadar.EventWriter,
        Keyword.put(previous, :flow_streams, [
          %{
            name: "NETFLOW_RAW",
            stream_name: "flows",
            subject: "flows.raw.netflow",
            consumer_pull_batch_size: 256,
            consumer_max_ack_pending: 2048,
            allow_stream_fallback: false,
            reconcile_stream_shape: false
          }
        ])
      )

      System.put_env("EVENT_WRITER_FLOW_CONSUMER_PULL_BATCH_SIZE", "99")
      System.put_env("EVENT_WRITER_FLOW_MAX_ACK_PENDING", "777")

      on_exit(fn ->
        System.delete_env("EVENT_WRITER_FLOW_CONSUMER_PULL_BATCH_SIZE")
        System.delete_env("EVENT_WRITER_FLOW_MAX_ACK_PENDING")

        if previous == [] do
          Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
        else
          Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, previous)
        end
      end)

      flow = Config.load_flow()
      netflow = Enum.find(flow.streams, &(&1.name == "NETFLOW_RAW"))
      assert flow.consumer_pull_batch_size == 99
      assert flow.max_ack_pending == 777
      assert netflow.consumer_pull_batch_size == 99
      assert netflow.consumer_max_ack_pending == 777
    end

    test "routes raw Falco sidekick events from the dedicated Falco stream" do
      falco = Enum.find(Config.default_streams(), &(&1.name == "FALCO"))

      assert falco.stream_name == "events"
      assert falco.subject == "falco.logs"
    end

    test "does not declare the retired attributed-flow read-back stream" do
      refute Enum.any?(Config.default_streams(), &(&1.subject == "flow.attributed.>"))
    end

    # Producer creates one durable per stream config with filter_subject set to
    # that config's subject, so two configs on the same JetStream stream whose
    # filters both match a subject deliver -- and process -- every such message
    # twice.
    test "no subject is delivered by two consumers on the same jetstream stream" do
      streams = Config.default_streams()

      matches? = fn subject, filter ->
        case String.split(filter, ".>", parts: 2) do
          [prefix, ""] -> subject == prefix or String.starts_with?(subject, prefix <> ".")
          _ -> subject == filter
        end
      end

      for stream <- streams do
        subject = stream.subject
        stream_name = Config.jetstream_stream_name(stream)

        consumers =
          Enum.filter(streams, fn candidate ->
            Config.jetstream_stream_name(candidate) == stream_name and
              matches?.(subject, candidate.subject)
          end)

        assert length(consumers) == 1,
               "#{subject} on #{stream_name} is delivered by " <>
                 inspect(Enum.map(consumers, & &1.name))
      end
    end

    test "routes ad-hoc scan results from a dedicated stream" do
      scan = Enum.find(Config.default_streams(), &(&1.name == "SCAN_RESULTS"))

      assert scan.stream_name == "scan_results"
      assert scan.subject == "scans.results.>"
      assert scan.stream_replicas == 3
      # Must NOT overlap the metrics stream, or the Metrics processor would
      # try to decode scan rows as protobuf metric envelopes.
      refute String.starts_with?(scan.subject, "metrics.")
    end

    test "routes edge records through a WorkQueue R3 stream with DiscardNew and no MaxAge" do
      edge = Config.edge_record_stream()

      assert edge.stream_name == "TELEMETRY_EDGE_RECORD_V1_BULK"
      assert edge.subject == "telemetry.edge-record.v1.bulk.>"
      assert edge.stream_replicas == 3
      assert edge.stream_retention == "workqueue"
      assert edge.stream_discard == "new"
      assert edge.stream_max_age == 0
    end

    test "routes audited edge records through their own R3 stream" do
      audit = Config.edge_record_audit_stream()

      assert audit.stream_name == "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK"
      assert audit.subject == "telemetry.edge-record-audit.v1.bulk.>"
      assert audit.stream_replicas == 3
      assert audit.stream_retention == "workqueue"
      assert audit.stream_discard == "new"
      assert audit.stream_max_age == 0
    end

    # A dead-letter stream that aged or evicted records would delete the only copy of a resolved
    # sequence's bytes once the agent reclaims its spool.
    test "keeps the edge-record security quarantine and dead-letter as R3 streams that never age or evict" do
      for {stream, name, subject} <- [
            {Config.edge_record_security_quarantine_stream(),
             "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK",
             "telemetry.edge-record-security-quarantine.v1.bulk.>"},
            {Config.edge_record_dead_letter_stream(), "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK",
             "telemetry.edge-record-dlq.v1.bulk.>"}
          ] do
        assert {stream.stream_name, stream.subject} == {name, subject}
        assert stream.stream_replicas == 3
        assert stream.stream_discard == "new"
        assert stream.stream_max_age == 0
      end

      # The window is an explicit 72h constant now that the source stream has
      # no MaxAge to derive it from.
      assert Config.edge_record_dead_letter_stream().stream_duplicate_window ==
               259_200_000_000_000
    end

    test "routes MTR trace results to the Mtr processor from a dedicated stream" do
      mtr = Enum.find(Config.default_streams(), &(&1.name == "MTR_RESULTS"))

      assert mtr.stream_name == "mtr_results"
      assert mtr.subject == "mtr.results.>"
      assert mtr.processor == ServiceRadar.EventWriter.Processors.Mtr
      # The publisher sends a Nats-Msg-Id per trace; the stream must dedupe it.
      assert mtr.stream_duplicate_window > 0
      publisher_subject = MtrResultPublisher.subject()
      assert String.starts_with?(publisher_subject, "mtr.results.")
    end

    test "consumes analytics prediction verdicts from a dedicated retention stream" do
      analytics_predictions =
        Enum.find(Config.default_streams(), &(&1.name == "ANALYTICS_PREDICTIONS"))

      # default_streams/0 must splice the shared definition verbatim (both
      # runtime.exs trees consume the same function).
      assert analytics_predictions == Config.analytics_predictions_stream()

      # Literal guard on the shared definition: a bad edit to
      # analytics_predictions_stream/0 must fail here, not just self-compare.
      assert analytics_predictions.stream_name == "analytics_predictions"
      assert analytics_predictions.subject == "signals.analytics.predictions.>"

      assert analytics_predictions.processor ==
               ServiceRadar.EventWriter.Processors.AnalyticsSignals

      # Verdicts must survive core outages >30m: the shared events stream's
      # MaxAge is pinned to 30m by the otel collector, so the dedicated stream
      # carries its own bounded discard-old retention (1 GiB / 24h).
      assert analytics_predictions.stream_retention == "limits"
      assert analytics_predictions.stream_storage == "file"
      assert analytics_predictions.stream_discard == "old"
      assert analytics_predictions.stream_max_bytes == 1_073_741_824
      assert analytics_predictions.stream_max_age == 86_400_000_000_000
    end

    test "routes host metrics through a dedicated limits-retention stream" do
      metrics = Enum.find(Config.default_streams(), &(&1.name == "METRICS"))

      assert metrics.stream_name == "metrics"
      assert metrics.subject == "metrics.>"
      assert metrics.batch_size == 500
      assert metrics.batch_timeout == 500
      assert metrics.stream_retention == "limits"
      assert metrics.stream_storage == "file"
      assert metrics.stream_discard == "old"
      assert metrics.stream_replicas == 3
      assert metrics.stream_max_bytes == 1_073_741_824
      assert metrics.stream_max_age == 1_800_000_000_000
      assert metrics.consumer_pull_batch_size == 64
      assert metrics.consumer_max_deliver == 5
      refute metrics.stream_retention == "workqueue"
    end

    test "each stream has required fields" do
      for stream <- Config.default_streams() do
        assert Map.has_key?(stream, :name)
        assert Map.has_key?(stream, :subject)
        assert Map.has_key?(stream, :batch_size)
        assert Map.has_key?(stream, :batch_timeout)
      end
    end

    test "stream processors are valid modules when configured" do
      for stream <- Config.default_streams(), processor = Map.get(stream, :processor) do
        assert is_atom(processor)
        # Processor module name should contain "Processors"
        assert String.contains?(Atom.to_string(processor), "Processors")
      end
    end
  end
end
