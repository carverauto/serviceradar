defmodule ServiceRadar.Docs.Tree do
  @moduledoc """
  The docs tree: sidebar categories, pages and headings, built from the node fields
  the bundle records on every chunk (`node_id`, `parent_id`, `position`,
  `sidebar_placements`). Nothing here runs a model; clients walk the tree with their
  own.

  A node is a page (`parent_id` empty, `node_id` is the page URL) or a heading
  (`node_id` is `<page url>#<anchor>`). All segments of a section share its node.
  """

  alias ServiceRadar.Repo

  @page_sql """
  SELECT source, chunk_key, node_id, parent_id, position, title, heading_path, url, body, summary
  FROM platform.doc_chunks
  WHERE node_id = $1 OR starts_with(node_id, $1 || '#')
  """

  @source_pages_sql """
  SELECT DISTINCT ON (node_id) node_id, title, url, summary, sidebar_placements,
    EXISTS (
      SELECT 1 FROM platform.doc_chunks child
      WHERE child.source = c.source AND child.parent_id = c.node_id
    ) AS has_children
  FROM platform.doc_chunks c
  WHERE source = $1 AND parent_id = ''
  ORDER BY node_id, chunk_key
  """

  @type node_map :: %{
          node_id: String.t(),
          parent_id: String.t(),
          position: integer(),
          source: String.t(),
          title: String.t(),
          heading_path: [String.t()],
          url: String.t(),
          summary: String.t() | nil,
          text: String.t()
        }

  @type page :: %{nodes: %{String.t() => node_map()}, children: %{String.t() => [String.t()]}}

  @doc "The page URL a node belongs to."
  @spec page_id(String.t()) :: String.t()
  def page_id(node_id), do: node_id |> String.split("#", parts: 2) |> hd()

  @doc "Loads every node of the page that holds `node_id`."
  @spec load_page(String.t()) :: page()
  def load_page(node_id) do
    %{rows: rows, columns: columns} = Repo.query!(@page_sql, [page_id(node_id)])
    rows |> Enum.map(&(columns |> Enum.zip(&1) |> Map.new())) |> build_page()
  end

  @doc "Builds a page from all of its chunk rows, keyed by column name."
  @spec build_page([%{String.t() => term()}]) :: page()
  def build_page(chunks) do
    nodes =
      chunks
      |> Enum.group_by(& &1["node_id"])
      |> Map.new(fn {id, chunks} -> {id, to_node(chunks)} end)

    children =
      nodes
      |> Map.values()
      |> Enum.reject(&(&1.parent_id == ""))
      |> Enum.group_by(& &1.parent_id)
      |> Map.new(fn {parent, kids} ->
        {parent, kids |> Enum.sort_by(& &1.position) |> Enum.map(& &1.node_id)}
      end)

    %{nodes: nodes, children: children}
  end

  defp to_node(chunks) do
    [first | _] = ordered = Enum.sort_by(chunks, &segment_number(&1["chunk_key"]))

    %{
      node_id: first["node_id"],
      parent_id: first["parent_id"],
      position: first["position"],
      source: first["source"],
      title: first["title"],
      heading_path: first["heading_path"],
      url: first["url"],
      summary: Enum.find_value(ordered, & &1["summary"]),
      text: ordered |> Enum.map(& &1["body"]) |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n")
    }
  end

  defp segment_number(chunk_key) do
    chunk_key |> String.split(":") |> List.last() |> Integer.parse() |> elem(0)
  end

  @doc "Whether `node_id` is `ancestor_id` or lies below it in `page`."
  @spec within?(page(), String.t(), String.t()) :: boolean()
  def within?(_page, node_id, node_id), do: true

  def within?(page, node_id, ancestor_id) do
    case page.nodes[node_id] do
      %{parent_id: ""} -> false
      %{parent_id: parent} -> within?(page, parent, ancestor_id)
      nil -> false
    end
  end

  @doc """
  Renders a node and its descendants, in document order, within `cap` characters.

  Returns `{text, truncated?, omitted_node_ids}`. Descendants are introduced by their
  heading. A node that does not fit whole is cut at the cap, and it and every node
  after it are listed as omitted.
  """
  @spec render(page(), String.t(), pos_integer()) :: {String.t(), boolean(), [String.t()]}
  def render(page, node_id, cap) do
    {parts, _used, omitted} =
      page
      |> descendants(node_id, 0)
      |> Enum.reduce({[], 0, []}, fn {node, depth}, {parts, used, omitted} ->
        fit(parts, used, omitted, node, part(node, depth), cap)
      end)

    {parts |> Enum.reverse() |> Enum.join("\n\n"), omitted != [], Enum.reverse(omitted)}
  end

  defp fit(parts, used, [_ | _] = omitted, node, _text, _cap),
    do: {parts, used, [node.node_id | omitted]}

  defp fit(parts, used, [], node, text, cap) do
    separator = if parts == [], do: 0, else: 2
    needed = used + separator + String.length(text)

    cond do
      text == "" ->
        {parts, used, []}

      needed <= cap ->
        {[text | parts], needed, []}

      true ->
        room = cap - used - separator

        if room > 0,
          do: {[String.slice(text, 0, room) | parts], cap, [node.node_id]},
          else: {parts, used, [node.node_id]}
    end
  end

  defp part(node, 0), do: node.text

  defp part(node, _depth) do
    level = node.heading_path |> length() |> min(6)
    heading = String.duplicate("#", level) <> " " <> node.title
    if node.text == "", do: heading, else: heading <> "\n\n" <> node.text
  end

  defp descendants(page, node_id, depth) do
    case page.nodes[node_id] do
      nil ->
        []

      node ->
        kids = Map.get(page.children, node_id, [])
        [{node, depth} | Enum.flat_map(kids, &descendants(page, &1, depth + 1))]
    end
  end

  @doc "The outline of one installed source: sidebar categories and pages, without bodies."
  @spec source_outline(String.t()) :: map()
  def source_outline(source) do
    %{rows: rows, columns: columns} = Repo.query!(@source_pages_sql, [source])
    pages = Enum.map(rows, &(columns |> Enum.zip(&1) |> Map.new()))

    placed =
      for page <- pages, placement <- page["sidebar_placements"] || [] do
        {placement["path"] || [], placement["order"] || 0, page}
      end

    unplaced =
      pages
      |> Enum.filter(&((&1["sidebar_placements"] || []) == []))
      |> Enum.sort_by(& &1["title"])
      |> Enum.map(&page_entry(&1, &1["title"]))

    tree =
      placed
      |> Enum.sort_by(fn {_path, order, _page} -> order end)
      |> Enum.reduce([], fn {path, _order, page}, acc ->
        {categories, label} = split_path(path, page["title"])
        insert(acc, categories, page_entry(page, label))
      end)
      |> finalize()

    %{type: "source", source: source, children: tree ++ unplaced}
  end

  defp split_path([], title), do: {[], title}
  defp split_path(path, _title), do: {Enum.drop(path, -1), List.last(path)}

  defp page_entry(page, label) do
    %{
      type: "page",
      node_id: page["node_id"],
      title: page["title"],
      label: label,
      url: page["url"],
      summary: page["summary"],
      has_children: page["has_children"]
    }
  end

  # Children accumulate in reverse while building and are put in order by finalize/1.
  defp insert(entries, [], entry), do: [entry | entries]

  defp insert(entries, [category | rest], entry) do
    case Enum.find_index(entries, &match?(%{type: "category", label: ^category}, &1)) do
      nil ->
        [%{type: "category", label: category, children: insert([], rest, entry)} | entries]

      index ->
        List.update_at(entries, index, &%{&1 | children: insert(&1.children, rest, entry)})
    end
  end

  # A category whose sidebar entry links a doc records that doc as a placement named
  # after the category; it becomes the category's own page instead of a sibling.
  defp finalize(entries) do
    entries = Enum.reverse(entries)

    category_labels =
      for %{type: "category", label: label} <- entries, into: MapSet.new(), do: label

    {index_pages, entries} =
      Enum.split_with(entries, &(&1.type == "page" and MapSet.member?(category_labels, &1.label)))

    index_pages = Map.new(index_pages, &{&1.label, &1})

    Enum.map(entries, fn
      %{type: "category"} = category ->
        category
        |> Map.put(:children, finalize(category.children))
        |> Map.merge(index_page_fields(index_pages[category.label]))

      page ->
        page
    end)
  end

  defp index_page_fields(nil), do: %{}
  defp index_page_fields(page), do: Map.take(page, [:node_id, :title, :url, :summary])

  @doc "The outline below one page or heading node, without bodies."
  @spec node_outline(String.t()) :: {:ok, map()} | {:error, :not_found}
  def node_outline(node_id) do
    page = load_page(node_id)

    case page.nodes[node_id] do
      nil -> {:error, :not_found}
      _node -> {:ok, outline_node(page, node_id)}
    end
  end

  defp outline_node(page, node_id) do
    node = page.nodes[node_id]

    %{
      type: if(node.parent_id == "", do: "page", else: "section"),
      node_id: node.node_id,
      source: node.source,
      title: node.title,
      url: node.url,
      summary: node.summary,
      children: page.children |> Map.get(node_id, []) |> Enum.map(&outline_node(page, &1))
    }
  end
end
