defmodule ServiceRadar.NetworkConfig.Orchestrator.TargetDispatcher do
  @moduledoc """
  Builds sealed NCM return commands from snapshotted templates and unified CNPG
  credentials, persists phase checkpoints with deterministic `return_id`, and
  dispatches through `ReturnDispatcher` with bounded per-phase retries.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.CredentialResolver
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetLifecycle
  alias ServiceRadar.NetworkConfig.ReturnDispatcher
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.TargetResolver

  require Ash.Query
  require Logger

  @max_dispatch_attempts 3

  def start_initial_phase(%NcmExecution{} = execution, %NcmExecutionTarget{} = target, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    first_phase = TargetLifecycle.initial_phase_for(execution)
    attempt = target.attempt_count + 1

    return_id =
      TargetLifecycle.deterministic_return_id(execution.id, target.device_uid, first_phase, 1)

    op = TargetLifecycle.expected_operation_for(execution.kind, first_phase)

    meta =
      target.metadata
      |> Kernel.||(%{})
      |> Map.delete("dispatched_return_id")
      |> Map.delete("attempt_deadline_at")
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
    now = DateTime.utc_now()
    active_deadline = if already_dispatched?, do: parse_attempt_deadline(target.metadata)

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
            opts
          )

        not is_nil(active_deadline) and DateTime.before?(now, active_deadline) ->
          reschedule_to_deadline(target, active_deadline, actor)

        phase_attempt >= @max_dispatch_attempts ->
          reason =
            if already_dispatched?,
              do: "dispatch_timeout_exceeded",
              else: "dispatch_attempts_exceeded"

          TargetLifecycle.terminate_target_failure(
            fresh_execution,
            target,
            reason,
            nil,
            actor,
            opts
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

  defp perform_dispatch(
         fresh_execution,
         target,
         return_id,
         next_phase_attempt,
         dispatcher,
         actor,
         opts
       ) do
    with {:ok, assignment} <- resolve_assignment(fresh_execution, target, opts),
         {:ok, command} <- build_command(fresh_execution, target, assignment, opts),
         window_sec =
           TargetLifecycle.dispatch_window_seconds(
             Map.get(command, :timeout_seconds) ||
               TargetLifecycle.effective_timeout_seconds(fresh_execution, target)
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
        handle_dispatch_error(fresh_execution, target, next_phase_attempt, reason, actor, opts)
    end
  end

  defp handle_dispatch_error(fresh_execution, target, next_phase_attempt, reason, actor, opts) do
    Logger.warning("NCM target dispatch failed",
      target_id: target.id,
      phase: target.state,
      attempt: next_phase_attempt,
      reason: inspect(reason)
    )

    if permanent_dispatch_error?(reason) or next_phase_attempt >= @max_dispatch_attempts do
      TargetLifecycle.terminate_target_failure(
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

    op =
      TargetLifecycle.expected_operation_for(execution.kind, target.state, target.metadata || %{})

    cfg_kind = TargetLifecycle.config_kind_for(execution, target)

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
        Map.get(op_payload, :timeout_seconds) ||
          TargetLifecycle.effective_timeout_seconds(execution, target)

      ttl_seconds = max(TargetLifecycle.dispatch_window_seconds(timeout_seconds) + 60, 600)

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
          expires_at_unix: DateTime.to_unix(DateTime.utc_now()) + ttl_seconds,
          variables: runtime_vars,
          sealed_secrets: sealed
        }
        |> Map.merge(op_payload)
        |> maybe_put_timeout(timeout_seconds)

      {:ok, cmd}
    end
  end

  defp build_operation_payload(execution, target, "backup", _secret_vars, _actor) do
    cfg_kind = TargetLifecycle.config_kind_for(execution, target)

    with :ok <- ChasmCompiler.validate_config_kind(target.vendor_syntax, cfg_kind) do
      {:ok, %{}, %{}, %{}}
    end
  end

  defp build_operation_payload(execution, target, "diagnostic", secret_vars, _actor) do
    with {:ok, diag} <- load_snapshot(execution, "ncm-diagnostic", 60),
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
    with {:ok, script} <- load_snapshot(execution, "ncm-command-script", 90),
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

      {:ok, %{restore_body_gzip_b64: Base.encode64(compressed), restore_body_sha256: sha}, %{},
       %{}}
    else
      false -> {:error, :missing_restore_revision_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp load_snapshot(execution, default_name, default_timeout) do
    case get_in(execution.metadata || %{}, ["template_snapshot"]) do
      %{"cli_template" => tpl} = snap when is_binary(tpl) ->
        {:ok,
         %{
           name: snap["name"] || default_name,
           cli_template: tpl,
           variables: snap["variables"] || [],
           timeout_seconds: snap["timeout_seconds"] || default_timeout
         }}

      _ ->
        {:error, :missing_template_snapshot}
    end
  end

  defp ensure_revision_device_matches(rev_uid, target_uid) when rev_uid == target_uid, do: :ok

  defp ensure_revision_device_matches(rev_uid, target_uid),
    do: {:error, {:revision_device_mismatch, rev_uid, target_uid}}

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

  defp maybe_put_timeout(map, sec) when is_integer(sec) and sec > 0,
    do: Map.put(map, :timeout_seconds, sec)

  defp maybe_put_timeout(map, _), do: map
end
