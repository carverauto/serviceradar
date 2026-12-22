defmodule ServiceRadarWebNGWeb.DashboardCatalogExportController do
  @moduledoc """
  Downloads a dashboard folder subtree as a catalog document
  (`ServiceRadarWebNG.Dashboards.Catalog.Transfer.export_file/2`), limited to
  what the requesting user may see and to what an import accepts.
  """
  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Dashboards.Catalog.Transfer

  def folder_json(conn, %{"folder_id" => folder_id}) do
    case Transfer.export_file(conn.assigns.current_scope, folder_id) do
      {:ok, slug, body} ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("content-disposition", "attachment; filename=\"#{slug}-catalog.json\"")
        |> send_resp(200, body)

      {:error, :not_found} ->
        send_resp(conn, 404, "Folder not found")

      {:error, :too_large} ->
        send_resp(
          conn,
          422,
          "This folder's export is larger than #{Transfer.max_bytes_label()}, the most an import accepts. " <>
            "Export a smaller folder."
        )

      {:error, _reason} ->
        send_resp(conn, 500, "Could not export the folder")
    end
  end
end
