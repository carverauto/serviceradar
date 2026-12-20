defmodule ServiceRadar.Docs do
  @moduledoc """
  Product docs search for assistants and API clients (OpenSpec add-docs-retrieval).

  Every release ships the published docs as bundles that
  `ServiceRadar.Docs.BundleLoader` installs into the shared `platform.doc_bundles`
  and `platform.doc_chunks` tables. Docs are public reference data: they hold no
  tenant data and need no SRQL permission to read. These functions are the one
  implementation behind the MCP tools (`search_docs`, `docs_outline`,
  `read_doc_section`) and the docs search API.

    * `search/2` ranks chunks across every installed source. With
      `expand: :section` each hit is replaced by its whole section.
    * `outline/1` returns the tree for a source or below a node, without bodies.
    * `read_section/1` returns a node and its descendants' text.

  Every hit carries a `node_id` that `read_section/1` and `outline/1` accept.
  """

  alias ServiceRadar.Docs.Ranking
  alias ServiceRadar.Docs.Search
  alias ServiceRadar.Docs.Tree
  alias ServiceRadar.Repo

  @max_query_chars 500
  @max_limit 10
  @default_limit 5
  @max_node_id_chars 2_048
  @section_read_chars 8_000

  @type invalid :: {:invalid_argument, atom(), String.t()}

  @doc """
  Searches every installed docs source.

  Options: `:limit` (1-#{@max_limit}, default #{@default_limit}) and `:expand`
  (`:section` to return whole sections, capped at #{Search.section_chars()}
  characters, instead of chunks capped at #{Search.hit_chars()}).
  """
  @spec search(String.t(), keyword()) :: {:ok, [Search.hit()]} | {:error, invalid()}
  def search(query, opts \\ []) do
    with {:ok, query} <- validate_query(query),
         {:ok, limit} <- validate_limit(Keyword.get(opts, :limit)),
         {:ok, expand} <- validate_expand(Keyword.get(opts, :expand)) do
      {:ok, Search.run(query, limit, expand)}
    end
  end

  @doc """
  The docs tree for one installed source (its sidebar categories and pages), or for
  one page or heading node and everything below it. Bodies are left out; read them
  with `read_section/1`. A source outline lists a page under every sidebar
  placement, with the same node ID, and pages without a placement at the top level.
  """
  @spec outline(String.t()) :: {:ok, map()} | {:error, :not_found | invalid()}
  def outline(source_or_node_id) do
    with {:ok, id} <- validate_node_id(source_or_node_id) do
      if id in sources(), do: {:ok, Tree.source_outline(id)}, else: Tree.node_outline(id)
    end
  end

  @doc """
  One node and its descendants' text, capped at #{@section_read_chars} characters.
  `truncated` is true when the cap cut the text, and `omitted_node_ids` lists the
  nodes that did not fit whole.
  """
  @spec read_section(String.t()) :: {:ok, map()} | {:error, :not_found | invalid()}
  def read_section(node_id) do
    with {:ok, node_id} <- validate_node_id(node_id) do
      page = Tree.load_page(node_id)

      case page.nodes[node_id] do
        nil ->
          {:error, :not_found}

        node ->
          {text, truncated, omitted} = Tree.render(page, node_id, @section_read_chars)

          {:ok,
           %{
             node_id: node.node_id,
             source: node.source,
             title: node.title,
             heading_path: node.heading_path,
             url: node.url,
             summary: node.summary,
             text: text,
             truncated: truncated,
             omitted_node_ids: omitted
           }}
      end
    end
  end

  @doc "Sources with installed docs."
  @spec sources() :: [String.t()]
  def sources do
    %{rows: rows} =
      Repo.query!(
        "SELECT source FROM platform.doc_bundles WHERE sha256 IS NOT NULL ORDER BY source",
        []
      )

    List.flatten(rows)
  end

  @doc """
  Installed bundles, the ranking in use and any warnings: a failed load, no
  installed docs, or ts_rank_cd ranking because pg_textsearch is unavailable.
  """
  @spec health() :: map()
  def health do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT source, version, commit, chunk_count, loaded_at, last_error, last_error_at
        FROM platform.doc_bundles ORDER BY source
        """,
        []
      )

    bundles =
      Enum.map(rows, fn [
                          source,
                          version,
                          commit,
                          chunk_count,
                          loaded_at,
                          last_error,
                          last_error_at
                        ] ->
        %{
          source: source,
          version: version,
          commit: commit,
          chunk_count: chunk_count,
          loaded_at: loaded_at,
          last_error: last_error,
          last_error_at: last_error_at
        }
      end)

    ranking = Ranking.mode()

    warnings =
      Enum.flat_map(bundles, fn
        %{last_error: nil} -> []
        %{source: source, last_error: error} -> ["#{source}: last load failed: #{error}"]
      end) ++
        if(Enum.any?(bundles, &(&1.loaded_at != nil)), do: [], else: ["no docs are installed"]) ++
        if(ranking == :bm25,
          do: [],
          else: ["ranking with ts_rank_cd; pg_textsearch is not available"]
        )

    %{
      status: if(warnings == [], do: :ok, else: :warning),
      ranking: ranking,
      bundles: bundles,
      warnings: warnings
    }
  end

  @doc "Input limits, for API and tool descriptions."
  def limits do
    %{
      max_query_chars: @max_query_chars,
      max_limit: @max_limit,
      default_limit: @default_limit,
      hit_chars: Search.hit_chars(),
      section_chars: Search.section_chars(),
      section_read_chars: @section_read_chars
    }
  end

  defp validate_query(query) when is_binary(query) do
    trimmed = String.trim(query)

    if trimmed != "" and String.length(trimmed) <= @max_query_chars,
      do: {:ok, trimmed},
      else: invalid(:query, "must be 1 to #{@max_query_chars} characters")
  end

  defp validate_query(_query), do: invalid(:query, "must be a string")

  defp validate_limit(nil), do: {:ok, @default_limit}
  defp validate_limit(limit) when is_integer(limit) and limit in 1..@max_limit, do: {:ok, limit}
  defp validate_limit(_limit), do: invalid(:limit, "must be an integer from 1 to #{@max_limit}")

  defp validate_expand(nil), do: {:ok, nil}
  defp validate_expand(:none), do: {:ok, nil}
  defp validate_expand(:section), do: {:ok, :section}
  defp validate_expand("none"), do: {:ok, nil}
  defp validate_expand("section"), do: {:ok, :section}
  defp validate_expand(_expand), do: invalid(:expand, "must be section or none")

  defp validate_node_id(id) when is_binary(id) do
    trimmed = String.trim(id)

    if trimmed != "" and String.length(trimmed) <= @max_node_id_chars,
      do: {:ok, trimmed},
      else: invalid(:node_id, "must be 1 to #{@max_node_id_chars} characters")
  end

  defp validate_node_id(_id), do: invalid(:node_id, "must be a string")

  defp invalid(field, message), do: {:error, {:invalid_argument, field, message}}
end
