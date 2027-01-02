defmodule ServiceRadarWebNGWeb.Api.RoutingController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON endpoints for control-plane routing
  observability (`observability.events.view`).

  Backed by `ServiceRadar.Routing.Queries`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Routing.Queries
  alias ServiceRadarWebNG.RBAC

  @permission "observability.events.view"

  @doc "GET /api/v1/routing/bgp"
  def bgp(conn, params) do
    with :ok <- authorize(conn, @permission) do
      peers = Queries.list_bgp_peers(params)
      json(conn, %{"data" => peers})
    end
  end

  @doc "GET /api/v1/routing/igp"
  def igp(conn, params) do
    with :ok <- authorize(conn, @permission) do
      json(conn, %{"data" => Queries.list_igp_adjacencies(params)})
    end
  end

  @doc "GET /api/v1/routing/bfd"
  def bfd(conn, params) do
    with :ok <- authorize(conn, @permission),
         {:ok, sessions} <- Queries.list_bfd_sessions(params),
         {:ok, timelines} <- Queries.bfd_session_timelines(sessions),
         {:ok, summary} <- Queries.bfd_health_summary(params) do
      empty = Queries.empty_bfd_periods()

      enriched =
        Enum.map(sessions, fn sess ->
          Map.put(sess, :timeline, Map.get(timelines, Queries.bfd_session_key(sess), empty))
        end)

      json(conn, %{
        "data" => enriched,
        "summary" => summary
      })
    else
      {:error, _reason} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{"error" => "bfd_telemetry_unavailable"})

      %Plug.Conn{} = halted_conn ->
        halted_conn
    end
  end

  @doc "GET /api/v1/routing/l2vpn"
  def l2vpn(conn, params) do
    with :ok <- authorize(conn, @permission) do
      json(conn, %{"data" => Queries.list_l2vpn_services(params)})
    end
  end

  defp authorize(conn, permission) do
    case conn.assigns[:current_scope] do
      nil ->
        conn |> put_status(:unauthorized) |> json(%{"error" => "unauthorized"})

      scope ->
        if RBAC.can?(scope, permission) do
          :ok
        else
          conn |> put_status(:forbidden) |> json(%{"error" => "forbidden"})
        end
    end
  end
end
