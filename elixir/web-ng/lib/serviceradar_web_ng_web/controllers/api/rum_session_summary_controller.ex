defmodule ServiceRadarWebNGWeb.Api.RumSessionSummaryController do
  @moduledoc """
  Read-only session summary endpoint for web-property-bound
  `rum.session_summary` OAuth credentials (`POST /api/v1/rum/session-summary`).
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Rum.SessionSummary

  def show(conn, params) do
    web_property = conn.assigns.rum_session_summary_web_property
    session_id = Map.get(params, "session_id")

    case SessionSummary.fetch(web_property, session_id) do
      {:ok, summary} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> json(summary)

      {:error, _reason} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_status(:service_unavailable)
        |> json(%{
          error: "service_unavailable",
          message: "Unable to load RUM session summary"
        })
    end
  end
end
