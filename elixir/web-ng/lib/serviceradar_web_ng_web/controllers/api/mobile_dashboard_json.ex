defmodule ServiceRadarWebNGWeb.Api.MobileDashboardJSON do
  @moduledoc """
  The dashboard catalog and dashboard definitions that the mobile apps decode.

  See `ServiceRadarWebNGWeb.Api.MobileJSON` for what may change. `context` holds
  the visible folder paths by folder id and the user's favorites.
  """

  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Dashboards.DashboardInstance
  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Homepage
  alias ServiceRadarWebNGWeb.Api.MobilePackage
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.LayoutHelpers
  alias ServiceRadarWebNGWeb.DashboardHubLive.Items

  @type context :: %{paths: %{String.t() => [map()]}, favorites: MapSet.t()}

  @doc "One folder level, from `Catalog.level/3` and, at the root, `Items.favorites_page/3`."
  @spec level(map(), map() | nil, context()) :: map()
  def level(level, favorites, context) do
    favorites = favorites || %{}
    folder_id = level.folder && level.folder.id

    %{
      folder: level.folder && %{id: level.folder.id, title: level.folder.name},
      breadcrumbs: path(level.breadcrumbs),
      folders: Enum.map(level.folders.entries, &folder(&1, context)),
      dashboards: entries(level, context),
      templates: Enum.map(level.templates.entries, &entry(&1, context, folder_id)),
      favorites: entries(favorites, context),
      next_page: next_page(Map.values(level) ++ Map.values(favorites))
    }
  end

  @doc "The result of `Catalog.search/3`; nil when there was nothing to search for."
  @spec search(map() | nil, context()) :: map()
  def search(nil, _context), do: %{folders: [], dashboards: [], next_page: nil}

  def search(result, context) do
    %{
      folders: Enum.map(result.folders.entries, &folder(&1, context)),
      dashboards: entries(result, context),
      next_page: next_page(Map.values(result))
    }
  end

  @doc "A dashboard from `RuntimeData.open/3`, without panel data."
  @spec definition(map(), MapSet.t()) :: map()
  def definition(%{dashboard: dashboard, folder_context: folder} = opened, favorites) do
    %{
      id: dashboard.id,
      title: dashboard.title,
      description: text(dashboard.description),
      favorite: MapSet.member?(favorites, {:authored, dashboard.id}),
      template: dashboard.folder_template,
      web_path: Items.authored_href(dashboard, if(folder.template_at?, do: folder.folder_id)),
      folder: definition_folder(folder),
      variables: variables(opened.variables, DashboardVariables.values(opened.variables, %{})),
      panels: panels(opened.panels)
    }
  end

  @doc """
  A package dashboard from `MobilePackage.open/2`, without panel data. `path`
  holds the visible folders down to the one it is filed in, and `settings` the
  tile source of its maps.
  """
  @spec package_definition(MobilePackage.t(), [map()], MapSet.t(), MapboxSettings.t() | nil) :: map()
  def package_definition(%{instance: instance} = opened, path, favorites, settings) do
    sections = Map.new(opened.panels, &{&1.panel.id, &1.stored["section"]})

    %{
      id: instance.route_slug,
      title: Items.package_title(instance),
      description: text(instance.dashboard_package.description),
      favorite: MapSet.member?(favorites, {:package, instance.route_slug}),
      template: false,
      web_path: Homepage.dashboard_path({:package, instance}),
      folder: definition_folder(%{folder_id: instance.folder_id, path: path}),
      variables: variables(opened.variables, MobilePackage.values(opened, %{})),
      panels: opened.panels |> Enum.map(& &1.panel) |> panels(sections),
      basemap: basemap(settings)
    }
  end

  # The apps need an address for dark mode too.
  defp basemap(%{tile_url_light: light, tile_url_dark: dark, tile_attribution: attribution}) when is_binary(light) do
    %{light_url: light, dark_url: dark || light, attribution: attribution}
  end

  # The apps draw their own outline map.
  defp basemap(_settings), do: nil

  # The path ends with the folder itself unless the user may not list it.
  defp definition_folder(%{folder_id: id, path: path}) do
    if id && match?(%{id: ^id}, List.last(path)), do: %{id: id, path: path(path)}
  end

  defp variables(variables, defaults) do
    Enum.map(variables, fn variable ->
      %{
        name: variable.name,
        label: to_string(variable.label),
        type: Atom.to_string(variable.type),
        options: Enum.map(variable.options, &to_string/1),
        default: Map.fetch!(defaults, variable.name)
      }
    end)
  end

  defp panels(panels, sections \\ %{}) do
    layouts = LayoutHelpers.panel_layouts(panels)

    Enum.map(panels, fn panel ->
      layout = Map.fetch!(layouts, panel.id)
      section = Map.get(sections, panel.id)

      base = %{
        id: panel.id,
        title: panel.title || "",
        type: to_string(panel.visual_type),
        layout: %{x: layout["x"], y: layout["y"], w: layout["w"], h: layout["h"]},
        refresh_seconds: panel.refresh_interval_seconds || 0
      }

      if is_binary(section) and section != "", do: Map.put(base, :section, section), else: base
    end)
  end

  defp folder(folder, context) do
    %{id: folder.id, title: folder.name, path: path_to(context, folder.parent_id)}
  end

  defp entries(pages, context) do
    for kind <- [:authored, :packages], %{entries: records} <- [pages[kind]], record <- records do
      entry(record, context)
    end
  end

  defp entry(record, context, open_at \\ nil)

  defp entry(%AuthoredDashboard{} = dashboard, context, open_at) do
    %{
      type: "authored",
      id: dashboard.id,
      title: dashboard.title,
      description: text(dashboard.description),
      favorite: MapSet.member?(context.favorites, {:authored, dashboard.id}),
      template: dashboard.folder_template,
      native: false,
      folder_id: open_at,
      path: path_to(context, dashboard.folder_id),
      web_path: Items.authored_href(dashboard, open_at)
    }
  end

  defp entry(%DashboardInstance{} = instance, context, _open_at) do
    %{
      type: "package",
      id: instance.route_slug,
      title: Items.package_title(instance),
      description: text(instance.dashboard_package.description),
      favorite: MapSet.member?(context.favorites, {:package, instance.route_slug}),
      template: false,
      native: not is_nil(Dashboards.mobile_view(instance.dashboard_package)),
      folder_id: nil,
      path: path_to(context, instance.folder_id),
      web_path: Homepage.dashboard_path({:package, instance})
    }
  end

  defp path_to(context, folder_id), do: context.paths |> Map.get(folder_id, []) |> path()

  defp path(folders), do: Enum.map(folders, &%{id: &1.id, title: &1.name})

  defp next_page(collections) do
    pages = Enum.filter(collections, &match?(%{entries: _, page: _, more?: _}, &1))
    if Enum.any?(pages, & &1.more?), do: hd(pages).page + 1
  end

  defp text(value) when value in [nil, ""], do: nil
  defp text(value), do: value
end
