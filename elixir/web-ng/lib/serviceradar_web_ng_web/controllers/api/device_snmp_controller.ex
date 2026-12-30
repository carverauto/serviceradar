defmodule ServiceRadarWebNGWeb.Api.DeviceSNMPController do
  @moduledoc false
  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Devices.SNMPReadings

  def index(conn, %{"uid" => uid} = params) do
    case SNMPReadings.fetch(conn.assigns[:current_scope], uid, params) do
      {:ok, page} -> json(conn, page)
      {:error, :forbidden} -> fail(conn, :forbidden, "forbidden")
      {:error, :not_found} -> fail(conn, :not_found, "device not found")
      {:error, :invalid_page} -> fail(conn, :bad_request, "invalid page")
      {:error, {:invalid, _}} -> fail(conn, :bad_request, "invalid device uid")
      {:error, _} -> fail(conn, :service_unavailable, "SNMP readings unavailable")
    end
  end

  defp fail(conn, status, reason), do: conn |> put_status(status) |> json(%{error: reason})
end
