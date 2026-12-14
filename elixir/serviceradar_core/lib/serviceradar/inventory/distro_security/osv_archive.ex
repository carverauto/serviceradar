defmodule ServiceRadar.Inventory.DistroSecurity.OsvArchive do
  @moduledoc """
  Reads the archive of one distribution on osv.dev
  (`https://storage.googleapis.com/osv-vulnerabilities/<ecosystem>/all.zip`),
  which holds one JSON file per advisory.

  The archive is read one advisory at a time, and only the versions are kept:
  Red Hat's archive is 290 MB of JSON.

  An advisory lists every package it updated with the first fixed version, or
  with the last vulnerable version when there is no fix. `Rules.Rpm` describes
  how this is stored and decided. Advisories without a
  CVE are bug fixes or have only an identifier of their own, and withdrawn
  advisories were published by mistake; both are skipped.
  """

  alias ServiceRadar.Inventory.DistroSecurity.Record
  alias ServiceRadar.Inventory.DistroSecurity.Releases
  alias ServiceRadar.Inventory.DistroSecurity.ZipMembers

  # The largest advisory today is 1.2 MB.
  @max_advisory_bytes 64 * 1_048_576
  # Debug symbols are not executed and are rarely installed.
  @debug_package ~r/-debug(?:info|source)(?:-|\z)/
  @cve ~r/\ACVE-\d{4}-\d{4,}\z/

  @type result :: %{records: [Record.t()], skipped_without_cve: non_neg_integer()}

  @doc "Reads the data of `namespace` from a downloaded archive."
  @spec read_file(Path.t(), String.t()) :: {:ok, result()} | {:error, term()}
  def read_file(path, namespace) do
    start = %{ranges: %{}, skipped_without_cve: 0}

    case ZipMembers.reduce(path, @max_advisory_bytes, start, &read_member(&1, &2, &3, namespace)) do
      {:ok, %{ranges: ranges}} when ranges == %{} ->
        {:error, {:invalid_export, :empty}}

      {:ok, result} ->
        {:ok,
         %{
           records: Enum.map(result.ranges, &record(&1, namespace)),
           skipped_without_cve: result.skipped_without_cve
         }}

      {:error, reason} ->
        {:error, {:invalid_export, reason}}
    end
  catch
    {:invalid_export, reason} -> {:error, {:invalid_export, reason}}
  end

  defp read_member(name, content, result, namespace) do
    # The strings that are kept must not keep the whole advisory in memory.
    case Jason.decode(content, strings: :copy) do
      {:ok, %{"id" => _id, "affected" => affected} = advisory} when is_list(affected) ->
        read_advisory(advisory, result, namespace)

      _other ->
        throw({:invalid_export, {:advisory, name}})
    end
  end

  defp read_advisory(%{"withdrawn" => _time}, result, _namespace), do: result

  defp read_advisory(advisory, result, namespace) do
    case cves(advisory) do
      [] ->
        Map.update!(result, :skipped_without_cve, &(&1 + 1))

      cves ->
        ranges =
          for affected <- advisory["affected"],
              {release, minor} <- List.wrap(listed(affected, namespace)),
              {package_name, range} <- ranges(affected, advisory["id"]),
              not Regex.match?(@debug_package, package_name),
              uniq: true,
              do: {{release, package_name}, {cves, range, minor}}

        %{
          result
          | ranges:
              Enum.reduce(ranges, result.ranges, fn {key, range}, ranges ->
                Map.update(ranges, key, [range], &[range | &1])
              end)
        }
    end
  end

  defp cves(advisory) do
    ["aliases", "upstream", "related"]
    |> Enum.flat_map(&Map.get(advisory, &1, []))
    |> Enum.filter(&Regex.match?(@cve, &1))
    |> Enum.uniq()
  end

  defp listed(%{"package" => %{"ecosystem" => ecosystem}}, namespace),
    do: Releases.listed(namespace, ecosystem)

  # SUSE names the source package and lists the packages built from it.
  defp ranges(%{"ecosystem_specific" => %{"binaries" => binaries}}, _id) when is_list(binaries) do
    for versions <- binaries, {name, version} <- versions, do: {name, %{fixed: version}}
  end

  defp ranges(%{"package" => %{"name" => name}, "ranges" => [_ | _] = ranges}, id) do
    Enum.map(ranges, fn %{"events" => events} ->
      {name, range(Enum.flat_map(events, &Map.to_list/1)) || throw(invalid_range(id, name))}
    end)
  end

  defp ranges(_affected, id), do: throw({:invalid_export, {:affected, id}})

  defp range([{"introduced", introduced}]), do: introduced(introduced)

  defp range([{"introduced", introduced}, {"fixed", version}]),
    do: introduced |> introduced() |> Map.put(:fixed, version)

  defp range([{"introduced", introduced}, {"last_affected", version}]),
    do: introduced |> introduced() |> Map.put(:last_affected, version)

  defp range(_events), do: nil

  defp introduced("0"), do: %{}
  defp introduced(version), do: %{introduced: version}

  defp invalid_range(id, name), do: {:invalid_export, {:range, id, name}}

  defp record({{release, package_name}, ranges}, namespace) do
    entries =
      ranges
      |> Enum.flat_map(fn {cves, range, minor} -> Enum.map(cves, &{&1, range, minor}) end)
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {cve, ranges} ->
        %{cve: cve, status: :affected, ranges: merge_minors(ranges)}
      end)

    Record.new(namespace, release, package_name, entries)
  end

  # One build is often published for several minor releases.
  defp merge_minors(ranges) do
    ranges
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 2))
    |> Enum.map(fn {range, minors} ->
      case minors |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort() do
        [] -> range
        minors -> Map.put(range, :minors, minors)
      end
    end)
    |> Enum.sort_by(&{&1[:fixed] || "", &1[:last_affected] || "", &1[:introduced] || ""})
  end
end
