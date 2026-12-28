defmodule ServiceRadarWebNGWeb.DashboardHubLive.Items do
  @moduledoc """
  Loads what the dashboard hub shows for one request and shapes it into cards.

  A request is either one catalog level (`folder_id`, nil for the root) or a
  search; see `ServiceRadarWebNG.Dashboards.Catalog`. Favorites, the default
  dashboard and the bundled-package notice are root-level extras.
  """

  use ServiceRadarWebNGWeb, :verified_routes

  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Dashboards.DashboardInstance
  alias ServiceRadar.Identity.Homepage
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Catalog
  alias ServiceRadarWebNGWeb.SRQL.Builder, as: SRQLBuilder

  require Ash.Query

  @system_default_slug "service-availability-noc"

  def system_default_slug, do: @system_default_slug

  @doc "Loads a catalog level or search results for the hub."
  @spec load(term(), map()) :: {:ok, map()} | {:error, term()}
  def load(scope, %{filters: [_ | _] = filters, page: page}) do
    %{context: context, result: result} =
      Catalog.parallel(
        context: fn -> preference_context(scope) end,
        result: fn -> Catalog.search(scope, filters, page) end
      )

    {:ok,
     %{
       mode: :search,
       folders: Enum.map(result.folders.entries, &folder_item(&1, nil, Map.get(result.paths, &1.parent_id, []))),
       authored:
         Enum.map(result.authored.entries, &authored_item(&1, context, path: Map.get(result.paths, &1.folder_id, []))),
       packages:
         Enum.map(result.packages.entries, &package_item(&1, context, path: Map.get(result.paths, &1.folder_id, []))),
       more?: result.more?
     }}
  end

  def load(scope, %{folder_id: folder_id, page: page}) do
    if is_nil(folder_id) or uuid?(folder_id) do
      load_level(scope, folder_id, page)
    else
      {:error, :not_found}
    end
  end

  defp load_level(scope, folder_id, page) do
    root? = is_nil(folder_id)
    default_target = default_target(scope)

    level_task = Catalog.async_safe(fn -> Catalog.level(scope, folder_id, page: page) end)

    sibling_tasks =
      scope
      |> level_sibling_entries(root?, default_target)
      |> Enum.map(fn {key, fun} -> {key, Catalog.async_safe(fun)} end)

    sibling_task_list = Enum.map(sibling_tasks, fn {_k, task} -> task end)

    level_result =
      try do
        Catalog.unwrap_outcome!(Task.await(level_task, :infinity))
      catch
        kind, reason ->
          Catalog.shutdown_tasks(sibling_task_list)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    case level_result do
      {:ok, level} ->
        siblings = Catalog.await_named(sibling_tasks)
        {:ok, build_level_view(scope, folder_id, page, root?, default_target, level, siblings)}

      {:error, _reason} = error ->
        Catalog.shutdown_tasks(sibling_task_list)
        error
    end
  end

  defp level_sibling_entries(scope, root?, default_target) do
    base = [favorite_keys: fn -> favorite_keys(scope) end]

    if root? do
      defaults = [
        configured_default: fn -> configured_default_instance(scope) end,
        system_default: fn -> load_target_raw(scope, {:package, @system_default_slug}) end
      ]

      personal =
        if default_target && default_target != {:package, @system_default_slug} do
          [personal_default: fn -> load_target_raw(scope, default_target) end]
        else
          []
        end

      base ++ defaults ++ personal
    else
      base
    end
  end

  defp build_level_view(scope, folder_id, page, root?, default_target, level, siblings) do
    context = %{favorites: siblings.favorite_keys, default_target: default_target}

    wave2_tasks =
      editable_tasks(scope, level.folders.entries, level.authored.entries, level.packages.entries) ++
        if(root? and MapSet.size(context.favorites) > 0,
          do: [favorites: fn -> favorites(scope, context, page) end],
          else: []
        )

    wave2 = Catalog.parallel(wave2_tasks)

    editable = %{
      folder: Map.get(wave2, :editable_folder, MapSet.new()),
      authored: Map.get(wave2, :editable_authored, MapSet.new()),
      package: Map.get(wave2, :editable_package, MapSet.new())
    }

    favorites = Map.get(wave2, :favorites, %{items: [], more?: false})

    default_item =
      if root? do
        resolve_default_item(
          context,
          Map.get(siblings, :personal_default),
          siblings.configured_default,
          siblings.system_default
        )
      end

    %{
      mode: :level,
      folder: level.folder,
      breadcrumbs: level.breadcrumbs,
      folders: Enum.map(level.folders.entries, &folder_item(&1, editable, [])),
      authored: Enum.map(level.authored.entries, &authored_item(&1, context, editable: editable)),
      packages: Enum.map(level.packages.entries, &package_item(&1, context, editable: editable)),
      templates: Enum.map(level.templates.entries, &authored_item(&1, context, at_folder: folder_id)),
      more?:
        level.folders.more? or level.authored.more? or level.packages.more? or level.templates.more? or
          favorites.more?,
      favorites: favorites.items,
      default_item: default_item,
      system_default_missing?: root? and siblings.system_default == :error
    }
  end

  defp uuid?(folder_id) when is_binary(folder_id), do: match?({:ok, _}, Ecto.UUID.cast(folder_id))
  defp uuid?(_folder_id), do: false

  @doc """
  The catalog search constraints an `in:dashboards` SRQL query names: one
  `{field, value}` per `title:`, `description:`, `slug:`, `type:` or `status:`
  token, and `{:text, value}` for a bare word. Control tokens are ignored.
  """
  @spec search_filters(String.t() | nil) :: [{atom(), String.t()}]
  def search_filters(query) when is_binary(query) do
    query
    |> String.trim()
    |> SRQLBuilder.tokenize()
    |> Enum.reject(&control_token?/1)
    |> Enum.flat_map(&search_filter/1)
  end

  def search_filters(_query), do: []

  defp control_token?(token) do
    Enum.any?(~w(in: limit: sort: time: stats: rollup_stats: group_by:), &String.starts_with?(token, &1))
  end

  defp search_filter("title:" <> value), do: clean_filter(:title, value)
  defp search_filter("description:" <> value), do: clean_filter(:description, value)
  defp search_filter("slug:" <> value), do: clean_filter(:slug, value)
  defp search_filter("type:" <> value), do: clean_filter(:type, value)
  defp search_filter("status:" <> value), do: clean_filter(:status, value)
  defp search_filter(value), do: clean_filter(:text, value)

  defp clean_filter(field, value) do
    case value |> String.trim("\"") |> String.trim("'") |> String.trim("%") |> String.trim() do
      "" -> []
      cleaned -> [{field, cleaned}]
    end
  end

  defp editable_tasks(scope, folders, authored, packages) do
    for {key, kind, entries} <- [
          {:editable_folder, :folder, folders},
          {:editable_authored, :authored, authored},
          {:editable_package, :package, packages}
        ],
        entries != [] do
      {key, fn -> Catalog.editable_ids(scope, kind, entries) end}
    end
  end

  defp editable?(nil, _kind, _id), do: false
  defp editable?(editable, kind, id), do: MapSet.member?(Map.fetch!(editable, kind), id)

  defp preference_context(scope) do
    %{favorites: favorite_keys(scope), default_target: default_target(scope)}
  end

  @doc "The user's favorites as `{type, id}`, where a package's id is its route slug."
  @spec favorite_keys(term()) :: MapSet.t({:authored | :package, String.t()})
  def favorite_keys(scope) do
    for %{favorite: true} = preference <- Dashboards.list_dashboard_preferences(scope), into: MapSet.new() do
      {preference.target_type, preference.target_id}
    end
  end

  # The user's own homepage, when it is a dashboard, is "the default" here
  # (add-configurable-default-homepage, D6).
  defp default_target(%{user: user}) do
    case Homepage.stored(Map.get(user || %{}, :homepage)) do
      %{"kind" => "dashboard", "target_type" => "authored", "target_id" => id} -> {:authored, id}
      %{"kind" => "dashboard", "target_type" => "package", "target_id" => slug} -> {:package, slug}
      _other -> nil
    end
  end

  defp default_target(_scope), do: nil

  defp favorites(scope, context, page) do
    result = favorites_page(scope, context.favorites, page)

    %{
      items:
        Enum.map(result.authored.entries, &authored_item(&1, context)) ++
          Enum.map(result.packages.entries, &package_item(&1, context)),
      more?: result.authored.more? or result.packages.more?
    }
  end

  @doc "One page of the dashboards behind `favorite_keys/1` that the user can still open."
  def favorites_page(scope, favorite_keys, page) do
    authored_ids = for {:authored, id} <- favorite_keys, match?({:ok, _}, Ecto.UUID.cast(id)), do: id
    slugs = for {:package, slug} <- favorite_keys, do: slug
    Catalog.favorites(scope, authored_ids, slugs, page)
  end

  defp resolve_default_item(context, personal_result, configured_instance, system_result) do
    personal =
      case context.default_target do
        nil -> nil
        {:package, @system_default_slug} -> format_target_item(system_result, context)
        _other -> format_target_item(personal_result, context)
      end

    personal ||
      (configured_instance && package_item(configured_instance, context)) ||
      format_target_item(system_result, context)
  end

  defp configured_default_instance(scope) do
    configured =
      DashboardInstance
      |> Ash.Query.for_read(:enabled)
      |> Ash.Query.filter(is_default == true)
      |> Ash.Query.load(:dashboard_package)
      |> Ash.Query.sort(name: :asc, id: :asc)
      |> Ash.Query.limit(1)

    case read_list(scope, configured) do
      [instance] -> instance
      [] -> nil
    end
  end

  defp load_target_raw(scope, target) do
    Homepage.load_target(homepage(target), scope: scope)
  end

  defp format_target_item({:ok, {:authored, dashboard}}, context), do: authored_item(dashboard, context)
  defp format_target_item({:ok, {:package, instance}}, context), do: package_item(instance, context)
  defp format_target_item(_other, _context), do: nil

  defp homepage({type, id}) do
    %{"kind" => "dashboard", "target_type" => Atom.to_string(type), "target_id" => id}
  end

  defp read_list(scope, query) do
    case Ash.read(query, scope: scope) do
      {:ok, records} -> records
      {:error, %Ash.Error.Forbidden{}} -> []
      {:error, error} -> raise error
    end
  end

  defp folder_item(folder, editable, path) do
    %{
      type: "folder",
      id: folder.id,
      editable?: editable?(editable, :folder, folder.id),
      title: folder.name,
      visibility: folder.visibility,
      variables: folder.variables || %{},
      href: ~p"/dashboards?#{%{folder: folder.id}}",
      path: path
    }
  end

  defp authored_item(%AuthoredDashboard{} = dashboard, context, opts \\ []) do
    %{
      type: "authored",
      id: dashboard.id,
      title: dashboard.title,
      description: dashboard.description || "SRQL dashboard",
      href: authored_href(dashboard, Keyword.get(opts, :at_folder)),
      kind_label: authored_kind(dashboard),
      report?: system_report?(dashboard),
      template?: dashboard.folder_template,
      editable?: editable?(Keyword.get(opts, :editable), :authored, dashboard.id),
      favorite?: MapSet.member?(context.favorites, {:authored, dashboard.id}),
      default?: context.default_target == {:authored, to_string(dashboard.id)},
      path: Keyword.get(opts, :path, [])
    }
  end

  defp package_item(%DashboardInstance{} = instance, context, opts \\ []) do
    package = instance.dashboard_package

    %{
      type: "package",
      id: instance.route_slug,
      record_id: instance.id,
      title: package_title(instance),
      description: package_description(package),
      href: ~p"/dashboards/#{instance.route_slug}",
      kind_label: "Package",
      report?: false,
      template?: false,
      editable?: editable?(Keyword.get(opts, :editable), :package, instance.id),
      favorite?: MapSet.member?(context.favorites, {:package, instance.route_slug}),
      default?: context.default_target == {:package, instance.route_slug} or instance.is_default,
      path: Keyword.get(opts, :path, [])
    }
  end

  @doc "The page of an authored dashboard, opened at `folder_id` when it is a template offered there."
  @spec authored_href(AuthoredDashboard.t(), String.t() | nil) :: String.t()
  def authored_href(dashboard, folder_id \\ nil)

  def authored_href(dashboard, nil), do: ~p"/dashboard/#{Dashboards.authored_dashboard_route_ref(dashboard)}"

  def authored_href(dashboard, folder_id) do
    ~p"/dashboard/#{Dashboards.authored_dashboard_route_ref(dashboard)}?#{%{folder: folder_id}}"
  end

  defp authored_kind(dashboard) do
    cond do
      dashboard.folder_template -> "Template"
      system_report?(dashboard) -> "Report"
      true -> "Authored"
    end
  end

  # Both report and catalog imports carry provenance even when their definitions
  # omit the system report flag.
  defp system_report?(%{source_type: source_type}) when not is_nil(source_type), do: true
  defp system_report?(%{metadata: %{"system_report" => true}}), do: true
  defp system_report?(%{metadata: %{system_report: true}}), do: true
  defp system_report?(_dashboard), do: false

  @doc "The displayed title of a package dashboard, whose package must be loaded."
  @spec package_title(DashboardInstance.t()) :: String.t()
  def package_title(instance) do
    instance.name || package_name(instance.dashboard_package) || instance.route_slug
  end

  defp package_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp package_name(_package), do: nil

  defp package_description(%{description: description}) when is_binary(description) and description != "" do
    description
  end

  defp package_description(_package), do: "Signed dashboard package"
end
