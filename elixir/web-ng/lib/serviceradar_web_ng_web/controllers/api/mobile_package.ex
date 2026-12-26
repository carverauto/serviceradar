defmodule ServiceRadarWebNGWeb.Api.MobilePackage do
  @moduledoc """
  A dashboard package drawn by the mobile apps, from the `mobile_view` of its manifest.

  Queries come only from the installed manifest and run with the viewer's scope.
  The apps send values for the view's variables and one of the known time ranges.
  """

  alias ServiceRadar.Dashboards.DashboardInstance
  alias ServiceRadar.Dashboards.DashboardPanel
  alias ServiceRadar.Dashboards.Definition
  alias ServiceRadar.Dashboards.MobileView
  alias ServiceRadar.EventWriter.StableId
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Authored.Visuals
  alias ServiceRadarWebNG.Dashboards.FrameCache
  alias ServiceRadarWebNG.Dashboards.FrameRows
  alias ServiceRadarWebNG.Dashboards.LayerData
  alias ServiceRadarWebNG.Dashboards.PanelData.Stat
  alias ServiceRadarWebNG.Dashboards.QueryTokens
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.RuntimeData

  @typedoc "A panel as the panel code reads it, and as the manifest holds it."
  @type panel :: %{panel: DashboardPanel.t(), stored: map()}

  @type t :: %{
          instance: DashboardInstance.t(),
          panels: [panel()],
          variables: [map()],
          frames: %{String.t() => map()},
          default_time: String.t() | nil
        }

  @doc """
  The dashboard at `slug` when the viewer may open it, it is enabled and verified,
  and it has a mobile view. Everything else is the same `:not_found`.
  """
  @spec open(term(), String.t()) :: {:ok, t()} | {:error, :not_found | term()}
  def open(scope, slug) do
    with {:ok, instance} <- Dashboards.get_enabled_instance_by_slug(slug, scope: scope) do
      if Dashboards.mobile_view(instance.dashboard_package),
        do: {:ok, build(instance)},
        else: {:error, :not_found}
    end
  end

  @doc "The dashboard of an instance whose package has a mobile view."
  @spec build(DashboardInstance.t()) :: t()
  def build(%DashboardInstance{dashboard_package: package} = instance) do
    view = package.manifest["mobile_view"]
    frames = Map.new(package.data_frames, &{&1["id"], &1})
    variables = MobileView.variables(package.manifest, instance.settings)

    %{
      instance: instance,
      panels: view["panels"] |> Enum.with_index() |> Enum.map(&build_panel(&1, frames)),
      variables: DashboardVariables.list(%{variables: variables}),
      frames: frames,
      default_time: view["default_time_range"]
    }
  end

  @spec panel(t(), String.t()) :: {:ok, panel()} | {:error, :not_found}
  def panel(opened, panel_id), do: find(opened.panels, &(&1.panel.id == panel_id))

  @spec layer(panel(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def layer(%{stored: stored}, layer_id), do: find(stored["layers"] || [], &(&1["id"] == layer_id))

  defp find(entries, match?) do
    case Enum.find(entries, match?) do
      nil -> {:error, :not_found}
      entry -> {:ok, entry}
    end
  end

  @doc "The values of the view's variables. An empty value stays empty."
  @spec values(t(), map()) :: map()
  def values(opened, requested), do: DashboardVariables.values(opened.variables, requested, keep_empty: true)

  @doc """
  Runs the query of a panel other than a map. `requested` are the app's variable
  values; `time` is one of the app's time ranges, or nil for the query's own.
  """
  @spec panel_result(term(), t(), panel(), map(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def panel_result(scope, opened, %{stored: %{"frame" => _frame} = stored, panel: panel}, requested, time) do
    frame = frame(opened, stored, requested, time)

    with {:ok, result} <- rows(scope, opened, frame) do
      rows = result.rows |> Visuals.normalize_rows() |> counted(panel, frame)
      # The query describes columns that a frame with its own fields leaves out.
      viz = if !frame["fields"], do: result.viz
      {:ok, %{rows: rows, fields: Visuals.infer_fields(rows, viz), truncated: result.truncated}}
    end
  end

  def panel_result(scope, opened, %{panel: panel}, requested, time) do
    time = time || default_time(opened, panel.srql_query)
    RuntimeData.preview_panel_query(scope, panel, query_values(opened, requested), opened.variables, time: time)
  end

  @spec trend(term(), t(), panel(), map()) :: term()
  def trend(scope, opened, %{panel: panel}, requested) do
    RuntimeData.preview_trend_query(scope, panel, query_values(opened, requested), opened.variables)
  end

  defp query_values(opened, requested), do: DashboardVariables.values(opened.variables, requested)

  @doc "The Arrow file of a map layer; see `LayerData.encode/2`."
  @spec layer_data(term(), t(), map(), map(), String.t() | nil) :: {:ok, map()} | {:error, FrameRows.error()}
  def layer_data(scope, opened, layer, requested, time) do
    with {:ok, result} <- rows(scope, opened, frame(opened, layer, requested, time)) do
      LayerData.encode(result, layer)
    end
  end

  defp rows(scope, opened, frame) do
    viewer = {scope.user && scope.user.id, scope.permissions, scope.identity_claims}
    FrameCache.fetch({viewer, opened.instance.id, frame}, fn -> FrameRows.load(frame, scope) end)
  end

  # A count panel without a field counts rows. Authored ones let the query count.
  defp counted(rows, panel, frame) do
    if panel.visual_type in [:stat, :count] and Stat.aggregate(panel) == "count" and
         panel.data_binding["value_field"] in [nil, ""] and not RuntimeData.stats_query?(frame["query"]),
       do: [%{"count" => length(rows)}],
       else: rows
  end

  # The frame that a panel or layer reads, with its filters and the time range.
  defp frame(opened, holder, requested, time) do
    frame = Map.fetch!(opened.frames, holder["frame"])
    values = values(opened, requested)

    filters =
      for {field, value} <- Enum.sort(holder["where"] || %{}),
          literal = literal(value, values, opened.variables),
          do: field <> ":" <> literal

    query = QueryTokens.put_filters(frame["query"], filters)

    case time || default_time(opened, query) do
      nil -> %{frame | "query" => query}
      time -> %{frame | "query" => QueryTokens.put_time(query, time)}
    end
  end

  defp literal("$" <> name, values, variables), do: DashboardVariables.literal(name, values, variables)
  defp literal(value, _values, _variables) when is_binary(value), do: DashboardVariables.string_literal(value)
  defp literal(value, _values, _variables), do: to_string(value)

  # The view's default range is for queries that do not say one themselves.
  defp default_time(%{default_time: time}, query) do
    if time not in [nil, ""] and not QueryTokens.timed?(query), do: time
  end

  defp build_panel({stored, index}, frames) do
    display_config = stored["display_config"] || %{}

    display_config =
      if is_map(stored["sheet"]), do: Map.put(display_config, "sheet", stored["sheet"]), else: display_config

    %{
      stored: stored,
      panel: %DashboardPanel{
        id: panel_id(stored, index, frames),
        title: stored["title"],
        srql_query: stored["srql_query"],
        visual_type: visual_type(stored["visual_type"]),
        data_binding: stored["data_binding"] || %{},
        display_config: display_config,
        visual_config: stored["visual_config"] || %{},
        layout: stored["layout"] || %{},
        refresh_interval_seconds: refresh_seconds(stored, frames),
        position: index
      }
    }
  end

  # From everything the panel shows, so that an ID from before a package update
  # finds the same panel or none.
  defp panel_id(stored, index, frames) do
    {index, stored, panel_frames(stored, frames)}
    |> :erlang.term_to_binary([:deterministic])
    |> StableId.uuid()
    |> Ecto.UUID.cast!()
  end

  # As on the web, but not faster than the kept rows change.
  defp refresh_seconds(stored, frames) do
    case for %{"refresh_interval_ms" => interval} <- panel_frames(stored, frames), do: interval do
      [] -> 0
      intervals -> ceil(max(Enum.min(intervals), FrameCache.keep_ms()) / 1000)
    end
  end

  defp panel_frames(stored, frames) do
    for %{"frame" => id} <- [stored | stored["layers"] || []], do: Map.fetch!(frames, id)
  end

  defp visual_type("map"), do: :map
  defp visual_type("kpi_grid"), do: :kpi_grid
  defp visual_type(type), do: Enum.find(Definition.allowed_visual_types(), &(Atom.to_string(&1) == type))
end
