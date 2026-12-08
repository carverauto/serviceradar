defmodule ServiceRadar.Inventory.SyncIngestorQueue do
  @moduledoc """
  Buffers sync result chunks and coalesces bursts before ingestion.

  In schema-agnostic mode, operates as a single queue since the DB schema
  is set by CNPG search_path credentials.

  The queue runs on the coordinator node only, while its producers (EventWriter
  edge-record projectors) run on every core replica. `enqueue/2` therefore
  resolves the queue through `ServiceRadar.Inventory.SyncIngestorQueue.Directory`,
  which finds it on another node when it is not registered on this one.

  `enqueue/2` reports why a payload was not admitted or committed:

    * `:sync_ingest_queue_full` - the queue answered and its admission limits
      (`max_items`, `max_bytes`, per-run) are reached.
    * `:sync_ingest_queue_busy` - the queue exists but did not answer within the
      call or `await_commit` window, or the worker crashed or timed out before
      an awaited chunk committed. Like `:sync_ingest_queue_full`, this is
      backpressure: retry later.
    * `:sync_ingest_queue_unavailable` - no queue is running anywhere in the
      cluster, or it went away (for example on coordinator handoff or shutdown)
      before the call or awaited commit finished.
  """

  use GenServer

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ingestion.RuntimeMetrics
  alias ServiceRadar.Ingestion.WorkerBudget
  alias ServiceRadar.Integrations.IntegrationSource
  alias ServiceRadar.Inventory.ArmisSourceSnapshot
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Inventory.SyncIngestorQueue.Directory
  alias ServiceRadar.Inventory.SyncRunLedger
  alias ServiceRadar.Repo

  require Logger

  @max_items 64
  @max_bytes 64 * 1_024 * 1_024
  @call_timeout_ms 1_000
  @default_await_timeout_ms 90_000
  @advertise_retry_ms 100
  @advertise_retry_max_ms 5_000

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @transient_refusals [
    :sync_ingest_queue_full,
    :sync_ingest_queue_busy,
    :sync_ingest_queue_unavailable
  ]

  @doc """
  Whether `reason` is, or wraps, a refusal the queue documents as transient
  (full, busy, unavailable): the same chunk can be admitted on a later attempt.
  """
  @spec transient_refusal?(term()) :: boolean()
  def transient_refusal?(reason) when reason in @transient_refusals, do: true

  def transient_refusal?(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.any?(&transient_refusal?/1)

  def transient_refusal?(_reason), do: false

  @doc """
  Admits one sync result chunk, or returns why it was not admitted.

  A refused chunk marks its run incomplete in `SyncRunLedger`, so a run missing
  a chunk never activates its source snapshot.

  Options:

    * `:caller_retries` - when `true`, a transient refusal (full, busy,
      unavailable) leaves `SyncRunLedger` alone because the caller retries the
      chunk itself (as an edge record is redelivered); any other refusal still
      marks the run. Defaults to `false`.
    * `:await_commit` - when `true`, waits until the chunk's coalesced batch
      commits and returns its per-chunk outcome (`:ok`,
      `{:deferred, :sync_run_incomplete}`, or `{:error, reason}`), or
      `:sync_ingest_queue_busy` / `:sync_ingest_queue_unavailable` if the await
      times out, the worker crashes or times out, or the queue stops before
      commit. Defaults to `false`.
    * `:await_timeout_ms` - call timeout in milliseconds when `:await_commit`
      is `true`. Defaults to `:sync_ingestor_await_timeout_ms` (or the queue's
      bounded default).
  """
  # The producer extracts the small ordering identity. It is already a bounded
  # ingestion worker; no JSON decode or database call occurs in queue callbacks.
  def enqueue(message, opts \\ []) do
    bytes = if is_binary(message), do: byte_size(message), else: 0

    if bytes > @max_bytes do
      emit(:rejected, %{count: 1, payload_bytes: bytes}, %{reason: :wire_payload_too_large})
      {:error, :sync_ingest_queue_full}
    else
      headers =
        case decode_results(message) do
          {:ok, updates} -> extract_sync_meta(updates)
          _ -> %{}
        end

      descriptor = %{
        bytes: bytes,
        key: run_key(headers),
        is_final: headers[:is_final] == true
      }

      await_commit = Keyword.get(opts, :await_commit, false)
      await_timeout_ms = Keyword.get(opts, :await_timeout_ms, await_commit_timeout_ms())

      case reserve_and_submit(
             Directory.whereis(queue_server()),
             descriptor,
             message,
             await_commit,
             await_timeout_ms
           ) do
        {:admission_error, reason} when reason in @transient_refusals ->
          if !Keyword.get(opts, :caller_retries, false), do: SyncRunLedger.reject(headers)
          {:error, reason}

        {:admission_error, reason} ->
          SyncRunLedger.reject(headers)
          {:error, reason}

        {:commit_result, result} ->
          result
      end
    end
  end

  # Both calls go to the one resolved pid: a reservation is held by the queue
  # that granted it.
  defp reserve_and_submit(nil, descriptor, _message, _await_commit, _await_timeout_ms),
    do: {:admission_error, not_admitted_reason(:sync_ingest_queue_unavailable, descriptor)}

  defp reserve_and_submit(_queue, descriptor, _message, true, await_timeout_ms)
       when is_integer(await_timeout_ms) and await_timeout_ms <= 0 do
    emit(:timeout, %{count: 1, payload_bytes: descriptor.bytes}, %{reason: :await_timeout})
    {:admission_error, :sync_ingest_queue_busy}
  end

  defp reserve_and_submit(queue, descriptor, message, await_commit, await_timeout_ms) do
    case reserve_slot(queue, descriptor) do
      {:ok, id} ->
        submit_reserved(queue, id, descriptor, message, await_commit, await_timeout_ms)

      {:admission_error, _reason} = error ->
        error
    end
  end

  defp reserve_slot(queue, descriptor) do
    case GenServer.call(queue, {:reserve, descriptor}, @call_timeout_ms) do
      {:ok, id} -> {:ok, id}
      {:error, reason} -> {:admission_error, reason}
    end
  catch
    :exit, {:timeout, _call} ->
      {:admission_error, not_admitted_reason(:sync_ingest_queue_busy, descriptor)}

    :exit, _reason ->
      {:admission_error, not_admitted_reason(:sync_ingest_queue_unavailable, descriptor)}
  end

  defp submit_reserved(queue, id, descriptor, message, false, _await_timeout_ms) do
    case GenServer.call(queue, {:submit, id, message}, @call_timeout_ms) do
      :ok -> {:commit_result, :ok}
      {:error, reason} -> {:admission_error, reason}
    end
  catch
    :exit, {:timeout, _call} ->
      {:admission_error, not_admitted_reason(:sync_ingest_queue_busy, descriptor)}

    :exit, _reason ->
      {:admission_error, not_admitted_reason(:sync_ingest_queue_unavailable, descriptor)}
  end

  defp submit_reserved(queue, id, descriptor, message, true, await_timeout_ms) do
    case GenServer.call(queue, {:submit_and_await, id, message}, await_timeout_ms) do
      {:error, reason} when reason in @transient_refusals -> {:admission_error, reason}
      result -> {:commit_result, result}
    end
  catch
    :exit, {:timeout, _call} ->
      emit(:timeout, %{count: 1, payload_bytes: descriptor.bytes}, %{reason: :await_timeout})
      {:admission_error, :sync_ingest_queue_busy}

    :exit, _reason ->
      emit(:coordinator_restart, %{count: 1, payload_bytes: descriptor.bytes}, %{
        reason: :lane_unavailable
      })

      {:admission_error, :sync_ingest_queue_unavailable}
  end

  # The queue records its own refusals; these are the ones it could not record.
  defp not_admitted_reason(reason, descriptor) do
    lane_reason =
      if reason == :sync_ingest_queue_busy, do: :admission_timeout, else: :lane_unavailable

    emit(:rejected, %{count: 1, payload_bytes: descriptor.bytes}, %{reason: lane_reason})
    reason
  end

  def ingest_sync_results(message), do: do_ingest_results(message)

  @impl true
  def init(opts) do
    opts = Keyword.merge(Application.get_env(:serviceradar_core, __MODULE__, []), opts)
    max_items = Keyword.get(opts, :max_items, @max_items)
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)

    if !(is_integer(max_items) and max_items > 0 and is_integer(max_bytes) and
           max_bytes > 0 and max_bytes <= @max_bytes and
           is_integer(coalesce_window_ms()) and coalesce_window_ms() >= 0 and
           is_integer(queue_max_chunks()) and queue_max_chunks() > 0) do
      raise ArgumentError, "invalid sync ingestion queue limits"
    end

    state = %{
      jobs: %{},
      pending: :queue.new(),
      bytes: 0,
      timer: nil,
      active: nil,
      task_supervisor: Keyword.get(opts, :task_supervisor, task_supervisor()),
      max_items: max_items,
      max_bytes: max_bytes,
      name: Keyword.get(opts, :name, __MODULE__),
      scope_monitor: nil,
      advertise_retry_ms: nil
    }

    {:ok, advertise(state)}
  end

  @impl true
  def handle_call({:reserve, %{bytes: bytes, key: key} = descriptor}, {owner, _}, state)
      when is_integer(bytes) and bytes > 0 and bytes <= @max_bytes do
    per_run = Enum.count(state.jobs, fn {_id, job} -> job.key == key end)

    if :erlang.external_size(key) > 4_096 or map_size(state.jobs) >= state.max_items or
         state.bytes + bytes > state.max_bytes or
         per_run >= max_per_run() do
      emit(:rejected, %{count: 1, payload_bytes: bytes}, %{reason: :sync_ingest_queue_full})
      {:reply, {:error, :sync_ingest_queue_full}, state}
    else
      id = make_ref()
      timer = Process.send_after(self(), {:reservation_expired, id}, 2_000)

      job = %{
        bytes: bytes,
        key: key,
        is_final: Map.get(descriptor, :is_final, false) == true,
        phase: :reserved,
        message: nil,
        monitor: Process.monitor(owner),
        timer: timer,
        waiter: nil
      }

      emit(:admitted, %{count: 1, payload_bytes: bytes})

      {:reply, {:ok, id},
       record_state(%{state | jobs: Map.put(state.jobs, id, job), bytes: state.bytes + bytes})}
    end
  end

  def handle_call({:reserve, _descriptor}, _from, state) do
    {:reply, {:error, :invalid_admission_descriptor}, state}
  end

  def handle_call({:submit, id, message}, _from, state) do
    case submit_job(state, id, message, nil) do
      {:ok, next_state} -> {:reply, :ok, next_state}
      :error -> {:reply, {:error, :sync_ingest_queue_full}, state}
    end
  end

  def handle_call({:submit_and_await, id, message}, from, state) do
    case submit_job(state, id, message, from) do
      {:ok, next_state} -> {:noreply, next_state}
      :error -> {:reply, {:error, :sync_ingest_queue_full}, state}
    end
  end

  defp submit_job(state, id, message, waiter) do
    bytes = if is_binary(message), do: byte_size(message), else: 0

    case state.jobs[id] do
      %{phase: :reserved, bytes: ^bytes} = job ->
        Process.cancel_timer(job.timer)
        Process.demonitor(job.monitor, [:flush])
        job = %{job | phase: :pending, message: message, timer: nil, monitor: nil, waiter: waiter}

        next_state = %{
          state
          | jobs: Map.put(state.jobs, id, job),
            pending: :queue.in(id, state.pending)
        }

        {:ok, maybe_flush(next_state)}

      _ ->
        :error
    end
  end

  @impl true
  def handle_info({:flush, token}, %{timer: {_ref, token}} = state),
    do: {:noreply, start_ingestion(%{state | timer: nil})}

  def handle_info({:flush, _stale}, state), do: {:noreply, state}

  def handle_info({:reservation_expired, id}, state) do
    case state.jobs[id] do
      %{phase: :reserved} -> {:noreply, release(state, [id])}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:worker_result, pid, result}, %{active: %{pid: pid} = active} = state),
    do: {:noreply, %{state | active: Map.put(active, :result, result)}}

  def handle_info({:worker_timeout, pid}, %{active: %{pid: pid} = active} = state) do
    emit(:timeout, %{count: 1}, %{reason: :execution_timeout})
    Process.exit(pid, :kill)
    {:noreply, %{state | active: Map.put(active, :timed_out, true)}}
  end

  def handle_info({:worker_timeout, _}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{active: %{ref: ref} = active} = state) do
    Process.cancel_timer(active.timer)
    state = %{state | active: nil}

    if reason == :normal and active.result != nil do
      %{results: results, outcomes: outcomes} = active.result
      accepted = Enum.all?(results, &accepted_result?/1)
      outcome = if(accepted, do: :accepted, else: :not_accepted)
      result = if(accepted, do: :committed, else: :execution_failed)
      duration_ms = System.monotonic_time(:millisecond) - active.started_at

      reply_waiters(state.jobs, active.ids, outcomes)

      emit(
        :completion,
        %{
          count: length(active.ids),
          outcome: outcome,
          duration_ms: duration_ms
        },
        %{result: result, outcome: outcome}
      )

      {:noreply, state |> release(active.ids) |> maybe_flush()}
    else
      if Map.get(active, :timed_out) != true do
        emit(:crash, %{count: 1}, %{reason: :worker_crash, exit_reason: bounded_reason(reason)})

        Logger.warning("Sync ingestion worker exited; retrying retained bounded batch",
          reason: inspect(reason)
        )
      end

      {awaited_ids, retry_ids} =
        Enum.split_with(active.ids, fn id ->
          match?(%{waiter: waiter} when not is_nil(waiter), state.jobs[id])
        end)

      reply_waiters(
        state.jobs,
        awaited_ids,
        Map.new(awaited_ids, &{&1, {:error, :sync_ingest_queue_busy}})
      )

      state = release(state, awaited_ids)
      pending = :queue.join(:queue.from_list(retry_ids), state.pending)
      {:noreply, arm(%{state | pending: pending})}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{scope_monitor: ref} = state),
    do: {:noreply, retry_advertise(%{state | scope_monitor: nil})}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    ids = for {id, %{monitor: monitor}} <- state.jobs, monitor == ref, do: id
    {:noreply, release(state, ids)}
  end

  def handle_info(:advertise, state), do: {:noreply, advertise(state)}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.jobs, fn
      {_id, %{waiter: waiter}} when not is_nil(waiter) ->
        safe_reply(waiter, {:error, :sync_ingest_queue_unavailable})

      _ ->
        :ok
    end)

    :ok
  end

  defp accepted_result?(:ok), do: true
  defp accepted_result?({:ok, _}), do: true
  defp accepted_result?({:deferred, _}), do: true
  defp accepted_result?(_), do: false

  defp reply_waiters(jobs, ids, outcomes) do
    Enum.each(ids, fn id ->
      case jobs[id] do
        %{waiter: waiter} when not is_nil(waiter) ->
          safe_reply(waiter, Map.fetch!(outcomes, id))

        _ ->
          :ok
      end
    end)
  end

  defp safe_reply(waiter, reply) do
    GenServer.reply(waiter, reply)
  catch
    _, _ -> :ok
  end

  defp advertise(%{name: nil} = state), do: state

  defp advertise(state) do
    case Directory.advertise(state.name, self()) do
      {:ok, scope} ->
        if state.advertise_retry_ms, do: Logger.info("Sync ingestion queue advertised again")
        %{state | scope_monitor: Process.monitor(scope), advertise_retry_ms: nil}

      :error ->
        retry_advertise(state)
    end
  end

  # Other replicas cannot reach the queue until it is advertised again; retry
  # with a capped backoff and log once per outage.
  defp retry_advertise(state) do
    retry_ms =
      case state.advertise_retry_ms do
        nil ->
          Logger.warning(
            "Sync ingestion queue directory is unavailable; other replicas cannot reach the queue until it is advertised again"
          )

          @advertise_retry_ms

        previous ->
          min(previous * 2, @advertise_retry_max_ms)
      end

    Process.send_after(self(), :advertise, retry_ms)
    %{state | advertise_retry_ms: retry_ms}
  end

  defp maybe_flush(state) do
    if :queue.len(state.pending) >= queue_max_chunks(),
      do: start_ingestion(invalidate_timer(state)),
      else: arm(state)
  end

  defp start_ingestion(%{active: active} = state) when not is_nil(active), do: arm(state)

  # A batch takes at most queue_max_chunks chunks from the front of pending. A
  # crashed batch is put back at the front, so its retry is the same chunks
  # rather than those plus everything that arrived while it ran -- a batch that
  # grows on every retry can outgrow its deadline and never finish.
  defp start_ingestion(state) do
    if :queue.is_empty(state.pending) do
      state
    else
      {ids, rest} = take_next_batch(state.pending, state.jobs, queue_max_chunks())
      entries = Enum.map(ids, &{&1, state.jobs[&1].message})
      owner = self()

      fun = fn ->
        decoded = Enum.map(entries, fn {id, message} -> {id, decode_results(message)} end)

        {valid_entries, decode_outcomes, decode_errors} =
          Enum.reduce(decoded, {[], %{}, []}, fn
            {id, {:ok, updates}}, {valid, outcomes, errs} ->
              {[{id, updates} | valid], outcomes, errs}

            {id, {:error, reason}}, {valid, outcomes, errs} ->
              Logger.warning("Sync result decode rejected: #{inspect(reason)}")
              emit(:rejected, %{count: 1}, %{reason: :malformed_payload})
              err = {:error, {:sync_decode, reason}}
              {valid, Map.put(outcomes, id, err), [err | errs]}
          end)

        valid_entries = Enum.reverse(valid_entries)
        decode_errors = Enum.reverse(decode_errors)

        result =
          WorkerBudget.run(
            WorkerBudget,
            :sync,
            fn ->
              {group_results, group_outcomes} =
                valid_entries
                |> group_entries_for_ingestion()
                |> Enum.reduce({[], decode_outcomes}, fn {group_ids, updates},
                                                         {results_acc, outcomes_acc} ->
                  outcome = ingest_updates(updates)

                  outcomes_acc =
                    Enum.reduce(group_ids, outcomes_acc, &Map.put(&2, &1, outcome))

                  {[outcome | results_acc], outcomes_acc}
                end)

              %{
                results: Enum.reverse(group_results, decode_errors),
                outcomes: group_outcomes
              }
            end
          )

        send(owner, {:worker_result, self(), result})
      end

      case Task.Supervisor.start_child(state.task_supervisor, fun) do
        {:ok, pid} ->
          timer =
            Process.send_after(self(), {:worker_timeout, pid}, batch_deadline_ms(length(ids)))

          record_state(%{
            state
            | pending: rest,
              active: %{
                ids: ids,
                pid: pid,
                ref: Process.monitor(pid),
                timer: timer,
                result: nil,
                started_at: System.monotonic_time(:millisecond)
              }
          })

        {:error, _} ->
          arm(state)
      end
    end
  catch
    :exit, _ -> arm(state)
  end

  # Drain non-final chunks of a multi-chunk sync run before its `is_final: true`
  # chunk so concurrent EventWriter deliveries do not activate a run ahead of
  # earlier chunks that are already queued or still arriving while this batch runs.
  defp take_next_batch(pending, jobs, max_chunks) do
    pending_ids = :queue.to_list(pending)

    runs_with_non_final =
      Enum.reduce(pending_ids, MapSet.new(), fn id, acc ->
        case jobs[id] do
          %{key: {source, run} = key, is_final: false}
          when is_binary(source) and source != "" and is_binary(run) and run != "" ->
            MapSet.put(acc, key)

          _ ->
            acc
        end
      end)

    {deferred_finals, ready} =
      Enum.split_with(pending_ids, fn id ->
        case jobs[id] do
          %{key: key, is_final: true} -> MapSet.member?(runs_with_non_final, key)
          _ -> false
        end
      end)

    case ready do
      [] ->
        {ids, rest_ids} = Enum.split(deferred_finals, max_chunks)
        {ids, :queue.from_list(rest_ids)}

      _ ->
        {ids, rest_ready} = Enum.split(ready, max_chunks)
        {ids, :queue.from_list(rest_ready ++ deferred_finals)}
    end
  end

  defp arm(%{timer: timer} = state) when not is_nil(timer), do: state

  defp arm(state) do
    if :queue.is_empty(state.pending) do
      state
    else
      token = make_ref()
      ms = max(coalesce_window_ms(), 0)
      %{state | timer: {Process.send_after(self(), {:flush, token}, ms), token}}
    end
  end

  defp invalidate_timer(%{timer: {ref, _}} = state) do
    Process.cancel_timer(ref)
    %{state | timer: nil}
  end

  defp invalidate_timer(state), do: state

  defp release(state, ids) do
    ids
    |> Enum.reduce(state, fn id, acc ->
      case Map.pop(acc.jobs, id) do
        {nil, _} ->
          acc

        {job, jobs} ->
          if is_reference(job.monitor), do: Process.demonitor(job.monitor, [:flush])
          if is_reference(job.timer), do: Process.cancel_timer(job.timer)
          %{acc | jobs: jobs, bytes: acc.bytes - job.bytes}
      end
    end)
    |> record_state()
  end

  defp record_state(state) do
    active_ids = if state.active, do: state.active.ids, else: []

    active_bytes =
      Enum.reduce(active_ids, 0, fn id, acc -> acc + (state.jobs[id] || %{bytes: 0}).bytes end)

    emit(:state, %{
      pending_count: map_size(state.jobs) - length(active_ids),
      pending_bytes: state.bytes - active_bytes,
      in_flight_count: length(active_ids),
      in_flight_bytes: active_bytes
    })

    state
  end

  defp run_key(meta), do: {meta[:sync_service_id], meta[:sync_run_id]}

  defp coalesce_window_ms do
    Application.get_env(:serviceradar_core, :sync_ingestor_coalesce_ms, 250)
  end

  defp queue_max_chunks do
    Application.get_env(:serviceradar_core, :sync_ingestor_queue_max_chunks, 10)
  end

  # The timeout is a budget per chunk: ingest time grows with the chunks in a
  # batch, so one fixed deadline would kill a healthy full batch on every retry.
  defp batch_deadline_ms(chunk_count) do
    Application.get_env(:serviceradar_core, :sync_ingestor_worker_timeout_ms, 120_000) *
      max(chunk_count, 1)
  end

  defp await_commit_timeout_ms do
    Application.get_env(
      :serviceradar_core,
      :sync_ingestor_await_timeout_ms,
      min(batch_deadline_ms(queue_max_chunks()) + 5_000, @default_await_timeout_ms)
    )
  end

  defp max_per_run do
    Application.get_env(:serviceradar_core, :sync_ingestor_max_per_run, 50)
  end

  defp queue_server do
    Application.get_env(:serviceradar_core, :sync_ingestor_queue_server, __MODULE__)
  end

  defp task_supervisor do
    Application.get_env(
      :serviceradar_core,
      :sync_ingestor_task_supervisor,
      ServiceRadar.SyncIngestor.TaskSupervisor
    )
  end

  defp group_entries_for_ingestion(entries) when is_list(entries) do
    entries
    |> deduplicate_entries()
    |> Enum.chunk_by(fn {_ids, updates} -> sync_batch_key(updates) end)
    |> Enum.map(fn group ->
      ids = Enum.flat_map(group, &elem(&1, 0))
      updates = Enum.flat_map(group, &elem(&1, 1))
      {ids, updates}
    end)
  end

  defp deduplicate_entries(entries) do
    {order, by_key} =
      Enum.reduce(entries, {[], %{}}, fn {id, updates}, {order, by_key} ->
        key = sync_chunk_key(updates)

        case by_key do
          %{^key => {ids, first_updates}} ->
            {order, Map.put(by_key, key, {[id | ids], first_updates})}

          _ ->
            {[key | order], Map.put(by_key, key, {[id], updates})}
        end
      end)

    order
    |> Enum.reverse()
    |> Enum.map(fn key ->
      {ids, updates} = Map.fetch!(by_key, key)
      {Enum.reverse(ids), updates}
    end)
  end

  defp sync_chunk_key(updates) do
    case extract_sync_meta(updates) do
      %{sync_run_id: run_id, chunk_index: chunk_index}
      when is_binary(run_id) and run_id != "" and is_integer(chunk_index) ->
        {run_id, chunk_index}

      _ ->
        make_ref()
    end
  end

  defp sync_batch_key(updates) do
    case extract_sync_meta(updates) do
      %{sync_service_id: source_id, sync_run_id: run_id}
      when is_binary(source_id) and source_id != "" and is_binary(run_id) and run_id != "" ->
        {:sync_run, source_id, run_id}

      _ ->
        :legacy
    end
  end

  defp ingest_updates(updates) do
    Logger.info("Processing sync results")
    Logger.info("Decoded #{length(updates)} sync updates")

    # DB connection's search_path determines the schema
    actor = SystemActor.system(:sync_ingestor)
    sync_meta = extract_sync_meta(updates)
    device_updates = strip_sync_control_updates(updates)
    control_failure = extract_sync_control_failure(updates)
    log_sync_progress("started", updates, sync_meta)
    if is_nil(control_failure), do: record_sync_start(updates, actor, sync_meta)
    result = ingest_device_updates(device_updates, actor)
    metas = updates |> Enum.map(fn update -> extract_sync_meta([update]) end) |> Enum.uniq()

    committed =
      case {result, control_failure} do
        {:ok, nil} ->
          SyncRunLedger.committed(metas)

        {:ok, failure} ->
          Enum.each(metas, &SyncRunLedger.reject/1)
          {:error, failure}

        {error, _} ->
          Enum.each(metas, &SyncRunLedger.reject/1)
          error
      end

    result = maybe_activate_source_snapshot(committed, updates, sync_meta, actor)
    Logger.info("SyncIngestor result: #{inspect(result)}")

    status = record_sync_status(updates, actor, result, sync_meta, control_failure)
    log_sync_progress("finished", updates, sync_meta, result)
    if committed == :ok, do: activate_late_completed_run(sync_meta, actor)

    handled_control_failure(result, control_failure, status)
  rescue
    error ->
      Logger.warning("Sync results ingestion failed: #{inspect(error)}")
      {:error, error}
  end

  defp handled_control_failure({:error, failure}, failure, :ok), do: :ok
  defp handled_control_failure(result, _control_failure, _status), do: result

  defp ingest_device_updates([], _actor), do: :ok

  defp ingest_device_updates(updates, actor),
    do: sync_ingestor().ingest_updates(updates, actor: actor, batch_concurrency: 1)

  @doc false
  def strip_sync_control_updates(updates) when is_list(updates) do
    Enum.reject(updates, &sync_control_update?/1)
  end

  def strip_sync_control_updates(_updates), do: []

  defp sync_control_update?(update) when is_map(update) do
    case Map.get(update, "_sync_control") || Map.get(update, :_sync_control) do
      value when is_binary(value) -> String.trim(value) != ""
      _ -> false
    end
  end

  defp sync_control_update?(_update), do: false

  @doc false
  def extract_sync_control_failure(updates) when is_list(updates) do
    Enum.find_value(updates, fn
      update when is_map(update) ->
        parse_sync_control_failure(
          Map.get(update, "_sync_control") || Map.get(update, :_sync_control)
        )

      _ ->
        nil
    end)
  end

  def extract_sync_control_failure(_updates), do: nil

  defp parse_sync_control_failure("collection_timeout" <> detail),
    do: sync_control_failure(:timeout, detail, "sync timed out")

  defp parse_sync_control_failure("collection_failed" <> detail),
    do: sync_control_failure(:failed, detail, "sync failed")

  defp parse_sync_control_failure(_control), do: nil

  defp sync_control_failure(kind, "", fallback), do: {kind, fallback}

  defp sync_control_failure(kind, ":" <> detail, fallback) do
    case String.trim(detail) do
      "" -> {kind, fallback}
      message -> {kind, message}
    end
  end

  defp sync_control_failure(_kind, _detail, _fallback), do: nil

  defp do_ingest_results(message) do
    case decode_results(message) do
      {:ok, updates} ->
        ingest_updates(updates)

      {:error, reason} ->
        Logger.warning("Sync results decode failed: #{inspect(reason)}")
        {:error, {:invalid_sync_results, reason}}
    end
  end

  defp record_sync_status(updates, actor, {:deferred, :sync_run_incomplete}, sync_meta, nil) do
    sync_service_id = sync_service_id(sync_meta)

    action_attrs = %{
      device_count: sync_device_count(strip_sync_control_updates(updates), sync_meta)
    }

    SyncRunLedger.with_open_newest_run(sync_meta, fn ->
      with_sync_service(sync_service_id, actor, fn source ->
        update_sync_source(source, actor, :sync_start, action_attrs, sync_service_id, "resuming")
      end)
    end)
  rescue
    error ->
      Logger.warning("Error recording deferred sync status: #{inspect(error)}")
      {:error, error}
  end

  defp record_sync_status(updates, actor, ingest_result, sync_meta, control_failure) do
    sync_service_id = sync_service_id(sync_meta)

    if should_record_sync_status?(sync_meta, control_failure) do
      device_count =
        case ingest_result do
          :ok ->
            sync_source_device_count(sync_service_id, sync_meta, updates)

          {:error, _} ->
            sync_device_count(strip_sync_control_updates(updates), sync_meta)
        end

      {action, action_attrs} = build_sync_finish(ingest_result, device_count)

      SyncRunLedger.with_newest_run(sync_meta, fn ->
        with_sync_service(sync_service_id, actor, fn source ->
          update_sync_source(source, actor, action, action_attrs, sync_service_id, "status")
        end)
      end)
    else
      :ok
    end
  rescue
    error ->
      Logger.warning("Error recording sync status: #{inspect(error)}")
      {:error, error}
  end

  defp record_sync_start(updates, actor, sync_meta) do
    sync_service_id = sync_service_id(sync_meta)

    if should_record_sync_start?(sync_meta) do
      action_attrs = %{device_count: sync_device_count(updates, sync_meta)}

      SyncRunLedger.with_open_newest_run(sync_meta, fn ->
        with_sync_service(sync_service_id, actor, fn source ->
          update_sync_source(source, actor, :sync_start, action_attrs, sync_service_id, "start")
        end)
      end)
    else
      :ok
    end
  rescue
    error ->
      Logger.warning("Error recording sync start: #{inspect(error)}")
  end

  defp with_sync_service(nil, _actor, _fun), do: :ok

  defp with_sync_service(sync_service_id, actor, fun) do
    # DB connection's search_path determines the schema
    case IntegrationSource.get_by_id(sync_service_id, actor: actor) do
      {:ok, source} ->
        fun.(source)

      {:error, reason} = error ->
        if not_found_error?(reason) do
          Logger.debug(
            "Could not find IntegrationSource #{sync_service_id} to record sync: #{inspect(reason)}"
          )

          :ok
        else
          Logger.warning(
            "Failed to load IntegrationSource #{sync_service_id} to record sync: #{inspect(reason)}"
          )

          error
        end
    end
  end

  defp not_found_error?(%Ash.Error.Query.NotFound{}), do: true

  defp not_found_error?(%Ash.Error.Invalid{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &not_found_error?/1)

  defp not_found_error?(_error), do: false

  defp update_sync_source(source, actor, action, action_attrs, sync_service_id, label) do
    # DB connection's search_path determines the schema
    source
    |> Ash.Changeset.for_update(action, action_attrs)
    |> Ash.update(actor: actor, return_notifications?: true)
    |> case do
      {:ok, _source, notifications} ->
        Logger.debug("Recorded sync #{label} for IntegrationSource #{sync_service_id}")
        {:ok, notifications}

      {:error, reason} = error ->
        Logger.warning(
          "Failed to record sync #{label} for #{sync_service_id}: #{inspect(reason)}"
        )

        error
    end
  end

  @doc false
  def build_sync_finish(ingest_result, device_count) do
    case ingest_result do
      :ok ->
        {:sync_success, %{result: :success, device_count: device_count}}

      {:error, reason} ->
        result = failure_result(reason)

        {:sync_failed,
         %{
           result: result,
           device_count: device_count,
           error_message: error_message(reason)
         }}
    end
  end

  defp failure_result({:timeout, _message}), do: :timeout
  defp failure_result({:failed, _message}), do: :failed

  defp failure_result(reason) do
    if reason in [:timeout, :timed_out] do
      :timeout
    else
      :failed
    end
  end

  defp error_message({_kind, message}) when is_binary(message) and message != "", do: message
  defp error_message({kind, _message}) when is_atom(kind), do: Atom.to_string(kind)
  defp error_message(reason) when is_binary(reason), do: reason
  defp error_message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_message(reason), do: inspect(reason)

  # Only the run's sync_meta names the IntegrationSource. A device's metadata
  # `sync_service_id` is a source scope that discovery producers also stamp
  # (the mapper writes its agent id there), so it is not an IntegrationSource id.
  defp sync_service_id(%{sync_service_id: id}) when is_binary(id) and id != "", do: id
  defp sync_service_id(_sync_meta), do: nil

  defp extract_sync_meta(updates) when is_list(updates) do
    Enum.reduce(updates, %{}, fn update, acc ->
      meta = update["sync_meta"] || update[:sync_meta] || %{}

      sync_service_id =
        acc[:sync_service_id] || get_string(meta, ["sync_service_id", :sync_service_id])

      sync_run_id =
        acc[:sync_run_id] || get_string(meta, ["sync_run_id", :sync_run_id])

      total_devices =
        select_max(acc[:total_devices], get_integer(meta, ["total_devices", :total_devices]))

      chunk_index =
        select_min(acc[:chunk_index], get_integer(meta, ["chunk_index", :chunk_index]))

      total_chunks =
        select_max(acc[:total_chunks], get_integer(meta, ["total_chunks", :total_chunks]))

      is_final = acc[:is_final] || get_bool(meta, ["is_final", :is_final])

      population =
        case get_map(meta, ["population", :population]) do
          value when map_size(value) > 0 -> value
          _ -> acc[:population]
        end

      %{
        sync_service_id: sync_service_id,
        sync_run_id: sync_run_id,
        total_devices: total_devices,
        chunk_index: chunk_index,
        total_chunks: total_chunks,
        is_final: is_final,
        population: population
      }
    end)
  end

  defp extract_sync_meta(_), do: %{}

  defp sync_device_count(updates, sync_meta) do
    case sync_meta do
      %{total_devices: total} when is_integer(total) and total >= 0 -> total
      _ -> length(updates)
    end
  end

  defp sync_source_device_count(sync_service_id, sync_meta, updates)
       when is_binary(sync_service_id) and sync_service_id != "" do
    case exact_population_count(sync_meta) do
      count when is_integer(count) ->
        count

      nil ->
        case Repo.query(
               """
               SELECT COUNT(DISTINCT d.uid)
               FROM platform.ocsf_devices AS d
               LEFT JOIN platform.device_identifiers AS di
                 ON di.device_id = d.uid
                AND di.identifier_type = 'integration_id'
               WHERE d.deleted_at IS NULL
                 AND COALESCE(d.metadata->>'sync_service_id', di.metadata->>'sync_service_id') = $1
               """,
               [sync_service_id]
             ) do
          {:ok, %{rows: [[count]]}} when is_integer(count) ->
            count

          _ ->
            sync_device_count(updates, sync_meta)
        end
    end
  rescue
    error ->
      Logger.debug("Could not count synced devices for #{sync_service_id}: #{inspect(error)}")
      sync_device_count(updates, sync_meta)
  end

  defp sync_source_device_count(_sync_service_id, sync_meta, updates) do
    sync_device_count(updates, sync_meta)
  end

  defp exact_population_count(%{population: population}) when is_map(population) do
    get_integer(population, ["distinct_source_ids", :distinct_source_ids])
  end

  defp exact_population_count(_sync_meta), do: nil

  defp should_record_sync_start?(sync_meta) do
    cond do
      is_map(sync_meta) and map_size(sync_meta) == 0 ->
        true

      match?(%{chunk_index: 0}, sync_meta) ->
        true

      match?(%{chunk_index: nil}, sync_meta) ->
        true

      is_map(sync_meta) ->
        false

      true ->
        true
    end
  end

  defp should_record_sync_status?(_sync_meta, {kind, _message}) when kind in [:timeout, :failed],
    do: true

  defp should_record_sync_status?(sync_meta, nil), do: should_record_sync_status?(sync_meta)

  defp should_record_sync_status?(sync_meta) do
    cond do
      is_map(sync_meta) and map_size(sync_meta) == 0 ->
        true

      match?(%{is_final: true}, sync_meta) ->
        true

      match?(%{total_chunks: 1}, sync_meta) ->
        true

      match?(%{chunk_index: nil}, sync_meta) ->
        true

      is_map(sync_meta) ->
        false

      true ->
        true
    end
  end

  defp get_string(map, keys) do
    Enum.find_value(keys, fn key ->
      case map do
        %{^key => value} when is_binary(value) -> value
        _ -> nil
      end
    end)
  end

  defp get_map(map, keys) do
    Enum.find_value(keys, %{}, fn key ->
      case map do
        %{^key => value} when is_map(value) -> value
        _ -> nil
      end
    end)
  end

  defp select_max(nil, value), do: value
  defp select_max(value, nil), do: value
  defp select_max(left, right), do: max(left, right)

  defp maybe_activate_source_snapshot(:ok, updates, %{is_final: true} = sync_meta, actor) do
    updates
    |> ArmisSourceSnapshot.activate(sync_meta, actor: actor)
    |> snapshot_activation_result()
  end

  defp maybe_activate_source_snapshot(result, _updates, _sync_meta, _actor), do: result

  # A run whose final chunk committed before an earlier chunk did is activated by the
  # chunk that completes it, and that run's status is recorded then.
  defp activate_late_completed_run(sync_meta, actor) do
    case ArmisSourceSnapshot.activate_completed_run(sync_meta, actor: actor) do
      {:activated, final_meta, activation} ->
        result = snapshot_activation_result(activation)

        Logger.info(
          "Sync run completed after its final chunk: " <>
            "sync_service_id=#{inspect(final_meta.sync_service_id)} " <>
            "sync_run_id=#{inspect(final_meta.sync_run_id)} result=#{inspect(result)}"
        )

        record_sync_status([], actor, result, final_meta, nil)

      :none ->
        :ok
    end
  rescue
    error ->
      Logger.warning("Late sync run activation failed: #{inspect(error)}")
      {:error, error}
  end

  defp snapshot_activation_result(activation) do
    case activation do
      :ok ->
        :ok

      {:error, :not_armis_source} ->
        :ok

      {:deferred, :sync_run_incomplete} ->
        emit(:incomplete_run, %{count: 1})
        {:deferred, :sync_run_incomplete}

      {:error, :sync_run_incomplete} ->
        emit(:incomplete_run, %{count: 1})
        {:error, {:source_snapshot_activation_failed, :sync_run_incomplete}}

      {:error, reason} ->
        {:error, {:source_snapshot_activation_failed, reason}}
    end
  end

  defp get_integer(map, keys) do
    Enum.find_value(keys, fn key ->
      case map do
        %{^key => value} -> normalize_integer(value)
        _ -> nil
      end
    end)
  end

  defp normalize_integer(value) when is_integer(value), do: value
  defp normalize_integer(value) when is_float(value), do: trunc(value)

  defp normalize_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, _} -> int
      _ -> nil
    end
  end

  defp normalize_integer(_value), do: nil

  defp get_bool(map, keys) do
    Enum.find_value(keys, fn key ->
      case map do
        %{^key => value} when is_boolean(value) -> value
        %{^key => value} when is_binary(value) -> value == "true"
        _ -> nil
      end
    end) || false
  end

  defp select_min(nil, value), do: value
  defp select_min(value, nil), do: value

  defp select_min(value, other) when is_integer(value) and is_integer(other),
    do: min(value, other)

  defp decode_results(nil), do: {:ok, []}

  defp decode_results(message) when is_binary(message) do
    case Jason.decode(message) do
      {:ok, updates} when is_list(updates) -> {:ok, updates}
      {:ok, _other} -> {:error, :unexpected_payload}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_results(_message), do: {:error, :unsupported_payload}

  defp log_sync_progress(stage, updates, sync_meta, result \\ nil) do
    Logger.info(
      "Sync ingestion #{stage}: " <>
        "sync_service_id=#{inspect(sync_meta[:sync_service_id])} " <>
        "sync_run_id=#{inspect(sync_meta[:sync_run_id])} " <>
        "chunk_index=#{inspect(sync_meta[:chunk_index])} " <>
        "total_chunks=#{inspect(sync_meta[:total_chunks])} " <>
        "is_final=#{inspect(sync_meta[:is_final])} " <>
        "update_count=#{length(updates)} " <>
        "total_devices=#{inspect(sync_meta[:total_devices])} " <>
        "result=#{inspect(result)}"
    )
  end

  defp sync_ingestor do
    Application.get_env(:serviceradar_core, :sync_ingestor, SyncIngestor)
  end

  defp emit(event, measurements, metadata \\ %{}) do
    RuntimeMetrics.record(:sync, event, Map.put(measurements, :reason, metadata[:reason]))

    :telemetry.execute(
      [:serviceradar, :admission_lane, event],
      measurements,
      Map.put(metadata, :lane, :sync)
    )
  end

  defp bounded_reason(reason) when reason in [:normal, :shutdown, :killed, :noproc], do: reason
  defp bounded_reason(_reason), do: :unexpected
end
