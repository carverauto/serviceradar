defmodule ServiceRadar.Docs.Search do
  @moduledoc """
  Ranked docs search over every installed source.

  With pg_textsearch, chunks are ranked by BM25 on the body plus a fixed weight times
  BM25 on the title. The top candidates from each index are merged and rescored, so
  a chunk that only matches on its heading is still found. Without pg_textsearch the
  same combination uses `ts_rank_cd` over the stored tsvectors, with the query's
  terms OR-ed so a natural-language question still matches.
  """

  alias ServiceRadar.Docs.Ranking
  alias ServiceRadar.Docs.Tree
  alias ServiceRadar.Repo

  @title_weight 1.5
  @candidates 50
  @hit_chars 2_000
  @section_chars 4_000

  @bm25_sql """
  WITH body_hits AS (
    SELECT id FROM platform.doc_chunks
    ORDER BY body <@> to_bm25query($1, 'platform.#{Ranking.body_index()}')
    LIMIT #{@candidates}
  ), title_hits AS (
    SELECT id FROM platform.doc_chunks
    ORDER BY title <@> to_bm25query($1, 'platform.#{Ranking.title_index()}')
    LIMIT #{@candidates}
  ), scored AS (
    SELECT c.node_id, c.source, c.title, c.heading_path, c.url, c.body, c.chunk_key,
      -((c.body <@> to_bm25query($1, 'platform.#{Ranking.body_index()}'))
        + $2 * (c.title <@> to_bm25query($1, 'platform.#{Ranking.title_index()}'))) AS score
    FROM platform.doc_chunks c
    WHERE c.id IN (SELECT id FROM body_hits UNION SELECT id FROM title_hits)
  )
  SELECT node_id, source, title, heading_path, url, body, chunk_key, score::float8
  FROM scored
  WHERE score > 0
  ORDER BY score DESC, chunk_key
  LIMIT $3
  """

  @ts_rank_sql """
  WITH q AS (
    SELECT replace(plainto_tsquery('english', $1)::text, ' & ', ' | ')::tsquery AS query
  )
  SELECT c.node_id, c.source, c.title, c.heading_path, c.url, c.body, c.chunk_key,
    (ts_rank_cd(c.body_tsv, q.query) + $2 * ts_rank_cd(c.title_tsv, q.query))::float8 AS score
  FROM platform.doc_chunks c, q
  WHERE numnode(q.query) > 0 AND (c.body_tsv @@ q.query OR c.title_tsv @@ q.query)
  ORDER BY score DESC, c.chunk_key
  LIMIT $3
  """

  @type hit :: %{
          node_id: String.t(),
          source: String.t(),
          title: String.t(),
          heading_path: [String.t()],
          url: String.t(),
          score: float(),
          text: String.t()
        }

  def hit_chars, do: @hit_chars
  def section_chars, do: @section_chars

  @doc "Runs a validated query. `expand` is `:section` or `nil`."
  @spec run(String.t(), pos_integer(), :section | nil, Ranking.mode()) :: [hit()]
  def run(query, limit, expand, mode \\ Ranking.mode()) do
    # Expanded hits collapse when they share a section, so ask for more candidates.
    fetch = if expand == :section, do: limit * 3, else: limit
    sql = if mode == :bm25, do: @bm25_sql, else: @ts_rank_sql
    %{rows: rows, columns: columns} = Repo.query!(sql, [query, @title_weight, fetch])
    chunks = Enum.map(rows, &(columns |> Enum.zip(&1) |> Map.new()))

    case expand do
      :section -> chunks |> expand_sections() |> Enum.take(limit)
      nil -> chunks |> Enum.take(limit) |> Enum.map(&ordinary_hit/1)
    end
  end

  defp ordinary_hit(chunk) do
    %{
      node_id: chunk["node_id"],
      source: chunk["source"],
      title: chunk["title"],
      heading_path: chunk["heading_path"],
      url: chunk["url"],
      score: chunk["score"],
      text: String.slice(chunk["body"], 0, @hit_chars)
    }
  end

  # Each hit becomes its whole section: its heading node and the nodes under it. A
  # section is returned once. A hit inside a section already returned is dropped; a
  # hit whose section contains sections already returned takes the place of the first
  # of them and the rest are dropped, so no text appears twice.
  defp expand_sections(chunks) do
    {sections, pages} =
      Enum.reduce(chunks, {[], %{}}, fn chunk, {sections, pages} ->
        page_id = Tree.page_id(chunk["node_id"])
        pages = Map.put_new_lazy(pages, page_id, fn -> Tree.load_page(page_id) end)
        {add_section(sections, pages[page_id], chunk), pages}
      end)

    sections
    |> Enum.reverse()
    |> Enum.map(fn {chunk, node_id} ->
      section_hit(pages[Tree.page_id(node_id)], chunk, node_id)
    end)
  end

  # `sections` is newest first: {best-ranked chunk, section node id}.
  defp add_section(sections, page, chunk) do
    node_id = chunk["node_id"]
    same_page = &(Tree.page_id(&1) == Tree.page_id(node_id))

    cond do
      Enum.any?(sections, fn {_chunk, id} ->
        same_page.(id) and Tree.within?(page, node_id, id)
      end) ->
        sections

      Enum.any?(sections, fn {_chunk, id} ->
        same_page.(id) and Tree.within?(page, id, node_id)
      end) ->
        contained? = fn {_chunk, id} -> same_page.(id) and Tree.within?(page, id, node_id) end
        {kept_chunk, _id} = sections |> Enum.reverse() |> Enum.find(contained?)

        sections
        |> Enum.reverse()
        |> Enum.flat_map(fn
          {^kept_chunk, _id} -> [{kept_chunk, node_id}]
          entry -> if contained?.(entry), do: [], else: [entry]
        end)
        |> Enum.reverse()

      true ->
        [{chunk, node_id} | sections]
    end
  end

  defp section_hit(page, chunk, node_id) do
    node = page.nodes[node_id]
    {text, _truncated, _omitted} = Tree.render(page, node.node_id, @section_chars)

    %{
      node_id: node.node_id,
      source: node.source,
      title: node.title,
      heading_path: node.heading_path,
      url: node.url,
      score: chunk["score"],
      text: text
    }
  end
end
