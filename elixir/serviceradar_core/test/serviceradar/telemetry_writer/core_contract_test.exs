defmodule ServiceRadar.TelemetryWriter.CoreContractTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.EventWriter.CoordinatorSupervisor
  alias ServiceRadar.TelemetryWriter.HealthRegistry
  alias ServiceRadar.TelemetryWriter.NotifyRelay
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.SnapshotOutbox
  alias ServiceRadar.TelemetryWriter.SnapshotPublisher
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker
  alias ServiceRadar.TelemetryWriter.StarRocksTuning
  alias ServiceRadar.TelemetryWriter.StateConsumer
  alias ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.IdempotencyCache
  alias ServiceRadar.TelemetryWriter.StateOwners.LeaseManager
  alias ServiceRadar.TelemetryWriter.StateStreamReconciler
  alias ServiceRadar.TelemetryWriter.Supervisor, as: WriterSupervisor

  @moduletag :db_free

  test "disabled writer drains snapshot jobs on the Core monitoring queue" do
    refute WriterSupervisor.enabled?()
    job = %{} |> SnapshotOutbox.new() |> Ecto.Changeset.apply_changes()
    assert job.queue == "monitoring"
    assert :ok = SnapshotOutbox.perform(job)
  end

  # Field names of `TelemetryWriterSettingsSnapshot`
  # (rust/snapshot-client/src/snapshots/settings_rules.rs).
  @snapshot_keys ~w(flush_rows flush_bytes flush_age_ms load_concurrency_min
                    load_concurrency_max max_ack_pending candidate_inline_max_bytes bucket_counts)

  # `TelemetryWriterSettings` (rust/telemetry-proto/src/writer/settings.rs)
  # runtime fields the snapshot struct above has no slot for.
  @runtime_keys ~w(version default_flush_max_rows default_flush_max_bytes
                   default_flush_max_age_ms load_concurrency_increase_after_successes
                   in_flight_budget_messages in_flight_budget_bytes
                   ack_wait_ms progress_interval_ms pull_batch_size pull_max_bytes
                   pull_expires_ms publish_retry_backoff_max_ms)

  test "the shared PowerDNS oracle preserves the OCSF projection" do
    root =
      case System.get_env("TEST_SRCDIR") do
        nil -> Path.expand("../../../../..", __DIR__)
        dir -> Path.join(dir, System.fetch_env!("TEST_WORKSPACE"))
      end

    manifest =
      root
      |> Path.join("rust/telemetry-writer/fixtures/oracle/manifest.json")
      |> File.read!()
      |> Jason.decode!()

    sample = Enum.find(manifest["cases"], &(&1["id"] == "events_powerdns_class_4003"))
    [%{"table" => "events", "rows" => [expected]}] = sample["expected"]["tables"]
    wire = %{data: Jason.encode!(sample["payload"]), metadata: %{subject: sample["subject"]}}

    for processor <- [
          ServiceRadar.EventWriter.Processors.PowerDNS,
          ServiceRadar.EventWriter.Processors.Events
        ] do
      event = processor.parse_message(wire)
      assert event.id == Ecto.UUID.dump!(sample["payload"]["id"])
      assert event.time == ~U[2026-01-15 12:00:04.000000Z]
      assert Jason.decode!(event.raw_data) == Jason.decode!(expected["raw_data"])

      for key <-
            ~w(class_uid category_uid type_uid activity_id severity_id severity message log_name)a do
        assert to_string(Map.fetch!(event, key)) == Map.fetch!(expected, Atom.to_string(key))
      end
    end
  end

  test "promotion preview applies attribute equality through the published snapshot" do
    nif = ServiceRadar.Observability.RuleIndexNif
    Code.ensure_loaded!(nif)
    compile = {nif, :compile_index, 1}
    :erlang.trace_pattern(compile, true, [:call_count])
    on_exit(fn -> :erlang.trace_pattern(compile, false, [:call_count]) end)
    log = %{"attributes" => %{"zone" => "west"}, "resource_attributes" => %{"region" => "north"}}
    stored = Map.new(log, fn {key, value} -> {key, Jason.encode!(value)} end)

    clause = %{
      "attribute_equals" => %{"zone" => "west"},
      "resource_attribute_equals" => %{"region" => "north"}
    }

    assert {:ok, %{"results" => [^log, ^stored]}} =
             nif.preview_logs(clause, [
               log,
               %{stored | "attributes" => ~s({"zone":"east"})},
               %{stored | "resource_attributes" => ~s({"region":"south"})},
               stored
             ])

    assert {:call_count, 1} = :erlang.trace_info(compile, :call_count)
  end

  describe "Settings snapshot" do
    test "candidate envelopes are limited to 512 KiB" do
      for n <- [0, 1, 524_288, 524_289] do
        assert Settings.changeset(Settings.defaults(), %{candidate_inline_max_bytes: n}).valid? ==
                 n in [1, 524_288]
      end
    end

    test "publishes every key the writer reads, per dataset, with overrides applied" do
      snapshot =
        Settings.defaults()
        |> Map.merge(%{
          version: 7,
          load_concurrency_min: 2,
          load_concurrency_max: 6,
          pull_batch_size: 512,
          dataset_flush: %{
            "logs" => %{"max_rows" => 50, "max_bytes" => 4096, "max_age_ms" => 250}
          }
        })
        |> SnapshotPublisher.encode_settings_snapshot()
        |> Jason.decode!()

      for key <- @snapshot_keys ++ @runtime_keys, do: assert(Map.has_key?(snapshot, key), key)

      refute Map.has_key?(snapshot["load_concurrency_min"], "unknown_dataset")
      assert snapshot["load_concurrency_min"]["flows"] == 2
      assert snapshot["load_concurrency_max"]["events"] == 6
      assert snapshot["flush_rows"]["logs"] == 50
      assert snapshot["flush_bytes"]["logs"] == 4096
      assert snapshot["flush_age_ms"]["logs"] == 250
      assert snapshot["flush_rows"]["flows"] == 10_000
      assert snapshot["flush_age_ms"]["metrics"] == 5_000
      assert snapshot["max_ack_pending"] == 4_096
      assert snapshot["version"] == 7
      assert snapshot["pull_batch_size"] == 512
    end

    test "rule set snapshot always carries every rule family" do
      decoded =
        %{revision: 3, event_rules: [%{"id" => "r1"}], log_rules: [%{"id" => "r2"}, "bogus"]}
        |> SnapshotPublisher.encode_rule_set_snapshot()
        |> Jason.decode!()

      assert decoded == %{
               "version" => 3,
               "promotion_rules" => [],
               "event_rules" => [%{"id" => "r1"}],
               "metric_rules" => [],
               "log_rules" => [%{"id" => "r2"}]
             }
    end
  end

  describe "NotifyRelay" do
    test "routes every table token the Rust writer flushes" do
      routes = %{
        "logs" => "logs",
        "events" => "events",
        "otel_traces" => "otel_traces",
        "otel_metrics" => "otel_metrics",
        "otel_metric_points" => "otel_metrics",
        "ocsf_network_activity" => "flows",
        "bmp_routing_events" => "causal_signals",
        "mtr_traces" => "mtr",
        "device_availability_transitions" => "availability"
      }

      for {token, channel} <- routes do
        parent = self()

        assert {:ok, ^channel} =
                 NotifyRelay.dispatch(%{dataset: token, row_count: 3}, fn ch, _ ->
                   send(parent, {:broadcast, ch})
                 end)

        assert_received {:broadcast, ^channel}
      end

      assert {:ignored, :empty_flush} =
               NotifyRelay.dispatch(%{dataset: "bmp_routing_events", row_count: 0}, fn _, _ ->
                 flunk("empty bmp_routing_events flush must not broadcast")
               end)

      for token <- ~w(mtr_hops timeseries_metrics rum_beacons exposure_facts horizon_path_hops) do
        assert {:ignored, :no_subscribers} =
                 NotifyRelay.dispatch(%{dataset: token, row_count: 3}, fn _, _ ->
                   flunk("#{token} must not broadcast")
                 end)
      end
    end

    test "known tables are not counted as unknown datasets" do
      pid = start_supervised!({NotifyRelay, name: :notify_relay_contract_test})

      for token <- ["timeseries_metrics", "ocsf_network_activity", "not_a_table"] do
        proto = <<0x0A, byte_size(token), token::binary, 0x10, 1>>
        send(pid, {:flush_notification, proto})
      end

      assert NotifyRelay.stats(pid) == %{relayed: 1, dropped: 0, unknown_dataset: 1}
    end

    test "event rows are converted to the atom keys the summary reads, nothing else" do
      rows = [
        %{"id" => "evt-1", "severity" => "High", "device" => %{"uid" => "d1"}, "zzz_extra" => 1},
        "not a row"
      ]

      assert NotifyRelay.atomize_event_rows(rows) == [
               %{id: "evt-1", severity: "High", device: %{"uid" => "d1"}}
             ]
    end
  end

  describe "StarRocksTuning" do
    test "rejects injected resource group options" do
      for {key, value} <- [
            mem_limit: ~S|20%"); DROP DATABASE serviceradar; --|,
            mem_limit: "150%",
            concurrency_limit: "16 OR 1=1",
            big_query_mem_limit: "-1",
            cpu_weight: "2\""
          ] do
        assert {:error, {:invalid_option, ^key, ^value}} =
                 StarRocksTuning.build_resource_group_ddl(8, [{key, value}])
      end

      assert {:ok, sql} = StarRocksTuning.build_resource_group_ddl(8, mem_limit: "30%")
      assert sql =~ ~s("mem_limit" = "30%")
    end

    test "rejects non-identifier databases and absurd bucket counts" do
      assert {:error, {:invalid_database, "db-1"}} =
               StarRocksTuning.future_partition_bucket_ddl("db-1", %{"logs" => 4})

      assert {:error, {:invalid_bucket_count, "logs", 100_000}} =
               StarRocksTuning.future_partition_bucket_ddl("serviceradar", %{"logs" => 100_000})
    end

    test "a failed SHOW RESOURCE GROUPS is an error, not a CREATE" do
      parent = self()

      query = fn sql ->
        send(parent, {:sql, sql})
        if sql == "SHOW RESOURCE GROUPS ALL", do: {:error, :timeout}, else: {:ok, %{}}
      end

      assert {:error, {:show_resource_groups, :timeout}} =
               StarRocksTuning.apply_resource_group(query, 8)

      assert_received {:sql, "SHOW RESOURCE GROUPS ALL"}
      refute_received {:sql, _ddl}

      existing = fn
        "SHOW RESOURCE GROUPS ALL" ->
          {:ok, %{columns: ["Name"], rows: [["rg_telemetry_writer"]]}}

        sql ->
          send(parent, {:sql, sql})
          {:ok, %{}}
      end

      assert :ok = StarRocksTuning.apply_resource_group(existing, 8)
      assert_received {:sql, "ALTER RESOURCE GROUP rg_telemetry_writer" <> _}
    end
  end

  describe "HealthRegistry" do
    test "reads the Rust ReplicaHealthReport published on serviceradar.telemetry_writer.heartbeat_delivery" do
      assert HealthRegistry.heartbeat_subject() ==
               "serviceradar.telemetry_writer.heartbeat_delivery"

      pid =
        start_supervised!(
          {HealthRegistry,
           name: :health_registry_contract_test,
           prune_interval_ms: 0,
           required_streams: ["example-writer-otel-traces"],
           clock_fun: fn -> 1_700_000_000_000 end}
        )

      send(
        pid,
        {:msg,
         %{
           topic: "serviceradar.telemetry_writer.heartbeat_delivery",
           body: report("writer-a", true)
         }}
      )

      send(
        pid,
        {:msg,
         %{topic: "serviceradar.telemetry_writer.heartbeat_delivery", body: Jason.encode!(%{})}}
      )

      summary = HealthRegistry.summary([], pid)
      assert summary.healthy
      assert summary.ready_replicas == 1
      assert [replica] = summary.replicas
      assert replica.replica_id == "writer-a"
      assert replica.worker_count == 2
      assert replica.ready_workers == 1
      assert replica.leaf_source_messages == 12
      assert replica.unready_snapshots == ["rule_set"]
      assert replica.rejected_snapshots == %{"rule_set" => 9}
      assert replica.snapshots["settings"].version == 4
    end

    test "a shutting-down replica is not ready and stale replicas are pruned" do
      state = HealthRegistry.new(stale_after_ms: 1_000)

      draining =
        HealthRegistry.record_heartbeat(
          state,
          "writer-b",
          Jason.decode!(report("writer-b", true, shutting_down: true)),
          10_000
        )

      refute HealthRegistry.cluster_health(draining, now_ms: 10_100).healthy
      assert HealthRegistry.prune_stale(draining, 10_500).replicas != %{}
      assert HealthRegistry.prune_stale(draining, 12_000).replicas == %{}
    end

    test "the prune timer drops silent replicas" do
      pid =
        start_supervised!(
          {HealthRegistry,
           name: :health_registry_prune_test,
           stale_after_ms: 1,
           prune_interval_ms: 10,
           clock_fun: fn -> System.system_time(:millisecond) end}
        )

      HealthRegistry.record("writer-c", %{"ready" => true}, pid)
      Process.sleep(60)
      assert HealthRegistry.summary([], pid).replica_count == 0
    end
  end

  test "the telemetry writer enforces twelve opens per hour without Broadway" do
    previous = Application.get_env(:serviceradar_core, :telemetry_writer)
    env = System.get_env("EVENT_WRITER_ENABLED")

    on_exit(fn ->
      restore_env(previous)
      restore_system_env("EVENT_WRITER_ENABLED", env)
    end)

    System.put_env("EVENT_WRITER_ENABLED", "false")
    Application.put_env(:serviceradar_core, :telemetry_writer, enabled: true)
    refute ServiceRadar.EventWriter.Supervisor.enabled?()
    start_supervised!(ServiceRadar.EventWriter.AnomalyEpisodeGuardTables.child())

    opts = [
      tx_fn: fn fun -> {:ok, fun.()} end,
      upsert_episode_fn: fn _, _ -> {:ok, %{episode_uid: "episode-example"}} end,
      insert_transition_fn: fn _, _ -> {:ok, :inserted} end,
      publish_transition_fn: fn _, _ -> :ok end
    ]

    owner = AnalyticsOwner

    first = %{
      series_key: "example-series",
      transition_kind: "open",
      observed_at_ns: 1_700_000_000_000_000_000
    }

    failed = Keyword.put(opts, :publish_transition_fn, fn _, _ -> {:error, :offline} end)
    assert {:error, _} = owner.apply_prediction(first, failed)

    replay =
      Keyword.put(opts, :upsert_episode_fn, fn _, _ ->
        {:ok, %{episode_uid: "episode-example", replayed?: true}}
      end)

    assert {:ok, %{rate_guard_committed?: true}} = owner.apply_prediction(first, replay)
    assert {:ok, %{rate_guard_committed?: false}} = owner.apply_prediction(first, replay)

    for n <- 2..13 do
      input = %{
        series_key: "example-series",
        transition_kind: "open",
        observed_at_ns: 1_700_000_000_000_000_000 + n * 1_000_000
      }

      assert {:ok, result} = AnalyticsOwner.apply_prediction(input, opts)
      assert result.published? == n <= 12
    end
  end

  test "source identities match the writer for leaf and oversized message IDs" do
    alias ServiceRadar.EventWriter.StableId

    headers = %{"Nats-Stream-Source" => "events:DOMAIN_A 1"}
    assert StableId.message_identity(%{headers: headers}) == "seq:DOMAIN_A:events:1"
    large = Map.put(headers, "Nats-Msg-Id", String.duplicate("a", 300))

    assert StableId.message_identity(%{headers: large}) ==
             "sha256:ed5b7fcbac9890a801636a0800a8d1603bb641e7ef8fa94f63eb50defb8e91c4"
  end

  describe "Supervisor" do
    test "writer-only coordinator owns shared consumers without Broadway" do
      previous = Application.get_env(:serviceradar_core, :telemetry_writer)
      env = System.get_env("EVENT_WRITER_ENABLED")
      horizon = System.get_env("HORIZON_TOPOLOGY_CONSUMER_ENABLED")

      on_exit(fn ->
        restore_env(previous)
        restore_system_env("EVENT_WRITER_ENABLED", env)
        restore_system_env("HORIZON_TOPOLOGY_CONSUMER_ENABLED", horizon)
      end)

      Application.put_env(:serviceradar_core, :telemetry_writer, enabled: true)
      System.put_env("EVENT_WRITER_ENABLED", "false")
      System.put_env("HORIZON_TOPOLOGY_CONSUMER_ENABLED", "true")
      children = ServiceRadar.Cluster.CoordinatorChildren.children()
      assert ServiceRadar.EventWriter.HorizonTopologyConsumer in children
      assert Enum.any?(children, &match?(%{id: CoordinatorSupervisor}, &1))
      assert {:ok, {_, specs}} = CoordinatorSupervisor.init([])

      assert Enum.map(specs, & &1.id) == [
               ServiceRadar.EventWriter.ConsumerReconciler,
               ServiceRadar.Edge.PipelineStats,
               ServiceRadar.EventWriter.ConsumerLagReporter,
               ServiceRadar.FlowAttribution.Correlator,
               ServiceRadar.Edge.AddonRecordsStream,
               ServiceRadar.Edge.AddonReturns
             ]
    end

    test "is disabled unless configured and starts its children when it is" do
      previous = Application.get_env(:serviceradar_core, :telemetry_writer)
      on_exit(fn -> restore_env(previous) end)

      Application.delete_env(:serviceradar_core, :telemetry_writer)
      previous_env = System.get_env("TELEMETRY_WRITER_ENABLED")
      on_exit(fn -> restore_system_env("TELEMETRY_WRITER_ENABLED", previous_env) end)
      System.delete_env("TELEMETRY_WRITER_ENABLED")
      refute WriterSupervisor.enabled?()
      assert WriterSupervisor.child() == nil

      System.put_env("TELEMETRY_WRITER_ENABLED", "true")
      assert WriterSupervisor.enabled?()
      assert WriterSupervisor.child() == WriterSupervisor

      Application.put_env(:serviceradar_core, :telemetry_writer, enabled: false)
      refute WriterSupervisor.enabled?()

      Application.put_env(:serviceradar_core, :telemetry_writer, enabled: true)
      assert WriterSupervisor.child() == WriterSupervisor

      extra_ignored =
        WriterSupervisor.children(
          children: [%{id: :extra_child, start: {Agent, :start_link, [fn -> nil end]}}]
        )

      assert length(extra_ignored) == 7
      refute Enum.any?(extra_ignored, &match?(%{id: :extra_child}, &1))

      sup =
        start_supervised!(
          {WriterSupervisor,
           name: :telemetry_writer_supervisor_test,
           connect_fun: fn -> {:error, :not_connected} end,
           idempotency_cache: [name: :idempotency_cache_supervised_test, prune_interval_ms: 0],
           lease_manager: [name: :lease_manager_supervised_test],
           health_registry: [name: :health_registry_supervised_test],
           notify_relay: [name: :notify_relay_supervised_test],
           state_stream_reconciler: [
             name: :state_stream_reconciler_supervised_test,
             reconcile_on_boot: false
           ],
           snapshot_sync_worker: [
             name: :snapshot_sync_worker_supervised_test,
             sync_on_boot: false
           ],
           state_consumer: [
             name: :state_consumer_supervised_test,
             poll_on_boot: false
           ]}
        )

      ids = sup |> Supervisor.which_children() |> Enum.map(&elem(&1, 0)) |> Enum.sort()

      assert ids ==
               Enum.sort([
                 HealthRegistry,
                 IdempotencyCache,
                 LeaseManager,
                 NotifyRelay,
                 SnapshotSyncWorker,
                 StateConsumer,
                 StateStreamReconciler
               ])

      assert %{relayed: 0} = NotifyRelay.stats(:notify_relay_supervised_test)
      assert %{replica_count: 0} = HealthRegistry.summary([], :health_registry_supervised_test)
      assert %{acked: 0, nacked: 0} = StateConsumer.stats(:state_consumer_supervised_test)
    end
  end

  defp report(replica_id, ready, opts \\ []) do
    Jason.encode!(%{
      "replica_id" => replica_id,
      "ready" => ready,
      "cutover_open" => true,
      "consumer_lag" => %{"example-writer-otel-traces" => 0},
      "shutting_down" => Keyword.get(opts, :shutting_down, false),
      "reported_at_unix_ms" => 1_700_000_000_000,
      "leaf_source_messages" => 12,
      "workers" => [
        %{"worker_id" => 0, "ready" => true, "rows_stored" => 10},
        %{"worker_id" => 1, "ready" => false, "rows_stored" => 0}
      ],
      "snapshots" => [
        %{"name" => "settings", "ready" => true, "version" => 4, "age_ms" => 100},
        %{"name" => "rule_set", "ready" => false, "rejected_version" => 9}
      ]
    })
  end

  defp restore_env(nil), do: Application.delete_env(:serviceradar_core, :telemetry_writer)
  defp restore_env(value), do: Application.put_env(:serviceradar_core, :telemetry_writer, value)

  defp restore_system_env(var, nil), do: System.delete_env(var)
  defp restore_system_env(var, value), do: System.put_env(var, value)

  test "seasonal RPC distinguishes authoritative actions from missing windows and failed reads" do
    body = Jason.encode!(["cpu_seasonal", "series", 1_700_000_000_000_000_000])

    for {result, action} <- [
          {{:ok, %{status: nil, disposition: "normal"}}, "suppress"},
          {{:ok, %{status: nil, disposition: "breach"}}, "escalate"},
          {{:ok, nil}, "pass"},
          {{:error, :unavailable}, "error"}
        ] do
      assert ServiceRadar.TelemetryWriter.SeasonalLookup.answer(body, fn
               "cpu_seasonal", "series", time ->
                 assert DateTime.to_unix(time) == 1_700_000_000
                 result
             end) == action
    end
  end

  test "cache refresh retains the newest keys and evicts one oldest key per insert" do
    table = :writer_eviction_test
    start_supervised!({IdempotencyCache, name: table, table: table, prune_interval_ms: 0})
    opts = [table: table, now_ms: 1, ttl_ms: 100, max_entries: 3]
    for key <- ~w(a b c a d), do: IdempotencyCache.record(:logs, key, opts)
    refute IdempotencyCache.seen?(:logs, "b", opts)
    for key <- ~w(c a d), do: assert(IdempotencyCache.seen?(:logs, key, opts))
    IdempotencyCache.record(:logs, "e", Keyword.put(opts, :now_ms, 102))
    assert :ets.info(table, :size) == 3
    assert IdempotencyCache.prune(table, 102) == 2
    assert IdempotencyCache.seen?(:logs, "e", Keyword.put(opts, :now_ms, 102))
  end
end
