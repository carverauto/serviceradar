defmodule ServiceRadar.Docs.Bundle do
  @moduledoc """
  Reads a docs bundle: a tar holding `manifest.json` and `chunks.ndjson`.

  The bundle is built at release time by `//docs:docs_bundle` (and, for the developer
  portal, by `mix docs.bundle` in carverauto/developer). Reading verifies the
  manifest against the chunks so a truncated or edited file is refused before it can
  replace installed docs.
  """

  @format 1
  @required_chunk_keys ~w(chunk_key url title heading_path body content_hash node_id parent_id position)

  @type manifest :: %{
          source: String.t(),
          version: String.t() | nil,
          commit: String.t() | nil,
          sha256: String.t(),
          chunk_count: non_neg_integer()
        }

  @type chunk :: %{String.t() => term()}

  @spec read(Path.t()) :: {:ok, manifest(), [chunk()]} | {:error, String.t()}
  def read(path) do
    with {:ok, members} <- extract(path),
         {:ok, manifest_json} <- member(members, "manifest.json"),
         {:ok, chunks_ndjson} <- member(members, "chunks.ndjson"),
         {:ok, manifest} <- decode_manifest(manifest_json),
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
      {:ok,
       %{"source" => source, "format" => @format, "sha256" => sha, "chunk_count" => count} = raw}
      when is_binary(source) and source != "" and is_binary(sha) and is_integer(count) and
             count >= 0 ->
        {:ok,
         %{
           source: source,
           version: string_or_nil(raw["version"]),
           commit: string_or_nil(raw["commit"]),
           sha256: String.downcase(sha),
           chunk_count: count
         }}

      {:ok, %{"format" => format}} when format != @format ->
        {:error, "unsupported bundle format #{inspect(format)}"}

      {:ok, _other} ->
        {:error, "manifest.json is missing source, format, sha256 or chunk_count"}

      {:error, error} ->
        {:error, "manifest.json is not JSON: #{Exception.message(error)}"}
    end
  end

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil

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
    cond do
      Enum.any?(chunks, &missing_keys?/1) ->
        {:error, "a chunk is missing one of #{Enum.join(@required_chunk_keys, ", ")}"}

      length(Enum.uniq_by(chunks, & &1["chunk_key"])) != length(chunks) ->
        {:error, "chunk keys are not unique"}

      true ->
        :ok
    end
  end

  defp missing_keys?(chunk), do: Enum.any?(@required_chunk_keys, &(not Map.has_key?(chunk, &1)))
end
