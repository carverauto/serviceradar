defmodule ServiceRadarWebNGWeb.Plugins.CatalogView do
  @moduledoc """
  The plugin catalog panel as the page renders it, built by `build/1` from the
  release entries in view, the stored packages and the page's load state. The
  catalog template reads nothing else, and "Import All" imports the rows this
  view marks for it.

  A row is identified by plugin id and version when every release is in view,
  and by plugin id, version and release otherwise. A stored package imported
  from the repository takes the row of a release entry with the same identity
  unless that entry is the package's own release entry.
  """

  import ServiceRadarWebNGWeb.Plugins.Components, only: [dom_id_segment: 1, package_status_badge_variant: 1]

  alias ServiceRadarWebNG.Plugins.BulkImport
  alias ServiceRadarWebNG.Plugins.FirstPartyReleaseClient
  alias ServiceRadarWebNG.Plugins.Packages

  @all_releases_tag FirstPartyReleaseClient.admin_all_releases_sentinel()
  @no_repository "No enabled plugin repository. Add one, or enable an existing one, to browse a catalog."

  defmodule Row do
    @moduledoc "One catalog row."
    @enforce_keys [:plugin_id, :name, :version, :release_tag, :status, :status_variant, :package]
    defstruct [
      :plugin_id,
      :name,
      :version,
      :release_tag,
      :status,
      :status_variant,
      :package,
      :updated_at,
      :dom_id,
      importable?: false,
      import_all?: false
    ]
  end

  defstruct rows: [],
            counts: %{importable: 0, imported: 0, total: 0},
            import_all_label: "Import All",
            import_all_enabled?: false,
            import_all_keys: [],
            left_out: [],
            left_out_text: nil,
            repeat_notes: [],
            banner: nil,
            lookup_message: nil,
            empty?: false

  @type stored :: {:ok, %{index: BulkImport.index(), repository: [map()]}} | {:error, String.t()} | nil

  @doc """
  Builds the view. Keys of `input`:

    * `:selection` - `FirstPartyImporter.release_selection/1` of the entries of
      the releases in view
    * `:stored` - `{:ok, %{index: index, repository: packages}}`, where `index`
      is `BulkImport.index/2` of the offered entries, which decides every
      entry's action, and `packages` every package stored from the repository,
      of which a package without a release tag is shown in no view;
      `{:error, message}` when that lookup failed; `nil` before it ran
    * `:release_tag` - the release in view, or the all-releases sentinel
    * `:summary` - `nil`, or the loaded catalog's `:loaded` entry count,
      `:scanned_releases`, `:indexed_releases` and `:index_asset_name`
    * `:repository_selected?`, `:loading?`, `:load_failed?`, `:importing?`
  """
  @spec build(map()) :: %__MODULE__{}
  def build(input) do
    selection = Map.get(input, :selection, %{candidates: [], left_out: [], repeats: []})
    left_out = selection.left_out
    base = %__MODULE__{left_out: left_out, left_out_text: left_out_text(left_out)}

    case Map.get(input, :stored) do
      {:ok, stored} ->
        rows = rows(selection.candidates, stored, input.release_tag)
        counts = counts(rows)
        importing? = Map.get(input, :importing?, false)

        blocked? =
          Map.get(input, :loading?, false) or Map.get(input, :load_failed?, false) or
            not Map.get(input, :repository_selected?, true)

        %{
          base
          | rows: rows,
            counts: counts,
            import_all_label: import_all_label(importing?, counts),
            import_all_enabled?: not importing? and counts.importable > 0,
            import_all_keys: for(row <- rows, row.import_all?, do: {row.plugin_id, row.version, row.release_tag}),
            repeat_notes: repeat_notes(rows, selection),
            banner: banner(input, selection.candidates, rows),
            empty?: rows == [] and not blocked?
        }

      {:error, message} ->
        %{base | lookup_message: message, banner: no_repository_banner(input)}

      nil ->
        %{base | banner: no_repository_banner(input)}
    end
  end

  defp rows(candidates, %{index: index, repository: packages}, release_tag) do
    candidate_rows = Enum.map(candidates, &candidate_row(&1, index))
    package_rows = packages |> Enum.reject(&untagged?/1) |> packages_in_view(release_tag) |> Enum.map(&package_row/1)

    (candidate_rows ++ package_rows)
    |> Enum.group_by(&identity(release_tag, &1))
    |> Enum.map(fn {key, rows} -> %{merge(rows) | dom_id: dom_id(key)} end)
    |> Enum.sort_by(&{&1.name |> to_string() |> String.downcase(), &1.plugin_id, &1.version})
  end

  defp untagged?(package), do: package.source_release_tag in [nil, ""]

  defp packages_in_view(packages, @all_releases_tag), do: packages
  defp packages_in_view(packages, release_tag), do: Enum.filter(packages, &(&1.source_release_tag == release_tag))

  defp candidate_row(entry, index) do
    action = BulkImport.action(index, entry)
    package = BulkImport.imported_package(index, entry)

    %Row{
      plugin_id: entry.plugin_id,
      name: entry.name,
      version: entry.version,
      release_tag: entry.release_tag,
      status: candidate_status(action, package),
      status_variant: status_variant(package),
      package: package,
      updated_at: updated_at(package),
      importable?:
        action not in [:kept_reviewed, :skipped_other_repository] and (is_nil(package) or restorable?(package)),
      import_all?: action == :import
    }
  end

  defp package_row(package) do
    %Row{
      plugin_id: package.plugin_id,
      name: package.name,
      version: package.version,
      release_tag: package.source_release_tag,
      status: package.status,
      status_variant: status_variant(package),
      package: package,
      updated_at: updated_at(package)
    }
  end

  defp identity(@all_releases_tag, row), do: {row.plugin_id, row.version}
  defp identity(_release_tag, row), do: {row.plugin_id, row.version, row.release_tag}

  defp merge([row]), do: row

  defp merge([candidate, package_row]) do
    if candidate.release_tag == package_row.release_tag, do: candidate, else: package_row
  end

  defp dom_id(key) do
    "admin-plugin-catalog-" <> (key |> Tuple.to_list() |> Enum.map_join("-", &dom_id_segment/1)) <> "-updated-at"
  end

  defp candidate_status(:kept_reviewed, _package), do: "kept (reviewed)"
  defp candidate_status(:kept_other_repository, _package), do: "kept (other repository)"
  defp candidate_status(:skipped_other_repository, _package), do: "already stored"
  defp candidate_status(_action, nil), do: "import-ready"
  defp candidate_status(_action, package), do: package.status

  defp status_variant(nil), do: "success"
  defp status_variant(package), do: package_status_badge_variant(package.status)

  defp updated_at(nil), do: nil
  defp updated_at(package), do: package.updated_at || package.inserted_at

  defp restorable?(%{status: :staged} = package), do: Packages.replaced_by_upload?(package)
  defp restorable?(_package), do: false

  defp counts(rows) do
    %{
      importable: Enum.count(rows, & &1.import_all?),
      imported: Enum.count(rows, &(not is_nil(&1.package) and not Packages.replaced_by_upload?(&1.package))),
      total: length(rows)
    }
  end

  defp import_all_label(true, _counts), do: "Importing…"

  defp import_all_label(false, %{importable: 0, imported: imported, total: total}) when imported > 0 and imported < total,
    do: "#{imported} of #{total} imported"

  defp import_all_label(false, %{importable: 0, imported: imported}) when imported > 0, do: "All #{imported} imported"
  defp import_all_label(false, %{importable: 0}), do: "Import All"
  defp import_all_label(false, %{importable: importable}), do: "Import All (#{importable})"

  defp repeat_notes(rows, %{candidates: candidates, repeats: repeats}) do
    published = Enum.group_by(candidates ++ repeats, &{&1.plugin_id, &1.version}, & &1.release_tag)

    Enum.flat_map(rows, fn row ->
      case published |> Map.get({row.plugin_id, row.version}, []) |> Enum.uniq() |> List.delete(row.release_tag) do
        [] -> []
        others -> ["#{row.plugin_id} #{row.version} is also published in #{release_list(others)}"]
      end
    end)
  end

  defp release_list([release_tag]), do: "release #{release_tag}"
  defp release_list(release_tags), do: "releases #{Enum.join(release_tags, ", ")}"

  defp banner(%{repository_selected?: false}, _candidates, _rows), do: @no_repository
  defp banner(%{summary: nil}, _candidates, _rows), do: nil

  defp banner(%{summary: summary}, candidates, rows) do
    cond do
      candidates != [] ->
        "Showing #{length(rows)} first-party plugin entry(s) from #{rows_release_label(rows)}. " <>
          "Loaded #{summary.loaded} entry(s) from #{summary.indexed_releases} indexed release(s)."

      summary.indexed_releases == 0 ->
        "Scanned #{summary.scanned_releases} recent GitHub release(s), but none had #{summary.index_asset_name}. " <>
          "Publish the Wasm plugin import index to a release before importing."

      true ->
        "Scanned #{summary.indexed_releases} indexed release(s), but no import-ready plugin entries were found."
    end
  end

  defp banner(_input, _candidates, _rows), do: nil

  defp no_repository_banner(%{repository_selected?: false}), do: @no_repository
  defp no_repository_banner(_input), do: nil

  defp rows_release_label(rows) do
    case rows |> Enum.map(& &1.release_tag) |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq() do
      [release_tag] -> "release #{release_tag}"
      [_ | _] -> "all releases"
      [] -> "the selected release"
    end
  end

  defp left_out_text([]), do: nil

  defp left_out_text(left_out) do
    "Not offered for import (#{length(left_out)}): " <>
      Enum.map_join(left_out, "; ", &"#{left_out_label(&1)} - #{&1["reason"]}")
  end

  @doc "How a left-out release entry is named: its plugin id and version, or \"unnamed entry\"."
  @spec left_out_label(map()) :: String.t()
  def left_out_label(entry) do
    case Enum.reject([entry["plugin_id"], entry["version"]], &(&1 in [nil, ""])) do
      [] -> "unnamed entry"
      parts -> Enum.join(parts, " ")
    end
  end
end
