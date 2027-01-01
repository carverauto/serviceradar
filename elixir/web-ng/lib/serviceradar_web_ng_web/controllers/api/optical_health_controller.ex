defmodule ServiceRadarWebNGWeb.Api.OpticalHealthController do
  @moduledoc """
  Authenticated RBAC-protected HTTP/JSON API for fleet and per-device optical
  transceiver DOM monitoring.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Api.Access
  alias ServiceRadarWebNG.Devices.OpticalAndHardware

  @doc "GET /api/v1/transceivers and GET /api/v1/optical-health"
  def index(conn, params) do
    case OpticalAndHardware.list_transceivers(conn.assigns[:current_scope], params) do
      {:ok, data} -> json(conn, %{"data" => data})
      {:error, :forbidden} -> fail(conn, :forbidden, "forbidden")
      {:error, _} -> fail(conn, :service_unavailable, "optical health unavailable")
    end
  end

  @doc "GET /api/v1/devices/:uid/optical-health"
  def device(conn, %{"uid" => uid} = params) do
    with {:ok, parsed_uid} <- Access.parse_uid(uid),
         {:ok, data} <-
           OpticalAndHardware.device_optical_health(
             conn.assigns[:current_scope],
             parsed_uid,
             params
           ) do
      json(conn, %{"data" => data})
    else
      {:error, :forbidden} -> fail(conn, :forbidden, "forbidden")
      {:error, {:invalid, _}} -> fail(conn, :bad_request, "invalid device uid")
      {:error, _} -> fail(conn, :service_unavailable, "device optical health unavailable")
    end
  end

  defp fail(conn, status, reason), do: conn |> put_status(status) |> json(%{error: reason})
end
