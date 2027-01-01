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

  def preview_command(%NcmExecution{} = execution, %NcmExecutionTarget{} = target, opts) do
    with {:ok, assignment} <- resolve_assignment(execution, target, opts),
         {:ok, command, _deadline} <- build_command(execution, target, assignment, opts) do
      {:ok, command}
    end
  end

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
      |> Map.drop(["dispatched_return_id", "maybe_dispatched_return_id", "attempt_deadline_at"])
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
            Keyword.put(opts, :allow_rollback?, target.state != :executing)
          )

        not is_nil(active_deadline) and DateTime.before?(now, active_deadline) ->
          reschedule_to_deadline(target, active_deadline, actor)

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

    with {:ok, assignment} <- tag_err(resolve_assignment(exec, target, opts), :pre),
         {:ok, command, deadline} <- tag_err(build_command(exec, target, assignment, opts), :pre),
         meta =
           Map.merge(target.metadata || %{}, %{
             "agent_id" => assignment.agent_id,
             "addon_instance" => assignment.addon_instance,
             "expected_operation" => command.operation,
             "config_kind" => command.config_kind,
             "phase_attempt" => attempt,
             "attempt_deadline_at" => DateTime.to_iso8601(deadline),
             "maybe_dispatched_return_id" => return_id
           }),
         {:ok, persisted} <-
           tag_err(
             NcmExecutionTarget.record_dispatch(target, %{metadata: meta, next_run_at: deadline},
               actor: actor
             ),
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
          actor,
          opts
        )

      {:error, {:pub, persisted}, reason} ->
        possibly_published? = prior_possibly_dispatched? or not definite_unpublish_error?(reason)
        handle_dispatch_error(exec, persisted, attempt, reason, possibly_published?, actor, opts)
    end
  end

  defp tag_err({:error, reason}, tag), do: {:error, tag, reason}
  defp tag_err(other, _tag), do: other

  defp handle_dispatch_error(exec, target, attempt, reason, possibly_published?, actor, opts) do
    Logger.warning("NCM target dispatch failed",
      target_id: target.id,
      phase: target.state,
      attempt: attempt,
      reason: inspect(reason)
    )

    if TargetLifecycle.permanent_dispatch_error?(reason) or attempt >= @max_dispatch_attempts do
      allow_rollback? = target.state != :executing or possibly_published?

      TargetLifecycle.terminate_target_failure(
        exec,
        target,
        inspect(reason),
        nil,
        actor,
        Keyword.put(opts, :allow_rollback?, allow_rollback?)
      )
    else
      base_meta =
        (target.metadata || %{})
        |> Map.delete("attempt_deadline_at")
        |> Map.put("phase_attempt", attempt)

      retry_meta =
        if possibly_published?,
          do: Map.put(base_meta, "maybe_dispatched_return_id", target.return_id),
          else: Map.delete(base_meta, "maybe_dispatched_return_id")

      _ =
        NcmExecutionTarget.record_dispatch(
          target,
          %{metadata: retry_meta, next_run_at: DateTime.shift(DateTime.utc_now(), second: 30)},
          actor: actor
        )

      {:error, reason}
    end
  end

  defp possibly_dispatched?(target, return_id) when is_binary(return_id) and return_id != "" do
    meta = target.metadata || %{}
    meta["dispatched_return_id"] == return_id or meta["maybe_dispatched_return_id"] == return_id
  end

  defp possibly_dispatched?(_target, _return_id), do: false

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
      operation: op,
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
        positive_int_or(
          Map.get(op_payload, :timeout_seconds),
          TargetLifecycle.effective_timeout_seconds(execution, target)
        )

      window_sec = TargetLifecycle.dispatch_window_seconds(timeout_seconds)
      attempt_deadline = DateTime.shift(DateTime.utc_now(), second: window_sec)
      latest_start_unix = DateTime.to_unix(attempt_deadline) - timeout_seconds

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
          expires_at_unix: latest_start_unix,
          variables: runtime_vars,
          sealed_secrets: sealed
        }
        |> Map.merge(op_payload)
        |> maybe_put_timeout(timeout_seconds)

      with :ok <- ReturnDispatcher.validate_payload_size(cmd) do
        {:ok, cmd, attempt_deadline}
      end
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
           timeout_seconds: positive_int_or(snap["timeout_seconds"], default_timeout)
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

  defp definite_unpublish_error?({:jetstream, _}), do: true
  defp definite_unpublish_error?(reason), do: TargetLifecycle.permanent_dispatch_error?(reason)

  defp positive_int_or(val, _fallback) when is_integer(val) and val > 0, do: val
  defp positive_int_or(_val, fallback), do: fallback
end
