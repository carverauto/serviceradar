defmodule ServiceRadarWebNGWeb.Api.L2InventoryController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON endpoints for persisted L2 switching
  inventory (`devices.view`).

  Backed by `ServiceRadar.NetworkDiscovery.L2Inventory.Queries`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.NetworkDiscovery.L2Inventory.Queries

  @doc "GET /api/v1/l2/vlans"
  def vlans(conn, params) do
    case authorize(conn, "devices.view") do
      :ok -> json(conn, %{"data" => Queries.list_vlan_matrix(params)})
      {:error, :forbidden} -> render_forbidden(conn)
      {:error, :unauthorized} -> render_unauthorized(conn)
    end
  end

  @doc "GET /api/v1/l2/stp"
  def stp(conn, params) do
    case authorize(conn, "devices.view") do
      :ok -> json(conn, %{"data" => Queries.list_stp_ports(params)})
      {:error, :forbidden} -> render_forbidden(conn)
      {:error, :unauthorized} -> render_unauthorized(conn)
    end
  end

  @doc "GET /api/v1/l2/arp"
  def arp(conn, params) do
    case authorize(conn, "devices.view") do
      :ok -> json(conn, %{"data" => Queries.list_arp_entries(params)})
      {:error, :forbidden} -> render_forbidden(conn)
      {:error, :unauthorized} -> render_unauthorized(conn)
    end
  end

  @doc "GET /api/v1/l2/fdb"
  def fdb(conn, params) do
    case authorize(conn, "devices.view") do
      :ok -> json(conn, %{"data" => Queries.list_fdb_entries(params)})
      {:error, :forbidden} -> render_forbidden(conn)
      {:error, :unauthorized} -> render_unauthorized(conn)
    end
  end

  @doc "GET /api/v1/l2/lags"
  def lags(conn, params) do
    case authorize(conn, "devices.view") do
      :ok -> json(conn, %{"data" => Queries.list_lag_members(params)})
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
