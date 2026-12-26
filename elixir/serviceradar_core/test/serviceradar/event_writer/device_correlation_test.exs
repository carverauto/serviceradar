defmodule ServiceRadar.EventWriter.DeviceCorrelationTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.DeviceCorrelation
  alias ServiceRadar.EventWriter.DeviceCorrelationCache
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
  alias ServiceRadar.EventWriter.Processors.FalcoEvents
  alias ServiceRadar.EventWriter.Processors.TrivyReports
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Ingestion.RuntimeMetrics
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    unique = System.unique_integer([:positive])
    actor = SystemActor.system(:event_writer_device_correlation_test)
    partition = "device-correlation-test-#{unique}"
    device = create_device!(actor, "sr:security-correlation-device-#{unique}")
    agent_id = "agent-security-correlation-#{unique}"
    create_agent!(actor, agent_id, device.uid)

    %{actor: actor, partition: partition, device: device, agent_id: agent_id, unique: unique}
  end

  test "resolves pod UID through workload identity to the reporting agent device", %{
    partition: partition,
    device: device,
    agent_id: agent_id,
    unique: unique
  } do
    pod_uid = "pod-uid-#{unique}"

    insert_workload_identity!(partition,
      agent_id: agent_id,
      container_id: "container-#{unique}",
      pod_uid: pod_uid,
      pod_namespace: "demo",
      pod_name: "api-#{unique}"
    )

    assert DeviceCorrelation.resolve(%{partition: partition, pod_uid: pod_uid}) == device.uid
  end

  test "resolves hostname and non-canonical device_uid via keyset-paginated Device.read", %{
    actor: actor,
    unique: unique
  } do
    hostname = "pve-correlation-#{unique}.local"
    now = DateTime.utc_now()

    device =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "sr:pve-correlation-#{unique}",
          hostname: hostname,
          type_id: 0,
          is_available: true,
          first_seen_time: now,
          last_seen_time: now
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    DeviceCorrelationCache.clear()

    assert DeviceCorrelation.resolve(%{hostname: hostname}) == device.uid

    DeviceCorrelationCache.clear()

    assert DeviceCorrelation.resolve(%{device_uid: hostname}) == device.uid
  end

  test "leaves ambiguous same-named devices unattributed, emits ambiguous_name, and caches the miss",
       %{actor: actor, unique: unique} do
    partition = "ambiguous-part-#{unique}"
    hostname = "ambiguous-#{unique}.example.com"
    shared_name = "shared-name-#{unique}.example.com"
    parent = self()
    handler_id = "device-correlation-ambiguous-#{unique}"

    create_device!(actor, "sr:ambiguous-a-#{unique}",
      partition: partition,
      hostname: hostname,
      name: "distinct-a-#{unique}"
    )

    create_device!(actor, "sr:ambiguous-b-#{unique}",
      partition: partition,
      hostname: hostname,
      name: "distinct-b-#{unique}"
    )

    create_device!(actor, "sr:shared-name-a-#{unique}",
      partition: partition,
      hostname: "uniq-host-a-#{unique}.example.com",
      name: shared_name
    )

    create_device!(actor, "sr:shared-name-b-#{unique}",
      partition: partition,
      hostname: "uniq-host-b-#{unique}.example.com",
      name: shared_name
    )

    :telemetry.attach(
      handler_id,
      [:serviceradar, :event_writer, :device_correlation, :cache],
      fn _event, _measurements, metadata, _config ->
        if self() == parent do
          send(parent, {:device_correlation_cache, metadata})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    host_candidate = %{partition: partition, hostname: hostname}
    assert DeviceCorrelation.resolve(host_candidate) == nil
    assert_receive {:device_correlation_cache, %{result: :ambiguous_name}}, 500

    assert DeviceCorrelationCache.lookup(DeviceCorrelationCache.cache_key(host_candidate)) ==
             :negative

    name_candidate = %{partition: partition, name: shared_name}
    assert DeviceCorrelation.resolve(name_candidate) == nil
    assert_receive {:device_correlation_cache, %{result: :ambiguous_name}}, 500

    assert DeviceCorrelationCache.lookup(DeviceCorrelationCache.cache_key(name_candidate)) ==
             :negative
  end

  test "scopes name lookup to partition and prefers ip match over ambiguous name", %{
    actor: actor,
    unique: unique
  } do
    partition_a = "scoped-a-#{unique}"
    partition_b = "scoped-b-#{unique}"
    hostname = "scoped-#{unique}.example.com"
    ip = "192.0.2.#{rem(unique, 200) + 1}"
    parent = self()
    handler_id = "device-correlation-scoped-#{unique}"

    dev_a =
      create_device!(actor, "sr:scoped-a-#{unique}",
        partition: partition_a,
        hostname: hostname,
        ip: ip
      )

    create_device!(actor, "sr:scoped-b-#{unique}",
      partition: partition_b,
      hostname: hostname
    )

    assert DeviceCorrelation.resolve(%{partition: partition_a, hostname: hostname}) == dev_a.uid
    assert DeviceCorrelation.resolve(%{hostname: hostname}) == nil

    create_device!(actor, "sr:scoped-a-dup-#{unique}",
      partition: partition_a,
      hostname: hostname
    )

    :telemetry.attach(
      handler_id,
      [:serviceradar, :event_writer, :device_correlation, :cache],
      fn _event, _measurements, metadata, _config ->
        if self() == parent do
          send(parent, {:device_correlation_cache, metadata})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert DeviceCorrelation.resolve(%{partition: partition_a, ip: ip, hostname: hostname}) ==
             dev_a.uid

    refute_receive {:device_correlation_cache, %{result: :ambiguous_name}}, 50
  end

  test "Falco and Trivy do not synthesize or correlate through agent-<hostname> without agent_id",
       %{actor: actor, unique: unique} do
    node_name = "no-inferred-#{unique}.example.com"
    device = create_device!(actor, "sr:no-inferred-device-#{unique}")
    create_agent!(actor, "agent-#{node_name}", device.uid)

    falco_row =
      FalcoEvents.parse_message(%{
        data:
          Jason.encode!(%{
            "output" => "Falco event without agent id",
            "priority" => "Warning",
            "rule" => "No Inferred Agent Rule",
            "time" => "2026-03-03T05:56:49.684779242Z",
            "hostname" => node_name,
            "output_fields" => %{"k8s.node.name" => node_name}
          }),
        metadata: %{subject: "falco.logs"}
      })

    assert falco_row.metadata["service_radar"]["agent_id"] == nil
    assert falco_row.metadata["service_radar"]["device_uid"] == nil

    trivy_row =
      TrivyReports.parse_message(%{
        data:
          Jason.encode!(%{
            "event_id" => "trivy-no-inferred-#{unique}",
            "report_kind" => "VulnerabilityReport",
            "cluster_id" => "cluster-example",
            "namespace" => "app-example",
            "name" => "trivy-report-#{unique}",
            "uid" => "trivy-uid-#{unique}",
            "observed_at" => "2026-03-03T18:40:00Z",
            "summary" => %{"highCount" => 1},
            "correlation" => %{
              "resource_kind" => "Pod",
              "resource_name" => "app-#{unique}",
              "resource_namespace" => "app-example",
              "node_name" => node_name
            },
            "report" => %{
              "report" => %{
                "scanner" => %{"name" => "Trivy", "version" => "0.60.0"},
                "summary" => %{"highCount" => 1}
              }
            }
          }),
        metadata: %{subject: "trivy.report.vulnerability"}
      })

    assert trivy_row.metadata["service_radar"]["agent_id"] == nil
    assert trivy_row.metadata["service_radar"]["device_uid"] == nil
  end

  test "resolves canonical device UID inline inside an active Repo.transaction without timing out",
       %{device: device, unique: unique} do
    DeviceCorrelationCache.clear()
    parent = self()
    handler_id = "device-correlation-in-tx-#{unique}"

    :telemetry.attach(
      handler_id,
      [:serviceradar, :event_writer, :device_correlation, :lookup_timeout],
      fn _event, _measurements, metadata, _config ->
        if self() == parent do
          send(parent, {:device_correlation_timeout, metadata})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    candidate = %{device_uid: device.uid}

    assert {:ok, resolved} =
             Repo.transaction(fn ->
               assert Repo.in_transaction?()
               DeviceCorrelation.resolve(candidate)
             end)

    assert resolved == device.uid
    refute_receive {:device_correlation_timeout, _}, 100
  end

  test "Trivy finding normalization uses workload identity when no agent id is present", %{
    partition: partition,
    device: device,
    agent_id: agent_id,
    unique: unique
  } do
    pod_uid = "trivy-pod-uid-#{unique}"
    pod_name = "trivy-api-#{unique}"

    insert_workload_identity!(partition,
      agent_id: agent_id,
      container_id: "trivy-container-#{unique}",
      pod_uid: pod_uid,
      pod_namespace: "demo",
      pod_name: pod_name
    )

    row =
      TrivyReports.parse_message(%{
        data:
          Jason.encode!(%{
            "event_id" => "trivy-event-#{unique}",
            "report_kind" => "VulnerabilityReport",
            "cluster_id" => "demo-cluster",
            "namespace" => "demo",
            "name" => "trivy-report-#{unique}",
            "uid" => "trivy-report-uid-#{unique}",
            "observed_at" => "2026-03-03T18:40:00Z",
            "summary" => %{"highCount" => 1},
            "correlation" => %{
              "partition" => partition,
              "resource_kind" => "Pod",
              "resource_name" => pod_name,
              "resource_namespace" => "demo",
              "pod_name" => pod_name,
              "pod_namespace" => "demo",
              "pod_uid" => pod_uid
            },
            "report" => %{
              "report" => %{
                "scanner" => %{"name" => "Trivy", "version" => "0.60.0"},
                "summary" => %{"highCount" => 1}
              }
            }
          }),
        metadata: %{subject: "trivy.report.vulnerability"}
      })

    assert row.metadata["service_radar"]["device_uid"] == device.uid
    assert row.metadata["service_radar"]["pod_uid"] == pod_uid
    assert row.device[:uid] == device.uid
  end

  test "Falco finding normalization uses workload identity by namespace and pod name", %{
    partition: partition,
    device: device,
    agent_id: agent_id,
    unique: unique
  } do
    pod_name = "falco-api-#{unique}"

    insert_workload_identity!(partition,
      agent_id: agent_id,
      container_id: "falco-container-#{unique}",
      pod_namespace: "demo",
      pod_name: pod_name
    )

    row =
      FalcoEvents.parse_message(%{
        data:
          Jason.encode!(%{
            "output" => "Falco event from workload identity",
            "priority" => "Warning",
            "rule" => "Workload Identity Correlation",
            "time" => "2026-03-03T05:56:49.684779242Z",
            "output_fields" => %{
              "container.id" => "falco-container-#{unique}",
              "k8s.ns.name" => "demo",
              "k8s.pod.name" => pod_name,
              "service_radar.partition" => partition
            }
          }),
        metadata: %{subject: "falco.logs"}
      })

    assert row.metadata["service_radar"]["device_uid"] == device.uid
    assert row.device[:uid] == device.uid
  end

  for {input, operation} <- [
        agent_id: :agent_get_by_uid,
        device_uid: :follow_canonical_device_id,
        hostname: :follow_canonical_device_id,
        name: :follow_canonical_device_id
      ] do
    test "#{input} timeout names caller, logs one warning and counter, skips cache, and fails open",
         %{
           partition: partition,
           device: device,
           agent_id: agent_id,
           unique: unique
         } do
      if !Process.whereis(RuntimeMetrics) do
        start_supervised!(
          {RuntimeMetrics, interval_ms: 60_000, publish_opts: [request: fn _, _, _ -> :ok end]}
        )
      end

      DeviceCorrelationCache.clear()
      parent = self()
      handler_id = "device-correlation-timeout-#{unique}"

      :telemetry.attach(
        handler_id,
        [:serviceradar, :event_writer, :device_correlation, :lookup_timeout],
        fn _event, _measurements, metadata, _config ->
          send(parent, {:device_correlation_timeout, metadata})
        end,
        nil
      )

      on_exit(fn ->
        assert {:ok, []} = database_calls(fn -> :telemetry.detach(handler_id) end)

        refute Enum.any?(
                 :telemetry.list_handlers([
                   :serviceradar,
                   :event_writer,
                   :device_correlation,
                   :lookup_timeout
                 ]),
                 &(&1.id == handler_id)
               )
      end)

      candidate = %{
        partition: partition,
        agent_id: agent_id,
        pod_uid: "timeout-pod-#{unique}",
        ip: "192.0.2.44",
        hostname: "security-host-#{unique}.local"
      }

      operation = unquote(operation)

      candidate =
        case unquote(input) do
          :agent_id -> candidate
          key -> %{key => device.uid}
        end

      holder =
        Task.async(fn ->
          Repo.checkout(fn ->
            send(parent, :sandbox_checked_out)

            receive do
              :release_sandbox -> :ok
            after
              10_000 -> :ok
            end
          end)
        end)

      assert_receive :sandbox_checked_out, 1_000
      before_timeouts = other_results_timeout_counter()

      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          assert {nil, [_first_query]} =
                   database_calls(fn -> DeviceCorrelation.resolve(candidate) end)
        end)

      send(holder.pid, :release_sandbox)
      assert :ok = Task.await(holder, 5_000)

      assert_receive {:device_correlation_timeout,
                      %{
                        caller: {DeviceCorrelation, ^operation},
                        operation: ^operation
                      }},
                     1_000

      refute_receive {:device_correlation_timeout, _}, 100
      assert other_results_timeout_counter() == before_timeouts + 1

      assert length(
               String.split(
                 log,
                 "Device correlation lookup timed out ({ServiceRadar.EventWriter.DeviceCorrelation, :#{operation}})"
               )
             ) == 2

      assert DeviceCorrelationCache.lookup(DeviceCorrelationCache.cache_key(candidate)) == :miss

      # Timed-out resolution must not be negative-cached; once the DB connection
      # is available again, the same candidate resolves to the canonical device.
      assert DeviceCorrelation.resolve(candidate) == device.uid
    end
  end

  describe "merge-aware SNMP and canonical resolution (tasks 7.6 and 7.8)" do
    test "SNMP anomaly resolves to survivor after merge when survivor holds the target IP", %{
      actor: actor,
      partition: partition,
      unique: unique
    } do
      target_ip = "192.0.2.#{rem(unique, 200) + 1}"
      if_index = 10 + rem(unique, 100)
      metric_name = "ifHCInOctets"

      source =
        create_device!(actor, "sr:snmp-merge-a-#{unique}",
          partition: partition,
          ip: target_ip,
          hostname: "edge-a-#{unique}.example.com"
        )

      survivor =
        create_device!(actor, "sr:snmp-merge-b-#{unique}",
          partition: partition,
          hostname: "edge-b-#{unique}.example.com"
        )

      insert_snmp_metric!(source.uid,
        partition: partition,
        target_device_ip: target_ip,
        metric_name: metric_name,
        if_index: if_index,
        agent_id: "agent-snmp-#{unique}"
      )

      assert :ok =
               IdentityReconciler.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_test_merge"
               )

      DeviceCorrelationCache.clear()

      assert DeviceCorrelation.resolve_snmp_interface_metric(%{
               device_uid: "agent-snmp-#{unique}",
               target_device_ip: target_ip,
               partition: partition,
               metric_name: metric_name,
               if_index: if_index
             }) == survivor.uid

      payload = %{
        "event_id" => "snmp-merge-case-a-#{unique}",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "time" => 1_812_456_000_000,
        "severity_id" => 4,
        "device_uid" => "agent-snmp-#{unique}",
        "agent_id" => "agent-snmp-#{unique}",
        "partition" => partition,
        "target_device_ip" => target_ip,
        "anomaly" => %{
          "series_key" => "snmp:#{target_ip}:#{if_index}",
          "metric_class" => "snmp.interface",
          "metric_name" => metric_name,
          "if_index" => if_index,
          "state" => "anomaly_open",
          "target_device_ip" => target_ip,
          "partition" => partition
        }
      }

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(payload),
          metadata: %{
            subject: "signals.analytics.predictions.snmp.#{unique}.#{if_index}",
            received_at: DateTime.utc_now()
          }
        })

      assert row
      assert row.device["uid"] == survivor.uid
      assert row.metadata["service_radar"]["device_uid"] == survivor.uid
    end

    test "SNMP metric tuple resolves to live survivor after merge when survivor has a different IP",
         %{actor: actor, partition: partition, unique: unique} do
      ip_a = "192.0.2.#{rem(unique, 200) + 1}"
      ip_b = "198.51.100.#{rem(unique, 200) + 1}"
      if_index = 20 + rem(unique, 100)
      metric_name = "ifHCOutOctets"

      source =
        create_device!(actor, "sr:snmp-diff-a-#{unique}",
          partition: partition,
          ip: ip_a,
          hostname: "router-a-#{unique}.example.com"
        )

      survivor =
        create_device!(actor, "sr:snmp-diff-b-#{unique}",
          partition: partition,
          ip: ip_b,
          hostname: "router-b-#{unique}.example.com"
        )

      insert_snmp_metric!(source.uid,
        partition: partition,
        target_device_ip: ip_a,
        metric_name: metric_name,
        if_index: if_index,
        agent_id: "agent-diff-#{unique}"
      )

      assert :ok =
               IdentityReconciler.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_test_merge"
               )

      DeviceCorrelationCache.clear()

      assert DeviceCorrelation.resolve_snmp_interface_metric(%{
               device_uid: source.uid,
               target_device_ip: ip_a,
               partition: partition,
               metric_name: metric_name,
               if_index: if_index
             }) == survivor.uid

      assert DeviceCorrelation.resolve_snmp_interface_metric(%{
               device_uid: survivor.uid,
               partition: partition,
               metric_name: metric_name,
               if_index: if_index
             }) == survivor.uid
    end

    test "SNMP metric lookup returns nil for an operator-deleted non-merged device", %{
      actor: actor,
      partition: partition,
      unique: unique
    } do
      target_ip = "198.51.100.#{rem(unique, 200) + 1}"
      if_index = 30 + rem(unique, 100)

      deleted =
        create_device!(actor, "sr:snmp-deleted-#{unique}",
          partition: partition,
          ip: target_ip,
          hostname: "deleted-#{unique}.example.com"
        )

      insert_snmp_metric!(deleted.uid,
        partition: partition,
        target_device_ip: target_ip,
        metric_name: "ifHCInOctets",
        if_index: if_index,
        agent_id: "agent-deleted-#{unique}"
      )

      {:ok, _} = Device.soft_delete(deleted, "ui_delete", "test-operator", actor: actor)
      DeviceCorrelationCache.clear()

      assert DeviceCorrelation.resolve_snmp_interface_metric(%{
               device_uid: deleted.uid,
               target_device_ip: target_ip,
               partition: partition,
               metric_name: "ifHCInOctets",
               if_index: if_index
             }) == nil
    end

    test "agent and workload correlation redirect merged tombstones and drop operator-deleted tombstones",
         %{actor: actor, partition: partition, unique: unique} do
      source = create_device!(actor, "sr:agent-merge-a-#{unique}", partition: partition)
      survivor = create_device!(actor, "sr:agent-merge-b-#{unique}", partition: partition)

      assert :ok =
               IdentityReconciler.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_test_merge"
               )

      # Simulate an agent whose device_uid remained on the merged tombstone
      # (for example after an anchor conflict blocked reassignment).
      stale_agent_id = "agent-stale-merged-#{unique}"
      stale_pod_uid = "pod-stale-merged-#{unique}"
      create_agent!(actor, stale_agent_id, source.uid)

      insert_workload_identity!(partition,
        agent_id: stale_agent_id,
        container_id: "container-stale-merged-#{unique}",
        pod_uid: stale_pod_uid,
        pod_namespace: "demo",
        pod_name: "stale-api-#{unique}"
      )

      deleted = create_device!(actor, "sr:agent-deleted-#{unique}", partition: partition)
      deleted_agent_id = "agent-op-deleted-#{unique}"
      deleted_pod_uid = "pod-op-deleted-#{unique}"
      create_agent!(actor, deleted_agent_id, deleted.uid)

      insert_workload_identity!(partition,
        agent_id: deleted_agent_id,
        container_id: "container-op-deleted-#{unique}",
        pod_uid: deleted_pod_uid,
        pod_namespace: "demo",
        pod_name: "deleted-api-#{unique}"
      )

      {:ok, _} = Device.soft_delete(deleted, "ui_delete", "test-operator", actor: actor)
      DeviceCorrelationCache.clear()

      assert DeviceCorrelation.resolve(%{agent_id: stale_agent_id}) == survivor.uid

      assert DeviceCorrelation.resolve(%{partition: partition, pod_uid: stale_pod_uid}) ==
               survivor.uid

      assert DeviceCorrelation.resolve(%{agent_id: deleted_agent_id}) == nil

      assert DeviceCorrelation.resolve(%{partition: partition, pod_uid: deleted_pod_uid}) == nil
    end

    test "merge tombstones source as merged and reassigns identifiers so correlation hits survivor",
         %{actor: actor, partition: partition, unique: unique} do
      ip = "192.0.2.#{rem(unique + 17, 200) + 1}"
      hostname = "precond-source-#{unique}.example.com"
      ident_agent_id = "agent-precond-#{unique}"

      source =
        create_device!(actor, "sr:precond-a-#{unique}",
          partition: partition,
          ip: ip,
          hostname: hostname
        )

      survivor =
        create_device!(actor, "sr:precond-b-#{unique}",
          partition: partition,
          hostname: nil
        )

      DeviceIdentifier
      |> Ash.Changeset.for_create(:upsert, %{
        device_id: source.uid,
        identifier_type: :agent_id,
        identifier_value: ident_agent_id,
        partition: partition,
        confidence: :strong,
        source: "test"
      })
      |> Ash.create!(actor: actor)

      assert :ok =
               IdentityReconciler.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_test_merge"
               )

      {:ok, reloaded_source} = Device.get_by_uid(source.uid, true, actor: actor)
      assert %DateTime{} = reloaded_source.deleted_at
      assert reloaded_source.deleted_reason == "merged"

      {:ok, [reassigned_ident]} =
        DeviceIdentifier
        |> Ash.Query.filter(identifier_type == :agent_id and identifier_value == ^ident_agent_id)
        |> Ash.read(actor: actor)

      assert reassigned_ident.device_id == survivor.uid

      DeviceCorrelationCache.clear()

      assert DeviceCorrelation.resolve(%{partition: partition, ip: ip}) == survivor.uid

      assert DeviceCorrelation.resolve(%{partition: partition, hostname: hostname}) ==
               survivor.uid
    end

    test "explicit operator-deleted sr: UID stops instead of falling through to target-IP hourly row",
         %{actor: actor, partition: partition, unique: unique} do
      target_ip = "198.51.100.#{rem(unique + 23, 200) + 1}"
      if_index = 40 + rem(unique, 100)
      metric_name = "ifHCInOctets"

      deleted =
        create_device!(actor, "sr:snmp-explicit-deleted-#{unique}",
          partition: partition,
          ip: target_ip,
          hostname: "explicit-deleted-#{unique}.example.com"
        )

      other_live =
        create_device!(actor, "sr:snmp-other-live-#{unique}",
          partition: partition,
          hostname: "other-live-#{unique}.example.com"
        )

      insert_snmp_metric!(other_live.uid,
        partition: partition,
        target_device_ip: target_ip,
        metric_name: metric_name,
        if_index: if_index,
        agent_id: "agent-other-live-#{unique}",
        hourly_eligible: true
      )

      {:ok, _} = Device.soft_delete(deleted, "ui_delete", "test-operator", actor: actor)
      DeviceCorrelationCache.clear()

      assert DeviceCorrelation.resolve_snmp_interface_metric(%{
               device_uid: deleted.uid,
               target_device_ip: target_ip,
               partition: partition,
               metric_name: metric_name,
               if_index: if_index
             }) == nil

      # Target-only lookup with no explicit UID or canonical identity still resolves
      # to the live device owning the hourly row.
      assert DeviceCorrelation.resolve_snmp_interface_metric(%{
               target_device_ip: target_ip,
               partition: partition,
               metric_name: metric_name,
               if_index: if_index
             }) == other_live.uid
    end

    test "established canonical hint ignores a newer hourly row owned by an unrelated live device",
         %{actor: actor, partition: partition, unique: unique} do
      target_ip = "192.0.2.#{rem(unique + 31, 200) + 1}"
      if_index = 50 + rem(unique, 100)
      metric_name = "ifHCOutOctets"

      source =
        create_device!(actor, "sr:snmp-hint-a-#{unique}",
          partition: partition,
          ip: target_ip,
          hostname: "hint-source-#{unique}.example.com"
        )

      survivor =
        create_device!(actor, "sr:snmp-hint-b-#{unique}",
          partition: partition,
          hostname: "hint-survivor-#{unique}.example.com"
        )

      unrelated =
        create_device!(actor, "sr:snmp-hint-c-#{unique}",
          partition: partition,
          hostname: "hint-unrelated-#{unique}.example.com"
        )

      insert_snmp_metric!(source.uid,
        partition: partition,
        target_device_ip: target_ip,
        metric_name: metric_name,
        if_index: if_index,
        agent_id: "agent-hint-source-#{unique}",
        hourly_eligible: true,
        offset_seconds: -7_200
      )

      insert_snmp_metric!(unrelated.uid,
        partition: partition,
        target_device_ip: target_ip,
        metric_name: metric_name,
        if_index: if_index,
        agent_id: "agent-hint-unrelated-#{unique}",
        hourly_eligible: true,
        offset_seconds: 0
      )

      assert :ok =
               IdentityReconciler.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_test_merge"
               )

      DeviceCorrelationCache.clear()

      assert DeviceCorrelation.resolve_snmp_interface_metric(%{
               device_uid: "agent-hint-#{unique}",
               target_device_ip: target_ip,
               partition: partition,
               metric_name: metric_name,
               if_index: if_index
             }) == survivor.uid

      # Even when an unrelated live device holds the target IP in the hourly view,
      # an established canonical hint with no matching series does not adopt it.
      empty_live =
        create_device!(actor, "sr:snmp-hint-empty-#{unique}",
          partition: partition,
          hostname: "hint-empty-#{unique}.example.com"
        )

      assert DeviceCorrelation.resolve_snmp_interface_metric(%{
               device_uid: empty_live.uid,
               target_device_ip: target_ip,
               partition: partition,
               metric_name: metric_name,
               if_index: if_index
             }) == nil
    end
  end

  defp database_calls(fun) do
    session = :trace.session_create(__MODULE__, self(), [])

    try do
      for {function, arity} <- [prepare_execute: 4, execute: 4, prepare: 3] do
        assert :trace.function(session, {DBConnection, function, arity}, true, []) == 1
      end

      task =
        Task.async(fn ->
          receive do
            :run -> fun.()
          end
        end)

      :trace.process(session, task.pid, true, [:call, :set_on_spawn])
      send(task.pid, :run)
      result = Task.await(task, 10_000)
      delivered = :trace.delivered(session, :all)

      # The runtime always answers :trace.delivered/2 once every trace message
      # emitted so far has reached this process. Under a loaded async suite that
      # can exceed any fixed window, so wait for the reply itself; the ExUnit
      # per-test timeout still bounds the wait.
      receive do
        {:trace_delivered, :all, ^delivered} -> :ok
      end

      {result, collect_database_calls([])}
    after
      :trace.session_destroy(session)
    end
  end

  defp collect_database_calls(calls) do
    receive do
      {:trace, _pid, :call, {DBConnection, _function, _args} = call} ->
        collect_database_calls([call | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end

  defp other_results_timeout_counter do
    case :ets.lookup(RuntimeMetrics, {:events, :other_results, :timeout}) do
      [{_key, count}] -> count
      [] -> 0
    end
  end

  defp insert_workload_identity!(partition, attrs) do
    Repo.query!(
      """
      INSERT INTO platform.workload_identity_current (
        observed_at,
        inserted_at,
        updated_at,
        partition,
        agent_id,
        gateway_id,
        container_id,
        pod_uid,
        pod_namespace,
        pod_name,
        container_name,
        image,
        runtime_source,
        confidence,
        identity
      )
      VALUES (
        now(),
        now(),
        now(),
        $1,
        $2,
        'gateway-test',
        $3,
        $4,
        $5,
        $6,
        $7,
        'registry.example/app:latest',
        'Containerd',
        'High',
        '{}'::jsonb
      )
      """,
      [
        partition,
        Keyword.fetch!(attrs, :agent_id),
        Keyword.fetch!(attrs, :container_id),
        Keyword.get(attrs, :pod_uid),
        Keyword.get(attrs, :pod_namespace),
        Keyword.get(attrs, :pod_name),
        Keyword.get(attrs, :container_name, "app")
      ]
    )
  end

  defp create_device!(actor, uid, overrides \\ []) do
    now = DateTime.utc_now()

    attrs =
      Map.merge(
        %{
          uid: uid,
          hostname: "#{uid}.local",
          type_id: 0,
          is_available: true,
          first_seen_time: now,
          last_seen_time: now
        },
        Map.new(overrides)
      )

    Device
    |> Ash.Changeset.for_create(:create, attrs, actor: actor)
    |> Ash.create!(actor: actor)
  end

  defp create_agent!(actor, agent_id, device_uid) do
    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: agent_id,
        name: agent_id,
        type_id: 0,
        device_uid: device_uid,
        capabilities: ["trivy", "falco"]
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp insert_snmp_metric!(device_id, opts) do
    metric_name = Keyword.fetch!(opts, :metric_name)
    if_index = Keyword.fetch!(opts, :if_index)
    partition = Keyword.get(opts, :partition, "default")
    target_device_ip = Keyword.get(opts, :target_device_ip)
    agent_id = Keyword.get(opts, :agent_id)
    offset_seconds = Keyword.get(opts, :offset_seconds, 0)

    metadata =
      if Keyword.get(opts, :hourly_eligible, false) do
        %{
          "kind" => "counter",
          "temporality" => "cumulative",
          "is_monotonic" => "true",
          "raw_value" => "42"
        }
      end

    Repo.query!(
      """
      INSERT INTO platform.timeseries_metrics
        ("timestamp", gateway_id, metric_name, metric_type, device_id, value,
         partition, target_device_ip, if_index, series_key, agent_id, metadata)
      VALUES (
        now() + make_interval(secs => $1),
        'test-gateway',
        $2,
        'snmp',
        $3,
        42.0,
        $4,
        $5,
        $6,
        $7,
        $8,
        $9
      )
      """,
      [
        offset_seconds,
        metric_name,
        device_id,
        partition,
        target_device_ip,
        if_index,
        "#{device_id}:#{metric_name}:#{if_index}",
        agent_id,
        metadata
      ]
    )
  end
end
