defmodule ServiceRadar.NetworkConfig.Orchestrator.TargetDispatcher do
  @moduledoc """
  Persists phase checkpoints with deterministic `return_id`, guards active
  execution window deadlines (including indeterminate PubAck timeouts), and
  dispatches sealed commands built by `CommandBuilder` through
  `ReturnDispatcher`.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.CommandBuilder
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetLifecycle
  alias ServiceRadar.NetworkConfig.ReturnDispatcher

  require Logger

  @max_dispatch_attempts 3

  def preview_command(%NcmExecution{} = execution, %NcmExecutionTarget{} = target, opts) do
    with {:ok, assignment} <- CommandBuilder.resolve_assignment(execution, target, opts),
         {:ok, command, _deadline, _cred_meta} <-
           build_command(execution, target, assignment, opts) do
      {:ok, command}
    end
  end

  def start_initial_phase(%NcmExecution{} = execution, %NcmExecutionTarget{} = target, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    first_phase = TargetLifecycle.initial_phase_for(execution)
    attempt = target.attempt_count + 1

    return_id =
      TargetLifecycle.deterministic_return_id(execution.id, target.device_uid, first_phase, 1)

    op =
      TargetLifecycle.expected_operation_for(
        execution.kind,
        first_phase,
        %{},
        target.transport_used
      )

    meta =
      target.metadata
      |> Kernel.||(%{})
      |> Map.drop([
        "dispatched_return_id",
        "maybe_dispatched_return_id",
        "attempt_deadline_at",
        "credential_rule_id",
        "credential_remaining_fallbacks",
        "tried_credential_rule_ids"
      ])
      |> Map.merge(%{
        "expected_operation" => op,
        "config_kind" => TargetLifecycle.config_kind_for(execution, target),
        "phase_attempt" => 0
      })

    window_sec =
      TargetLifecycle.dispatch_window_seconds(
        TargetLifecycle.effective_timeout_seconds(execution, %{
          target
          | state: first_phase,
            metadata: meta
        })
      )

    next_at = DateTime.shift(DateTime.utc_now(), second: window_sec)

    transition_res =
      case first_phase do
        :pre_backup ->
          NcmExecutionTarget.begin_pre_backup(
            target,
            %{return_id: return_id, attempt_count: attempt, next_run_at: next_at, metadata: meta},
            actor: actor
          )

        :executing ->
          NcmExecutionTarget.begin_executing(
            target,
            %{return_id: return_id, attempt_count: attempt, next_run_at: next_at, metadata: meta},
            actor: actor
          )
      end

    with {:ok, checkpointed} <- transition_res do
      maybe_dispatch_current_phase(execution, checkpointed, opts)
    end
  end

  def maybe_dispatch_current_phase(
        %NcmExecution{} = execution,
        %NcmExecutionTarget{} = target,
        opts
      ) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    dispatcher = Keyword.get(opts, :dispatcher, &ReturnDispatcher.dispatch/4)
    return_id = target.return_id
    phase_attempt = get_in(target.metadata || %{}, ["phase_attempt"]) || 0
    already_dispatched? = get_in(target.metadata || %{}, ["dispatched_return_id"]) == return_id
    possibly_dispatched? = possibly_dispatched?(target, return_id)
    now = DateTime.utc_now()

    # Honor the original execution window deadline for both confirmed and
    # indeterminate (maybe_dispatched) publishes so a slow still-running script
    # cannot overlap with a retry or concurrent rollback return_id.
    active_deadline =
      if already_dispatched? or possibly_dispatched?,
        do: parse_attempt_deadline(target.metadata)

    with {:ok, fresh_execution} <- NcmExecution.get_by_id(execution.id, actor: actor) do
      cond do
        fresh_execution.state in [:cancelled, :failed, :completed] ->
          TargetLifecycle.settle_interrupted_target(target, fresh_execution.state, actor)

        fresh_execution.state != :running ->
          TargetLifecycle.unschedule_target(target, actor)

        is_nil(return_id) or return_id == "" ->
          TargetLifecycle.terminate_target_failure(
            fresh_execution,
            target,
            "missing_target_return_id",
            nil,
            actor,
            Keyword.put(opts, :allow_rollback?, target.state != :executing)
          )

        not is_nil(active_deadline) and DateTime.before?(now, active_deadline) ->
          reschedule_to_deadline(target, active_deadline, actor)

        mutating_gnmi_fenced?(fresh_execution, target) ->
          start_gnmi_reconciliation(fresh_execution, target, dispatcher, actor, opts)

        phase_attempt >= @max_dispatch_attempts and reconciling_dispatch?(target) ->
          settle_reconciliation_indeterminate(fresh_execution, target, actor)

        phase_attempt >= @max_dispatch_attempts ->
          reason =
            if possibly_dispatched?,
              do: "dispatch_timeout_exceeded",
              else: "dispatch_attempts_exceeded"

          TargetLifecycle.terminate_target_failure(
            fresh_execution,
            target,
            reason,
            nil,
            actor,
            Keyword.put(
              opts,
              :allow_rollback?,
              target.state != :executing or possibly_dispatched?
            )
          )

        true ->
          perform_dispatch(
            fresh_execution,
            target,
            return_id,
            phase_attempt + 1,
            dispatcher,
            actor,
            opts
          )
      end
    end
  end

  defp perform_dispatch(exec, target, return_id, attempt, dispatcher, actor, opts) do
    prior_possibly_dispatched? = possibly_dispatched?(target, return_id)

    with {:ok, assignment} <- tag_err(CommandBuilder.resolve_assignment(exec, target, opts), :pre),
         {:ok, command, deadline, cred_meta} <-
           tag_err(build_command(exec, target, assignment, opts), :pre),
         meta =
           (target.metadata || %{})
           |> Map.merge(cred_meta)
           |> Map.merge(%{
             "agent_id" => assignment.agent_id,
             "addon_instance" => assignment.addon_instance,
             "expected_operation" => command.operation,
             "config_kind" => command.config_kind,
             "phase_attempt" => attempt,
             "attempt_deadline_at" => DateTime.to_iso8601(deadline),
             "maybe_dispatched_return_id" => return_id
           }),
         is_mutating_gnmi =
           target.transport_used == "gnmi" and command.operation == "gnmi_set" and
             target.state in [:executing, :rolling_back],
         dispatch_attrs =
           build_dispatch_attrs(is_mutating_gnmi, target, return_id, meta, deadline),
         {:ok, persisted} <-
           tag_err(
             NcmExecutionTarget.record_dispatch(target, dispatch_attrs, actor: actor),
             :pre
           ),
         :ok <-
           tag_err(
             dispatcher.(
               assignment.agent_id,
               assignment.addon_instance,
               command,
               Keyword.take(opts, [:publisher, :request, :timeout])
             ),
             {:pub, persisted}
           ) do
      record_dispatched_if_unchanged(persisted, return_id, meta, deadline, actor)
    else
      {:error, :pre, reason} ->
        handle_dispatch_error(
          exec,
          target,
          attempt,
          reason,
          prior_possibly_dispatched?,
          false,
          actor,
          opts
        )

      {:error, {:pub, persisted}, reason} ->
        current_possibly_published? = not definite_unpublish_error?(reason)
        possibly_published? = prior_possibly_dispatched? or current_possibly_published?

        handle_dispatch_error(
          exec,
          persisted,
          attempt,
          reason,
          possibly_published?,
          current_possibly_published?,
          actor,
          opts
        )
    end
  end

  defp tag_err({:error, reason}, tag), do: {:error, tag, reason}
  defp tag_err(other, _tag), do: other

  defp handle_dispatch_error(
         exec,
         target,
         attempt,
         reason,
         possibly_published?,
         current_possibly_published?,
         actor,
         opts
       ) do
    Logger.warning("NCM target dispatch failed",
      target_id: target.id,
      phase: target.state,
      attempt: attempt,
      reason: inspect(reason)
    )

    existing_meta = target.metadata || %{}
    existing_deadline = parse_attempt_deadline(existing_meta)

    preserve_window? =
      current_possibly_published? and not is_nil(existing_deadline) and
        DateTime.before?(DateTime.utc_now(), existing_deadline)

    cond do
      preserve_window? ->
        retry_meta =
          existing_meta
          |> Map.put("phase_attempt", attempt)
          |> Map.put("maybe_dispatched_return_id", target.return_id)

        _ =
          NcmExecutionTarget.record_dispatch(
            target,
            %{metadata: retry_meta, next_run_at: existing_deadline},
            actor: actor
          )

        {:error, reason}

      reconciling_dispatch?(target) and
          (TargetLifecycle.permanent_dispatch_error?(reason) or attempt >= @max_dispatch_attempts) ->
        settle_reconciliation_indeterminate(exec, target, actor)

      mutating_gnmi_fenced?(exec, target) and possibly_published? ->
        dispatcher = Keyword.get(opts, :dispatcher, &ReturnDispatcher.dispatch/4)
        start_gnmi_reconciliation(exec, target, dispatcher, actor, opts)

      TargetLifecycle.permanent_dispatch_error?(reason) or attempt >= @max_dispatch_attempts ->
        allow_rollback? = target.state != :executing or possibly_published?

        TargetLifecycle.terminate_target_failure(
          exec,
          target,
          inspect(reason),
          nil,
          actor,
          Keyword.put(opts, :allow_rollback?, allow_rollback?)
        )

      true ->
        retry_meta =
          existing_meta
          |> Map.delete("attempt_deadline_at")
          |> Map.put("phase_attempt", attempt)
          |> maybe_put_maybe_dispatched(possibly_published?, target.return_id)

        _ =
          NcmExecutionTarget.record_dispatch(
            target,
            %{metadata: retry_meta, next_run_at: DateTime.shift(DateTime.utc_now(), second: 30)},
            actor: actor
          )

        {:error, reason}
    end
  end

  defp maybe_put_maybe_dispatched(meta, true, return_id),
    do: Map.put(meta, "maybe_dispatched_return_id", return_id)

  defp maybe_put_maybe_dispatched(meta, false, _return_id),
    do: Map.delete(meta, "maybe_dispatched_return_id")

  defp possibly_dispatched?(target, return_id) when is_binary(return_id) and return_id != "" do
    meta = target.metadata || %{}

    target.dispatched_return_id == return_id or
      meta["dispatched_return_id"] == return_id or
      meta["maybe_dispatched_return_id"] == return_id
  end

  defp possibly_dispatched?(_target, _return_id), do: false

  def start_gnmi_reconciliation(%NcmExecution{} = exec, %NcmExecutionTarget{} = target, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    dispatcher = Keyword.get(opts, :dispatcher, &ReturnDispatcher.dispatch/4)
    start_gnmi_reconciliation(exec, target, dispatcher, actor, opts)
  end

  defp reconciling_dispatch?(target),
    do: get_in(target.metadata || %{}, ["reconciling_dispatch"]) == true

  defp settle_reconciliation_indeterminate(exec, target, actor) do
    attrs = %{last_error: "dispatch_outcome_indeterminate"}

    TargetLifecycle.settle_and_finalize(exec.id, actor, fn ->
      if target.state == :rolling_back,
        do: NcmExecutionTarget.mark_rollback_failed(target, attrs, actor: actor),
        else: NcmExecutionTarget.mark_indeterminate(target, attrs, actor: actor)
    end)
  end

  defp mutating_gnmi_fenced?(exec, target) do
    meta = target.metadata || %{}

    target.transport_used == "gnmi" and
      exec.kind in [:script, :restore] and
      target.state in [:executing, :rolling_back] and
      not is_nil(target.dispatched_at) and
      target.dispatched_phase == Atom.to_string(target.state) and
      target.dispatched_return_id == target.return_id and
      meta["verify_rollback"] != true and
      meta["reconciling_dispatch"] != true
  end

  defp start_gnmi_reconciliation(exec, target, dispatcher, actor, opts) do
    rec_return =
      TargetLifecycle.deterministic_return_id(
        exec.id,
        target.device_uid,
        "#{target.state}_reconcile",
        1
      )

    rec_meta =
      TargetLifecycle.reset_phase_metadata(target, "gnmi_get", %{
        "reconciling_dispatch" => true,
        "config_kind" => "scoped_gnmi"
      })

    with {:ok, updated} <-
           NcmExecutionTarget.record_dispatch(
             target,
             %{return_id: rec_return, metadata: rec_meta, next_run_at: DateTime.utc_now()},
             actor: actor
           ) do
      perform_dispatch(exec, updated, rec_return, 1, dispatcher, actor, opts)
    end
  end

  defp parse_attempt_deadline(%{"attempt_deadline_at" => raw}) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_attempt_deadline(_), do: nil

  defp reschedule_to_deadline(
         %NcmExecutionTarget{next_run_at: next_run_at} = target,
         deadline,
         actor
       ) do
    if not is_nil(next_run_at) and DateTime.compare(next_run_at, deadline) != :lt,
      do: {:ok, target},
      else: NcmExecutionTarget.record_dispatch(target, %{next_run_at: deadline}, actor: actor)
  end

  defp build_dispatch_attrs(true, target, return_id, meta, deadline) do
    %{
      dispatched_return_id: return_id,
      dispatched_phase: Atom.to_string(target.state),
      dispatched_at: DateTime.utc_now(),
      metadata: meta,
      next_run_at: deadline
    }
  end

  defp build_dispatch_attrs(false, _target, _return_id, meta, deadline) do
    %{metadata: meta, next_run_at: deadline}
  end

  defp record_dispatched_if_unchanged(persisted, return_id, meta, attempt_deadline, actor) do
    attrs = %{
      metadata:
        meta
        |> Map.delete("maybe_dispatched_return_id")
        |> Map.put("dispatched_return_id", return_id),
      next_run_at: attempt_deadline
    }

    expected_deadline = Map.get(meta, "attempt_deadline_at")

    case NcmExecutionTarget.get_by_id(persisted.id, actor: actor) do
      {:ok,
       %NcmExecutionTarget{return_id: ^return_id, state: state, metadata: cur_meta} = current}
      when state == persisted.state ->
        if Map.get(cur_meta || %{}, "attempt_deadline_at") == expected_deadline do
          NcmExecutionTarget.record_dispatch(current, attrs, actor: actor)
        else
          {:ok, current}
        end

      {:ok, current} ->
        {:ok, current}

      {:error, _} ->
        NcmExecutionTarget.record_dispatch(persisted, attrs, actor: actor)
    end
  end

  defp build_command(execution, target, assignment, opts) do
    with {:ok, command, deadline, cred_meta} <-
           CommandBuilder.build_command(execution, target, assignment, opts) do
      maybe_put_capture_implicit_defaults(command, execution.metadata, deadline, cred_meta)
    end
  end

  defp maybe_put_capture_implicit_defaults(
         %{operation: "backup"} = command,
         %{"capture_implicit_defaults" => true},
         deadline,
         cred_meta
       ) do
    command = Map.put(command, :capture_implicit_defaults, true)

    with :ok <- ReturnDispatcher.validate_payload_size(command) do
      {:ok, command, deadline, cred_meta}
    end
  end

  defp maybe_put_capture_implicit_defaults(command, _metadata, deadline, cred_meta),
    do: {:ok, command, deadline, cred_meta}

  defp definite_unpublish_error?({:jetstream, _}), do: true
  defp definite_unpublish_error?(reason), do: TargetLifecycle.permanent_dispatch_error?(reason)
end
