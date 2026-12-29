defmodule ServiceRadar.EventWriter.DeviceMergeCorrelationTest do
  # The correlation cache is shared by every process on the node.
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.DeviceCorrelationFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.DeviceCorrelation
  alias ServiceRadar.EventWriter.DeviceCorrelationCache
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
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

    test "cached survivor-side SNMP miss is invalidated on merge without clearing the cache", %{
      actor: actor,
      partition: partition,
      unique: unique
    } do
      ip_a = "192.0.2.#{rem(unique + 41, 200) + 1}"
      ip_b = "198.51.100.#{rem(unique + 41, 200) + 1}"
      if_index = 60 + rem(unique, 100)
      metric_name = "ifHCOutOctets"

      source =
        create_device!(actor, "sr:snmp-cache-a-#{unique}",
          partition: partition,
          ip: ip_a,
          hostname: "cache-source-#{unique}.example.com"
        )

      survivor =
        create_device!(actor, "sr:snmp-cache-b-#{unique}",
          partition: partition,
          ip: ip_b,
          hostname: "cache-survivor-#{unique}.example.com"
        )

      insert_snmp_metric!(source.uid,
        partition: partition,
        target_device_ip: ip_a,
        metric_name: metric_name,
        if_index: if_index,
        agent_id: "agent-cache-#{unique}"
      )

      survivor_candidate = %{
        device_uid: survivor.uid,
        partition: partition,
        metric_name: metric_name,
        if_index: if_index
      }

      survivor_key = DeviceCorrelation.snmp_interface_metric_cache_key(survivor_candidate)
      assert survivor_key

      # Prime the negative cache entry on survivor B before the merge.
      assert DeviceCorrelation.resolve_snmp_interface_metric(survivor_candidate) == nil
      assert DeviceCorrelationCache.lookup(survivor_key) == :negative

      assert :ok =
               IdentityReconciler.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_test_merge"
               )

      # Drain the identity-transition notification without clearing the cache.
      _ = :sys.get_state(DeviceCorrelationCache)
      assert DeviceCorrelationCache.lookup(survivor_key) == :miss

      assert DeviceCorrelation.resolve_snmp_interface_metric(survivor_candidate) == survivor.uid
    end
  end

  defp insert_snmp_metric!(device_id, opts) do
    metric_name = Keyword.fetch!(opts, :metric_name)
    if_index = Keyword.fetch!(opts, :if_index)
    partition = Keyword.get(opts, :partition, "default")
    target_device_ip = Keyword.get(opts, :target_device_ip)
    agent_id = Keyword.get(opts, :agent_id)

    Repo.query!(
      """
      INSERT INTO platform.timeseries_metrics
        ("timestamp", gateway_id, metric_name, metric_type, device_id, value,
         partition, target_device_ip, if_index, series_key, agent_id)
      VALUES (now(), 'test-gateway', $1, 'snmp', $2, 42.0, $3, $4, $5, $6, $7)
      """,
      [
        metric_name,
        device_id,
        partition,
        target_device_ip,
        if_index,
        "#{device_id}:#{metric_name}:#{if_index}",
        agent_id
      ]
    )
  end
end
