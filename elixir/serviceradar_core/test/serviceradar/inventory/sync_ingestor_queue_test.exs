defmodule ServiceRadar.Inventory.SyncIngestorQueueTest do
  @moduledoc """
  Tests for sync ingestion queue behavior.

  In schema-agnostic mode, operates as a single queue since the DB schema
  is set by CNPG search_path credentials.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ServiceRadar.Edge.Projectors.DiscoveryCommon
  alias ServiceRadar.Ingestion.WorkerBudget
  alias ServiceRadar.Inventory.SyncIngestorQueue
  alias ServiceRadar.Inventory.SyncIngestorQueue.Directory

  defmodule TestIngestor do
    @moduledoc false
    def ingest_updates(updates, _opts) do
      if pid = Application.get_env(:serviceradar_core, :sync_ingestor_test_pid) do
        send(pid, {:ingest_started, updates})
      end

      delay_ms = next_delay_ms()
      if is_integer(delay_ms) and delay_ms > 0, do: Process.sleep(delay_ms)

      result =
        case Application.get_env(:serviceradar_core, :sync_ingestor_test_result_fn) do
          fun when is_function(fun, 1) -> fun.(updates)
          _ -> :ok
        end

      if pid = Application.get_env(:serviceradar_core, :sync_ingestor_test_pid) do
        send(pid, :ingest_finished)
      end

      result
    end

    # :sync_ingestor_test_delays scripts one delay per ingest call, in order;
    # once it is used up, every call takes :sync_ingestor_test_delay_ms.
    defp next_delay_ms do
      case Application.get_env(:serviceradar_core, :sync_ingestor_test_delays, []) do
        [delay_ms | rest] ->
          Application.put_env(:serviceradar_core, :sync_ingestor_test_delays, rest)
          delay_ms

        [] ->
          Application.get_env(:serviceradar_core, :sync_ingestor_test_delay_ms, 0)
      end
    end
  end

  setup do
    previous = Application.get_env(:serviceradar_core, :sync_ingestor)
    previous_coalesce = Application.get_env(:serviceradar_core, :sync_ingestor_coalesce_ms)
    previous_queue_max = Application.get_env(:serviceradar_core, :sync_ingestor_queue_max_chunks)
    previous_delay = Application.get_env(:serviceradar_core, :sync_ingestor_test_delay_ms)
    previous_delays = Application.get_env(:serviceradar_core, :sync_ingestor_test_delays)
    previous_timeout = Application.get_env(:serviceradar_core, :sync_ingestor_worker_timeout_ms)
    previous_pid = Application.get_env(:serviceradar_core, :sync_ingestor_test_pid)
    previous_result_fn = Application.get_env(:serviceradar_core, :sync_ingestor_test_result_fn)
    previous_queue_server = Application.get_env(:serviceradar_core, :sync_ingestor_queue_server)

    Application.put_env(:serviceradar_core, :sync_ingestor, TestIngestor)
    Application.put_env(:serviceradar_core, :sync_ingestor_test_pid, self())
    Application.delete_env(:serviceradar_core, :sync_ingestor_test_result_fn)

    if !Process.whereis(WorkerBudget) do
      start_supervised!({WorkerBudget, pool_size: 10})
    end

    {:ok, sync_task_supervisor} = start_supervised(Task.Supervisor)

    {:ok, sync_queue} =
      start_supervised({SyncIngestorQueue, name: nil, task_supervisor: sync_task_supervisor})

    Application.put_env(:serviceradar_core, :sync_ingestor_queue_server, sync_queue)
    flush_mailbox()

    on_exit(fn ->
      restore_env(:sync_ingestor, previous)
      restore_env(:sync_ingestor_coalesce_ms, previous_coalesce)
      restore_env(:sync_ingestor_queue_max_chunks, previous_queue_max)
      restore_env(:sync_ingestor_test_delay_ms, previous_delay)
      restore_env(:sync_ingestor_test_delays, previous_delays)
      restore_env(:sync_ingestor_worker_timeout_ms, previous_timeout)
      restore_env(:sync_ingestor_test_pid, previous_pid)
      restore_env(:sync_ingestor_test_result_fn, previous_result_fn)
      restore_env(:sync_ingestor_queue_server, previous_queue_server)
    end)

    :ok
  end

  # The coalesce window is far longer than the test, so both chunks always land
  # inside it; the batch flushes once it holds queue_max_chunks chunks.
  test "coalesces bursts and preserves arrival order" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 60_000)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 2)

    update1 = %{"device_id" => "dev-1", "ip" => "10.0.0.1"}
    update2 = %{"device_id" => "dev-2", "ip" => "10.0.0.2"}

    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!([update1]))
    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!([update2]))

    assert_receive {:ingest_started, updates}, 500
    assert [^update1, ^update2] = updates
  end

  test "processes batches sequentially" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 10)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 10)

    # The first batch stays in flight until the test releases it, so the
    # second batch cannot start early however slow the runner is.
    test_pid = self()
    release = make_ref()

    Application.put_env(:serviceradar_core, :sync_ingestor_test_result_fn, fn
      [%{"device_id" => "dev-a"}] ->
        send(test_pid, {:holding_batch, self()})

        receive do
          ^release -> :ok
        end

      _updates ->
        :ok
    end)

    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!([%{"device_id" => "dev-a"}]))

    # Let the first batch become inflight before adding the second.
    assert_receive {:ingest_started, [%{"device_id" => "dev-a"}]}, 2_000
    assert_receive {:holding_batch, worker}, 2_000

    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!([%{"device_id" => "dev-b"}]))

    # Second batch should wait until first finishes
    refute_receive {:ingest_started, _updates}, 150
    send(worker, release)
    assert_receive :ingest_finished, 2_000
    assert_receive {:ingest_started, [%{"device_id" => "dev-b"}]}, 2_000
  end

  test "a batch takes at most queue_max_chunks chunks" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 50)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 2)
    # The first batch runs long enough for the other three chunks to queue up.
    Application.put_env(:serviceradar_core, :sync_ingestor_test_delays, [300])

    devices = for n <- 1..5, do: %{"device_id" => "dev-#{n}"}
    Enum.each(devices, &assert(:ok = SyncIngestorQueue.enqueue(Jason.encode!([&1]))))

    batches = receive_batches(length(devices))

    assert List.flatten(batches) == devices

    assert Enum.all?(batches, &(length(&1) <= 2)),
           "batch sizes: #{inspect(Enum.map(batches, &length/1))}"
  end

  test "a completed batch records worker duration without an end-to-end acknowledgement" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 20)
    parent = self()

    :ok =
      :telemetry.attach(
        "sync-completion-measurements",
        [:serviceradar, :admission_lane, :completion],
        fn _event, measurements, metadata, _config ->
          send(parent, {:completion, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach("sync-completion-measurements") end)

    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!([%{"device_id" => "dev-ack"}]))

    assert_receive {:completion, measurements, metadata}, 1_000
    assert metadata.outcome == :accepted
    assert metadata.result == :committed
    assert is_integer(measurements.duration_ms)
    assert measurements.duration_ms >= 0
    assert measurements.outcome == :accepted
    refute Map.has_key?(measurements, :acknowledgement_ms)
  end

  test "a timed-out batch is retried with its own chunks, not with later arrivals" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 50)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 2)
    Application.put_env(:serviceradar_core, :sync_ingestor_worker_timeout_ms, 100)
    # Only the first attempt hangs; the timeout kills it.
    Application.put_env(:serviceradar_core, :sync_ingestor_test_delays, [10_000])

    parent = self()

    handler = fn event, _measurements, metadata, _config ->
      send(parent, {:lane_event, List.last(event), metadata[:reason]})
    end

    :ok =
      :telemetry.attach(
        "sync-timeout-lane-timeout",
        [:serviceradar, :admission_lane, :timeout],
        handler,
        nil
      )

    :ok =
      :telemetry.attach(
        "sync-timeout-lane-crash",
        [:serviceradar, :admission_lane, :crash],
        handler,
        nil
      )

    on_exit(fn ->
      :telemetry.detach("sync-timeout-lane-timeout")
      :telemetry.detach("sync-timeout-lane-crash")
    end)

    a = %{"device_id" => "dev-a"}
    b = %{"device_id" => "dev-b"}
    c = %{"device_id" => "dev-c"}

    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!([a]))
    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!([b]))
    assert_receive {:ingest_started, [^a, ^b]}, 1_000

    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!([c]))

    assert_receive {:ingest_started, retry}, 2_000
    assert retry == [a, b]
    assert_receive {:lane_event, :timeout, :execution_timeout}
    refute_receive {:lane_event, :crash, _reason}, 50
    assert_receive {:ingest_started, [^c]}, 2_000
    refute_receive {:lane_event, :crash, _reason}, 0
  end

  test "a batch's deadline grows with the chunks it carries" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 50)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 3)
    Application.put_env(:serviceradar_core, :sync_ingestor_worker_timeout_ms, 500)
    # Longer than one chunk's budget, well inside three chunks' budget.
    Application.put_env(:serviceradar_core, :sync_ingestor_test_delays, [800])

    devices = for n <- 1..3, do: %{"device_id" => "dev-#{n}"}
    Enum.each(devices, &assert(:ok = SyncIngestorQueue.enqueue(Jason.encode!([&1]))))

    assert_receive {:ingest_started, ^devices}, 1_000
    assert_receive :ingest_finished, 3_000
    refute_receive {:ingest_started, _updates}, 300
  end

  test "keeps different sync run envelopes in separate arrival-ordered groups" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 50)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 10)

    batch = fn source_id, run_id, chunk_index, device_id ->
      [
        %{
          "device_id" => device_id,
          "sync_meta" => %{
            "sync_service_id" => source_id,
            "sync_run_id" => run_id,
            "chunk_index" => chunk_index,
            "total_chunks" => 3,
            "is_final" => false
          }
        }
      ]
    end

    a1 = batch.("source-a", "run-a", 0, "a-1")
    a2 = batch.("source-a", "run-a", 1, "a-2")
    b1 = batch.("source-b", "run-b", 0, "b-1")
    a3 = batch.("source-a", "run-a", 2, "a-3")

    Enum.each([a1, a2, b1, a3], fn updates ->
      assert :ok = SyncIngestorQueue.enqueue(Jason.encode!(updates))
    end)

    expected_a1_a2 = a1 ++ a2
    assert_receive {:ingest_started, ^expected_a1_a2}, 1_000
    assert_receive {:ingest_started, ^b1}, 1_000
    assert_receive {:ingest_started, ^a3}, 1_000
  end

  test "deduplicates repeated chunks across the whole batch and replies to every waiter" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 200)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 10)

    chunk = fn source_id, run_id, chunk_index, device_id ->
      [
        %{
          "device_id" => device_id,
          "sync_meta" => %{
            "sync_service_id" => source_id,
            "sync_run_id" => run_id,
            "chunk_index" => chunk_index,
            "total_chunks" => 2,
            "is_final" => false
          }
        }
      ]
    end

    c0_a = chunk.("source-a", "run-dup", 0, "device-a")
    c0_b = chunk.("source-a", "run-dup", 0, "device-b")
    other = chunk.("source-b", "run-other", 0, "device-other")
    c0_c = chunk.("source-a", "run-dup", 0, "device-c")
    c1 = chunk.("source-a", "run-dup", 1, "device-x")

    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!(c0_a))
    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!(c0_b))
    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!(other))

    interleaved_dup_waiter =
      Task.async(fn ->
        SyncIngestorQueue.enqueue(Jason.encode!(c0_c), caller_retries: true, await_commit: true)
      end)

    assert eventually(fn ->
             queue = Application.fetch_env!(:serviceradar_core, :sync_ingestor_queue_server)
             map_size(:sys.get_state(queue).jobs) == 4
           end)

    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!(c1))

    assert :ok = Task.await(interleaved_dup_waiter, 2_000)

    assert_receive {:ingest_started, ^c0_a}, 1_000
    assert_receive {:ingest_started, ^other}, 1_000
    assert_receive {:ingest_started, ^c1}, 1_000
    refute_receive {:ingest_started, _}, 100
  end

  test "strips an accounting-only collection final marker from device ingestion" do
    control = %{
      "_sync_control" => "collection_final",
      "timestamp" => "2026-09-01T08:00:00Z",
      "sync_meta" => %{"is_final" => true}
    }

    device = %{"device_id" => "device-a"}

    assert SyncIngestorQueue.strip_sync_control_updates([control, device]) == [device]
  end

  test "strips failure and timeout control markers and extracts structured failure reasons" do
    failed_control = %{
      "_sync_control" =>
        "collection_failed:partial armis sync after streaming 2 devices: 502 Bad Gateway",
      "timestamp" => "2026-09-01T08:00:00Z",
      "sync_meta" => %{"is_final" => false, "total_devices" => 2}
    }

    timeout_control = %{
      "_sync_control" => "collection_timeout:context deadline exceeded",
      "timestamp" => "2026-09-01T08:00:00Z",
      "sync_meta" => %{"is_final" => false, "total_devices" => 0}
    }

    device = %{"device_id" => "device-a"}

    assert SyncIngestorQueue.strip_sync_control_updates([failed_control, timeout_control, device]) ==
             [device]

    assert SyncIngestorQueue.extract_sync_control_failure([device, failed_control]) ==
             {:failed, "partial armis sync after streaming 2 devices: 502 Bad Gateway"}

    assert SyncIngestorQueue.extract_sync_control_failure([timeout_control]) ==
             {:timeout, "context deadline exceeded"}

    assert SyncIngestorQueue.build_sync_finish(
             {:error, {:failed, "partial armis sync after streaming 2 devices: 502 Bad Gateway"}},
             2
           ) ==
             {:sync_failed,
              %{
                result: :failed,
                device_count: 2,
                error_message: "partial armis sync after streaming 2 devices: 502 Bad Gateway"
              }}

    assert SyncIngestorQueue.build_sync_finish(
             {:error, {:timeout, "context deadline exceeded"}},
             0
           ) ==
             {:sync_failed,
              %{
                result: :timeout,
                device_count: 0,
                error_message: "context deadline exceeded"
              }}
  end

  # Discovery producers stamp a source scope (an agent id) into per-device
  # metadata; only a run's sync_meta names the IntegrationSource it reports for.
  test "a batch without sync_meta records no IntegrationSource sync status" do
    update = %{
      "device_id" => "dev-discovered",
      "ip" => "192.0.2.20",
      "metadata" => %{"sync_service_id" => "agent-synthetic-01"}
    }

    log =
      capture_log([level: :warning], fn ->
        assert :ok = SyncIngestorQueue.ingest_sync_results(Jason.encode!([update]))
      end)

    assert_received {:ingest_started, [^update]}
    refute log =~ "IntegrationSource"
  end

  # The queue runs on the coordinator only; its producers run on every replica.
  # A queue that is advertised but not registered on this node is exactly what a
  # non-coordinator replica sees.
  test "enqueues into a queue that runs on another node" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 0)

    case start_supervised(Directory) do
      {:ok, _scope} -> :ok
      {:error, {{:already_started, _scope}, _child}} -> :ok
    end

    name = :sync_ingest_queue_on_another_node
    {:ok, tasks} = start_supervised(Task.Supervisor, id: :remote_queue_tasks)
    start_supervised!({SyncIngestorQueue, name: name, task_supervisor: tasks})
    Process.unregister(name)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_server, name)

    update = %{"device_id" => "dev-remote", "ip" => "192.0.2.10"}

    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!([update]))
    assert_receive {:ingest_started, [^update]}, 2_000
  end

  # The scope process holds the membership, so a restarted scope has forgotten
  # every queue; other replicas must find the queue again once a scope is back.
  test "advertises the queue again after its directory scope restarts" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 0)

    case start_supervised(Directory) do
      {:ok, _scope} -> :ok
      {:error, {{:already_started, _scope}, _child}} -> :ok
    end

    name = :sync_ingest_queue_across_scope_restart
    {:ok, tasks} = start_supervised(Task.Supervisor, id: :scope_restart_queue_tasks)
    queue = start_supervised!({SyncIngestorQueue, name: name, task_supervisor: tasks})
    Process.unregister(name)
    assert Directory.whereis(name) == queue

    scope = Process.whereis(:serviceradar_sync_ingest_queue)
    ref = Process.monitor(scope)
    Process.exit(scope, :kill)
    assert_receive {:DOWN, ^ref, :process, ^scope, :killed}

    assert eventually(fn -> Directory.whereis(name) == queue end),
           "the queue was not advertised in the restarted scope"

    refute Process.whereis(:serviceradar_sync_ingest_queue) in [nil, scope]

    Application.put_env(:serviceradar_core, :sync_ingestor_queue_server, name)
    update = %{"device_id" => "dev-rescoped", "ip" => "192.0.2.12"}
    assert :ok = SyncIngestorQueue.enqueue(Jason.encode!([update]))
    assert_receive {:ingest_started, [^update]}, 2_000
  end

  test "reports a queue that cannot answer as busy and a missing queue as unavailable",
       %{test: test} do
    handler = {__MODULE__, test}
    parent = self()

    :ok =
      :telemetry.attach(
        handler,
        [:serviceradar, :admission_lane, :rejected],
        fn _event, _measurements, metadata, _ -> send(parent, {:rejected, metadata.reason}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    payload = Jason.encode!([%{"device_id" => "dev-held", "ip" => "192.0.2.11"}])
    queue = Application.fetch_env!(:serviceradar_core, :sync_ingestor_queue_server)

    # A queue whose process is held (a slow callback) is backpressure, not absence.
    :ok = :sys.suspend(queue)
    assert {:error, :sync_ingest_queue_busy} = SyncIngestorQueue.enqueue(payload)
    :ok = :sys.resume(queue)
    assert_receive {:rejected, :admission_timeout}

    Application.put_env(:serviceradar_core, :sync_ingestor_queue_server, :no_sync_ingest_queue)
    assert {:error, :sync_ingest_queue_unavailable} = SyncIngestorQueue.enqueue(payload)
    assert_receive {:rejected, :lane_unavailable}
  end

  defp receive_batches(expected_updates, batches \\ []) do
    if batches |> List.flatten() |> length() >= expected_updates do
      Enum.reverse(batches)
    else
      assert_receive {:ingest_started, updates}, 2_000
      receive_batches(expected_updates, [updates | batches])
    end
  end

  defp eventually(check, attempts \\ 100) do
    cond do
      check.() ->
        true

      attempts <= 1 ->
        false

      true ->
        Process.sleep(20)
        eventually(check, attempts - 1)
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_core, key)

  test "drains non-final chunks of a sync run before its is_final chunk" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 50)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 10)

    source_id = "00000000-0000-0000-0000-000000000111"
    run_id = "run-out-of-order"

    final_chunk =
      Jason.encode!([
        %{
          "device_id" => "dev-final",
          "sync_meta" => %{
            "sync_service_id" => source_id,
            "sync_run_id" => run_id,
            "chunk_index" => 2,
            "total_chunks" => 3,
            "is_final" => true
          }
        }
      ])

    chunk_0 =
      Jason.encode!([
        %{
          "device_id" => "dev-0",
          "sync_meta" => %{
            "sync_service_id" => source_id,
            "sync_run_id" => run_id,
            "chunk_index" => 0,
            "total_chunks" => 3,
            "is_final" => false
          }
        }
      ])

    chunk_1 =
      Jason.encode!([
        %{
          "device_id" => "dev-1",
          "sync_meta" => %{
            "sync_service_id" => source_id,
            "sync_run_id" => run_id,
            "chunk_index" => 1,
            "total_chunks" => 3,
            "is_final" => false
          }
        }
      ])

    # Enqueue final chunk first, simulating out-of-order delivery across concurrent workers.
    assert :ok = SyncIngestorQueue.enqueue(final_chunk)
    assert :ok = SyncIngestorQueue.enqueue(chunk_0)
    assert :ok = SyncIngestorQueue.enqueue(chunk_1)

    assert_receive {:ingest_started, first_batch}, 1_000
    assert Enum.map(first_batch, & &1["device_id"]) == ["dev-0", "dev-1"]
    assert_receive :ingest_finished, 1_000

    assert_receive {:ingest_started, second_batch}, 1_000
    assert Enum.map(second_batch, & &1["device_id"]) == ["dev-final"]
    assert_receive :ingest_finished, 1_000
  end

  test "await_commit does not ack before commit and redelivers cleanly across coordinator handoff" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 500)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 10)
    Application.put_env(:serviceradar_core, :sync_ingestor_test_delay_ms, 0)

    tasks = start_supervised!(Supervisor.child_spec(Task.Supervisor, id: :handoff_tasks))
    name = :"sync_handoff_#{System.unique_integer([:positive])}"
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_server, name)

    queue_1 =
      start_supervised!(
        Supervisor.child_spec({SyncIngestorQueue, name: name, task_supervisor: tasks},
          id: :handoff_queue
        )
      )

    payload = Jason.encode!([%{"device_id" => "dev-handoff-1", "ip" => "192.0.2.88"}])

    caller =
      Task.async(fn ->
        SyncIngestorQueue.enqueue(payload, caller_retries: true, await_commit: true)
      end)

    # Wait until the old coordinator queue has received the chunk into pending RAM,
    # before the coalesce window flushes or commits it.
    assert eventually(fn -> :sys.get_state(queue_1).bytes > 0 end)
    refute_received {:ingest_started, _}
    assert Task.yield(caller, 20) == nil

    # Force coordinator handoff: stop old queue before commit, then start replacement.
    :ok = stop_supervised!(:handoff_queue)
    assert {:error, :sync_ingest_queue_unavailable} = Task.await(caller, 2_000)
    refute_received {:ingest_started, _}

    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 20)

    queue_2 =
      start_supervised!(
        Supervisor.child_spec({SyncIngestorQueue, name: name, task_supervisor: tasks},
          id: :handoff_queue
        )
      )

    assert queue_2 != queue_1

    assert :ok = SyncIngestorQueue.enqueue(payload, caller_retries: true, await_commit: true)
    assert_received {:ingest_started, [%{"device_id" => "dev-handoff-1"}]}
    assert_received :ingest_finished
  end

  test "await_commit timeout emits timeout telemetry and respects zero-budget fail-fast",
       %{test: test} do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 20)
    Application.put_env(:serviceradar_core, :sync_ingestor_test_delay_ms, 250)
    previous_async = Application.get_env(:serviceradar_core, :sync_ingestor_async)
    Application.put_env(:serviceradar_core, :sync_ingestor_async, true)

    parent = self()
    rejected_handler = {__MODULE__, test, :rejected}
    timeout_handler = {__MODULE__, test, :timeout}

    :ok =
      :telemetry.attach(
        rejected_handler,
        [:serviceradar, :admission_lane, :rejected],
        fn _event, _measurements, metadata, _ -> send(parent, {:rejected, metadata.reason}) end,
        nil
      )

    :ok =
      :telemetry.attach(
        timeout_handler,
        [:serviceradar, :admission_lane, :timeout],
        fn _event, _measurements, metadata, _ -> send(parent, {:timeout, metadata.reason}) end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(rejected_handler)
      :telemetry.detach(timeout_handler)
      restore_env(:sync_ingestor_async, previous_async)
    end)

    payload = Jason.encode!([%{"device_id" => "dev-await-timeout", "ip" => "192.0.2.89"}])

    assert {:error, :sync_ingest_queue_busy} =
             DiscoveryCommon.schedule_sync_ingestion(payload, await_timeout_ms: 80)

    assert_receive {:timeout, :await_timeout}, 500
    refute_receive {:rejected, _}, 50
    assert_receive {:ingest_started, _}, 1_000
    assert_receive :ingest_finished, 1_000

    assert {:error, :sync_ingest_queue_busy} =
             DiscoveryCommon.schedule_sync_ingestion(payload, await_timeout_ms: 0)

    assert_receive {:timeout, :await_timeout}, 500
    refute_receive {:rejected, _}, 50
    refute_receive {:ingest_started, _}, 100
  end

  test "await_commit tracks per-chunk outcomes across runs, decode errors, and deferred runs",
       %{test: test} do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 200)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 10)
    previous_async = Application.get_env(:serviceradar_core, :sync_ingestor_async)
    Application.put_env(:serviceradar_core, :sync_ingestor_async, true)

    parent = self()
    completion_handler = {__MODULE__, test, :completion}

    :ok =
      :telemetry.attach(
        completion_handler,
        [:serviceradar, :admission_lane, :completion],
        fn _event, measurements, metadata, _ ->
          send(parent, {:completion, measurements, metadata})
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(completion_handler)
      restore_env(:sync_ingestor_async, previous_async)
    end)

    Application.put_env(:serviceradar_core, :sync_ingestor_test_result_fn, fn updates ->
      case hd(updates)["device_id"] do
        "dev-ok" -> :ok
        "dev-fail" -> {:error, :run_b_failed}
        "dev-deferred" -> {:deferred, :sync_run_incomplete}
      end
    end)

    chunk = fn source_id, run_id, device_id ->
      Jason.encode!([
        %{
          "device_id" => device_id,
          "sync_meta" => %{
            "sync_service_id" => source_id,
            "sync_run_id" => run_id,
            "chunk_index" => 0,
            "total_chunks" => 1,
            "is_final" => false
          }
        }
      ])
    end

    ok_waiter =
      Task.async(fn ->
        SyncIngestorQueue.enqueue(chunk.("source-a", "run-a", "dev-ok"),
          caller_retries: true,
          await_commit: true
        )
      end)

    fail_waiter =
      Task.async(fn ->
        SyncIngestorQueue.enqueue(chunk.("source-b", "run-b", "dev-fail"),
          caller_retries: true,
          await_commit: true
        )
      end)

    bad_waiter =
      Task.async(fn ->
        SyncIngestorQueue.enqueue("{not-json", caller_retries: true, await_commit: true)
      end)

    assert eventually(fn ->
             queue = Application.fetch_env!(:serviceradar_core, :sync_ingestor_queue_server)
             map_size(:sys.get_state(queue).jobs) == 3
           end)

    assert :ok = Task.await(ok_waiter, 2_000)
    assert {:error, :run_b_failed} = Task.await(fail_waiter, 2_000)
    assert {:error, {:sync_decode, _}} = Task.await(bad_waiter, 2_000)

    assert_receive {:completion, _measurements,
                    %{outcome: :not_accepted, result: :execution_failed}},
                   1_000

    # A deferred resumable incomplete run returns {:error, :sync_run_incomplete} to
    # DiscoveryCommon callers (so EdgeRecord nacks transiently) while recording
    # accepted/committed queue completion telemetry.
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 20)

    assert {:error, :sync_run_incomplete} =
             DiscoveryCommon.schedule_sync_ingestion(chunk.("source-c", "run-c", "dev-deferred"))

    assert_receive {:completion, _measurements, %{outcome: :accepted, result: :committed}}, 1_000
  end

  test "worker crash and timeout reply busy to awaited chunks and retry async siblings" do
    Application.put_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 200)
    Application.put_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 10)
    queue = Application.fetch_env!(:serviceradar_core, :sync_ingestor_queue_server)

    attempts = :atomics.new(1, [])

    Application.put_env(:serviceradar_core, :sync_ingestor_test_result_fn, fn _updates ->
      if :atomics.add_get(attempts, 1, 1) == 1 do
        exit(:synthetic_worker_crash)
      else
        :ok
      end
    end)

    awaited_payload = Jason.encode!([%{"device_id" => "dev-crash-awaited"}])
    async_payload = Jason.encode!([%{"device_id" => "dev-crash-async"}])

    awaited =
      Task.async(fn ->
        SyncIngestorQueue.enqueue(awaited_payload, caller_retries: true, await_commit: true)
      end)

    assert eventually(fn -> map_size(:sys.get_state(queue).jobs) == 1 end)
    assert :ok = SyncIngestorQueue.enqueue(async_payload)
    assert {:error, :sync_ingest_queue_busy} = Task.await(awaited, 2_000)

    # First attempt ran both chunks and crashed; retry runs only the fire-and-forget sibling.
    assert_receive {:ingest_started,
                    [
                      %{"device_id" => "dev-crash-awaited"},
                      %{"device_id" => "dev-crash-async"}
                    ]},
                   1_000

    assert_receive {:ingest_started, [%{"device_id" => "dev-crash-async"}]}, 2_000
    assert_receive :ingest_finished, 1_000
    assert eventually(fn -> :sys.get_state(queue).bytes == 0 end)
    assert map_size(:sys.get_state(queue).jobs) == 0

    # Execution timeout follows the same rule: busy to awaited caller, retry async sibling.
    Application.delete_env(:serviceradar_core, :sync_ingestor_test_result_fn)
    Application.put_env(:serviceradar_core, :sync_ingestor_worker_timeout_ms, 80)
    Application.put_env(:serviceradar_core, :sync_ingestor_test_delays, [500])

    timeout_awaited_payload = Jason.encode!([%{"device_id" => "dev-timeout-awaited"}])
    timeout_async_payload = Jason.encode!([%{"device_id" => "dev-timeout-async"}])

    timeout_awaited =
      Task.async(fn ->
        SyncIngestorQueue.enqueue(timeout_awaited_payload,
          caller_retries: true,
          await_commit: true
        )
      end)

    assert eventually(fn -> map_size(:sys.get_state(queue).jobs) == 1 end)
    assert :ok = SyncIngestorQueue.enqueue(timeout_async_payload)
    assert {:error, :sync_ingest_queue_busy} = Task.await(timeout_awaited, 2_000)

    assert_receive {:ingest_started,
                    [
                      %{"device_id" => "dev-timeout-awaited"},
                      %{"device_id" => "dev-timeout-async"}
                    ]},
                   1_000

    assert_receive {:ingest_started, [%{"device_id" => "dev-timeout-async"}]}, 2_000
    assert_receive :ingest_finished, 1_000
    assert eventually(fn -> :sys.get_state(queue).bytes == 0 end)
    assert map_size(:sys.get_state(queue).jobs) == 0
  end

  defp restore_env(key, value), do: Application.put_env(:serviceradar_core, key, value)

  defp flush_mailbox do
    receive do
      _message -> flush_mailbox()
    after
      0 -> :ok
    end
  end
end
