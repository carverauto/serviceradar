defmodule ServiceRadarWebNGWeb.Api.UserGroupController do
  @moduledoc """
  JSON API controller for user groups, group memberships, and group homepage defaults.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Identity.Homepage, as: HomepageValue
  alias ServiceRadar.Identity.MappedUserGroups
  alias ServiceRadar.Identity.PrivilegedMembership
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadar.Identity.UserGroupMembership
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Homepage
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @perm_view "identity.user_groups.view"
  @perm_manage "identity.user_groups.manage"

  @doc """
  GET /api/admin/user-groups
  """
  def index(conn, _params) do
    scope = conn.assigns.current_scope

    case RBAC.authorize_current(scope, [@perm_view]) do
      {:ok, refreshed_scope} ->
        MappedUserGroups.reconcile()

        groups = Dashboards.list_user_groups(refreshed_scope)
        memberships = Dashboards.list_user_group_memberships(refreshed_scope)
        memberships_by_group = Enum.group_by(memberships, & &1.group_id)

        json(conn, %{
          groups: Enum.map(groups, &group_to_json(&1, Map.get(memberships_by_group, &1.id, [])))
        })

      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_view} permission")
    end
  end

  @doc """
  POST /api/admin/user-groups
  """
  def create(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_manage]),
         {:ok, group} <- Dashboards.create_user_group(refreshed_scope, params) do
      conn
      |> put_status(:created)
      |> json(group_to_json(group, []))
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_manage} permission")

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  POST /api/admin/user-groups/:id/members
  """
  def add_member(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_manage]),
         {:ok, group_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, user_id} <- cast_member_user_id(params["user_id"]),
         {:ok, role} <- parse_member_role(params["role"]),
         {:ok, _group} <- fetch_group(group_id, refreshed_scope),
         {:ok, membership} <-
           PrivilegedMembership.add(
             refreshed_scope,
             group_id,
             user_id,
             maybe_put_role(%{metadata: parse_metadata(params["metadata"])}, role)
           ) do
      conn
      |> put_status(:created)
      |> json(membership_to_json(membership))
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_manage} permission")

      {:error, :current_authority_denied} ->
        forbidden(conn, "Missing #{@perm_manage} permission")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :invalid_user_id} ->
        bad_request(conn, "invalid_user_id", "user_id must be a valid UUID")

      {:error, :invalid_role} ->
        bad_request(conn, "invalid_role", "role must be one of: member, manager")

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  DELETE /api/admin/user-groups/:id/members
  DELETE /api/admin/user-groups/:id/members/:user_id
  """
  def remove_member(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_manage]),
         {:ok, group_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, _group} <- fetch_group(group_id, refreshed_scope),
         {:ok, membership} <- find_membership(refreshed_scope, group_id, params),
         {:ok, deleted} <- PrivilegedMembership.remove(refreshed_scope, membership.id) do
      json(conn, %{
        status: "deleted",
        id: deleted.id,
        group_id: deleted.group_id,
        user_id: deleted.user_id
      })
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_manage} permission")

      {:error, :current_authority_denied} ->
        forbidden(conn, "Missing #{@perm_manage} permission")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :missing_member_identifier} ->
        bad_request(conn, "missing_member_identifier", "user_id or membership_id is required")

      {:error, :membership_not_found} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  PUT /api/admin/user-groups/:id/homepage
  """
  def update_homepage(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@perm_manage]),
         {:ok, group_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, homepage} <- resolve_homepage_param(params),
         {:ok, priority} <- parse_priority(params["priority"] || params["homepage_priority"]),
         {:ok, updated} <- Homepage.set_group_homepage(refreshed_scope, group_id, homepage, priority) do
      stored = HomepageValue.stored(updated.homepage)

      audience_gap =
        HomepageValue.dashboard?(stored) and Homepage.audience_gap?(refreshed_scope, stored, updated.id)

      json(conn, updated |> group_to_json([]) |> Map.put(:audience_gap, audience_gap))
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing #{@perm_manage} permission")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :invalid_priority} ->
        unprocessable(conn, "priority", "must be an integer between 0 and 10000")

      {:error, message} when is_binary(message) ->
        unprocessable(conn, "homepage", message)

      {:error, error} ->
        {:error, error}
    end
  end

  defp fetch_group(group_id, scope) do
    case UserGroup
         |> Ash.Query.for_read(:for_privilege_boundary, %{id: group_id}, scope: scope)
         |> Ash.read_one(scope: scope) do
      {:ok, %UserGroup{} = group} -> {:ok, group}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp find_membership(scope, group_id, params) do
    membership_id = params["membership_id"]
    user_id = params["user_id"]

    cond do
      is_binary(membership_id) and membership_id != "" ->
        with {:ok, uuid} <- UserSessionAuth.cast_uuid(membership_id) do
          lookup_group_membership(scope, group_id, :id, uuid)
        end

      is_binary(user_id) and user_id != "" ->
        with {:ok, uuid} <- UserSessionAuth.cast_uuid(user_id) do
          lookup_group_membership(scope, group_id, :user_id, uuid)
        end

      true ->
        {:error, :missing_member_identifier}
    end
  end

  defp lookup_group_membership(scope, group_id, field, uuid) do
    UserGroupMembership
    |> Ash.Query.for_read(:for_group_privilege_boundary, %{group_id: group_id}, scope: scope)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, memberships} ->
        case Enum.find(memberships, &(Map.get(&1, field) == uuid)) do
          %UserGroupMembership{} = membership -> {:ok, membership}
          nil -> {:error, :membership_not_found}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp resolve_homepage_param(%{"choice" => choice}) do
    Homepage.decode_choice(choice)
  end

  defp resolve_homepage_param(%{"homepage" => nil}), do: {:ok, nil}

  defp resolve_homepage_param(%{"homepage" => homepage}) when is_map(homepage) do
    HomepageValue.normalize(homepage)
  end

  defp resolve_homepage_param(%{"homepage" => _}), do: {:error, "must be a map or null"}
  defp resolve_homepage_param(_params), do: {:error, "choice or homepage is required"}

  defp parse_priority(nil), do: {:ok, nil}
  defp parse_priority(""), do: {:ok, nil}

  defp parse_priority(value) when is_integer(value) and value in 0..10_000, do: {:ok, value}

  defp parse_priority(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n in 0..10_000 -> {:ok, n}
      _ -> {:error, :invalid_priority}
    end
  end

  defp parse_priority(_), do: {:error, :invalid_priority}

  defp cast_member_user_id(user_id) do
    case UserSessionAuth.cast_uuid(user_id) do
      {:ok, uuid} -> {:ok, uuid}
      {:error, :invalid_uuid} -> {:error, :invalid_user_id}
    end
  end

  defp parse_member_role(nil), do: {:ok, nil}
  defp parse_member_role(""), do: {:ok, nil}
  defp parse_member_role("member"), do: {:ok, :member}
  defp parse_member_role("manager"), do: {:ok, :manager}
  defp parse_member_role(_), do: {:error, :invalid_role}

  defp maybe_put_role(attrs, nil), do: attrs
  defp maybe_put_role(attrs, role), do: Map.put(attrs, :role, role)

  defp parse_metadata(map) when is_map(map), do: map
  defp parse_metadata(_), do: %{}

  defp group_to_json(%UserGroup{} = group, memberships) do
    stored_homepage = HomepageValue.stored(group.homepage)

    base = %{
      id: group.id,
      name: group.name,
      description: group.description,
      owner_id: group.owner_id,
      role_profile_id: group.role_profile_id,
      homepage: stored_homepage,
      homepage_choice: Homepage.encode_choice(stored_homepage),
      homepage_priority: group.homepage_priority,
      inserted_at: format_datetime(group.inserted_at),
      updated_at: format_datetime(group.updated_at)
    }

    if memberships == [] do
      base
    else
      Map.put(base, :members, Enum.map(memberships, &membership_to_json/1))
    end
  end

  defp membership_to_json(%UserGroupMembership{} = m) do
    %{
      id: m.id,
      group_id: m.group_id,
      user_id: m.user_id,
      role: Atom.to_string(m.role),
      source: Atom.to_string(m.source),
      inserted_at: format_datetime(m.inserted_at)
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

  defp unprocessable(conn, field, message) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: "validation_error", details: [%{field: field, message: message}]})
  end
end
