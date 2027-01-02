defmodule ServiceRadar.NetworkConfig.Orchestrator.CommandBuilder do
  @moduledoc """
  Resolves add-on assignment and scoped CNPG credentials (including optional
  encrypted `enable_password` and untried fallback candidates for CLI targets),
  builds sealed NCM `record-return:v1` command payloads for both Chasm SSH/Telnet
  and gNMI/YANG operations, and decrypts `AshCloak`-protected runtime secrets
  strictly at dispatch time.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.CredentialResolver
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.GnmiPayloads
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetLifecycle
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetTransportValidator, as: Validator
  alias ServiceRadar.NetworkConfig.ReturnDispatcher
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.TargetResolver
  alias ServiceRadar.NetworkConfig.TransportResolver

  require Ash.Query
  require Logger

  def resolve_assignment(execution, target, opts) do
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

  @spec build_command(NcmExecution.t(), map(), map(), keyword()) ::
          {:ok, map(), DateTime.t(), map()} | {:error, term()}
  def build_command(execution, target, assignment, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    return_id = target.return_id
    target_meta = target.metadata || %{}

    op =
      TargetLifecycle.expected_operation_for(
        execution.kind,
        target.state,
        target_meta,
        target.transport_used
      )

    cfg_kind = TargetLifecycle.config_kind_for(execution, target)
    transport = target.transport_used || "ssh"
    provider = if transport == "gnmi", do: "gnmi", else: "ncm"
    tried_ids = Map.get(target_meta, "tried_credential_rule_ids") || []

    default_port =
      case transport do
        "gnmi" -> GnmiPayloads.default_port_for(execution, target)
        "telnet" -> get_in(execution.metadata || %{}, ["port"]) || 23
        _ -> get_in(execution.metadata || %{}, ["port"]) || 22
      end

    cred_purpose =
      if transport == "gnmi",
        do: "gnmi_config",
        else: get_in(execution.metadata || %{}, ["credential_purpose"])

    cred_ctx = %{
      device_uid: target.device_uid,
      agent_id: assignment.agent_id,
      gateway_id: Map.get(target_meta, "gateway_id"),
      partition: Map.get(target_meta, "partition"),
      pool_id: Map.get(target_meta, "pool_id"),
      provider: provider,
      transport: transport,
      port: default_port,
      operation: op,
      purpose: cred_purpose,
      credential_rule_id: get_in(execution.metadata || %{}, ["credential_rule_id"])
    }

    with {:ok, creds, remaining_fallbacks} <-
           resolve_target_creds(transport, cred_ctx, tried_ids, opts),
         {:ok, secret_vars} <- decrypt_secret_variables(execution, actor),
         {:ok, op_payload, runtime_vars, runtime_secrets, sealed_gnmi_ops} <-
           build_operation_payload(execution, target, op, secret_vars, creds, actor),
         :ok <-
           verify_forward_gnmi_write_eligibility(
             transport,
             op,
             execution,
             target,
             creds,
             op_payload,
             sealed_gnmi_ops,
             actor,
             opts
           ),
         {:ok, sealed} <-
           seal_command_secrets(
             assignment,
             return_id,
             creds,
             runtime_secrets,
             sealed_gnmi_ops,
             transport,
             opts
           ) do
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
          transport: transport,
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
        cred_meta = %{
          "credential_rule_id" => creds.rule_id,
          "credential_remaining_fallbacks" => remaining_fallbacks
        }

        {:ok, cmd, attempt_deadline, cred_meta}
      end
    end
  end

  defp resolve_target_creds("gnmi", cred_ctx, _tried_ids, opts) do
    case CredentialResolver.resolve_for_target(cred_ctx, opts) do
      {:ok, creds} -> {:ok, creds, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  defp resolve_target_creds(_transport, cred_ctx, tried_ids, opts) do
    CredentialResolver.resolve_next_for_target(
      cred_ctx,
      Keyword.put(opts, :exclude_rule_ids, tried_ids)
    )
  end

  defp verify_forward_gnmi_write_eligibility(
         "gnmi",
         "gnmi_set",
         execution,
         %{state: :executing} = target,
         creds,
         op_payload,
         sealed_gnmi_ops,
         actor,
         opts
       ) do
    exec_meta = execution.metadata || %{}
    default_origin = Map.get(op_payload, :gnmi_origin)

    scope_targets =
      case sealed_gnmi_ops do
        [_ | _] = ops ->
          Enum.map(ops, fn op ->
            %{
              "origin" => Map.get(op, "origin", default_origin),
              "path" => Map.get(op, "path", "/")
            }
          end)

        _ ->
          target.rollback_paths || []
      end

    ctx = %{
      device_uid: target.device_uid,
      host: target.host,
      vendor_syntax: target.vendor_syntax,
      requested_transport: "gnmi",
      operation: "gnmi_set",
      config_kind: TargetLifecycle.config_kind_for(execution, target),
      gnmi_port: creds.port,
      gnmi_tls_mode: Map.get(op_payload, :gnmi_tls_mode),
      gnmi_encoding: Map.get(op_payload, :gnmi_encoding) || "json_ietf",
      gnmi_origin: default_origin,
      gnmi_scope_targets: scope_targets,
      gnmi_write_enabled: Map.get(exec_meta, "gnmi_write_enabled")
    }

    resolver_opts =
      opts
      |> Keyword.take([:capabilities_lookup, :profile_write_check, :capability_actor])
      |> Keyword.put_new(:capability_actor, actor)
      |> Keyword.put(:gnmi_credential_check, fn _ -> true end)

    case TransportResolver.resolve(ctx, resolver_opts) do
      {:ok, %{transport: "gnmi"}} -> :ok
      {:ok, _} -> {:error, :gnmi_write_not_eligible}
      {:error, reason} -> {:error, reason}
    end
  end

  defp verify_forward_gnmi_write_eligibility(_, _, _, _, _, _, _, _, _), do: :ok

  defp build_operation_payload(execution, target, op, secret_vars, creds, actor)
       when op in ["gnmi_get", "gnmi_set", "gnmi_capabilities"] do
    GnmiPayloads.build_operation_payload(execution, target, op, secret_vars, creds, actor)
  end

  defp build_operation_payload(execution, target, "backup", _secret_vars, _creds, _actor) do
    cfg_kind = TargetLifecycle.config_kind_for(execution, target)

    with :ok <- ChasmCompiler.validate_config_kind(target.vendor_syntax, cfg_kind) do
      {:ok, %{}, %{}, %{}, []}
    end
  end

  defp build_operation_payload(execution, target, "diagnostic", secret_vars, _creds, _actor) do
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
       compiled.variables, compiled.secret_variables, []}
    end
  end

  defp build_operation_payload(execution, target, "script", secret_vars, _creds, _actor) do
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
       compiled.variables, compiled.secret_variables, []}
    end
  end

  defp build_operation_payload(execution, target, "rollback", _secret_vars, _creds, actor) do
    rev_id =
      if target.state == :rolling_back do
        target.pre_revision_id
      else
        execution.restore_revision_id
      end

    with true <- is_binary(rev_id) and rev_id != "",
         {:ok, %Revision{body: body, device_uid: rev_device_uid, config_format: rev_fmt} = rev} <-
           Revision.get_by_id(rev_id, actor: actor),
         :ok <- Validator.validate_restore_allowed(rev),
         true <- rev_fmt == "cli_text" || {:error, :unsupported_cli_restore_format},
         :ok <- ensure_revision_device_matches(rev_device_uid, target.device_uid),
         :ok <- ChasmCompiler.validate_restore(target.vendor_syntax, body) do
      sha = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)
      compressed = :zlib.gzip(body)

      {:ok, %{restore_body_gzip_b64: Base.encode64(compressed), restore_body_sha256: sha}, %{},
       %{}, []}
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

  defp seal_command_secrets(
         assignment,
         return_id,
         creds,
         runtime_secrets,
         sealed_gnmi_ops,
         transport,
         opts
       ) do
    key_b64 = Keyword.get(opts, :envelope_key_b64) || assignment.envelope_key_b64

    bundle =
      if transport == "gnmi" do
        GnmiPayloads.build_gnmi_secret_bundle(creds, runtime_secrets, sealed_gnmi_ops)
      else
        %{
          "username" => creds.username || "",
          "password" => creds.password || "",
          "private_key_pem" => creds.private_key_pem || "",
          "enable_password" => creds.enable_password || "",
          "secret_variables" => runtime_secrets || %{}
        }
      end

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

  defp positive_int_or(val, _fallback) when is_integer(val) and val > 0, do: val
  defp positive_int_or(_val, fallback), do: fallback

  @doc """
  Append the outcome of the currently bound credential rule (if any) to
  `metadata["credential_attempts"]`.
  """
  def append_credential_attempt(metadata, status, error_msg \\ nil)
      when status in ["succeeded", "failed"] do
    meta = metadata || %{}

    case Map.get(meta, "credential_rule_id") do
      rule_id when is_binary(rule_id) and rule_id != "" ->
        entry =
          maybe_put_attempt_error(
            %{
              "rule_id" => rule_id,
              "status" => status,
              "at" => DateTime.to_iso8601(DateTime.utc_now())
            },
            error_msg
          )

        attempts = (Map.get(meta, "credential_attempts") || []) ++ [entry]
        Map.put(meta, "credential_attempts", attempts)

      _ ->
        meta
    end
  end

  defp maybe_put_attempt_error(entry, error_msg) when is_binary(error_msg) and error_msg != "",
    do: Map.put(entry, "error", error_msg)

  defp maybe_put_attempt_error(entry, _), do: entry

  @doc """
  Advance a target to the next matching credential rule after an explicit
  `ssh_auth_failed:` or `enable_auth_failed:` failure (audited, zero secrets).
  """
  def maybe_fallback_credential(execution, target, error_msg, actor) do
    meta = target.metadata || %{}
    failed_rule_id = Map.get(meta, "credential_rule_id")
    tried = Map.get(meta, "tried_credential_rule_ids") || []
    remaining = Map.get(meta, "credential_remaining_fallbacks") || 0
    explicit_rule = get_in(execution.metadata || %{}, ["credential_rule_id"])

    if execution.state == :running and target.transport_used != "gnmi" and
         auth_failure_error?(error_msg) and
         is_nil(explicit_rule) and is_binary(failed_rule_id) and remaining > 0 and
         length(tried) < CredentialResolver.max_candidates() - 1 do
      next_tried = Enum.uniq(tried ++ [failed_rule_id])
      next_attempt = target.attempt_count + 1

      next_return_id =
        TargetLifecycle.deterministic_return_id(
          target.execution_id,
          target.device_uid,
          target.state,
          next_attempt
        )

      next_meta =
        meta
        |> append_credential_attempt("failed", error_msg)
        |> Map.drop([
          "dispatched_return_id",
          "maybe_dispatched_return_id",
          "attempt_deadline_at",
          "credential_rule_id",
          "credential_remaining_fallbacks"
        ])
        |> Map.merge(%{
          "phase_attempt" => 0,
          "tried_credential_rule_ids" => next_tried
        })

      case NcmExecutionTarget.record_dispatch(
             target,
             %{
               return_id: next_return_id,
               attempt_count: next_attempt,
               next_run_at: DateTime.utc_now(),
               metadata: next_meta
             },
             actor: actor
           ) do
        {:ok, updated} ->
          Logger.info("NCM credential fallback advancing to next rule",
            target_id: target.id,
            device_uid: target.device_uid,
            failed_rule_id: failed_rule_id,
            attempt: next_attempt,
            reason: error_msg
          )

          {:fallback, updated}

        {:error, reason} ->
          {:error, reason}
      end
    else
      :none
    end
  end

  defp auth_failure_error?(msg) when is_binary(msg) do
    String.starts_with?(msg, "ssh_auth_failed:") or
      String.starts_with?(msg, "enable_auth_failed:")
  end

  defp auth_failure_error?(_), do: false
end
