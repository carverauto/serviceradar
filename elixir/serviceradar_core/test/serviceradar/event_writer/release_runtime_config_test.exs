defmodule ServiceRadar.EventWriter.ReleaseRuntimeConfigTest do
  use ExUnit.Case, async: false

  @moduletag :db_free
  # The release loads serviceradar_core_elx's runtime config, not this app's,
  # and it once carried a stale ATTRIBUTED_FLOW registration nothing consumes.
  @runtime_config Path.expand("../../../../serviceradar_core_elx/config/runtime.exs", __DIR__)
  @external_resource @runtime_config

  test "release config provisions no attributed-flow subject, stream, or durable" do
    event_writer = event_writer_config()

    for entry <- provisioned_entries(event_writer) do
      refute entry[:name] in ["ATTRIBUTED_FLOW", "ATTRIBUTED_FLOW_EVENTS_DRAIN"],
             "release config must not provision #{inspect(entry[:name])}"

      refute entry[:stream_name] == "attributed_flow",
             "release config must not consume stream #{inspect(entry[:stream_name])}"

      subject = entry[:subject] || ""

      refute String.starts_with?(subject, "flow.attributed."),
             "release config must not consume #{inspect(subject)}"
    end
  end

  test "release config declares no events-stream flow drains" do
    event_writer = event_writer_config()

    for entry <- provisioned_entries(event_writer) do
      refute String.ends_with?(entry[:name] || "", "_EVENTS_DRAIN"),
             "release config must not declare #{inspect(entry[:name])}"

      refute entry[:stream_name] == "events" and
               String.starts_with?(entry[:subject] || "", "flows.raw."),
             "release config must not drain #{inspect(entry[:subject])} from events"
    end
  end

  test "release config leaves addons.records.webhook.v1 to Webhooks.RecordConsumer" do
    entry =
      event_writer_config()
      |> provisioned_entries()
      |> Enum.find(&(&1[:subject] == "addons.records.webhook.v1"))

    refute entry, "EventWriter release config must not consume addons.records.webhook.v1"
  end

  defp provisioned_entries(event_writer) do
    Enum.flat_map([:streams, :flow_streams], fn key ->
      entries = event_writer[key]

      assert is_list(entries) and entries != [],
             "release config must declare EventWriter #{inspect(key)}"

      entries
    end)
  end

  # Same minimal env the file needs to evaluate: a syntactically valid
  # cloak key and a dummy database URL (never connected), with telemetry coordination
  # enabled as the chart deploys it.
  @base_env %{
    "TELEMETRY_WRITER_ENABLED" => "true",
    "NATS_CREDS_FILE" => "/run/serviceradar/creds/core.creds",
    "CLOAK_KEY" => Base.encode64(:binary.copy(<<7>>, 32)),
    "DATABASE_URL" => "ecto://user:pass@localhost/release_config_test",
    "SERVICERADAR_ASH_OBAN_SCHEDULER_ENABLED" => "false"
  }

  test "writer-only release supplies Core coordinator connection and shared durable settings" do
    config =
      event_writer_config(%{
        "TELEMETRY_WRITER_ENABLED" => "true",
        "EVENT_WRITER_CONSUMER_NAME" => "example-writer",
        "NATS_URL" => "nats://broker.example.com:4222"
      })

    refute Keyword.has_key?(config, :enabled)
    assert config[:consumer_name] == "example-writer"
    assert config[:nats][:host] == "broker.example.com"
    assert config[:nats][:creds_file] == @base_env["NATS_CREDS_FILE"]
  end

  test "both boot paths strictly parse live acknowledgement settings" do
    for path <- ["config/runtime.exs", @runtime_config] do
      defaults = event_writer_config(%{}, path)
      assert defaults[:max_ack_pending] == 256
      assert defaults[:ack_wait_ns] == 120_000_000_000
      refute Keyword.has_key?(defaults, :flow_max_ack_pending)

      tuned =
        event_writer_config(
          %{
            "EVENT_WRITER_MAX_ACK_PENDING" => "512",
            "EVENT_WRITER_ACK_WAIT_SECONDS" => "90",
            "EVENT_WRITER_FLOW_MAX_ACK_PENDING" => "2048"
          },
          path
        )

      assert tuned[:max_ack_pending] == 512
      assert tuned[:ack_wait_ns] == 90_000_000_000
      assert tuned[:flow_max_ack_pending] == 2048

      for env_name <- [
            "EVENT_WRITER_MAX_ACK_PENDING",
            "EVENT_WRITER_ACK_WAIT_SECONDS",
            "EVENT_WRITER_FLOW_MAX_ACK_PENDING"
          ],
          bad <- ["1_024", "0", "-5", "abc", ""] do
        error =
          assert_raise ArgumentError, fn ->
            read_event_writer_config_once(%{env_name => bad}, path)
          end

        assert Exception.message(error) =~ env_name
      end
    end
  end

  test "both boot paths ignore retired Elixir ingestion settings" do
    for path <- ["config/runtime.exs", @runtime_config] do
      config =
        event_writer_config(
          %{
            "EVENT_WRITER_BATCH_SIZE" => "removed",
            "EVENT_WRITER_BATCH_TIMEOUT" => "removed",
            "EVENT_WRITER_MAX_DELIVER" => "removed",
            "EVENT_WRITER_PROCESSOR_CONCURRENCY" => "removed",
            "EVENT_WRITER_CONSUMER_PULL_BATCH_SIZE" => "removed",
            "EVENT_WRITER_FLOW_CONSUMER_PULL_BATCH_SIZE" => "removed",
            "EVENT_WRITER_FLOW_PULL_EXPIRES_NS" => "removed",
            "EVENT_WRITER_EVENTS_PULL_BATCH_SIZE" => "removed"
          },
          path
        )

      assert Keyword.fetch!(config, :streams) != []
      assert Keyword.fetch!(config, :flow_streams) != []

      assert Keyword.take(config, [
               :batch_size,
               :batch_timeout,
               :max_deliver,
               :processor_concurrency,
               :consumer_pull_batch_size,
               :flow_consumer_pull_batch_size,
               :flow_pull_expires_ns
             ]) == []
    end
  end

  @shared_subscription_prefix [
    {"EVENTS", "events", "events.>"},
    {"PDNS_OCSF", "events", "pdns.ocsf"},
    {"FALCO", "events", "falco.logs"},
    {"TRIVY", "trivy_reports", "trivy.report.>"},
    {"K8S_INVENTORY", "k8s_inventory", "inventory.k8s.public_endpoints"},
    {"K8S_NODES", "k8s_inventory", "inventory.k8s.nodes"},
    {"OTEL_METRICS", "events", "otel.metrics.>"},
    {"OTEL_TRACES", "events", "otel.traces.>"},
    {"LOGS", "events", "logs.>"},
    {"METRICS", "metrics", "metrics.>"},
    {"SCAN_RESULTS", "scan_results", "scans.results.>"},
    {"MTR_RESULTS", "mtr_results", "mtr.results.>"},
    {"ROUTING_TELEMETRY", "ROUTING_TELEMETRY", "routing.telemetry.>"},
    {"MQTT_EVENTS", "MQTT_EVENTS", "mqtt.events.>"},
    {"AVAILABILITY_TRANSITIONS", "events", "availability.transitions.>"},
    {"RUM_BEACONS", "events", "rum.beacons.>"},
    {"EXPOSURE_TRANSITIONS", nil, "vulnerability.assessment.transitions.>"},
    {"EXPOSURE_DIMENSIONS", nil, "exposure.dimensions.*"},
    {"EXPOSURE_RECOVERY", nil, "exposure.>"},
    {"ARANCINI_CAUSAL", "ARANCINI_CAUSAL", "arancini.updates.>"},
    {"ARANCINI_PEERS", "ARANCINI_CAUSAL", "arancini.peers.>"},
    {"ARANCINI_ROUTERS", "ARANCINI_CAUSAL", "arancini.routers.>"},
    {"SIEM_CAUSAL", "events", "siem.events.>"},
    {"ANALYTICS_PREDICTIONS", "analytics_predictions", "signals.analytics.predictions.>"},
    {"ANALYTICS_INVENTORY", "analytics_predictions", "signals.analytics.inventory.>"},
    {"EDGE_RECORD", "TELEMETRY_EDGE_RECORD_V1_BULK", "telemetry.edge-record.v1.bulk.>"},
    {"EDGE_RECORD_AUDIT", "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK",
     "telemetry.edge-record-audit.v1.bulk.>"},
    {"EDGE_RECORD_SECURITY_QUARANTINE", "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK",
     "telemetry.edge-record-security-quarantine.v1.bulk.>"}
  ]

  @edge_record_dlq {"EDGE_RECORD_DLQ", "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK",
                    "telemetry.edge-record-dlq.v1.bulk.>"}
  @edge_record_recovery {"EDGE_RECORD_RECOVERY", "TELEMETRY_EDGE_RECORD_RECOVERY_V1",
                         "telemetry.edge-record-recovery.v1"}

  test "runtime configs and defaults preserve ordered subscriptions and metrics delivery limits" do
    defaults = ServiceRadar.EventWriter.Config.default_streams()

    assert subscription_identities(defaults) ==
             @shared_subscription_prefix ++ [@edge_record_dlq, @edge_record_recovery]

    assert %{
             stream_duplicate_window: 120_000_000_000
           } =
             Enum.find(defaults, &(&1.name == "METRICS"))

    expected_runtime = @shared_subscription_prefix ++ [@edge_record_recovery, @edge_record_dlq]

    for path <- ["config/runtime.exs", @runtime_config] do
      config = event_writer_config(%{}, path)

      for entry <- provisioned_entries(config) do
        assert Map.take(entry, [
                 :batch_size,
                 :batch_timeout,
                 :consumer_pull_batch_size,
                 :consumer_max_deliver
               ]) == %{}

        refute Map.has_key?(entry, :processor), "#{path} binds an Elixir handler to #{entry.name}"
        refute entry.subject == "bmp.events.>"
      end

      streams = config[:streams]

      assert subscription_identities(streams) == expected_runtime

      assert [metrics] =
               Enum.filter(streams, &(&1.name == "METRICS"))

      refute Map.has_key?(metrics, :stream_duplicate_window)
    end
  end

  defp subscription_identities(streams) do
    Enum.map(streams, &{&1.name, Map.get(&1, :stream_name), &1.subject})
  end

  defp event_writer_config(overrides \\ %{}, path \\ @runtime_config) do
    read_event_writer_config_once(overrides, path)
  end

  defp read_event_writer_config_once(overrides, path) do
    env = Map.merge(@base_env, overrides)
    previous = Map.new(env, fn {key, _value} -> {key, System.get_env(key)} end)

    Enum.each(env, fn {key, value} -> System.put_env(key, value) end)

    try do
      Config.Reader.read!(path, env: :prod)[:serviceradar_core][
        ServiceRadar.EventWriter
      ]
    after
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end
  end
end
