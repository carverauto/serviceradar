defmodule ServiceRadarWebNGWeb.Api.DocsSearchController do
  @moduledoc """
  Docs search for `docs.search` OAuth clients (`POST /api/v1/docs/search`).

  The JSON body takes `query` (1-500 characters), an optional `limit` (1-10,
  default 5) and an optional `expand` (`"section"`). The response is
  `{"hits": [...], "count": n}`; each hit has `node_id`, `source`, `title`,
  `heading_path`, `url`, `score` and `text`, as returned by
  `ServiceRadar.Docs.search/2`. Invalid input returns 422.
  """

  use ServiceRadarWebNGWeb, :controller

  def search(conn, params) do
    opts = [limit: Map.get(params, "limit"), expand: Map.get(params, "expand")]

    case ServiceRadar.Docs.search(Map.get(params, "query"), opts) do
      {:ok, hits} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> json(%{hits: hits, count: length(hits)})

      {:error, {:invalid_argument, field, message}} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation_error", field: to_string(field), message: "#{field} #{message}"})
    end
  end
end
