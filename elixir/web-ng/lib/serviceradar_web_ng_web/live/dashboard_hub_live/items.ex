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

  require Ash.Query

  @system_default_slug "service-availability-noc"

  def system_default_slug, do: @system_default_slug

  @doc "Loads a catalog level or search results for the hub."
  @spec load(term(), map()) :: {:ok, map()} | {:error, :not_found}
  def load(scope, %{filters: [_ | _] = filters, page: page}) do
    context = preference_context(scope)
    result = Catalog.search(scope, filters, page)
    editable = editable(scope, result.folders.entries, result.authored.entries, result.packages.entries)

    {:ok,
     %{
       mode: :search,
       search: result,
       folders:
         Enum.map(
           result.folders.entries,
           &folder_item(&1, editable, Map.get(result.paths, &1.parent_id, []))
         ),
       authored:
         Enum.map(
           result.authored.entries,
           &authored_item(&1, context, editable: editable, path: Map.get(result.paths, &1.folder_id, []))
         ),
       packages:
         Enum.map(
           result.packages.entries,
           &package_item(&1, context, editable: editable, path: Map.get(result.paths, &1.folder_id, []))
         ),
       more?: result.more?
     }}
  end

  def load(scope, %{folder_id: folder_id, page: page}) do
    with {:ok, level} <- Catalog.level(scope, folder_id, page: page) do
      context = preference_context(scope)
      root? = is_nil(folder_id)
      editable = editable(scope, level.folders.entries, level.authored.entries, level.packages.entries)

      {:ok,
       %{
         mode: :level,
         folder: level.folder,
         breadcrumbs: level.breadcrumbs,
         folders: Enum.map(level.folders.entries, &folder_item(&1, editable, [])),
         authored: Enum.map(level.authored.entries, &authored_item(&1, context, editable: editable)),
         packages: Enum.map(level.packages.entries, &package_item(&1, context, editable: editable)),
         templates: Enum.map(level.templates.entries, &authored_item(&1, context, at_folder: folder_id)),
         more?: level.folders.more? or level.authored.more? or level.packages.more? or level.templates.more?,
         favorites: if(root? and page == 0, do: favorites(scope, context), else: []),
         default_item: if(root?, do: default_item(scope, context)),
         system_default_missing?: root? and system_default_missing?(scope)
       }}
    end
  end

  @doc """
  The catalog search constraints an `in:dashboards` SRQL query names: one
  `{field, value}` per `title:`, `description:`, `slug:`, `type:` or `status:`
  token, and `{:text, value}` for a bare word. Control tokens are ignored.
  """
  @spec search_filters(String.t() | nil) :: [{atom(), String.t()}]
  def search_filters(query) when is_binary(query) do
    query
    |> String.split(~r/\s+/, trim: true)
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

  defp editable(scope, folders, authored, packages) do
    %{
      folder: Catalog.editable_ids(scope, :folder, folders),
      authored: Catalog.editable_ids(scope, :authored, authored),
      package: Catalog.editable_ids(scope, :package, packages)
    }
  end

  defp editable?(nil, _kind, _id), do: false
  defp editable?(editable, kind, id), do: MapSet.member?(Map.fetch!(editable, kind), id)

  defp preference_context(scope) do
    preferences =
      scope
      |> Dashboards.list_dashboard_preferences()
      |> Map.new(fn preference -> {{preference.target_type, preference.target_id}, preference} end)

    %{preferences: preferences, default_target: default_target(scope)}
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

  defp favorites(scope, context) do
    favorite_keys =
      context.preferences
      |> Map.values()
      |> Enum.filter(& &1.favorite)
      |> Enum.map(&{&1.target_type, &1.target_id})

    authored_ids = for {:authored, id} <- favorite_keys, match?({:ok, _}, Ecto.UUID.cast(id)), do: id
    slugs = for {:package, slug} <- favorite_keys, do: slug

    authored =
      read_list(scope, Ash.Query.filter(AuthoredDashboard, id in ^authored_ids and status != :archived))

    packages =
      read_list(
        scope,
        DashboardInstance
        |> Ash.Query.for_read(:enabled)
        |> Ash.Query.filter(route_slug in ^slugs)
        |> Ash.Query.load(:dashboard_package)
      )

    Enum.sort_by(
      Enum.map(authored, &authored_item(&1, context)) ++ Enum.map(packages, &package_item(&1, context)),
      &String.downcase(&1.title || "")
    )
  end

  defp default_item(scope, context) do
    case context.default_target do
      {:authored, id} ->
        case Dashboards.get_authored_dashboard(scope, id, load: []) do
          {:ok, dashboard} -> authored_item(dashboard, context)
          _ -> fallback_default_item(scope, context)
        end

      {:package, slug} ->
        case Dashboards.get_enabled_instance_by_slug(slug, scope: scope) do
          {:ok, instance} -> package_item(instance, context)
          _ -> fallback_default_item(scope, context)
        end

      nil ->
        fallback_default_item(scope, context)
    end
  end

  defp fallback_default_item(scope, context) do
    configured =
      DashboardInstance
      |> Ash.Query.for_read(:enabled)
      |> Ash.Query.filter(is_default == true)
      |> Ash.Query.load(:dashboard_package)
      |> Ash.Query.sort(name: :asc, id: :asc)
      |> Ash.Query.limit(1)

    case read_list(scope, configured) do
      [instance] -> package_item(instance, context)
      [] -> system_default_item(scope, context)
    end
  end

  defp system_default_item(scope, context) do
    case Dashboards.get_enabled_instance_by_slug(@system_default_slug, scope: scope) do
      {:ok, instance} -> package_item(instance, context)
      _ -> nil
    end
  end

  defp system_default_missing?(scope) do
    not match?({:ok, _}, Dashboards.get_enabled_instance_by_slug(@system_default_slug, scope: scope))
  end

  defp read_list(scope, query) do
    case Ash.read(query, scope: scope) do
      {:ok, records} -> records
      {:error, _reason} -> []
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
    preference = Map.get(context.preferences, {:authored, dashboard.id})
    route_ref = Dashboards.authored_dashboard_route_ref(dashboard)
    at_folder = Keyword.get(opts, :at_folder)

    %{
      type: "authored",
      id: dashboard.id,
      title: dashboard.title,
      description: dashboard.description || "SRQL dashboard",
      href: authored_href(route_ref, at_folder),
      kind_label: authored_kind(dashboard),
      report?: system_report?(dashboard),
      template?: dashboard.folder_template,
      editable?: editable?(Keyword.get(opts, :editable), :authored, dashboard.id),
      favorite?: favorite?(preference),
      default?: context.default_target == {:authored, to_string(dashboard.id)},
      path: Keyword.get(opts, :path, [])
    }
  end

  defp package_item(%DashboardInstance{} = instance, context, opts \\ []) do
    package = instance.dashboard_package
    preference = Map.get(context.preferences, {:package, instance.route_slug})

    %{
      type: "package",
      id: instance.route_slug,
      record_id: instance.id,
      title: instance.name || package_name(package) || instance.route_slug,
      description: package_description(package),
      href: ~p"/dashboards/#{instance.route_slug}",
      kind_label: "Package",
      report?: false,
      template?: false,
      editable?: editable?(Keyword.get(opts, :editable), :package, instance.id),
      favorite?: favorite?(preference),
      default?: context.default_target == {:package, instance.route_slug} or instance.is_default,
      path: Keyword.get(opts, :path, [])
    }
  end

  defp authored_href(route_ref, nil), do: ~p"/dashboard/#{route_ref}"
  defp authored_href(route_ref, folder_id), do: ~p"/dashboard/#{route_ref}?#{%{folder: folder_id}}"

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

  defp package_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp package_name(_package), do: nil

  defp package_description(%{description: description}) when is_binary(description) and description != "" do
    description
  end

  defp package_description(_package), do: "Signed dashboard package"

  defp favorite?(%{favorite: true}), do: true
  defp favorite?(_preference), do: false
end
