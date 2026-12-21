defmodule ServiceRadarWebNGWeb.Api.DeviceGroupGrantController do
  @moduledoc """
  JSON API for device group grants: a user group's scoped permissions over a
  device group and its descendants.

  Writes go through `ServiceRadar.Identity.DeviceGroupGrantPolicy`, which
  re-checks `settings.rbac.manage`, invalidates the affected members' cached
  authorization and records an audit event.
  """

  use ServiceRadarWebNGWeb, :controller

  use Permit.Phoenix.Controller,
    authorization_module: ServiceRadarWebNGWeb.Authorization,
    resource_module: ServiceRadar.Identity.DeviceGroupGrant

  alias ServiceRadar.Identity.DeviceGroupGrant
  alias ServiceRadar.Identity.DeviceGroupGrantPolicy

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @impl true
  # Ash reads and the boundary module do the loading; Permit's Ecto preloader
  # cannot resolve Ash resources.
  def skip_preload, do: [:index, :show, :create, :update, :delete]

  @impl true
  def fetch_subject(%{assigns: %{current_scope: %{user: user}}}) when not is_nil(user), do: user
  def fetch_subject(_conn), do: :anonymous

  def index(conn, params) do
    scope = conn.assigns.current_scope

    query =
      case params do
        %{"user_group_id" => group_id} when is_binary(group_id) and group_id != "" ->
          Ash.Query.for_read(DeviceGroupGrant, :for_user_group, %{user_group_id: group_id}, scope: scope)

        _ ->
          Ash.Query.sort(DeviceGroupGrant, inserted_at: :asc)
      end

    case Ash.read(query, scope: scope) do
      {:ok, grants} -> json(conn, Enum.map(grants, &to_json/1))
      {:error, error} -> {:error, error}
    end
  end

  def show(conn, %{"id" => id}) do
    case Ash.get(DeviceGroupGrant, id, scope: conn.assigns.current_scope) do
      {:ok, grant} -> json(conn, to_json(grant))
      {:error, error} -> {:error, error}
    end
  end

  def create(conn, params) do
    attrs = %{
      user_group_id: params["user_group_id"],
      device_group_id: params["device_group_id"],
      permissions: permissions(params["permissions"]),
      metadata: params["metadata"] || %{}
    }

    case DeviceGroupGrantPolicy.create(conn.assigns.current_scope, attrs) do
      {:ok, grant} -> conn |> put_status(:created) |> json(to_json(grant))
      {:error, error} -> normalize_error(error)
    end
  end

  def update(conn, %{"id" => id} = params) do
    attrs =
      %{permissions: permissions(params["permissions"]), metadata: params["metadata"]}
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    case DeviceGroupGrantPolicy.update(conn.assigns.current_scope, id, attrs) do
      {:ok, grant} -> json(conn, to_json(grant))
      {:error, error} -> normalize_error(error)
    end
  end

  def delete(conn, %{"id" => id}) do
    case DeviceGroupGrantPolicy.delete(conn.assigns.current_scope, id) do
      {:ok, _grant} -> json(conn, %{status: "deleted"})
      {:error, error} -> normalize_error(error)
    end
  end

  def handle_unauthorized(_action, conn) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: "Not authorized"})
    |> halt()
  end

  defp permissions(nil), do: nil
  defp permissions(list) when is_list(list), do: list
  defp permissions(_other), do: []

  defp normalize_error(:current_authority_denied), do: {:error, :forbidden}
  defp normalize_error(:device_group_grant_not_found), do: {:error, :not_found}
  defp normalize_error(error), do: {:error, error}

  defp to_json(grant) do
    %{
      id: grant.id,
      user_group_id: grant.user_group_id,
      device_group_id: grant.device_group_id,
      permissions: grant.permissions,
      metadata: grant.metadata,
      inserted_at: grant.inserted_at,
      updated_at: grant.updated_at
    }
  end
end
