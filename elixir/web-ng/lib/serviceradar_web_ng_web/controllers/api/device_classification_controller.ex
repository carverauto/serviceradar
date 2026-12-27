defmodule ServiceRadarWebNGWeb.Api.DeviceClassificationController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON endpoints for reading passive asset
  classification evidence and applying manual classification overrides at
  `manual` provenance rank.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Inventory.AssetClassification
  alias ServiceRadarWebNG.Api.Access

  @doc "GET /api/devices/:uid/classification"
  def show(conn, %{"uid" => uid}) do
    scope = get_scope(conn)

    case Access.get_device(scope, uid) do
      {:ok, device} ->
        json(conn, %{"data" => AssetClassification.summary(device)})

      {:error, :not_found} ->
        conn
        |> put_status(:not_found)
        |> json(%{"error" => "device not found"})

      {:error, {:invalid, reason}} ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => reason})
    end
  end

  @doc "PUT /api/devices/:uid/classification"
  def update(conn, %{"uid" => uid} = params) do
    scope = get_scope(conn)

    with :ok <- require_write_permission(scope),
         {:ok, parsed_uid} <- Access.parse_uid(uid),
         {:ok, summary} <-
           AssetClassification.apply_override(parsed_uid, Map.delete(params, "uid"), actor: scope.user) do
      json(conn, %{"data" => summary})
    else
      {:error, :forbidden} ->
        conn
        |> put_status(:forbidden)
        |> json(%{"error" => "not authorized to override device classification"})

      {:error, :not_found} ->
        conn
        |> put_status(:not_found)
        |> json(%{"error" => "device not found"})

      {:error, {:invalid, reason}} ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => reason})

      {:error, reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{"error" => inspect(reason)})
    end
  end

  defp require_write_permission(%{user: user}) when not is_nil(user) do
    if RBAC.has_permission?(user, "devices.update"), do: :ok, else: {:error, :forbidden}
  end

  defp require_write_permission(_scope), do: {:error, :forbidden}

  defp get_scope(conn), do: conn.assigns[:current_scope]
end
