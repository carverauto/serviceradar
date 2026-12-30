defmodule ServiceRadarWebNGWeb.Api.MobileDeviceController do
  @moduledoc """
  JSON API controller for listing and revoking signed-in mobile devices.
  Requires an interactive user session (`typ: "api"` tokens and static API keys are rejected).
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.OAuth.MobileDevices
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth
  alias ServiceRadarWebNGWeb.MobileSetup

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @manage_permission "settings.auth.manage"
  @max_page 10_000

  @doc "GET /api/v1/mobile-devices/setup"
  def setup(conn, _params) do
    case MobileSetup.fetch(conn.assigns.current_scope) do
      {:ok, setup} ->
        json(conn, setup)

      {:error, :permission_revoked} ->
        {:error, :unauthorized}

      {:error, :passive_proxy} ->
        conn |> put_status(:forbidden) |> json(%{error: "passive_proxy"})

      {:error, :invalid_server_url} ->
        conn |> put_status(:service_unavailable) |> json(%{error: "invalid_server_url"})

      {:error, _} ->
        conn |> put_status(:service_unavailable) |> json(%{error: "temporarily_unavailable"})
    end
  end

  @doc """
  GET /api/v1/mobile-devices
  """
  def index(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, []),
         {:ok, view} <- parse_view(params["view"]),
         :ok <- authorize_view(refreshed_scope, view),
         {:ok, page} <- parse_page(params["page"]),
         {:ok, %{devices: devices, more?: more?}} <- MobileDevices.list(refreshed_scope, view, page) do
      json(conn, %{
        view: Atom.to_string(view),
        page: page,
        more: more?,
        devices: Enum.map(devices, &device_to_json(&1, view))
      })
    else
      {:error, :permission_revoked} ->
        {:error, :unauthorized}

      {:error, :forbidden} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "forbidden", message: "Missing #{@manage_permission} permission for view=all"})

      {:error, :invalid_view} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_view", message: "view must be one of: mine, all"})

      {:error, :invalid_page} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_page", message: "page must be an integer between 1 and #{@max_page}"})

      {:error, _reason} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{error: "temporarily_unavailable", message: "The devices could not be loaded. Try again."})
    end
  end

  @doc """
  DELETE /api/v1/mobile-devices/:id
  """
  def delete(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, []),
         {:ok, grant_id} <- UserSessionAuth.cast_uuid(id),
         :ok <- MobileDevices.revoke(refreshed_scope, grant_id, "/api/v1/mobile-devices") do
      json(conn, %{status: "revoked", id: grant_id})
    else
      {:error, :permission_revoked} ->
        {:error, :unauthorized}

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :temporarily_unavailable} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{error: "temporarily_unavailable", message: "The device could not be signed out. Try again."})
    end
  end

  defp parse_view(nil), do: {:ok, :mine}
  defp parse_view("mine"), do: {:ok, :mine}
  defp parse_view("all"), do: {:ok, :all}
  defp parse_view(_), do: {:error, :invalid_view}

  defp authorize_view(_scope, :mine), do: :ok

  defp authorize_view(scope, :all) do
    if RBAC.can?(scope, @manage_permission), do: :ok, else: {:error, :forbidden}
  end

  defp parse_page(nil), do: {:ok, 1}

  defp parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page in 1..@max_page -> {:ok, page}
      _ -> {:error, :invalid_page}
    end
  end

  defp parse_page(_), do: {:error, :invalid_page}

  defp device_to_json(device, view) do
    base = %{
      id: device.id,
      name: device.name,
      auth_method: Atom.to_string(device.auth_method),
      signed_in_at: format_datetime(device.signed_in_at),
      last_used_at: format_datetime(device.last_used_at),
      status: Atom.to_string(device.status)
    }

    if view == :all do
      Map.put(base, :user_email, device.user_email)
    else
      base
    end
  end

  defp format_datetime(value), do: UserSessionAuth.format_datetime(value)
end
