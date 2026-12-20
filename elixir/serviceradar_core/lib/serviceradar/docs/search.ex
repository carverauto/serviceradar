defmodule ServiceRadar.Docs.Search do
  @moduledoc """
  Ranked docs search over every installed source.

  With pg_textsearch, chunks are ranked by BM25 on the body plus a fixed weight times
  BM25 on the title. Without pg_textsearch the same combination uses `ts_rank_cd`
  over the stored tsvectors. Either way every chunk whose body or title holds any of
  the query's terms is scored, so a natural-language question matches and the limit
  applies to the combined score.

  Each search is one SQL statement, so hits and the pages they expand to come from
  the same snapshot even while a bundle is being replaced.
  """

  alias ServiceRadar.Docs.Ranking
  alias ServiceRadar.Docs.Tree
  alias ServiceRadar.Repo

  @title_weight 1.5
  @hit_chars 2_000
  @section_chars 4_000

  @bm25_score """
  -((c.body <@> to_bm25query($1, 'platform.#{Ranking.body_index()}'))
    + $2 * (c.title <@> to_bm25query($1, 'platform.#{Ranking.title_index()}')))
  """

  @ts_rank_score "ts_rank_cd(c.body_tsv, q.query) + $2 * ts_rank_cd(c.title_tsv, q.query)"

  @hits_sql """
  SELECT c.source, c.chunk_key, c.node_id, c.title, c.heading_path, c.url, c.body, h.score
  FROM hits h JOIN platform.doc_chunks c ON c.id = h.id
  ORDER BY h.score DESC, c.chunk_key
  """

  @pages_sql """
  SELECT c.source, c.chunk_key, c.node_id, c.parent_id, c.position, c.title, c.heading_path,
    c.url, c.body, c.summary, h.score
  FROM platform.doc_chunks c LEFT JOIN hits h ON h.id = c.id
  WHERE split_part(c.node_id, '#', 1) IN (
    SELECT split_part(hit.node_id, '#', 1)
    FROM hits JOIN platform.doc_chunks hit ON hit.id = hits.id
  )
  ORDER BY h.score DESC NULLS LAST, c.chunk_key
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
    case expand do
      :section ->
        # Expanded hits collapse when they share a section, so ask for more candidates.
        mode
        |> sql(@pages_sql)
        |> query!(query, limit * 3)
        |> expand_sections()
        |> Enum.take(limit)

      nil ->
        mode |> sql(@hits_sql) |> query!(query, limit) |> Enum.map(&ordinary_hit/1)
    end
  end

  defp query!(sql, query, limit) do
    %{rows: rows, columns: columns} = Repo.query!(sql, [query, @title_weight, limit])
    Enum.map(rows, &(columns |> Enum.zip(&1) |> Map.new()))
  end

  defp sql(mode, select) do
    score = if mode == :bm25, do: @bm25_score, else: @ts_rank_score

    """
    WITH q AS (
      SELECT string_agg(quote_literal(lexeme), ' | ')::tsquery AS query
      FROM unnest(to_tsvector('english', $1::text))
    ), hits AS (
      SELECT c.id, (#{score})::float8 AS score
      FROM platform.doc_chunks c, q
      WHERE c.body_tsv @@ q.query OR c.title_tsv @@ q.query
      ORDER BY score DESC, c.chunk_key
      LIMIT $3
    )
    #{select}
    """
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
    pages =
      chunks
      |> Enum.group_by(&Tree.page_id(&1["node_id"]))
      |> Map.new(fn {page_id, page_chunks} -> {page_id, Tree.build_page(page_chunks)} end)

    sections =
      chunks
      |> Enum.filter(& &1["score"])
      |> Enum.reduce([], fn chunk, sections ->
        add_section(sections, pages[Tree.page_id(chunk["node_id"])], chunk)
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
