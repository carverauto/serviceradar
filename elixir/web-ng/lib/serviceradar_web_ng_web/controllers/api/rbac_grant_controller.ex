defmodule ServiceRadarWebNGWeb.Api.RbacGrantController do
  @moduledoc """
  JSON API controller for RBAC group-to-profile bindings and dashboard audience grants.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.GroupPolicy
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadarWebNG.Dashboards.GroupAccess
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @perm_rbac "settings.rbac.manage"
  @perm_authored_share "analytics.dashboards.share"
  @perm_package_share "dashboards.packages.share"

  @doc """
  PUT /api/admin/user-groups/:id/role-profile
  """
  def assign_role_profile(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_rbac]),
         {:ok, group_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, profile_id} <- cast_profile_id(params["role_profile_id"]),
         {:ok, updated} <- GroupPolicy.assign(refreshed_scope, group_id, profile_id) do
      json(conn, group_role_to_json(updated))
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_rbac} permission")

      {:error, :current_authority_denied} ->
        forbidden(conn, "Missing #{@perm_rbac} or identity.user_groups.manage permission")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :invalid_profile_id} ->
        bad_request(conn, "invalid_role_profile_id", "role_profile_id must be a valid UUID")

      {:error, :group_not_found} ->
        {:error, :not_found}

      {:error, %Ash.Error.Query.NotFound{}} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  DELETE /api/admin/user-groups/:id/role-profile
  """
  def clear_role_profile(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_rbac]),
         {:ok, group_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, updated} <- GroupPolicy.clear(refreshed_scope, group_id) do
      json(conn, group_role_to_json(updated))
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_rbac} permission")

      {:error, :current_authority_denied} ->
        forbidden(conn, "Missing #{@perm_rbac} or identity.user_groups.manage permission")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :group_not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  GET /api/admin/user-groups/:id/dashboard-grants
  """
  def list_dashboard_grants(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_rbac]),
         {:ok, group_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, %UserGroup{}} <- fetch_group(group_id),
         {:ok, source_mode} <- parse_list_source(params["source"]),
         {:ok, selector} <- parse_selector(params) do
      case source_mode do
        source when source in [:authored, :package] ->
          case GroupAccess.page(refreshed_scope, {:policy_editor, source}, group_id, selector) do
            {:ok, page} ->
              json(conn, %{
                group_id: group_id,
                source: Atom.to_string(source),
                before: page.before,
                after: page.after,
                more: page.more?,
                dashboards: Enum.map(page.results, &audience_row_to_json(source, &1))
              })

            {:error, :current_authority_denied} ->
              forbidden(conn, "Missing dashboard share permission for #{source}")

            {:error, :permission_revoked} ->
              forbidden(conn, "Missing dashboard share permission for #{source}")

            {:error, error} ->
              {:error, error}
          end

        :all ->
          load_all_dashboard_grants(conn, refreshed_scope, group_id, selector)
      end
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_rbac} permission")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :invalid_source} ->
        bad_request(conn, "invalid_source", "source must be one of: authored, package, all")

      {:error, :invalid_cursor} ->
        bad_request(conn, "invalid_cursor", "after and before cursors cannot both be set")
    end
  end

  @doc """
  POST /api/admin/user-groups/:id/dashboard-grants
  """
  def grant_dashboard(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_rbac]),
         {:ok, group_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, %UserGroup{}} <- fetch_group(group_id),
         {:ok, source} <- parse_mutation_source(params["source"]),
         {:ok, target_id} <- cast_target_id(params["target_id"]),
         {:ok, access} <- parse_access(params["access"]),
         {:ok, result} <-
           GroupAccess.set_group_access(
             refreshed_scope,
             {:policy_editor, source},
             target_id,
             group_id,
             access
           ) do
      conn
      |> put_status(:created)
      |> json(grant_result_to_json(source, group_id, result))
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_rbac} permission")

      {:error, :current_authority_denied} ->
        forbidden(conn, "Missing #{@perm_rbac} or dashboard share permission")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :target_not_found} ->
        {:error, :not_found}

      {:error, :invalid_source} ->
        bad_request(conn, "invalid_source", "source must be one of: authored, package")

      {:error, :invalid_target_id} ->
        bad_request(conn, "invalid_target_id", "target_id is required")

      {:error, :invalid_access} ->
        bad_request(conn, "invalid_access", "access must be one of: view, edit")

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  DELETE /api/admin/user-groups/:id/dashboard-grants
  DELETE /api/admin/user-groups/:id/dashboard-grants/:target_id
  """
  def revoke_dashboard(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_rbac]),
         {:ok, group_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, %UserGroup{}} <- fetch_group(group_id),
         {:ok, source} <- parse_mutation_source(params["source"]),
         {:ok, target_id} <- cast_target_id(params["target_id"]),
         {:ok, result} <-
           GroupAccess.revoke_group_view(
             refreshed_scope,
             {:policy_editor, source},
             target_id,
             group_id
           ) do
      json(conn, %{
        status: "revoked",
        source: Atom.to_string(source),
        group_id: group_id,
        target_id: result.target.id,
        changed: result.changed?
      })
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_rbac} permission")

      {:error, :current_authority_denied} ->
        forbidden(conn, "Missing #{@perm_rbac} or dashboard share permission")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :target_not_found} ->
        {:error, :not_found}

      {:error, :invalid_source} ->
        bad_request(conn, "invalid_source", "source must be one of: authored, package")

      {:error, :invalid_target_id} ->
        bad_request(conn, "invalid_target_id", "target_id is required")

      {:error, error} ->
        {:error, error}
    end
  end

  defp load_all_dashboard_grants(conn, scope, group_id, selector) do
    can_authored? = RBAC.can?(scope, @perm_authored_share)
    can_package? = RBAC.can?(scope, @perm_package_share)

    if not can_authored? and not can_package? do
      forbidden(conn, "Missing dashboard share permission")
    else
      with {:ok, authored} <- maybe_load_source_page(can_authored?, scope, :authored, group_id, selector),
           {:ok, package} <- maybe_load_source_page(can_package?, scope, :package, group_id, selector) do
        json(conn, %{
          group_id: group_id,
          authored: authored,
          package: package
        })
      end
    end
  end

  defp maybe_load_source_page(false, _scope, _source, _group_id, _selector), do: {:ok, []}

  defp maybe_load_source_page(true, scope, source, group_id, selector) do
    case GroupAccess.page(scope, {:policy_editor, source}, group_id, selector) do
      {:ok, page} -> {:ok, Enum.map(page.results, &audience_row_to_json(source, &1))}
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_group(group_id) do
    actor = SystemActor.system(:rbac_grants_api)

    case UserGroup
         |> Ash.Query.for_read(:for_privilege_boundary, %{id: group_id}, actor: actor)
         |> Ash.read_one(actor: actor) do
      {:ok, %UserGroup{} = group} -> {:ok, group}
      _ -> {:error, :not_found}
    end
  end

  defp cast_profile_id(profile_id) do
    case UserSessionAuth.cast_uuid(profile_id) do
      {:ok, uuid} -> {:ok, uuid}
      {:error, :invalid_uuid} -> {:error, :invalid_profile_id}
    end
  end

  defp cast_target_id(target_id) when is_binary(target_id) do
    trimmed = String.trim(target_id)
    if trimmed == "", do: {:error, :invalid_target_id}, else: {:ok, trimmed}
  end

  defp cast_target_id(_), do: {:error, :invalid_target_id}

  defp parse_list_source(nil), do: {:ok, :all}
  defp parse_list_source(""), do: {:ok, :all}
  defp parse_list_source("all"), do: {:ok, :all}
  defp parse_list_source("authored"), do: {:ok, :authored}
  defp parse_list_source("package"), do: {:ok, :package}
  defp parse_list_source(_), do: {:error, :invalid_source}

  defp parse_mutation_source("authored"), do: {:ok, :authored}
  defp parse_mutation_source("package"), do: {:ok, :package}
  defp parse_mutation_source(_), do: {:error, :invalid_source}

  defp parse_access(nil), do: {:ok, :view}
  defp parse_access(""), do: {:ok, :view}
  defp parse_access("view"), do: {:ok, :view}
  defp parse_access("edit"), do: {:ok, :edit}
  defp parse_access(_), do: {:error, :invalid_access}

  defp parse_selector(%{"after" => a, "before" => b}) when is_binary(a) and a != "" and is_binary(b) and b != "",
    do: {:error, :invalid_cursor}

  defp parse_selector(%{"after" => a}) when is_binary(a) and a != "", do: {:ok, {:after, a}}
  defp parse_selector(%{"before" => b}) when is_binary(b) and b != "", do: {:ok, {:before, b}}
  defp parse_selector(_), do: {:ok, :first}

  defp group_role_to_json(%UserGroup{} = group) do
    %{
      id: group.id,
      name: group.name,
      role_profile_id: group.role_profile_id,
      updated_at: format_datetime(group.updated_at)
    }
  end

  defp audience_row_to_json(source, target) do
    grant =
      case Map.get(target, :access_grants) do
        [g | _] -> g
        _ -> nil
      end

    name = if source == :authored, do: target.title, else: target.name

    %{
      source: Atom.to_string(source),
      target_id: to_string(target.id),
      name: name,
      visibility: Atom.to_string(target.visibility),
      grant_id: grant && grant.id,
      access: grant && Atom.to_string(grant.access)
    }
  end

  defp grant_result_to_json(source, group_id, result) do
    %{
      source: Atom.to_string(source),
      group_id: group_id,
      target_id: result.target.id,
      visibility: Atom.to_string(result.target.visibility),
      grant_id: result.grant && result.grant.id,
      access: result.grant && Atom.to_string(result.grant.access),
      changed: result.changed?,
      visibility_changed: result.visibility_changed?
    }
  end

  defp format_datetime(value), do: UserSessionAuth.format_datetime(value)

  defp forbidden(conn, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: message})
  end

  defp bad_request(conn, code, message) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: code, message: message})
  end
end
