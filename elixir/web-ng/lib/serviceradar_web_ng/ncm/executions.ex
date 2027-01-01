defmodule ServiceRadarWebNG.Ncm.Executions do
  @moduledoc """
  Durable execution lifecycle, on-demand capture, and inline restore actions
  for `ServiceRadarWebNG.Ncm`.
  """

  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.Orchestrator.ExecutionLauncher
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.TargetResolver
  alias ServiceRadarWebNG.Ncm

  @perm_view "ncm.configs.view"
  @perm_diag "ncm.diagnostics.run"
  @perm_restore "ncm.configs.restore"

  def list_executions(scope) do
    with :ok <- Ncm.authorize(scope, @perm_view) do
      NcmExecution.list_recent(scope: scope)
    end
  end

  def get_execution(scope, id) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         {:ok, targets} <- NcmExecutionTarget.list_for_execution(id, scope: scope) do
      {:ok, %{execution: exec, targets: targets}}
    end
  end

  def trigger_capture(scope, device_uid, attrs \\ %{}) do
    raw_kind =
      if is_map(attrs),
        do: Map.get(attrs, "config_kind", Map.get(attrs, :config_kind, "running")),
        else: :invalid

    with :ok <- Ncm.authorize(scope, @perm_diag),
         {:ok, uid} <- validate_non_blank_string(device_uid, :invalid_device_uid),
         {:ok, config_kind} <- validate_config_kind_param(raw_kind),
         {:ok, target} <- TargetResolver.resolve_device(uid, actor: Ncm.scope_actor(scope)),
         :ok <- ChasmCompiler.validate_config_kind(target.vendor_syntax, config_kind) do
      Orchestrator.launch_execution(
        %{
          kind: :backup,
          target_query: "in:devices uid:#{uid}",
          vendor_syntax: target.vendor_syntax,
          canary_count: 1,
          max_concurrency: 1,
          requested_by_actor_id: Ncm.actor_id(scope),
          metadata: %{"config_kind" => config_kind}
        },
        [target],
        actor: Ncm.scope_actor(scope)
      )
    end
  end

  def launch_execution(scope, attrs, devices) when is_map(attrs) do
    kind = Map.get(attrs, :kind) || Map.get(attrs, "kind")

    with {:ok, normalized_kind} <- normalize_generic_kind(kind),
         {:ok, validated_attrs} <- validate_execution_attrs(attrs, normalized_kind),
         rollback? = Map.get(validated_attrs, :rollback_on_failure) == true,
         :ok <-
           Ncm.authorize_all(
             scope,
             ExecutionKindPermission.required_permissions(normalized_kind, rollback?)
           ),
         {:ok, resolved_devices, effective_target_query} <-
           resolve_execution_devices(devices, validated_attrs, scope) do
      exec_attrs =
        validated_attrs
        |> Map.put(:kind, normalized_kind)
        |> Map.put(:target_query, effective_target_query)
        |> Map.put(:requested_by_actor_id, Ncm.actor_id(scope))

      Orchestrator.launch_execution(exec_attrs, resolved_devices, actor: Ncm.scope_actor(scope))
    end
  end

  def launch_execution(_scope, _attrs, _devices), do: {:error, :invalid_execution_payload}

  def approve_execution(scope, id) do
    with :ok <- Ncm.authorize(scope, @perm_restore),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         {:ok, approved} <-
           NcmExecution.approve(exec, %{approved_by_actor_id: Ncm.actor_id(scope)}, scope: scope),
         :ok <- Orchestrator.wake_pending_targets(approved.id) do
      {:ok, approved}
    end
  end

  def pause_execution(scope, id) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         :ok <-
           Ncm.authorize_all(
             scope,
             ExecutionKindPermission.required_permissions(
               exec.kind,
               exec.rollback_on_failure == true
             )
           ) do
      NcmExecution.pause(exec, %{}, scope: scope)
    end
  end

  def resume_execution(scope, id) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         :ok <-
           Ncm.authorize_all(
             scope,
             ExecutionKindPermission.required_permissions(
               exec.kind,
               exec.rollback_on_failure == true
             )
           ),
         {:ok, resumed} <- NcmExecution.start_execution(exec, %{}, scope: scope),
         :ok <- Orchestrator.wake_pending_targets(resumed.id) do
      {:ok, resumed}
    end
  end

  def cancel_execution(scope, id) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         :ok <-
           Ncm.authorize_all(
             scope,
             ExecutionKindPermission.required_permissions(
               exec.kind,
               exec.rollback_on_failure == true
             )
           ),
         {:ok, cancelled} <-
           NcmExecution.cancel(exec, %{error_summary: "cancelled by operator"}, scope: scope) do
      Orchestrator.cancel_execution_targets(cancelled.id)
      {:ok, cancelled}
    end
  end

  def restore_revision(scope, revision_id, device_uid) do
    with :ok <- Ncm.authorize(scope, @perm_restore),
         {:ok, rev_uuid} <- validate_uuid_param(revision_id, :invalid_revision_id),
         {:ok, uid} <- validate_non_blank_string(device_uid, :invalid_device_uid),
         {:ok, %Revision{} = rev} <- Revision.get_by_id(rev_uuid, scope: scope),
         {:ok, target} <- TargetResolver.resolve_device(uid, actor: Ncm.scope_actor(scope)),
         :ok <- ensure_revision_device_matches(rev, target),
         :ok <- ensure_revision_vendor_matches(rev, target) do
      Orchestrator.launch_execution(
        %{
          kind: :restore,
          restore_revision_id: rev.id,
          target_query: "in:devices uid:#{uid}",
          vendor_syntax: target.vendor_syntax,
          approval_required: false,
          canary_count: 1,
          max_concurrency: 1,
          requested_by_actor_id: Ncm.actor_id(scope),
          metadata: %{"config_kind" => to_string(rev.config_kind)}
        },
        [target],
        actor: Ncm.scope_actor(scope)
      )
    end
  end

  defp resolve_execution_devices(devices, _attrs, _scope) when not is_list(devices) do
    {:error, :invalid_devices}
  end

  defp resolve_execution_devices([], attrs, _scope) do
    query = Map.get(attrs, :target_query) || Map.get(attrs, "target_query")
    vendor = Map.get(attrs, :vendor_syntax) || Map.get(attrs, "vendor_syntax")

    if is_binary(query) and String.trim(query) != "" do
      trimmed = String.trim(query)

      with {:ok, resolved} <- TargetResolver.resolve_target_query(trimmed, vendor) do
        {:ok, resolved, trimmed}
      end
    else
      {:error, :target_query_required}
    end
  end

  defp resolve_execution_devices(devices, attrs, scope) when is_list(devices) do
    raw_query = Map.get(attrs, :target_query) || Map.get(attrs, "target_query")

    if is_binary(raw_query) and String.trim(raw_query) != "" do
      {:error, :conflicting_target_selection}
    else
      resolve_explicit_devices(devices, scope)
    end
  end

  defp resolve_explicit_devices(devices, scope) do
    devices
    |> Enum.reduce_while({:ok, []}, fn
      dev, {:ok, acc} when is_map(dev) ->
        uid = Map.get(dev, :device_uid) || Map.get(dev, "device_uid")

        if not is_binary(uid) or String.trim(uid) == "" do
          {:halt, {:error, :invalid_target}}
        else
          case TargetResolver.resolve_device(String.trim(uid), actor: Ncm.scope_actor(scope)) do
            {:ok, resolved} -> {:cont, {:ok, [resolved | acc]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end

      _other, _acc ->
        {:halt, {:error, :invalid_devices}}
    end)
    |> case do
      {:ok, list} ->
        resolved = Enum.reverse(list)
        {:ok, resolved, derive_target_query(resolved)}

      {:error, _} = err ->
        err
    end
  end

  defp derive_target_query([%{device_uid: uid}]), do: "in:devices uid:#{uid}"

  defp derive_target_query(devices) when is_list(devices) do
    uids = devices |> Enum.map(& &1.device_uid) |> Enum.uniq()
    "in:devices uid:(#{Enum.join(uids, ",")})"
  end

  defp validate_execution_attrs(attrs, kind) do
    with :ok <- validate_optional_string(Map.get(attrs, :target_query), :invalid_target_query),
         :ok <- validate_optional_string(Map.get(attrs, :vendor_syntax), :invalid_vendor_syntax),
         :ok <- validate_optional_uuid(Map.get(attrs, :script_id), :invalid_script_id),
         :ok <- validate_optional_uuid(Map.get(attrs, :diagnostic_id), :invalid_diagnostic_id),
         :ok <-
           validate_optional_uuid(Map.get(attrs, :restore_revision_id), :invalid_restore_revision_id),
         :ok <- ExecutionLauncher.reject_cross_kind_ids(attrs, kind),
         :ok <- validate_optional_map(Map.get(attrs, :variables), :invalid_variables),
         :ok <-
           validate_kind_boolean_option(
             kind,
             :approval_required,
             Map.get(attrs, :approval_required),
             kind != :diagnostic,
             :invalid_approval_required
           ),
         :ok <-
           validate_kind_boolean_option(
             kind,
             :rollback_on_failure,
             Map.get(attrs, :rollback_on_failure),
             kind == :script,
             :invalid_rollback_on_failure
           ),
         {:ok, cfg_kind} <- validate_kind_config_kind(kind, Map.get(attrs, :config_kind)) do
      cleaned =
        attrs
        |> Map.delete(:config_kind)
        |> maybe_put_config_kind_metadata(cfg_kind)

      {:ok, cleaned}
    end
  end

  defp validate_kind_boolean_option(_kind, _opt, nil, _allowed?, _invalid_err), do: :ok

  defp validate_kind_boolean_option(kind, opt, _val, false, _invalid_err),
    do: {:error, {:unsupported_option_for_kind, kind, opt}}

  defp validate_kind_boolean_option(_kind, _opt, val, true, _invalid_err) when is_boolean(val), do: :ok

  defp validate_kind_boolean_option(_kind, _opt, _val, true, invalid_err), do: {:error, invalid_err}

  defp validate_kind_config_kind(_kind, nil), do: {:ok, nil}
  defp validate_kind_config_kind(:backup, v), do: validate_config_kind_param(v)

  defp validate_kind_config_kind(kind, _v), do: {:error, {:unsupported_option_for_kind, kind, :config_kind}}

  defp maybe_put_config_kind_metadata(attrs, nil), do: attrs

  defp maybe_put_config_kind_metadata(attrs, cfg_kind) do
    meta = Map.put(Map.get(attrs, :metadata) || %{}, "config_kind", cfg_kind)
    Map.put(attrs, :metadata, meta)
  end

  defp validate_non_blank_string(v, err) when is_binary(v) do
    trimmed = String.trim(v)
    if trimmed == "", do: {:error, err}, else: {:ok, trimmed}
  end

  defp validate_non_blank_string(_, err), do: {:error, err}

  defp validate_optional_string(nil, _err), do: :ok
  defp validate_optional_string(v, _err) when is_binary(v), do: :ok
  defp validate_optional_string(_, err), do: {:error, err}

  defp validate_optional_map(nil, _err), do: :ok
  defp validate_optional_map(v, _err) when is_map(v), do: :ok
  defp validate_optional_map(_, err), do: {:error, err}

  defp validate_optional_uuid(nil, _err), do: :ok
  defp validate_optional_uuid("", _err), do: :ok

  defp validate_optional_uuid(v, err) do
    case validate_uuid_param(v, err) do
      {:ok, _} -> :ok
      {:error, _} = e -> e
    end
  end

  defp validate_uuid_param(v, err) when is_binary(v) do
    case Ecto.UUID.cast(String.trim(v)) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, err}
    end
  end

  defp validate_uuid_param(_, err), do: {:error, err}

  defp validate_config_kind_param(v) when v in ["running", :running], do: {:ok, "running"}
  defp validate_config_kind_param(v) when v in ["startup", :startup], do: {:ok, "startup"}
  defp validate_config_kind_param(other), do: {:error, {:invalid_config_kind, other}}

  defp ensure_revision_device_matches(%Revision{device_uid: rev_uid}, %{device_uid: target_uid})
       when rev_uid == target_uid, do: :ok

  defp ensure_revision_device_matches(%Revision{device_uid: rev_uid}, %{device_uid: target_uid}),
    do: {:error, {:revision_device_mismatch, rev_uid, target_uid}}

  defp ensure_revision_vendor_matches(%Revision{vendor_syntax: rev_vendor}, %{vendor_syntax: target_vendor})
       when rev_vendor == target_vendor, do: :ok

  defp ensure_revision_vendor_matches(%Revision{vendor_syntax: rev_vendor}, %{vendor_syntax: target_vendor}),
    do: {:error, {:revision_vendor_mismatch, rev_vendor, target_vendor}}

  @doc "Normalize a generic execution kind (`script`, `diagnostic`, or `backup`)."
  @spec normalize_generic_kind(term()) ::
          {:ok, :script | :diagnostic | :backup} | {:error, {:invalid_execution_kind, term()}}
  def normalize_generic_kind(k) when k in [:script, "script"], do: {:ok, :script}
  def normalize_generic_kind(k) when k in [:diagnostic, "diagnostic"], do: {:ok, :diagnostic}
  def normalize_generic_kind(k) when k in [:backup, "backup"], do: {:ok, :backup}
  def normalize_generic_kind(other), do: {:error, {:invalid_execution_kind, other}}
end
