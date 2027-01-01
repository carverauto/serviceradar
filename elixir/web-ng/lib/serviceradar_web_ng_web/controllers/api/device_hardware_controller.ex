defmodule ServiceRadarWebNGWeb.Api.DeviceHardwareController do
  @moduledoc """
  Authenticated RBAC-protected HTTP/JSON API for device hardware sensors,
  ENTITY-MIB FRU inventory, TCAM/forwarding resources, hardware health overview,
  and backend-aware 365-day availability heatmaps.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Api.Access
  alias ServiceRadarWebNG.Devices.OpticalAndHardware

  @doc "GET /api/v1/devices/:uid/hardware-health"
  def hardware_health(conn, %{"uid" => uid}) do
    with {:ok, parsed_uid} <- Access.parse_uid(uid),
         {:ok, data} <-
           OpticalAndHardware.device_hardware_health(conn.assigns[:current_scope], parsed_uid) do
      json(conn, %{"data" => data})
    else
      error -> handle_error(conn, error)
    end
  end

  @doc "GET /api/v1/devices/:uid/sensors"
  def sensors(conn, %{"uid" => uid}) do
    with {:ok, parsed_uid} <- Access.parse_uid(uid),
         {:ok, data} <-
           OpticalAndHardware.device_sensors(conn.assigns[:current_scope], parsed_uid) do
      json(conn, %{"data" => data})
    else
      error -> handle_error(conn, error)
    end
  end

  @doc "GET /api/v1/devices/:uid/hardware-entities"
  def hardware_entities(conn, %{"uid" => uid}) do
    with {:ok, parsed_uid} <- Access.parse_uid(uid),
         {:ok, data} <-
           OpticalAndHardware.device_hardware_entities(conn.assigns[:current_scope], parsed_uid) do
      json(conn, %{"data" => data})
    else
      error -> handle_error(conn, error)
    end
  end

  @doc "GET /api/v1/devices/:uid/hardware-resources"
  def hardware_resources(conn, %{"uid" => uid}) do
    with {:ok, parsed_uid} <- Access.parse_uid(uid),
         {:ok, data} <-
           OpticalAndHardware.device_hardware_resources(conn.assigns[:current_scope], parsed_uid) do
      json(conn, %{"data" => data})
    else
      error -> handle_error(conn, error)
    end
  end

  @doc "GET /api/v1/devices/:uid/availability-heatmap"
  def availability_heatmap(conn, %{"uid" => uid} = params) do
    with {:ok, parsed_uid} <- Access.parse_uid(uid),
         {:ok, data} <-
           OpticalAndHardware.device_availability_heatmap(
             conn.assigns[:current_scope],
             parsed_uid,
             days: Map.get(params, "days", 365)
           ) do
      json(conn, %{"data" => data})
    else
      error -> handle_error(conn, error)
    end
  end

  defp handle_error(conn, {:error, :forbidden}) do
    conn |> put_status(:forbidden) |> json(%{error: "forbidden"})
  end

  defp handle_error(conn, {:error, {:invalid, _}}) do
    conn |> put_status(:bad_request) |> json(%{error: "invalid device uid"})
  end

  defp handle_error(conn, _error) do
    conn |> put_status(:service_unavailable) |> json(%{error: "hardware health unavailable"})
  end
end
