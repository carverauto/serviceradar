defmodule ServiceRadar.NetworkConfig.Orchestrator do
  @moduledoc """
  DBOS-style durable NCM execution orchestrator.

  Coordinates:
  - Atomic launch validation (kind-specific RBAC, deduplicated non-empty targets,
    canonical vendor syntax, script/diagnostic variable splitting & encryption).
  - Canary gating (`canary_count`) and bounded concurrency (`max_concurrency`),
    halting remaining targets when a canary fails.
  - Phase-accurate checkpoint execution:
    - `:backup` -> `:executing` (backup) -> `:completed`
    - `:diagnostic` -> `:executing` (diagnostic) -> `:completed`
    - `:script` -> optional `:pre_backup` -> `:executing` (script) ->
      optional `:post_backup` -> `:verifying` -> `:completed` (or `:rolling_back`)
    - `:restore` -> `:pre_backup` -> `:executing` (literal restore) ->
      `:post_backup` -> `:verifying` -> `:completed`
  - Persist-before-publish deterministic `return_id` derived from
    `(execution_id, device_uid, phase, attempt)` so pod crashes/restarts never
    double-push `C_SEQUENCE` scripts or literal rollbacks.
  - Scoped CNPG SSH credentials via `CredentialResolver` sealed with
    AES-256-GCM before entering `ADDON_RETURNS`.
  """

  alias Ash.Error.Invalid
  alias Ash.Error.Query.NotFound
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission
  alias ServiceRadar.NetworkConfig.CredentialResolver
  alias ServiceRadar.NetworkConfig.Diagnostic
  alias ServiceRadar.NetworkConfig.Ingest
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.ReturnDispatcher
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Script
  alias ServiceRadar.NetworkConfig.TargetResolver
  alias ServiceRadar.Repo

  require Ash.Query
  require Logger

  @valid_kinds [:script, :diagnostic, :backup, :restore]
  @terminal_target_states [:completed, :failed, :rolled_back, :rollback_failed]
  @canary_failure_states [:failed, :rolled_back, :rollback_failed]
  @in_flight_states [:pre_backup, :executing, :post_backup, :verifying, :rolling_back]
  @max_dispatch_attempts 3
  @dispatch_grace_seconds 60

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
          {:ok, %NcmExecution{state: :running}} when target.state in @in_flight_states ->
            :ok

          {:ok, %NcmExecution{state: exec_state}}
          when exec_state in [:cancelled, :failed, :completed] ->
            :reject

          {:ok, %NcmExecution{state: exec_state}}
          when exec_state in [:paused, :awaiting_approval, :pending] ->
            :retry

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

  @doc "Called by AshOban `resume_checkpoint` trigger on `NcmExecutionTarget`."
  @spec resume_target_changeset(Ash.Changeset.t()) :: Ash.Changeset.t()
  def resume_target_changeset(changeset) do
    next_at = DateTime.shift(DateTime.utc_now(), second: 30)

    changeset
    |> Ash.Changeset.force_change_attribute(:next_run_at, next_at)
    |> Ash.Changeset.after_action(fn _cs, target ->
      case drive_target(target) do
        {:ok, updated} -> {:ok, updated}
        {:error, _reason} -> {:ok, target}
      end
    end)
  end

  @doc """
  Validate, authorize, split & encrypt secret variables, and atomically create
  an `NcmExecution` plus its per-device `NcmExecutionTarget` rows.
  """
  @spec launch_execution(map(), [map()], keyword()) ::
          {:ok, NcmExecution.t(), [NcmExecutionTarget.t()]} | {:error, term()}
  def launch_execution(attrs, devices, opts \\ []) when is_map(attrs) and is_list(devices) do
    caller_actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    system_actor = SystemActor.system(:ncm_orchestrator)

    with {:ok, kind} <- validate_kind(Map.get(attrs, :kind)),
         :ok <- authorize_launch(caller_actor, kind),
         {:ok, normalized_devices} <- validate_devices(devices, attrs),
         {:ok, validated} <-
           validate_kind_and_variables(kind, attrs, normalized_devices, system_actor),
         :ok <- authorize_rollback(caller_actor, validated.rollback_on_failure?),
         {:ok, canary_count, max_concurrency} <- validate_rollout_bounds(attrs) do
      approval_required? = validated.approval_required?
      rollback_on_failure? = validated.rollback_on_failure?

      encrypted_json =
        if map_size(validated.secret_variables) > 0,
          do: Jason.encode!(validated.secret_variables)

      initial_state = if approval_required?, do: :awaiting_approval, else: :pending

      create_attrs =
        attrs
        |> Map.drop([:approval_required, :variables, :config_kind])
        |> Map.put(:kind, kind)
        |> Map.put(:state, initial_state)
        |> maybe_normalize_vendor_attr()
        |> Map.put(:runtime_variables, validated.variables)
        |> Map.put(:secret_variables, encrypted_json)
        |> Map.put(:canary_count, canary_count)
        |> Map.put(:max_concurrency, max_concurrency)
        |> Map.put(:rollback_on_failure, rollback_on_failure?)
        |> Map.put(:metadata, Map.merge(Map.get(attrs, :metadata) || %{}, validated.metadata))

      case Repo.transaction(fn ->
             with {:ok, exec} <- NcmExecution.create(create_attrs, actor: caller_actor),
                  {:ok, exec} <- maybe_start_immediately(exec, approval_required?, caller_actor),
                  {:ok, targets} <-
                    create_targets(exec, normalized_devices, canary_count, system_actor) do
               {exec, targets}
             else
               {:error, reason} -> Repo.rollback(reason)
             end
           end) do
        {:ok, {execution, targets}} -> {:ok, execution, targets}
        {:error, reason} -> {:error, reason}
      end
    end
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
          unschedule_target(target, actor)

        execution.state in [:cancelled, :failed, :completed] ->
          settle_interrupted_target(target, execution.state, actor)

        execution.state == :running and canary_failed?(targets) and target.state == :pending ->
          halt_on_canary_failure(execution, targets, target, actor)

        target.state == :pending ->
          if Enum.any?(eligible_targets(targets, execution), &(&1.id == target.id)) do
            start_initial_phase(execution, target, opts)
          else
            {:ok, target}
          end

        target.state == :verifying ->
          if canary_failed?(targets), do: fail_pending_targets(targets, actor)
          verify_target(execution, target, opts)

        target.state in [:pre_backup, :executing, :post_backup, :rolling_back] ->
          if canary_failed?(targets), do: fail_pending_targets(targets, actor)
          maybe_dispatch_current_phase(execution, target, opts)

        true ->
          {:ok, target}
      end
    end
  end

  @doc """
  Handle a reassembled, origin-attested, SHA-256-verified `record-relay:v1`
  payload from `serviceradar-ncm-chasm`.

  Correlates by `return_id` BEFORE ingesting so mismatched origins/operations
  are rejected, replays are idempotent, and ingest failures never advance state.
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
  @spec wake_pending_targets(String.t(), keyword()) :: :ok
  def wake_pending_targets(execution_id, opts \\ []) when is_binary(execution_id) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    now = DateTime.utc_now()

    case NcmExecutionTarget.list_summary_for_execution(execution_id, actor: actor) do
      {:ok, targets} ->
        targets
        |> Enum.reject(&(&1.state in @terminal_target_states))
        |> Enum.each(fn target ->
          _ = NcmExecutionTarget.record_dispatch(target, %{next_run_at: now}, actor: actor)
        end)

      _ ->
        :ok
    end

    :ok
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

  defp start_initial_phase(%NcmExecution{} = execution, %NcmExecutionTarget{} = target, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    first_phase = initial_phase_for(execution)
    attempt = target.attempt_count + 1
    return_id = deterministic_return_id(execution.id, target.device_uid, first_phase, 1)
    op = expected_operation_for(execution.kind, first_phase)

    meta =
      target.metadata
      |> Kernel.||(%{})
      |> Map.delete("dispatched_return_id")
      |> Map.delete("attempt_deadline_at")
      |> Map.merge(%{
        "expected_operation" => op,
        "config_kind" => config_kind_for(execution, target),
        "phase_attempt" => 0
      })

    window_sec =
      dispatch_window_seconds(
        effective_timeout_seconds(execution, %{target | state: first_phase, metadata: meta})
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

  defp maybe_dispatch_current_phase(
         %NcmExecution{} = execution,
         %NcmExecutionTarget{} = target,
         opts
       ) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    dispatcher = Keyword.get(opts, :dispatcher, &ReturnDispatcher.dispatch/4)
    return_id = target.return_id
    phase_attempt = get_in(target.metadata || %{}, ["phase_attempt"]) || 0
    already_dispatched? = get_in(target.metadata || %{}, ["dispatched_return_id"]) == return_id
    now = DateTime.utc_now()
    active_deadline = if already_dispatched?, do: parse_attempt_deadline(target.metadata)

    with {:ok, fresh_execution} <- NcmExecution.get_by_id(execution.id, actor: actor) do
      cond do
        fresh_execution.state in [:cancelled, :failed, :completed] ->
          settle_interrupted_target(target, fresh_execution.state, actor)

        fresh_execution.state != :running ->
          unschedule_target(target, actor)

        is_nil(return_id) or return_id == "" ->
          terminate_target_failure(
            fresh_execution,
            target,
            "missing_target_return_id",
            nil,
            actor,
            opts
          )

        not is_nil(active_deadline) and DateTime.before?(now, active_deadline) ->
          reschedule_to_deadline(target, active_deadline, actor)

        phase_attempt >= @max_dispatch_attempts ->
          reason =
            if already_dispatched?,
              do: "dispatch_timeout_exceeded",
              else: "dispatch_attempts_exceeded"

          terminate_target_failure(fresh_execution, target, reason, nil, actor, opts)

        true ->
          next_phase_attempt = phase_attempt + 1

          with {:ok, assignment} <- resolve_assignment(fresh_execution, target, opts),
               {:ok, command} <- build_command(fresh_execution, target, assignment, opts),
               window_sec =
                 dispatch_window_seconds(
                   Map.get(command, :timeout_seconds) ||
                     effective_timeout_seconds(fresh_execution, target)
                 ),
               attempt_deadline = DateTime.shift(DateTime.utc_now(), second: window_sec),
               meta =
                 Map.merge(target.metadata || %{}, %{
                   "agent_id" => assignment.agent_id,
                   "addon_instance" => assignment.addon_instance,
                   "expected_operation" => command.operation,
                   "config_kind" => command.config_kind,
                   "phase_attempt" => next_phase_attempt,
                   "attempt_deadline_at" => DateTime.to_iso8601(attempt_deadline)
                 }),
               {:ok, persisted} <-
                 NcmExecutionTarget.record_dispatch(
                   target,
                   %{metadata: meta, next_run_at: attempt_deadline},
                   actor: actor
                 ),
               :ok <-
                 dispatcher.(
                   assignment.agent_id,
                   assignment.addon_instance,
                   command,
                   Keyword.take(opts, [:publisher, :request, :timeout])
                 ) do
            NcmExecutionTarget.record_dispatch(
              persisted,
              %{
                metadata: Map.put(meta, "dispatched_return_id", return_id),
                next_run_at: attempt_deadline
              },
              actor: actor
            )
          else
            {:error, reason} ->
              Logger.warning("NCM target dispatch failed",
                target_id: target.id,
                phase: target.state,
                attempt: next_phase_attempt,
                reason: inspect(reason)
              )

              if permanent_dispatch_error?(reason) or next_phase_attempt >= @max_dispatch_attempts do
                terminate_target_failure(
                  fresh_execution,
                  target,
                  inspect(reason),
                  nil,
                  actor,
                  opts
                )
              else
                retry_meta =
                  target.metadata
                  |> Kernel.||(%{})
                  |> Map.delete("attempt_deadline_at")
                  |> Map.put("phase_attempt", next_phase_attempt)

                _ =
                  NcmExecutionTarget.record_dispatch(
                    target,
                    %{
                      metadata: retry_meta,
                      next_run_at: DateTime.shift(DateTime.utc_now(), second: 30)
                    },
                    actor: actor
                  )

                {:error, reason}
              end
          end
      end
    end
  end

  defp parse_attempt_deadline(metadata) when is_map(metadata) do
    case Map.get(metadata, "attempt_deadline_at") do
      raw when is_binary(raw) ->
        case DateTime.from_iso8601(raw) do
          {:ok, dt, _offset} -> dt
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp parse_attempt_deadline(_), do: nil

  defp reschedule_to_deadline(
         %NcmExecutionTarget{next_run_at: next_run_at} = target,
         deadline,
         actor
       ) do
    if not is_nil(next_run_at) and DateTime.compare(next_run_at, deadline) != :lt do
      {:ok, target}
    else
      NcmExecutionTarget.record_dispatch(target, %{next_run_at: deadline}, actor: actor)
    end
  end

  defp terminate_target_failure(execution, target, error_msg, trace, actor, opts) do
    attrs =
      if is_binary(trace),
        do: %{last_error: error_msg, redacted_trace: trace},
        else: %{last_error: error_msg}

    transition =
      if target.state == :rolling_back do
        NcmExecutionTarget.mark_rollback_failed(target, attrs, actor: actor)
      else
        NcmExecutionTarget.fail(target, attrs, actor: actor)
      end

    with {:ok, failed} <- transition,
         :ok <- maybe_finalize_execution(execution.id, actor, opts) do
      {:ok, failed}
    end
  end

  defp permanent_dispatch_error?(reason) do
    case reason do
      :no_ncm_addon_assignment -> true
      :missing_target_agent -> true
      :no_matching_credential_rule -> true
      :credential_rule_disabled -> true
      :credential_rule_scope_mismatch -> true
      :credential_rule_target_mismatch -> true
      :credential_rule_not_found -> true
      :missing_credential_username -> true
      :missing_credential_password -> true
      :missing_credential_private_key -> true
      :invalid_envelope_key -> true
      :payload_too_large -> true
      :plaintext_secrets_forbidden -> true
      :missing_address -> true
      :missing_return_id -> true
      :missing_template_snapshot -> true
      :invalid_secret_variables_json -> true
      :missing_restore_revision_id -> true
      :missing_script_id -> true
      :missing_diagnostic_id -> true
      {:secret_variables_decrypt_failed, _} -> true
      {:revision_device_mismatch, _, _} -> true
      {:revision_vendor_mismatch, _, _} -> true
      {:unexpected_stream, _} -> true
      {:unsupported_vendor_syntax, _} -> true
      {:unsupported_config_kind_for_vendor, _, _} -> true
      {:unsupported_restore_vendor, _} -> true
      {:restore_requires_staged_replace, _} -> true
      {:unsupported_restore_format, _, _} -> true
      {:unsupported_auth_method, _} -> true
      {:unsupported_credential_provider, _} -> true
      {:credential_rule_purpose_mismatch, _} -> true
      {:credential_rule_port_not_allowed, _} -> true
      {:invalid_config_kind, _} -> true
      errs when is_list(errs) -> true
      _ -> false
    end
  end

  defp handle_addressed_result(return_id, result, actor, opts) do
    case NcmExecutionTarget.get_by_return_id(return_id, actor: actor) do
      {:ok, %NcmExecutionTarget{} = target} ->
        if target.state in @terminal_target_states do
          maybe_finalize_execution(target.execution_id, actor, opts)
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
        expected_operation_for(execution.kind, target.state, target.metadata)

    expected_kind =
      get_in(target.metadata || %{}, ["config_kind"]) || config_kind_for(execution, target)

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
          maybe_finalize_execution(execution.id, actor, opts)
        end

      target.state == :executing and execution.kind in [:script, :restore] ->
        advance_after_mutation(execution, target, body, trace, actor, opts)

      target.state == :rolling_back and operation == "rollback" ->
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
            deterministic_return_id(target.execution_id, target.device_uid, :rollback_verify, 1)

          meta =
            target.metadata
            |> Kernel.||(%{})
            |> Map.delete("dispatched_return_id")
            |> Map.delete("attempt_deadline_at")
            |> Map.put("expected_operation", "backup")
            |> Map.put("verify_rollback", true)
            |> Map.put("phase_attempt", 0)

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
            case maybe_dispatch_current_phase(execution, updated, opts) do
              {:ok, _} -> :ok
              {:error, reason} -> {:error, reason}
            end
          end
        end

      true ->
        {:error, :rejected}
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
        if execution.state in [:cancelled, :failed, :completed] do
          with {:ok, _} <-
                 NcmExecutionTarget.fail(
                   target,
                   %{last_error: "execution #{execution.state}", redacted_trace: trace},
                   actor: actor
                 ) do
            :ok
          end
        else
          next_return =
            deterministic_return_id(
              target.execution_id,
              target.device_uid,
              :executing,
              1
            )

          meta =
            target.metadata
            |> Kernel.||(%{})
            |> Map.delete("dispatched_return_id")
            |> Map.delete("attempt_deadline_at")
            |> Map.put("expected_operation", expected_operation_for(execution.kind, :executing))
            |> Map.put("phase_attempt", 0)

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
            case maybe_dispatch_current_phase(execution, updated, opts) do
              {:ok, _} -> :ok
              {:error, reason} -> {:error, reason}
            end
          end
        end

      :executing ->
        with {:ok, _} <-
               NcmExecutionTarget.complete(
                 target,
                 %{post_revision_id: rev_id, redacted_trace: trace},
                 actor: actor
               ) do
          maybe_finalize_execution(execution.id, actor, opts)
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
        if get_in(target.metadata || %{}, ["verify_rollback"]) == true do
          if rev_id == target.pre_revision_id do
            with {:ok, _} <-
                   NcmExecutionTarget.mark_rolled_back(
                     target,
                     %{post_revision_id: rev_id, redacted_trace: trace},
                     actor: actor
                   ) do
              maybe_finalize_execution(execution.id, actor, opts)
            end
          else
            with {:ok, _} <-
                   NcmExecutionTarget.mark_rollback_failed(
                     target,
                     %{last_error: "post_restore_verification_mismatch", redacted_trace: trace},
                     actor: actor
                   ) do
              maybe_finalize_execution(execution.id, actor, opts)
            end
          end
        else
          {:error, :rejected}
        end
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
          deterministic_return_id(
            target.execution_id,
            target.device_uid,
            :post_backup,
            1
          )

        meta =
          target.metadata
          |> Kernel.||(%{})
          |> Map.delete("dispatched_return_id")
          |> Map.delete("attempt_deadline_at")
          |> Map.put("expected_operation", "backup")
          |> Map.put("phase_attempt", 0)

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
          case maybe_dispatch_current_phase(execution, updated, opts) do
            {:ok, _} -> :ok
            {:error, reason} -> {:error, reason}
          end
        end

      true ->
        with {:ok, _} <-
               NcmExecutionTarget.complete(
                 target,
                 %{output_body: body, redacted_trace: trace},
                 actor: actor
               ) do
          maybe_finalize_execution(execution.id, actor, opts)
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
          maybe_finalize_execution(execution.id, actor, opts)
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
          maybe_finalize_execution(execution.id, actor, opts)
        end
    end
  end

  defp verify_target(%NcmExecution{} = execution, %NcmExecutionTarget{} = target, opts) do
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
           :ok <- maybe_finalize_execution(execution.id, actor, opts) do
        {:ok, completed}
      end
    else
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
             :ok <- maybe_finalize_execution(execution.id, actor, opts) do
          {:ok, failed}
        end
      end
    end
  end

  defp initiate_rollback(execution, target, reason, actor, opts) do
    rb_return =
      deterministic_return_id(
        target.execution_id,
        target.device_uid,
        :rolling_back,
        1
      )

    meta =
      target.metadata
      |> Kernel.||(%{})
      |> Map.delete("dispatched_return_id")
      |> Map.delete("attempt_deadline_at")
      |> Map.delete("verify_rollback")
      |> Map.put("expected_operation", "rollback")
      |> Map.put("phase_attempt", 0)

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
      case maybe_dispatch_current_phase(execution, rolling, opts) do
        {:ok, _} -> :ok
        {:error, err} -> {:error, err}
      end
    end
  end

  defp halt_on_canary_failure(execution, targets, current_target, actor) do
    with :ok <- fail_pending_targets(targets, actor),
         :ok <- maybe_finalize_execution(execution.id, actor, []) do
      NcmExecutionTarget.get_by_id(current_target.id, actor: actor)
    end
  end

  defp fail_pending_targets(targets, actor) do
    targets
    |> Enum.filter(&(&1.state == :pending))
    |> Enum.reduce_while(:ok, fn t, :ok ->
      case NcmExecutionTarget.fail(t, %{last_error: "aborted: canary failed"}, actor: actor) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp unschedule_target(%NcmExecutionTarget{next_run_at: nil} = target, _actor),
    do: {:ok, target}

  defp unschedule_target(%NcmExecutionTarget{} = target, actor) do
    NcmExecutionTarget.record_dispatch(target, %{next_run_at: nil}, actor: actor)
  end

  defp settle_interrupted_target(%NcmExecutionTarget{state: state} = target, _exec_state, actor)
       when state in @terminal_target_states do
    unschedule_target(target, actor)
  end

  defp settle_interrupted_target(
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

  defp settle_interrupted_target(%NcmExecutionTarget{} = target, exec_state, actor) do
    NcmExecutionTarget.fail(target, %{last_error: "execution #{exec_state}"}, actor: actor)
  end

  defp maybe_finalize_execution(execution_id, actor, _opts) do
    with {:ok, execution} <- NcmExecution.get_by_id(execution_id, actor: actor) do
      if execution.state in [:running, :paused] do
        with {:ok, targets} <-
               NcmExecutionTarget.list_summary_for_execution(execution_id, actor: actor),
             :ok <-
               if(canary_failed?(targets), do: fail_pending_targets(targets, actor), else: :ok),
             {:ok, targets} <-
               if(canary_failed?(targets),
                 do: NcmExecutionTarget.list_summary_for_execution(execution_id, actor: actor),
                 else: {:ok, targets}
               ) do
          cond do
            targets == [] or not Enum.all?(targets, &(&1.state in @terminal_target_states)) ->
              :ok

            canary_failed?(targets) ->
              case NcmExecution.fail(execution, %{error_summary: "canary target failed"},
                     actor: actor
                   ) do
                {:ok, _} -> :ok
                {:error, reason} -> {:error, reason}
              end

            Enum.any?(targets, &(&1.state in @canary_failure_states)) ->
              case NcmExecution.fail(execution, %{error_summary: "one or more targets failed"},
                     actor: actor
                   ) do
                {:ok, _} -> :ok
                {:error, reason} -> {:error, reason}
              end

            true ->
              case NcmExecution.complete(execution, %{}, actor: actor) do
                {:ok, _} -> :ok
                {:error, reason} -> {:error, reason}
              end
          end
        end
      else
        :ok
      end
    end
  end

  defp canary_failed?(targets) do
    Enum.any?(targets, &(&1.is_canary and &1.state in @canary_failure_states))
  end

  defp initial_phase_for(%NcmExecution{kind: :backup}), do: :executing
  defp initial_phase_for(%NcmExecution{kind: :diagnostic}), do: :executing
  defp initial_phase_for(%NcmExecution{kind: :restore}), do: :pre_backup

  defp initial_phase_for(%NcmExecution{kind: :script, metadata: meta}) do
    if get_in(meta || %{}, ["pre_backup"]) == false, do: :executing, else: :pre_backup
  end

  defp expected_operation_for(kind, state, metadata \\ %{})
  defp expected_operation_for(_kind, :pre_backup, _meta), do: "backup"
  defp expected_operation_for(_kind, :post_backup, _meta), do: "backup"
  defp expected_operation_for(_kind, :rolling_back, %{"verify_rollback" => true}), do: "backup"
  defp expected_operation_for(_kind, :rolling_back, _meta), do: "rollback"
  defp expected_operation_for(:backup, :executing, _meta), do: "backup"
  defp expected_operation_for(:diagnostic, :executing, _meta), do: "diagnostic"
  defp expected_operation_for(:script, :executing, _meta), do: "script"
  defp expected_operation_for(:restore, :executing, _meta), do: "rollback"

  defp config_kind_for(%NcmExecution{kind: kind}, _target) when kind in [:script, :diagnostic],
    do: "running"

  defp config_kind_for(execution, target) do
    get_in(target.metadata || %{}, ["config_kind"]) ||
      get_in(execution.metadata || %{}, ["config_kind"]) || "running"
  end

  defp resolve_assignment(execution, target, opts) do
    ctx = %{
      device_uid: target.device_uid,
      agent_id:
        Keyword.get(opts, :agent_id) || get_in(execution.metadata || %{}, ["agent_id"]) ||
          get_in(target.metadata || %{}, ["agent_id"]),
      addon_instance:
        Keyword.get(opts, :addon_instance) ||
          get_in(execution.metadata || %{}, ["addon_instance"]) ||
          get_in(target.metadata || %{}, ["addon_instance"])
    }

    TargetResolver.resolve_addon_assignment(ctx, opts)
  end

  defp build_command(execution, target, assignment, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    return_id = target.return_id
    phase = target.state
    op = expected_operation_for(execution.kind, phase, target.metadata || %{})
    cfg_kind = config_kind_for(execution, target)

    cred_ctx = %{
      device_uid: target.device_uid,
      agent_id: assignment.agent_id,
      gateway_id: get_in(target.metadata || %{}, ["gateway_id"]),
      partition: get_in(target.metadata || %{}, ["partition"]),
      pool_id: get_in(target.metadata || %{}, ["pool_id"]),
      port: get_in(execution.metadata || %{}, ["port"]) || 22,
      purpose: get_in(execution.metadata || %{}, ["credential_purpose"]),
      credential_rule_id: get_in(execution.metadata || %{}, ["credential_rule_id"])
    }

    with {:ok, creds} <- CredentialResolver.resolve_for_target(cred_ctx, opts),
         {:ok, secret_vars} <- decrypt_secret_variables(execution, actor),
         {:ok, op_payload, runtime_vars, runtime_secrets} <-
           build_operation_payload(execution, target, op, secret_vars, actor),
         {:ok, sealed} <-
           seal_command_secrets(assignment, return_id, creds, runtime_secrets, opts) do
      timeout_seconds =
        Map.get(op_payload, :timeout_seconds) || effective_timeout_seconds(execution, target)

      ttl_seconds = max(dispatch_window_seconds(timeout_seconds) + 60, 600)
      expires_at_unix = DateTime.to_unix(DateTime.utc_now()) + ttl_seconds

      cmd =
        %{
          return_id: return_id,
          operation: op,
          device_uid: target.device_uid,
          host: target.host,
          port: creds.port,
          transport: "ssh",
          config_kind: cfg_kind,
          vendor_syntax: target.vendor_syntax,
          ssh_host_key_policy: creds.ssh_host_key_policy,
          expected_host_key: creds.expected_host_key,
          expires_at_unix: expires_at_unix,
          variables: runtime_vars,
          sealed_secrets: sealed
        }
        |> Map.merge(op_payload)
        |> maybe_put_timeout(timeout_seconds)

      {:ok, cmd}
    end
  end

  defp build_operation_payload(execution, target, "backup", _secret_vars, _actor) do
    cfg_kind = config_kind_for(execution, target)

    with :ok <- ChasmCompiler.validate_config_kind(target.vendor_syntax, cfg_kind) do
      {:ok, %{}, %{}, %{}}
    end
  end

  defp build_operation_payload(execution, target, "diagnostic", secret_vars, _actor) do
    with {:ok, diag} <- load_diagnostic_snapshot(execution),
         {:ok, compiled} <-
           ChasmCompiler.compile_diagnostic(
             diag.cli_template,
             diag.variables,
             target.vendor_syntax,
             Map.merge(execution.runtime_variables || %{}, secret_vars),
             name: diag.name,
             timeout_seconds: diag.timeout_seconds
           ) do
      {:ok, %{fsm_json: compiled.fsm_json, timeout_seconds: diag.timeout_seconds},
       compiled.variables, compiled.secret_variables}
    end
  end

  defp build_operation_payload(execution, target, "script", secret_vars, _actor) do
    with {:ok, script} <- load_script_snapshot(execution),
         {:ok, compiled} <-
           ChasmCompiler.compile_script(
             script.cli_template,
             script.variables,
             target.vendor_syntax,
             Map.merge(execution.runtime_variables || %{}, secret_vars),
             name: script.name,
             timeout_seconds: script.timeout_seconds
           ) do
      {:ok, %{fsm_json: compiled.fsm_json, timeout_seconds: script.timeout_seconds},
       compiled.variables, compiled.secret_variables}
    end
  end

  defp build_operation_payload(execution, target, "rollback", _secret_vars, actor) do
    rev_id =
      if target.state == :rolling_back do
        target.pre_revision_id
      else
        execution.restore_revision_id
      end

    with true <- is_binary(rev_id) and rev_id != "",
         {:ok, %Revision{body: body, device_uid: rev_device_uid}} <-
           Revision.get_by_id(rev_id, actor: actor),
         :ok <- ensure_revision_device_matches(rev_device_uid, target.device_uid),
         :ok <- ChasmCompiler.validate_restore(target.vendor_syntax, body) do
      sha = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)
      compressed = :zlib.gzip(body)

      {:ok,
       %{
         restore_body_gzip_b64: Base.encode64(compressed),
         restore_body_sha256: sha
       }, %{}, %{}}
    else
      false -> {:error, :missing_restore_revision_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp load_script_snapshot(execution) do
    case get_in(execution.metadata || %{}, ["template_snapshot"]) do
      %{"cli_template" => tpl} = snap when is_binary(tpl) ->
        {:ok,
         %{
           name: snap["name"] || "ncm-command-script",
           cli_template: tpl,
           variables: snap["variables"] || [],
           timeout_seconds: snap["timeout_seconds"] || 90
         }}

      _ ->
        {:error, :missing_template_snapshot}
    end
  end

  defp load_diagnostic_snapshot(execution) do
    case get_in(execution.metadata || %{}, ["template_snapshot"]) do
      %{"cli_template" => tpl} = snap when is_binary(tpl) ->
        {:ok,
         %{
           name: snap["name"] || "ncm-diagnostic",
           cli_template: tpl,
           variables: snap["variables"] || [],
           timeout_seconds: snap["timeout_seconds"] || 60
         }}

      _ ->
        {:error, :missing_template_snapshot}
    end
  end

  defp seal_command_secrets(assignment, return_id, creds, runtime_secrets, opts) do
    key_b64 = Keyword.get(opts, :envelope_key_b64) || assignment.envelope_key_b64

    bundle = %{
      "username" => creds.username || "",
      "password" => creds.password || "",
      "private_key_pem" => creds.private_key_pem || "",
      "secret_variables" => runtime_secrets || %{}
    }

    ReturnDispatcher.seal_secrets(key_b64, return_id, bundle)
  end

  defp validate_kind(kind) when kind in @valid_kinds, do: {:ok, kind}
  defp validate_kind(other), do: {:error, {:invalid_execution_kind, other}}

  defp authorize_launch(%{role: :system}, _kind), do: :ok

  defp authorize_launch(actor, kind) when is_map(actor) do
    case ExecutionKindPermission.permission_for_kind(kind) do
      nil ->
        {:error, :forbidden}

      perm ->
        if RBAC.has_permission?(actor, perm), do: :ok, else: {:error, :forbidden}
    end
  end

  defp authorize_launch(_, _), do: {:error, :forbidden}

  defp authorize_rollback(_actor, false), do: :ok
  defp authorize_rollback(%{role: :system}, true), do: :ok

  defp authorize_rollback(actor, true) when is_map(actor) do
    if RBAC.has_permission?(actor, "ncm.configs.restore"), do: :ok, else: {:error, :forbidden}
  end

  defp ensure_revision_device_matches(rev_device_uid, target_device_uid)
       when rev_device_uid == target_device_uid, do: :ok

  defp ensure_revision_device_matches(rev_device_uid, target_device_uid),
    do: {:error, {:revision_device_mismatch, rev_device_uid, target_device_uid}}

  defp validate_devices([], _attrs), do: {:error, :no_targets}

  defp validate_devices(devices, attrs) do
    default_vendor = Map.get(attrs, :vendor_syntax)

    devices
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn dev, {:ok, acc, seen} ->
      uid = Map.get(dev, :device_uid) || Map.get(dev, "device_uid")
      host = Map.get(dev, :host) || Map.get(dev, "host")
      vendor = Map.get(dev, :vendor_syntax) || Map.get(dev, "vendor_syntax") || default_vendor

      cond do
        not is_binary(uid) or String.trim(uid) == "" ->
          {:halt, {:error, :invalid_target}}

        MapSet.member?(seen, uid) ->
          {:halt, {:error, {:duplicate_target, uid}}}

        not is_binary(host) or String.trim(host) == "" ->
          {:halt, {:error, {:missing_device_host, uid}}}

        not ChasmCompiler.supported_vendor?(vendor) ->
          {:halt, {:error, {:unsupported_vendor_syntax, vendor}}}

        true ->
          entry = %{
            device_uid: String.trim(uid),
            host: String.trim(host),
            vendor_syntax: String.downcase(String.trim(vendor)),
            agent_id: Map.get(dev, :agent_id) || Map.get(dev, "agent_id"),
            gateway_id: Map.get(dev, :gateway_id) || Map.get(dev, "gateway_id"),
            partition: Map.get(dev, :partition) || Map.get(dev, "partition"),
            pool_id: Map.get(dev, :pool_id) || Map.get(dev, "pool_id")
          }

          {:cont, {:ok, [entry | acc], MapSet.put(seen, uid)}}
      end
    end)
    |> case do
      {:ok, list, _seen} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp validate_kind_and_variables(:backup, attrs, devices, _actor) do
    cfg_kind = get_in(attrs, [:metadata, "config_kind"]) || "running"

    with :ok <- reject_option_if_present(attrs, :rollback_on_failure, :backup),
         :ok <- validate_targets_config_kind(devices, cfg_kind) do
      {:ok,
       %{
         variables: %{},
         secret_variables: %{},
         approval_required?: Map.get(attrs, :approval_required, false) == true,
         rollback_on_failure?: false,
         metadata: %{}
       }}
    end
  end

  defp validate_kind_and_variables(:restore, attrs, devices, actor) do
    rev_id = Map.get(attrs, :restore_revision_id)
    cfg_kind = get_in(attrs, [:metadata, "config_kind"]) || "running"

    with :ok <- reject_option_if_present(attrs, :rollback_on_failure, :restore),
         true <- is_binary(rev_id) and rev_id != "",
         :ok <- validate_targets_config_kind(devices, cfg_kind),
         {:ok, %Revision{body: body, device_uid: rev_device_uid, vendor_syntax: rev_vendor}} <-
           Revision.get_by_id(rev_id, actor: actor),
         :ok <- validate_targets_restore_owner(devices, rev_device_uid, rev_vendor),
         :ok <- validate_targets_restore(devices, body) do
      {:ok,
       %{
         variables: %{},
         secret_variables: %{},
         approval_required?: Map.get(attrs, :approval_required, false) == true,
         rollback_on_failure?: false,
         metadata: %{}
       }}
    else
      false -> {:error, :missing_restore_revision_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_kind_and_variables(:script, attrs, devices, actor) do
    script_id = Map.get(attrs, :script_id)
    inputs = Map.get(attrs, :variables) || %{}

    with :ok <- reject_config_kind_if_present(attrs, :script),
         true <- is_binary(script_id) and script_id != "",
         {:ok, %Script{} = script} <- Script.get_by_id(script_id, actor: actor),
         :ok <- validate_targets_match_syntaxes(devices, script.vendor_syntaxes),
         :ok <- ChasmCompiler.validate_template_references(script.cli_template, script.variables),
         {:ok, split} <- ChasmCompiler.validate_and_split_variables(script.variables, inputs) do
      approval? = script.approval_required or Map.get(attrs, :approval_required, false) == true

      rollback? =
        case Map.fetch(attrs, :rollback_on_failure) do
          {:ok, val} when is_boolean(val) -> val
          _ -> script.rollback_on_failure
        end

      normalized_syntaxes = ChasmCompiler.normalize_vendor_list(script.vendor_syntaxes || [])

      {:ok,
       %{
         variables: split.variables,
         secret_variables: split.secret_variables,
         approval_required?: approval?,
         rollback_on_failure?: rollback?,
         metadata: %{
           "pre_backup" => script.pre_backup,
           "post_backup" => script.post_backup,
           "timeout_seconds" => script.timeout_seconds,
           "template_snapshot" => %{
             "name" => script.name,
             "cli_template" => script.cli_template,
             "variables" => script.variables,
             "vendor_syntaxes" => normalized_syntaxes,
             "timeout_seconds" => script.timeout_seconds
           }
         }
       }}
    else
      false -> {:error, :missing_script_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_kind_and_variables(:diagnostic, attrs, devices, actor) do
    diag_id = Map.get(attrs, :diagnostic_id)
    inputs = Map.get(attrs, :variables) || %{}

    with :ok <- reject_config_kind_if_present(attrs, :diagnostic),
         :ok <- reject_option_if_present(attrs, :approval_required, :diagnostic),
         :ok <- reject_option_if_present(attrs, :rollback_on_failure, :diagnostic),
         true <- is_binary(diag_id) and diag_id != "",
         {:ok, %Diagnostic{} = diag} <- Diagnostic.get_by_id(diag_id, actor: actor),
         :ok <- validate_targets_match_syntaxes(devices, diag.vendor_syntaxes),
         :ok <- ChasmCompiler.validate_template_references(diag.cli_template, diag.variables),
         {:ok, split} <- ChasmCompiler.validate_and_split_variables(diag.variables, inputs),
         :ok <- validate_diagnostic_for_devices(diag, devices, inputs) do
      normalized_syntaxes = ChasmCompiler.normalize_vendor_list(diag.vendor_syntaxes || [])

      {:ok,
       %{
         variables: split.variables,
         secret_variables: split.secret_variables,
         approval_required?: false,
         rollback_on_failure?: false,
         metadata: %{
           "timeout_seconds" => diag.timeout_seconds,
           "template_snapshot" => %{
             "name" => diag.name,
             "cli_template" => diag.cli_template,
             "variables" => diag.variables,
             "vendor_syntaxes" => normalized_syntaxes,
             "timeout_seconds" => diag.timeout_seconds
           }
         }
       }}
    else
      false -> {:error, :missing_diagnostic_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reject_config_kind_if_present(attrs, kind) do
    raw = Map.get(attrs, :config_kind) || get_in(attrs, [:metadata, "config_kind"])

    if is_nil(raw),
      do: :ok,
      else: {:error, {:unsupported_option_for_kind, kind, :config_kind}}
  end

  defp reject_option_if_present(attrs, key, kind) do
    if is_nil(Map.get(attrs, key)),
      do: :ok,
      else: {:error, {:unsupported_option_for_kind, kind, key}}
  end

  defp maybe_normalize_vendor_attr(attrs) do
    case Map.get(attrs, :vendor_syntax) do
      v when is_binary(v) -> Map.put(attrs, :vendor_syntax, ChasmCompiler.normalize_vendor(v))
      _ -> attrs
    end
  end

  defp validate_targets_restore_owner(devices, rev_device_uid, rev_vendor) do
    Enum.reduce_while(devices, :ok, fn dev, :ok ->
      cond do
        dev.device_uid != rev_device_uid ->
          {:halt, {:error, {:revision_device_mismatch, rev_device_uid, dev.device_uid}}}

        dev.vendor_syntax != rev_vendor ->
          {:halt, {:error, {:revision_vendor_mismatch, rev_vendor, dev.vendor_syntax}}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp validate_targets_restore(devices, body) do
    Enum.reduce_while(devices, :ok, fn dev, :ok ->
      case ChasmCompiler.validate_restore(dev.vendor_syntax, body) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp validate_targets_config_kind(devices, cfg_kind) do
    Enum.reduce_while(devices, :ok, fn dev, :ok ->
      case ChasmCompiler.validate_config_kind(dev.vendor_syntax, cfg_kind) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp validate_targets_match_syntaxes(devices, allowed_syntaxes) do
    normalized = ChasmCompiler.normalize_vendor_list(allowed_syntaxes || [])

    case Enum.find(devices, &(&1.vendor_syntax not in normalized)) do
      nil -> :ok
      bad -> {:error, {:vendor_not_supported_by_template, bad.vendor_syntax}}
    end
  end

  defp validate_diagnostic_for_devices(diag, devices, merged_inputs) do
    devices
    |> Enum.map(& &1.vendor_syntax)
    |> Enum.uniq()
    |> Enum.reduce_while(:ok, fn vendor, :ok ->
      case ChasmCompiler.compile_diagnostic(
             diag.cli_template,
             diag.variables,
             vendor,
             merged_inputs
           ) do
        {:ok, _} -> {:cont, :ok}
        {:error, errs} -> {:halt, {:error, errs}}
      end
    end)
  end

  defp validate_rollout_bounds(attrs) do
    canary = Map.get(attrs, :canary_count, 1)
    max_conc = Map.get(attrs, :max_concurrency, 4)

    cond do
      not is_integer(canary) or canary < 0 ->
        {:error, :invalid_canary_count}

      not is_integer(max_conc) or max_conc < 1 or max_conc > 64 ->
        {:error, :invalid_max_concurrency}

      true ->
        {:ok, canary, max_conc}
    end
  end

  defp maybe_start_immediately(exec, true, _actor), do: {:ok, exec}

  defp maybe_start_immediately(exec, false, actor) do
    NcmExecution.start_execution(exec, %{}, actor: actor)
  end

  defp create_targets(execution, devices, canary_count, actor) do
    devices
    |> Enum.with_index()
    |> Enum.reduce_while([], fn {dev, idx}, acc ->
      meta =
        %{}
        |> maybe_put("agent_id", dev.agent_id)
        |> maybe_put("gateway_id", dev.gateway_id)
        |> maybe_put("partition", dev.partition)
        |> maybe_put("pool_id", Map.get(dev, :pool_id))

      attrs = %{
        execution_id: execution.id,
        device_uid: dev.device_uid,
        host: dev.host,
        vendor_syntax: dev.vendor_syntax,
        is_canary: idx < canary_count,
        next_run_at: DateTime.utc_now(),
        metadata: meta
      }

      case NcmExecutionTarget.create(attrs, actor: actor) do
        {:ok, target} -> {:cont, [target | acc]}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:error, reason} -> {:error, reason}
      list -> {:ok, Enum.reverse(list)}
    end
  end

  defp decrypt_secret_variables(execution, actor) do
    query =
      NcmExecution
      |> Ash.Query.filter(id == ^execution.id)
      |> Ash.Query.load(:secret_variables)

    case Ash.read_one(query, actor: actor) do
      {:ok, nil} ->
        {:error, {:secret_variables_decrypt_failed, :execution_not_found}}

      {:ok, %NcmExecution{secret_variables: nil}} ->
        {:ok, %{}}

      {:ok, %NcmExecution{secret_variables: raw}} when is_binary(raw) ->
        case Jason.decode(raw) do
          {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
          _ -> {:error, :invalid_secret_variables_json}
        end

      {:ok, %NcmExecution{}} ->
        {:error, :invalid_secret_variables_json}

      {:error, reason} ->
        {:error, {:secret_variables_decrypt_failed, reason}}
    end
  rescue
    error -> {:error, {:secret_variables_decrypt_failed, Exception.message(error)}}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp maybe_put_timeout(map, sec) when is_integer(sec) and sec > 0,
    do: Map.put(map, :timeout_seconds, sec)

  defp maybe_put_timeout(map, _), do: map
end
