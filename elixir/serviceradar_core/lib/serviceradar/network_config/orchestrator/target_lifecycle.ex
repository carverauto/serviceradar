defmodule ServiceRadar.NetworkConfig.Orchestrator.TargetLifecycle do
  @moduledoc """
  Shared lifecycle constants, deterministic `return_id` derivation, canary &
  concurrency eligibility, deadline calculation, and parent-execution
  finalization for NCM durable executions.
  """

  alias Ash.Error.Invalid
  alias Ash.Error.Query.NotFound
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.CapabilitiesProbe
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.DispatchErrors
  alias ServiceRadar.NetworkConfig.Orchestrator.ExecutionFinalizer
  alias ServiceRadar.NetworkConfig.Orchestrator.GnmiPayloads
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetDispatcher

  @terminal_target_states [:completed, :failed, :rolled_back, :rollback_failed, :indeterminate]
  @canary_failure_states [:failed, :rolled_back, :rollback_failed, :indeterminate]
  @in_flight_states [:pre_backup, :executing, :post_backup, :verifying, :rolling_back]
  @dispatch_states [:pre_backup, :executing, :post_backup, :rolling_back]
  @dispatch_grace_seconds 60

  def terminal_target_states, do: @terminal_target_states
  def canary_failure_states, do: @canary_failure_states
  def in_flight_states, do: @in_flight_states

  @spec deterministic_return_id(String.t(), String.t(), atom() | String.t(), non_neg_integer()) ::
          String.t()
  def deterministic_return_id(execution_id, target_id, phase, attempt \\ 1) do
    raw = "#{execution_id}:#{target_id}:#{phase}:#{attempt}"
    digest = :sha256 |> :crypto.hash(raw) |> Base.encode16(case: :lower) |> binary_part(0, 24)
    "ncm-#{digest}"
  end

  @spec effective_timeout_seconds(NcmExecution.t(), NcmExecutionTarget.t()) :: pos_integer()
  def effective_timeout_seconds(%NcmExecution{} = execution, %NcmExecutionTarget{} = target) do
    op =
      get_in(target.metadata || %{}, ["expected_operation"]) ||
        expected_operation_for(execution.kind, target.state, target.metadata || %{})

    raw =
      case op do
        op when op in ["script", "diagnostic"] ->
          get_in(execution.metadata || %{}, ["template_snapshot", "timeout_seconds"]) ||
            get_in(execution.metadata || %{}, ["timeout_seconds"])

        _ ->
          get_in(execution.metadata || %{}, ["timeout_seconds"])
      end

    cond do
      is_integer(raw) and raw > 0 -> raw
      op == "script" -> 90
      true -> 60
    end
  end

  @spec dispatch_window_seconds(pos_integer()) :: pos_integer()
  def dispatch_window_seconds(timeout_seconds)
      when is_integer(timeout_seconds) and timeout_seconds > 0 do
    max(timeout_seconds + @dispatch_grace_seconds, 120)
  end

  @doc "Check whether a queued NCM `return_id` is still deliverable for an active execution target."
  @spec return_deliverable?(String.t(), keyword()) :: :ok | :reject | :retry
  def return_deliverable?(return_id, opts \\ []) when is_binary(return_id) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))

    case NcmExecutionTarget.get_by_return_id(return_id, actor: actor) do
      {:ok, %NcmExecutionTarget{state: state}} when state in @terminal_target_states ->
        :reject

      {:ok, %NcmExecutionTarget{} = target} ->
        case NcmExecution.get_by_id(target.execution_id, actor: actor) do
          {:ok, %NcmExecution{state: :running}} when target.state in @dispatch_states ->
            :ok

          {:ok, %NcmExecution{state: :running}} ->
            :reject

          {:ok, %NcmExecution{state: exec_state}}
          when exec_state in [:cancelled, :failed, :completed] ->
            :reject

          {:ok, %NcmExecution{state: exec_state}}
          when exec_state in [:paused, :awaiting_approval, :pending] ->
            requeue_paused_return(target, actor)

          {:error, %NotFound{}} ->
            :reject

          {:error, %Invalid{errors: [%NotFound{}]}} ->
            :reject

          _ ->
            :retry
        end

      {:error, %NotFound{}} ->
        :reject

      {:error, %Invalid{errors: [%NotFound{}]}} ->
        :reject

      _ ->
        :retry
    end
  end

  @doc "Select eligible next targets respecting canary gating and bounded concurrency."
  @spec eligible_targets([NcmExecutionTarget.t()], NcmExecution.t()) :: [NcmExecutionTarget.t()]
  def eligible_targets(targets, %NcmExecution{} = execution) do
    if canary_failed?(targets) do
      []
    else
      in_flight = Enum.count(targets, &(&1.state in @in_flight_states))
      slots = max(execution.max_concurrency - in_flight, 0)
      canaries = Enum.filter(targets, & &1.is_canary)
      canaries_passed? = canaries == [] or Enum.all?(canaries, &(&1.state == :completed))

      pending =
        targets
        |> Enum.filter(&(&1.state == :pending))
        |> Enum.filter(fn t -> canaries_passed? or t.is_canary end)

      Enum.take(pending, slots)
    end
  end

  @doc "Wake non-terminal targets immediately after an execution is approved or resumed."
  @spec wake_pending_targets(String.t(), keyword()) :: :ok | {:error, term()}
  def wake_pending_targets(execution_id, opts \\ []) when is_binary(execution_id) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    now = DateTime.utc_now()

    with {:ok, targets} <-
           NcmExecutionTarget.list_summary_for_execution(execution_id, actor: actor) do
      targets
      |> Enum.reject(&(&1.state in @terminal_target_states))
      |> Enum.reduce_while(:ok, fn target, :ok ->
        case NcmExecutionTarget.record_dispatch(target, %{next_run_at: now}, actor: actor) do
          {:ok, _} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  @doc "Settle all non-terminal targets when a parent execution is cancelled."
  @spec cancel_execution_targets(String.t(), keyword()) :: :ok
  def cancel_execution_targets(execution_id, opts \\ []) when is_binary(execution_id) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))

    case NcmExecutionTarget.list_summary_for_execution(execution_id, actor: actor) do
      {:ok, targets} ->
        Enum.each(targets, fn target ->
          _ = settle_interrupted_target(target, :cancelled, actor)
        end)

      _ ->
        :ok
    end

    :ok
  end

  defdelegate canary_failed?(targets), to: ExecutionFinalizer

  defdelegate halt_on_canary_failure(execution, targets, current_target, actor),
    to: ExecutionFinalizer

  defdelegate fail_pending_targets(targets, actor), to: ExecutionFinalizer
  defdelegate settle_and_finalize(execution_id, actor, transition_fn), to: ExecutionFinalizer
  defdelegate maybe_finalize_execution(execution_id, actor, opts), to: ExecutionFinalizer

  def initial_phase_for(%NcmExecution{kind: :backup}), do: :executing
  def initial_phase_for(%NcmExecution{kind: :diagnostic}), do: :executing
  def initial_phase_for(%NcmExecution{kind: :restore}), do: :pre_backup

  def initial_phase_for(%NcmExecution{kind: :script, metadata: meta}) do
    if get_in(meta || %{}, ["pre_backup"]) == false, do: :executing, else: :pre_backup
  end

  def expected_operation_for(kind, state, metadata \\ %{}, transport \\ "ssh")

  def expected_operation_for(kind, state, metadata, "gnmi"),
    do: GnmiPayloads.expected_gnmi_operation(kind, state, metadata)

  def expected_operation_for(_kind, :pre_backup, _meta, _t), do: "backup"
  def expected_operation_for(_kind, :post_backup, _meta, _t), do: "backup"
  def expected_operation_for(_kind, :rolling_back, %{"verify_rollback" => true}, _t), do: "backup"
  def expected_operation_for(_kind, :rolling_back, _meta, _t), do: "rollback"
  def expected_operation_for(:backup, :executing, _meta, _t), do: "backup"
  def expected_operation_for(:diagnostic, :executing, _meta, _t), do: "diagnostic"
  def expected_operation_for(:script, :executing, _meta, _t), do: "script"
  def expected_operation_for(:restore, :executing, _meta, _t), do: "rollback"

  def config_kind_for(_exec, %{
        transport_used: "gnmi",
        metadata: %{"reconciling_dispatch" => true}
      }), do: "scoped_gnmi"

  def config_kind_for(_exec, %{transport_used: "gnmi", state: s})
      when s in [:pre_backup, :post_backup, :rolling_back],
      do: "scoped_gnmi"

  def config_kind_for(%NcmExecution{kind: k}, %{transport_used: "gnmi"})
      when k in [:script, :restore], do: "scoped_gnmi"

  def config_kind_for(
        %NcmExecution{kind: :backup, metadata: meta},
        %{transport_used: "gnmi"} = target
      ) do
    paths =
      case target.rollback_paths do
        [_ | _] = list -> Enum.map(list, &(&1["path"] || &1[:path] || &1))
        _ -> Map.get(meta || %{}, "gnmi_paths") || ["/"]
      end

    if paths == ["/"], do: Map.get(meta || %{}, "config_kind") || "running", else: "scoped_gnmi"
  end

  def config_kind_for(%NcmExecution{kind: kind}, _target) when kind in [:script, :diagnostic],
    do: "running"

  def config_kind_for(exec, target),
    do:
      get_in(target.metadata || %{}, ["config_kind"]) ||
        get_in(exec.metadata || %{}, ["config_kind"]) || "running"

  def unschedule_target(%NcmExecutionTarget{next_run_at: nil} = target, _actor), do: {:ok, target}

  def unschedule_target(%NcmExecutionTarget{} = target, actor) do
    with {:ok, updated} <-
           NcmExecutionTarget.record_dispatch(target, %{next_run_at: nil}, actor: actor) do
      reconcile_unscheduled_target(updated, actor)
    end
  end

  def settle_interrupted_target(%NcmExecutionTarget{state: state} = target, _exec_state, actor)
      when state in @terminal_target_states do
    unschedule_target(target, actor)
  end

  def settle_interrupted_target(
        %NcmExecutionTarget{state: :rolling_back} = target,
        exec_state,
        actor
      ) do
    NcmExecutionTarget.mark_rollback_failed(
      target,
      %{last_error: "execution #{exec_state}"},
      actor: actor
    )
  end

  def settle_interrupted_target(%NcmExecutionTarget{} = target, exec_state, actor) do
    NcmExecutionTarget.fail(target, %{last_error: "execution #{exec_state}"}, actor: actor)
  end

  def rollback_eligible?(%NcmExecution{} = execution, %NcmExecutionTarget{} = target) do
    execution.state in [:running, :paused] and
      execution.rollback_on_failure == true and
      is_binary(target.pre_revision_id) and
      target.state in [:executing, :post_backup, :verifying]
  end

  def checkpoint_rollback(
        %NcmExecution{} = execution,
        %NcmExecutionTarget{} = target,
        reason,
        actor,
        base_meta \\ nil
      ) do
    rb_return = deterministic_return_id(target.execution_id, target.device_uid, :rolling_back, 1)
    rb_op = if target.transport_used == "gnmi", do: "gnmi_set", else: "rollback"

    meta =
      (base_meta || target.metadata || %{})
      |> reset_phase_metadata(rb_op)
      |> Map.delete("verify_rollback")

    next_run_at = if execution.state == :running, do: DateTime.utc_now()

    with {:ok, rolling} <-
           NcmExecutionTarget.begin_rollback(
             target,
             %{
               return_id: rb_return,
               attempt_count: target.attempt_count + 1,
               last_error: reason,
               next_run_at: next_run_at,
               metadata: meta
             },
             actor: actor
           ) do
      if is_nil(next_run_at),
        do: reconcile_unscheduled_target(rolling, actor),
        else: {:ok, rolling}
    end
  end

  def terminate_target_failure(execution, target, error_msg, trace, actor, opts) do
    next_meta = Keyword.get(opts, :metadata, target.metadata || %{})

    if Keyword.get(opts, :allow_rollback?, true) and rollback_eligible?(execution, target) do
      with {:ok, rolling} <- checkpoint_rollback(execution, target, error_msg, actor, next_meta) do
        if is_nil(rolling.next_run_at),
          do: {:ok, rolling},
          else: TargetDispatcher.maybe_dispatch_current_phase(execution, rolling, opts)
      end
    else
      if get_in(target.metadata || %{}, ["probe_capabilities"]) == true do
        _ =
          CapabilitiesProbe.record_relay_probe_result(
            target,
            %{"status" => "failed", "error" => error_msg},
            actor,
            opts
          )
      end

      attrs =
        if is_binary(trace),
          do: %{last_error: error_msg, redacted_trace: trace, metadata: next_meta},
          else: %{last_error: error_msg, metadata: next_meta}

      settle_and_finalize(execution.id, actor, fn ->
        if target.state == :rolling_back do
          NcmExecutionTarget.mark_rollback_failed(target, attrs, actor: actor)
        else
          NcmExecutionTarget.fail(target, attrs, actor: actor)
        end
      end)
    end
  end

  defdelegate permanent_dispatch_error?(reason), to: DispatchErrors, as: :permanent?

  @dropped_phase_keys ~w(
    dispatched_return_id maybe_dispatched_return_id attempt_deadline_at
    credential_rule_id credential_remaining_fallbacks tried_credential_rule_ids
  )

  def reset_phase_metadata(target_or_meta, expected_op, extra \\ %{})

  def reset_phase_metadata(%NcmExecutionTarget{metadata: meta}, expected_op, extra),
    do: reset_phase_metadata(meta || %{}, expected_op, extra)

  def reset_phase_metadata(meta, expected_op, extra) when is_map(meta) do
    meta
    |> Map.drop(@dropped_phase_keys)
    |> Map.merge(Map.merge(%{"expected_operation" => expected_op, "phase_attempt" => 0}, extra))
  end

  def validate_pre_backup_for_rollback(
        %NcmExecution{kind: :script, rollback_on_failure: true} = execution,
        %NcmExecutionTarget{} = target,
        rev_id,
        opts
      ) do
    rb_return = deterministic_return_id(execution.id, target.device_uid, :rolling_back, 1)
    rb_op = if target.transport_used == "gnmi", do: "gnmi_set", else: "rollback"
    meta = target |> reset_phase_metadata(rb_op) |> Map.delete("verify_rollback")

    rb_target = %{
      target
      | state: :rolling_back,
        pre_revision_id: rev_id,
        return_id: rb_return,
        metadata: meta
    }

    case TargetDispatcher.preview_command(execution, rb_target, opts) do
      {:ok, _cmd} ->
        :ok

      {:error, :payload_too_large} ->
        {:error, {:rollback_ineligible, :rollback_payload_too_large}}

      {:error, {:restore_payload_too_large, _}} ->
        {:error, {:rollback_ineligible, :rollback_payload_too_large}}

      {:error, reason} ->
        if(permanent_dispatch_error?(reason),
          do: {:error, {:rollback_ineligible, reason}},
          else: {:error, reason}
        )
    end
  end

  def validate_pre_backup_for_rollback(_execution, _target, _rev_id, _opts), do: :ok

  defp requeue_paused_return(%NcmExecutionTarget{state: state} = target, actor)
       when state in @dispatch_states do
    meta =
      (target.metadata || %{})
      |> Map.drop(~w(dispatched_return_id maybe_dispatched_return_id attempt_deadline_at))
      |> Map.put("phase_attempt", 0)

    case NcmExecutionTarget.record_dispatch(target, %{metadata: meta, next_run_at: nil},
           actor: actor
         ) do
      {:ok, updated} ->
        _ = reconcile_unscheduled_target(updated, actor)
        :reject

      {:error, _reason} ->
        :retry
    end
  end

  defp requeue_paused_return(_target, _actor), do: :reject

  defp reconcile_unscheduled_target(%NcmExecutionTarget{state: state} = updated, _actor)
       when state in @terminal_target_states, do: {:ok, updated}

  defp reconcile_unscheduled_target(%NcmExecutionTarget{} = updated, actor) do
    case NcmExecution.get_by_id(updated.execution_id, actor: actor) do
      {:ok, %NcmExecution{state: :running}} ->
        NcmExecutionTarget.record_dispatch(updated, %{next_run_at: DateTime.utc_now()},
          actor: actor
        )

      {:ok, _} ->
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
