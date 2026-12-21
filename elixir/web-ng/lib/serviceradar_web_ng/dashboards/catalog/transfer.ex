defmodule ServiceRadarWebNG.Dashboards.Catalog.Transfer do
  @moduledoc """
  Folder subtree export and import (dashboard-catalog spec, "Folder trees
  import and export").

  The document nests folders; each carries its name, slug, visibility,
  variables, the definitions (`DefinitionSerializer` format) of the authored
  dashboards filed in it, and its child folders. Sibling order is array order:

      %{"format" => "serviceradar.dashboard-catalog", "version" => 1,
        "folders" => [%{"slug" => "west", "name" => "Region West",
                        "variables" => %{"region" => "west"},
                        "dashboards" => [definition], "folders" => [...]}]}

  Export includes only what the exporting user may see: folders they may list
  (and nothing under a folder they may not) and dashboards they may open, so a
  private dashboard of another user is never exported. Package instances are
  not exported; they are signed artifacts published separately. A source
  query also caches what its last run returned (rows, sample values, paths
  into returned objects). Export and import keep only the keys that define the
  query, its fields (name and type) and its outputs, so query results never
  travel, including under keys added later. Panel layouts are kept exactly as
  stored, including missing, partial, overlapping or off-grid ones. A panel
  built from a source query carries that link as `source_query_id` only when
  its dashboard holds a usable source query (`Definition.stored_source?/1`)
  with that id, and import refuses a link naming anything else; source queries
  the editor would discard are dropped. No other panel metadata travels.

  Import is create-only and idempotent. A folder is matched by slug under its
  parent and a dashboard by its definition slug; anything that already exists
  is kept exactly as found (and descended into, for folders), so re-importing a
  document changes nothing. The whole document is validated before the first
  write, and the writes run in one transaction, so a failure leaves the
  destination unchanged. Each dashboard's reference is allocated up front,
  unused by stored dashboards and by the rest of the document. Losing a
  creation race to a concurrent import rolls the whole import back and runs it
  again, a few times at most; the rerun finds and keeps the winner.

  Dashboard slugs are unique across the deployment, so a document may not
  carry one twice. Export gives a dashboard without a slug one derived from
  its title and reference, never one a dashboard in the export already uses.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Dashboards.Folder
  alias ServiceRadar.Dashboards.FolderTree
  alias ServiceRadar.Dashboards.FolderVariables
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Dashboards.Catalog
  alias ServiceRadarWebNG.Dashboards.Catalog.Folders
  alias ServiceRadarWebNG.Dashboards.Definition
  alias ServiceRadarWebNG.Dashboards.DefinitionSerializer
  alias ServiceRadarWebNG.Dashboards.SystemReports

  require Ash.Query

  @format "serviceradar.dashboard-catalog"
  @version 1
  @max_bytes 8 * 1024 * 1024
  @source_query_keys ~w(id name srql_query compatible_visuals fields outputs)
  @source_field_keys ~w(id name type aggregate_compatible compatible_aggregations)
  @source_output_keys ~w(id visual_type intent label description summary default_binding)
  @slug_pattern ~r/^[a-z0-9]+(?:-[a-z0-9]+)*$/
  @max_name_length 200
  @max_slug_length 120
  @import_attempts 3

  def max_bytes, do: @max_bytes

  @doc "Exports the subtree rooted at `folder_id` as seen by `scope`."
  @spec export(term(), String.t()) :: {:ok, map()} | {:error, term()}
  def export(scope, folder_id) do
    with {:ok, %Folder{id: root_id}} <- Catalog.fetch_folder(scope, folder_id) do
      nodes = FolderTree.subtree(root_id)
      visible = visible_ids(scope, Enum.map(nodes, & &1.id))
      nodes = reachable(nodes, root_id, visible)
      dashboards = dashboards_by_folder(scope, Enum.map(nodes, & &1.id))
      children = Enum.group_by(nodes, & &1.parent_id)
      [root] = Enum.filter(nodes, &(&1.id == root_id))

      {:ok, %{"format" => @format, "version" => @version, "folders" => [export_node(root, children, dashboards)]}}
    end
  end

  @doc """
  Exports the subtree as the exact JSON bytes a download carries, with the
  root folder's slug for the file name. A document larger than an import
  accepts (`max_bytes/0`) is refused with `{:error, :too_large}`, so every
  export can be imported again.
  """
  @spec export_file(term(), String.t()) :: {:ok, String.t(), binary()} | {:error, term()}
  def export_file(scope, folder_id) do
    with {:ok, %{"folders" => [root]} = document} <- export(scope, folder_id) do
      body = Jason.encode!(document, pretty: true)
      if byte_size(body) <= @max_bytes, do: {:ok, root["slug"], body}, else: {:error, :too_large}
    end
  end

  @doc "The catalog document size limit shared by import and export, for messages."
  def max_bytes_label, do: "#{div(@max_bytes, 1024 * 1024)} MiB"

  @doc """
  Imports a document under `parent_id` (nil: the root).

  Returns counts of created and kept folders and dashboards.
  """
  @spec import(term(), String.t() | nil, binary()) :: {:ok, map()} | {:error, String.t()}
  def import(scope, parent_id, body) when is_binary(body) do
    with :ok <- check_size(body),
         {:ok, decoded} <- decode(body),
         {:ok, folders} <- validate_document(decoded),
         :ok <- check_unique_dashboard_slugs(folders) do
      run_import(scope, parent_id, folders, 1)
    end
  end

  defp run_import(scope, parent_id, folders, attempt) do
    counts = %{folders_created: 0, folders_kept: 0, dashboards_created: 0, dashboards_kept: 0}

    result =
      Repo.transaction(fn ->
        with {:ok, refs} <- dashboard_refs(folders),
             {:ok, counts} <- import_folders(scope, parent_id, folders, refs, counts) do
          counts
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, counts} ->
        {:ok, counts}

      {:error, reason} ->
        if attempt < @import_attempts and lost_race?(reason),
          do: run_import(scope, parent_id, folders, attempt + 1),
          else: {:error, format_error(reason)}
    end
  end

  defp dashboard_refs(folders) do
    slugs = all_dashboard_slugs(folders)

    with {:ok, refs} <- SystemReports.allocate_dashboard_refs(length(slugs)) do
      {:ok, slugs |> Enum.zip(refs) |> Map.new()}
    end
  end

  defp lost_race?({_slug, :retry_transaction}), do: true

  defp lost_race?({_slug, %Ash.Error.Invalid{errors: errors}}),
    do: Enum.any?(errors, &match?(%{message: "has already been taken"}, &1))

  defp lost_race?(_reason), do: false

  # --- export ------------------------------------------------------------------

  defp reachable(nodes, root_id, visible) do
    nodes
    |> Enum.reduce({MapSet.new(), []}, fn node, {kept_ids, kept} ->
      parent_kept? = node.id == root_id or MapSet.member?(kept_ids, node.parent_id)

      if parent_kept? and MapSet.member?(visible, node.id),
        do: {MapSet.put(kept_ids, node.id), [node | kept]},
        else: {kept_ids, kept}
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp export_node(node, children, dashboards) do
    %{
      "slug" => node.slug,
      "name" => node.name,
      "visibility" => node.visibility,
      "variables" => node.variables,
      "dashboards" => Map.get(dashboards, node.id, []),
      "folders" => children |> Map.get(node.id, []) |> Enum.map(&export_node(&1, children, dashboards))
    }
  end

  defp dashboards_by_folder(_scope, []), do: %{}

  defp dashboards_by_folder(scope, folder_ids) do
    AuthoredDashboard
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(folder_id in ^folder_ids and status in [:draft, :active])
    |> Ash.Query.load(:panels)
    |> Ash.Query.sort(title: :asc)
    |> Ash.read!(scope: scope)
    |> Enum.filter(&(&1.panels != []))
    |> with_export_slugs()
    |> Enum.group_by(fn {dashboard, _slug} -> dashboard.folder_id end, &export_definition/1)
  end

  # The definition format requires a slug. A dashboard without one gets a stable
  # derived slug, so exporting it twice yields the same document; explicit slugs
  # are reserved first so a derived one never takes a slug the export uses.
  defp with_export_slugs(dashboards) do
    reserved = dashboards |> Enum.map(& &1.slug) |> Enum.reject(&is_nil/1) |> MapSet.new()

    {derived, _taken} =
      dashboards
      |> Enum.filter(&is_nil(&1.slug))
      |> Enum.sort_by(&{&1.dashboard_ref, &1.id})
      |> Enum.map_reduce(reserved, fn dashboard, taken ->
        slug = free_slug(derived_slug(dashboard), taken, 1)
        {{dashboard.id, slug}, MapSet.put(taken, slug)}
      end)

    derived = Map.new(derived)
    Enum.map(dashboards, &{&1, &1.slug || Map.fetch!(derived, &1.id)})
  end

  defp free_slug(base, taken, n) do
    candidate = if n == 1, do: base, else: "#{base}-#{n}"
    if MapSet.member?(taken, candidate), do: free_slug(base, taken, n + 1), else: candidate
  end

  defp export_definition({dashboard, slug}) do
    dashboard
    |> DefinitionSerializer.serialize(source_links: true)
    |> Map.update!("metadata", &without_query_results/1)
    |> Map.put("slug", slug)
    |> Map.put("folder_template", dashboard.folder_template)
  end

  defp without_query_results(%{"source_queries" => sources} = metadata) when is_list(sources) do
    usable =
      sources
      |> Enum.filter(&Definition.stored_source?/1)
      |> Enum.uniq_by(& &1["id"])
      |> Enum.map(&query_definition/1)

    Map.put(metadata, "source_queries", usable)
  end

  defp without_query_results(metadata), do: metadata

  defp query_definition(source) do
    source
    |> Map.take(@source_query_keys)
    |> keep_maps("fields", @source_field_keys)
    |> keep_maps("outputs", @source_output_keys)
  end

  defp keep_maps(source, key, allowed) do
    case Map.fetch(source, key) do
      {:ok, entries} when is_list(entries) ->
        Map.put(source, key, for(entry when is_map(entry) <- entries, do: Map.take(entry, allowed)))

      {:ok, _not_a_list} ->
        Map.put(source, key, [])

      :error ->
        source
    end
  end

  defp derived_slug(dashboard) do
    base = Folder.slugify(dashboard.title || "dashboard")
    base = if Regex.match?(~r/^[a-z]/, base), do: base, else: "dashboard-" <> base
    "#{base}-#{dashboard.dashboard_ref}"
  end

  defp visible_ids(scope, ids) do
    Folder
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id])
    |> Ash.read!(scope: scope)
    |> MapSet.new(& &1.id)
  end

  # --- validation --------------------------------------------------------------

  defp check_size(body) when byte_size(body) <= @max_bytes, do: :ok
  defp check_size(_body), do: {:error, "catalog document is larger than #{max_bytes_label()}"}

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, error} -> {:error, "invalid JSON (#{Exception.message(error)})"}
    end
  end

  defp validate_document(%{"format" => @format, "version" => @version, "folders" => folders}) when is_list(folders) do
    validate_folders(folders, "folders")
  end

  defp validate_document(%{"format" => @format, "version" => version}),
    do: {:error, "unsupported catalog version #{inspect(version)}; this build understands #{@version}"}

  defp validate_document(_decoded), do: {:error, "not a dashboard catalog document (format #{inspect(@format)})"}

  defp validate_folders(folders, path) do
    folders
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {folder, index}, {:ok, acc} ->
      case validate_folder(folder, "#{path}[#{index}]") do
        {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, validated} -> check_unique_slugs(Enum.reverse(validated), path)
      error -> error
    end
  end

  defp validate_folder(%{"name" => name, "slug" => slug} = folder, path) when is_binary(name) and is_binary(slug) do
    name = String.trim(name)

    with :ok <- check(name != "", "#{path}: name must not be empty"),
         :ok <- check(String.length(name) <= @max_name_length, "#{path}: name is longer than #{@max_name_length}"),
         :ok <- check(Regex.match?(@slug_pattern, slug), "#{path}: invalid slug #{inspect(slug)}"),
         :ok <- check(byte_size(slug) <= @max_slug_length, "#{path}: slug is longer than #{@max_slug_length}"),
         {:ok, visibility} <- validate_visibility(Map.get(folder, "visibility", "shared"), path),
         {:ok, variables} <- validate_variables(Map.get(folder, "variables", %{}), path),
         {:ok, dashboards} <- validate_dashboards(Map.get(folder, "dashboards", []), "#{path}.dashboards"),
         {:ok, children} <- validate_child_folders(Map.get(folder, "folders", []), "#{path}.folders") do
      {:ok,
       %{
         name: name,
         slug: slug,
         visibility: visibility,
         variables: variables,
         dashboards: dashboards,
         folders: children
       }}
    end
  end

  defp validate_folder(_folder, path), do: {:error, "#{path}: a folder needs a \"name\" and a \"slug\""}

  defp validate_child_folders(folders, path) when is_list(folders), do: validate_folders(folders, path)
  defp validate_child_folders(_folders, path), do: {:error, "#{path}: must be a list"}

  defp validate_visibility(visibility, _path) when visibility in ~w(private shared public),
    do: {:ok, String.to_existing_atom(visibility)}

  defp validate_visibility(visibility, path),
    do: {:error, "#{path}.visibility: #{inspect(visibility)} is not private, shared or public"}

  defp validate_variables(variables, path) when is_map(variables) do
    case Enum.find(variables, fn {name, value} -> FolderVariables.normalize(%{name => value}) == %{} end) do
      nil -> {:ok, FolderVariables.normalize(variables)}
      {name, _value} -> {:error, "#{path}.variables: #{inspect(name)} needs a valid name and a scalar value"}
    end
  end

  defp validate_variables(_variables, path), do: {:error, "#{path}: variables must be an object"}

  defp validate_dashboards(dashboards, path) when is_list(dashboards) do
    dashboards
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {raw, index}, {:ok, acc} ->
      item_path = "#{path}[#{index}]"

      with {:ok, spec} <- Definition.validate(raw, item_path, catalog: true),
           {:ok, template?} <- validate_template_flag(Map.get(raw, "folder_template", false), item_path) do
        {:cont, {:ok, [{%{spec | metadata: without_query_results(spec.metadata)}, template?} | acc]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, specs} -> {:ok, Enum.reverse(specs)}
      error -> error
    end
  end

  defp validate_dashboards(_dashboards, path), do: {:error, "#{path}: must be a list"}

  defp validate_template_flag(flag, _path) when is_boolean(flag), do: {:ok, flag}
  defp validate_template_flag(_flag, path), do: {:error, "#{path}.folder_template: must be true or false"}

  defp check_unique_slugs(folders, path) do
    duplicates = folders |> Enum.frequencies_by(& &1.slug) |> Enum.filter(fn {_slug, n} -> n > 1 end)

    case duplicates do
      [] -> {:ok, folders}
      [{slug, _} | _] -> {:error, "#{path}: slug #{inspect(slug)} appears more than once"}
    end
  end

  defp check_unique_dashboard_slugs(folders) do
    folders
    |> all_dashboard_slugs()
    |> Enum.frequencies()
    |> Enum.find(fn {_slug, n} -> n > 1 end)
    |> case do
      nil -> :ok
      {slug, _n} -> {:error, "dashboard slug #{inspect(slug)} appears more than once in the document"}
    end
  end

  defp all_dashboard_slugs(folders) do
    Enum.flat_map(folders, fn folder ->
      Enum.map(folder.dashboards, fn {spec, _template?} -> spec.slug end) ++ all_dashboard_slugs(folder.folders)
    end)
  end

  defp check(true, _message), do: :ok
  defp check(false, message), do: {:error, message}

  # --- import ------------------------------------------------------------------

  defp import_folders(scope, parent_id, folders, refs, counts) do
    existing = existing_children(parent_id)

    Enum.reduce_while(folders, {:ok, counts}, fn folder, {:ok, counts} ->
      case ensure_folder(scope, parent_id, folder, existing, counts) do
        {:ok, folder_id, counts} ->
          with {:ok, counts} <- import_dashboards(scope, folder_id, folder.dashboards, refs, counts),
               {:ok, counts} <- import_folders(scope, folder_id, folder.folders, refs, counts) do
            {:cont, {:ok, counts}}
          else
            error -> {:halt, error}
          end

        error ->
          {:halt, error}
      end
    end)
  end

  defp ensure_folder(scope, parent_id, folder, existing, counts) do
    case Map.fetch(existing, folder.slug) do
      {:ok, id} ->
        {:ok, id, Map.update!(counts, :folders_kept, &(&1 + 1))}

      :error ->
        attrs = %{name: folder.name, slug: folder.slug, visibility: folder.visibility, variables: folder.variables}

        case Folders.create(scope, parent_id, attrs) do
          {:ok, created} -> {:ok, created.id, Map.update!(counts, :folders_created, &(&1 + 1))}
          {:error, reason} -> {:error, {folder.slug, reason}}
        end
    end
  end

  defp import_dashboards(scope, folder_id, dashboards, refs, counts) do
    Enum.reduce_while(dashboards, {:ok, counts}, fn {spec, template?}, {:ok, counts} ->
      overrides = %{
        folder_id: folder_id,
        folder_template: template?,
        visibility: :shared,
        dashboard_ref: Map.fetch!(refs, spec.slug)
      }

      case SystemReports.ensure_definition(spec, %{source_type: :upload}, [scope: scope], overrides) do
        {:ok, _dashboard, :kept} -> {:cont, {:ok, Map.update!(counts, :dashboards_kept, &(&1 + 1))}}
        {:ok, _dashboard, :created} -> {:cont, {:ok, Map.update!(counts, :dashboards_created, &(&1 + 1))}}
        {:error, reason} -> {:halt, {:error, {spec.slug, reason}}}
      end
    end)
  end

  # Existing children are matched as the system actor: a folder the importer
  # cannot see still owns its slug, and must be kept rather than duplicated.
  defp existing_children(parent_id) do
    Folder
    |> Ash.Query.for_read(:read)
    |> then(fn query ->
      if parent_id,
        do: Ash.Query.filter(query, parent_id == ^parent_id),
        else: Ash.Query.filter(query, is_nil(parent_id))
    end)
    |> Ash.Query.select([:id, :slug])
    |> Ash.read!(actor: SystemActor.system(:dashboard_catalog_import))
    |> Map.new(&{&1.slug, &1.id})
  end

  defp format_error({slug, %{__exception__: true} = error}), do: "#{slug}: #{Exception.message(error)}"
  defp format_error({slug, reason}), do: "#{slug}: #{inspect(reason)}"
  defp format_error(:rollback), do: "the import was rolled back; nothing was imported"
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
