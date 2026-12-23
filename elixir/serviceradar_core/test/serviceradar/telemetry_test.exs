defmodule ServiceRadar.TelemetryTest do
  use ExUnit.Case, async: true

  alias Elixir.Telemetry.Metrics.Counter
  alias Elixir.Telemetry.Metrics.LastValue
  alias ServiceRadar.Telemetry

  @ingestion_dashboard_path Path.expand(
                              "../../../../helm/serviceradar/dashboards/serviceradar-ingestion-edge.json",
                              __DIR__
                            )
  @external_resource @ingestion_dashboard_path

  setup do
    # Detach any existing handlers to avoid conflicts (ignore if not found)
    _ = :telemetry.detach("test-handler")

    # Clean up handlers after each test
    on_exit(fn ->
      _ = :telemetry.detach("test-handler")
    end)

    :ok
  end

  describe "emit_cluster_event/3" do
    test "emits cluster events with enriched metadata" do
      test_pid = self()

      :telemetry.attach(
        "test-handler",
        [:serviceradar, :cluster, :node_connected],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit_cluster_event(:node_connected, %{target_node: :test@localhost}, %{
        latency: 100
      })

      assert_receive {:event, [:serviceradar, :cluster, :node_connected], measurements, metadata}
      assert measurements == %{latency: 100}
      assert metadata.target_node == :test@localhost
      assert metadata.node == node()
      assert is_integer(metadata.timestamp)
    end
  end

  describe "emit_gateway_event/3" do
    test "emits gateway events" do
      test_pid = self()

      :telemetry.attach(
        "test-handler",
        [:serviceradar, :gateway, :registered],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit_gateway_event(
        :registered,
        %{partition_id: "p1", gateway_id: "gateway-001"},
        %{}
      )

      assert_receive {:event, [:serviceradar, :gateway, :registered], _, metadata}
      assert metadata.partition_id == "p1"
      assert metadata.gateway_id == "gateway-001"
    end
  end

  describe "emit_agent_event/3" do
    test "emits agent events" do
      test_pid = self()

      :telemetry.attach(
        "test-handler",
        [:serviceradar, :agent, :connected],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit_agent_event(:connected, %{agent_id: "agent-001"}, %{})

      assert_receive {:event, [:serviceradar, :agent, :connected], _, metadata}
      assert metadata.agent_id == "agent-001"
    end
  end

  describe "emit_registry_event/3" do
    test "emits registry events" do
      test_pid = self()

      :telemetry.attach(
        "test-handler",
        [:serviceradar, :registry, :lookup_hit],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit_registry_event(:lookup_hit, %{registry: :gateway}, %{duration: 50})

      assert_receive {:event, [:serviceradar, :registry, :lookup_hit], measurements, metadata}
      assert measurements.duration == 50
      assert metadata.registry == :gateway
    end
  end

  describe "emit_camera_relay_session_event/3" do
    test "emits camera relay lifecycle events with enriched metadata" do
      test_pid = self()

      :telemetry.attach(
        "test-handler",
        [:serviceradar, :camera_relay, :session, :closed],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit_camera_relay_session_event(
        :closed,
        %{
          relay_boundary: "core_elx",
          relay_session_id: "relay-1",
          termination_kind: "viewer_idle"
        },
        %{viewer_count: 0, sent_bytes: 1024}
      )

      assert_receive {:event, [:serviceradar, :camera_relay, :session, :closed], measurements,
                      metadata}

      assert measurements.viewer_count == 0
      assert measurements.sent_bytes == 1024
      assert metadata.relay_boundary == "core_elx"
      assert metadata.relay_session_id == "relay-1"
      assert metadata.termination_kind == "viewer_idle"
      assert metadata.node == node()
      assert is_integer(metadata.timestamp)
    end
  end

  describe "emit_camera_relay_analysis_event/3" do
    test "emits camera relay analysis events with enriched metadata" do
      test_pid = self()

      :telemetry.attach(
        "test-handler",
        [:serviceradar, :camera_relay, :analysis, :sample_dropped],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit_camera_relay_analysis_event(
        :sample_dropped,
        %{
          relay_boundary: "core_elx",
          relay_session_id: "relay-1",
          branch_id: "branch-1",
          reason: "backpressure"
        },
        %{payload_bytes: 1024, queue_length: 9}
      )

      assert_receive {:event, [:serviceradar, :camera_relay, :analysis, :sample_dropped],
                      measurements, metadata}

      assert measurements.payload_bytes == 1024
      assert measurements.queue_length == 9
      assert metadata.relay_boundary == "core_elx"
      assert metadata.relay_session_id == "relay-1"
      assert metadata.branch_id == "branch-1"
      assert metadata.reason == "backpressure"
      assert metadata.node == node()
      assert is_integer(metadata.timestamp)
    end

    test "emits analysis dispatch events" do
      test_pid = self()

      :telemetry.attach(
        "test-handler",
        [:serviceradar, :camera_relay, :analysis, :dispatch_failed],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit_camera_relay_analysis_event(
        :dispatch_failed,
        %{
          relay_boundary: "core_elx",
          relay_session_id: "relay-1",
          branch_id: "branch-1",
          worker_id: "worker-1",
          reason: "http_status_503"
        },
        %{inflight_count: 1, sequence: 7}
      )

      assert_receive {:event, [:serviceradar, :camera_relay, :analysis, :dispatch_failed],
                      measurements, metadata}

      assert measurements.inflight_count == 1
      assert measurements.sequence == 7
      assert metadata.worker_id == "worker-1"
      assert metadata.reason == "http_status_503"
    end

    test "emits worker selection events" do
      test_pid = self()

      :telemetry.attach_many(
        "test-handler",
        [
          [:serviceradar, :camera_relay, :analysis, :worker_selected],
          [:serviceradar, :camera_relay, :analysis, :worker_selection_failed]
        ],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit_camera_relay_analysis_event(
        :worker_selected,
        %{
          relay_boundary: "core_elx",
          relay_session_id: "relay-1",
          branch_id: "branch-1",
          worker_id: "worker-1",
          selection_mode: "capability",
          requested_capability: "object_detection"
        },
        %{}
      )

      assert_receive {:event, [:serviceradar, :camera_relay, :analysis, :worker_selected], %{},
                      metadata}

      assert metadata.worker_id == "worker-1"
      assert metadata.selection_mode == "capability"
      assert metadata.requested_capability == "object_detection"

      Telemetry.emit_camera_relay_analysis_event(
        :worker_selection_failed,
        %{
          relay_boundary: "core_elx",
          relay_session_id: "relay-1",
          branch_id: "branch-1",
          requested_worker_id: "worker-missing",
          reason: "worker_not_found"
        },
        %{}
      )

      assert_receive {:event, [:serviceradar, :camera_relay, :analysis, :worker_selection_failed],
                      %{}, failure_metadata}

      assert failure_metadata.requested_worker_id == "worker-missing"
      assert failure_metadata.reason == "worker_not_found"
    end

    test "emits worker health and failover events" do
      test_pid = self()

      :telemetry.attach_many(
        "test-handler",
        [
          [:serviceradar, :camera_relay, :analysis, :worker_health_changed],
          [:serviceradar, :camera_relay, :analysis, :worker_flapping_changed],
          [:serviceradar, :camera_relay, :analysis, :worker_alert_changed],
          [:serviceradar, :camera_relay, :analysis, :worker_failover_succeeded]
        ],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit_camera_relay_analysis_event(
        :worker_health_changed,
        %{
          relay_boundary: "core_elx",
          relay_session_id: "relay-1",
          branch_id: "branch-1",
          worker_id: "worker-1",
          health_status: "unhealthy",
          reason: "http_status_503"
        },
        %{failover_attempt: 0}
      )

      assert_receive {:event, [:serviceradar, :camera_relay, :analysis, :worker_health_changed],
                      %{failover_attempt: 0}, health_metadata}

      assert health_metadata.worker_id == "worker-1"
      assert health_metadata.health_status == "unhealthy"
      assert health_metadata.reason == "http_status_503"

      Telemetry.emit_camera_relay_analysis_event(
        :worker_flapping_changed,
        %{
          relay_boundary: "core_elx",
          relay_session_id: "relay-1",
          branch_id: "branch-1",
          worker_id: "worker-1",
          previous_flapping: false,
          flapping: true,
          flapping_state: "flapping"
        },
        %{flapping_transition_count: 3, flapping_window_size: 5}
      )

      assert_receive {:event, [:serviceradar, :camera_relay, :analysis, :worker_flapping_changed],
                      %{flapping_transition_count: 3, flapping_window_size: 5}, flapping_metadata}

      assert flapping_metadata.worker_id == "worker-1"
      assert flapping_metadata.previous_flapping == false
      assert flapping_metadata.flapping == true
      assert flapping_metadata.flapping_state == "flapping"

      Telemetry.emit_camera_relay_analysis_event(
        :worker_alert_changed,
        %{
          relay_boundary: "core_elx",
          relay_session_id: "relay-1",
          branch_id: "branch-1",
          worker_id: "worker-1",
          previous_alert_state: nil,
          alert_state: "flapping",
          alert_active: true,
          reason: "status_transitions_threshold"
        },
        %{consecutive_failures: 3, flapping_transition_count: 4}
      )

      assert_receive {:event, [:serviceradar, :camera_relay, :analysis, :worker_alert_changed],
                      %{consecutive_failures: 3, flapping_transition_count: 4}, alert_metadata}

      assert alert_metadata.worker_id == "worker-1"
      assert alert_metadata.previous_alert_state == nil
      assert alert_metadata.alert_state == "flapping"
      assert alert_metadata.alert_active == true
      assert alert_metadata.reason == "status_transitions_threshold"

      Telemetry.emit_camera_relay_analysis_event(
        :worker_failover_succeeded,
        %{
          relay_boundary: "core_elx",
          relay_session_id: "relay-1",
          branch_id: "branch-1",
          worker_id: "worker-1",
          replacement_worker_id: "worker-2",
          reason: "http_status_503"
        },
        %{failover_attempt: 1}
      )

      assert_receive {:event,
                      [:serviceradar, :camera_relay, :analysis, :worker_failover_succeeded],
                      %{failover_attempt: 1}, failover_metadata}

      assert failover_metadata.worker_id == "worker-1"
      assert failover_metadata.replacement_worker_id == "worker-2"
      assert failover_metadata.reason == "http_status_503"
    end

    test "emits worker probe events" do
      test_pid = self()

      :telemetry.attach_many(
        "test-handler",
        [
          [:serviceradar, :camera_relay, :analysis, :worker_probe_succeeded],
          [:serviceradar, :camera_relay, :analysis, :worker_probe_failed]
        ],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit_camera_relay_analysis_event(
        :worker_probe_succeeded,
        %{
          relay_boundary: "core_elx",
          worker_id: "worker-1",
          adapter: "http"
        },
        %{}
      )

      assert_receive {:event, [:serviceradar, :camera_relay, :analysis, :worker_probe_succeeded],
                      %{}, success_metadata}

      assert success_metadata.worker_id == "worker-1"
      assert success_metadata.adapter == "http"

      Telemetry.emit_camera_relay_analysis_event(
        :worker_probe_failed,
        %{
          relay_boundary: "core_elx",
          worker_id: "worker-2",
          adapter: "http",
          reason: "http_status_503"
        },
        %{}
      )

      assert_receive {:event, [:serviceradar, :camera_relay, :analysis, :worker_probe_failed],
                      %{}, failure_metadata}

      assert failure_metadata.worker_id == "worker-2"
      assert failure_metadata.reason == "http_status_503"
    end
  end

  describe "span/3" do
    test "emits start and stop events around function execution" do
      test_pid = self()

      :telemetry.attach_many(
        "test-handler",
        [
          [:serviceradar, :test, :operation, :start],
          [:serviceradar, :test, :operation, :stop]
        ],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      result =
        Telemetry.span([:serviceradar, :test, :operation], %{test: true}, fn ->
          Process.sleep(10)
          :test_result
        end)

      assert result == :test_result

      assert_receive {:event, [:serviceradar, :test, :operation, :start], _, start_metadata}
      assert start_metadata.test == true

      assert_receive {:event, [:serviceradar, :test, :operation, :stop], stop_measurements, _}
      assert stop_measurements.duration > 0
    end

    test "emits exception event on error" do
      test_pid = self()

      :telemetry.attach(
        "test-handler",
        [:serviceradar, :test, :error, :exception],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      assert_raise RuntimeError, fn ->
        Telemetry.span([:serviceradar, :test, :error], %{}, fn ->
          raise "test error"
        end)
      end

      assert_receive {:event, [:serviceradar, :test, :error, :exception], _, metadata}
      assert metadata.kind == :error
    end
  end

  describe "metrics/0" do
    test "returns list of metric definitions" do
      metrics = Telemetry.metrics()

      assert is_list(metrics)
      refute Enum.empty?(metrics)

      # Check for expected metrics - names are stored as atom lists
      metric_names = Enum.map(metrics, & &1.name)

      assert [:serviceradar, :cluster, :node_connected, :count] in metric_names
      assert [:serviceradar, :gateway, :registered, :count] in metric_names
      assert [:serviceradar, :agent, :connected, :count] in metric_names
      assert [:serviceradar, :registry, :lookup, :count] in metric_names
      assert [:serviceradar, :prefix_tags, :lookup, :count] in metric_names
      assert [:serviceradar, :prefix_tags, :snapshot_age, :age_seconds] in metric_names
      assert [:serviceradar, :prefix_tags, :snapshot_freshness, :known] in metric_names
      assert [:serviceradar, :prefix_tags, :import, :record_count] in metric_names
      assert [:serviceradar, :camera_relay, :session, :opened, :count] in metric_names
      assert [:serviceradar, :camera_relay, :session, :viewer_count] in metric_names
      assert [:serviceradar, :camera_relay, :analysis, :branch_opened, :count] in metric_names
      assert [:serviceradar, :camera_relay, :analysis, :branch_count] in metric_names

      assert [:serviceradar, :camera_relay, :analysis, :dispatch_succeeded, :count] in metric_names

      assert [:serviceradar, :camera_relay, :analysis, :dispatch_failed, :count] in metric_names

      assert [:serviceradar, :camera_relay, :analysis, :dispatch_timed_out, :count] in metric_names

      assert [:serviceradar, :camera_relay, :analysis, :dispatch_dropped, :count] in metric_names

      assert [:serviceradar, :event_writer, :consumer, :stream_info_available, :value] in metric_names
      assert [:serviceradar, :event_writer, :consumer, :stream_bytes, :value] in metric_names
      assert [:serviceradar, :event_writer, :consumer, :stream_max_bytes, :value] in metric_names

      assert [:serviceradar, :event_writer, :consumer, :stream_byte_utilization, :ratio] in metric_names

      assert [:serviceradar, :event_writer, :consumer, :stream_first_message_age, :seconds] in metric_names

      assert [:serviceradar, :event_writer, :consumer, :stream_max_age, :seconds] in metric_names

      assert [:serviceradar, :event_writer, :consumer, :stream_age_utilization, :ratio] in metric_names
    end

    test "every distribution metric declares prometheus buckets" do
      # Telemetry is aliased to ServiceRadar.Telemetry in this module, so the
      # hex Telemetry.Metrics struct has to be named as atoms.
      distribution = Module.concat([:Telemetry, :Metrics, :Distribution])

      missing =
        Telemetry.metrics()
        |> Enum.filter(&(&1.__struct__ == distribution))
        |> Enum.reject(fn metric ->
          buckets = Keyword.get(metric.reporter_options, :buckets)
          is_list(buckets) and buckets != []
        end)
        |> Enum.map(& &1.name)

      assert missing == [],
             "Distribution metrics missing reporter_options buckets: #{inspect(missing)}"
    end
  end

  describe "identity_reconciliation_metrics/0" do
    test "is part of the exported set, each metric once, under bounded tags" do
      identity = Telemetry.identity_reconciliation_metrics()
      names = Enum.map(identity, & &1.name)
      exported = Enum.map(Telemetry.metrics(), & &1.name)

      assert [:serviceradar, :identity_reconciler, :run, :count] in names
      assert [:serviceradar, :identity_reconciler, :run, :blocked_unchanged] in names
      assert [:serviceradar, :identity_reconciler, :merge, :guard_blocked, :count] in names
      assert [:serviceradar, :inventory, :source_population, :live_to_current, :ratio] in names
      assert [:serviceradar, :inventory, :identity_population, :retired_only_records] in names

      # A reporter keeps one metric of a name and drops the others.
      assert Enum.filter(names, &(Enum.count(exported, fn name -> name == &1 end) != 1)) == []

      # Each tag value becomes a series: a device, an id or an address would be one per record.
      assert identity |> Enum.flat_map(& &1.tags) |> Enum.uniq() |> Enum.sort() == [
               :deleted_reason,
               :guard,
               :identifier_type,
               :partition,
               :reason,
               :source,
               :source_instance,
               :status,
               :trigger
             ]
    end
  end

  describe "prefix_tag_metrics/0" do
    test "registers every emitted prefix-tag telemetry event" do
      metrics = Telemetry.prefix_tag_metrics()
      metric_names = Enum.map(metrics, & &1.name)

      assert [:serviceradar, :prefix_tags, :lookup, :count] in metric_names
      assert [:serviceradar, :prefix_tags, :lookup, :match_depth] in metric_names
      assert [:serviceradar, :prefix_tags, :swap, :duration] in metric_names
      assert [:serviceradar, :prefix_tags, :swap, :total_prefixes] in metric_names
      assert [:serviceradar, :prefix_tags, :rebuild, :duration] in metric_names
      assert [:serviceradar, :prefix_tags, :rebuild, :row_count] in metric_names
      assert [:serviceradar, :prefix_tags, :rebuild, :total_prefixes] in metric_names
      assert [:serviceradar, :prefix_tags, :snapshot_age, :age_seconds] in metric_names
      assert [:serviceradar, :prefix_tags, :snapshot_freshness, :known] in metric_names
      assert [:serviceradar, :prefix_tags, :import, :duration] in metric_names
      assert [:serviceradar, :prefix_tags, :import, :record_count] in metric_names

      snapshot_age =
        Enum.find(metrics, fn metric ->
          metric.name == [:serviceradar, :prefix_tags, :snapshot_age, :age_seconds]
        end)

      assert snapshot_age.event_name == [:serviceradar, :prefix_tags, :snapshot_age]
      assert snapshot_age.tags == [:source]
      assert snapshot_age.unit == :second

      snapshot_freshness =
        Enum.find(metrics, fn metric ->
          metric.name == [:serviceradar, :prefix_tags, :snapshot_freshness, :known]
        end)

      assert snapshot_freshness.event_name ==
               [:serviceradar, :prefix_tags, :snapshot_freshness]

      assert snapshot_freshness.tags == [:source]
    end
  end

  describe "camera_relay_metrics/0" do
    test "returns the camera relay metric subset without unrelated metrics" do
      metrics = Telemetry.camera_relay_metrics()

      metric_names = Enum.map(metrics, & &1.name)

      assert [:serviceradar, :camera_relay, :session, :opened, :count] in metric_names
      assert [:serviceradar, :camera_relay, :session, :closing, :count] in metric_names
      assert [:serviceradar, :camera_relay, :session, :closed, :count] in metric_names
      assert [:serviceradar, :camera_relay, :session, :failed, :count] in metric_names
      assert [:serviceradar, :camera_relay, :session, :viewer_count] in metric_names
      assert [:serviceradar, :camera_relay, :viewer, :refused, :count] in metric_names
      assert [:serviceradar, :camera_relay, :analysis, :branch_opened, :count] in metric_names
      assert [:serviceradar, :camera_relay, :analysis, :branch_closed, :count] in metric_names
      assert [:serviceradar, :camera_relay, :analysis, :sample_emitted, :count] in metric_names
      assert [:serviceradar, :camera_relay, :analysis, :sample_dropped, :count] in metric_names
      assert [:serviceradar, :camera_relay, :analysis, :limit_rejected, :count] in metric_names

      assert [:serviceradar, :camera_relay, :analysis, :dispatch_succeeded, :count] in metric_names

      assert [:serviceradar, :camera_relay, :analysis, :dispatch_failed, :count] in metric_names

      assert [:serviceradar, :camera_relay, :analysis, :dispatch_timed_out, :count] in metric_names

      assert [:serviceradar, :camera_relay, :analysis, :dispatch_dropped, :count] in metric_names
      assert [:serviceradar, :camera_relay, :analysis, :branch_count] in metric_names
      refute [:serviceradar, :cluster, :node_connected, :count] in metric_names
    end
  end

  describe "periodic_measurements/0" do
    test "returns list of measurement functions" do
      measurements = Telemetry.periodic_measurements()

      assert is_list(measurements)
      refute Enum.empty?(measurements)

      # Each should be a tuple of {module, function, args}
      Enum.each(measurements, fn {module, function, args} ->
        assert is_atom(module)
        assert is_atom(function)
        assert is_list(args)
      end)
    end
  end

  describe "attach_default_handlers/0" do
    test "attaches handlers without error" do
      assert :ok = Telemetry.attach_default_handlers()

      # Clean up
      Telemetry.detach_default_handlers()
    end
  end

  describe "measure_cluster_size/0" do
    test "emits cluster nodes measurement" do
      test_pid = self()

      :telemetry.attach(
        "test-handler",
        [:serviceradar, :cluster, :nodes],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:event, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.measure_cluster_size()

      assert_receive {:event, [:serviceradar, :cluster, :nodes], measurements, metadata}
      # At least the current node
      assert measurements.count >= 1
      assert is_list(metadata.nodes)
    end
  end

  describe "ingestion edge grafana panels" do
    test "aggregate each admission lane gauge and counter by lane" do
      published =
        Map.new(Telemetry.admission_lane_metrics(), fn metric ->
          {Enum.join(metric.name, "_"), metric.__struct__}
        end)

      assert published["serviceradar_admission_lane_pending_count"] ==
               LastValue

      parsed =
        @ingestion_dashboard_path
        |> File.read!()
        |> Jason.decode!()
        |> Map.fetch!("panels")
        |> Enum.flat_map(fn panel -> panel["targets"] || [] end)
        |> Enum.map(& &1["expr"])
        |> Enum.filter(&String.contains?(&1, "serviceradar_admission_lane_"))
        |> Enum.map(&parse_lane_expr/1)

      charted = MapSet.new(parsed, & &1.metric)

      for {name, kind} <- published,
          kind in [LastValue, Counter] do
        assert name in charted, "ingestion dashboard does not chart #{name}"
      end

      Enum.each(parsed, fn sample ->
        assert "lane" in sample.by
        assert sample.labels["namespace"] == "$namespace"

        case published[sample.metric] do
          LastValue ->
            assert sample.agg == "max"
            assert sample.window == nil

          Counter ->
            assert sample.agg == "sum"
            assert sample.window == "5m"

          other ->
            flunk("charted #{sample.metric} is #{inspect(other)}")
        end
      end)

      completion =
        Enum.find(parsed, &(&1.metric == "serviceradar_admission_lane_completion_count"))

      assert completion.labels["outcome"] == "not_accepted"
    end
  end

  defp parse_lane_expr(expr) do
    case Regex.named_captures(
           ~r/^(?<agg>max|sum) by \((?<by>[^)]+)\) \((?:increase\()?(?<metric>serviceradar_admission_lane_[a-z0-9_]+)\{(?<selector>[^}]*)\}(?:\[(?<window>[0-9]+[smhd])\])?\){1,2}$/,
           expr
         ) do
      nil ->
        flunk("admission lane panel expr is not a per-lane aggregation: #{expr}")

      captures ->
        window =
          case captures["window"] do
            blank when blank in [nil, ""] -> nil
            window -> window
          end

        %{
          agg: captures["agg"],
          by: captures["by"] |> String.split(",", trim: true) |> Enum.map(&String.trim/1),
          metric: captures["metric"],
          labels: label_matchers(captures["selector"]),
          window: window
        }
    end
  end

  defp label_matchers(selector) do
    selector
    |> String.split(",", trim: true)
    |> Map.new(fn pair ->
      [key, value] = String.split(pair, "=", parts: 2)
      {String.trim(key), String.trim(value, "\"")}
    end)
  end
end
