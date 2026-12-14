defmodule ServiceRadar.Inventory.DistroSecurity.DebianTracker do
  @moduledoc """
  Reads the Debian Security Tracker export
  (`https://security-tracker.debian.org/tracker/data/json`).

  The export is one JSON object, `source package -> CVE -> releases`. Each
  source package is reduced to its records as soon as its object closes, so the
  file is never held as decoded terms.

  The export has no published schema. A status this module does not know, or a
  resolved entry without a fixed version, fails the whole run: guessing would
  turn into a wrong answer about a host.
  """

  alias ServiceRadar.Inventory.DistroSecurity.Record

  @namespace "debian"
  # The tracker writes the fixed version "0" for a release that never contained
  # the problem.
  @never_affected "0"

  @type result :: %{records: [Record.t()], skipped_without_cve: non_neg_integer()}

  @doc "Reads a downloaded export."
  @spec read_file(Path.t(), String.t()) :: {:ok, result()} | {:error, term()}
  def read_file(path, @namespace), do: path |> File.stream!(65_536) |> read()

  @spec read(Enumerable.t()) :: {:ok, result()} | {:error, term()}
  def read(chunks) do
    chunks
    |> Enum.reduce(nil, &decode_chunk/2)
    |> finish()
  rescue
    # :json raises these for malformed input.
    error in [ErlangError, ArgumentError] -> {:error, {:invalid_json, Exception.message(error)}}
  catch
    {:invalid_export, reason} -> {:error, {:invalid_export, reason}}
  end

  defp decode_chunk(chunk, nil), do: :json.decode_start(chunk, new_level(0), decoders())
  defp decode_chunk(chunk, {:continue, state}), do: :json.decode_continue(chunk, state)

  defp decode_chunk(chunk, {_result, _acc, rest} = done) do
    if String.trim(rest <> chunk) == "", do: done, else: throw({:invalid_export, :trailing_data})
  end

  defp finish(nil), do: {:error, {:invalid_export, :empty}}

  defp finish({:continue, state}), do: finish(:json.decode_continue(:end_of_input, state))

  defp finish({%{records: records} = result, _acc, rest}) do
    cond do
      String.trim(rest) != "" -> {:error, {:invalid_export, :trailing_data}}
      records == [] -> {:error, {:invalid_export, :empty}}
      true -> {:ok, result}
    end
  end

  defp finish(_other), do: {:error, {:invalid_export, :not_an_object}}

  # An object's accumulator is `{depth, value}`. Depth 1 is the export itself,
  # whose members are source packages.
  defp decoders do
    %{
      object_start: fn {depth, _outer} -> new_level(depth + 1) end,
      object_push: &push_member/3,
      object_finish: fn {_depth, value}, outer -> {value, outer} end,
      array_start: fn {depth, _outer} -> {depth + 1, []} end,
      array_push: fn value, {depth, values} -> {depth, [value | values]} end,
      array_finish: fn {_depth, values}, outer -> {Enum.reverse(values), outer} end
    }
  end

  defp new_level(1), do: {1, %{records: [], skipped_without_cve: 0}}
  defp new_level(depth), do: {depth, %{}}

  defp push_member(package_name, cves, {1, result}) when is_map(cves) do
    {with_cve, without_cve} =
      Enum.split_with(cves, fn {id, _cve} -> String.starts_with?(id, "CVE-") end)

    {1,
     %{
       records: package_records(package_name, with_cve) ++ result.records,
       skipped_without_cve: result.skipped_without_cve + length(without_cve)
     }}
  end

  defp push_member(package_name, _other, {1, _result}),
    do: throw({:invalid_export, {:package, package_name}})

  defp push_member(key, value, {depth, members}), do: {depth, Map.put(members, key, value)}

  defp package_records(package_name, cves) do
    cves
    |> Enum.flat_map(fn {cve, details} ->
      for {release, entry} <- releases(package_name, cve, details),
          do: {release, entry(package_name, cve, release, entry)}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {release, entries} ->
      Record.new(@namespace, release, package_name, entries)
    end)
  end

  defp releases(_package_name, _cve, %{"releases" => releases}) when is_map(releases),
    do: releases

  defp releases(package_name, cve, _details),
    do: throw({:invalid_export, {:releases, package_name, cve}})

  defp entry(package_name, cve, release, entry) do
    case entry do
      %{"status" => "resolved", "fixed_version" => @never_affected} ->
        %{cve: cve, status: :not_affected}

      %{"status" => "resolved", "fixed_version" => fixed} when is_binary(fixed) and fixed != "" ->
        rated(%{cve: cve, status: :affected, fixed: fixed}, entry)

      %{"status" => "open"} ->
        rated(%{cve: cve, status: :affected}, entry)

      %{"status" => "undetermined"} ->
        %{cve: cve, status: :under_investigation}

      _unknown ->
        throw({:invalid_export, {:entry, package_name, cve, release}})
    end
  end

  # "not yet assigned" is the absence of a rating. `nodsa_reason` says why
  # Debian plans no separate update for an open problem.
  defp rated(result, entry) do
    result
    |> put_text(:rating, entry["urgency"], ["not yet assigned"])
    |> put_text(:note, entry["nodsa_reason"], [])
  end

  defp put_text(result, key, value, ignored) do
    if is_binary(value) and value != "" and value not in ignored,
      do: Map.put(result, key, value),
      else: result
  end
end
