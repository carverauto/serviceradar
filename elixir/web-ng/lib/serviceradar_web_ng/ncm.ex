defmodule ServiceRadarWebNG.Ncm do
  @moduledoc """
  Shared API-first domain boundary for Network Configuration Management (NCM).

  Both HTTP/JSON controllers (`/api/v1/ncm/...`) and LiveView surfaces
  (`/ncm`, `/devices/:uid/configs`) delegate here so authorization
  (`ncm.configs.view`, `ncm.diagnostics.run`, `ncm.scripts.execute`,
  `ncm.configs.restore`), validation, and execution stay in one boundary.
  """

  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.Identity.RBAC.Catalog, as: RBACCatalog
  alias ServiceRadar.NetworkConfig.Capture
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission
  alias ServiceRadar.NetworkConfig.CompliancePack
  alias ServiceRadar.NetworkConfig.ComplianceResult
  alias ServiceRadar.NetworkConfig.Diagnostic
  alias ServiceRadar.NetworkConfig.Diff
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.Profile
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Script
  alias ServiceRadar.NetworkConfig.Search
  alias ServiceRadar.NetworkConfig.Stanza
  alias ServiceRadar.NetworkConfig.TargetResolver

  require Ash.Query

  @perm_view "ncm.configs.view"
  @perm_diag "ncm.diagnostics.run"
  @perm_script "ncm.scripts.execute"
  @perm_restore "ncm.configs.restore"

  def list_profiles(scope) do
    with :ok <- authorize(scope, @perm_view) do
      Profile |> Ash.Query.sort(name: :asc) |> Ash.read(scope: scope)
    end
  end

  def create_profile(scope, attrs) do
    with :ok <- authorize(scope, @perm_script) do
      Profile |> Ash.Changeset.for_create(:create, attrs) |> Ash.create(scope: scope)
    end
  end

  def update_profile(scope, id, attrs) do
    with :ok <- authorize(scope, @perm_script),
         {:ok, profile} <- Profile.get_by_id(id, scope: scope) do
      profile |> Ash.Changeset.for_update(:update, attrs) |> Ash.update(scope: scope)
    end
  end

  def list_revisions(scope, opts \\ []) do
    with :ok <- authorize(scope, @perm_view) do
      device_uid = Keyword.get(opts, :device_uid)

      query =
        Revision
        |> Ash.Query.select(Revision.summary_fields())
        |> Ash.Query.sort(retrieved_at: :desc)
        |> Ash.Query.limit(Keyword.get(opts, :limit, 100))

      query =
        if is_binary(device_uid) and device_uid != "" do
          Ash.Query.filter(query, device_uid == ^device_uid)
        else
          query
        end

      Ash.read(query, scope: scope)
    end
  end

  def get_revision(scope, id) do
    with :ok <- authorize(scope, @perm_view) do
      Revision.get_by_id(id, scope: scope)
    end
  end

  def list_captures(scope, opts \\ []) do
    with :ok <- authorize(scope, @perm_view) do
      device_uid = Keyword.get(opts, :device_uid)
      changed_only = Keyword.get(opts, :changed_only, false)

      query =
        Capture
        |> Ash.Query.sort(captured_at: :desc, inserted_at: :desc, id: :desc)
        |> Ash.Query.limit(Keyword.get(opts, :limit, 100))

      query =
        if is_binary(device_uid) and device_uid != "" do
          Ash.Query.filter(query, device_uid == ^device_uid)
        else
          query
        end

      query = if changed_only, do: Ash.Query.filter(query, changed == true), else: query
      Ash.read(query, scope: scope)
    end
  end

  def list_stanzas(scope, revision_id) do
    with :ok <- authorize(scope, @perm_view) do
      Stanza.list_by_revision(revision_id, scope: scope)
    end
  end

  def diff_revisions(scope, from_id, to_id, opts \\ []) do
    with :ok <- authorize(scope, @perm_view),
         {:ok, from_rev} <- Revision.get_by_id(from_id, scope: scope),
         {:ok, to_rev} <- Revision.get_by_id(to_id, scope: scope),
         {:ok, from_body, to_body} <- resolve_diff_bodies(scope, from_rev, to_rev, opts) do
      context_lines = Keyword.get(opts, :context_lines, 3)
      Diff.diff_configs(from_body, to_body, context_lines: context_lines)
    end
  end

  def search_configs(scope, query, opts \\ []) do
    with :ok <- authorize(scope, @perm_view),
         :ok <- validate_string_param(query, :invalid_search_query) do
      actor = scope_actor(scope)
      Search.search(query, actor, Keyword.take(opts, [:target, :stanza_kind, :device_uid, :limit]))
    end
  end

  def list_scripts(scope) do
    with :ok <- authorize(scope, @perm_view) do
      Script |> Ash.Query.sort(name: :asc) |> Ash.read(scope: scope)
    end
  end

  def create_script(scope, attrs) when is_map(attrs) do
    rollback? = Map.get(attrs, :rollback_on_failure) == true or Map.get(attrs, "rollback_on_failure") == true

    with :ok <- authorize(scope, @perm_script),
         :ok <- if(rollback?, do: authorize(scope, @perm_restore), else: :ok) do
      attrs = Map.put(attrs, :created_by_actor_id, actor_id(scope))
      Script |> Ash.Changeset.for_create(:create, attrs) |> Ash.create(scope: scope)
    end
  end

  def list_diagnostics(scope) do
    with :ok <- authorize(scope, @perm_view) do
      Diagnostic |> Ash.Query.sort(name: :asc) |> Ash.read(scope: scope)
    end
  end

  def create_diagnostic(scope, attrs) do
    with :ok <- authorize(scope, @perm_diag) do
      attrs = Map.put(attrs, :created_by_actor_id, actor_id(scope))
      Diagnostic |> Ash.Changeset.for_create(:create, attrs) |> Ash.create(scope: scope)
    end
  end

  def list_executions(scope) do
    with :ok <- authorize(scope, @perm_view) do
      NcmExecution.list_recent(scope: scope)
    end
  end

  def get_execution(scope, id) do
    with :ok <- authorize(scope, @perm_view),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         {:ok, targets} <- NcmExecutionTarget.list_for_execution(id, scope: scope) do
      {:ok, %{execution: exec, targets: targets}}
    end
  end

  def trigger_capture(scope, device_uid, attrs \\ %{}) do
    raw_kind =
      if is_map(attrs), do: Map.get(attrs, "config_kind", Map.get(attrs, :config_kind, "running")), else: :invalid

    with :ok <- authorize(scope, @perm_diag),
         {:ok, uid} <- validate_non_blank_string(device_uid, :invalid_device_uid),
         {:ok, config_kind} <- validate_config_kind_param(raw_kind),
         {:ok, target} <- TargetResolver.resolve_device(uid, actor: scope_actor(scope)),
         :ok <- ChasmCompiler.validate_config_kind(target.vendor_syntax, config_kind) do
      Orchestrator.launch_execution(
        %{
          kind: :backup,
          target_query: "in:devices uid:#{uid}",
          vendor_syntax: target.vendor_syntax,
          canary_count: 1,
          max_concurrency: 1,
          requested_by_actor_id: actor_id(scope),
          metadata: %{"config_kind" => config_kind}
        },
        [target],
        actor: scope_actor(scope)
      )
    end
  end

  def launch_execution(scope, attrs, devices) when is_map(attrs) do
    kind = Map.get(attrs, :kind) || Map.get(attrs, "kind")

    with {:ok, normalized_kind} <- normalize_kind(kind),
         {:ok, validated_attrs} <- validate_execution_attrs(attrs, normalized_kind),
         rollback? = Map.get(validated_attrs, :rollback_on_failure) == true,
         :ok <-
           authorize_all(
             scope,
             ExecutionKindPermission.required_permissions(normalized_kind, rollback?)
           ),
         {:ok, resolved_devices, effective_target_query} <-
           resolve_execution_devices(devices, validated_attrs, scope) do
      exec_attrs =
        validated_attrs
        |> Map.put(:kind, normalized_kind)
        |> Map.put(:target_query, effective_target_query)
        |> Map.put(:requested_by_actor_id, actor_id(scope))

      Orchestrator.launch_execution(exec_attrs, resolved_devices, actor: scope_actor(scope))
    end
  end

  def launch_execution(_scope, _attrs, _devices), do: {:error, :invalid_execution_payload}

  def approve_execution(scope, id) do
    with :ok <- authorize(scope, @perm_restore),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         {:ok, approved} <-
           NcmExecution.approve(exec, %{approved_by_actor_id: actor_id(scope)}, scope: scope) do
      Orchestrator.wake_pending_targets(approved.id)
      {:ok, approved}
    end
  end

  def pause_execution(scope, id) do
    with :ok <- authorize(scope, @perm_view),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         :ok <-
           authorize_all(
             scope,
             ExecutionKindPermission.required_permissions(exec.kind, exec.rollback_on_failure == true)
           ) do
      NcmExecution.pause(exec, %{}, scope: scope)
    end
  end

  def resume_execution(scope, id) do
    with :ok <- authorize(scope, @perm_view),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         :ok <-
           authorize_all(
             scope,
             ExecutionKindPermission.required_permissions(exec.kind, exec.rollback_on_failure == true)
           ),
         {:ok, resumed} <- NcmExecution.start_execution(exec, %{}, scope: scope) do
      Orchestrator.wake_pending_targets(resumed.id)
      {:ok, resumed}
    end
  end

  def cancel_execution(scope, id) do
    with :ok <- authorize(scope, @perm_view),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         :ok <-
           authorize_all(
             scope,
             ExecutionKindPermission.required_permissions(exec.kind, exec.rollback_on_failure == true)
           ),
         {:ok, cancelled} <-
           NcmExecution.cancel(exec, %{error_summary: "cancelled by operator"}, scope: scope) do
      Orchestrator.cancel_execution_targets(cancelled.id)
      {:ok, cancelled}
    end
  end

  def restore_revision(scope, revision_id, device_uid) do
    with :ok <- authorize(scope, @perm_restore),
         {:ok, rev_uuid} <- validate_uuid_param(revision_id, :invalid_revision_id),
         {:ok, uid} <- validate_non_blank_string(device_uid, :invalid_device_uid),
         {:ok, %Revision{} = rev} <- Revision.get_by_id(rev_uuid, scope: scope),
         {:ok, target} <- TargetResolver.resolve_device(uid, actor: scope_actor(scope)),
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
          requested_by_actor_id: actor_id(scope),
          metadata: %{"config_kind" => to_string(rev.config_kind)}
        },
        [target],
        actor: scope_actor(scope)
      )
    end
  end

  def list_compliance_packs(scope) do
    with :ok <- authorize(scope, @perm_view) do
      Ash.read(CompliancePack, scope: scope)
    end
  end

  def create_compliance_pack(scope, attrs) do
    with :ok <- authorize(scope, @perm_restore) do
      CompliancePack |> Ash.Changeset.for_create(:create, attrs) |> Ash.create(scope: scope)
    end
  end

  def list_compliance_results(scope, opts \\ []) do
    with :ok <- authorize(scope, @perm_view) do
      device_uid = Keyword.get(opts, :device_uid)

      query =
        ComplianceResult
        |> Ash.Query.sort(evaluated_at: :desc)
        |> Ash.Query.limit(100)

      query =
        if is_binary(device_uid) and device_uid != "" do
          Ash.Query.filter(query, device_uid == ^device_uid)
        else
          query
        end

      Ash.read(query, scope: scope)
    end
  end

  @spec authorize(term(), String.t() | nil) :: :ok | {:error, :forbidden}
  def authorize(_, nil), do: {:error, :forbidden}

  def authorize(%{permissions: %MapSet{} = permissions}, permission) when is_binary(permission) do
    if RBACCatalog.holds?(permissions, permission), do: :ok, else: {:error, :forbidden}
  end

  def authorize(%{user: user}, permission) when not is_nil(user) and is_binary(permission) do
    if CoreRBAC.has_permission?(user, permission), do: :ok, else: {:error, :forbidden}
  end

  def authorize(_, _), do: {:error, :forbidden}

  defp authorize_all(_scope, nil), do: {:error, :forbidden}

  defp authorize_all(scope, permissions) when is_list(permissions) do
    Enum.reduce_while(permissions, :ok, fn perm, :ok ->
      case authorize(scope, perm) do
        :ok -> {:cont, :ok}
        {:error, :forbidden} -> {:halt, {:error, :forbidden}}
      end
    end)
  end

  @doc false
  def scope_actor(%{user: user, permissions: %MapSet{} = perms}) when not is_nil(user) do
    %{
      id: Map.get(user, :id),
      role: Map.get(user, :role),
      role_profile_id: Map.get(user, :role_profile_id),
      email: Map.get(user, :email),
      permissions: perms
    }
  end

  def scope_actor(%{user: user}) when not is_nil(user) do
    %{
      id: Map.get(user, :id),
      role: Map.get(user, :role),
      role_profile_id: Map.get(user, :role_profile_id),
      email: Map.get(user, :email),
      permissions: CoreRBAC.permissions_for_user(user)
    }
  end

  def scope_actor(_), do: nil

  defp resolve_diff_bodies(scope, from_rev, to_rev, opts) do
    stanza_key = non_blank(Keyword.get(opts, :stanza_key))
    stanza_kind = non_blank(Keyword.get(opts, :stanza_kind))
    parent_key = non_blank(Keyword.get(opts, :parent_stanza_key))

    cond do
      is_nil(stanza_key) and is_nil(stanza_kind) and is_nil(parent_key) ->
        {:ok, from_rev.body, to_rev.body}

      is_nil(stanza_key) or is_nil(stanza_kind) ->
        {:error, :stanza_identity_requires_kind_and_key}

      true ->
        identity = {stanza_kind, parent_key, stanza_key}

        with {:ok, from_body} <- stanza_body_for(scope, from_rev.id, identity),
             {:ok, to_body} <- stanza_body_for(scope, to_rev.id, identity) do
          {:ok, from_body, to_body}
        end
    end
  end

  defp stanza_body_for(scope, revision_id, {kind, parent_key, stanza_key}) do
    with {:ok, stanzas} <- Stanza.list_by_revision(revision_id, scope: scope) do
      match =
        Enum.find(stanzas, fn s ->
          s.stanza_kind == kind and
            non_blank(s.parent_stanza_key) == parent_key and
            s.stanza_key == stanza_key
        end)

      {:ok, if(match, do: match.body, else: "")}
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
      devices
      |> Enum.reduce_while({:ok, []}, fn
        dev, {:ok, acc} when is_map(dev) ->
          uid = Map.get(dev, :device_uid) || Map.get(dev, "device_uid")

          if not is_binary(uid) or String.trim(uid) == "" do
            {:halt, {:error, :invalid_target}}
          else
            case TargetResolver.resolve_device(String.trim(uid), actor: scope_actor(scope)) do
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

  defp validate_kind_boolean_option(_kind, _opt, val, true, _invalid_err) when is_boolean(val),
    do: :ok

  defp validate_kind_boolean_option(_kind, _opt, _val, true, invalid_err),
    do: {:error, invalid_err}

  defp validate_kind_config_kind(_kind, nil), do: {:ok, nil}

  defp validate_kind_config_kind(:backup, v), do: validate_config_kind_param(v)

  defp validate_kind_config_kind(kind, _v),
    do: {:error, {:unsupported_option_for_kind, kind, :config_kind}}

  defp maybe_put_config_kind_metadata(attrs, nil), do: attrs

  defp maybe_put_config_kind_metadata(attrs, cfg_kind) do
    meta = Map.put(Map.get(attrs, :metadata) || %{}, "config_kind", cfg_kind)
    Map.put(attrs, :metadata, meta)
  end

  defp validate_string_param(v, _err) when is_binary(v), do: :ok
  defp validate_string_param(_, err), do: {:error, err}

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

  defp normalize_kind(k) when k in [:script, "script"], do: {:ok, :script}
  defp normalize_kind(k) when k in [:diagnostic, "diagnostic"], do: {:ok, :diagnostic}
  defp normalize_kind(k) when k in [:backup, "backup"], do: {:ok, :backup}
  defp normalize_kind(k) when k in [:restore, "restore"], do: {:ok, :restore}
  defp normalize_kind(other), do: {:error, {:invalid_execution_kind, other}}

  defp non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_), do: nil

  defp actor_id(%{user: %{id: id}}), do: id
  defp actor_id(_), do: nil
end
