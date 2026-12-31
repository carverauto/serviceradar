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
  alias ServiceRadar.NetworkConfig.Compliance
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
    with :ok <- authorize(scope, @perm_view) do
      actor = scope_actor(scope)
      Search.search(query, actor, Keyword.take(opts, [:target, :stanza_kind, :device_uid, :limit]))
    end
  end

  def list_scripts(scope) do
    with :ok <- authorize(scope, @perm_view) do
      Script |> Ash.Query.sort(name: :asc) |> Ash.read(scope: scope)
    end
  end

  def create_script(scope, attrs) do
    with :ok <- authorize(scope, @perm_script) do
      attrs = Map.put(attrs, :created_by_actor_id, actor_id(scope))
      Script |> Ash.Changeset.for_create(:create, attrs) |> Ash.create(scope: scope)
    end
  end

  def preview_script_fsm(scope, cli_template, var_defs, vendor_syntax, values) do
    with :ok <- authorize(scope, @perm_script) do
      ChasmCompiler.compile_script(cli_template, var_defs, vendor_syntax, values)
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
    config_kind = Map.get(attrs, "config_kind") || Map.get(attrs, :config_kind) || "running"

    with :ok <- authorize(scope, @perm_diag),
         :ok <- validate_config_kind(config_kind),
         {:ok, target} <- TargetResolver.resolve_device(device_uid, attrs, actor: scope_actor(scope)) do
      Orchestrator.launch_execution(
        %{
          kind: :backup,
          target_query: "in:devices uid:#{device_uid}",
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

  def launch_execution(scope, attrs, devices) do
    kind = Map.get(attrs, :kind) || Map.get(attrs, "kind")

    with {:ok, normalized_kind} <- normalize_kind(kind),
         :ok <- authorize(scope, ExecutionKindPermission.permission_for_kind(normalized_kind)),
         {:ok, resolved_devices} <- resolve_execution_devices(devices, attrs, scope) do
      exec_attrs =
        attrs
        |> Map.put(:kind, normalized_kind)
        |> Map.put(:requested_by_actor_id, actor_id(scope))

      Orchestrator.launch_execution(exec_attrs, resolved_devices, actor: scope_actor(scope))
    end
  end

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
         :ok <- authorize(scope, ExecutionKindPermission.permission_for_kind(exec.kind)) do
      NcmExecution.pause(exec, %{}, scope: scope)
    end
  end

  def resume_execution(scope, id) do
    with :ok <- authorize(scope, @perm_view),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         :ok <- authorize(scope, ExecutionKindPermission.permission_for_kind(exec.kind)),
         {:ok, resumed} <- NcmExecution.start_execution(exec, %{}, scope: scope) do
      Orchestrator.wake_pending_targets(resumed.id)
      {:ok, resumed}
    end
  end

  def cancel_execution(scope, id) do
    with :ok <- authorize(scope, @perm_view),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope),
         :ok <- authorize(scope, ExecutionKindPermission.permission_for_kind(exec.kind)) do
      NcmExecution.cancel(exec, %{error_summary: "cancelled by operator"}, scope: scope)
    end
  end

  def restore_revision(scope, revision_id, device_uid) do
    with :ok <- authorize(scope, @perm_restore),
         {:ok, %Revision{} = rev} <- Revision.get_by_id(revision_id, scope: scope),
         {:ok, target} <-
           TargetResolver.resolve_device(
             device_uid,
             %{vendor_syntax: rev.vendor_syntax},
             actor: scope_actor(scope)
           ) do
      Orchestrator.launch_execution(
        %{
          kind: :restore,
          restore_revision_id: rev.id,
          target_query: "in:devices uid:#{device_uid}",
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
    with :ok <- authorize(scope, @perm_view),
         {:ok, packs} <- Ash.read(CompliancePack, scope: scope) do
      if Enum.any?(packs, & &1.builtin) do
        {:ok, packs}
      else
        with {:ok, _seeded} <- Compliance.seed_builtin_packs() do
          Ash.read(CompliancePack, scope: scope)
        end
      end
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

  defp resolve_execution_devices([], attrs, _scope) do
    query = Map.get(attrs, :target_query) || Map.get(attrs, "target_query")
    vendor = Map.get(attrs, :vendor_syntax) || Map.get(attrs, "vendor_syntax")

    if is_binary(query) and String.trim(query) != "" do
      TargetResolver.resolve_target_query(query, vendor)
    else
      {:error, :no_targets}
    end
  end

  defp resolve_execution_devices(devices, attrs, scope) when is_list(devices) do
    default_vendor = Map.get(attrs, :vendor_syntax) || Map.get(attrs, "vendor_syntax")

    devices
    |> Enum.reduce_while({:ok, []}, fn dev, {:ok, acc} ->
      uid = Map.get(dev, :device_uid) || Map.get(dev, "device_uid")
      host = non_blank(Map.get(dev, :host) || Map.get(dev, "host"))
      vendor = non_blank(Map.get(dev, :vendor_syntax) || Map.get(dev, "vendor_syntax") || default_vendor)

      cond do
        not is_binary(uid) or String.trim(uid) == "" ->
          {:halt, {:error, :invalid_target}}

        not is_nil(host) and not is_nil(vendor) ->
          {:cont, {:ok, [Map.put(dev, :vendor_syntax, vendor) | acc]}}

        true ->
          case TargetResolver.resolve_device(
                 uid,
                 %{host: host, vendor_syntax: vendor},
                 actor: scope_actor(scope)
               ) do
            {:ok, resolved} -> {:cont, {:ok, [resolved | acc]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp normalize_kind(k) when k in [:script, "script"], do: {:ok, :script}
  defp normalize_kind(k) when k in [:diagnostic, "diagnostic"], do: {:ok, :diagnostic}
  defp normalize_kind(k) when k in [:backup, "backup"], do: {:ok, :backup}
  defp normalize_kind(k) when k in [:restore, "restore"], do: {:ok, :restore}
  defp normalize_kind(other), do: {:error, {:invalid_execution_kind, other}}

  defp validate_config_kind(kind) when kind in ["running", "startup"], do: :ok
  defp validate_config_kind(other), do: {:error, {:invalid_config_kind, other}}

  defp non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_), do: nil

  defp actor_id(%{user: %{id: id}}), do: id
  defp actor_id(_), do: nil

  defp scope_actor(%{user: user, permissions: perms}) when not is_nil(user) do
    %{
      id: user.id,
      role: user.role,
      email: user.email,
      permissions: perms
    }
  end

  defp scope_actor(%{user: user}) when not is_nil(user), do: user
  defp scope_actor(_), do: nil
end
