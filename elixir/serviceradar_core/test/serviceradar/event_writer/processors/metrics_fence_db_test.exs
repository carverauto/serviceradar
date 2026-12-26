defmodule ServiceRadar.EventWriter.Processors.MetricsFenceDbTest do
  @moduledoc """
  Regression coverage for identity fencing on `Metrics.process_batch/1`
  control-plane mutations (`DeviceSNMPFactWriter` and `HostInterfaceWriter`).
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.Processors.Metrics
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSNMPFact
  alias ServiceRadar.Inventory.Identity.MergeEngine
  alias ServiceRadar.Inventory.Interface
  alias Serviceradar.Metric.V1.IngestIdentity
  alias Serviceradar.Metric.V1.Metric
  alias Serviceradar.Metric.V1.MetricBatch
  alias Serviceradar.Metric.V1.MetricPoint
  alias Serviceradar.Metric.V1.MetricResource
  alias Serviceradar.Metric.V1.StringMapEntry

  require Ash.Query

  @moduletag :integration

  @fence_events [
    [:serviceradar, :identity_fence, :observed_fresh],
    [:serviceradar, :identity_fence, :observed_drift],
    [:serviceradar, :identity_fence, :observed_missing],
    [:serviceradar, :identity_fence, :stale],
    [:serviceradar, :identity_fence, :retained],
    [:serviceradar, :identity_fence, :abandoned]
  ]

  setup do
    actor = SystemActor.system(:metrics_fence_db_test)
    handler_id = "metrics-fence-db-test-#{inspect(make_ref())}"
    test_pid = self()

    :ok =
      :telemetry.attach_many(
        handler_id,
        @fence_events,
        fn event, measurements, metadata, _config ->
          send(test_pid, {:fence_telemetry, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler_id)
      Application.delete_env(:serviceradar_core, :identity_fence_test_hooks)
    end)

    %{actor: actor}
  end

  test "healthy batch writes SNMP facts and host interfaces with zero identity_fence telemetry",
       %{actor: actor} do
    snmp_dev = create_device!(actor, "192.0.2.10")
    host_dev = create_device!(actor, "192.0.2.11")
    agent = register_agent!(actor, host_dev.uid)

    messages = [
      snmp_message(snmp_dev.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "router-os-example"),
      host_if_message(agent.uid, 7, "eth0", "00:00:5e:00:53:10")
    ]

    assert {:ok, _count} = Metrics.process_batch(messages)

    assert [%{value: "router-os-example"}] = snmp_facts(snmp_dev.uid, actor)
    assert [%{if_index: 7, if_name: "eth0"}] = interfaces(host_dev.uid, actor)

    refute_receive {:fence_telemetry, _event, _measurements, _metadata}
  end

  test "concurrent merge between pin and write re-resolves canonical survivor for both writers",
       %{actor: actor} do
    source = create_device!(actor, "192.0.2.20")
    survivor = create_device!(actor, "192.0.2.21")
    agent = register_agent!(actor, source.uid)

    once_hook(fn ->
      assert {:ok, _merge} =
               MergeEngine.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_merge"
               )
    end)

    messages = [
      snmp_message(source.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "merged-sysdescr"),
      host_if_message(agent.uid, 9, "eth1", "00:00:5e:00:53:20")
    ]

    assert {:ok, _count} = Metrics.process_batch(messages)

    assert snmp_facts(source.uid, actor) == []
    assert [%{value: "merged-sysdescr"}] = snmp_facts(survivor.uid, actor)

    assert interfaces(source.uid, actor) == []
    assert [%{if_index: 9, if_name: "eth1"}] = interfaces(survivor.uid, actor)

    assert_receive {:fence_telemetry, [:serviceradar, :identity_fence, :stale], %{count: 1},
                    %{pipeline: :metrics_processor, device_id: stale_uid}}

    assert stale_uid == source.uid
  end

  test "non-merge tombstone is withheld without affecting healthy sibling devices",
       %{actor: actor} do
    tombstoned = create_device!(actor, "192.0.2.30")
    healthy = create_device!(actor, "192.0.2.31")

    tombstoned
    |> Ash.Changeset.for_update(:soft_delete, %{deleted_reason: "cleanup"}, actor: actor)
    |> Ash.update!(actor: actor)

    messages = [
      snmp_message(tombstoned.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "should-drop"),
      snmp_message(healthy.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "should-write")
    ]

    assert {:ok, _count} = Metrics.process_batch(messages)

    assert snmp_facts(tombstoned.uid, actor) == []
    assert [%{value: "should-write"}] = snmp_facts(healthy.uid, actor)

    assert_receive {:fence_telemetry, [:serviceradar, :identity_fence, :retained], %{count: 1},
                    %{pipeline: :metrics_processor, device_id: withheld_uid, reason: :tombstoned}}

    assert withheld_uid == tombstoned.uid
  end

  test "pre-resolved merged IP follows canonical survivor on initial batch resolution",
       %{actor: actor} do
    source = create_device!(actor, "192.0.2.35")
    survivor = create_device!(actor, "192.0.2.36")

    assert {:ok, _merge} =
             MergeEngine.merge_devices(source.uid, survivor.uid,
               actor: actor,
               reason: "manual_merge"
             )

    # Ensure only the merged tombstone carries the original IP.
    messages = [
      snmp_message(source.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "pre-merged-ip")
    ]

    assert {:ok, _count} = Metrics.process_batch(messages)

    assert snmp_facts(source.uid, actor) == []
    assert [%{value: "pre-merged-ip"}] = snmp_facts(survivor.uid, actor)
  end

  test "second revision bump abandons the affected device with telemetry without aborting the batch",
       %{actor: actor} do
    device = create_device!(actor, "192.0.2.40")
    healthy = create_device!(actor, "192.0.2.41")

    hook(fn ->
      bump_revision!(device.uid, actor)
    end)

    messages = [
      snmp_message(device.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "storm-drop"),
      snmp_message(healthy.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "healthy-kept")
    ]

    assert {:ok, _count} = Metrics.process_batch(messages)

    assert snmp_facts(device.uid, actor) == []
    assert [%{value: "healthy-kept"}] = snmp_facts(healthy.uid, actor)

    assert_receive {:fence_telemetry, [:serviceradar, :identity_fence, :abandoned], %{count: 1},
                    %{pipeline: :metrics_processor, device_id: abandoned_uid}}

    assert abandoned_uid == device.uid
  end

  test "convergent SNMP retry preserves survivor newer reading and allows source newer reading",
       %{actor: actor} do
    source = create_device!(actor, "192.0.2.50")
    survivor = create_device!(actor, "192.0.2.51")

    t1 = System.os_time(:nanosecond) - 10_000_000_000
    t2 = t1 + 5_000_000_000
    t3 = t2 + 5_000_000_000

    # Merge commits after IP resolution and before pinning, so source is pinned
    # as :merged while survivor is pinned fresh at its post-merge revision.
    once_hook(
      :metrics_processor_before_pin,
      fn ->
        assert {:ok, _merge} =
                 MergeEngine.merge_devices(source.uid, survivor.uid,
                   actor: actor,
                   reason: "manual_merge"
                 )
      end
    )

    older_messages = [
      snmp_message(source.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "older-from-source", t1),
      snmp_message(survivor.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "newer-from-survivor", t2)
    ]

    assert {:ok, _count} = Metrics.process_batch(older_messages)
    assert snmp_facts(source.uid, actor) == []
    assert [%{value: "newer-from-survivor"}] = snmp_facts(survivor.uid, actor)

    # Reset with a second pair where the stale source reading is strictly newer.
    source2 = create_device!(actor, "192.0.2.52")
    survivor2 = create_device!(actor, "192.0.2.53")

    once_hook(
      :metrics_processor_before_pin,
      fn ->
        assert {:ok, _merge} =
                 MergeEngine.merge_devices(source2.uid, survivor2.uid,
                   actor: actor,
                   reason: "manual_merge"
                 )
      end
    )

    newer_messages = [
      snmp_message(source2.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "newest-from-source", t3),
      snmp_message(survivor2.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "older-from-survivor", t2)
    ]

    assert {:ok, _count} = Metrics.process_batch(newer_messages)
    assert snmp_facts(source2.uid, actor) == []
    assert [%{value: "newest-from-source"}] = snmp_facts(survivor2.uid, actor)
  end

  test "convergent SNMP retry persists valid source reading when survivor reading fails validation",
       %{actor: actor} do
    source = create_device!(actor, "192.0.2.54")
    survivor = create_device!(actor, "192.0.2.55")

    t1 = System.os_time(:nanosecond) - 10_000_000_000
    t2 = t1 + 5_000_000_000
    too_long_name = String.duplicate("a", 65)

    once_hook(
      :metrics_processor_before_pin,
      fn ->
        assert {:ok, _merge} =
                 MergeEngine.merge_devices(source.uid, survivor.uid,
                   actor: actor,
                   reason: "manual_merge"
                 )
      end
    )

    messages = [
      snmp_message(source.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "valid-from-source", t1),
      snmp_message(survivor.ip, too_long_name, "1.3.6.1.2.1.1.1.0", "invalid-survivor", t2)
    ]

    assert {:ok, _count} = Metrics.process_batch(messages)
    assert snmp_facts(source.uid, actor) == []
    assert [%{value: "valid-from-source"}] = snmp_facts(survivor.uid, actor)
  end

  test "IP reassignment from live device A to live device B redirects IP-attributed SNMP fact to B",
       %{actor: actor} do
    shared_ip = "192.0.2.60"
    device_a = create_device!(actor, shared_ip)
    device_b = create_device!(actor, "192.0.2.61")

    once_hook(fn ->
      device_a
      |> Ash.Changeset.for_update(:update, %{ip: "192.0.2.62"}, actor: actor)
      |> Ash.update!(actor: actor)

      bump_revision!(device_a.uid, actor)

      device_b
      |> Ash.Changeset.for_update(:update, %{ip: shared_ip}, actor: actor)
      |> Ash.update!(actor: actor)
    end)

    messages = [snmp_message(shared_ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "moved-ip-fact")]

    assert {:ok, _count} = Metrics.process_batch(messages)

    assert snmp_facts(device_a.uid, actor) == []
    assert [%{value: "moved-ip-fact"}] = snmp_facts(device_b.uid, actor)
  end

  test "malformed SNMP fact savepoint rollback preserves healthy SNMP fact and host interface",
       %{actor: actor} do
    bad_dev = create_device!(actor, "192.0.2.70")
    good_dev = create_device!(actor, "192.0.2.71")
    host_dev = create_device!(actor, "192.0.2.72")
    agent = register_agent!(actor, host_dev.uid)

    messages = [
      snmp_message(bad_dev.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "bad" <> <<0>> <> "value"),
      snmp_message(good_dev.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "healthy-fact"),
      host_if_message(agent.uid, 12, "eth2", "00:00:5e:00:53:72")
    ]

    assert {:ok, _count} = Metrics.process_batch(messages)

    assert snmp_facts(bad_dev.uid, actor) == []
    assert [%{value: "healthy-fact"}] = snmp_facts(good_dev.uid, actor)
    assert [%{if_index: 12, if_name: "eth2"}] = interfaces(host_dev.uid, actor)
  end

  test "partition-scoped IP lookup keeps identical IPs in different partitions isolated",
       %{actor: actor} do
    shared_ip = "192.0.2.80"
    alpha = create_device!(actor, shared_ip, "alpha")
    beta = create_device!(actor, shared_ip, "beta")

    now_ns = System.os_time(:nanosecond)

    messages = [
      snmp_message(shared_ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "alpha-fact", now_ns, "alpha"),
      snmp_message(shared_ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "beta-fact", now_ns, "beta")
    ]

    assert {:ok, _count} = Metrics.process_batch(messages)

    assert [%{value: "alpha-fact"}] = snmp_facts(alpha.uid, actor)
    assert [%{value: "beta-fact"}] = snmp_facts(beta.uid, actor)
  end

  test "soft-deleted device A whose IP moves to live device B before pin redirects SNMP fact to B",
       %{actor: actor} do
    shared_ip = "192.0.2.90"
    device_a = create_device!(actor, shared_ip)
    device_b = create_device!(actor, "192.0.2.91")

    once_hook(
      :metrics_processor_before_pin,
      fn ->
        device_a
        |> Ash.Changeset.for_update(:soft_delete, %{deleted_reason: "ui_delete"}, actor: actor)
        |> Ash.update!(actor: actor)

        device_b
        |> Ash.Changeset.for_update(:update, %{ip: shared_ip}, actor: actor)
        |> Ash.update!(actor: actor)
      end
    )

    messages = [snmp_message(shared_ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "rescued-to-b")]

    assert {:ok, _count} = Metrics.process_batch(messages)

    assert snmp_facts(device_a.uid, actor) == []
    assert [%{value: "rescued-to-b"}] = snmp_facts(device_b.uid, actor)
  end

  test "chained merge A->B->C across two attempts abandons B with telemetry", %{actor: actor} do
    dev_a = create_device!(actor, "192.0.2.95")
    dev_b = create_device!(actor, "192.0.2.96")
    dev_c = create_device!(actor, "192.0.2.97")
    step = :atomics.new(1, [])

    hook(fn ->
      case :atomics.add_get(step, 1, 1) do
        1 ->
          assert {:ok, _} =
                   MergeEngine.merge_devices(dev_a.uid, dev_b.uid,
                     actor: actor,
                     reason: "manual_merge"
                   )

        2 ->
          assert {:ok, _} =
                   MergeEngine.merge_devices(dev_b.uid, dev_c.uid,
                     actor: actor,
                     reason: "manual_merge"
                   )
      end
    end)

    messages = [snmp_message(dev_a.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "chain-drop")]
    assert {:ok, _count} = Metrics.process_batch(messages)

    assert snmp_facts(dev_a.uid, actor) == []
    assert snmp_facts(dev_b.uid, actor) == []
    assert snmp_facts(dev_c.uid, actor) == []

    assert_receive {:fence_telemetry, [:serviceradar, :identity_fence, :abandoned], %{count: 1},
                    %{pipeline: :metrics_processor, device_id: abandoned_uid}}

    assert abandoned_uid == dev_b.uid
  end

  test "post-pin merge retry keeps valid older source reading when newer survivor reading fails validation",
       %{actor: actor} do
    source = create_device!(actor, "192.0.2.98")
    survivor = create_device!(actor, "192.0.2.99")

    t1 = System.os_time(:nanosecond) - 10_000_000_000
    t2 = t1 + 5_000_000_000
    too_long_name = String.duplicate("b", 65)

    once_hook(fn ->
      assert {:ok, _merge} =
               MergeEngine.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_merge"
               )
    end)

    messages = [
      snmp_message(source.ip, "sysDescr", "1.3.6.1.2.1.1.1.0", "valid-older-source", t1),
      snmp_message(survivor.ip, too_long_name, "1.3.6.1.2.1.1.1.0", "invalid-newer-survivor", t2)
    ]

    assert {:ok, _count} = Metrics.process_batch(messages)
    assert snmp_facts(source.uid, actor) == []
    assert [%{value: "valid-older-source"}] = snmp_facts(survivor.uid, actor)
  end

  defp once_hook(fun), do: once_hook(:metrics_processor_after_pin, fun)

  defp once_hook(event, fun) do
    fired = :atomics.new(1, [])

    hook(event, fn ->
      if :atomics.compare_exchange(fired, 1, 0, 1) == :ok, do: fun.()
    end)
  end

  defp hook(fun), do: hook(:metrics_processor_after_pin, fun)

  defp hook(event, fun) do
    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{event => fun})
  end

  defp bump_revision!(uid, actor) do
    {:ok, device} = Device.get_by_uid(uid, true, actor: actor)

    device
    |> Ash.Changeset.for_update(:bump_identity_revision, %{}, actor: actor)
    |> Ash.update!(actor: actor)
  end

  defp create_device!(actor, ip, partition \\ "default") do
    suffix = System.unique_integer([:positive, :monotonic])
    uid = "sr:#{Ecto.UUID.generate()}"

    Device
    |> Ash.Changeset.for_create(
      :create,
      %{
        uid: uid,
        hostname: "dev-#{suffix}.example.com",
        name: "dev-#{suffix}.example.com",
        ip: ip,
        partition: partition
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp register_agent!(actor, device_uid) do
    suffix = System.unique_integer([:positive, :monotonic])
    agent_id = "agent-fence-#{suffix}"

    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: agent_id,
        name: agent_id,
        type_id: 0,
        device_uid: device_uid
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp snmp_message(
         target_ip,
         metric_name,
         oid,
         raw_value,
         now_ns \\ System.os_time(:nanosecond),
         partition \\ "default"
       ) do
    data =
      MetricBatch.encode(%MetricBatch{
        schema_version: "serviceradar.metric.v1",
        resource: %MetricResource{
          agent_id: "snmp-agent-1",
          gateway_id: "gateway-1",
          partition: partition,
          service_name: "snmp",
          service_type: "snmp",
          target_device_ip: target_ip
        },
        ingest_identity: %IngestIdentity{
          source: "snmp-metrics",
          payload_kind: "serviceradar.metric.v1",
          producer_id: "snmp-agent-1",
          producer_kind: "agent"
        },
        emitted_at_unix_nano: now_ns,
        metrics: [
          %Metric{
            name: metric_name,
            metric_type: "snmp",
            kind: :METRIC_KIND_GAUGE,
            tags: entries(%{"host" => target_ip}),
            metadata:
              entries(%{
                "oid" => oid,
                "data_type" => "string",
                "non_numeric" => "true"
              }),
            points: [
              %MetricPoint{
                value: 0.0,
                raw_value: raw_value,
                raw_value_type: :METRIC_VALUE_TYPE_STRING,
                observed_at_unix_nano: now_ns
              }
            ]
          }
        ]
      })

    %{data: data, metadata: %{subject: "metrics.snmp.fact", source: "snmp-metrics"}}
  end

  defp host_if_message(agent_id, if_index, if_name, mac) do
    now_ns = System.os_time(:nanosecond)

    data =
      MetricBatch.encode(%MetricBatch{
        schema_version: "serviceradar.metric.v1",
        resource: %MetricResource{
          agent_id: agent_id,
          gateway_id: "gateway-1",
          partition: "default",
          service_name: "sysmon",
          service_type: "sysmon"
        },
        ingest_identity: %IngestIdentity{
          source: "sysmon-metrics",
          payload_kind: "serviceradar.metric.v1",
          producer_id: agent_id,
          producer_kind: "agent"
        },
        emitted_at_unix_nano: now_ns,
        metrics: [
          %Metric{
            name: "network.bytes_recv",
            metric_type: "sysmon.network",
            kind: :METRIC_KIND_SUM,
            temporality: :METRIC_TEMPORALITY_CUMULATIVE,
            is_monotonic: true,
            unit: "By",
            tags: entries(%{"interface" => if_name}),
            metadata:
              entries(%{
                "interface_kind" => "physical",
                "oper_state" => "up",
                "interface_mac" => mac
              }),
            points: [
              %MetricPoint{
                value: 1024.0,
                raw_value: "1024",
                raw_value_type: :METRIC_VALUE_TYPE_UINT64,
                observed_at_unix_nano: now_ns,
                if_index: if_index
              }
            ]
          }
        ]
      })

    %{data: data, metadata: %{subject: "metrics.sysmon.network", source: "sysmon-metrics"}}
  end

  defp snmp_facts(device_uid, actor) do
    DeviceSNMPFact
    |> Ash.Query.filter(device_uid == ^device_uid)
    |> Ash.read!(actor: actor)
  end

  defp interfaces(device_uid, actor) do
    Interface
    |> Ash.Query.filter(device_id == ^device_uid)
    |> Ash.read!(actor: actor)
  end

  defp entries(map) do
    Enum.map(map, fn {key, value} -> %StringMapEntry{key: key, value: to_string(value)} end)
  end
end
