defmodule ServiceRadar.NetworkConfig.Orchestrator do
  @moduledoc """
  DBOS-style durable NCM execution orchestrator.

  Thin public facade coordinating:
  - `Orchestrator.ExecutionLauncher` — validation, RBAC, template snapshots, creation
  - `Orchestrator.TargetDispatcher` — credential sealing, deterministic checkpoints, retries
  - `Orchestrator.ResultReconciler` — relay correlation, backup ingest, verification, rollback
  - `Orchestrator.TargetLifecycle` — canary gating, deadlines, cancellation, finalization
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.ExecutionLauncher
  alias ServiceRadar.NetworkConfig.Orchestrator.ResultReconciler
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetDispatcher
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetLifecycle

  defdelegate deterministic_return_id(execution_id, target_id, phase, attempt \\ 1),
    to: TargetLifecycle

  defdelegate effective_timeout_seconds(execution, target), to: TargetLifecycle
  defdelegate dispatch_window_seconds(timeout_seconds), to: TargetLifecycle
  defdelegate return_deliverable?(return_id, opts \\ []), to: TargetLifecycle
  defdelegate eligible_targets(targets, execution), to: TargetLifecycle
  defdelegate wake_pending_targets(execution_id, opts \\ []), to: TargetLifecycle
  defdelegate cancel_execution_targets(execution_id, opts \\ []), to: TargetLifecycle

  defdelegate launch_execution(attrs, devices, opts \\ []), to: ExecutionLauncher
  defdelegate handle_relay_result(result, opts \\ []), to: ResultReconciler

  @doc "Called by AshOban `resume_checkpoint` trigger on `NcmExecutionTarget`."
  @spec resume_target_changeset(Ash.Changeset.t()) :: Ash.Changeset.t()
  def resume_target_changeset(changeset) do
    next_at = DateTime.shift(DateTime.utc_now(), second: 30)

    changeset
    |> Ash.Changeset.force_change_attribute(:next_run_at, next_at)
    |> Ash.Changeset.after_transaction(fn
      _cs, {:ok, target} ->
        case drive_target(target) do
          {:ok, updated} -> {:ok, updated}
          {:error, _reason} -> {:ok, target}
        end

      _cs, {:error, reason} ->
        {:error, reason}
    end)
  end

  @doc "Drive a single target one durable step forward according to parent execution state."
  @spec drive_target(NcmExecutionTarget.t(), keyword()) ::
          {:ok, NcmExecutionTarget.t()} | {:error, term()}
  def drive_target(%NcmExecutionTarget{} = target, opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))

    with {:ok, execution} <- NcmExecution.get_by_id(target.execution_id, actor: actor),
         {:ok, targets} <-
           NcmExecutionTarget.list_summary_for_execution(execution.id, actor: actor) do
      cond do
        execution.state in [:awaiting_approval, :paused] ->
          TargetLifecycle.unschedule_target(target, actor)

        execution.state in [:cancelled, :failed, :completed] ->
          TargetLifecycle.settle_interrupted_target(target, execution.state, actor)

        execution.state == :running and TargetLifecycle.canary_failed?(targets) and
            target.state == :pending ->
          TargetLifecycle.halt_on_canary_failure(execution, targets, target, actor)

        target.state == :pending ->
          if Enum.any?(eligible_targets(targets, execution), &(&1.id == target.id)) do
            TargetDispatcher.start_initial_phase(execution, target, opts)
          else
            {:ok, target}
          end

        target.state == :verifying ->
          if TargetLifecycle.canary_failed?(targets),
            do: TargetLifecycle.fail_pending_targets(targets, actor)

          ResultReconciler.verify_target(execution, target, opts)

        target.state in [:pre_backup, :executing, :post_backup, :rolling_back] ->
          if TargetLifecycle.canary_failed?(targets),
            do: TargetLifecycle.fail_pending_targets(targets, actor)

          TargetDispatcher.maybe_dispatch_current_phase(execution, target, opts)

        true ->
          {:ok, target}
      end
    end
  end
end
