defmodule ServiceRadar.TelemetryWriter.CoreContractTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.TelemetryWriter.HealthRegistry
  alias ServiceRadar.TelemetryWriter.NotifyRelay
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.SnapshotPublisher
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker
  alias ServiceRadar.TelemetryWriter.StarRocksTuning
  alias ServiceRadar.TelemetryWriter.StateConsumer
  alias ServiceRadar.TelemetryWriter.StateOwners.BlockLease
  alias ServiceRadar.TelemetryWriter.StateOwners.IdempotencyCache
  alias ServiceRadar.TelemetryWriter.StateOwners.LeaseManager
  alias ServiceRadar.TelemetryWriter.StateStreamReconciler
  alias ServiceRadar.TelemetryWriter.StateStreamSpec
  alias ServiceRadar.TelemetryWriter.Supervisor, as: WriterSupervisor

  @moduletag :db_free

  # Field names of `TelemetryWriterSettingsSnapshot`
  # (rust/snapshot-client/src/snapshots/settings_rules.rs).
  @snapshot_keys ~w(flush_rows flush_bytes flush_age_ms load_concurrency_min
                    load_concurrency_max max_ack_pending candidate_inline_max_bytes bucket_counts)

  # `TelemetryWriterSettings` (rust/telemetry-proto/src/writer/settings.rs)
  # runtime fields the snapshot struct above has no slot for.
  @runtime_keys ~w(version default_flush_max_rows default_flush_max_bytes
                   default_flush_max_age_ms load_concurrency_increase_after_successes
                   in_flight_budget_messages in_flight_budget_bytes starrocks_enabled
                   ack_wait_ms progress_interval_ms pull_batch_size pull_max_bytes
                   pull_expires_ms publish_retry_backoff_max_ms)

  describe "Settings snapshot" do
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
      assert snapshot["starrocks_enabled"] == false
    end

    test "rule set snapshot always carries every rule family" do
      decoded =
        %{revision: 3, event_rules: [%{"id" => "r1"}], log_rules: [%{"id" => "r2"}, "bogus"]}
        |> SnapshotPublisher.encode_rule_set_snapshot()
        |> Jason.decode!()

      assert decoded == %{
               "revision" => "3",
               "stateful_rules" => [],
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

        assert_raise ArgumentError, fn ->
          StarRocksTuning.resource_group_ddl(8, [{key, value}])
        end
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
    test "reads the Rust ReplicaHealthReport published on metrics.event_writer.health" do
      assert HealthRegistry.heartbeat_subject() == "metrics.event_writer.health"

      pid =
        start_supervised!(
          {HealthRegistry, name: :health_registry_contract_test, prune_interval_ms: 0}
        )

      send(pid, {:msg, %{topic: "metrics.event_writer.health", body: report("writer-a", true)}})
      send(pid, {:msg, %{topic: "metrics.event_writer.health", body: Jason.encode!(%{})}})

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

  describe "Supervisor" do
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

  describe "LeaseManager and BlockLease" do
    test "enforces conditional KV ownership across replicas, monotonic tokens, and rejects nil lease" do
      assert {:error, :no_active_lease} =
               BlockLease.verify(
                 %{family: :trivy_report, block: 1, fencing_token: 1, holder_id: "core-a"},
                 current_lease: nil
               )

      kv = start_conditional_kv()
      kv_opts = kv_callbacks(kv)

      a =
        start_supervised!({LeaseManager, [name: :lease_a, table: :lease_tbl_a] ++ kv_opts},
          id: :lease_a
        )

      b =
        start_supervised!({LeaseManager, [name: :lease_b, table: :lease_tbl_b] ++ kv_opts},
          id: :lease_b
        )

      offline =
        start_supervised!(
          {LeaseManager,
           name: :lease_offline, table: :lease_tbl_off, connect_fun: fn -> {:error, :down} end},
          id: :lease_offline
        )

      assert {:error, :kv_unavailable} =
               LeaseManager.acquire(:trivy_report, 7, server: offline, holder_id: "core-x")

      assert {:ok, %{fencing_token: t1, revision: r1}} =
               LeaseManager.acquire(:trivy_report, 7, server: a, holder_id: "core-a")

      assert {:error, {:lease_held, %{holder_id: "core-a", fencing_token: ^t1}}} =
               LeaseManager.acquire(:trivy_report, 7, server: b, holder_id: "core-b")

      assert :ok = LeaseManager.release(:trivy_report, 7, server: a, holder_id: "core-a")

      assert {:ok, %{fencing_token: t2, revision: r2}} =
               LeaseManager.acquire(:trivy_report, 7, server: b, holder_id: "core-b")

      assert t2 > t1 and r2 > r1
      assert LeaseManager.verify_current(:trivy_report, 7, server: a).holder_id == "core-b"
    end
  end

  describe "StateConsumer" do
    test "defaults to all shared and leased durables and redelivers only on exact -NAK" do
      pid =
        start_supervised!(
          {StateConsumer, name: :state_consumer_all_durables, poll_on_boot: false},
          id: :state_consumer_all_durables
        )

      durables = StateConsumer.durables(pid)
      assert length(durables) == length(StateStreamSpec.all_durable_specs())
      assert Enum.any?(durables, &(&1.mode == :leased_block and &1.family == "trivy_report"))

      {:ok, broker} = Agent.start_link(fn -> %{pending: [%{seq: 1, body: "msg"}], acks: []} end)
      parent = self()

      ack_fun = fn signal ->
        Agent.update(broker, fn st ->
          %{
            st
            | pending: if(signal == "+ACK", do: [], else: st.pending),
              acks: st.acks ++ [signal]
          }
        end)

        send(parent, {:broker_signal, signal})
      end

      assert {:error, :db_down} =
               StateConsumer.handle_delivery(%{body: "msg"}, ack_fun,
                 route_fun: fn _, _ -> {:error, :db_down} end
               )

      assert_received {:broker_signal, "-NAK"}
      assert [%{seq: 1, body: "msg"}] = Agent.get(broker, & &1.pending)

      assert {:ok, %{status: :applied}} =
               StateConsumer.handle_delivery(%{body: "msg"}, ack_fun,
                 route_fun: fn _, _ -> {:ok, %{status: :applied}} end
               )

      assert_received {:broker_signal, "+ACK"}
      assert [] = Agent.get(broker, & &1.pending)
    end
  end

  describe "StateStreamReconciler" do
    test "uses active profile, provisions SNMP_TRAPS per-block durables, and updates max_bytes" do
      streams = start_supervised!({Agent, fn -> %{streams: %{}, durables: %{}, updates: []} end})

      request = fn subject, body ->
        case subject do
          "$JS.API.STREAM.INFO." <> name ->
            {:ok,
             Jason.encode!(
               Agent.get(streams, &Map.get(&1.streams, name)) || %{"error" => %{"code" => 404}}
             )}

          "$JS.API.STREAM.CREATE." <> name ->
            entry = %{"config" => Jason.decode!(body), "state" => %{"bytes" => 0}}
            Agent.update(streams, &put_in(&1, [:streams, name], entry))
            {:ok, Jason.encode!(entry)}

          "$JS.API.STREAM.UPDATE." <> name ->
            cfg = Jason.decode!(body)

            Agent.update(streams, fn st ->
              st |> put_in([:streams, name, "config"], cfg) |> update_in([:updates], &[name | &1])
            end)

            {:ok, Jason.encode!(%{"config" => cfg})}

          "$JS.API.CONSUMER.DURABLE.CREATE." <> rest ->
            cfg = Jason.decode!(body)["config"]
            Agent.update(streams, &put_in(&1, [:durables, rest], cfg))
            {:ok, Jason.encode!(%{"name" => cfg["durable_name"]})}
        end
      end

      assert :ok = StateStreamReconciler.reconcile_with(request, profile: :compact)
      st = Agent.get(streams, & &1)
      assert st.streams["STATE_V1"]["config"]["num_replicas"] == 1
      assert st.streams["TELEMETRY_DLQ_V1"]["config"]["num_replicas"] == 1
      assert st.streams["SNMP_TRAPS"]["config"]["num_replicas"] == 1
      assert st.streams["SNMP_TRAPS"]["config"]["retention"] == "workqueue"

      assert st.durables["SNMP_TRAPS.serviceradar-event-writer-snmp-traps-b000"]["filter_subject"] ==
               "traps.snmp.v1.*.b000"

      assert st.durables["SNMP_TRAPS.serviceradar-event-writer-snmp-traps-b127"]["max_deliver"] ==
               -1

      assert :ok =
               StateStreamReconciler.reconcile_with(request,
                 profile: :compact,
                 max_bytes: 512_000_000
               )

      assert Agent.get(streams, & &1.streams["STATE_V1"]["config"]["max_bytes"]) == 512_000_000
      assert "STATE_V1" in Agent.get(streams, & &1.updates)
    end
  end

  defp report(replica_id, ready, opts \\ []) do
    Jason.encode!(%{
      "replica_id" => replica_id,
      "ready" => ready,
      "cutover_open" => true,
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

  defp start_conditional_kv do
    start_supervised!({Agent, fn -> %{seq: 0, entries: %{}} end}, id: make_ref())
  end

  defp kv_callbacks(kv) do
    [
      kv_get: fn bucket, key ->
        Agent.get(kv, fn st ->
          case Map.get(st.entries, {bucket, key}) do
            nil -> {:ok, :not_found}
            {:deleted, seq} -> {:ok, {:deleted, seq}}
            {:ok, seq, entry} -> {:ok, {:ok, seq, entry}}
          end
        end)
      end,
      kv_put_cas: fn bucket, key, payload, expected ->
        Agent.get_and_update(kv, fn st ->
          current_seq =
            case Map.get(st.entries, {bucket, key}) do
              nil -> 0
              {:deleted, seq} -> seq
              {:ok, seq, _} -> seq
            end

          if current_seq == expected do
            next_seq = st.seq + 1
            entry = {:ok, next_seq, Jason.decode!(payload)}

            {{:ok, next_seq},
             %{seq: next_seq, entries: Map.put(st.entries, {bucket, key}, entry)}}
          else
            {{:error, :conflict}, st}
          end
        end)
      end,
      kv_delete_cas: fn bucket, key, expected ->
        Agent.get_and_update(kv, fn st ->
          case Map.get(st.entries, {bucket, key}) do
            {:ok, ^expected, _} ->
              next_seq = st.seq + 1
              entries = Map.put(st.entries, {bucket, key}, {:deleted, next_seq})
              {{:ok, next_seq}, %{seq: next_seq, entries: entries}}

            _ ->
              {{:error, :conflict}, st}
          end
        end)
      end
    ]
  end
end
