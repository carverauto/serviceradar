defmodule ServiceRadar.NetworkConfig.Orchestrator.ResultReconciler do
  @moduledoc """
  Correlates verified `record-relay:v1` payloads to `NcmExecutionTarget`
  checkpoints by `return_id`, ingests verbatim backups before advancing state,
  drives post-mutation verification, and orchestrates inline rollback with
  post-restore backup verification.
  """

  alias Ash.Error.Invalid
  alias Ash.Error.Query.NotFound
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.Ingest
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetDispatcher
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetLifecycle
  alias ServiceRadar.NetworkConfig.Revision

  @doc """
  Handle a reassembled, origin-attested, SHA-256-verified `record-relay:v1`
  payload from `serviceradar-ncm-chasm`.
  """
  @spec handle_relay_result(map(), keyword()) :: :ok | {:error, term()}
  def handle_relay_result(result, opts \\ []) when is_map(result) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    return_id = Map.get(result, "return_id")

    if is_binary(return_id) and return_id != "" do
      handle_addressed_result(return_id, result, actor, opts)
    else
      {:error, :rejected}
    end
  end

  def verify_target(%NcmExecution{} = execution, %NcmExecutionTarget{} = target, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))

    verified? =
      case execution.kind do
        :restore ->
          is_binary(target.post_revision_id) and
            target.post_revision_id == execution.restore_revision_id

        _ ->
          is_binary(target.post_revision_id)
      end

    if verified? do
      with {:ok, completed} <-
             NcmExecutionTarget.complete(
               target,
               %{post_revision_id: target.post_revision_id},
               actor: actor
             ),
           :ok <- TargetLifecycle.maybe_finalize_execution(execution.id, actor, opts) do
        {:ok, completed}
      end
    else
      handle_verification_failure(execution, target, actor, opts)
    end
  end

  defp handle_verification_failure(execution, target, actor, opts) do
    if execution.state == :running and execution.rollback_on_failure and
         is_binary(target.pre_revision_id) do
      with :ok <-
             initiate_rollback(
               execution,
               target,
               "post_backup_verification_failed",
               actor,
               opts
             ) do
        NcmExecutionTarget.get_by_id(target.id, actor: actor)
      end
    else
      with {:ok, failed} <-
             NcmExecutionTarget.fail(
               target,
               %{last_error: "post_backup_verification_failed"},
               actor: actor
             ),
           :ok <- TargetLifecycle.maybe_finalize_execution(execution.id, actor, opts) do
        {:ok, failed}
      end
    end
  end

  defp handle_addressed_result(return_id, result, actor, opts) do
    case NcmExecutionTarget.get_by_return_id(return_id, actor: actor) do
      {:ok, %NcmExecutionTarget{} = target} ->
        if target.state in TargetLifecycle.terminal_target_states() do
          TargetLifecycle.maybe_finalize_execution(target.execution_id, actor, opts)
        else
          with {:ok, execution} <- NcmExecution.get_by_id(target.execution_id, actor: actor),
               :ok <- verify_result_matches_target(execution, target, result) do
            apply_verified_result(execution, target, result, actor, opts)
          end
        end

      {:error, %NotFound{}} ->
        {:error, :rejected}

      {:error, %Invalid{errors: [%NotFound{}]}} ->
        {:error, :rejected}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp verify_result_matches_target(execution, target, result) do
    expected_op =
      get_in(target.metadata || %{}, ["expected_operation"]) ||
        TargetLifecycle.expected_operation_for(execution.kind, target.state, target.metadata)

    expected_kind =
      get_in(target.metadata || %{}, ["config_kind"]) ||
        TargetLifecycle.config_kind_for(execution, target)

    expected_agent = get_in(target.metadata || %{}, ["agent_id"])
    expected_instance = get_in(target.metadata || %{}, ["addon_instance"])
    attested_agent = Map.get(result, "attested_agent_id")
    attested_instance = Map.get(result, "attested_addon_instance")

    cond do
      Map.get(result, "device_uid") != target.device_uid ->
        {:error, :rejected}

      Map.get(result, "operation") != expected_op ->
        {:error, :rejected}

      Map.get(result, "vendor_syntax") != target.vendor_syntax ->
        {:error, :rejected}

      expected_op == "backup" and Map.get(result, "config_kind") != expected_kind ->
        {:error, :rejected}

      is_binary(expected_agent) and is_binary(attested_agent) and
          attested_agent != expected_agent ->
        {:error, :rejected}

      is_binary(expected_instance) and is_binary(attested_instance) and
          attested_instance != expected_instance ->
        {:error, :rejected}

      true ->
        :ok
    end
  end

  defp apply_verified_result(execution, target, result, actor, opts) do
    status = Map.get(result, "status")
    body = Map.get(result, "body", "")
    trace = Map.get(result, "trace_redacted") || ""
    err = Map.get(result, "error")
    operation = Map.get(result, "operation")

    cond do
      status != "succeeded" ->
        handle_failed_phase(execution, target, err, trace, actor, opts)

      operation == "backup" ->
        with {:ok, rev_id} <- ingest_backup_result(target, result, actor, opts) do
          advance_after_backup(execution, target, rev_id, body, trace, actor, opts)
        end

      target.state == :executing and execution.kind == :diagnostic ->
        with {:ok, _} <-
               NcmExecutionTarget.complete(
                 target,
                 %{output_body: body, redacted_trace: trace},
                 actor: actor
               ) do
          TargetLifecycle.maybe_finalize_execution(execution.id, actor, opts)
        end

      target.state == :executing and execution.kind in [:script, :restore] ->
        advance_after_mutation(execution, target, body, trace, actor, opts)

      target.state == :rolling_back and operation == "rollback" ->
        advance_after_rollback(execution, target, trace, actor, opts)

      true ->
        {:error, :rejected}
    end
  end

  defp advance_after_rollback(execution, target, trace, actor, opts) do
    if execution.state in [:cancelled, :failed, :completed] do
      with {:ok, _} <-
             NcmExecutionTarget.mark_rollback_failed(
               target,
               %{last_error: "execution #{execution.state}", redacted_trace: trace},
               actor: actor
             ) do
        :ok
      end
    else
      verify_return =
        TargetLifecycle.deterministic_return_id(
          target.execution_id,
          target.device_uid,
          :rollback_verify,
          1
        )

      meta = TargetLifecycle.reset_phase_metadata(target, "backup", %{"verify_rollback" => true})

      with {:ok, updated} <-
             NcmExecutionTarget.begin_rollback_verify(
               target,
               %{
                 return_id: verify_return,
                 attempt_count: target.attempt_count + 1,
                 next_run_at: DateTime.utc_now(),
                 metadata: meta
               },
               actor: actor
             ) do
        dispatch_ok(TargetDispatcher.maybe_dispatch_current_phase(execution, updated, opts))
      end
    end
  end

  defp ingest_backup_result(target, result, actor, opts) do
    body = Map.get(result, "body", "")

    if not is_binary(body) or body == "" do
      {:error, :empty_backup_body}
    else
      case Ingest.submit(
             %{
               device_uid: target.device_uid,
               source: "ncm-chasm",
               config_kind: Map.get(result, "config_kind", "running"),
               vendor_syntax: Map.get(result, "vendor_syntax"),
               return_id: target.return_id,
               execution_target_id: target.id,
               body: body
             },
             Keyword.merge(
               [actor: actor],
               Keyword.take(opts, [:parser, :projector, :evaluate_compliance?])
             )
           ) do
        {:ok, _status, %Revision{id: rev_id}} when is_binary(rev_id) -> {:ok, rev_id}
        {:ok, _status, %Revision{id: rev_id}, _facts} when is_binary(rev_id) -> {:ok, rev_id}
        {:error, reason} -> {:error, reason}
        other -> {:error, {:unexpected_ingest_result, other}}
      end
    end
  end

  defp advance_after_backup(execution, target, rev_id, _body, trace, actor, opts) do
    case target.state do
      :pre_backup ->
        advance_from_pre_backup(execution, target, rev_id, trace, actor, opts)

      :executing ->
        with {:ok, _} <-
               NcmExecutionTarget.complete(
                 target,
                 %{post_revision_id: rev_id, redacted_trace: trace},
                 actor: actor
               ) do
          TargetLifecycle.maybe_finalize_execution(execution.id, actor, opts)
        end

      :post_backup ->
        with {:ok, verifying} <-
               NcmExecutionTarget.begin_verifying(
                 target,
                 %{post_revision_id: rev_id, next_run_at: DateTime.utc_now()},
                 actor: actor
               ),
             {:ok, _} <- verify_target(execution, verifying, opts) do
          :ok
        end

      :rolling_back ->
        finish_rollback_verification(execution, target, rev_id, trace, actor, opts)
    end
  end

  defp advance_from_pre_backup(execution, target, rev_id, trace, actor, opts) do
    if execution.state in [:cancelled, :failed, :completed] do
      with {:ok, _} <-
             NcmExecutionTarget.fail(
               target,
               %{
                 pre_revision_id: rev_id,
                 last_error: "execution #{execution.state}",
                 redacted_trace: trace
               },
               actor: actor
             ) do
        :ok
      end
    else
      case TargetLifecycle.validate_pre_backup_for_rollback(execution, target, rev_id, actor) do
        :ok ->
          next_return =
            TargetLifecycle.deterministic_return_id(
              target.execution_id,
              target.device_uid,
              :executing,
              1
            )

          meta =
            TargetLifecycle.reset_phase_metadata(
              target,
              TargetLifecycle.expected_operation_for(execution.kind, :executing)
            )

          with {:ok, updated} <-
                 NcmExecutionTarget.begin_executing(
                   target,
                   %{
                     pre_revision_id: rev_id,
                     return_id: next_return,
                     attempt_count: target.attempt_count + 1,
                     next_run_at: DateTime.utc_now(),
                     metadata: meta
                   },
                   actor: actor
                 ) do
            dispatch_ok(TargetDispatcher.maybe_dispatch_current_phase(execution, updated, opts))
          end

        {:error, {:rollback_ineligible, reason}} ->
          with {:ok, _} <-
                 NcmExecutionTarget.fail(
                   target,
                   %{pre_revision_id: rev_id, last_error: inspect(reason), redacted_trace: trace},
                   actor: actor
                 ) do
            TargetLifecycle.maybe_finalize_execution(execution.id, actor, opts)
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp finish_rollback_verification(execution, target, rev_id, trace, actor, opts) do
    if get_in(target.metadata || %{}, ["verify_rollback"]) == true do
      transition =
        if rev_id == target.pre_revision_id do
          NcmExecutionTarget.mark_rolled_back(
            target,
            %{post_revision_id: rev_id, redacted_trace: trace},
            actor: actor
          )
        else
          NcmExecutionTarget.mark_rollback_failed(
            target,
            %{last_error: "post_restore_verification_mismatch", redacted_trace: trace},
            actor: actor
          )
        end

      with {:ok, _} <- transition do
        TargetLifecycle.maybe_finalize_execution(execution.id, actor, opts)
      end
    else
      {:error, :rejected}
    end
  end

  defp advance_after_mutation(execution, target, body, trace, actor, opts) do
    post_backup? =
      execution.kind == :restore or get_in(execution.metadata || %{}, ["post_backup"]) != false

    cond do
      execution.state in [:cancelled, :failed, :completed] ->
        with {:ok, _} <-
               NcmExecutionTarget.fail(
                 target,
                 %{
                   last_error: "execution #{execution.state}",
                   output_body: body,
                   redacted_trace: trace
                 },
                 actor: actor
               ) do
          :ok
        end

      post_backup? ->
        next_return =
          TargetLifecycle.deterministic_return_id(
            target.execution_id,
            target.device_uid,
            :post_backup,
            1
          )

        meta = TargetLifecycle.reset_phase_metadata(target, "backup")

        with {:ok, updated} <-
               NcmExecutionTarget.begin_post_backup(
                 target,
                 %{
                   output_body: body,
                   redacted_trace: trace,
                   return_id: next_return,
                   attempt_count: target.attempt_count + 1,
                   next_run_at: DateTime.utc_now(),
                   metadata: meta
                 },
                 actor: actor
               ) do
          dispatch_ok(TargetDispatcher.maybe_dispatch_current_phase(execution, updated, opts))
        end

      true ->
        with {:ok, _} <-
               NcmExecutionTarget.complete(
                 target,
                 %{output_body: body, redacted_trace: trace},
                 actor: actor
               ) do
          TargetLifecycle.maybe_finalize_execution(execution.id, actor, opts)
        end
    end
  end

  defp handle_failed_phase(execution, target, err, trace, actor, opts) do
    error_msg = err || "execution_failed"

    cond do
      target.state == :rolling_back ->
        with {:ok, _} <-
               NcmExecutionTarget.mark_rollback_failed(
                 target,
                 %{last_error: error_msg, redacted_trace: trace},
                 actor: actor
               ) do
          TargetLifecycle.maybe_finalize_execution(execution.id, actor, opts)
        end

      execution.state == :running and execution.rollback_on_failure and
        is_binary(target.pre_revision_id) and
          target.state in [:executing, :post_backup, :verifying] ->
        initiate_rollback(execution, target, error_msg, actor, opts)

      true ->
        with {:ok, _} <-
               NcmExecutionTarget.fail(
                 target,
                 %{last_error: error_msg, redacted_trace: trace},
                 actor: actor
               ) do
          TargetLifecycle.maybe_finalize_execution(execution.id, actor, opts)
        end
    end
  end

  defp initiate_rollback(execution, target, reason, actor, opts) do
    rb_return =
      TargetLifecycle.deterministic_return_id(
        target.execution_id,
        target.device_uid,
        :rolling_back,
        1
      )

    meta =
      target |> TargetLifecycle.reset_phase_metadata("rollback") |> Map.delete("verify_rollback")

    with {:ok, rolling} <-
           NcmExecutionTarget.begin_rollback(
             target,
             %{
               return_id: rb_return,
               attempt_count: target.attempt_count + 1,
               last_error: reason,
               next_run_at: DateTime.utc_now(),
               metadata: meta
             },
             actor: actor
           ) do
      dispatch_ok(TargetDispatcher.maybe_dispatch_current_phase(execution, rolling, opts))
    end
  end

  defp dispatch_ok({:ok, _}), do: :ok
  defp dispatch_ok({:error, reason}), do: {:error, reason}
end
