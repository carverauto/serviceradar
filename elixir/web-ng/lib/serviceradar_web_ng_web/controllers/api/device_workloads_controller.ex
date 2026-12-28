defmodule ServiceRadarWebNGWeb.Api.DeviceWorkloadsController do
  @moduledoc false
  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Devices.WorkloadMetrics

  def index(conn, %{"uid" => uid}) do
    case WorkloadMetrics.fetch(conn.assigns[:current_scope], uid) do
      {:ok, rows} -> json(conn, %{data: rows})
      {:error, :forbidden} -> fail(conn, :forbidden, "forbidden")
      {:error, :not_found} -> fail(conn, :not_found, "device not found")
      {:error, {:invalid, _}} -> fail(conn, :bad_request, "invalid device uid")
      {:error, _} -> fail(conn, :service_unavailable, "workload metrics unavailable")
    end
  end

  defp fail(conn, status, reason), do: conn |> put_status(status) |> json(%{error: reason})
end
