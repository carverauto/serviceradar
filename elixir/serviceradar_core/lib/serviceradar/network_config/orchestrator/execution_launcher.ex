defmodule ServiceRadar.NetworkConfig.Orchestrator.ExecutionLauncher do
  @moduledoc """
  Validates, authorizes, resolves per-target transport (failing fast on
  explicit gNMI or missing eligibility), snapshots approved templates, encrypts
  secret runtime variables, and atomically creates `NcmExecution` and
  `NcmExecutionTarget` rows.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission
  alias ServiceRadar.NetworkConfig.Diagnostic
  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.IrProjector
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.GnmiPayloads
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetTransportValidator, as: Validator
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Script
  alias ServiceRadar.Repo

  @valid_kinds [:script, :diagnostic, :backup, :restore]

  @doc """
  Validate, authorize, split & encrypt secret variables, and atomically create
  an `NcmExecution` plus its per-device `NcmExecutionTarget` rows.

  For a script without a `script_id`, internal callers can supply `"ir_intent"`
  in `:metadata`. All targets must share a vendor syntax. The rendered script
  requires approval and backups before and after execution.
  """
  @spec launch_execution(map(), [map()], keyword()) ::
          {:ok, NcmExecution.t(), [NcmExecutionTarget.t()]} | {:error, term()}
  def launch_execution(attrs, devices, opts \\ []) when is_map(attrs) and is_list(devices) do
    caller_actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    system_actor = SystemActor.system(:ncm_orchestrator)

    with {:ok, kind} <- validate_kind(Map.get(attrs, :kind)),
         :ok <- authorize_launch(caller_actor, kind),
         {:ok, normalized_devices} <- validate_devices(devices, attrs),
         {:ok, validated, resolved_devices} <-
           validate_and_resolve(kind, attrs, normalized_devices, system_actor, opts),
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
                    create_targets(
                      exec,
                      resolved_devices,
                      canary_count,
                      Map.get(validated, :compiled_scope_targets),
                      system_actor
                    ) do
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

  defp validate_kind(kind) when kind in @valid_kinds, do: {:ok, kind}
  defp validate_kind(other), do: {:error, {:invalid_execution_kind, other}}

  defp authorize_launch(%{role: :system}, _kind), do: :ok

  defp authorize_launch(actor, kind) when is_map(actor) do
    case ExecutionKindPermission.permission_for_kind(kind) do
      nil -> {:error, :forbidden}
      perm -> if RBAC.has_permission?(actor, perm), do: :ok, else: {:error, :forbidden}
    end
  end

  defp authorize_launch(_, _), do: {:error, :forbidden}

  defp authorize_rollback(_actor, false), do: :ok
  defp authorize_rollback(%{role: :system}, true), do: :ok

  defp authorize_rollback(actor, true) when is_map(actor) do
    if RBAC.has_permission?(actor, "ncm.configs.restore"), do: :ok, else: {:error, :forbidden}
  end

  defp validate_devices([], _attrs), do: {:error, :no_targets}

  defp validate_devices(devices, attrs) do
    default_vendor = Map.get(attrs, :vendor_syntax)

    devices
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn dev, {:ok, acc, seen} ->
      uid = Map.get(dev, :device_uid) || Map.get(dev, "device_uid")
      host = Map.get(dev, :host) || Map.get(dev, "host")
      raw_vendor = Map.get(dev, :vendor_syntax) || Map.get(dev, "vendor_syntax") || default_vendor

      cond do
        not is_binary(uid) or String.trim(uid) == "" ->
          {:halt, {:error, :invalid_target}}

        MapSet.member?(seen, uid) ->
          {:halt, {:error, {:duplicate_target, uid}}}

        not is_binary(host) or String.trim(host) == "" ->
          {:halt, {:error, {:missing_device_host, uid}}}

        true ->
          vendor =
            if is_binary(raw_vendor) and String.trim(raw_vendor) != "",
              do: ChasmCompiler.normalize_vendor(raw_vendor),
              else: "openconfig"

          entry = %{
            device_uid: String.trim(uid),
            host: String.trim(host),
            vendor_syntax: vendor,
            agent_id: Map.get(dev, :agent_id) || Map.get(dev, "agent_id"),
            gateway_id: Map.get(dev, :gateway_id) || Map.get(dev, "gateway_id"),
            partition: Map.get(dev, :partition) || Map.get(dev, "partition"),
            pool_id: Map.get(dev, :pool_id) || Map.get(dev, "pool_id"),
            device_metadata:
              Map.get(dev, :device_metadata) || Map.get(dev, "device_metadata") || %{}
          }

          {:cont, {:ok, [entry | acc], MapSet.put(seen, uid)}}
      end
    end)
    |> case do
      {:ok, list, _seen} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp validate_and_resolve(:backup, attrs, devices, _actor, opts) do
    meta = Map.get(attrs, :metadata) || %{}
    cfg_kind = meta["config_kind"] || "running"
    requested = meta["transport"] || "ssh"
    origin = GnmiPath.fetch_origin(meta, "gnmi_origin", "openconfig")
    paths = meta["gnmi_paths"] || ["/"]

    backup_meta =
      meta
      |> Map.put("config_kind", cfg_kind)
      |> Map.put("gnmi_scope_targets", Enum.map(paths, &%{"origin" => origin, "path" => &1}))

    with :ok <- reject_option_if_present(attrs, :rollback_on_failure, :backup),
         :ok <- reject_cross_kind_ids(attrs, :backup),
         {:ok, resolved} <-
           Validator.resolve_devices_transports(devices, :backup, requested, backup_meta, opts),
         cli = Validator.cli_targets(resolved),
         :ok <- Validator.validate_cli_vendors(cli),
         :ok <- Validator.validate_targets_config_kind(cli, cfg_kind) do
      {:ok,
       %{
         variables: %{},
         secret_variables: %{},
         approval_required?: Map.get(attrs, :approval_required, false) == true,
         rollback_on_failure?: false,
         metadata: %{}
       }, resolved}
    end
  end

  defp validate_and_resolve(:restore, attrs, devices, actor, opts) do
    rev_id = Map.get(attrs, :restore_revision_id)
    meta = Map.get(attrs, :metadata) || %{}

    with :ok <- reject_option_if_present(attrs, :rollback_on_failure, :restore),
         :ok <- reject_cross_kind_ids(attrs, :restore),
         true <- is_binary(rev_id) and rev_id != "",
         {:ok, %Revision{} = rev} <- Revision.get_by_id(rev_id, actor: actor),
         :ok <- Validator.validate_restore_allowed(rev),
         :ok <-
           Validator.validate_targets_restore_owner(devices, rev.device_uid, rev.vendor_syntax),
         is_yang = rev.config_format in ["yang_json_ietf", "yang_json"],
         requested = Validator.resolve_restore_transport(rev, meta),
         origin = GnmiPath.fetch_origin(meta, "gnmi_origin", "openconfig"),
         restore_scopes = restore_scope_targets(rev, origin),
         merged_meta =
           meta
           |> Map.put_new("config_kind", to_string(rev.config_kind))
           |> Map.put_new("scope_paths", rev.scope_paths || [])
           |> Map.put("gnmi_scope_targets", restore_scopes)
           |> then(&if(is_yang, do: Map.put(&1, "gnmi_encoding", "json_ietf"), else: &1)),
         {:ok, resolved} <-
           Validator.resolve_devices_transports(devices, :restore, requested, merged_meta, opts),
         :ok <- Validator.validate_restore_by_format(is_yang, rev, resolved, merged_meta) do
      exec_meta =
        then(
          %{"transport" => requested, "scope_paths" => rev.scope_paths || []},
          &if(is_yang, do: Map.put(&1, "gnmi_encoding", "json_ietf"), else: &1)
        )

      {:ok,
       %{
         variables: %{},
         secret_variables: %{},
         approval_required?: Map.get(attrs, :approval_required, false) == true,
         rollback_on_failure?: false,
         metadata: exec_meta
       }, resolved}
    else
      false -> {:error, :missing_restore_revision_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_and_resolve(:script, attrs, devices, actor, opts) do
    script_id = Map.get(attrs, :script_id)
    ir_intent = get_in(attrs, [:metadata, "ir_intent"])

    if is_nil(script_id) and is_map(ir_intent) do
      validate_ir_intent_script(attrs, ir_intent, devices, actor, opts)
    else
      validate_stored_script(script_id, attrs, devices, actor, opts)
    end
  end

  defp validate_and_resolve(:diagnostic, attrs, devices, actor, opts) do
    diag_id = Map.get(attrs, :diagnostic_id)
    inputs = Map.get(attrs, :variables) || %{}
    meta = Map.get(attrs, :metadata) || %{}

    with :ok <- reject_config_kind_if_present(attrs, :diagnostic),
         :ok <- reject_cross_kind_ids(attrs, :diagnostic),
         :ok <- reject_option_if_present(attrs, :approval_required, :diagnostic),
         :ok <- reject_option_if_present(attrs, :rollback_on_failure, :diagnostic),
         true <- is_binary(diag_id) and diag_id != "",
         {:ok, %Diagnostic{} = diag} <- Diagnostic.get_by_id(diag_id, actor: actor),
         {:ok, split} <- ChasmCompiler.validate_and_split_variables(diag.variables, inputs),
         diag_origin = GnmiPath.resolve_origin(diag.gnmi_origin, "openconfig"),
         {:ok, compiled_scopes} <-
           GnmiPayloads.compile_diagnostic_scope_targets(diag, diag_origin, inputs),
         requested = Validator.requested_transport_for_exec_kind(diag.execution_kind, meta),
         diag_meta =
           meta
           |> Map.put_new("gnmi_origin", diag_origin)
           |> Map.put_new("gnmi_encoding", diag.gnmi_encoding || "json_ietf")
           |> put_compiled_scope_targets(compiled_scopes),
         {:ok, resolved} <-
           Validator.resolve_devices_transports(devices, :diagnostic, requested, diag_meta, opts),
         cli = Validator.cli_targets(resolved),
         :ok <- Validator.validate_cli_vendors(cli),
         :ok <- Validator.validate_diagnostic_targets(diag, cli, inputs) do
      normalized_syntaxes = ChasmCompiler.normalize_vendor_list(diag.vendor_syntaxes || [])

      {:ok,
       %{
         variables: split.variables,
         secret_variables: split.secret_variables,
         approval_required?: false,
         rollback_on_failure?: false,
         compiled_scope_targets: compiled_scopes,
         metadata: %{
           "execution_kind" => diag.execution_kind,
           "gnmi_origin" => diag_origin,
           "timeout_seconds" => diag.timeout_seconds,
           "template_snapshot" => %{
             "name" => diag.name,
             "execution_kind" => diag.execution_kind,
             "cli_template" => diag.cli_template,
             "gnmi_origin" => diag_origin,
             "gnmi_paths" => diag.gnmi_paths || [],
             "gnmi_data_type" => diag.gnmi_data_type || "CONFIG",
             "gnmi_encoding" => diag.gnmi_encoding || "json_ietf",
             "variables" => diag.variables,
             "vendor_syntaxes" => normalized_syntaxes,
             "timeout_seconds" => diag.timeout_seconds
           }
         }
       }, resolved}
    else
      false -> {:error, :missing_diagnostic_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_stored_script(script_id, attrs, devices, actor, opts) do
    inputs = Map.get(attrs, :variables) || %{}
    meta = Map.get(attrs, :metadata) || %{}

    with :ok <- reject_config_kind_if_present(attrs, :script),
         :ok <- reject_cross_kind_ids(attrs, :script),
         true <- is_binary(script_id) and script_id != "",
         {:ok, %Script{} = script} <- Script.get_by_id(script_id, actor: actor),
         {:ok, split} <- ChasmCompiler.validate_and_split_variables(script.variables, inputs),
         {:ok, compiled_scopes} <-
           GnmiPayloads.compile_script_scope_targets(script, split.variables),
         requested = Validator.requested_transport_for_exec_kind(script.execution_kind, meta),
         script_meta = put_compiled_scope_targets(meta, compiled_scopes),
         {:ok, resolved} <-
           Validator.resolve_devices_transports(devices, :script, requested, script_meta, opts),
         cli = Validator.cli_targets(resolved),
         :ok <- Validator.validate_cli_vendors(cli),
         :ok <- Validator.validate_script_targets(script, cli) do
      approval? = script.approval_required or Map.get(attrs, :approval_required, false) == true

      rollback? =
        case Map.fetch(attrs, :rollback_on_failure) do
          {:ok, val} when is_boolean(val) -> val
          _ -> script.rollback_on_failure
        end

      with :ok <- Validator.validate_script_rollback(rollback?, script, cli) do
        normalized_syntaxes = ChasmCompiler.normalize_vendor_list(script.vendor_syntaxes || [])

        {:ok,
         %{
           variables: split.variables,
           secret_variables: split.secret_variables,
           approval_required?: approval?,
           rollback_on_failure?: rollback?,
           compiled_scope_targets: compiled_scopes,
           metadata: %{
             "execution_kind" => script.execution_kind,
             "pre_backup" => script.pre_backup,
             "post_backup" => script.post_backup,
             "timeout_seconds" => script.timeout_seconds,
             "template_snapshot" => %{
               "name" => script.name,
               "execution_kind" => script.execution_kind,
               "cli_template" => script.cli_template,
               "gnmi_operations" => script.gnmi_operations || [],
               "variables" => script.variables,
               "vendor_syntaxes" => normalized_syntaxes,
               "timeout_seconds" => script.timeout_seconds
             }
           }
         }, resolved}
      end
    else
      false -> {:error, :missing_script_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_ir_intent_script(attrs, ir_intent, devices, actor, opts) do
    timeout_seconds = positive_int_or(get_in(attrs, [:metadata, "timeout_seconds"]), 90)
    rollback? = Map.get(attrs, :rollback_on_failure, false) == true

    with :ok <- validate_ir_intent_approval(attrs),
         :ok <- reject_config_kind_if_present(attrs, :script),
         :ok <- reject_cross_kind_ids(attrs, :script),
         {:ok, resolved} <-
           Validator.resolve_devices_transports(devices, :script, "ssh", attrs.metadata, opts),
         :ok <- Validator.validate_cli_vendors(resolved),
         {:ok, vendor} <- uniform_device_vendor(devices),
         {:ok, snapshot} <-
           IrProjector.render_script_snapshot(
             ir_intent,
             vendor,
             timeout_seconds,
             Keyword.put(opts, :actor, actor)
           ),
         :ok <- Validator.validate_script_rollback(rollback?, %Script{pre_backup: true}, resolved) do
      {:ok,
       %{
         variables: %{},
         secret_variables: %{},
         approval_required?: true,
         rollback_on_failure?: rollback?,
         metadata: %{
           "execution_kind" => "cli_chasm",
           "pre_backup" => true,
           "post_backup" => true,
           "timeout_seconds" => timeout_seconds,
           "template_snapshot" => snapshot
         }
       }, resolved}
    end
  end

  defp validate_ir_intent_approval(%{approval_required: false}),
    do: {:error, :ir_intent_requires_approval}

  defp validate_ir_intent_approval(_attrs), do: :ok

  defp uniform_device_vendor(devices) do
    case devices |> Enum.map(& &1.vendor_syntax) |> Enum.uniq() do
      [vendor] -> {:ok, vendor}
      _ -> {:error, :mixed_vendor_ir_intent_not_supported}
    end
  end

  defp positive_int_or(val, _fallback) when is_integer(val) and val > 0, do: val
  defp positive_int_or(_val, fallback), do: fallback

  defp restore_scope_targets(%Revision{scope_paths: [_ | _] = list}, _origin), do: list
  defp restore_scope_targets(_rev, origin), do: [%{"origin" => origin, "path" => "/"}]

  defp put_compiled_scope_targets(meta, [_ | _] = targets) do
    default_origin = GnmiPath.fetch_origin(meta, "gnmi_origin", "openconfig")
    first_origin = GnmiPath.fetch_origin(List.first(targets), "origin", default_origin)

    meta
    |> Map.put_new("gnmi_origin", first_origin)
    |> Map.put("gnmi_scope_targets", targets)
  end

  defp put_compiled_scope_targets(meta, _), do: meta

  defp reject_config_kind_if_present(attrs, kind) do
    raw = Map.get(attrs, :config_kind) || get_in(attrs, [:metadata, "config_kind"])
    if is_nil(raw), do: :ok, else: {:error, {:unsupported_option_for_kind, kind, :config_kind}}
  end

  defp reject_option_if_present(attrs, key, kind) do
    if is_nil(Map.get(attrs, key)),
      do: :ok,
      else: {:error, {:unsupported_option_for_kind, kind, key}}
  end

  @doc "Reject template or restore IDs that do not belong to `kind`."
  @spec reject_cross_kind_ids(map(), atom()) ::
          :ok | {:error, {:unsupported_option_for_kind, atom(), atom()}}
  def reject_cross_kind_ids(attrs, kind) when is_map(attrs) do
    forbidden =
      case kind do
        :backup -> [:script_id, :diagnostic_id, :restore_revision_id]
        :restore -> [:script_id, :diagnostic_id]
        :script -> [:diagnostic_id, :restore_revision_id]
        :diagnostic -> [:script_id, :restore_revision_id]
        _ -> []
      end

    Enum.reduce_while(forbidden, :ok, fn key, :ok ->
      case Map.get(attrs, key) do
        nil -> {:cont, :ok}
        "" -> {:cont, :ok}
        _present -> {:halt, {:error, {:unsupported_option_for_kind, kind, key}}}
      end
    end)
  end

  defp maybe_normalize_vendor_attr(attrs) do
    case Map.get(attrs, :vendor_syntax) do
      v when is_binary(v) -> Map.put(attrs, :vendor_syntax, ChasmCompiler.normalize_vendor(v))
      _ -> attrs
    end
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

  defp maybe_start_immediately(exec, false, actor),
    do: NcmExecution.start_execution(exec, %{}, actor: actor)

  defp create_targets(execution, devices, canary_count, compiled_scopes, actor) do
    devices
    |> Enum.with_index()
    |> Enum.reduce_while([], fn {dev, idx}, acc ->
      res = dev.resolved_transport

      meta =
        %{}
        |> maybe_put("agent_id", dev.agent_id)
        |> maybe_put("gateway_id", dev.gateway_id)
        |> maybe_put("partition", dev.partition)
        |> maybe_put("pool_id", Map.get(dev, :pool_id))
        |> Map.put("resolved_port", res.port)
        |> Map.put("transport_reason", Atom.to_string(res.reason))
        |> maybe_put("yang_models", if(res.yang_models != [], do: res.yang_models))
        |> maybe_put("gnmi_version", res.gnmi_version)

      with {:ok, rollback_paths} <-
             resolve_target_rollback_paths(execution, res.transport, compiled_scopes),
           {:ok, target} <-
             NcmExecutionTarget.create(
               %{
                 execution_id: execution.id,
                 device_uid: dev.device_uid,
                 host: dev.host,
                 vendor_syntax: dev.vendor_syntax,
                 transport_used: res.transport,
                 config_format: res.config_format,
                 rollback_paths: rollback_paths,
                 is_canary: idx < canary_count,
                 next_run_at: DateTime.utc_now(),
                 metadata: meta
               },
               actor: actor
             ) do
        {:cont, [target | acc]}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:error, reason} -> {:error, reason}
      list -> {:ok, Enum.reverse(list)}
    end
  end

  defp resolve_target_rollback_paths(%NcmExecution{kind: :script}, "gnmi", [_ | _] = scopes),
    do: {:ok, scopes}

  defp resolve_target_rollback_paths(execution, "gnmi", _scopes) do
    GnmiPayloads.resolve_template_rollback_paths(
      execution.kind,
      execution.metadata || %{},
      execution.runtime_variables || %{}
    )
  end

  defp resolve_target_rollback_paths(_execution, _transport, _scopes), do: {:ok, []}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
