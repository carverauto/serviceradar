defmodule ServiceRadar.EventWriter.ConfigTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.EventWriter.Config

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
  end
end
