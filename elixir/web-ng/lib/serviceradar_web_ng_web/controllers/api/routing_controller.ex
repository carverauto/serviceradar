defmodule ServiceRadarWebNGWeb.Api.RoutingController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON endpoints for control-plane routing
  observability (`observability.events.view`).

  Backed by `ServiceRadar.Routing.Queries`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.Routing.Queries

  @doc "GET /api/v1/routing/bgp"
  def bgp(conn, params) do
    case authorize(conn, "observability.events.view") do
      :ok -> json(conn, %{"data" => Queries.list_bgp_peers(params)})
      {:error, :forbidden} -> render_forbidden(conn)
      {:error, :unauthorized} -> render_unauthorized(conn)
    end
  end

  @doc "GET /api/v1/routing/igp"
  def igp(conn, params) do
    case authorize(conn, "observability.events.view") do
      :ok -> json(conn, %{"data" => Queries.list_igp_adjacencies(params)})
      {:error, :forbidden} -> render_forbidden(conn)
      {:error, :unauthorized} -> render_unauthorized(conn)
    end
  end

  @doc "GET /api/v1/routing/bfd"
  def bfd(conn, params) do
    case authorize(conn, "observability.events.view") do
      :ok -> json(conn, %{"data" => Queries.list_bfd_sessions(params)})
      {:error, :forbidden} -> render_forbidden(conn)
      {:error, :unauthorized} -> render_unauthorized(conn)
    end
  end

  @doc "GET /api/v1/routing/l2vpn"
  def l2vpn(conn, params) do
    case authorize(conn, "observability.events.view") do
      :ok -> json(conn, %{"data" => Queries.list_l2vpn_services(params)})
      {:error, :forbidden} -> render_forbidden(conn)
      {:error, :unauthorized} -> render_unauthorized(conn)
    end
  end

  defp authorize(conn, permission) do
    case conn.assigns[:current_scope] do
      nil ->
        {:error, :unauthorized}

      %{permissions: %MapSet{} = perms} ->
        if CoreRBAC.Catalog.holds?(perms, permission), do: :ok, else: {:error, :forbidden}

      %{user: user} when not is_nil(user) ->
        if CoreRBAC.Catalog.holds?(CoreRBAC.permissions_for_user(user), permission),
          do: :ok,
          else: {:error, :forbidden}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp render_unauthorized(conn) do
    conn |> put_status(:unauthorized) |> json(%{"error" => "unauthorized"})
  end

  defp render_forbidden(conn) do
    conn |> put_status(:forbidden) |> json(%{"error" => "forbidden"})
  end
end
