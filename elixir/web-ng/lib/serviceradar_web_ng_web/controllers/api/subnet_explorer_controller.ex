defmodule ServiceRadarWebNGWeb.Api.SubnetExplorerController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON endpoints for the Subnet Explorer
  (`devices.view`).

  Backed by `ServiceRadar.IPAM.SubnetExplorer`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.IPAM.SubnetExplorer

  @doc "GET /api/v1/ipam/subnets and GET /api/v1/subnets/explore"
  def explore(conn, params) do
    case authorize(conn, "devices.view") do
      :ok ->
        if is_binary(params["trace"]) and String.trim(params["trace"]) != "" do
          case SubnetExplorer.trace_endpoint(params["trace"]) do
            {:ok, result} -> json(conn, %{"data" => result})
            {:error, reason} -> render_error(conn, reason)
          end
        else
          case SubnetExplorer.explore(params) do
            {:ok, tracks} -> json(conn, %{"data" => tracks})
            {:error, reason} -> render_error(conn, reason)
          end
        end

      {:error, :forbidden} ->
        conn |> put_status(:forbidden) |> json(%{"error" => "forbidden"})

      {:error, :unauthorized} ->
        conn |> put_status(:unauthorized) |> json(%{"error" => "unauthorized"})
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

  defp render_error(conn, reason) do
    conn |> put_status(:unprocessable_entity) |> json(%{"error" => inspect(reason)})
  end
end
