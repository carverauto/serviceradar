defmodule ServiceRadar.EventWriter.DeviceCorrelationTest do
  use ServiceRadar.DataCase, async: true

  import ServiceRadar.TestSupport.DeviceCorrelationFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.DeviceCorrelation
  alias ServiceRadar.EventWriter.DeviceCorrelationCache
  alias ServiceRadar.Ingestion.RuntimeMetrics
  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.TrivyReportFixtures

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

    for candidate <- [%{hostname: hostname}, %{device_uid: hostname}] do
      assert DeviceCorrelationCache.lookup(DeviceCorrelationCache.cache_key(candidate)) == :miss
      assert DeviceCorrelation.resolve(candidate) == device.uid
    end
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

  test "Trivy does not synthesize or correlate through agent-<hostname> without agent_id",
       %{actor: actor, unique: unique} do
    node_name = "no-inferred-#{unique}.example.com"
    device = create_device!(actor, "sr:no-inferred-device-#{unique}")
    create_agent!(actor, "agent-#{node_name}", device.uid)

    key = Ecto.UUID.generate()
    input = TrivyReportFixtures.scan(key, 1, 4, correlation: %{"node_name" => node_name})
    {:ok, report} = TelemetryFields.decode(input.report_fields)
    trivy_row = TrivyReportFixtures.transition(report, key, 4, 1)

    assert trivy_row.metadata["service_radar"]["agent_id"] == nil
    assert trivy_row.metadata["service_radar"]["device_uid"] == nil
  end

  test "resolves canonical device UID inline inside an active Repo.transaction without timing out",
       %{device: device, unique: unique} do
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
    assert DeviceCorrelationCache.lookup(DeviceCorrelationCache.cache_key(candidate)) == :miss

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
      pod_namespace: "example",
      pod_name: pod_name
    )

    key = Ecto.UUID.generate()

    input =
      TrivyReportFixtures.scan(key, 1, 4,
        correlation: %{
          "partition" => partition,
          "pod_name" => pod_name,
          "pod_namespace" => "example",
          "pod_uid" => pod_uid
        }
      )

    {:ok, report} = TelemetryFields.decode(input.report_fields)
    row = TrivyReportFixtures.transition(report, key, 4, 1)

    assert row.metadata["service_radar"]["device_uid"] == device.uid
    assert row.metadata["service_radar"]["pod_uid"] == pod_uid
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

      assert DeviceCorrelationCache.lookup(DeviceCorrelationCache.cache_key(candidate)) == :miss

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
end
