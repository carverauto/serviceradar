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
    context = preference_context(scope)
    result = Catalog.search(scope, filters, page)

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
    with {:ok, level} <- Catalog.level(scope, folder_id, page: page) do
      context = preference_context(scope)
      root? = is_nil(folder_id)
      editable = editable(scope, level.folders.entries, level.authored.entries, level.packages.entries)
      favorites = if root?, do: favorites(scope, context, page), else: %{items: [], more?: false}

      {:ok,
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

  defp default_item(scope, context) do
    personal = if context.default_target, do: target_item(scope, context, homepage(context.default_target))

    personal || configured_default_item(scope, context) ||
      target_item(scope, context, homepage({:package, @system_default_slug}))
  end

  defp configured_default_item(scope, context) do
    configured =
      DashboardInstance
      |> Ash.Query.for_read(:enabled)
      |> Ash.Query.filter(is_default == true)
      |> Ash.Query.load(:dashboard_package)
      |> Ash.Query.sort(name: :asc, id: :asc)
      |> Ash.Query.limit(1)

    case read_list(scope, configured) do
      [instance] -> package_item(instance, context)
      [] -> nil
    end
  end

  defp target_item(scope, context, homepage) do
    case Homepage.load_target(homepage, scope: scope) do
      {:ok, {:authored, dashboard}} -> authored_item(dashboard, context)
      {:ok, {:package, instance}} -> package_item(with_package(scope, instance), context)
      :error -> nil
    end
  end

  defp with_package(scope, instance) do
    case Ash.load(instance, :dashboard_package, scope: scope) do
      {:ok, loaded} -> loaded
      {:error, _reason} -> instance
    end
  end

  defp homepage({type, id}) do
    %{"kind" => "dashboard", "target_type" => Atom.to_string(type), "target_id" => id}
  end

  defp system_default_missing?(scope) do
    Homepage.load_target(homepage({:package, @system_default_slug}), scope: scope) == :error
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
