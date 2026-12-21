defmodule ServiceRadar.EventWriter.ConfigTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.Processors.Flows
  alias ServiceRadar.NATS.CertificateAuthorizationToken
  alias ServiceRadar.Observability.MtrResultPublisher

  @gib 1_073_741_824

  describe "enabled?/0" do
    test "returns false by default" do
      # Clear any existing env var
      System.delete_env("EVENT_WRITER_ENABLED")

      refute Config.enabled?()
    end

    test "returns true when EVENT_WRITER_ENABLED is 'true'" do
      System.put_env("EVENT_WRITER_ENABLED", "true")
      on_exit(fn -> System.delete_env("EVENT_WRITER_ENABLED") end)

      assert Config.enabled?()
    end

    test "returns true when EVENT_WRITER_ENABLED is '1'" do
      System.put_env("EVENT_WRITER_ENABLED", "1")
      on_exit(fn -> System.delete_env("EVENT_WRITER_ENABLED") end)

      assert Config.enabled?()
    end

    test "returns true when EVENT_WRITER_ENABLED is 'yes'" do
      System.put_env("EVENT_WRITER_ENABLED", "yes")
      on_exit(fn -> System.delete_env("EVENT_WRITER_ENABLED") end)

      assert Config.enabled?()
    end

    test "returns false for other values" do
      System.put_env("EVENT_WRITER_ENABLED", "false")
      on_exit(fn -> System.delete_env("EVENT_WRITER_ENABLED") end)

      refute Config.enabled?()
    end
  end

  test "recovery startup preserves dedicated capacity and rejects unsafe stream overrides" do
    original = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter)

    on_exit(fn ->
      if original,
        do: Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, original),
        else: Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
    end)

    stream = Config.edge_record_recovery_stream()

    configure = fn streams, bytes ->
      Application.put_env(:serviceradar_core, ServiceRadar.EventWriter,
        streams: streams,
        jetstream_sizes: %{max_bytes: %{stream.stream_name => bytes}, fallbacks: %{}}
      )
    end

    configure.([stream], 4_194_304)
    assert [recovery] = Config.load().streams
    assert recovery.subject == "telemetry.edge-record-recovery.v1"
    assert recovery.stream_retention == "workqueue"
    assert recovery.stream_discard == "new"
    assert recovery.consumer_max_deliver == -1
    assert recovery.stream_max_age == 0
    assert recovery.stream_max_bytes == 4_194_304

    for changes <- [
          %{stream_retention: "limits"},
          %{stream_discard: "old"},
          %{consumer_max_deliver: 5},
          %{dead_letter_after_deliveries: 20},
          %{stream_max_age: 86_400_000_000_000},
          %{allow_stream_fallback: true}
        ] do
      configure.([Map.merge(stream, changes)], 4_194_304)
      assert_raise ArgumentError, ~r/unsafe EDGE_RECORD_RECOVERY/, fn -> Config.load() end
    end

    configure.([stream], 4_194_303)
    assert_raise ArgumentError, ~r/at least 4 MiB/, fn -> Config.load() end
    configure.([stream, %{stream | name: "RECOVERY_OVERLAP"}], 4_194_304)
    assert_raise ArgumentError, ~r/one shared durable/, fn -> Config.load() end
  end

  test "source startup follows the recovery model and rejects unsafe stream overrides" do
    original = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter)

    on_exit(fn ->
      if original,
        do: Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, original),
        else: Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)
    end)

    bulk = Config.edge_record_stream()
    audit = Config.edge_record_audit_stream()

    configure = fn streams, bytes ->
      Application.put_env(:serviceradar_core, ServiceRadar.EventWriter,
        streams: streams,
        jetstream_sizes: %{
          max_bytes: %{
            bulk.stream_name => bytes,
            audit.stream_name => bytes
          },
          fallbacks: %{}
        }
      )
    end

    configure.([bulk, audit], 67_108_864)
    assert [loaded_bulk, loaded_audit] = Config.load().streams
    assert loaded_bulk.stream_retention == "workqueue"
    assert loaded_bulk.stream_discard == "new"
    assert loaded_bulk.stream_max_age == 0
    assert loaded_audit.stream_retention == "workqueue"
    assert loaded_audit.stream_max_age == 0

    for changes <- [
          %{stream_retention: "limits"},
          %{stream_discard: "old"},
          %{consumer_max_deliver: 5},
          %{dead_letter_after_deliveries: nil},
          %{stream_max_age: 86_400_000_000_000},
          %{allow_stream_fallback: true},
          %{consumer_deliver_policy: :new}
        ] do
      configure.([Map.merge(bulk, changes), audit], 67_108_864)

      assert_raise ArgumentError, ~r/unsafe EDGE_RECORD stream/, fn ->
        Config.load()
      end
    end

    configure.([bulk, audit], 4_194_303)
    assert_raise ArgumentError, ~r/at least 4 MiB/, fn -> Config.load() end
    configure.([bulk, %{bulk | name: "EDGE_RECORD_OVERLAP"}, audit], 67_108_864)
    assert_raise ArgumentError, ~r/one shared durable/, fn -> Config.load() end
  end

  describe "default_streams/0" do
    test "returns list of default stream configurations" do
      streams = Config.default_streams()

      assert is_list(streams)
      refute Enum.empty?(streams)

      # Check that expected streams are present
      stream_names = Enum.map(streams, & &1.name)
      assert "EVENTS" in stream_names
      assert "FALCO" in stream_names
      assert "TRIVY" in stream_names
      assert "K8S_INVENTORY" in stream_names
      assert "OTEL_METRICS" in stream_names
      assert "OTEL_TRACES" in stream_names
      assert "LOGS" in stream_names
      assert "METRICS" in stream_names
      assert "BMP_CAUSAL" in stream_names
      assert "ARANCINI_CAUSAL" in stream_names
      assert "ARANCINI_PEERS" in stream_names
      assert "ARANCINI_ROUTERS" in stream_names
      assert "SIEM_CAUSAL" in stream_names
      assert "ANALYTICS_PREDICTIONS" in stream_names
      refute "ATTRIBUTED_FLOW" in stream_names
      # Raw flows are on the dedicated flow pipeline, not the shared demand domain.
      refute "NETFLOW_RAW" in stream_names
      refute "SFLOW_RAW" in stream_names
    end

    test "jetstream_stream_name never treats SFLOW_RAW as a stream name" do
      assert Config.jetstream_stream_name(%{name: "SFLOW_RAW", subject: "flows.raw.sflow"}) ==
               "flows"

      assert Config.jetstream_stream_name(%{name: "NETFLOW_RAW", subject: "flows.raw.netflow"}) ==
               "flows"

      assert Config.jetstream_stream_name(%{
               name: "SFLOW_RAW",
               stream_name: "flows",
               subject: "flows.raw.sflow"
             }) == "flows"

      assert Config.jetstream_stream_name(%{name: "EVENTS", subject: "events.>"}) == "EVENTS"
    end

    test "default_flow_streams targets the dedicated flows stream" do
      streams = Config.default_flow_streams()
      names = Enum.map(streams, & &1.name)

      assert "NETFLOW_RAW" in names
      assert "SFLOW_RAW" in names

      for stream <- streams do
        assert stream.stream_name == "flows"
        assert String.starts_with?(stream.subject, "flows.raw.")
        # Pull/ack knobs are injected by load_flow/0 from env, not hard-coded here.
        refute Map.has_key?(stream, :consumer_pull_batch_size)
        refute Map.has_key?(stream, :consumer_max_ack_pending)
        assert stream.stream_retention == "limits"
        assert stream.stream_discard == "old"
        # Must not fall back onto events. Whether the shape is reconciled is
        # decided by the `serviceradar.owner` claim, not a fixed flag.
        assert stream.allow_stream_fallback == false
        refute Map.has_key?(stream, :reconcile_stream_shape)
      end
    end

    test "load_flow gives every flow consumer the 1 GiB fallback and the claim" do
      streams = Config.load_flow().streams
      assert streams != []

      for stream <- streams do
        assert stream.stream_name == "flows"
        assert stream.stream_max_bytes == 1_073_741_824
        assert stream.stream_replicas == 1
        assert stream.stream_owner_claim == "event-writer"
        refute Map.has_key?(stream, :reconcile_stream_shape)
      end
    end

    test "default_streams still routes K8s inventory snapshots" do
      assert Enum.any?(Config.default_streams(), &(&1.name == "K8S_INVENTORY"))

      inv = Enum.find(Config.default_streams(), &(&1.name == "K8S_INVENTORY"))
      assert inv.stream_name == "k8s_inventory"
      assert inv.subject == "inventory.k8s.public_endpoints"
      assert inv.processor == ServiceRadar.EventWriter.Processors.K8sPublicEndpoints

      assert Enum.any?(Config.default_streams(), &(&1.name == "K8S_NODES"))
      nodes = Enum.find(Config.default_streams(), &(&1.name == "K8S_NODES"))
      assert nodes.stream_name == "k8s_inventory"
      assert nodes.subject == "inventory.k8s.nodes"
      assert nodes.processor == ServiceRadar.EventWriter.Processors.K8sNodes
    end

    test "load_flow uses long-poll and independent demand knobs" do
      flow = Config.load_flow()

      assert Enum.all?(flow.streams, &Config.flows_stream_consumer?/1)
      assert flow.pull_expires_ns == Config.default_flow_pull_expires_ns()
      assert flow.consumer_pull_batch_size == Config.default_flow_pull_batch_size()
      assert flow.max_ack_pending == Config.default_flow_max_ack_pending()

      for stream <- flow.streams do
        assert stream.consumer_pull_batch_size == flow.consumer_pull_batch_size
        assert stream.consumer_max_ack_pending == flow.max_ack_pending
      end
    end

    test "load_flow consumes attribution observations from the flows stream with their own processor" do
      flow = Config.load_flow()

      assert [observations] =
               Enum.filter(flow.streams, &(&1.subject == "flows.attribution.observations"))

      assert Config.jetstream_stream_name(observations) == "flows"

      assert observations.processor ==
               ServiceRadar.EventWriter.Processors.FlowAttributionObservations

      assert observations.allow_stream_fallback == false
      refute Config.flow_stream?(observations)
      refute Enum.any?(flow.streams, &(&1.name == "FLOW_ATTRIBUTION_OBSERVATIONS_EVENTS_DRAIN"))
    end

    test "load_flow injects EVENT_WRITER_FLOW_* overrides into each stream" do
      System.put_env("EVENT_WRITER_FLOW_CONSUMER_PULL_BATCH_SIZE", "99")
      System.put_env("EVENT_WRITER_FLOW_MAX_ACK_PENDING", "777")

      on_exit(fn ->
        System.delete_env("EVENT_WRITER_FLOW_CONSUMER_PULL_BATCH_SIZE")
        System.delete_env("EVENT_WRITER_FLOW_MAX_ACK_PENDING")
      end)

      flow = Config.load_flow()
      assert flow.consumer_pull_batch_size == 99
      assert flow.max_ack_pending == 777

      for stream <- flow.streams do
        assert stream.consumer_pull_batch_size == 99
        assert stream.consumer_max_ack_pending == 777
      end
    end

    test "load_flow declares no events-stream residual drains" do
      flow = Config.load_flow()
      assert flow.streams != []

      for stream <- flow.streams do
        assert stream.stream_name == "flows"
        refute Map.get(stream, :best_effort, false)
        refute String.ends_with?(stream.name, "_EVENTS_DRAIN")
      end

      # The pre-cutover durables stay addressable by their live names.
      assert Config.durable_name("serviceradar-event-writer", "NETFLOW_RAW") ==
               "serviceradar-event-writer-netflow-raw"
    end

    test "flow_subject_stream_name is collision-free for similar subjects" do
      a = Config.flow_subject_stream_name("flows.raw.ipfix-v10")
      b = Config.flow_subject_stream_name("flows.raw.ipfix_v10")
      assert a != b
      assert String.starts_with?(a, "FLOW_IPFIX_V10_")
      assert String.starts_with?(b, "FLOW_IPFIX_V10_")
    end

    test "flow_subject_stream_name stays short for long subjects" do
      long = "flows.raw." <> String.duplicate("vendor-segment-", 20) <> "leaf"
      name = Config.flow_subject_stream_name(long)
      assert byte_size(name) < 48
      assert String.starts_with?(name, "FLOW_")
      # trailing 8-char hash retained
      assert Regex.match?(~r/_[a-f0-9]{8}$/, name)
    end

    test "durable_name stays within NATS 255-byte limit; long base keeps stream hash" do
      long_key = "FLOW_" <> String.duplicate("X", 300) <> "_abcd1234"
      name = Config.durable_name("serviceradar-event-writer", long_key)
      assert byte_size(name) <= 255

      long_base = String.duplicate("x", 253)
      a = Config.durable_name(long_base, "OTEL_METRICS")
      b = Config.durable_name(long_base, "OTEL_TRACES")
      assert byte_size(a) <= 255
      assert byte_size(b) <= 255
      assert a != b
      # Reserved hash suffix differs per stream key
      assert String.slice(a, -8, 8) != String.slice(b, -8, 8)
    end

    test "durable_name keeps short names backward compatible" do
      assert Config.durable_name("serviceradar-event-writer", "NETFLOW_RAW") ==
               "serviceradar-event-writer-netflow-raw"
    end

    test "exact_nats_subject? allows embedded star but rejects whole-token wildcards" do
      assert Config.exact_nats_subject?("flows.raw.vendor*name")
      assert Config.exact_raw_flow_subject?("flows.raw.vendor*name")
      refute Config.exact_raw_flow_subject?("flow.host-slice.agent-1")
      refute Config.flow_stream?(%{subject: "flow.host-slice.agent-1"})
      refute Config.exact_nats_subject?("flows.raw.>")
      refute Config.exact_nats_subject?("flows.raw.*")
      refute Config.exact_nats_subject?("flows.raw.*.leaf")
    end

    test "extra_flow_subjects accepts embedded star literals" do
      System.put_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS", "flows.raw.vendor*name")
      on_exit(fn -> System.delete_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS") end)

      assert Config.extra_flow_subjects() == ["flows.raw.vendor*name"]
    end

    test "extra_flow_subjects raises on whole-token wildcards" do
      System.put_env(
        "EVENT_WRITER_FLOW_EXTRA_SUBJECTS",
        "flows.raw.>,flows.raw.ipfix"
      )

      on_exit(fn -> System.delete_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS") end)

      assert_raise ArgumentError, ~r/wildcard filters that intersect/, fn ->
        Config.extra_flow_subjects()
      end
    end

    test "extra_flow_subjects fails closed on symbolic namespace overlap" do
      on_exit(fn ->
        System.delete_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS")
        System.delete_env("EVENT_WRITER_FLOW_DRAIN_EXTRA_SUBJECTS")
      end)

      for env_name <- [
            "EVENT_WRITER_FLOW_EXTRA_SUBJECTS",
            "EVENT_WRITER_FLOW_DRAIN_EXTRA_SUBJECTS"
          ],
          subject <- ["flows.*.vendor", "*.raw.vendor", "flow.*.vendor"] do
        System.delete_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS")
        System.delete_env("EVENT_WRITER_FLOW_DRAIN_EXTRA_SUBJECTS")
        System.put_env(env_name, subject)

        assert_raise ArgumentError, ~r/wildcard filters that intersect/, fn ->
          Config.extra_flow_subjects()
        end
      end
    end

    test "extra_flow_subjects raises on host-slice intermediates" do
      System.put_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS", "flow.host-slice.agent-1")
      on_exit(fn -> System.delete_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS") end)

      assert_raise ArgumentError, ~r/flow\.host-slice/, fn ->
        Config.extra_flow_subjects()
      end
    end

    test "load_flow rejects wildcard and host-slice in custom flow_streams" do
      previous = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])

      Application.put_env(
        :serviceradar_core,
        ServiceRadar.EventWriter,
        Keyword.put(previous, :flow_streams, [
          %{
            name: "NETFLOW_RAW",
            stream_name: "flows",
            subject: "flows.raw.>",
            processor: Flows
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
            %{name: "FLOWS_RAW", subject: subject, processor: Flows}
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
          %{name: "FLOWS_RAW", subject: "flows.*.vendor", processor: Flows}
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
            subject: "flow.host-slice.agent-1",
            processor: Flows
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
              subject: "otel.metrics.>",
              processor: ServiceRadar.EventWriter.Processors.OtelMetrics
            },
            %{
              name: "OTEL_TRACES",
              subject: "otel.traces.>",
              processor: ServiceRadar.EventWriter.Processors.OtelTraces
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
            processor: Flows,
            consumer_pull_batch_size: 256,
            consumer_max_ack_pending: 2048,
            allow_stream_fallback: false,
            reconcile_stream_shape: false
          },
          %{
            name: "SFLOW_RAW",
            stream_name: "flows",
            subject: "flows.raw.sflow",
            processor: Flows,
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
            processor: Flows,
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
      assert falco.processor == ServiceRadar.EventWriter.Processors.FalcoEvents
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
      assert scan.processor == ServiceRadar.EventWriter.Processors.AdhocScan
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
      assert metrics.processor == ServiceRadar.EventWriter.Processors.Metrics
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
        assert Map.has_key?(stream, :processor)
        assert Map.has_key?(stream, :batch_size)
        assert Map.has_key?(stream, :batch_timeout)
      end
    end

    test "stream processors are valid modules" do
      for stream <- Config.default_streams() do
        assert is_atom(stream.processor)
        # Processor module name should contain "Processors"
        assert String.contains?(Atom.to_string(stream.processor), "Processors")
      end
    end
  end

  describe "load/0" do
    test "worker flow control can be overridden for EVENTS independently of other events stream consumers" do
      vars = %{
        "EVENT_WRITER_EVENTS_PULL_BATCH_SIZE" => "24",
        "EVENT_WRITER_EVENTS_MAX_ACK_PENDING" => "192"
      }

      previous = Map.new(vars, fn {name, _} -> {name, System.get_env(name)} end)

      on_exit(fn ->
        Enum.each(previous, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)
      end)

      original = Config.load().streams
      System.put_env(vars)
      streams = Config.load().streams
      events = Enum.find(streams, &(&1.name == "EVENTS"))

      assert events.consumer_pull_batch_size == 24
      assert events.consumer_max_ack_pending == 192

      assert Enum.reject(streams, &(&1.name == "EVENTS")) ==
               Enum.reject(original, &(&1.name == "EVENTS"))
    end

    test "returns Config struct" do
      config = Config.load()

      assert %Config{} = config
      assert is_boolean(config.enabled)
      assert is_map(config.nats)
      assert is_integer(config.batch_size)
      assert is_integer(config.batch_timeout)
      assert is_binary(config.consumer_name)
      assert is_list(config.streams)
    end

    test "loads default NATS configuration" do
      config = Config.load()

      assert config.nats.host == "localhost"
      assert config.nats.port == 4222
    end

    test "builds stable durable names for stream configs" do
      assert Config.durable_name("serviceradar-event-writer", "OTEL_METRICS") ==
               "serviceradar-event-writer-otel-metrics"

      assert Config.durable_name("serviceradar-event-writer", "ARANCINI_CAUSAL") ==
               "serviceradar-event-writer-arancini-causal"
    end

    # The consumer reconciler deletes every retired durable, so a retired name
    # that matches a durable EventWriter still builds would delete a live
    # consumer, and its pending messages with it, on every restart.
    test "no retired consumer is a durable the shared or flow pipeline builds" do
      config = Config.load()

      live =
        for pipeline <- [config, Config.load_flow()],
            stream <- pipeline.streams,
            into: MapSet.new() do
          key = Map.get(stream, :durable_source_name) || stream.name

          {Config.jetstream_stream_name(stream), Config.durable_name(pipeline.consumer_name, key)}
        end

      for retired <- config.retired_consumers do
        refute MapSet.member?(live, {retired.stream_name, retired.consumer_name}),
               "retired consumer #{retired.stream_name}/#{retired.consumer_name} is a live durable"
      end
    end

    test "retires orphan raw-flow drain and attributed-flow durables on events and attributed_flow" do
      config = Config.load()
      retired = MapSet.new(config.retired_consumers, &{&1.stream_name, &1.consumer_name})

      assert MapSet.member?(retired, {"events", "serviceradar-event-writer-sflow-raw"})
      assert MapSet.member?(retired, {"events", "serviceradar-event-writer-netflow-raw"})
      assert MapSet.member?(retired, {"events", "serviceradar-event-writer-attributed-flow"})

      assert MapSet.member?(
               retired,
               {"attributed_flow", "serviceradar-event-writer-attributed-flow"}
             )

      refute MapSet.member?(retired, {"flows", "serviceradar-event-writer-sflow-raw"})
      refute MapSet.member?(retired, {"flows", "serviceradar-event-writer-netflow-raw"})
    end

    test "uses default batch settings" do
      config = Config.load()

      assert config.batch_size == 100
      assert config.batch_timeout == 1000
    end

    test "uses default consumer name" do
      config = Config.load()

      assert config.consumer_name == "serviceradar-event-writer"
    end

    test "parses NATS URL from environment" do
      System.put_env("EVENT_WRITER_NATS_URL", "nats://custom-host:5222")
      on_exit(fn -> System.delete_env("EVENT_WRITER_NATS_URL") end)

      config = Config.load()

      assert config.nats.host == "custom-host"
      assert config.nats.port == 5222
    end

    @tag :tmp_dir
    test "a blank credentials override keeps the configured credentials", %{tmp_dir: dir} do
      creds_file = Path.join(dir, "shared.creds")

      user = CertificateAuthorizationToken.new_key(:user)
      jwt = user_jwt(user)
      File.write!(creds_file, creds(jwt, user.seed))

      previous = System.get_env("EVENT_WRITER_NATS_CREDS_FILE")

      on_exit(fn ->
        if previous,
          do: System.put_env("EVENT_WRITER_NATS_CREDS_FILE", previous),
          else: System.delete_env("EVENT_WRITER_NATS_CREDS_FILE")
      end)

      for blank <- ["", "  "] do
        System.put_env("EVENT_WRITER_NATS_CREDS_FILE", blank)
        nats = Config.build_nats_config(creds_file: creds_file)

        assert nats.creds_file == creds_file
        assert nats.jwt == jwt
        assert nats.nkey_seed == user.seed
      end
    end

    @tag :tmp_dir
    test "refuses a configured credentials file without a usable JWT and seed", %{tmp_dir: dir} do
      user = CertificateAuthorizationToken.new_key(:user)
      other = CertificateAuthorizationToken.new_key(:user)
      jwt = user_jwt(user)
      [header, body, _signature] = String.split(jwt, ".")
      [_, _, other_signature] = other |> user_jwt() |> String.split(".")

      previous = System.get_env("EVENT_WRITER_NATS_CREDS_FILE")
      System.delete_env("EVENT_WRITER_NATS_CREDS_FILE")

      on_exit(fn ->
        if previous, do: System.put_env("EVENT_WRITER_NATS_CREDS_FILE", previous)
      end)

      for {name, content} <- [
            {"missing", nil},
            {"empty", ""},
            {"jwt-only", jwt_block(jwt)},
            {"seed-only", seed_block(user.seed)},
            {"text-jwt", creds("synthetic-jwt", user.seed)},
            {"unsigned-jwt", creds(header <> "." <> body <> ".", user.seed)},
            {"forged-jwt", creds(Enum.join([header, body, other_signature], "."), user.seed)},
            {"text-seed", creds(jwt, "synthetic-seed")},
            {"other-seed", creds(jwt, other.seed)}
          ] do
        creds_file = Path.join(dir, "#{name}.creds")
        if content, do: File.write!(creds_file, content)

        assert_raise ArgumentError, ~r/#{name}\.creds is unusable/, fn ->
          Config.build_nats_config(creds_file: creds_file)
        end
      end
    end

    test "parses batch settings from environment" do
      System.put_env("EVENT_WRITER_BATCH_SIZE", "200")
      System.put_env("EVENT_WRITER_BATCH_TIMEOUT", "2000")

      on_exit(fn ->
        System.delete_env("EVENT_WRITER_BATCH_SIZE")
        System.delete_env("EVENT_WRITER_BATCH_TIMEOUT")
      end)

      config = Config.load()

      assert config.batch_size == 200
      assert config.batch_timeout == 2000
    end

    test "parses consumer name from environment" do
      System.put_env("EVENT_WRITER_CONSUMER_NAME", "custom-consumer")
      on_exit(fn -> System.delete_env("EVENT_WRITER_CONSUMER_NAME") end)

      config = Config.load()

      assert config.consumer_name == "custom-consumer"
    end
  end

  describe "flow-control configuration" do
    test "defaults bound in-flight tightly, not at the old 5000" do
      config = Config.load()

      assert config.max_ack_pending == 256
      assert config.consumer_pull_batch_size == 16
      assert config.max_ack_pending < 5_000
      assert config.processor_concurrency == 10
      assert config.ack_wait_ns == 120_000_000_000
      assert config.max_deliver == 5
    end

    test "exposes the documented defaults" do
      assert Config.default_max_ack_pending() == 256
      assert Config.default_consumer_pull_batch_size() == 16
      assert Config.default_processor_concurrency() == 10
      assert Config.default_ack_wait_ns() == 120_000_000_000
      assert Config.default_max_deliver() == 5
    end

    test "max_ack_pending is tunable from the environment without a rebuild" do
      System.put_env("EVENT_WRITER_MAX_ACK_PENDING", "512")
      on_exit(fn -> System.delete_env("EVENT_WRITER_MAX_ACK_PENDING") end)

      assert Config.load().max_ack_pending == 512
    end

    test "pull batch size is tunable from the environment without a rebuild" do
      System.put_env("EVENT_WRITER_CONSUMER_PULL_BATCH_SIZE", "32")
      on_exit(fn -> System.delete_env("EVENT_WRITER_CONSUMER_PULL_BATCH_SIZE") end)

      assert Config.load().consumer_pull_batch_size == 32
    end

    test "processor concurrency is tunable from the environment" do
      System.put_env("EVENT_WRITER_PROCESSOR_CONCURRENCY", "20")
      on_exit(fn -> System.delete_env("EVENT_WRITER_PROCESSOR_CONCURRENCY") end)

      assert Config.load().processor_concurrency == 20
    end

    test "ack_wait is configured in seconds and stored as nanoseconds" do
      System.put_env("EVENT_WRITER_ACK_WAIT_SECONDS", "90")
      on_exit(fn -> System.delete_env("EVENT_WRITER_ACK_WAIT_SECONDS") end)

      assert Config.load().ack_wait_ns == 90_000_000_000
    end

    test "max_deliver is tunable from the environment" do
      System.put_env("EVENT_WRITER_MAX_DELIVER", "3")
      on_exit(fn -> System.delete_env("EVENT_WRITER_MAX_DELIVER") end)

      assert Config.load().max_deliver == 3
    end

    test "invalid or non-positive env values fall back to safe defaults" do
      System.put_env("EVENT_WRITER_MAX_ACK_PENDING", "0")
      System.put_env("EVENT_WRITER_PROCESSOR_CONCURRENCY", "not-a-number")

      on_exit(fn ->
        System.delete_env("EVENT_WRITER_MAX_ACK_PENDING")
        System.delete_env("EVENT_WRITER_PROCESSOR_CONCURRENCY")
      end)

      config = Config.load()
      assert config.max_ack_pending == 256
      assert config.processor_concurrency == 10
    end
  end

  describe "stream retention guard" do
    test "every consumer of the shared events stream carries the bounded fallback" do
      events_consumers =
        Enum.filter(default_sized_streams(), &(Config.jetstream_stream_name(&1) == "events"))

      assert Enum.any?(events_consumers, &(&1.name == "EVENTS"))

      for stream <- events_consumers do
        assert stream.stream_retention == "limits"
        assert stream.stream_discard == "old"
        # The EventWriter fallback (2 GiB), never the old hardcoded 8 GiB that
        # overwrote the log-collector's budgeted size on every start.
        assert stream.stream_max_bytes == 2 * @gib
        assert stream.stream_max_age == 86_400_000_000_000
        assert stream.stream_owner_claim == "event-writer"
      end

      events = Enum.find(Config.default_streams(), &(&1.name == "EVENTS"))
      refute Map.has_key?(events, :stream_max_bytes)
    end

    test "ARANCINI_CAUSAL is created with a finite fallback and the event-writer claim" do
      arancini = Enum.find(default_sized_streams(), &(&1.name == "ARANCINI_CAUSAL"))

      assert arancini.stream_max_bytes == @gib
      assert arancini.stream_max_age == 86_400_000_000_000
      assert arancini.stream_replicas == 1
      assert arancini.stream_discard == "old"
      assert arancini.stream_owner_claim == "event-writer"
    end

    test "trivy_reports is created with a finite max_bytes" do
      trivy = Enum.find(default_sized_streams(), &(&1.name == "TRIVY"))

      assert trivy.stream_max_bytes == @gib
      refute Map.has_key?(trivy, :stream_owner_claim)
    end

    test "Config.load applies the configured JetStream sizes" do
      previous = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter, [])

      env = %{
        "SERVICERADAR_JS_TRIVY_REPORTS_MAX_BYTES" => "3000000",
        "SERVICERADAR_JS_K8S_INVENTORY_MAX_BYTES" => "4000000",
        "SERVICERADAR_JS_ARANCINI_CAUSAL_FALLBACK_MAX_BYTES" => "5000000",
        "SERVICERADAR_JS_EVENTS_FALLBACK_REPLICAS" => "3"
      }

      sizes = sizes_from(env)

      Application.put_env(
        :serviceradar_core,
        ServiceRadar.EventWriter,
        Keyword.merge(previous, streams: Config.default_streams(), jetstream_sizes: sizes)
      )

      on_exit(fn ->
        Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, previous)
      end)

      streams = Map.new(Config.load().streams, &{&1.name, &1})

      assert streams["TRIVY"].stream_max_bytes == 3_000_000
      assert streams["K8S_INVENTORY"].stream_max_bytes == 4_000_000
      assert streams["K8S_NODES"].stream_max_bytes == 4_000_000
      assert streams["ARANCINI_CAUSAL"].stream_max_bytes == 5_000_000
      assert streams["LOGS"].stream_replicas == 3
      assert streams["METRICS"].stream_max_bytes == @gib
    end
  end

  describe "jetstream_sizes_from_env!/1" do
    test "uses the compiled defaults when nothing is set" do
      assert sizes_from(%{}) == Config.default_jetstream_sizes()

      assert Config.default_jetstream_sizes() == %{
               max_bytes: %{
                 "metrics" => @gib,
                 "k8s_inventory" => @gib,
                 "analytics_predictions" => @gib,
                 "mtr_results" => @gib,
                 "scan_results" => 268_435_456,
                 "trivy_reports" => @gib,
                 "MQTT_EVENTS" => 268_435_456,
                 "TELEMETRY_EDGE_RECORD_V1_BULK" => @gib,
                 "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK" => 67_108_864,
                 "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK" => 67_108_864,
                 "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK" => 67_108_864,
                 "TELEMETRY_EDGE_RECORD_RECOVERY_V1" => 67_108_864
               },
               replicas: %{
                 "metrics" => 3,
                 "k8s_inventory" => 1,
                 "analytics_predictions" => 1,
                 "mtr_results" => 1,
                 "scan_results" => 3,
                 "trivy_reports" => 1,
                 "MQTT_EVENTS" => 1,
                 "TELEMETRY_EDGE_RECORD_V1_BULK" => 3,
                 "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK" => 3,
                 "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK" => 3,
                 "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK" => 3,
                 "TELEMETRY_EDGE_RECORD_RECOVERY_V1" => 3
               },
               fallbacks: %{
                 "events" => %{max_bytes: 2 * @gib, replicas: 1},
                 "flows" => %{max_bytes: @gib, replicas: 1},
                 "ARANCINI_CAUSAL" => %{max_bytes: @gib, replicas: 1}
               }
             }
    end

    test "reads every EventWriter stream variable" do
      env = %{
        "SERVICERADAR_JS_METRICS_MAX_BYTES" => "11",
        "SERVICERADAR_JS_K8S_INVENTORY_MAX_BYTES" => "12",
        "SERVICERADAR_JS_ANALYTICS_PREDICTIONS_MAX_BYTES" => "13",
        "SERVICERADAR_JS_MTR_RESULTS_MAX_BYTES" => "14",
        "SERVICERADAR_JS_SCAN_RESULTS_MAX_BYTES" => "15",
        "SERVICERADAR_JS_TRIVY_REPORTS_MAX_BYTES" => "16",
        "SERVICERADAR_JS_MQTT_EVENTS_MAX_BYTES" => "24",
        "SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_V1_BULK_MAX_BYTES" => "33554432",
        "SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK_MAX_BYTES" => "17",
        "SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK_MAX_BYTES" => "18",
        "SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_DLQ_V1_BULK_MAX_BYTES" => "19",
        "SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_RECOVERY_V1_MAX_BYTES" => "4194304",
        "SERVICERADAR_JS_METRICS_REPLICAS" => "1",
        "SERVICERADAR_JS_K8S_INVENTORY_REPLICAS" => "3",
        "SERVICERADAR_JS_ANALYTICS_PREDICTIONS_REPLICAS" => "3",
        "SERVICERADAR_JS_MTR_RESULTS_REPLICAS" => "3",
        "SERVICERADAR_JS_SCAN_RESULTS_REPLICAS" => "1",
        "SERVICERADAR_JS_TRIVY_REPORTS_REPLICAS" => "3",
        "SERVICERADAR_JS_MQTT_EVENTS_REPLICAS" => "3",
        "SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_V1_BULK_REPLICAS" => "1",
        "SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK_REPLICAS" => "1",
        "SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK_REPLICAS" => "1",
        "SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_DLQ_V1_BULK_REPLICAS" => "1",
        "SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_RECOVERY_V1_REPLICAS" => "1",
        "SERVICERADAR_JS_EVENTS_FALLBACK_MAX_BYTES" => "21",
        "SERVICERADAR_JS_EVENTS_FALLBACK_REPLICAS" => "3",
        "SERVICERADAR_JS_FLOWS_FALLBACK_MAX_BYTES" => "22",
        "SERVICERADAR_JS_FLOWS_FALLBACK_REPLICAS" => "2",
        "SERVICERADAR_JS_ARANCINI_CAUSAL_FALLBACK_MAX_BYTES" => "23",
        "SERVICERADAR_JS_ARANCINI_CAUSAL_FALLBACK_REPLICAS" => "1"
      }

      assert sizes_from(env) == %{
               max_bytes: %{
                 "metrics" => 11,
                 "k8s_inventory" => 12,
                 "analytics_predictions" => 13,
                 "mtr_results" => 14,
                 "scan_results" => 15,
                 "trivy_reports" => 16,
                 "MQTT_EVENTS" => 24,
                 "TELEMETRY_EDGE_RECORD_V1_BULK" => 33_554_432,
                 "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK" => 17,
                 "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK" => 18,
                 "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK" => 19,
                 "TELEMETRY_EDGE_RECORD_RECOVERY_V1" => 4_194_304
               },
               replicas: %{
                 "metrics" => 1,
                 "k8s_inventory" => 3,
                 "analytics_predictions" => 3,
                 "mtr_results" => 3,
                 "scan_results" => 1,
                 "trivy_reports" => 3,
                 "MQTT_EVENTS" => 3,
                 "TELEMETRY_EDGE_RECORD_V1_BULK" => 1,
                 "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK" => 1,
                 "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK" => 1,
                 "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK" => 1,
                 "TELEMETRY_EDGE_RECORD_RECOVERY_V1" => 1
               },
               fallbacks: %{
                 "events" => %{max_bytes: 21, replicas: 3},
                 "flows" => %{max_bytes: 22, replicas: 2},
                 "ARANCINI_CAUSAL" => %{max_bytes: 23, replicas: 1}
               }
             }

      [edge] =
        Config.apply_jetstream_sizes([Config.edge_record_stream()], sizes_from(env))

      assert edge.stream_max_bytes == 33_554_432
      assert edge.stream_replicas == 1
    end

    test "treats an empty or whitespace-only variable as unset" do
      sizes =
        sizes_from(%{
          "SERVICERADAR_JS_TRIVY_REPORTS_MAX_BYTES" => "",
          "SERVICERADAR_JS_FLOWS_FALLBACK_MAX_BYTES" => "   ",
          "SERVICERADAR_JS_FLOWS_FALLBACK_REPLICAS" => " "
        })

      assert sizes == Config.default_jetstream_sizes()
    end

    test "fails naming the variable for a non-positive or non-integer value" do
      invalid = [
        {"SERVICERADAR_JS_TRIVY_REPORTS_MAX_BYTES", "abc"},
        {"SERVICERADAR_JS_METRICS_MAX_BYTES", "0"},
        {"SERVICERADAR_JS_EVENTS_FALLBACK_MAX_BYTES", "-5"},
        {"SERVICERADAR_JS_FLOWS_FALLBACK_MAX_BYTES", "1.5"},
        {"SERVICERADAR_JS_ARANCINI_CAUSAL_FALLBACK_REPLICAS", "0"},
        {"SERVICERADAR_JS_EVENTS_FALLBACK_REPLICAS", "three"}
      ]

      for {name, value} <- invalid do
        error = assert_raise ArgumentError, fn -> sizes_from(%{name => value}) end
        assert error.message =~ name
      end
    end

    test "names each variable after its JetStream stream" do
      assert Config.jetstream_env_name("k8s_inventory", "MAX_BYTES") ==
               "SERVICERADAR_JS_K8S_INVENTORY_MAX_BYTES"

      assert Config.jetstream_env_name("ARANCINI_CAUSAL", "FALLBACK_REPLICAS") ==
               "SERVICERADAR_JS_ARANCINI_CAUSAL_FALLBACK_REPLICAS"
    end
  end

  describe "ack_wait_ms/0" do
    test "returns the effective consumer ack_wait in milliseconds" do
      original = Application.get_env(:serviceradar_core, ServiceRadar.EventWriter)
      original_env = System.get_env("EVENT_WRITER_ACK_WAIT_SECONDS")
      System.delete_env("EVENT_WRITER_ACK_WAIT_SECONDS")
      Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)

      on_exit(fn ->
        if original,
          do: Application.put_env(:serviceradar_core, ServiceRadar.EventWriter, original),
          else: Application.delete_env(:serviceradar_core, ServiceRadar.EventWriter)

        if original_env,
          do: System.put_env("EVENT_WRITER_ACK_WAIT_SECONDS", original_env),
          else: System.delete_env("EVENT_WRITER_ACK_WAIT_SECONDS")
      end)

      assert Config.ack_wait_ms() == div(Config.default_ack_wait_ns(), 1_000_000)

      Application.put_env(:serviceradar_core, ServiceRadar.EventWriter,
        ack_wait_ns: 60_000_000_000
      )

      assert Config.ack_wait_ms() == 60_000

      System.put_env("EVENT_WRITER_ACK_WAIT_SECONDS", "45")
      assert Config.ack_wait_ms() == 45_000
    end
  end

  defp default_sized_streams do
    Config.apply_jetstream_sizes(Config.default_streams(), Config.default_jetstream_sizes())
  end

  defp sizes_from(env), do: Config.jetstream_sizes_from_env!(&Map.get(env, &1))

  defp creds(jwt, seed), do: jwt_block(jwt) <> "\n" <> seed_block(seed)

  defp jwt_block(jwt) do
    "-----BEGIN NATS USER JWT-----\n#{jwt}\n------END NATS USER JWT------\n"
  end

  defp seed_block(seed) do
    "-----BEGIN USER NKEY SEED-----\n#{seed}\n------END USER NKEY SEED------\n"
  end

  defp user_jwt(user) do
    {:ok, account} =
      NKEYS.Keypair.from_seed(CertificateAuthorizationToken.new_key(:account).seed)

    claims = %{
      "iss" => NKEYS.Keypair.public_key(account),
      "sub" => user.public_key,
      "nats" => %{"type" => "user", "version" => 2}
    }

    unsigned =
      Enum.map_join([%{"typ" => "JWT", "alg" => "ed25519-nkey"}, claims], ".", fn part ->
        part |> Jason.encode!() |> Base.url_encode64(padding: false)
      end)

    signature = account |> NKEYS.Keypair.sign(unsigned) |> Base.url_encode64(padding: false)
    unsigned <> "." <> signature
  end
end
