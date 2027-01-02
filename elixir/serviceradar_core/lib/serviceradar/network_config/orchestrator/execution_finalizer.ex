defmodule ServiceRadar.NetworkConfig.Orchestrator.ExecutionFinalizer do
  @moduledoc """
  Transactionally locks and finalizes parent `NcmExecution` records and handles
  canary-failure aborts for `TargetLifecycle`.
  """

  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.Repo

  @terminal_target_states [:completed, :failed, :rolled_back, :rollback_failed, :indeterminate]
  @canary_failure_states [:failed, :rolled_back, :rollback_failed, :indeterminate]

  def canary_failed?(targets) do
    Enum.any?(targets, &(&1.is_canary and &1.state in @canary_failure_states))
  end

  def halt_on_canary_failure(execution, targets, current_target, actor) do
    case Repo.transaction(fn ->
           with :ok <- fail_pending_targets(targets, actor),
                :ok <- finalize_execution_locked(execution.id, actor),
                {:ok, reloaded} <- NcmExecutionTarget.get_by_id(current_target.id, actor: actor) do
             reloaded
           else
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, reloaded} -> {:ok, reloaded}
      {:error, reason} -> {:error, reason}
    end
  end

  def fail_pending_targets(targets, actor) do
    targets
    |> Enum.filter(&(&1.state == :pending))
    |> Enum.reduce_while(:ok, fn t, :ok ->
      case NcmExecutionTarget.fail(t, %{last_error: "aborted: canary failed"}, actor: actor) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def settle_and_finalize(execution_id, actor, transition_fn)
      when is_binary(execution_id) and is_function(transition_fn, 0) do
    case Repo.transaction(fn ->
           with {:ok, settled} <- transition_fn.(),
                :ok <- finalize_execution_locked(execution_id, actor) do
             settled
           else
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, settled} -> {:ok, settled}
      {:error, reason} -> {:error, reason}
    end
  end

  def maybe_finalize_execution(execution_id, actor, _opts) do
    case Repo.transaction(fn ->
           case finalize_execution_locked(execution_id, actor) do
             :ok -> :ok
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp finalize_execution_locked(execution_id, actor) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "ncm_exec:" <> execution_id
    ])

    with {:ok, execution} <- NcmExecution.get_by_id(execution_id, actor: actor) do
      if execution.state in [:running, :paused] do
        finalize_active_execution(execution, actor)
      else
        :ok
      end
    end
  end

  defp finalize_active_execution(execution, actor) do
    with {:ok, targets} <-
           NcmExecutionTarget.list_summary_for_execution(execution.id, actor: actor),
         :ok <-
           if(canary_failed?(targets), do: fail_pending_targets(targets, actor), else: :ok),
         {:ok, targets} <-
           if(canary_failed?(targets),
             do: NcmExecutionTarget.list_summary_for_execution(execution.id, actor: actor),
             else: {:ok, targets}
           ) do
      cond do
        targets == [] or not Enum.all?(targets, &(&1.state in @terminal_target_states)) ->
          :ok

        canary_failed?(targets) ->
          wrap_ok(
            NcmExecution.fail(execution, %{error_summary: "canary target failed"}, actor: actor)
          )

        Enum.any?(targets, &(&1.state in @canary_failure_states)) ->
          wrap_ok(
            NcmExecution.fail(execution, %{error_summary: "one or more targets failed"},
              actor: actor
            )
          )

        true ->
          wrap_ok(NcmExecution.complete(execution, %{}, actor: actor))
      end
    end
  end

  defp wrap_ok({:ok, _}), do: :ok
  defp wrap_ok({:error, reason}), do: {:error, reason}
end
