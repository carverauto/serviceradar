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
        |> Ash.Query.sort(captured_at: :desc)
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
         {:ok, to_rev} <- Revision.get_by_id(to_id, scope: scope) do
      context_lines = Keyword.get(opts, :context_lines, 3)
      stanza_key = Keyword.get(opts, :stanza_key)

      {from_body, to_body} =
        if is_binary(stanza_key) and stanza_key != "" do
          {stanza_body_for(scope, from_rev.id, stanza_key), stanza_body_for(scope, to_rev.id, stanza_key)}
        else
          {from_rev.body, to_rev.body}
        end

      Diff.diff_configs(from_body, to_body, context_lines: context_lines)
    end
  end

  def search_configs(scope, query, opts \\ []) do
    with :ok <- authorize(scope, @perm_view) do
      actor = scope_actor(scope)
      Search.search(query, actor, opts)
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
    with :ok <- authorize(scope, @perm_diag) do
      devices = [
        %{
          device_uid: device_uid,
          host: Map.get(attrs, "host") || Map.get(attrs, :host) || device_uid,
          vendor_syntax: Map.get(attrs, "vendor_syntax") || Map.get(attrs, :vendor_syntax) || "cisco_ios"
        }
      ]

      Orchestrator.launch_execution(
        %{
          kind: :backup,
          target_query: "in:devices uid:#{device_uid}",
          vendor_syntax: Map.get(attrs, "vendor_syntax") || "cisco_ios",
          canary_count: 1,
          max_concurrency: 1,
          requested_by_actor_id: actor_id(scope)
        },
        devices,
        actor: scope_actor(scope)
      )
    end
  end

  def launch_execution(scope, attrs, devices) do
    kind = Map.get(attrs, :kind) || Map.get(attrs, "kind")

    perm =
      case kind do
        k when k in [:diagnostic, "diagnostic", :backup, "backup"] -> @perm_diag
        k when k in [:restore, "restore"] -> @perm_restore
        _ -> @perm_script
      end

    with :ok <- authorize(scope, perm) do
      exec_attrs = Map.put(attrs, :requested_by_actor_id, actor_id(scope))

      Orchestrator.launch_execution(exec_attrs, devices, actor: scope_actor(scope))
    end
  end

  def approve_execution(scope, id) do
    with :ok <- authorize(scope, @perm_restore),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope) do
      NcmExecution.approve(
        exec,
        %{approved_by_actor_id: actor_id(scope)},
        scope: scope
      )
    end
  end

  def pause_execution(scope, id) do
    with :ok <- authorize(scope, @perm_script),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope) do
      NcmExecution.pause(exec, %{}, scope: scope)
    end
  end

  def resume_execution(scope, id) do
    with :ok <- authorize(scope, @perm_script),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope) do
      NcmExecution.start_execution(exec, %{}, scope: scope)
    end
  end

  def cancel_execution(scope, id) do
    with :ok <- authorize(scope, @perm_script),
         {:ok, exec} <- NcmExecution.get_by_id(id, scope: scope) do
      NcmExecution.cancel(exec, %{error_summary: "cancelled by operator"}, scope: scope)
    end
  end

  def restore_revision(scope, revision_id, device_uid) do
    with :ok <- authorize(scope, @perm_restore) do
      launch_execution(
        scope,
        %{
          kind: :restore,
          restore_revision_id: revision_id,
          target_query: "in:devices uid:#{device_uid}",
          approval_required: false,
          canary_count: 1,
          max_concurrency: 1
        },
        [%{device_uid: device_uid}]
      )
    end
  end

  def list_compliance_packs(scope) do
    with :ok <- authorize(scope, @perm_view) do
      case Ash.read(CompliancePack, scope: scope) do
        {:ok, []} -> {:ok, Compliance.builtin_packs()}
        other -> other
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

  @spec authorize(term(), String.t()) :: :ok | {:error, :forbidden}
  def authorize(%{permissions: %MapSet{} = permissions}, permission) when is_binary(permission) do
    if RBACCatalog.holds?(permissions, permission), do: :ok, else: {:error, :forbidden}
  end

  def authorize(%{user: user}, permission) when not is_nil(user) and is_binary(permission) do
    if CoreRBAC.has_permission?(user, permission), do: :ok, else: {:error, :forbidden}
  end

  def authorize(_, _), do: {:error, :forbidden}

  defp stanza_body_for(scope, revision_id, stanza_key) do
    case Stanza.list_by_revision(revision_id, scope: scope) do
      {:ok, stanzas} ->
        stanzas
        |> Enum.find(&(&1.stanza_key == stanza_key))
        |> case do
          nil -> ""
          s -> s.body
        end

      _ ->
        ""
    end
  end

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
