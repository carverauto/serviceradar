defmodule ServiceRadarWebNGWeb.Api.DocsSearchController do
  @moduledoc """
  Docs search endpoint for `docs.search` OAuth credentials
  (`POST /api/v1/docs/search`).
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Docs

  def search(conn, params) do
    query = Map.get(params, "query")
    limit = Map.get(params, "limit")
    expand = Map.get(params, "expand")

    case Docs.search(query, limit: limit, expand: expand) do
      {:ok, hits} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> json(%{"hits" => Enum.map(hits, &serialize_hit/1)})

      {:error, {:invalid_argument, field, message}} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_status(:unprocessable_entity)
        |> json(%{
          error: "validation_error",
          field: to_string(field),
          message: "#{field} #{message}"
        })
    end
  end

  defp serialize_hit(hit) do
    %{
      "node_id" => hit.node_id,
      "source" => hit.source,
      "title" => hit.title,
      "heading_path" => hit.heading_path,
      "url" => hit.url,
      "score" => hit.score,
      "text" => hit.text
    }
  end
end
