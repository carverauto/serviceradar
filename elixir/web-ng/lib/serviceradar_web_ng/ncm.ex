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
  alias ServiceRadarWebNG.Ncm.Credentials
  alias ServiceRadarWebNG.Ncm.Executions
  alias ServiceRadarWebNG.Ncm.Queries

  defdelegate list_profiles(scope), to: Queries
  defdelegate create_profile(scope, attrs), to: Queries
  defdelegate update_profile(scope, id, attrs), to: Queries
  defdelegate list_revisions(scope, opts \\ []), to: Queries
  defdelegate get_revision(scope, id), to: Queries
  defdelegate list_captures(scope, opts \\ []), to: Queries
  defdelegate list_stanzas(scope, revision_id, opts \\ []), to: Queries
  defdelegate diff_revisions(scope, from_id, to_id, opts \\ []), to: Queries
  defdelegate search_configs(scope, query, opts \\ []), to: Queries
  defdelegate list_scripts(scope), to: Queries
  defdelegate create_script(scope, attrs), to: Queries
  defdelegate preview_script(scope, id, variables \\ %{}), to: Queries
  defdelegate list_diagnostics(scope), to: Queries
  defdelegate create_diagnostic(scope, attrs), to: Queries
  defdelegate preview_diagnostic(scope, id, variables \\ %{}), to: Queries
  defdelegate list_compliance_packs(scope), to: Queries
  defdelegate create_compliance_pack(scope, attrs), to: Queries
  defdelegate list_compliance_results(scope, opts \\ []), to: Queries

  defdelegate list_executions(scope), to: Executions
  defdelegate get_execution(scope, id), to: Executions
  defdelegate trigger_capture(scope, device_uid, attrs \\ %{}), to: Executions
  defdelegate probe_capabilities(scope, params), to: Executions
  defdelegate get_capabilities(scope, device_uid), to: Executions
  defdelegate set_capabilities_write_enabled(scope, params), to: Executions
  defdelegate launch_execution(scope, attrs, devices), to: Executions
  defdelegate approve_execution(scope, id), to: Executions
  defdelegate pause_execution(scope, id), to: Executions
  defdelegate resume_execution(scope, id), to: Executions
  defdelegate cancel_execution(scope, id), to: Executions
  defdelegate restore_revision(scope, revision_id, device_uid), to: Executions
  defdelegate normalize_generic_kind(kind), to: Executions

  defdelegate effective_credential_for_device(scope, device_uid, opts \\ []), to: Credentials
  defdelegate test_device_access(scope, device_uid, opts \\ []), to: Credentials

  defdelegate create_device_credential_override(scope, device_uid, attrs, opts \\ []),
    to: Credentials

  @spec authorize(term(), String.t() | nil) :: :ok | {:error, :forbidden}
  def authorize(_, nil), do: {:error, :forbidden}

  def authorize(%{permissions: %MapSet{} = permissions}, permission) when is_binary(permission) do
    if RBACCatalog.holds?(permissions, permission), do: :ok, else: {:error, :forbidden}
  end

  def authorize(%{user: user}, permission) when not is_nil(user) and is_binary(permission) do
    if CoreRBAC.has_permission?(user, permission), do: :ok, else: {:error, :forbidden}
  end

  def authorize(_, _), do: {:error, :forbidden}

  @doc false
  def authorize_all(_scope, nil), do: {:error, :forbidden}

  def authorize_all(scope, permissions) when is_list(permissions) do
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

  @doc false
  def actor_id(%{user: %{id: id}}), do: id
  def actor_id(_), do: nil

  @doc false
  def non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  def non_blank(_), do: nil
end
