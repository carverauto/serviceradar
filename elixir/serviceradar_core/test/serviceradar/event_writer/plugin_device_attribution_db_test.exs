defmodule ServiceRadar.EventWriter.PluginDeviceAttributionDbTest do
  @moduledoc """
  Plugin signal device attribution end to end against the database: a real
  approved package declaring an inventory source, a real assignment bound to an
  agent and partition, and a device carrying the `integration_id` the plugin
  names -- through the metrics processor, the events processor and alert device
  resolution. Also the metrics processor's other attribution rules: an agent's
  host counters require the agent's device, other readings can fall back to IP.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Core.ResultProcessor
  alias ServiceRadar.EventWriter.DeviceCorrelation
  alias ServiceRadar.EventWriter.Processors.Events
  alias ServiceRadar.EventWriter.Processors.Metrics
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Interface
  alias Serviceradar.Metric.V1.IngestIdentity
  alias Serviceradar.Metric.V1.Metric
  alias Serviceradar.Metric.V1.MetricBatch
  alias Serviceradar.Metric.V1.MetricPoint
  alias Serviceradar.Metric.V1.MetricResource
  alias Serviceradar.Metric.V1.StringMapEntry
  alias ServiceRadar.Observability.PluginResultRepairAssignmentSupport
  alias ServiceRadar.Observability.StatefulAlertEngine.AlertLifecycle
  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Repo

  require Ash.Query

  @moduletag :integration

  @source "orbit"
  @point_time 1_781_222_400_000_000_000

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:plugin_device_attribution_test)
    unique = System.unique_integer([:positive])
    agent_id = "agent-attr-#{unique}"
    partition = "part-attr-#{unique}"

    package = create_package!(actor, "orbit-cloud-#{unique}", [@source])

    assignment =
      PluginResultRepairAssignmentSupport.create_repair_assignment_for_package!(
        %{agent_id: agent_id, partition: partition, service_name: "plugin-telemetry"},
        package
      )

    # The host the plugin runs on. An unresolved reference must never land here.
    agent_device = create_device!(actor, partition)
    create_agent!(actor, agent_id, agent_device.uid)

    terminal_ref = "#{@source}:ut:ut-#{unique}"
    terminal = create_device!(actor, partition)
    register_integration_id!(actor, terminal.uid, terminal_ref, partition)

    # Exercise attribution with Device's default keyset pagination, not a list
    # returned by a custom loader. Each test uses fresh, uncached references.
    terminal_uid = terminal.uid

    assert %Ash.Page.Keyset{results: [%Device{uid: ^terminal_uid}], more?: false} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: false})
             |> Ash.Query.filter(uid == ^terminal_uid)
             |> Ash.read!(actor: actor)

    %{
      actor: actor,
      unique: unique,
      agent_id: agent_id,
      partition: partition,
      assignment_id: to_string(assignment.id),
      agent_device: agent_device,
      terminal: terminal,
      terminal_ref: terminal_ref
    }
  end

  test "a plugin metric is stored against the discovered device", ctx do
    [row] = metric_rows(ctx, ctx.terminal_ref)

    assert row.device_id == ctx.terminal.uid
    assert row.metadata["plugin_device_ref"] == ctx.terminal_ref
    refute Map.has_key?(row, :plugin_assignment_id)
  end

  test "a plugin event is stored against the discovered device", ctx do
    [row] = Events.build_rows([event_message(ctx, ctx.terminal_ref)])

    assert row.device["uid"] == ctx.terminal.uid
  end

  test "an alert from a plugin event is attributed to the discovered device", ctx do
    # The alert path resolves the reference itself too, for a record that was
    # not attributed at ingest, before event ingestion can populate the cache.
    unattributed = Events.parse_message(event_message(ctx, ctx.terminal_ref))
    assert unattributed.device["uid"] == ctx.terminal_ref
    assert AlertLifecycle.resolved_device_uid(unattributed) == ctx.terminal.uid

    [stored] = Events.build_rows([event_message(ctx, ctx.terminal_ref)])
    assert AlertLifecycle.resolved_device_uid(stored) == ctx.terminal.uid
  end

  test "a reference with an undeclared source prefix is not resolved", ctx do
    foreign_ref = "other-orbit:ut:ut-#{ctx.unique}"
    foreign = create_device!(ctx.actor, ctx.partition)
    register_integration_id!(ctx.actor, foreign.uid, foreign_ref, ctx.partition)

    [metric] = metric_rows(ctx, foreign_ref)
    [event] = Events.build_rows([event_message(ctx, foreign_ref)])

    assert metric.device_id == foreign_ref
    assert event.device["uid"] == foreign_ref
    assert AlertLifecycle.resolved_device_uid(record_with_agent(event, ctx)) == nil
  end

  test "an unresolved reference is stored as emitted and not attributed to the agent", ctx do
    unknown_ref = "#{@source}:ut:ut-missing-#{ctx.unique}"

    [metric] = metric_rows(ctx, unknown_ref)
    [event] = Events.build_rows([event_message(ctx, unknown_ref)])

    assert metric.device_id == unknown_ref
    assert event.device["uid"] == unknown_ref

    # Event rows carry no top-level agent_id today; records that do (and the
    # correlation it drives) must still not fall back to the agent's device.
    assert AlertLifecycle.resolved_device_uid(record_with_agent(event, ctx)) == nil

    refute AlertLifecycle.resolved_device_uid(record_with_agent(event, ctx)) ==
             ctx.agent_device.uid
  end

  test "a device carrying the reference in another partition does not match", ctx do
    elsewhere_ref = "#{@source}:ut:ut-elsewhere-#{ctx.unique}"
    elsewhere = create_device!(ctx.actor, "other-part-#{ctx.unique}")
    register_integration_id!(ctx.actor, elsewhere.uid, elsewhere_ref, "other-part-#{ctx.unique}")

    [metric] = metric_rows(ctx, elsewhere_ref)
    [event] = Events.build_rows([event_message(ctx, elsewhere_ref)])

    assert metric.device_id == elsewhere_ref
    assert event.device["uid"] == elsewhere_ref
  end

  test "an sr: device uid passes through unchanged", ctx do
    [metric] = metric_rows(ctx, ctx.terminal.uid)
    [event] = Events.build_rows([event_message(ctx, ctx.terminal.uid)])

    assert metric.device_id == ctx.terminal.uid
    refute Map.has_key?(metric.metadata, "plugin_device_ref")
    assert event.device["uid"] == ctx.terminal.uid
    assert AlertLifecycle.resolved_device_uid(event) == ctx.terminal.uid
  end

  test "a metric with no device id is still backfilled by target IP", ctx do
    ip = unique_ip()
    polled = create_device!(ctx.actor, ctx.partition, ip: ip)

    [row] =
      ctx
      |> metric_message(nil,
        ingest_identity: %IngestIdentity{
          source: "snmp-metrics",
          payload_kind: "serviceradar.metric.v1",
          producer_id: ctx.agent_id,
          producer_kind: "agent",
          attested_by: "gateway-attr"
        },
        target_device_ip: ip
      )
      |> List.wrap()
      |> Metrics.decode_batch()
      |> elem(0)
      |> Metrics.attribute_device_ids()

    assert row.device_id == polled.uid
  end

  # Holder order (DeviceLookup.batch_resolve_by_ip/2, docs/docs/network-sweeps.md): a detected
  # alias seen within the 30-day recency window ranks ahead of a confirmed alias seen outside
  # it, so the ICMP metric and the sweep row for one address land on the same device.
  test "a metric backfilled by target IP lands on the holder sweep ingest resolves", ctx do
    ip = "192.0.2.88"
    older_confirmed = create_device!(ctx.actor, "default")
    fresh_detected = create_device!(ctx.actor, "default")
    hold_ip_alias!(ctx.actor, older_confirmed, ip, :confirmed, 40)
    hold_ip_alias!(ctx.actor, fresh_detected, ip, :detected, 0)

    [row] =
      ctx
      |> metric_message(nil,
        ingest_identity: %IngestIdentity{
          source: "snmp-metrics",
          payload_kind: "serviceradar.metric.v1",
          producer_id: ctx.agent_id,
          producer_kind: "agent",
          attested_by: "gateway-attr"
        },
        target_device_ip: ip,
        partition: "default"
      )
      |> List.wrap()
      |> Metrics.decode_batch()
      |> elem(0)
      |> Metrics.attribute_device_ids()

    assert row.device_id == fresh_detected.uid

    assert %{^ip => {%{canonical_device_id: sweep_uid}, %DeviceAliasState{}}} =
             DeviceLookup.batch_resolve_by_ip([ip],
               actor: ctx.actor,
               include_deleted: true,
               partition: "default"
             )

    assert sweep_uid == fresh_detected.uid

    assert %{^ip => %{canonical_device_id: processor_uid}} =
             ResultProcessor.lookup_canonical_sweep_identities([ip], actor: ctx.actor)

    assert processor_uid == fresh_detected.uid

    # Device correlation keys alerts and findings to a device, so an unconfirmed alias
    # does not decide it.
    assert DeviceCorrelation.resolve_uncached(%{ip: ip, partition: "default"}) ==
             older_confirmed.uid
  end

  test "an agent's sysmon metric is stored against the agent's device, not by host IP", ctx do
    # The host address is held by another device, as on a multi-homed host whose
    # management address is not the device's primary IP or a confirmed alias.
    ip = unique_ip()
    create_device!(ctx.actor, "default", ip: ip)

    [row] =
      ctx
      |> metric_message(nil,
        ingest_identity: %IngestIdentity{
          source: "sysmon-metrics",
          payload_kind: "serviceradar.metric.v1",
          producer_id: ctx.agent_id,
          producer_kind: "agent",
          attested_by: "gateway-attr"
        },
        target_device_ip: ip
      )
      |> List.wrap()
      |> Metrics.decode_batch()
      |> elem(0)
      |> Metrics.attribute_device_ids()

    assert row.device_id == ctx.agent_device.uid
    refute Map.has_key?(row, :agent_host_metric)
  end

  test "older host counters bind only a current unique interface on the linked device", ctx do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    for {id, name, index, age} <- [
          {ctx.agent_device.uid, "port-a", 44, 30},
          {ctx.terminal.uid, "port-a", 49, 30},
          {ctx.agent_device.uid, "duplicate", 45, 10},
          {ctx.agent_device.uid, "duplicate", 46, 10},
          {ctx.agent_device.uid, "old", 47, 90_000},
          {ctx.agent_device.uid, "future", 48, -3600}
        ] do
      Interface
      |> Ash.Changeset.for_create(:create, %{
        timestamp: DateTime.shift(now, second: -age),
        device_id: id,
        interface_uid: "ifindex:#{index}",
        if_index: index,
        if_name: name
      })
      |> Ash.create!(actor: ctx.actor)
    end

    observed = DateTime.to_unix(now, :nanosecond) - 60_000_000_000
    counters = ~w(network.bytes_recv network.bytes_sent network.packets_recv network.packets_sent)

    for counter <- counters do
      {[legacy, native], 0} = Metrics.decode_batch([network_message(ctx, counter, observed)])
      refute legacy.series_key == native.series_key
      [bound, indexed] = Metrics.attribute_device_ids([legacy, native])
      assert bound.if_index == 44
      assert bound.device_id == ctx.agent_device.uid
      assert bound.series_key == native.series_key
      assert indexed.series_key == native.series_key
      assert bound.metadata == legacy.metadata
      assert bound.tags == legacy.tags
    end

    {[host, _native], 0} = Metrics.decode_batch([network_message(ctx, hd(counters), observed)])

    inputs = [
      %{host | if_index: 82},
      %{host | tags: %{"interface" => "duplicate"}},
      %{host | tags: %{"interface" => "PORT-A"}},
      %{host | tags: %{"interface" => "old"}},
      %{host | tags: %{"interface" => "future"}},
      %{host | metric_type: "sysmon.memory"},
      %{host | agent_id: "missing-#{ctx.unique}"},
      Map.delete(%{host | device_id: ctx.agent_device.uid}, :agent_host_metric)
    ]

    rows = Metrics.attribute_device_ids(inputs)
    assert Enum.map(rows, & &1.if_index) == [82, nil, nil, nil, nil, nil, nil, nil]
    assert Enum.all?(rows, &(&1.series_key == host.series_key))
    refute Enum.any?(rows, &Map.has_key?(&1, :agent_host_metric))
  end

  test "a host index cannot be attributed to another device by target IP", ctx do
    ip = unique_ip()
    holder = create_device!(ctx.actor, "default", ip: ip)

    host = %{
      agent_host_metric: true,
      agent_id: "missing-#{ctx.unique}",
      target_device_ip: ip,
      device_id: nil,
      if_index: 9,
      metric_type: "sysmon.network",
      metric_name: "network.bytes_sent",
      tags: %{"interface" => "port-b"}
    }

    [unbound, poll] =
      Metrics.attribute_device_ids([
        host,
        %{Map.delete(host, :agent_host_metric) | metric_type: "snmp"}
      ])

    assert poll.device_id == holder.uid
    assert is_nil(unbound.device_id)
    assert unbound.if_index == 9
    refute Map.has_key?(unbound, :agent_host_metric)
  end

  test "a current Sysmon observation populates the linked host and refreshes only operational data",
       ctx do
    now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.shift(second: -20)
    host = ctx.agent_device.uid
    msg = inventory_message(ctx, now, 101, "port-q", "physical", "up")
    assert {:ok, 1} = Metrics.process_batch([msg])
    port = host_port!(ctx, 101)
    assert port.device_id == host
    assert port.interface_uid == "ifindex:101"
    assert port.if_name == "port-q"
    assert port.if_oper_status == 1
    assert port.if_phys_address == "02:00:00:00:00:75"
    assert port.interface_kind == "physical"
    assert port.timestamp == now
    assert port.agent_id == ctx.agent_id
    assert port.metadata["source"] == "sysmon"

    newer = DateTime.shift(now, second: 8)
    down = inventory_message(ctx, newer, 101, "port-q", "physical", "down")
    assert {:ok, _} = Metrics.process_batch([down, msg])
    assert {:ok, _} = Metrics.process_batch([msg])
    updated = host_port!(ctx, 101)
    assert updated.if_oper_status == 2
    assert updated.timestamp == newer
    assert updated.created_at == port.created_at
  end

  test "guest inventory never acquires the host MAC or overwrites a different mapper port", ctx do
    now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.shift(second: -20)
    guest = inventory_message(ctx, now, 102, "tap741i0", "virtual", "up")
    assert {:ok, _} = Metrics.process_batch([guest])

    assert %{interface_kind: "virtual", if_phys_address: nil, if_oper_status: 1} =
             host_port!(ctx, 102)

    for {index, name} <- [{103, "uplink-a"}, {104, "uplink-b"}, {113, "veth863i2"}] do
      Interface
      |> Ash.Changeset.for_create(:create, %{
        device_id: ctx.agent_device.uid,
        if_index: index,
        interface_uid: "ifindex:#{index}",
        timestamp: DateTime.shift(now, second: -4_000),
        if_name: name,
        interface_kind: "physical",
        if_phys_address: "02:00:00:00:00:75",
        if_alias: "preserve",
        speed_bps: 100_000_000,
        metadata: %{"source" => "mapper"}
      })
      |> Ash.create!(actor: ctx.actor)
    end

    messages = [
      inventory_message(ctx, now, 103, "uplink-a", "physical", "up"),
      inventory_message(ctx, now, 104, "some-other", "physical", "up"),
      inventory_message(ctx, now, 113, "veth863i2", "virtual", "up")
    ]

    assert {:ok, _} = Metrics.process_batch(messages)

    assert %{
             timestamp: ^now,
             if_oper_status: 1,
             if_alias: "preserve",
             speed_bps: 100_000_000,
             metadata: %{"source" => "mapper"}
           } = host_port!(ctx, 103)

    assert %{if_name: "uplink-b", if_oper_status: nil} = host_port!(ctx, 104)

    assert %{
             interface_kind: "virtual",
             if_phys_address: "02:00:00:00:00:75",
             if_oper_status: 1,
             metadata: %{"source" => "mapper"}
           } = host_port!(ctx, 113)
  end

  test "a reused Sysmon index drops the old physical MAC when it becomes a guest port", ctx do
    time = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.shift(minute: -1)
    nic = inventory_message(ctx, time, 114, "port-x", "physical", "up")

    guest =
      inventory_message(ctx, DateTime.shift(time, second: 15), 114, "tap864i1", "virtual", "up")

    assert {:ok, _} = Metrics.process_batch([nic])
    assert %{if_phys_address: "02:00:00:00:00:75"} = host_port!(ctx, 114)
    assert {:ok, _} = Metrics.process_batch([guest])

    assert %{if_name: "tap864i1", interface_kind: "virtual", if_phys_address: nil} =
             host_port!(ctx, 114)
  end

  test "foreign, expired, unindexed and unrelated observations cannot create host ports", ctx do
    now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.shift(second: -20)

    messages = [
      inventory_message(ctx, now, 0, "missing", "physical", "up"),
      inventory_message(ctx, DateTime.shift(now, second: -3_800), 105, "old", "physical", "up"),
      inventory_message(ctx, DateTime.shift(now, second: 3_800), 106, "future", "physical", "up"),
      inventory_message(ctx, now, 107, "docker0", "virtual", "up"),
      inventory_message(ctx, now, 108, "other", "physical", "up", "snmp-metrics"),
      inventory_message(
        ctx,
        now,
        109,
        "local",
        "physical",
        "up",
        "sysmon-metrics",
        ctx.terminal.uid
      ),
      inventory_message(
        %{ctx | agent_id: "missing-#{ctx.unique}"},
        now,
        110,
        "no-link",
        "physical",
        "up"
      )
    ]

    assert {:ok, _} = Metrics.process_batch(messages)
    ids = [ctx.agent_device.uid, ctx.terminal.uid]
    assert [] == Interface |> Ash.Query.filter(device_id in ^ids) |> Ash.read!(actor: ctx.actor)
  end

  test "a reused guest index follows the new owner immediately and rejects an ambiguous batch",
       ctx do
    t = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.shift(minute: -1)
    older = inventory_message(ctx, t, 111, "tap751i0", "virtual", "up")

    newer =
      inventory_message(ctx, DateTime.shift(t, second: 10), 111, "tap752i0", "virtual", "up")

    assert {:ok, _} = Metrics.process_batch([older])
    assert {:ok, _} = Metrics.process_batch([newer])
    assert %{if_name: "tap752i0"} = host_port!(ctx, 111)

    instant = DateTime.shift(t, second: 20)
    left = inventory_message(ctx, instant, 111, "tap753i0", "virtual", "up")
    right = inventory_message(ctx, instant, 111, "tap754i0", "virtual", "up")

    for batch <- [[left, right], [right, left]] do
      assert {:ok, _} = Metrics.process_batch(batch)
      assert %{if_name: "tap752i0"} = host_port!(ctx, 111)
    end
  end

  test "an older agent cannot renew its name fallback by echoing the bound index", ctx do
    t = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.shift(minute: -10)
    port = inventory_message(ctx, t, 112, "port-l", "physical", "up")
    assert {:ok, _} = Metrics.process_batch([port])
    assert %{timestamp: ^t} = host_port!(ctx, 112)

    unindexed =
      inventory_message(ctx, DateTime.shift(t, minute: 8), 0, "port-l", "physical", "up")

    assert {:ok, _} = Metrics.process_batch([unindexed])
    assert %{timestamp: ^t} = host_port!(ctx, 112)

    current =
      inventory_message(ctx, DateTime.shift(t, second: 500), 112, "port-l", "physical", "up")

    assert {:ok, _} = Metrics.process_batch([current])
    assert host_port!(ctx, 112).timestamp == DateTime.shift(t, second: 500)
  end

  defp host_port!(ctx, index) do
    {:ok, port} = Interface.get_by_device_and_index(ctx.agent_device.uid, index, actor: ctx.actor)
    port
  end

  defp inventory_message(ctx, time, idx, name, kind, state, source \\ "sysmon-metrics", uid \\ "") do
    message = network_message(ctx, "network.bytes_recv", DateTime.to_unix(time, :nanosecond))
    batch = MetricBatch.decode(message.data)
    [metric] = batch.metrics
    [point | _] = metric.points

    native = %{
      point
      | if_index: idx,
        attributes: [%StringMapEntry{key: "interface", value: name}],
        metadata: [
          %StringMapEntry{key: "interface_kind", value: kind},
          %StringMapEntry{key: "oper_state", value: state},
          %StringMapEntry{key: "interface_mac", value: "02:00:00:00:00:75"}
        ]
    }

    updated = %{
      batch
      | metrics: [%{metric | points: [native]}],
        ingest_identity: %{batch.ingest_identity | source: source},
        resource: %{batch.resource | device_id: uid}
    }

    %{message | data: MetricBatch.encode(updated)}
  end

  defp network_message(ctx, counter, observed) do
    point = %MetricPoint{
      value: 100.0,
      observed_at_unix_nano: observed,
      attributes: [%StringMapEntry{key: "interface", value: "port-a"}]
    }

    batch = %MetricBatch{
      schema_version: "serviceradar.metric.v1",
      resource: %MetricResource{
        agent_id: ctx.agent_id,
        gateway_id: "gateway-attr",
        partition: ctx.partition
      },
      ingest_identity: %IngestIdentity{
        source: "sysmon-metrics",
        payload_kind: "serviceradar.metric.v1",
        producer_id: ctx.agent_id,
        producer_kind: "agent",
        attested_by: "gateway-attr"
      },
      metrics: [
        %Metric{
          name: counter,
          metric_type: "sysmon.network",
          kind: :METRIC_KIND_SUM,
          temporality: :METRIC_TEMPORALITY_CUMULATIVE,
          is_monotonic: true,
          counter_width: 64,
          points: [point, %{point | if_index: 44}]
        }
      ]
    }

    %{data: MetricBatch.encode(batch), metadata: %{subject: "metrics.timeseries.sysmon"}}
  end

  defp metric_rows(ctx, device_id) do
    {rows, 0} = Metrics.decode_batch([metric_message(ctx, device_id)])
    Metrics.attribute_device_ids(rows)
  end

  defp metric_message(ctx, device_id, opts \\ []) do
    batch = %MetricBatch{
      schema_version: "serviceradar.metric.v1",
      resource: %MetricResource{
        agent_id: ctx.agent_id,
        gateway_id: "gateway-attr",
        partition: Keyword.get(opts, :partition, ctx.partition),
        service_name: "plugin-telemetry",
        service_type: "plugin",
        device_id: device_id || "",
        target_device_ip: Keyword.get(opts, :target_device_ip, "")
      },
      ingest_identity:
        Keyword.get(opts, :ingest_identity, %IngestIdentity{
          source: "wasm-plugin",
          payload_kind: "serviceradar.metric.v1",
          producer_id: ctx.assignment_id,
          producer_kind: "plugin",
          attested_by: "gateway-attr"
        }),
      metrics: [
        %Metric{
          name: "terminal_downlink_bps",
          metric_type: "gauge",
          kind: :METRIC_KIND_GAUGE,
          unit: "bps",
          points: [%MetricPoint{value: 125.5, observed_at_unix_nano: @point_time}]
        }
      ]
    }

    %{
      data: MetricBatch.encode(batch),
      metadata: %{subject: "metrics.timeseries.gauge.terminal_downlink_bps"}
    }
  end

  defp event_message(ctx, device_uid) do
    payload = %{
      "id" => Ecto.UUID.generate(),
      "time" => "2026-01-01T00:00:00Z",
      "class_uid" => 1008,
      "category_uid" => 1,
      "type_uid" => 100_801,
      "activity_id" => 1,
      "severity_id" => 3,
      "message" => "terminal obstructed",
      "device" => %{"uid" => device_uid, "name" => "terminal"},
      "metadata" => %{
        "service_radar" => %{
          "plugin_id" => ctx.assignment_id,
          "agent_id" => ctx.agent_id,
          "partition_id" => ctx.partition
        }
      }
    }

    %{data: Jason.encode!(payload), metadata: %{subject: "events.ocsf.processed"}}
  end

  defp record_with_agent(row, ctx) do
    row
    |> Map.put(:agent_id, ctx.agent_id)
    |> Map.put(:partition, ctx.partition)
  end

  defp create_package!(actor, plugin_id, sources) do
    name = "Orbit cloud #{plugin_id}"

    Plugin
    |> Ash.Changeset.for_create(:create, %{plugin_id: plugin_id, name: name}, actor: actor)
    |> Ash.create!(domain: ServiceRadar.Plugins)

    manifest = %{
      "id" => plugin_id,
      "name" => name,
      "version" => "1.0.0",
      "entrypoint" => "run_check",
      "runtime" => "wasi-preview1",
      "outputs" => "serviceradar.plugin_result.v1",
      "capabilities" => ["submit_result"],
      "resources" => %{
        "requested_memory_mb" => 32,
        "requested_cpu_ms" => 100,
        "max_open_connections" => 1
      },
      "integrations" => %{
        "inventory_sources" =>
          Enum.map(
            sources,
            &%{"source" => &1, "label" => "#{&1} inventory", "metadata_fields" => []}
          )
      }
    }

    {:ok, package, _notifications} =
      PluginPackage
      |> Ash.Changeset.for_create(
        :create,
        %{
          plugin_id: plugin_id,
          name: name,
          version: "1.0.0",
          entrypoint: "run_check",
          runtime: "wasi-preview1",
          outputs: "serviceradar.plugin_result.v1",
          manifest: manifest,
          content_hash: "sha256:#{plugin_id}-1.0.0",
          source_type: :upload
        },
        actor: actor
      )
      |> Ash.create(domain: ServiceRadar.Plugins, return_notifications?: true)

    {:ok, package, _notifications} =
      package
      |> Ash.Changeset.for_update(:approve, %{approved_by: "test"}, actor: actor)
      |> Ash.update(domain: ServiceRadar.Plugins, return_notifications?: true)

    package
  end

  defp create_device!(actor, partition, opts \\ []) do
    uid = "sr:" <> Ecto.UUID.generate()
    now = DateTime.utc_now()

    Device
    |> Ash.Changeset.for_create(
      :create,
      %{
        uid: uid,
        hostname: "device-#{System.unique_integer([:positive])}.example.com",
        ip: Keyword.get(opts, :ip),
        partition: partition,
        type_id: 0,
        is_available: true,
        first_seen_time: now,
        last_seen_time: now
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  # An IP alias of `device` in `state`, last seen `days_ago` days ago.
  defp hold_ip_alias!(actor, device, ip, state, days_ago) do
    {:ok, alias_state} =
      DeviceAliasState.create_detected(
        %{
          device_id: device.uid,
          partition: device.partition,
          alias_type: :ip,
          alias_value: ip,
          metadata: %{}
        },
        actor: actor
      )

    %{num_rows: 1} =
      Repo.query!(
        """
        UPDATE platform.device_alias_states
        SET state = $2,
            last_seen_at = (now() AT TIME ZONE 'utc') - make_interval(days => $3)
        WHERE id = $1
        """,
        [Ecto.UUID.dump!(alias_state.id), Atom.to_string(state), days_ago]
      )
  end

  defp register_integration_id!(actor, device_uid, value, partition) do
    DeviceIdentifier
    |> Ash.Changeset.for_create(
      :register,
      %{
        device_id: device_uid,
        identifier_type: :integration_id,
        identifier_value: value,
        partition: partition,
        confidence: :strong,
        source: "plugin_device_attribution_test"
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp create_agent!(actor, agent_id, device_uid) do
    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{uid: agent_id, name: agent_id, type_id: 0, device_uid: device_uid, capabilities: []},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  # A random IPv6 documentation address, already in canonical text form (every
  # group has four digits, so nothing compresses differently).
  defp unique_ip do
    groups =
      Enum.map_join(1..3, ":", fn _index ->
        (0x1000 + :rand.uniform(0xEFFF) - 1) |> Integer.to_string(16) |> String.downcase()
      end)

    "2001:db8::" <> groups
  end
end
