defmodule ServiceRadar.DocsBundleFixtures do
  @moduledoc """
  Writes docs bundles in the release format (`manifest.json` + `chunks.ndjson` in a
  tar, the format `//docs:docs_bundle` produces) for docs search tests.

  `page/2` and `section/3` build chunks the way the bundle builder does: a page
  node's `node_id` is its URL and its `parent_id` is empty; a heading node is
  `<url>#<anchor>` under its parent. Segments of one section share the node.
  """

  @doc "A unique source name, so concurrent tests never share bundle rows or locks."
  def unique_source(prefix \\ "test-docs") do
    "#{prefix}-#{System.unique_integer([:positive])}"
  end

  @doc "A page node chunk."
  def page(url, title, opts \\ []) do
    chunk(url, title, [title], Keyword.get(opts, :body, ""),
      node_id: url,
      parent_id: "",
      position: 0,
      segment: Keyword.get(opts, :segment, 1),
      summary: Keyword.get(opts, :summary),
      sidebar_placements: Keyword.get(opts, :placements, [])
    )
  end

  @doc "A heading node chunk under `parent` (a page URL or another heading node)."
  def section(parent, anchor, title, opts \\ []) do
    page_url = parent |> String.split("#", parts: 2) |> hd()

    chunk(page_url, title, Keyword.fetch!(opts, :heading_path), Keyword.get(opts, :body, ""),
      node_id: "#{page_url}##{anchor}",
      parent_id: parent,
      position: Keyword.fetch!(opts, :position),
      segment: Keyword.get(opts, :segment, 1),
      anchor: anchor
    )
  end

  defp chunk(page_url, title, heading_path, body, opts) do
    node_id = Keyword.fetch!(opts, :node_id)
    anchor = Keyword.get(opts, :anchor, "")

    %{
      "chunk_key" => "#{page_url}##{anchor}:#{Keyword.fetch!(opts, :segment)}",
      "url" => node_id,
      "title" => title,
      "heading_path" => heading_path,
      "body" => body,
      "content_hash" =>
        :sha256
        |> :crypto.hash(Jason.encode!([title, heading_path, body]))
        |> Base.encode16(case: :lower),
      "node_id" => node_id,
      "parent_id" => Keyword.fetch!(opts, :parent_id),
      "position" => Keyword.fetch!(opts, :position),
      "sidebar_placements" => Keyword.get(opts, :sidebar_placements, []),
      "summary" => Keyword.get(opts, :summary)
    }
  end

  @doc """
  Writes a bundle tar to `dir` and returns its path. `overrides` replace manifest
  fields after the checksum is computed, to build bundles that must be refused.
  """
  def write_bundle!(dir, source, chunks, opts \\ []) do
    ndjson = Enum.map_join(chunks, "", &(Jason.encode!(&1) <> "\n"))

    manifest =
      Map.merge(
        %{
          "source" => source,
          "version" => Keyword.get(opts, :version, "1.0.0"),
          "commit" => nil,
          "format" => 1,
          "chunk_count" => length(chunks),
          "sha256" => :sha256 |> :crypto.hash(ndjson) |> Base.encode16(case: :lower)
        },
        Keyword.get(opts, :manifest_overrides, %{})
      )

    path = Path.join(dir, Keyword.get(opts, :file, "#{source}.tar"))

    :ok =
      :erl_tar.create(
        String.to_charlist(path),
        [
          {~c"manifest.json", Jason.encode!(manifest)},
          {~c"chunks.ndjson", ndjson}
        ]
      )

    path
  end
end
