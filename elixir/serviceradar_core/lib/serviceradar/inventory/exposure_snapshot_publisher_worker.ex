defmodule ServiceRadar.Inventory.ExposureSnapshotPublisherWorker do
  @moduledoc """
  Drains pending exposure snapshot scopes, one serial generation at a time.

  Replaces the per-device `ExposureSnapshotWorker` Oban fan-out, whose waiting
  jobs returned `{:snooze, 5}` millions of times against one deployment-wide
  serial lock. One execution acquires the session lock, adopts orphaned
  scopes and legacy-format queue rows, publishes due scopes oldest-first
  through the `ExposureSnapshotWorker` engine (completing without a
  generation any scope a newer complete generation already fulfilled), and
  exits when the table is quiet. No
  `{:snooze, _}` on this path: blocking states become bounded in-execution
  waits, and anything still blocked is picked up through the demand ensures
  (including the maintenance backstop) on a later pass.

  Uniqueness covers available/scheduled only: an executing row left by a
  crashed run never blocks the next ensure. The session advisory lock is the
  serializing mutex. A run that finds it held at startup exits quietly.
  If the engine loses the session lock or NATS connection mid-drain, the worker
  calls `ServiceRadar.Inventory.ExposureSnapshotScopes.requeue/2` and stops
  without charging a failure or claiming another scope.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 20,
    unique: [period: :infinity, fields: [:worker], states: [:available, :scheduled]]

  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.Inventory.ExposurePublicationPrepareWorker
  alias ServiceRadar.Inventory.ExposureSnapshotFinalizer, as: Finalizer
  alias ServiceRadar.Inventory.ExposureSnapshotScopes, as: Scopes
  alias ServiceRadar.Inventory.ExposureSnapshotState, as: State
  alias ServiceRadar.Inventory.ExposureSnapshotWorker, as: Engine
  alias ServiceRadar.Repo.DirectSession

  @lock_namespace 74_526
  @wait_check_ms 5_000
  @scan_interval_ms 500
  @default_completion_budget_ms 600_000
  @default_pipeline_budget_ms 300_000

  @impl Oban.Worker
  def new(args, opts) do
    queue = ServiceRadar.Inventory.ExposureRecoveryWorker.queue(:exposure_publication)
    super(args, Keyword.put(opts, :queue, queue))
  end

  @impl Oban.Worker
  def perform(%Oban.Job{id: id}) do
    if Destination.enabled?() do
      DirectSession.run(fn session ->
        case Postgrex.query!(session, "SELECT pg_try_advisory_lock($1, 0)", [@lock_namespace]).rows do
          [[false]] ->
            :ok

          [[true]] ->
            try do
              with :ok <- adopt_orphans() do
                drain(session, id, 0)
              end
            after
              release_session_lock(session)
            end
        end
      end)
    else
      :ok
    end
  end

  # Release re-entrant session advisory locks on PostgreSQL before DirectSession
  # closes the socket so a subsequent publisher pass cannot race against
  # server-side backend teardown.
  defp release_session_lock(session) do
    Postgrex.query(session, "SELECT pg_advisory_unlock_all()", [])
    :ok
  catch
    :exit, _ -> :ok
  end

  defp adopt_orphans do
    with {:ok, _swept} <- Scopes.sweep_legacy_queue() do
      Enum.each(Scopes.expired_publishing(), fn [id, scope, generation_id] ->
        adopt(id, scope, generation_id)
      end)
    end
  end

  defp adopt(id, _scope, nil), do: Scopes.requeue(id)

  defp adopt(id, _scope, generation_id) do
    case State.get(generation_id) do
      {:ok, %{"status" => "complete"}} ->
        Scopes.complete(id, generation_id)

      {:ok, %{"status" => "aborted"}} ->
        Scopes.requeue(id)

      {:ok, %{"status" => "publishing", "owner" => owner}} ->
        # Holding the session lock proves the recorded reader is gone, the
        # same proof the old per-scope jobs used before publishing.
        case State.abort(generation_id, owner, :reader_lost) do
          {:ok, :ok} -> Scopes.requeue(id)
          {:error, _} -> Scopes.requeue(id)
        end

      {:ok, _} ->
        # Published or finalizing: owned by the maintenance/finalizer
        # pipeline, not a stuck reader. Leave it; the backstop re-ensures
        # until its completion marks the scope complete.
        :ok

      {:error, _} ->
        Scopes.requeue(id)
    end
  end

  @doc false
  def drain(session, job_id, completed),
    do: drain(session, job_id, completed, System.monotonic_time(:millisecond))

  defp drain(session, job_id, completed, ready_at) do
    case Scopes.claim(job_id) do
      :none ->
        emit_drained(completed)
        :ok

      {:ok, %{id: id, scope_ord: scope}} ->
        case drive_scope(session, job_id, id, scope, ready_at) do
          {:ok, ready_at} -> drain(session, job_id, completed + 1, ready_at)
          {:exit, reason} -> exit_drain(completed, reason)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp exit_drain(completed, :quiet) do
    emit_drained(completed)
    :ok
  end

  defp exit_drain(completed, {:error, reason}) do
    emit_drained(completed)
    {:error, reason}
  end

  defp emit_drained(completed) do
    :telemetry.execute(
      [:serviceradar, :exposure, :snapshot, :publisher_drained],
      %{scopes: completed},
      %{}
    )
  end

  # A scope fulfilled by a newer complete generation needs no new
  # publication: complete it without a generation, serial order unchanged.
  # Nil scopes never report fulfilled (the query excludes them), so global
  # re-publication always publishes.
  defp drive_scope(session, job_id, id, scope, ready_at) do
    if Scopes.fulfilled_since_request?(id) do
      Scopes.complete_fulfilled(id)
      {:ok, ready_at}
    else
      drive_scope(session, job_id, id, scope, 0, ready_at)
    end
  end

  defp drive_scope(session, job_id, id, scope, waits, ready_at) do
    case Engine.publish_scope(session, scope) do
      {:ok, generation_id} ->
        Scopes.track_generation(id, generation_id)
        await_settlement(id, generation_id, ready_at)

      {:defer, :preparing} ->
        with :ok <- Scopes.defer_preparing(id),
             {:ok, _} <- %{} |> ExposurePublicationPrepareWorker.new() |> Oban.insert() do
          {:ok, ready_at}
        end

      {:defer, :wait} when waits < 3 ->
        case wait_while(&pipeline_busy?/0, pipeline_budget_ms()) do
          :ok ->
            drive_scope(session, job_id, id, scope, waits + 1, ready_at)

          :timeout ->
            Scopes.release(id)
            {:exit, :quiet}
        end

      {:defer, :wait} ->
        Scopes.release(id)
        {:exit, :quiet}

      {:error, reason}
      when reason in [:exposure_snapshot_lock_held, :not_connected, :connection_dead] ->
        stop_disconnected(id, job_id)

      {:error, {operation, {:error, reason}}}
      when operation in [
             :exposure_recovery_read,
             :exposure_recovery_stream,
             :exposure_recovery_publish
           ] and
             reason in [:not_connected, :connection_dead] ->
        stop_disconnected(id, job_id)

      {:error, reason} ->
        case Scopes.fail(id, reason) do
          :ok -> {:ok, ready_at}
          {:failed, _} -> {:ok, ready_at}
          {:dead, _} -> {:ok, ready_at}
          {:error, error} -> {:exit, {:error, error}}
        end
    end
  end

  # Losing the session lock or broker affects every subsequent scope. Leave
  # the due request for a healthy publisher, including during pod shutdown.
  defp stop_disconnected(id, job_id) do
    :ok = Scopes.requeue(id, job_id)
    {:exit, :quiet}
  end

  @doc """
  Loop-control settle: advances one scope whose generation the pass just
  published, without waiting for the maintenance tick. A drained generation
  returns `:advanced` after a clean page. Blocked work reports `:wait`, and the caller
  re-checks with the remaining budget while the tick backstop converges
  whatever outlives it. Returns `:done` when the scope reached a terminal
  row state.
  """
  def settle_scope(id, generation_id) do
    case State.get(generation_id) do
      {:ok, %{"status" => "complete"}} ->
        Scopes.complete(id, generation_id)
        :done

      {:ok, %{"status" => "aborted"}} ->
        fail_aborted(id)

      {:ok, generation} ->
        if steppable?(generation), do: settle_step(id, generation_id), else: :wait

      {:error, _} ->
        :wait
    end
  end

  # The old tick-driven wait, bounded the same way: re-check until the scope
  # settles, then release quietly on an exhausted budget so the backstop has
  # a path back while work remains. No check starts before `ready_at`, and
  # the returned deadline carries the scan pacing into the next scope.
  @doc false
  def await_settlement(id, generation_id, ready_at),
    do:
      await_settlement(
        id,
        generation_id,
        completion_budget_ms(),
        System.monotonic_time(:millisecond),
        ready_at
      )

  defp await_settlement(id, generation_id, budget_ms, started, ready_at) do
    Process.sleep(max(ready_at - System.monotonic_time(:millisecond), 0))
    checked = System.monotonic_time(:millisecond)

    case settle_scope(id, generation_id) do
      :done ->
        {:ok, checked + @scan_interval_ms}

      state when state in [:advanced, :wait] ->
        remaining = budget_ms - (System.monotonic_time(:millisecond) - started)
        delay = if state == :advanced, do: @scan_interval_ms, else: @wait_check_ms

        if remaining <= delay do
          Scopes.release(id)
          {:exit, :quiet}
        else
          await_settlement(id, generation_id, budget_ms, started, checked + delay)
        end
    end
  end

  # Recheck the drain before each page so repair dispatch stays on the
  # maintenance tick's cadence.
  defp steppable?(%{
         "status" => "finalizing",
         "receipts" => receipts,
         "manifest" => manifest,
         "pending" => pending,
         "repairs" => repairs
       }) do
    receipts == manifest and pending == %{} and repairs == []
  end

  defp steppable?(_generation), do: false

  defp settle_step(id, generation_id) do
    case Finalizer.step_with_progress(generation_id) do
      :advanced ->
        :advanced

      :ok ->
        case State.get(generation_id) do
          {:ok, %{"status" => "complete"}} ->
            Scopes.complete(id, generation_id)
            :done

          _ ->
            :wait
        end

      {:error, reason}
      when reason in [
             :exposure_snapshot_finalization_pending,
             :exposure_snapshot_repairs_pending,
             :exposure_snapshot_incomplete
           ] ->
        :wait

      {:error, :exposure_snapshot_input_missing} ->
        fail_aborted(id)

      {:error, _reason} ->
        :wait
    end
  end

  defp fail_aborted(id) do
    Scopes.fail(id, :exposure_snapshot_generation_aborted)
    Scopes.back_off_fleet()
    :done
  end

  defp pipeline_busy? do
    case State.active() do
      :none -> not settled_lanes?()
      {:ok, _} -> true
    end
  end

  defp settled_lanes? do
    not State.unsettled?()
  end

  # Budgets follow the `:exposure_snapshot_timeout_ms` precedent: application
  # config with production defaults, so a stuck pipeline bounds one pass.
  defp completion_budget_ms do
    Application.get_env(
      :serviceradar_core,
      :exposure_publisher_completion_budget_ms,
      @default_completion_budget_ms
    )
  end

  defp pipeline_budget_ms do
    Application.get_env(
      :serviceradar_core,
      :exposure_publisher_pipeline_budget_ms,
      @default_pipeline_budget_ms
    )
  end

  defp wait_while(fun, budget_ms),
    do: wait_while(fun, budget_ms, System.monotonic_time(:millisecond))

  defp wait_while(fun, budget_ms, started) do
    cond do
      not fun.() ->
        :ok

      System.monotonic_time(:millisecond) - started >= budget_ms ->
        :timeout

      true ->
        Process.sleep(@wait_check_ms)
        wait_while(fun, budget_ms, started)
    end
  end
end
