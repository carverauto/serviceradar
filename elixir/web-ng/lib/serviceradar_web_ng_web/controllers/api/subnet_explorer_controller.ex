defmodule ServiceRadarWebNGWeb.Api.SubnetExplorerController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON endpoints for the Subnet Explorer
  (`devices.view`).

  Backed by `ServiceRadar.IPAM.SubnetExplorer`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.IPAM.SubnetExplorer
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Auth.NarrowScopes

  require Logger

  @permission "devices.view"

  @doc "GET /api/v1/ipam/subnets and GET /api/v1/subnets/explore"
  def explore(conn, params) do
    with :ok <- authorize(conn, @permission) do
      if is_binary(params["trace"]) and String.trim(params["trace"]) != "" do
        case SubnetExplorer.trace_endpoint(params["trace"]) do
          {:ok, result} -> json(conn, %{"data" => result})
          {:error, reason} -> render_error(conn, reason)
        end
      else
        case SubnetExplorer.explore(params, include_routing_details: can_read_routing?(conn)) do
          {:ok, tracks} -> json(conn, %{"data" => tracks})
          {:error, reason} -> render_error(conn, reason)
        end
      end
    end
  end

  defp can_read_routing?(conn) do
    scope = conn.assigns[:current_scope]
    token_scopes = NarrowScopes.parse(conn.assigns[:oauth_token_scope])

    RBAC.can?(scope, "observability.events.view") and
      NarrowScopes.allowed?(token_scopes, "GET", "/api/v1/routing/bgp")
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

  defp render_error(conn, :invalid_cidr) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{"error" => "invalid_cidr", "message" => "Invalid IPv4 or IPv6 CIDR prefix."})
  end

  defp render_error(conn, reason) do
    Logger.error("SubnetExplorer API request failed", reason: inspect(reason))

    conn
    |> put_status(:internal_server_error)
    |> json(%{"error" => "internal_error", "message" => "Failed to query subnet inventory."})
  end
end
