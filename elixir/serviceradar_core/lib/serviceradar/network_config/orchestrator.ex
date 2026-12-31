defmodule ServiceRadar.NetworkConfig.Orchestrator do
  @moduledoc """
  DBOS-style durable NCM execution orchestrator.

  Coordinates:
  - Canary gating (`canary_count`) and bounded concurrency (`max_concurrency`).
  - Deterministic `return_id` derived from `(execution_id, target_id, phase, attempt)`
    so pod crashes/restarts resume safely without double-pushing `C_SEQUENCE` scripts.
  - `AshCloak` decryption of `secret: true` runtime variables strictly at dispatch time.
  - Unified CNPG credential resolution via `network_credential_secrets` /
    `network_credential_rules` (`ServiceRadar.Credentials.SecretBroker`).
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.SecretBroker
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Diagnostic
  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.Ingest
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.ReturnDispatcher
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Script

  require Ash.Query

  @spec deterministic_return_id(String.t(), String.t(), atom() | String.t(), non_neg_integer()) ::
          String.t()
  def deterministic_return_id(execution_id, target_id, phase, attempt \\ 1) do
    raw = "#{execution_id}:#{target_id}:#{phase}:#{attempt}"
    digest = :sha256 |> :crypto.hash(raw) |> Base.encode16(case: :lower) |> binary_part(0, 24)
    "ncm-#{digest}"
  end

  @doc "Called by AshOban `resume_checkpoint` trigger on `NcmExecutionTarget`."
  @spec resume_target_changeset(Ash.Changeset.t()) :: Ash.Changeset.t()
  def resume_target_changeset(changeset) do
    next_at = DateTime.shift(DateTime.utc_now(), second: 30)
    Ash.Changeset.force_change_attribute(changeset, :next_run_at, next_at)
  end

  @doc """
  Create an `NcmExecution` and its per-device `NcmExecutionTarget` rows.
  Encrypts `secret_variables` via `AshCloak`.
  """
  @spec launch_execution(map(), [map()], keyword()) ::
          {:ok, NcmExecution.t(), [NcmExecutionTarget.t()]} | {:error, term()}
  def launch_execution(attrs, devices, opts \\ []) when is_map(attrs) and is_list(devices) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    secret_vars = Map.get(attrs, :secret_variables) || %{}
    encrypted_json = if map_size(secret_vars) > 0, do: Jason.encode!(secret_vars)
    canary_count = Map.get(attrs, :canary_count, 1)

    initial_state =
      if Map.get(attrs, :approval_required, false), do: :awaiting_approval, else: :running

    create_attrs =
      attrs
      |> Map.put(:secret_variables, encrypted_json)
      |> Map.put(:state, initial_state)
      |> Map.put(:canary_count, canary_count)

    with {:ok, execution} <- NcmExecution.create(create_attrs, actor: actor),
         {:ok, targets} <- create_targets(execution, devices, canary_count, actor) do
      {:ok, execution, targets}
    end
  end

  @doc """
  Handle a reassembled, SHA-256-verified `record-relay:v1` payload from
  `serviceradar-ncm-chasm`. Correlates to `NcmExecutionTarget` by `return_id`
  when present so restarts never double-push.
  """
  @spec handle_relay_result(map(), keyword()) :: :ok | {:error, term()}
  def handle_relay_result(result, opts \\ []) when is_map(result) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    return_id = Map.get(result, "return_id")
    status = Map.get(result, "status")
    body = Map.get(result, "body", "")
    trace = result |> Map.get("trace_redacted", "") |> Downparser.redact_trace()

    # Ingest successful backup payloads verbatim into revisions + captures + stanzas.
    ingest_res =
      if status == "succeeded" and Map.get(result, "operation") in ["backup", nil] and body != "" do
        Ingest.submit(
          %{
            device_uid: Map.get(result, "device_uid"),
            source: "ncm-chasm",
            config_kind: Map.get(result, "config_kind", "running"),
            vendor_syntax: Map.get(result, "vendor_syntax"),
            return_id: return_id,
            body: body
          },
          Keyword.merge([actor: actor], Keyword.take(opts, [:parser, :projector]))
        )
      else
        :skip
      end

    case {return_id, ingest_res} do
      {rid, _} when is_binary(rid) and rid != "" ->
        advance_target_for_return(rid, result, ingest_res, trace, actor, opts)

      {_, {:error, reason}} ->
        {:error, reason}

      _ ->
        :ok
    end
  end

  @doc "Dispatch a single target's current durable phase if not yet dispatched."
  @spec dispatch_phase(NcmExecution.t(), NcmExecutionTarget.t(), keyword()) ::
          {:ok, NcmExecutionTarget.t()} | {:error, term()}
  def dispatch_phase(%NcmExecution{} = execution, %NcmExecutionTarget{} = target, opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    dispatcher = Keyword.get(opts, :dispatcher, &ReturnDispatcher.dispatch/4)

    agent_id =
      Keyword.get(opts, :agent_id) || get_in(execution.metadata || %{}, ["agent_id"]) ||
        "default-agent"

    addon_instance =
      Keyword.get(opts, :addon_instance) || get_in(execution.metadata || %{}, ["addon_instance"]) ||
        "ncm-1"

    {phase, attempt} = {target.state, target.attempt_count + 1}

    return_id =
      target.return_id || deterministic_return_id(execution.id, target.device_uid, phase, attempt)

    with {:ok, command} <- build_command(execution, target, return_id, opts),
         :ok <- dispatcher.(agent_id, addon_instance, command, Keyword.take(opts, [:publisher])) do
      next_at = DateTime.shift(DateTime.utc_now(), minute: 2)

      case phase do
        :pending ->
          NcmExecutionTarget.begin_pre_backup(
            target,
            %{return_id: return_id, attempt_count: attempt, next_run_at: next_at},
            actor: actor
          )

        :pre_backup ->
          NcmExecutionTarget.begin_executing(
            target,
            %{return_id: return_id, attempt_count: attempt, next_run_at: next_at},
            actor: actor
          )

        _ ->
          {:ok, target}
      end
    end
  end

  @doc "Select eligible next targets respecting canary gating and bounded concurrency."
  @spec eligible_targets([NcmExecutionTarget.t()], NcmExecution.t()) :: [NcmExecutionTarget.t()]
  def eligible_targets(targets, %NcmExecution{} = execution) do
    in_flight =
      Enum.count(
        targets,
        &(&1.state in [:pre_backup, :executing, :post_backup, :verifying, :rolling_back])
      )

    slots = max(execution.max_concurrency - in_flight, 0)
    canaries = Enum.filter(targets, & &1.is_canary)
    canaries_passed? = canaries == [] or Enum.all?(canaries, &(&1.state == :completed))

    pending =
      targets
      |> Enum.filter(&(&1.state == :pending))
      |> Enum.filter(fn t -> canaries_passed? or t.is_canary end)

    Enum.take(pending, slots)
  end

  defp advance_target_for_return(return_id, result, ingest_res, trace, actor, opts) do
    case NcmExecutionTarget.get_by_return_id(return_id, actor: actor) do
      {:ok, %NcmExecutionTarget{} = target} ->
        status = Map.get(result, "status")
        rev_id = extract_revision_id(ingest_res)
        body = Map.get(result, "body", "")
        err = Map.get(result, "error")

        res =
          cond do
            status != "succeeded" ->
              if target.state == :rolling_back do
                NcmExecutionTarget.mark_rollback_failed(
                  target,
                  %{last_error: err || "rollback_failed", redacted_trace: trace},
                  actor: actor
                )
              else
                NcmExecutionTarget.fail(
                  target,
                  %{last_error: err || "execution_failed", redacted_trace: trace},
                  actor: actor
                )
              end

            target.state == :pre_backup ->
              NcmExecutionTarget.begin_executing(
                target,
                %{
                  pre_revision_id: rev_id,
                  return_id:
                    deterministic_return_id(
                      target.execution_id,
                      target.device_uid,
                      :executing,
                      target.attempt_count + 1
                    ),
                  next_run_at: DateTime.shift(DateTime.utc_now(), minute: 2)
                },
                actor: actor
              )

            target.state == :executing ->
              NcmExecutionTarget.begin_post_backup(
                target,
                %{
                  output_body: body,
                  redacted_trace: trace,
                  return_id:
                    deterministic_return_id(
                      target.execution_id,
                      target.device_uid,
                      :post_backup,
                      target.attempt_count + 1
                    ),
                  next_run_at: DateTime.shift(DateTime.utc_now(), minute: 2)
                },
                actor: actor
              )

            target.state == :post_backup ->
              NcmExecutionTarget.complete(
                target,
                %{post_revision_id: rev_id, output_body: body, redacted_trace: trace},
                actor: actor
              )

            target.state == :rolling_back ->
              NcmExecutionTarget.mark_rolled_back(target, %{redacted_trace: trace}, actor: actor)

            target.state == :verifying ->
              NcmExecutionTarget.complete(
                target,
                %{post_revision_id: rev_id, output_body: body, redacted_trace: trace},
                actor: actor
              )

            true ->
              {:ok, target}
          end

        case res do
          {:ok, _} ->
            _ = maybe_finalize_execution(target.execution_id, actor, opts)
            :ok

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        :ok
    end
  end

  defp maybe_finalize_execution(execution_id, actor, _opts) do
    with {:ok, execution} <- NcmExecution.get_by_id(execution_id, actor: actor),
         {:ok, targets} <- NcmExecutionTarget.list_for_execution(execution_id, actor: actor) do
      terminal = [:completed, :failed, :rolled_back, :rollback_failed]

      if targets != [] and Enum.all?(targets, &(&1.state in terminal)) do
        if Enum.any?(targets, &(&1.state in [:failed, :rollback_failed])) do
          NcmExecution.fail(execution, %{error_summary: "one or more targets failed"},
            actor: actor
          )
        else
          NcmExecution.complete(execution, %{}, actor: actor)
        end
      end
    end
  end

  defp create_targets(execution, devices, canary_count, actor) do
    results =
      devices
      |> Enum.with_index()
      |> Enum.reduce_while([], fn {dev, idx}, acc ->
        uid = Map.get(dev, :device_uid) || Map.get(dev, "device_uid")
        host = Map.get(dev, :host) || Map.get(dev, "host")

        syntax =
          Map.get(dev, :vendor_syntax) || Map.get(dev, "vendor_syntax") || execution.vendor_syntax ||
            "cisco_ios"

        is_canary = idx < canary_count

        attrs = %{
          execution_id: execution.id,
          device_uid: uid,
          host: host,
          vendor_syntax: syntax,
          is_canary: is_canary,
          next_run_at: DateTime.utc_now()
        }

        case NcmExecutionTarget.create(attrs, actor: actor) do
          {:ok, target} -> {:cont, [target | acc]}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case results do
      {:error, reason} -> {:error, reason}
      list -> {:ok, Enum.reverse(list)}
    end
  end

  defp build_command(execution, target, return_id, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    creds = resolve_ssh_credentials(target, opts)
    secret_vars = decrypt_secret_variables(execution, actor)

    base = %{
      return_id: return_id,
      device_uid: target.device_uid,
      host: target.host || target.device_uid,
      port: creds[:port] || 22,
      transport: creds[:transport] || "ssh",
      config_kind: "running",
      vendor_syntax: target.vendor_syntax,
      ssh_host_key_policy: creds[:ssh_host_key_policy] || "known_hosts",
      expected_host_key: creds[:expected_host_key] || "",
      username: creds[:username] || "",
      password: creds[:password] || "",
      private_key_pem: creds[:private_key_pem] || "",
      variables: execution.runtime_variables || %{},
      secret_variables: secret_vars
    }

    case execution.kind do
      :backup ->
        {:ok, Map.put(base, :operation, "backup")}

      :diagnostic ->
        with {:ok, diag} <- Diagnostic.get_by_id(execution.diagnostic_id, actor: actor),
             {:ok, compiled} <-
               ChasmCompiler.compile_diagnostic(
                 diag.cli_template,
                 diag.variables,
                 target.vendor_syntax,
                 Map.merge(execution.runtime_variables || %{}, secret_vars),
                 name: diag.name,
                 timeout_seconds: diag.timeout_seconds
               ) do
          {:ok,
           Map.merge(base, %{
             operation: "diagnostic",
             fsm_json: compiled.fsm_json,
             variables: compiled.variables,
             secret_variables: compiled.secret_variables
           })}
        end

      :script ->
        with {:ok, script} <- Script.get_by_id(execution.script_id, actor: actor),
             {:ok, compiled} <-
               ChasmCompiler.compile_script(
                 script.cli_template,
                 script.variables,
                 target.vendor_syntax,
                 Map.merge(execution.runtime_variables || %{}, secret_vars),
                 name: script.name,
                 timeout_seconds: script.timeout_seconds
               ) do
          {:ok,
           Map.merge(base, %{
             operation: "script",
             fsm_json: compiled.fsm_json,
             variables: compiled.variables,
             secret_variables: compiled.secret_variables
           })}
        end

      :restore ->
        with {:ok, rev} <- Revision.get_by_id(execution.restore_revision_id, actor: actor),
             {:ok, compiled} <-
               ChasmCompiler.compile_script(
                 rev.body,
                 [],
                 target.vendor_syntax,
                 %{},
                 name: "ncm-restore-#{rev.id}"
               ) do
          {:ok, Map.merge(base, %{operation: "rollback", fsm_json: compiled.fsm_json})}
        end
    end
  end

  defp resolve_ssh_credentials(target, opts) do
    case Keyword.get(opts, :credentials) do
      creds when is_map(creds) ->
        creds

      _ ->
        actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))

        with {:ok, rules} <-
               NetworkCredentialRule
               |> Ash.Query.filter(
                 enabled == true and auth_method in [:ssh_private_key, :username_password]
               )
               |> Ash.Query.sort(priority: :asc)
               |> Ash.read(actor: actor),
             %NetworkCredentialRule{} = rule <- List.first(rules),
             {:ok, resolved} <-
               SecretBroker.resolve_network_credential_secret(rule.secret_id, actor: actor) do
          %{
            username: resolved.secret.username,
            password: if(rule.auth_method == :username_password, do: resolved.value, else: ""),
            private_key_pem:
              if(rule.auth_method == :ssh_private_key, do: resolved.value, else: ""),
            ssh_host_key_policy: to_string(rule.ssh_host_key_policy || :known_hosts),
            expected_host_key: get_in(rule.metadata || %{}, ["expected_host_key"]) || "",
            host: target.host
          }
        else
          _ -> %{}
        end
    end
  end

  defp decrypt_secret_variables(execution, actor) do
    with {:ok, loaded} <-
           NcmExecution
           |> Ash.Query.filter(id == ^execution.id)
           |> Ash.Query.load(:secret_variables)
           |> Ash.read_one(actor: actor),
         raw when is_binary(raw) and raw != "" <- loaded && loaded.secret_variables,
         {:ok, decoded} when is_map(decoded) <- Jason.decode(raw) do
      decoded
    else
      _ -> %{}
    end
  end

  defp extract_revision_id({:ok, _status, %Revision{id: id}}), do: id
  defp extract_revision_id({:ok, _status, %Revision{id: id}, _facts}), do: id
  defp extract_revision_id(_), do: nil
end
