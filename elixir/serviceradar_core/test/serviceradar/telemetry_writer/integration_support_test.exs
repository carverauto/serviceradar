defmodule ServiceRadar.TelemetryWriter.IntegrationSupportTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.TelemetryWriter.HealthRegistry
  alias ServiceRadar.TelemetryWriter.NotifyRelay
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.SnapshotPublisher
  alias ServiceRadar.TelemetryWriter.StarRocksTuning
  alias ServiceRadar.TelemetryWriter.StateStreamSpec
  alias ServiceRadar.TelemetryWriter.TraceSummaryRefreshHandler

  describe "Settings" do
    test "flush overrides require a coalesced dataset" do
      settings = Settings.defaults()

      excluded =
        ~w(k8s_nodes k8s_public_endpoints bmp_router_state exposure_transitions exposure_dimensions
                    exposure_snapshots edge_record_audit edge_record_quarantine edge_record_dlq default telemetry)

      for dataset <- excluded ++ ~w(metrics logs flows edge_record),
          field <- ~w(rows bytes age_ms) do
        attrs = %{dataset_flush: %{dataset => %{"max_#{field}" => 1}}}

        assert Settings.to_snapshot_map(attrs)["flush_#{field}"][dataset] ==
                 if(dataset in excluded, do: nil, else: 1)

        assert Settings.changeset(settings, attrs).valid? == dataset not in excluded
      end
    end

    test "rejects unsupported tuning and isolates invalid legacy entries" do
      counts = %{"logs" => 1025, "events" => 8}
      flush = %{"logs" => %{"max_rows" => 4_294_967_296, "max_bytes" => 4096}}
      settings = Settings.defaults()
      attrs = %{dataset_flush: flush, bucket_counts: counts}

      assert %{dataset_flush: [_], bucket_counts: [_]} =
               errors_on(Settings.changeset(settings, attrs))

      for invalid <- [
            %{"unknown" => %{"max_rows" => 1}},
            %{"logs" => %{"rows" => 1}},
            %{"logs" => %{"max_age_ms" => 18_446_744_073_709_551_616}}
          ] do
        refute Settings.changeset(settings, %{dataset_flush: invalid}).valid?
      end

      snapshot = Settings.to_snapshot_map(Map.merge(settings, attrs))
      assert snapshot["flush_rows"]["logs"] == 10_000
      assert snapshot["flush_bytes"]["logs"] == 4096
      assert snapshot["bucket_counts"] == %{"events" => 8}

      query = fn sql -> {:ok, send(self(), {:ddl, sql})} end
      assert {:ok, 1} = StarRocksTuning.apply_bucket_counts(query, "serviceradar", counts)

      assert_received {:ddl,
                       "ALTER TABLE serviceradar.events DISTRIBUTED BY HASH(id) DEFAULT BUCKETS 8"}
    end

    test "defaults match TelemetryWriterSettings and keep read-time redaction disabled" do
      defaults = Settings.defaults()

      assert defaults.default_flush_max_rows == 10_000
      assert defaults.default_flush_max_bytes == 8_388_608
      assert defaults.default_flush_max_age_ms == 5_000
      assert defaults.load_concurrency_min == 1
      assert defaults.load_concurrency_max == 4
      assert defaults.candidate_inline_max_bytes == 524_288
      assert defaults.read_time_redaction_enabled == false
      assert defaults.read_time_redaction_use_builtin == true
      assert defaults.read_time_redaction_extra_keys == []
      assert is_nil(defaults.state_stream_max_bytes)

      assert Settings.redaction_policy(defaults) == %{
               "enabled" => false,
               "use_builtin_patterns" => true,
               "extra_attribute_keys" => [],
               "replacement" => "[REDACTED]"
             }
    end

    test "changeset validates concurrency bounds, bucket counts, and normalizes redaction keys" do
      invalid =
        Settings.changeset(Settings.defaults(), %{
          load_concurrency_min: 4,
          load_concurrency_max: 2,
          bucket_counts: %{"logs" => 0}
        })

      refute invalid.valid?
      assert %{load_concurrency_max: [_], bucket_counts: [_]} = errors_on(invalid)

      valid =
        Settings.changeset(Settings.defaults(), %{
          load_concurrency_min: 2,
          load_concurrency_max: 8,
          bucket_counts: %{"logs" => 16},
          read_time_redaction_enabled: true,
          read_time_redaction_extra_keys: ["  account_pin ", "", "account_pin", "tenant_key"]
        })

      assert valid.valid?

      applied = Ecto.Changeset.apply_changes(valid)

      assert Settings.redaction_policy(applied) == %{
               "enabled" => true,
               "use_builtin_patterns" => true,
               "extra_attribute_keys" => ["account_pin", "tenant_key"],
               "replacement" => "[REDACTED]"
             }
    end

    test "effective_settings falls back to code defaults when Repo is unavailable" do
      effective = Settings.effective_settings()
      assert effective == Settings.defaults()
    end

    test "fetch_redaction_policy distinguishes absent row from transient DB failure" do
      assert {:ok, %{"enabled" => false}} =
               Settings.fetch_redaction_policy(fn -> {:ok, :not_found} end)

      assert {:ok, %{"enabled" => false}} =
               Settings.fetch_redaction_policy(fn -> {:ok, nil} end)

      assert {:error, {:redaction_policy_unavailable, :db_timeout}} =
               Settings.fetch_redaction_policy(fn -> {:error, :db_timeout} end)
    end
  end

  describe "SnapshotPublisher" do
    test "builds manifest with matching SHA-256 and routes KV vs Object Store at 512 KiB" do
      small = ~s({"entries":{}})
      expected_digest = :sha256 |> :crypto.hash(small) |> Base.encode16(case: :lower)

      {:ok, kv_manifest} =
        SnapshotPublisher.build_manifest("oui_table", 7, small, published_at_ns: 1_234_567_890)

      assert kv_manifest["name"] == "oui_table"
      assert kv_manifest["version"] == 7
      assert kv_manifest["sha256"] == expected_digest
      assert kv_manifest["published_at_ns"] == 1_234_567_890
      assert kv_manifest["storage"]["kind"] == "kv"
      assert kv_manifest["storage"]["bucket"] == "SERVICERADAR_WRITER_SNAPSHOTS"

      exact_boundary = :binary.copy("a", SnapshotPublisher.inline_threshold_bytes())
      {:ok, boundary_manifest} = SnapshotPublisher.build_manifest("rule_set", 1, exact_boundary)
      assert boundary_manifest["storage"]["kind"] == "kv"

      large = :binary.copy("a", SnapshotPublisher.inline_threshold_bytes() + 1)
      {:ok, obj_manifest} = SnapshotPublisher.build_manifest("rule_set", 2, large)
      assert obj_manifest["storage"]["kind"] == "object_store"
      assert obj_manifest["storage"]["bucket"] == "SERVICERADAR_WRITER_PAYLOADS"
      assert String.starts_with?(obj_manifest["storage"]["object"], "rule_set/v2/")

      assert {:error, {:unknown_snapshot, "bogus"}} =
               SnapshotPublisher.build_manifest("bogus", 1, small)
    end

    test "publish writes payload bytes before writing manifest" do
      parent = self()
      payload = SnapshotPublisher.encode_oui_snapshot(%{"00:1A:2B" => "Example Vendor"})

      {:ok, manifest, 8} =
        SnapshotPublisher.publish_with_revision("oui_table", 3, payload,
          expected_revision: 7,
          kv_put_cas: fn bucket, key, value, 7 ->
            send(parent, {:write, :cas, bucket, key, value})
            {:ok, 8}
          end,
          published_at_ns: 42,
          kv_put: fn bucket, key, value ->
            send(parent, {:write, :payload, bucket, key, value})
            :ok
          end,
          object_put: fn bucket, object, value ->
            send(parent, {:object_put, bucket, object, value})
            :ok
          end
        )

      digest = Base.encode16(:crypto.hash(:sha256, payload), case: :lower)
      key = "oui_table.v3.#{digest}.payload"
      assert_receive {:write, kind, bucket, first, bytes}

      assert {kind, bucket, first, bytes} ==
               {:payload, "SERVICERADAR_WRITER_SNAPSHOTS", key, payload}

      assert_receive {:write, :cas, ^bucket, "oui_table", manifest_json}
      assert Jason.decode!(manifest_json) == manifest
    end

    test "encode_device_attribution_snapshot includes only confirmed addresses" do
      encoded =
        SnapshotPublisher.encode_device_attribution_snapshot(%{
          addresses: [
            %{partition: "default", ip: "192.0.2.10", device_uid: "dev-1", confirmed: true},
            %{partition: "default", ip: "192.0.2.11", device_uid: "dev-2", confirmed: false},
            %{partition: "default", ip: "192.0.2.12", device_uid: "dev-3"}
          ],
          agents: [%{agent_id: "agent-1", device_uid: "dev-1"}]
        })

      decoded = Jason.decode!(encoded)

      assert decoded["addresses"] == [
               %{
                 "partition" => "default",
                 "ip" => "192.0.2.10",
                 "device_uid" => "dev-1",
                 "confirmed" => true
               }
             ]

      assert decoded["agents"] == [%{"agent_id" => "agent-1", "device_uid" => "dev-1"}]
    end

    test "encode_settings_snapshot and encode_edge_grants_snapshot emit Rust-compatible JSON" do
      settings_json =
        Settings.defaults()
        |> Map.put(:bucket_counts, %{"logs" => 8})
        |> SnapshotPublisher.encode_settings_snapshot()
        |> Jason.decode!()

      assert settings_json["bucket_counts"] == %{"logs" => 8}
      assert settings_json["candidate_inline_max_bytes"] == 524_288
      assert settings_json["max_in_flight_messages"] == 4_096
      assert settings_json["max_in_flight_bytes"] == 33_554_432

      custom_json =
        Settings.defaults()
        |> Map.put(:in_flight_budget_messages, 512)
        |> Map.put(:in_flight_budget_bytes, 2_097_152)
        |> SnapshotPublisher.encode_settings_snapshot()
        |> Jason.decode!()

      assert custom_json["max_in_flight_messages"] == 512
      assert custom_json["max_in_flight_bytes"] == 2_097_152
      assert custom_json["max_ack_pending"] == 512

      grants_json =
        [
          %{
            revocation_id: "r-1",
            agent_id: "agent-1",
            partition: "default",
            start_ns: 150,
            end_ns: 160
          }
        ]
        |> SnapshotPublisher.encode_edge_grants_snapshot(%{"scope" => "default"})
        |> Jason.decode!()

      assert grants_json["grants"] == []
      assert grants_json["partitions"] == %{"scope" => "default"}
      assert [%{"revocation_id" => "r-1", "spool_id" => nil}] = grants_json["revoked_intervals"]
    end
  end

  describe "StateStreamSpec" do
    test "declares STATE_V1 and TELEMETRY_DLQ_V1 configs with CNPG override" do
      compact = StateStreamSpec.state_stream_config(profile: :compact)
      assert compact.name == "STATE_V1"
      assert compact.subjects == ["state.v1.>"]
      assert compact.retention == "workqueue"
      assert compact.discard == "new"
      assert compact.num_replicas == 1
      assert compact.max_bytes == 268_435_456
      assert StateStreamSpec.snmp_traps_stream_config(profile: :compact).max_bytes == 268_435_456
      override = StateStreamSpec.state_stream_config(profile: :standard, max_bytes: 99_999_999)
      assert override.num_replicas == 3
      assert override.max_bytes == 99_999_999
      dlq = StateStreamSpec.dlq_stream_config(profile: :compact)
      assert dlq.max_bytes == 134_217_728
      assert dlq.name == "TELEMETRY_DLQ_V1"
      assert dlq.subjects == ["telemetry.dlq.v1.>"]
      assert dlq.retention == "limits"
    end

    test "distinguishes leased block durables from shared durables with unlimited redelivery" do
      assert length(StateStreamSpec.leased_families()) == 6
      assert length(StateStreamSpec.shared_families()) == 12

      {:ok, leased} = StateStreamSpec.durable_spec("trivy_report")
      assert leased.mode == :leased_block
      assert leased.block == 0
      assert leased.family_wide == true
      assert leased.durable_name == "state-v1-trivy_report"
      assert leased.filter_subject == "state.v1.trivy_report.>"
      assert leased.max_ack_pending == 1
      assert leased.max_deliver == -1

      {:ok, shared} = StateStreamSpec.durable_spec("bgp_routing_observation")
      assert shared.mode == :shared
      assert shared.durable_name == "state-v1-bgp_routing_observation"
      assert shared.filter_subject == "state.v1.bgp_routing_observation.>"
      assert shared.max_deliver == -1

      assert {:error, {:unknown_family, "nope"}} = StateStreamSpec.durable_spec("nope")
    end
  end

  describe "NotifyRelay" do
    test "rejects JSON and decodes protobuf FlushNotification including summary_json" do
      json =
        Jason.encode!(%{
          "dataset" => "logs",
          "row_count" => 25,
          "flushed_at_ns" => 1_700_000_000_000_000_000,
          "replica_id" => "writer-0",
          "summary_json" => "{}"
        })

      assert {:error, _} = NotifyRelay.decode_notification(json)

      summary = ~s({"rows":[{"id":"evt-1"}]})

      # Protobuf wire bytes for FlushNotification{dataset: "otel_traces", row_count: 150, summary_json: summary}
      # Field 1 (string, len 11): <<0x0A, 11, "otel_traces">>
      # Field 2 (varint, 150):    <<0x10, 0x96, 0x01>>
      # Field 5 (string):         <<0x2A, byte_size(summary), summary::binary>>
      proto =
        <<0x0A, 11, "otel_traces", 0x10, 0x96, 0x01, 0x2A, byte_size(summary), summary::binary>>

      assert {:ok, from_proto} = NotifyRelay.decode_notification(proto)
      assert from_proto.dataset == "otel_traces"
      assert from_proto.row_count == 150
      assert from_proto.summary_json == summary

      parent = self()

      assert {:ok, "otel_traces"} =
               NotifyRelay.dispatch(from_proto, fn dataset, payload ->
                 send(parent, {:broadcast, dataset, payload.row_count})
               end)

      assert_receive {:broadcast, "otel_traces", 150}

      assert {:ignored, :empty_flush} =
               NotifyRelay.dispatch(%{dataset: "logs", row_count: 0}, fn _, _ -> :ok end)

      assert {:ignored, "custom_unknown"} =
               NotifyRelay.dispatch(%{dataset: "custom_unknown", row_count: 5}, fn _, _ -> :ok end)
    end
  end

  describe "TraceSummaryRefreshHandler" do
    test "coalesces requests, clamps to 1-hour bound, and enqueues once" do
      assert TraceSummaryRefreshHandler.max_catchup_span_seconds() == 3_600

      base_ns = 1_700_000_000 * 1_000_000_000
      three_hours_ns = 3 * 3_600 * 1_000_000_000

      parent = self()

      {:ok, result} =
        TraceSummaryRefreshHandler.handle_batch(
          [
            %{
              window_start_ns: base_ns,
              window_end_ns: base_ns + 60_000_000_000,
              trace_ids: ["t1", "t2"],
              reason: "flush"
            },
            %{
              window_start_ns: base_ns + 10_000_000_000,
              window_end_ns: base_ns + three_hours_ns,
              trace_ids: ["t2", "t3"],
              reason: "catchup"
            }
          ],
          enqueue_fun: fn ->
            send(parent, :enqueued)
            {:ok, :fake_job}
          end
        )

      assert_receive :enqueued
      refute_receive :enqueued

      assert result.status == :enqueued
      assert result.coalesced_count == 2
      assert result.request.trace_ids == ["t1", "t2", "t3"]

      assert DateTime.diff(result.request.window_end, result.request.window_start, :second) ==
               3_600
    end
  end

  describe "StarRocksTuning" do
    test "generates CREATE/ALTER DDL for rg_telemetry_writer and future-partition DEFAULT BUCKETS only" do
      {:ok, create_sql} = StarRocksTuning.build_resource_group_ddl(8)
      assert create_sql =~ "CREATE RESOURCE GROUP rg_telemetry_writer"
      assert create_sql =~ ~s("cpu_weight" = "2")

      {:ok, alter_sql} = StarRocksTuning.build_resource_group_ddl(8, exists?: true)
      assert alter_sql =~ "ALTER RESOURCE GROUP rg_telemetry_writer"

      {:ok, ddls} =
        StarRocksTuning.future_partition_bucket_ddl("serviceradar", %{
          "logs" => 16,
          "flows" => 32
        })

      assert ddls == [
               "ALTER TABLE serviceradar.ocsf_network_activity DISTRIBUTED BY HASH(id) DEFAULT BUCKETS 32",
               "ALTER TABLE serviceradar.logs DISTRIBUTED BY HASH(id) DEFAULT BUCKETS 16"
             ]

      assert {:error, {:invalid_bucket_count, "logs", 0}} =
               StarRocksTuning.future_partition_bucket_ddl("serviceradar", %{"logs" => 0})

      assert {:error, {:unknown_dataset, "missing"}} =
               StarRocksTuning.future_partition_bucket_ddl("serviceradar", %{"missing" => 4})

      assert {:error, {:invalid_database, "bad;db"}} =
               StarRocksTuning.future_partition_bucket_ddl("bad;db", %{"logs" => 4})
    end
  end

  describe "HealthRegistry" do
    test "coexistence requires shared coverage until the cutover marker opens" do
      state = HealthRegistry.new()
      shared = HealthRegistry.cluster_health(state).required_streams
      assert "serviceradar-event-writer-otel-traces" in shared
      refute "serviceradar-event-writer-edge-record" in shared
      refute "serviceradar-event-writer-edge-record-recovery" in shared
      refute Enum.any?(shared, &Regex.match?(~r/-b[0-9]{3}$/, &1))
      report = %{ready: true, active_streams: shared, cutover_open: false}
      live = HealthRegistry.record_heartbeat(state, "example", report)
      assert HealthRegistry.cluster_health(live).healthy
      opened = HealthRegistry.record_heartbeat(live, "example", %{report | cutover_open: true})

      assert "serviceradar-event-writer-logs-b015" in HealthRegistry.cluster_health(opened).streams_without_consumers
    end

    test "unhealthy replicas retain heartbeat diagnostics" do
      for {reason, store} <- [{"store_unready", false}, {"missing_durables", true}] do
        payload = %{
          "ready" => false,
          "store_ready" => store,
          "bindings_ok" => not store,
          "nats_ok" => true,
          "snapshots_ok" => true,
          "readiness_reason" => reason
        }

        state = HealthRegistry.record_heartbeat(HealthRegistry.new(), "example", payload)

        assert %{
                 healthy: false,
                 replicas: [
                   %{
                     readiness_reason: ^reason,
                     store_ready: ^store,
                     snapshots_ok: true,
                     nats_ok: true
                   }
                 ]
               } = HealthRegistry.cluster_health(state)
      end
    end

    test "unready and pruned replicas leave their assigned blocks uncovered" do
      state = HealthRegistry.new(stale_after_ms: 100)
      assert "serviceradar-event-writer-otel-traces" in state.required_streams
      assert "serviceradar-event-writer-edge-record" in state.required_streams
      refute "serviceradar-event-writer-edge-record-dlq" in state.required_streams
      assert "serviceradar-event-writer-logs-b015" in state.required_streams
      assert "serviceradar-event-writer-snmp-traps" in state.required_streams
      refute "serviceradar-event-writer-logs-b127" in state.required_streams

      {upper, lower} =
        Enum.split_with(
          state.required_streams,
          &Regex.match?(~r/-b(00[8-9]|01[0-5])$/, &1)
        )

      heartbeat = fn names -> %{ready: true, cutover_open: true, active_streams: names} end

      live =
        state
        |> HealthRegistry.record_heartbeat("upper", heartbeat.(upper), 10)
        |> HealthRegistry.record_heartbeat("lower", heartbeat.(lower), 70)

      assert HealthRegistry.cluster_health(live, now_ms: 80).healthy

      for partial <- [
            HealthRegistry.record_heartbeat(live, "upper", %{ready: false}, 80),
            HealthRegistry.prune_stale(live, 120)
          ] do
        report = HealthRegistry.cluster_health(partial, now_ms: 120)
        refute report.healthy
        assert report.streams_without_consumers == upper
      end
    end

    test "reports unhealthy when zero replicas ready or a required stream lacks consumers" do
      empty = HealthRegistry.new(required_streams: ["logs", "flows"], stale_after_ms: 10_000)
      report = HealthRegistry.cluster_health(empty, now_ms: 50_000)
      refute report.healthy
      assert report.status == :unhealthy
      assert report.streams_without_consumers == ["logs", "flows"]

      partial =
        HealthRegistry.record_heartbeat(
          empty,
          "writer-0",
          %{
            ready: true,
            snapshots: %{"settings" => 2},
            rejected_snapshots: %{},
            consumer_lag: %{"logs" => 12},
            leaf_source_lag: %{"events" => 0}
          },
          49_000
        )

      partial_report = HealthRegistry.cluster_health(partial, now_ms: 50_000)
      refute partial_report.healthy
      assert partial_report.ready_replicas == 1
      assert partial_report.streams_without_consumers == ["flows"]

      healthy =
        HealthRegistry.record_heartbeat(
          partial,
          "writer-1",
          %{ready: true, consumer_lag: %{"flows" => 0}},
          49_500
        )

      healthy_report = HealthRegistry.cluster_health(healthy, now_ms: 50_000)
      assert healthy_report.healthy
      assert healthy_report.status == :healthy
      assert healthy_report.ready_replicas == 2
      assert healthy_report.streams_without_consumers == []

      expired_report = HealthRegistry.cluster_health(healthy, now_ms: 70_000)
      refute expired_report.healthy
      assert expired_report.ready_replicas == 0
    end
  end

  defp errors_on(changeset), do: Ecto.Changeset.traverse_errors(changeset, & &1)
end
