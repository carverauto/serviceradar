defmodule ServiceRadarWebNGWeb.Api.PassiveVisibilityController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON endpoints for fleet-wide passive
  visibility and protocol inventory.

  Backed by `ServiceRadar.Inventory.PassiveVisibility`. All routes enforce
  `devices.view`, and `/api/v1/visibility/sensors` additionally gates assigned
  visibility-profile bindings behind `visibility_profiles:read`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.Inventory.PassiveVisibility
  alias ServiceRadarWebNG.Api.Access

  @doc "GET /api/v1/visibility/summary"
  def summary(conn, params) do
    with {:ok, scope} <- authorize_devices_view(conn),
         {:ok, data} <- service().summary(scope, query_opts(params)) do
      json(conn, %{"data" => PassiveVisibility.redact_map(data)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/visibility/protocols"
  def protocols(conn, params) do
    with {:ok, scope} <- authorize_devices_view(conn),
         {:ok, data} <- service().protocols(scope, query_opts(params)) do
      json(conn, %{"data" => PassiveVisibility.redact_map(data)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/visibility/classification"
  def classification(conn, params) do
    with {:ok, scope} <- authorize_devices_view(conn),
         {:ok, data} <- service().classification(scope, query_opts(params)) do
      json(conn, %{"data" => PassiveVisibility.redact_map(data)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/visibility/fingerprints"
  def fingerprints(conn, params) do
    with {:ok, scope} <- authorize_devices_view(conn),
         {:ok, data} <- service().fingerprints(scope, query_opts(params)) do
      json(conn, %{"data" => PassiveVisibility.redact_map(data)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/visibility/sensors"
  def sensors(conn, params) do
    case authorize_devices_view(conn) do
      {:ok, scope} ->
        include_profiles? = has_permission?(scope, "visibility_profiles:read")

        opts =
          params
          |> query_opts()
          |> Keyword.put(:include_profiles, include_profiles?)

        case service().sensors(scope, opts) do
          {:ok, data} -> json(conn, %{"data" => PassiveVisibility.redact_map(data)})
          error -> render_error(conn, error)
        end

      error ->
        render_error(conn, error)
    end
  end

  @doc "GET /api/v1/visibility/changes"
  def changes(conn, params) do
    with {:ok, scope} <- authorize_devices_view(conn),
         {:ok, data} <- service().changes(scope, query_opts(params)) do
      json(conn, %{"data" => PassiveVisibility.redact_map(data)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/devices/:uid/visibility"
  def device_visibility(conn, %{"uid" => uid} = params) do
    with {:ok, scope} <- authorize_devices_view(conn),
         {:ok, parsed_uid} <- Access.parse_uid(uid),
         {:ok, data} <- service().device_visibility(scope, parsed_uid, query_opts(params)) do
      json(conn, %{"data" => PassiveVisibility.redact_map(data)})
    else
      error -> render_error(conn, error)
    end
  end

  defp query_opts(params) when is_map(params) do
    filter =
      case Map.get(params, "filter") do
        map when is_map(map) -> map
        _ -> %{}
      end

    [
      partition: pick_param(params, filter, "partition"),
      agent_id: pick_param(params, filter, "agent_id"),
      time: pick_param(params, filter, "time"),
      category: pick_param(params, filter, "category"),
      search: pick_param(params, filter, "search"),
      kind: pick_param(params, filter, "kind"),
      event_code: pick_param(params, filter, "event_code"),
      min_count: pick_param(params, filter, "min_count"),
      limit: PassiveVisibility.clamp_limit(Map.get(params, "limit")),
      offset: PassiveVisibility.clamp_offset(Map.get(params, "offset"))
    ]
  end

  defp pick_param(params, filter, key) do
    Map.get(filter, key) || Map.get(params, key)
  end

  defp authorize_devices_view(conn) do
    case conn.assigns[:current_scope] do
      nil ->
        {:error, :unauthorized}

      %{user: nil} ->
        {:error, :unauthorized}

      scope ->
        if has_permission?(scope, "devices.view") do
          {:ok, scope}
        else
          {:error, :forbidden}
        end
    end
  end

  defp has_permission?(%{permissions: %MapSet{} = permissions}, permission) do
    CoreRBAC.Catalog.holds?(permissions, permission)
  end

  defp has_permission?(%{user: user}, permission) when not is_nil(user) do
    CoreRBAC.has_permission?(user, permission)
  end

  defp has_permission?(_scope, _permission), do: false

  defp render_error(conn, {:error, :unauthorized}) do
    conn
    |> put_status(:unauthorized)
    |> json(%{"error" => "unauthorized"})
  end

  defp render_error(conn, {:error, :forbidden}) do
    conn
    |> put_status(:forbidden)
    |> json(%{"error" => "not authorized to view passive visibility inventory"})
  end

  defp render_error(conn, {:error, :not_found}) do
    conn
    |> put_status(:not_found)
    |> json(%{"error" => "device not found"})
  end

  defp render_error(conn, {:error, {:invalid, reason}}) do
    conn
    |> put_status(:bad_request)
    |> json(%{"error" => reason})
  end

  defp render_error(conn, {:error, _reason}) do
    conn
    |> put_status(:internal_server_error)
    |> json(%{"error" => "passive visibility query failed"})
  end

  defp service do
    Application.get_env(
      :serviceradar_web_ng,
      :passive_visibility_service,
      PassiveVisibility
    )
  end
end
