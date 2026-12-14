defmodule ServiceRadar.Inventory.DistroSecurity.SofaFeed do
  @moduledoc """
  Reads the SOFA feed of the Mac Admins community
  (`https://sofafeed.macadmins.io/v2/macos_data_feed.json`).

  The feed lists, for every macOS major version, its releases and the CVEs that
  Apple's security notes name for each of them. There is one record per major
  version. A CVE that several releases of a major version name is fixed in the
  last of them: the earlier fix was not complete.

  A background security update has the version of the release it belongs to and a
  letter, such as `26.3.1 (a)`. The version that a Mac reports does not have the
  letter, so such an update counts as that release.
  """

  alias ServiceRadar.Inventory.DistroSecurity.Record
  alias ServiceRadar.Inventory.PackageVersions.Numeric

  @package_name "macos"
  @background_update ~r/ \([a-z]\)\z/

  @type result :: %{records: [Record.t()], skipped_without_cve: non_neg_integer()}

  @spec read_file(Path.t(), String.t()) :: {:ok, result()} | {:error, term()}
  def read_file(path, namespace) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"OSVersions" => [_ | _] = majors}} <- Jason.decode(text) do
      entries = Enum.flat_map(majors, &fixes/1)
      {with_cve, without_cve} = Enum.split_with(entries, &String.starts_with?(&1.cve, "CVE-"))

      {:ok, %{records: records(with_cve, namespace), skipped_without_cve: length(without_cve)}}
    else
      {:error, %Jason.DecodeError{} = error} ->
        {:error, {:invalid_json, Exception.message(error)}}

      {:error, _reason} = error ->
        error

      {:ok, _other} ->
        {:error, {:invalid_export, :os_versions}}
    end
  catch
    {:invalid_export, reason} -> {:error, {:invalid_export, reason}}
  end

  defp fixes(%{"SecurityReleases" => releases}) when is_list(releases) do
    for release <- releases, {version, cves} = release(release), cve <- cves do
      %{cve: cve, version: version}
    end
  end

  defp fixes(_other), do: throw({:invalid_export, :security_releases})

  # A release without security content has an empty object.
  defp release(%{"ProductVersion" => version, "CVEs" => cves})
       when is_binary(version) and is_map(cves) do
    case @background_update |> Regex.replace(version, "") |> Numeric.parse() do
      {:ok, parts} -> {parts, Map.keys(cves)}
      {:error, _reason} -> throw({:invalid_export, {:product_version, version}})
    end
  end

  defp release(_other), do: throw({:invalid_export, :security_release})

  defp records(fixes, namespace) do
    fixes
    |> Enum.group_by(&hd(&1.version))
    |> Enum.map(fn {major, fixes} ->
      entries =
        fixes
        |> Enum.group_by(& &1.cve, & &1.version)
        |> Enum.map(fn {cve, versions} ->
          %{cve: cve, status: :affected, fixed: versions |> Enum.max() |> Enum.join(".")}
        end)

      Record.new(namespace, Integer.to_string(major), @package_name, entries)
    end)
  end
end
