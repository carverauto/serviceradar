defmodule ServiceRadar.Docs.Bundle do
  @moduledoc """
  Reads a docs bundle: a tar holding `manifest.json` and `chunks.ndjson`.

  The bundle is built at release time by `//docs:docs_bundle` (and, for the developer
  portal, by `mix docs.bundle` in carverauto/developer). Reading verifies the
  manifest against the chunks so a truncated or edited file is refused before it can
  replace installed docs.
  """

  @format 1
  @chunk_fields ~w(chunk_key url title heading_path body content_hash node_id parent_id position
                   sidebar_placements summary)

  @type manifest :: %{
          source: String.t(),
          version: String.t() | nil,
          commit: String.t() | nil,
          sha256: String.t(),
          chunk_count: non_neg_integer()
        }

  @type chunk :: %{String.t() => term()}

  @doc """
  Reads and verifies the bundle at `path`.

  An error carries the manifest's source, or `nil` when the bundle does not name one.
  """
  @spec read(Path.t()) ::
          {:ok, manifest(), [chunk()]} | {:error, String.t() | nil, String.t()}
  def read(path) do
    with {:ok, members} <- extract(path),
         {:ok, manifest_json} <- member(members, "manifest.json"),
         {:ok, raw} <- decode_manifest(manifest_json) do
      case verify(raw, members) do
        {:ok, manifest, chunks} -> {:ok, manifest, chunks}
        {:error, reason} -> {:error, raw["source"], reason}
      end
    else
      {:error, reason} -> {:error, nil, reason}
    end
  end

  defp verify(raw, members) do
    with {:ok, manifest} <- verify_manifest(raw),
         {:ok, chunks_ndjson} <- member(members, "chunks.ndjson"),
         :ok <- verify_checksum(manifest, chunks_ndjson),
         {:ok, chunks} <- decode_chunks(chunks_ndjson),
         :ok <- verify_chunks(manifest, chunks) do
      {:ok, manifest, chunks}
    end
  end

  defp extract(path) do
    case :erl_tar.extract(String.to_charlist(path), [:memory]) do
      {:ok, members} -> {:ok, Map.new(members, fn {name, data} -> {to_string(name), data} end)}
      {:error, reason} -> {:error, "unreadable bundle: #{inspect(reason)}"}
    end
  end

  defp member(members, name) do
    case Map.fetch(members, name) do
      {:ok, data} -> {:ok, data}
      :error -> {:error, "bundle has no #{name}"}
    end
  end

  defp decode_manifest(json) do
    case Jason.decode(json) do
      {:ok, %{"source" => source} = raw} when is_binary(source) and source != "" -> {:ok, raw}
      {:ok, _other} -> {:error, "manifest.json has no source"}
      {:error, error} -> {:error, "manifest.json is not JSON: #{Exception.message(error)}"}
    end
  end

  defp verify_manifest(%{
         "source" => source,
         "version" => version,
         "commit" => commit,
         "format" => @format,
         "sha256" => sha256,
         "chunk_count" => count
       })
       when (is_binary(version) or is_nil(version)) and (is_binary(commit) or is_nil(commit)) and
              is_binary(sha256) and
              is_integer(count) and count >= 0 do
    {:ok,
     %{
       source: source,
       version: version,
       commit: commit,
       sha256: String.downcase(sha256),
       chunk_count: count
     }}
  end

  defp verify_manifest(%{"format" => format}) when format != @format,
    do: {:error, "unsupported bundle format #{inspect(format)}"}

  defp verify_manifest(_raw),
    do:
      {:error,
       "manifest.json has a missing or invalid version, commit, format, sha256 or chunk_count"}

  defp verify_checksum(%{sha256: expected}, chunks_ndjson) do
    actual = :sha256 |> :crypto.hash(chunks_ndjson) |> Base.encode16(case: :lower)

    if actual == expected,
      do: :ok,
      else: {:error, "chunks.ndjson does not match the manifest sha256"}
  end

  defp decode_chunks(ndjson) do
    ndjson
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
      case Jason.decode(line) do
        {:ok, %{} = chunk} -> {:cont, {:ok, [chunk | acc]}}
        _other -> {:halt, {:error, "chunks.ndjson has a line that is not a JSON object"}}
      end
    end)
    |> case do
      {:ok, chunks} -> {:ok, Enum.reverse(chunks)}
      error -> error
    end
  end

  defp verify_chunks(%{chunk_count: count}, chunks) when length(chunks) != count,
    do: {:error, "manifest chunk_count #{count} does not match #{length(chunks)} chunks"}

  defp verify_chunks(_manifest, chunks) do
    with :ok <- verify_fields(chunks),
         :ok <- verify_unique_keys(chunks) do
      verify_parents(chunks)
    end
  end

  defp verify_fields(chunks) do
    Enum.find_value(chunks, :ok, fn chunk ->
      case Enum.reject(@chunk_fields, &valid_field?(&1, chunk)) do
        [] ->
          nil

        fields ->
          {:error,
           "chunk #{inspect(chunk["chunk_key"])} has a missing or invalid #{Enum.join(fields, ", ")}"}
      end
    end)
  end

  defp valid_field?("chunk_key", %{"chunk_key" => key}),
    do: is_binary(key) and key =~ ~r/.:[1-9][0-9]*\z/

  defp valid_field?(field, chunk) when field in ~w(url title content_hash node_id),
    do: is_binary(chunk[field]) and chunk[field] != ""

  defp valid_field?("body", %{"body" => body}), do: is_binary(body)
  defp valid_field?("heading_path", %{"heading_path" => path}), do: strings?(path)

  defp valid_field?("parent_id", %{"parent_id" => parent_id}),
    do: is_binary(parent_id) or is_nil(parent_id)

  defp valid_field?("position", %{"position" => position}),
    do: is_integer(position) and position >= 0

  defp valid_field?("sidebar_placements", %{"sidebar_placements" => placements}),
    do: is_list(placements) and Enum.all?(placements, &placement?/1)

  defp valid_field?("summary", %{"summary" => summary}), do: is_binary(summary) or is_nil(summary)

  defp valid_field?("summary", chunk), do: not page?(chunk)
  defp valid_field?(_field, _chunk), do: false

  defp placement?(%{"path" => path, "order" => order}), do: strings?(path) and is_integer(order)
  defp placement?(_placement), do: false

  defp strings?(value), do: is_list(value) and Enum.all?(value, &is_binary/1)

  defp page?(chunk), do: chunk["parent_id"] in [nil, ""]

  defp verify_unique_keys(chunks) do
    if length(Enum.uniq_by(chunks, & &1["chunk_key"])) == length(chunks),
      do: :ok,
      else: {:error, "chunk keys are not unique"}
  end

  defp verify_parents(chunks) do
    positions = Map.new(chunks, &{&1["node_id"], &1["position"]})

    Enum.find_value(chunks, :ok, fn %{"parent_id" => parent_id, "position" => position} = chunk ->
      if not page?(chunk) and
           not (is_map_key(positions, parent_id) and positions[parent_id] < position) do
        {:error, "chunk #{inspect(chunk["chunk_key"])} has no parent node before it"}
      end
    end)
  end
end
