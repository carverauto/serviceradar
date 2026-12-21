defmodule ServiceRadarWebNGWeb.DashboardCatalogExportController do
  @moduledoc """
  Downloads a dashboard folder subtree as a catalog document
  (`ServiceRadarWebNG.Dashboards.Catalog.Transfer.export/2`), limited to what
  the requesting user may see.
  """
  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Dashboards.Catalog.Transfer

  def folder_json(conn, %{"folder_id" => folder_id}) do
    case Transfer.export(conn.assigns.current_scope, folder_id) do
      {:ok, %{"folders" => [root]} = document} ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("content-disposition", "attachment; filename=\"#{root["slug"]}-catalog.json\"")
        |> send_resp(200, Jason.encode!(document, pretty: true))

      {:error, :not_found} ->
        send_resp(conn, 404, "Folder not found")

      {:error, _reason} ->
        send_resp(conn, 500, "Could not export the folder")
    end
  end
end
