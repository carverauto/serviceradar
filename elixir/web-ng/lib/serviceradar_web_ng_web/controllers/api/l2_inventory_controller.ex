defmodule ServiceRadarWebNGWeb.Api.L2InventoryController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON endpoints for persisted L2 switching
  inventory (`devices.view`).

  Backed by `ServiceRadar.NetworkDiscovery.L2Inventory.Queries`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.NetworkDiscovery.L2Inventory.Queries
  alias ServiceRadarWebNG.RBAC

  @permission "devices.view"

  @doc "GET /api/v1/l2/vlans"
  def vlans(conn, params) do
    with :ok <- authorize(conn, @permission) do
      json(conn, %{"data" => Queries.list_vlan_matrix(params)})
    end
  end

  @doc "GET /api/v1/l2/stp"
  def stp(conn, params) do
    with :ok <- authorize(conn, @permission) do
      json(conn, %{"data" => Queries.list_stp_ports(params)})
    end
  end

  @doc "GET /api/v1/l2/arp"
  def arp(conn, params) do
    with :ok <- authorize(conn, @permission) do
      json(conn, %{"data" => Queries.list_arp_entries(params)})
    end
  end

  @doc "GET /api/v1/l2/fdb"
  def fdb(conn, params) do
    with :ok <- authorize(conn, @permission) do
      json(conn, %{"data" => Queries.list_fdb_entries(params)})
    end
  end

  @doc "GET /api/v1/l2/lags"
  def lags(conn, params) do
    with :ok <- authorize(conn, @permission) do
      json(conn, %{"data" => Queries.list_lag_members(params)})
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
