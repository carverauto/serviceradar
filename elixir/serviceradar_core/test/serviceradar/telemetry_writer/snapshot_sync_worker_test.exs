defmodule ServiceRadar.TelemetryWriter.SnapshotSyncWorkerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.SnapshotPublisher
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker.EnrichmentLoaders
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker.Loaders
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker.ManifestKV
  alias ServiceRadar.TelemetryWriter.StarRocksTuning

  describe "SnapshotSyncWorker.Loaders (R6, R7)" do
    test "populates all 9 snapshot families with Rust-compatible schemas and active OUI filter" do
      jdm = %{"nodes" => [%{"id" => "n1", "type" => "inputNode"}], "edges" => []}
      query_fun = fn sql, _params -> fake_snapshot_query(sql, jdm) end

      flow_rules = [
        %{
          id: "00000000-0000-0000-0000-000000000010",
          app_label: "https",
          priority: 10,
          protocol_num: 6,
          dst_port: 443,
          src_cidr: "192.0.2.0/24",
          dst_cidr: "198.51.100.0/24"
        }
      ]

      {:ok, %{results: results, settings: settings}} =
        Loaders.load_all(
          query_fun: query_fun,
          settings_loader: fn -> {:ok, %{Settings.defaults() | version: 4}} end,
          flow_app_rules_fun: fn -> {:ok, %Ash.Page.Keyset{results: flow_rules}} end
        )

      assert settings.version == 4
      assert "logs.collector.only.example" in decode_ok(results["settings"])["otlp_log_subjects"]

      assert Enum.all?(
               SnapshotPublisher.snapshot_names(),
               &match?({:ok, bin} when is_binary(bin), results[&1])
             )

      rule_set = decode_ok(results["rule_set"])
      assert rule_set["version"] == 4

      assert [
               %{
                 "rule_id" => "sr-1",
                 "signal" => "event",
                 "group_by" => ["device_uid"],
                 "rule_revision" => 100
               }
             ] =
               rule_set["event_rules"]

      refute Map.has_key?(rule_set, "stateful_rules")

      assert [%{"rule_id" => "pr-1", "match" => %{"body_contains" => "denied"}}] =
               rule_set["promotion_rules"]

      zen = decode_ok(results["zen_bundle"])

      assert [
               %{
                 "stream_name" => "LOGS",
                 "subject" => "logs.syslog",
                 "digest" => "sha256:" <> _,
                 "rules" => [%{"key" => "syslog-norm", "jdm" => jdm}]
               }
             ] = zen["bundles"]

      refute Map.has_key?(Jason.decode!(jdm), "key")

      attr = decode_ok(results["device_attribution"])
      assert attr["identifiers"]["default"]["demo:a"] == "dev-1"
      refute Enum.any?(attr["agents"], &(&1["device_uid"] == "gone"))
      assert [%{"ip" => "192.0.2.10", "confirmed" => true}] = attr["addresses"]
      assert [%{"agent_id" => "agent-1", "device_uid" => "dev-1"}] = attr["agents"]

      assert [%{"device_uid" => "dev-1", "if_index" => 7, "speed_bps" => 1_000_000_000}] =
               attr["interfaces"]

      assert [%{"assignment_id" => "pa-1", "plugin_name" => "snmp"}] = attr["plugin_assignments"]

      assert %{"entries" => %{"00:00:5E" => "IANA Example"}} = decode_ok(results["oui_table"])

      assert %{"rules" => [%{"app_name" => "https", "dst_port" => 443}]} =
               decode_ok(results["flow_app_rules"])

      tries = decode_ok(results["network_tries"])
      assert [%{"cidr" => "203.0.113.0/24", "provider" => "example-cloud"}] = tries["providers"]
      assert [%{"cidr" => "192.0.2.0/24", "tags" => ["role:edge"]}] = tries["prefix_tags"]

      assert [%{"cidr" => "198.51.100.5/32", "geo" => %{"country_code" => "US", "asn" => 64_496}}] =
               tries["geo"]

      axis = decode_ok(results["axis_mqtt"])

      assert Enum.any?(
               axis["axis_event_rules"],
               &(&1["topic_match"] == "tampering" and &1["severity_id"] == 4)
             )

      assert [%{"client_id" => "cam-01", "device_uid" => "dev-cam-1"}] = axis["mqtt_devices"]

      grants = decode_ok(results["edge_grants"])
      assert grants["grants"] == []
      assert grants["partitions"] == %{"scope-1" => "example"}

      assert [%{"revocation_id" => "rev-1", "reason" => "certificate_revoked"}] =
               grants["revoked_intervals"]

      anomaly_config = decode_ok(results["anomaly_config"])
      assert anomaly_config["n_sigma"] == 3.5
      assert anomaly_config["window_size"] == 300
      assert anomaly_config["min_samples"] == 30
      assert anomaly_config["confirm_slots"] == 5

      assert anomaly_config["metric_class_overrides"]["interface"] == %{
               "drift_mode" => "deseasonalized_only"
             }

      assert anomaly_config["metric_class_overrides"]["disk"] == %{"drift_mode" => "off"}
      assert anomaly_config["metric_denylist"] == ["cpu.frequency_hz"]
      assert anomaly_config["emission"]["cooldown_secs"] == 300
      refute Map.has_key?(anomaly_config, "evaluation_interval_ns")
    end

    test "encode_anomaly_config_snapshot normalizes legacy drift_mode booleans and optional evaluation_interval_ns" do
      payload =
        SnapshotPublisher.encode_anomaly_config_snapshot(
          %{
            n_sigma: 4.0,
            window_size: 240,
            min_samples: 24,
            confirm_slots: 4,
            metric_class_overrides: %{
              interface: %{drift_mode: "deseasonalized_only", enabled: true},
              disk: %{drift_mode: false},
              icmp: %{drift_mode: true}
            },
            metric_denylist: ["  gnmi.interface.mtu ", "", "gnmi.interface.mtu"],
            emission: %{cooldown_secs: 120, budget_per_tick: 50}
          },
          evaluation_interval_ns: 10_000_000_000
        )

      decoded = Jason.decode!(payload)
      assert decoded["n_sigma"] == 4.0
      assert decoded["window_size"] == 240
      assert decoded["min_samples"] == 24
      assert decoded["confirm_slots"] == 4
      assert decoded["evaluation_interval_ns"] == 10_000_000_000

      assert decoded["metric_class_overrides"]["interface"] == %{
               "drift_mode" => "deseasonalized_only",
               "enabled" => true
             }

      assert decoded["metric_class_overrides"]["disk"] == %{"drift_mode" => "off"}
      assert decoded["metric_class_overrides"]["icmp"] == %{}
      assert decoded["metric_denylist"] == ["gnmi.interface.mtu"]
      assert decoded["emission"] == %{"cooldown_secs" => 120, "budget_per_tick" => 50}

      assert {:ok, manifest} =
               SnapshotPublisher.build_manifest("anomaly_config", 2, payload,
                 published_at_ns: 1_700_000_000_000_000_000
               )

      assert manifest["name"] == "anomaly_config"
      assert manifest["version"] == 2
      assert manifest["sha256"] == SnapshotPublisher.sha256_hex(payload)
      assert manifest["published_at_ns"] == 1_700_000_000_000_000_000
      assert manifest["storage"]["kind"] == "kv"
      assert manifest["storage"]["bucket"] == SnapshotPublisher.manifest_bucket()

      assert manifest["storage"]["key"] ==
               "anomaly_config.v2.#{SnapshotPublisher.sha256_hex(payload)}.payload"
    end

    test "device attribution UNIONs live primary IPs with confirmed/updated IP and interface_ip aliases and deduplicates trimmed rows" do
      parent = self()

      query_maps = fn _q, sql ->
        if sql =~ "FROM platform.ocsf_devices" and sql =~ "FROM platform.device_alias_states" do
          send(parent, {:addresses_sql, sql})

          {:ok,
           [
             %{
               "partition" => "default",
               "ip" => "192.0.2.10",
               "device_uid" => "dev-1",
               "deleted_at" => nil
             },
             %{
               "partition" => "default",
               "ip" => " 192.0.2.10 ",
               "device_uid" => "dev-1",
               "deleted_at" => nil
             },
             %{
               "partition" => "default",
               "ip" => "192.0.2.10",
               "device_uid" => "dev-2",
               "deleted_at" => nil
             },
             %{
               "partition" => "lab",
               "ip" => "198.51.100.20",
               "device_uid" => "dev-3",
               "deleted_at" => nil
             },
             %{
               "partition" => "default",
               "ip" => "192.0.2.99",
               "device_uid" => "dev-deleted",
               "deleted_at" => ~U[2026-01-01 00:00:00Z]
             },
             %{
               "partition" => "default",
               "ip" => "not-an-ip",
               "device_uid" => "dev-invalid",
               "deleted_at" => nil
             }
           ]}
        else
          {:ok, []}
        end
      end

      assert {:ok, bin} =
               EnrichmentLoaders.load_device_attribution(query_maps, fn _, _ -> {:ok, %{}} end)

      assert_received {:addresses_sql, sql}

      [primary_sql, alias_sql] = String.split(sql, ~r/\bUNION\b/, parts: 2)
      assert primary_sql =~ "FROM platform.ocsf_devices d"
      assert primary_sql =~ "d.deleted_at IS NULL"
      assert primary_sql =~ "d.ip AS ip"
      assert primary_sql =~ "d.uid AS device_uid"
      assert primary_sql =~ "COALESCE(d.partition, 'default') AS partition"

      assert alias_sql =~ "FROM platform.device_alias_states a"
      assert alias_sql =~ "JOIN platform.ocsf_devices d ON d.uid = a.device_id"
      assert alias_sql =~ "a.alias_type IN ('ip', 'interface_ip')"
      assert alias_sql =~ "a.state IN ('confirmed', 'updated')"
      assert alias_sql =~ "d.deleted_at IS NULL"
      assert alias_sql =~ "COALESCE(a.partition, d.partition, 'default') AS partition"
      assert alias_sql =~ "ORDER BY partition, ip, device_uid"

      assert Jason.decode!(bin)["addresses"] == [
               %{
                 "partition" => "default",
                 "ip" => "192.0.2.10",
                 "device_uid" => "dev-1",
                 "confirmed" => true
               },
               %{
                 "partition" => "default",
                 "ip" => "192.0.2.10",
                 "device_uid" => "dev-2",
                 "confirmed" => true
               },
               %{
                 "partition" => "lab",
                 "ip" => "198.51.100.20",
                 "device_uid" => "dev-3",
                 "confirmed" => true
               }
             ]
    end

    test "propagates DB and Ash loader errors without substituting empty/default payloads" do
      query_fun = fn sql, _params ->
        cond do
          sql =~ "netflow_oui_dataset_snapshots" -> {:error, :oui_timeout}
          sql =~ "device_alias_states" -> {:error, :attr_timeout}
          true -> {:ok, %{columns: [], rows: []}}
        end
      end

      {:ok, %{results: results, settings: nil}} =
        Loaders.load_all(
          query_fun: query_fun,
          settings_loader: fn -> {:error, :settings_db_down} end,
          flow_app_rules_fun: fn -> raise "ash down" end
        )

      assert {:error, :settings_db_down} = results["settings"]
      assert {:error, :oui_timeout} = results["oui_table"]
      assert {:error, :attr_timeout} = results["device_attribution"]
      assert {:error, %RuntimeError{message: "ash down"}} = results["flow_app_rules"]
      assert {:ok, _} = results["zen_bundle"]
    end

    test "caches provider CIDRs and OUI prefixes by active snapshot metadata across worker syncs" do
      snap_a = "00000000-0000-0000-0000-000000000001"
      snap_b = "00000000-0000-0000-0000-000000000002"
      promoted_t1 = ~U[2026-01-01 00:00:00Z]
      promoted_t2 = ~U[2026-01-02 00:00:00Z]

      {:ok, db} =
        Agent.start_link(fn ->
          %{
            provider_meta: [[snap_a, "sha-p1", 1, promoted_t1]],
            provider_rows: [["203.0.113.0/24", "example-a"]],
            oui_meta: [[snap_a, "sha-o1", 1, promoted_t1]],
            oui_rows: [["00:00:5E", "IANA A"]],
            calls: [],
            captured: %{}
          }
        end)

      query_fun = fn sql, params ->
        state = Agent.get(db, & &1)

        cond do
          sql =~ "FROM platform.netflow_provider_dataset_snapshots" ->
            {:ok,
             %{columns: ~w(id source_sha256 record_count promoted_at), rows: state.provider_meta}}

          sql =~ "FROM platform.netflow_provider_cidrs" ->
            [[active_id | _]] = state.provider_meta
            assert params == [Ecto.UUID.dump!(active_id)]
            Agent.update(db, &%{&1 | calls: [:providers | &1.calls]})
            {:ok, %{columns: ~w(cidr provider), rows: state.provider_rows}}

          sql =~ "FROM platform.netflow_oui_dataset_snapshots" ->
            {:ok, %{columns: ~w(id source_sha256 record_count promoted_at), rows: state.oui_meta}}

          sql =~ "FROM platform.netflow_oui_prefixes" ->
            [[active_id | _]] = state.oui_meta
            assert params == [Ecto.UUID.dump!(active_id)]
            Agent.update(db, &%{&1 | calls: [:oui | &1.calls]})
            {:ok, %{columns: ~w(oui_prefix_hex organization), rows: state.oui_rows}}

          true ->
            {:ok, %{columns: [], rows: []}}
        end
      end

      {:ok, worker} =
        SnapshotSyncWorker.start_link(
          name: nil,
          sync_on_boot: false,
          interval_ms: 0,
          ensure_buckets_fun: fn -> :ok end,
          fetch_manifest_fun: fn _ -> {:ok, nil} end,
          publish_opts: [
            kv_put: fn _b, _k, _v -> :ok end,
            kv_put_cas: fn _b, _k, _v, expected -> {:ok, expected + 1} end
          ],
          loader_fun: fn cache ->
            {:ok, bundle} =
              Loaders.load_all(
                query_fun: query_fun,
                enrichment_cache: cache,
                settings_loader: fn -> {:ok, Settings.defaults()} end,
                flow_app_rules_fun: fn -> {:ok, []} end
              )

            Agent.update(db, &%{&1 | captured: bundle.results})
            {:ok, bundle}
          end
        )

      take_calls = fn ->
        Agent.get_and_update(db, fn s -> {Enum.reverse(s.calls), %{s | calls: []}} end)
      end

      # Tick 1: cold cache loads both tables once.
      assert {:ok, _} = SnapshotSyncWorker.sync(worker)
      assert Enum.sort(take_calls.()) == [:oui, :providers]
      captured = Agent.get(db, & &1.captured)
      assert [%{"provider" => "example-a"}] = decode_ok(captured["network_tries"])["providers"]
      assert %{"entries" => %{"00:00:5E" => "IANA A"}} = decode_ok(captured["oui_table"])

      # Tick 2: unchanged metadata skips both full-table reads.
      assert {:ok, _} = SnapshotSyncWorker.sync(worker)
      assert take_calls.() == []
      captured = Agent.get(db, & &1.captured)
      assert [%{"provider" => "example-a"}] = decode_ok(captured["network_tries"])["providers"]
      assert %{"entries" => %{"00:00:5E" => "IANA A"}} = decode_ok(captured["oui_table"])

      # Tick 3: new provider snapshot id triggers reload only for providers.
      Agent.update(db, fn s ->
        %{
          s
          | provider_meta: [[snap_b, "sha-p2", 1, promoted_t2]],
            provider_rows: [["203.0.113.0/24", "example-b"]]
        }
      end)

      assert {:ok, _} = SnapshotSyncWorker.sync(worker)
      assert take_calls.() == [:providers]
      captured = Agent.get(db, & &1.captured)
      assert [%{"provider" => "example-b"}] = decode_ok(captured["network_tries"])["providers"]
      assert %{"entries" => %{"00:00:5E" => "IANA A"}} = decode_ok(captured["oui_table"])

      # Tick 4: same OUI id with changed source_sha256 triggers reload only for OUI.
      Agent.update(db, fn s ->
        %{
          s
          | oui_meta: [[snap_a, "sha-o2", 1, promoted_t2]],
            oui_rows: [["00:00:5E", "IANA B"]]
        }
      end)

      assert {:ok, _} = SnapshotSyncWorker.sync(worker)
      assert take_calls.() == [:oui]
      captured = Agent.get(db, & &1.captured)
      assert [%{"provider" => "example-b"}] = decode_ok(captured["network_tries"])["providers"]
      assert %{"entries" => %{"00:00:5E" => "IANA B"}} = decode_ok(captured["oui_table"])

      # Tick 5: no active snapshot returns empty payloads without querying detail tables.
      Agent.update(db, fn s -> %{s | provider_meta: [], oui_meta: []} end)
      assert {:ok, _} = SnapshotSyncWorker.sync(worker)
      assert take_calls.() == []
      captured = Agent.get(db, & &1.captured)
      assert decode_ok(captured["network_tries"])["providers"] == []
      assert decode_ok(captured["oui_table"])["entries"] == %{}

      # Tick 6: metadata reports record_count > 0 but row query returns [] -> error, not cached.
      Agent.update(db, fn s ->
        %{s | provider_meta: [[snap_b, "sha-p3", 5, promoted_t2]], provider_rows: []}
      end)

      assert {:error,
              {:partial_snapshot_publish,
               [{"network_tries", {:load_failed, {:active_snapshot_empty, :providers, ^snap_b}}}]}} =
               SnapshotSyncWorker.sync(worker)

      assert take_calls.() == [:providers]

      Agent.update(db, fn s -> %{s | provider_rows: [["198.51.100.0/24", "example-c"]]} end)
      assert {:ok, _} = SnapshotSyncWorker.sync(worker)
      assert take_calls.() == [:providers]
      captured = Agent.get(db, & &1.captured)
      assert [%{"provider" => "example-c"}] = decode_ok(captured["network_tries"])["providers"]
    end
  end

  describe "SnapshotSyncWorker manifest CAS and StarRocks reconciliation (R7, R8, R25)" do
    test "hydrates version from authoritative manifest, skips matching digest, and retries CAS conflicts" do
      payload_v8 = SnapshotPublisher.encode_oui_snapshot(%{"00:00:5E" => "Old"})
      sha_v8 = SnapshotPublisher.sha256_hex(payload_v8)
      payload_v9 = SnapshotPublisher.encode_oui_snapshot(%{"00:00:5E" => "New"})

      {:ok, kv} =
        Agent.start_link(fn ->
          %{
            "oui_table" => %{version: 8, sha256: sha_v8, revision: 42},
            conflict_once?: true,
            writes: []
          }
        end)

      fetch_manifest = fn name ->
        if name == "oui_table" do
          {:ok, Agent.get(kv, &Map.get(&1, "oui_table"))}
        else
          {:ok, nil}
        end
      end

      publish_opts = [
        kv_put: fn _b, _k, _v -> :ok end,
        kv_put_cas: fn _bucket, key, json, expected ->
          Agent.get_and_update(kv, fn state ->
            manifest = Jason.decode!(json)
            writes = [{key, manifest["version"], expected} | state.writes]

            if key == "oui_table" and state.conflict_once? do
              curr = state["oui_table"]
              bumped = %{version: curr.version + 1, sha256: "other", revision: curr.revision + 1}

              {{:error, {:cas_conflict, :race}},
               %{state | "oui_table" => bumped, conflict_once?: false, writes: writes}}
            else
              new_rev = expected + 1

              entry = %{
                version: manifest["version"],
                sha256: manifest["sha256"],
                revision: new_rev
              }

              {{:ok, new_rev}, %{state | key => entry, writes: writes}}
            end
          end)
        end
      ]

      {:ok, payload_agent} = Agent.start_link(fn -> payload_v8 end)

      {:ok, worker} =
        SnapshotSyncWorker.start_link(
          name: nil,
          sync_on_boot: false,
          interval_ms: 0,
          ensure_buckets_fun: fn -> :ok end,
          fetch_manifest_fun: fetch_manifest,
          publish_opts: publish_opts,
          loader_fun: fn ->
            {:ok,
             %{results: %{"oui_table" => {:ok, Agent.get(payload_agent, & &1)}}, settings: nil}}
          end
        )

      assert {:ok, %{published: [], versions: %{"oui_table" => 8}}} =
               SnapshotSyncWorker.sync(worker)

      Agent.update(payload_agent, fn _ -> payload_v9 end)

      assert {:ok, %{published: ["oui_table"], versions: %{"oui_table" => 10}}} =
               SnapshotSyncWorker.sync(worker)

      writes = Agent.get(kv, &Enum.reverse(&1.writes))
      assert writes == [{"oui_table", 9, 42}, {"oui_table", 10, 43}]
    end

    test "retains last valid snapshot when a loader fails and reconciles StarRocks on settings change" do
      parent = self()
      settings_v1 = %{Settings.defaults() | version: 1, bucket_counts: %{"logs" => 4}}
      settings_v2 = %{Settings.defaults() | version: 2, bucket_counts: %{"logs" => 8}}
      {:ok, manifests} = Agent.start_link(fn -> %{} end)
      {:ok, mode} = Agent.start_link(fn -> {:ok, settings_v1, "v1"} end)

      {:ok, worker} =
        SnapshotSyncWorker.start_link(
          name: nil,
          sync_on_boot: false,
          interval_ms: 0,
          ensure_buckets_fun: fn -> :ok end,
          fetch_manifest_fun: fn key -> {:ok, Agent.get(manifests, &Map.get(&1, key))} end,
          starrocks_tuning_fun: fn settings ->
            send(parent, {:reconciled, settings.bucket_counts})
            {:ok, %{bucket_counts_applied: 1}}
          end,
          publish_opts: [
            kv_put: fn _b, _k, _v -> :ok end,
            kv_put_cas: fn _b, key, json, expected ->
              manifest = Jason.decode!(json)

              entry = %{
                version: manifest["version"],
                sha256: manifest["sha256"],
                revision: expected + 1
              }

              Agent.update(manifests, &Map.put(&1, key, entry))
              {:ok, expected + 1}
            end
          ],
          loader_fun: fn ->
            case Agent.get(mode, & &1) do
              {:ok, s, oui_org} ->
                {:ok,
                 %{
                   settings: s,
                   results: %{
                     "settings" => {:ok, SnapshotPublisher.encode_settings_snapshot(s)},
                     "oui_table" =>
                       {:ok, SnapshotPublisher.encode_oui_snapshot(%{"00:00:5E" => oui_org})}
                   }
                 }}

              {:oui_fail, s} ->
                {:ok,
                 %{
                   settings: s,
                   results: %{
                     "settings" => {:ok, SnapshotPublisher.encode_settings_snapshot(s)},
                     "oui_table" => {:error, :db_timeout}
                   }
                 }}
            end
          end
        )

      assert {:ok, %{published: ["settings", "oui_table"]}} = SnapshotSyncWorker.sync(worker)
      assert_receive {:reconciled, %{"logs" => 4}}

      assert {:ok, %{published: []}} = SnapshotSyncWorker.sync(worker)
      refute_receive {:reconciled, _}

      Agent.update(manifests, &Map.delete(&1, "oui_table"))
      assert {:ok, %{published: ["oui_table"]}} = SnapshotSyncWorker.sync(worker)

      Agent.update(mode, fn _ -> {:oui_fail, settings_v2} end)

      assert {:error, {:partial_snapshot_publish, [{"oui_table", {:load_failed, :db_timeout}}]}} =
               SnapshotSyncWorker.sync(worker)

      assert_receive {:reconciled, %{"logs" => 8}}
    end

    test "ManifestKV treats absent/deleted entries as nil and StarRocksTuning skips when disabled" do
      assert {:ok, nil} =
               ManifestKV.fetch_manifest("B", "settings", kv_get: fn _, _ -> {:ok, nil} end)

      assert {:ok, nil} =
               ManifestKV.fetch_manifest("B", "settings", kv_get: fn _, _ -> :not_found end)

      parent = self()

      assert {:ok, :disabled} =
               StarRocksTuning.reconcile_settings(
                 %{bucket_counts: %{"logs" => 8}},
                 starrocks_enabled?: false,
                 query_fun: fn sql ->
                   send(parent, {:sql, sql})
                   {:ok, %{}}
                 end
               )

      refute_receive {:sql, _}

      assert {:ok, %{resource_group: :applied, bucket_counts_applied: 1}} =
               StarRocksTuning.reconcile_settings(
                 %{bucket_counts: %{"logs" => 8}},
                 starrocks_enabled?: true,
                 database: "serviceradar",
                 query_fun: fn
                   "SHOW BACKENDS" ->
                     {:ok, %{columns: ["Alive", "CpuCores"], rows: [[true, 16], [false, 1]]}}

                   "SHOW COMPUTE NODES" ->
                     {:ok, %{columns: ["Alive", "CpuCores"], rows: [[true, 8]]}}

                   "SHOW RESOURCE GROUPS ALL" ->
                     {:ok, %{columns: ["Name"], rows: []}}

                   sql ->
                     send(parent, {:sql, sql})
                     {:ok, %{}}
                 end
               )

      assert_receive {:sql, create}
      assert "CREATE RESOURCE GROUP rg_telemetry_writer" <> properties = create
      assert properties =~ ~s("cpu_weight" = "2")
      assert_receive {:sql, pin}
      assert pin == "SET resource_group = 'rg_telemetry_writer'"
      assert_receive {:sql, alter}
      assert alter == "ALTER TABLE serviceradar.logs DISTRIBUTED BY HASH(id) DEFAULT BUCKETS 8"
      assert_receive {:sql, "SET resource_group = 'sr_background'"}
    end
  end

  describe "Object store orphan GC, bucket capping, coordinator guard, and geo cache" do
    test "ManifestKV.gc_orphaned_objects purges only unreferenced M/C subjects and aborts on errors" do
      manifest_bucket = "TEST_KV"
      payload_bucket = "TEST_OBJ"
      live_obj = "network_tries/v10/aaa"
      prev_obj = "network_tries/v9/bbb"
      stale_prev_obj = "oui_table/v1/ccc"
      orphan_obj = "network_tries/v8/ddd"

      live_m = "$O.#{payload_bucket}.M.#{Base.url_encode64(live_obj)}"
      prev_m = "$O.#{payload_bucket}.M.#{Base.url_encode64(prev_obj)}"
      stale_prev_m = "$O.#{payload_bucket}.M.#{Base.url_encode64(stale_prev_obj)}"
      orphan_m = "$O.#{payload_bucket}.M.#{Base.url_encode64(orphan_obj)}"

      live_c = "$O.#{payload_bucket}.C.NUID_LIVE"
      prev_c = "$O.#{payload_bucket}.C.NUID_PREV"
      dup_c = "$O.#{payload_bucket}.C.NUID_DUP_RACE"
      orphan_c = "$O.#{payload_bucket}.C.NUID_ORPHAN"

      manifests = %{
        "network_tries" => %{
          "version" => 10,
          "sha256" => "aaa",
          "storage" => %{
            "kind" => "object_store",
            "bucket" => payload_bucket,
            "object" => live_obj
          },
          "previous_storage" => %{
            "kind" => "object_store",
            "bucket" => payload_bucket,
            "object" => prev_obj
          }
        },
        "oui_table" => %{
          "version" => 2,
          "sha256" => "eee",
          "storage" => %{
            "kind" => "kv",
            "bucket" => manifest_bucket,
            "key" => "oui_table.v2.eee.payload"
          },
          "previous_storage" => %{
            "kind" => "object_store",
            "bucket" => payload_bucket,
            "object" => stale_prev_obj
          }
        }
      }

      obj_metas = %{
        live_m => %{"nuid" => "NUID_LIVE"},
        prev_m => %{"nuid" => "NUID_PREV"}
      }

      all_subjects = %{
        live_m => 1,
        prev_m => 1,
        orphan_m => 1,
        live_c => 10,
        prev_c => 10,
        dup_c => 10,
        orphan_c => 5,
        "$OTHER.keep" => 1
      }

      {:ok, purged} = Agent.start_link(fn -> [] end)

      request_fun = fn subject, body ->
        decoded = if body == "", do: %{}, else: Jason.decode!(body)

        cond do
          subject == "$JS.API.STREAM.MSG.GET.OBJ_#{payload_bucket}" ->
            target = decoded["last_by_subj"]

            case Map.fetch(obj_metas, target) do
              {:ok, meta} ->
                {:ok,
                 %{
                   "message" => %{
                     "seq" => 1,
                     "data" => Base.encode64(Jason.encode!(meta))
                   }
                 }}

              :error when target == stale_prev_m ->
                {:error, %{"err_code" => 10_037, "code" => 404}}

              :error ->
                {:error, %{"err_code" => 10_037, "code" => 404}}
            end

          subject == "$JS.API.STREAM.INFO.OBJ_#{payload_bucket}" ->
            {:ok, %{"state" => %{"subjects" => all_subjects, "messages" => 48}}}

          subject == "$JS.API.STREAM.PURGE.OBJ_#{payload_bucket}" ->
            filter = decoded["filter"]
            Agent.update(purged, &[filter | &1])
            {:ok, %{"purged" => Map.fetch!(all_subjects, filter)}}
        end
      end

      kv_get = fn _bucket, name ->
        case Map.fetch(manifests, name) do
          {:ok, manifest} -> {:ok, {Jason.encode!(manifest), 1}}
          :error -> {:ok, nil}
        end
      end

      assert {:ok, %{purged_subjects: 3, purged_messages: 16}} =
               ManifestKV.gc_orphaned_objects(
                 :fake,
                 manifest_bucket,
                 payload_bucket,
                 ["network_tries", "oui_table", "settings"],
                 request_fun: request_fun,
                 kv_get: kv_get
               )

      assert Enum.sort(Agent.get(purged, & &1)) == Enum.sort([orphan_m, dup_c, orphan_c])

      # Safety guard 1: manifest fetch error aborts without purging.
      Agent.update(purged, fn _ -> [] end)

      failing_kv = fn _bucket, name ->
        if name == "oui_table", do: {:error, :timeout}, else: kv_get.(manifest_bucket, name)
      end

      assert {:error, {:manifest_fetch_failed, "oui_table", :timeout}} =
               ManifestKV.gc_orphaned_objects(
                 :fake,
                 manifest_bucket,
                 payload_bucket,
                 ["network_tries", "oui_table"],
                 request_fun: request_fun,
                 kv_get: failing_kv
               )

      assert Agent.get(purged, & &1) == []

      # Safety guard 2: active (:current) object metadata failure aborts without purging.
      failing_meta_req = fn subject, body ->
        if subject == "$JS.API.STREAM.MSG.GET.OBJ_#{payload_bucket}" and
             Jason.decode!(body)["last_by_subj"] == live_m do
          {:error, :transient_nats_error}
        else
          request_fun.(subject, body)
        end
      end

      assert {:error, {:object_meta_fetch_failed, ^live_m, :transient_nats_error}} =
               ManifestKV.gc_orphaned_objects(
                 :fake,
                 manifest_bucket,
                 payload_bucket,
                 ["network_tries", "oui_table"],
                 request_fun: failing_meta_req,
                 kv_get: kv_get
               )

      assert Agent.get(purged, & &1) == []
    end

    test "SnapshotPublisher.ensure_buckets GCs orphans before capping an uncapped over-cap OBJ stream" do
      suffix = System.unique_integer([:positive])
      manifest_bucket = "TEST_SNAP_KV_#{suffix}"
      payload_bucket = "TEST_SNAP_OBJ_#{suffix}"
      cap = 1_000
      live_obj = "network_tries/v1/aaa"
      live_m = "$O.#{payload_bucket}.M.#{Base.url_encode64(live_obj)}"
      live_c = "$O.#{payload_bucket}.C.NUID_KEEP"
      orphan_c = "$O.#{payload_bucket}.C.NUID_LEAK"

      {:ok, state} =
        Agent.start_link(fn ->
          %{
            obj_max_bytes: -1,
            obj_bytes: 5_000,
            orphan_present?: true,
            gc_enabled?: false,
            events: []
          }
        end)

      request_fun = fn subject, body ->
        decoded = if body == "", do: %{}, else: Jason.decode!(body)

        cond do
          subject == "$JS.API.STREAM.INFO.KV_#{manifest_bucket}" ->
            {:ok,
             %{
               "config" => %{
                 "name" => "KV_#{manifest_bucket}",
                 "max_bytes" => 4_096,
                 "discard" => "new"
               },
               "state" => %{"bytes" => 100}
             }}

          subject == "$JS.API.STREAM.INFO.OBJ_#{payload_bucket}" ->
            s = Agent.get(state, & &1)

            subjects =
              if s.orphan_present? do
                %{live_m => 1, live_c => 1, orphan_c => 10}
              else
                %{live_m => 1, live_c => 1}
              end

            {:ok,
             %{
               "config" => %{
                 "name" => "OBJ_#{payload_bucket}",
                 "max_bytes" => s.obj_max_bytes,
                 "discard" => "new"
               },
               "state" => %{
                 "bytes" => s.obj_bytes,
                 "messages" => Enum.sum(Map.values(subjects)),
                 "subjects" => subjects
               }
             }}

          subject == "$JS.API.STREAM.MSG.GET.OBJ_#{payload_bucket}" ->
            if decoded["last_by_subj"] == live_m do
              {:ok,
               %{
                 "message" => %{
                   "seq" => 1,
                   "data" => Base.encode64(Jason.encode!(%{"nuid" => "NUID_KEEP"}))
                 }
               }}
            else
              {:error, %{"err_code" => 10_037, "code" => 404}}
            end

          subject == "$JS.API.STREAM.PURGE.OBJ_#{payload_bucket}" ->
            Agent.update(state, fn s ->
              if s.gc_enabled? and decoded["filter"] == orphan_c do
                %{
                  s
                  | orphan_present?: false,
                    obj_bytes: 200,
                    events: [{:purge, decoded["filter"]} | s.events]
                }
              else
                %{s | events: [{:purge_blocked, decoded["filter"]} | s.events]}
              end
            end)

            {:ok, %{"purged" => 10}}

          subject == "$JS.API.STREAM.UPDATE.OBJ_#{payload_bucket}" ->
            new_max = decoded["max_bytes"]

            Agent.update(
              state,
              &%{&1 | obj_max_bytes: new_max, events: [{:update, new_max} | &1.events]}
            )

            {:ok, %{"config" => decoded}}
        end
      end

      kv_get = fn _bucket, name ->
        if name == "network_tries" do
          manifest = %{
            "version" => 1,
            "sha256" => "aaa",
            "storage" => %{
              "kind" => "object_store",
              "bucket" => payload_bucket,
              "object" => live_obj
            }
          }

          {:ok, {Jason.encode!(manifest), 1}}
        else
          {:ok, nil}
        end
      end

      opts = [
        manifest_bucket: manifest_bucket,
        payload_bucket: payload_bucket,
        kv_max_bytes: 4_096,
        object_max_bytes: cap,
        connect_fun: fn -> {:ok, :fake} end,
        request_fun: request_fun,
        kv_get: kv_get
      ]

      # Pass 1: GC does not drop bytes below cap -> holds without poisoning memoization.
      assert :ok = SnapshotPublisher.ensure_buckets(opts)
      assert Agent.get(state, & &1.obj_max_bytes) == -1
      refute Enum.any?(Agent.get(state, & &1.events), &match?({:update, _}, &1))

      # Pass 2: GC frees orphans -> retries cap and updates max_bytes to cap.
      Agent.update(state, &%{&1 | gc_enabled?: true, events: []})
      assert :ok = SnapshotPublisher.ensure_buckets(opts)
      assert Agent.get(state, & &1.obj_max_bytes) == cap
      assert Enum.reverse(Agent.get(state, & &1.events)) == [{:purge, orphan_c}, {:update, cap}]
    end

    test "SnapshotSyncWorker guards periodic :sync by coordinator and GCs on startup, object_store publish, 10th cycle, and same-digest CAS conflict" do
      parent = self()
      {:ok, coord} = Agent.start_link(fn -> false end)
      {:ok, mode} = Agent.start_link(fn -> :idle end)
      {:ok, kv} = Agent.start_link(fn -> %{} end)

      large_payload = :binary.copy("x", SnapshotPublisher.inline_threshold_bytes() + 1)
      large_sha = SnapshotPublisher.sha256_hex(large_payload)

      {:ok, worker} =
        SnapshotSyncWorker.start_link(
          name: nil,
          sync_on_boot: false,
          interval_ms: 0,
          coordinator_fun: fn -> Agent.get(coord, & &1) end,
          ensure_buckets_fun: fn -> :ok end,
          gc_fun: fn ->
            send(parent, :gc)
            {:ok, %{purged_subjects: 0, purged_messages: 0}}
          end,
          fetch_manifest_fun: fn name ->
            {:ok, Agent.get(kv, &Map.get(&1, name))}
          end,
          publish_opts: [
            kv_put: fn _b, _k, _v -> :ok end,
            object_put: fn _b, _o, _v -> :ok end,
            kv_put_cas: fn _b, name, json, expected ->
              manifest = Jason.decode!(json)
              curr_mode = Agent.get(mode, & &1)

              if curr_mode == :conflict_same_digest and name == "network_tries" do
                Agent.update(mode, fn _ -> :publish_obj end)

                Agent.update(kv, fn m ->
                  Map.put(m, name, %{
                    version: manifest["version"],
                    sha256: large_sha,
                    revision: expected + 1,
                    manifest: manifest
                  })
                end)

                {:error, {:cas_conflict, :race}}
              else
                rev = expected + 1

                Agent.update(kv, fn m ->
                  Map.put(m, name, %{
                    version: manifest["version"],
                    sha256: manifest["sha256"],
                    revision: rev,
                    manifest: manifest
                  })
                end)

                {:ok, rev}
              end
            end
          ],
          loader_fun: fn ->
            send(parent, :loaded)

            case Agent.get(mode, & &1) do
              :idle ->
                {:ok, %{results: %{}, settings: nil}}

              :publish_obj ->
                {:ok, %{results: %{"network_tries" => {:ok, large_payload}}, settings: nil}}

              :conflict_same_digest ->
                {:ok, %{results: %{"network_tries" => {:ok, large_payload}}, settings: nil}}
            end
          end
        )

      # Non-coordinator skips periodic :sync.
      send(worker, :sync)
      refute_receive :loaded, 50
      refute_receive :gc, 50

      # Coordinator runs periodic :sync (cycle 1 -> startup GC).
      Agent.update(coord, fn _ -> true end)
      send(worker, :sync)
      assert_receive :loaded
      assert_receive :gc

      # Cycles 2..9 idle -> no GC.
      for _ <- 2..9 do
        assert {:ok, _} = SnapshotSyncWorker.sync(worker)
        assert_receive :loaded
        refute_receive :gc, 10
      end

      # Cycle 10 -> periodic GC.
      assert {:ok, _} = SnapshotSyncWorker.sync(worker)
      assert_receive :loaded
      assert_receive :gc

      # Publishing an object_store snapshot triggers GC.
      Agent.update(mode, fn _ -> :publish_obj end)
      assert {:ok, %{published: ["network_tries"]}} = SnapshotSyncWorker.sync(worker)
      assert_receive :loaded
      assert_receive :gc

      # Same-digest CAS conflict on object_store still triggers GC.
      Agent.update(kv, fn _ -> %{} end)
      Agent.update(mode, fn _ -> :conflict_same_digest end)
      assert {:ok, %{published: []}} = SnapshotSyncWorker.sync(worker)
      assert_receive :gc
    end

    test "EnrichmentLoaders.load_network_tries caches geo for TTL and produces deterministic JSON" do
      {:ok, db} =
        Agent.start_link(fn ->
          %{
            geo_calls: 0,
            provider_rows: [
              %{"cidr" => "203.0.113.0/24", "provider" => "beta"},
              %{"cidr" => "198.51.100.0/24", "provider" => "alpha"}
            ],
            tag_rows: [
              %{"cidr" => "192.0.2.0/24", "tags" => ["z", "a"], "source" => "manual"},
              %{"cidr" => "192.0.2.128/25", "tags" => ["b"], "source" => "manual"}
            ],
            geo_rows: [
              %{
                "ip" => "203.0.113.9",
                "country_iso2" => "CA",
                "region" => "ON",
                "city" => "Ottawa",
                "asn" => 64_500,
                "latitude" => 45.0,
                "longitude" => -75.0
              },
              %{
                "ip" => "198.51.100.1",
                "country_iso2" => "US",
                "region" => "CA",
                "city" => "Example",
                "asn" => 64_496,
                "latitude" => 37.0,
                "longitude" => -122.0
              }
            ]
          }
        end)

      query_maps = fn _q, sql, _params ->
        s = Agent.get(db, & &1)

        cond do
          sql =~ "FROM platform.netflow_provider_dataset_snapshots" ->
            {:ok,
             [
               %{
                 "id" => "00000000-0000-0000-0000-000000000001",
                 "source_sha256" => "s1",
                 "record_count" => 2,
                 "promoted_at" => ~U[2026-01-01 00:00:00Z]
               }
             ]}

          sql =~ "FROM platform.netflow_provider_cidrs" ->
            {:ok, s.provider_rows}

          sql =~ "FROM platform.prefix_tags" ->
            {:ok, s.tag_rows}

          sql =~ "FROM platform.ip_geo_enrichment_cache" ->
            Agent.update(db, &%{&1 | geo_calls: &1.geo_calls + 1})
            {:ok, s.geo_rows}
        end
      end

      noop_q = fn _, _ -> {:ok, %{}} end

      # Call 1 at t=0: queries geo.
      {{:ok, bin1}, cache} =
        EnrichmentLoaders.load_network_tries(query_maps, noop_q, %{},
          now_ms: 0,
          geo_cache_ttl_ms: 60_000
        )

      assert Agent.get(db, & &1.geo_calls) == 1

      # Reverse all rows and call 2 at t=30_000 (within TTL): skips geo query, identical bytes.
      Agent.update(db, fn s ->
        %{
          s
          | provider_rows: Enum.reverse(s.provider_rows),
            tag_rows:
              Enum.reverse(
                Enum.map(s.tag_rows, &Map.update!(&1, "tags", fn t -> Enum.reverse(t) end))
              ),
            geo_rows: Enum.reverse(s.geo_rows)
        }
      end)

      {{:ok, bin2}, cache} =
        EnrichmentLoaders.load_network_tries(query_maps, noop_q, cache,
          now_ms: 30_000,
          geo_cache_ttl_ms: 60_000
        )

      assert Agent.get(db, & &1.geo_calls) == 1
      assert SnapshotPublisher.sha256_hex(bin1) == SnapshotPublisher.sha256_hex(bin2)

      # Call 3 at t=60_000 (TTL expired): re-queries geo, still byte-identical due to deterministic sorting.
      {{:ok, bin3}, _cache} =
        EnrichmentLoaders.load_network_tries(query_maps, noop_q, cache,
          now_ms: 60_000,
          geo_cache_ttl_ms: 60_000
        )

      assert Agent.get(db, & &1.geo_calls) == 2
      assert bin3 == bin1
    end
  end

  defp decode_ok({:ok, bin}), do: Jason.decode!(bin)

  defp fake_snapshot_query(sql, jdm) do
    cond do
      sql =~ "FROM platform.addon_assignments" ->
        {:ok, %{rows: [["events.otlp", "logs.collector.only.example"]]}}

      sql =~ "FROM platform.stateful_alert_rules" ->
        {:ok,
         %{
           columns:
             ~w(rule_id name enabled priority signal match group_by event alert rule_revision),
           rows: [
             [
               "sr-1",
               "Link Flap",
               true,
               50,
               "event",
               %{"severity_id" => 4},
               ["device_uid"],
               %{"type" => "alert"},
               %{"enabled" => true},
               100
             ]
           ]
         }}

      sql =~ "FROM platform.event_rules" ->
        {:ok,
         %{
           columns: ~w(rule_id name enabled priority match event rule_revision),
           rows: [
             [
               "pr-1",
               "Denied Log",
               true,
               10,
               %{"body_contains" => "denied"},
               %{"severity_id" => 4},
               55
             ]
           ]
         }}

      sql =~ "FROM platform.zen_rules" ->
        {:ok,
         %{
           columns: ~w(stream_name subject name compiled_jdm jdm_definition),
           rows: [["LOGS", "logs.syslog", "syslog-norm", jdm, nil]]
         }}

      sql =~ "FROM platform.device_identifiers" ->
        {:ok,
         %{columns: ~w(partition ref uid priority), rows: [["default", "demo:a", "dev-1", 1]]}}

      sql =~ "FROM platform.device_alias_states" ->
        {:ok,
         %{
           columns: ~w(partition ip device_uid deleted_at),
           rows: [
             ["default", "192.0.2.10", "dev-1", nil],
             ["default", "192.0.2.11", "gone", ~U[2026-01-01 00:00:00Z]],
             ["default", "not-an-ip", "dev-bad", nil]
           ]
         }}

      sql =~ "FROM platform.ocsf_agents" ->
        {:ok,
         %{
           columns: ~w(agent_id device_uid deleted_at),
           rows: [["agent-1", "dev-1", nil], ["agent-2", "gone", ~U[2026-01-01 00:00:00Z]]]
         }}

      sql =~ "FROM platform.discovered_interfaces" ->
        {:ok,
         %{
           columns: ~w(device_uid if_index if_name if_descr if_alias speed_bps mac),
           rows: [["dev-1", 7, "eth0", "uplink", nil, 1_000_000_000, "00:00:5E:00:53:01"]]
         }}

      sql =~ "FROM platform.plugin_assignments" ->
        {:ok,
         %{
           columns: ~w(assignment_id agent_id device_uid plugin_name deleted_at),
           rows: [
             ["pa-1", "agent-1", "dev-1", "snmp", nil],
             ["pa-2", "agent-2", "gone", "snmp", ~U[2026-01-01 00:00:00Z]]
           ]
         }}

      sql =~ "FROM platform.netflow_oui_dataset_snapshots" ->
        assert sql =~ "is_active = TRUE"

        {:ok,
         %{
           columns: ~w(id source_sha256 record_count promoted_at),
           rows: [
             ["00000000-0000-0000-0000-000000000001", "sha-oui", 1, ~U[2026-01-01 00:00:00Z]]
           ]
         }}

      sql =~ "FROM platform.netflow_oui_prefixes" ->
        {:ok, %{columns: ~w(oui_prefix_hex organization), rows: [["00:00:5E", "IANA Example"]]}}

      sql =~ "FROM platform.netflow_provider_dataset_snapshots" ->
        assert sql =~ "is_active = TRUE"

        {:ok,
         %{
           columns: ~w(id source_sha256 record_count promoted_at),
           rows: [
             [
               "00000000-0000-0000-0000-000000000002",
               "sha-provider",
               1,
               ~U[2026-01-01 00:00:00Z]
             ]
           ]
         }}

      sql =~ "FROM platform.netflow_provider_cidrs" ->
        {:ok, %{columns: ~w(cidr provider), rows: [["203.0.113.0/24", "example-cloud"]]}}

      sql =~ "FROM platform.prefix_tags" ->
        assert sql =~ "is_active = TRUE"
        {:ok, %{columns: ~w(cidr tags), rows: [["192.0.2.0/24", ["role:edge"]]]}}

      sql =~ "FROM platform.ip_geo_enrichment_cache" ->
        {:ok,
         %{
           columns: ~w(ip country_iso2 region city asn latitude longitude),
           rows: [["198.51.100.5", "US", "CA", "Example", 64_496, 37.0, -122.0]]
         }}

      sql =~ "FROM platform.camera_sources" ->
        {:ok,
         %{
           columns: ~w(client_id device_uid partition topic_prefix),
           rows: [["cam-01", "dev-cam-1", "default", "axis/cam-01"]]
         }}

      sql =~ "FROM platform.partitions" ->
        {:ok, %{columns: ~w(scope_id slug), rows: [["scope-1", "example"]]}}

      sql =~ "FROM platform.edge_authority_history" ->
        {:ok,
         %{
           columns: ~w(revocation_id agent_id partition spool_id start_ns end_ns reason),
           rows: [["rev-1", "agent-1", "example", "scope-1", 10, 20, "certificate_revoked"]]
         }}

      sql =~ "FROM platform.anomaly_detection_configs" ->
        {:ok,
         %{
           columns:
             ~w(n_sigma window_size min_samples confirm_slots metric_class_overrides metric_denylist emission),
           rows: [
             [
               3.5,
               300,
               30,
               5,
               %{
                 "interface" => %{"drift_mode" => "deseasonalized_only"},
                 "disk" => %{"drift_mode" => false}
               },
               ["cpu.frequency_hz"],
               %{"cooldown_secs" => 300, "budget_per_tick" => 100}
             ]
           ]
         }}

      true ->
        {:error, {:unexpected_sql, sql}}
    end
  end
end
