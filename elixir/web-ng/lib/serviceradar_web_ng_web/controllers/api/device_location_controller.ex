defmodule ServiceRadarWebNGWeb.Api.DeviceLocationController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for canonical device geographic
  coordinates (`GET`, `PATCH`, `DELETE /api/v1/devices/:uid/location`).

  Delegates validation, pin precedence, Ash persistence, and audit logging to
  `ServiceRadar.Inventory.DeviceLocation`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Inventory.DeviceLocation

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @validation_errors [
    :missing_coordinates,
    :partial_coordinates,
    :invalid_coordinates,
    :latitude_out_of_range,
    :longitude_out_of_range,
    :null_island
  ]

  @doc "GET /api/v1/devices/:uid/location"
  def show(conn, %{"uid" => uid}) do
    case service().get(get_scope(conn), uid) do
      {:ok, view} ->
        json(conn, %{"data" => view_to_json(uid, view)})

      error ->
        handle_error(conn, error)
    end
  end

  @doc "PATCH /api/v1/devices/:uid/location"
  def update(conn, %{"uid" => uid} = params) do
    attrs = Map.delete(params, "uid")

    case service().update(get_scope(conn), uid, attrs) do
      {:ok, view} ->
        json(conn, %{"data" => view_to_json(uid, view)})

      error ->
        handle_error(conn, error)
    end
  end

  @doc "DELETE /api/v1/devices/:uid/location"
  def delete(conn, %{"uid" => uid} = params) do
    clear_site? = parse_bool(Map.get(params, "clear_site"))

    case service().clear(get_scope(conn), uid, clear_site: clear_site?) do
      {:ok, view} ->
        json(conn, %{"data" => view_to_json(uid, view)})

      error ->
        handle_error(conn, error)
    end
  end

  defp handle_error(conn, {:error, reason}) when reason in @validation_errors do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      "error" => Atom.to_string(reason),
      "message" => DeviceLocation.format_validation_error(reason)
    })
  end

  defp handle_error(conn, {:error, :not_found}) do
    conn
    |> put_status(:not_found)
    |> json(%{"error" => "not_found", "message" => "Device not found"})
  end

  defp handle_error(conn, {:error, :forbidden}) do
    conn
    |> put_status(:forbidden)
    |> json(%{"error" => "forbidden", "message" => "Insufficient permissions"})
  end

  defp handle_error(_conn, error), do: error

  defp view_to_json(uid, view) do
    %{
      device_uid: uid,
      location: Map.get(view, :location),
      latitude: Map.get(view, :latitude),
      longitude: Map.get(view, :longitude),
      site_code: Map.get(view, :site_code),
      site_name: Map.get(view, :site_name),
      location_source: Map.get(view, :location_source),
      location_pinned: Map.get(view, :location_pinned, false)
    }
  end

  defp parse_bool(true), do: true
  defp parse_bool("true"), do: true
  defp parse_bool("1"), do: true
  defp parse_bool(_), do: false

  defp get_scope(conn), do: conn.assigns[:current_scope]

  defp service do
    Application.get_env(:serviceradar_web_ng, :device_location_service, DeviceLocation)
  end
end
