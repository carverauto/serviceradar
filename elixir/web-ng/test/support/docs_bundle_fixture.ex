defmodule ServiceRadarWebNG.TestSupport.DocsBundleFixture do
  @moduledoc """
  Builds a docs bundle in the release format (manifest.json + chunks.ndjson),
  as //docs:docs_bundle writes it, from synthetic chunks.
  """

  def chunk(page, anchor, title, heading_path, body, opts) do
    node_id = if anchor == "", do: page, else: "#{page}##{anchor}"

    %{
      "chunk_key" => "#{page}##{anchor}:1",
      "url" => node_id,
      "title" => title,
      "heading_path" => heading_path,
      "body" => body,
      "content_hash" => :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower),
      "node_id" => node_id,
      "parent_id" => Keyword.fetch!(opts, :parent),
      "position" => Keyword.fetch!(opts, :position),
      "sidebar_placements" => Keyword.get(opts, :placements, []),
      "summary" => Keyword.get(opts, :summary)
    }
  end

  def write!(dir, source, chunks) do
    ndjson = Enum.map_join(chunks, "", &(Jason.encode!(&1) <> "\n"))

    manifest = %{
      "source" => source,
      "version" => "1.0.0",
      "commit" => nil,
      "format" => 1,
      "chunk_count" => length(chunks),
      "sha256" => :sha256 |> :crypto.hash(ndjson) |> Base.encode16(case: :lower)
    }

    path = Path.join(dir, "#{source}.tar")

    :ok =
      :erl_tar.create(String.to_charlist(path), [
        {~c"manifest.json", Jason.encode!(manifest)},
        {~c"chunks.ndjson", ndjson}
      ])

    path
  end
end
