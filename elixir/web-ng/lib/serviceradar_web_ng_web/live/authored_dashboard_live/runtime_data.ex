defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.RuntimeData do
  @moduledoc false

  alias Ash.Error.Forbidden
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Catalog
  alias ServiceRadarWebNG.Dashboards.PanelData.Stat
  alias ServiceRadarWebNG.Dashboards.QueryTokens
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.AccessControls
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables
  alias ServiceRadarWebNGWeb.UserAuth

  @preview_limit 250
  @aggregate_render_limit 10_000

  def load_dashboard(scope, dashboard_id, current_variable_values, access_assigns, folder_id \\ nil) do
    with {:ok, %{dashboard: dashboard, panels: panels, variables: variables, folder_context: folder_context}} <-
           open(scope, dashboard_id, folder_id, [:panels, :report_schedules]) do
      variable_values = DashboardVariables.values(variables, current_variable_values)
      results = panel_results(scope, panels, variable_values, variables)
      trends = trend_results(scope, panels, variable_values, variables)
      can_edit? = scope |> Catalog.editable_ids(:authored, [dashboard]) |> MapSet.member?(dashboard.id)
      access_assigns = Map.put(access_assigns, :can_edit?, can_edit?)
      access = scope |> AccessControls.load(dashboard, access_assigns) |> Map.put(:can_edit?, can_edit?)
      clone_targets = clone_targets(scope, dashboard)

      {:ok, dashboard, panels, results, trends, variable_values, access, clone_targets, folder_context}
    end
  end

  @doc """
  Reads a dashboard with its panels and variables, without running a query.
  `folder_id` is the folder a template is opened at; see
  `Catalog.with_folder_variables/3`.
  """
  def open(scope, dashboard_id, folder_id, load \\ [:panels]) do
    with {:ok, %AuthoredDashboard{} = dashboard} <- Dashboards.get_authored_dashboard(scope, dashboard_id, load: load),
         {:ok, {dashboard, folder_context}} <- Catalog.with_folder_variables(scope, dashboard, folder_id) do
      {:ok,
       %{
         dashboard: dashboard,
         panels: panels(dashboard),
         variables: DashboardVariables.list(dashboard),
         folder_context: folder_context
       }}
    end
  end

  def panels(dashboard) do
    Enum.sort_by(dashboard.panels || [], &{&1.position, &1.inserted_at})
  end

  def panel_results(scope, panels, variable_values, variables \\ []) do
    Map.new(panels, fn panel ->
      {panel.id, panel_result(scope, panel, variable_values, variables)}
    end)
  end

  @doc """
  Loads one panel of an open dashboard again, checked as when the page opened:
  with the permissions the viewer has now, and only while they may open the
  dashboard. `{:error, :access_lost}` when they may not.
  """
  def reload_panel(scope, dashboard, panel, variable_values) do
    with {:ok, user} <- active_user(scope.user) do
      scope = UserAuth.scope_for_user(user, identity_claims: scope.identity_claims)
      reload_panel_for(scope, dashboard, panel, variable_values)
    end
  end

  defp active_user(%User{id: id}) do
    case Ash.get(User, id, actor: SystemActor.system(:dashboard_refresh), not_found_error?: false) do
      {:ok, %User{status: :active} = user} -> {:ok, user}
      {:ok, _missing_or_inactive} -> {:error, :access_lost}
      {:error, reason} -> {:error, reason}
    end
  end

  defp active_user(_user), do: {:error, :access_lost}

  defp reload_panel_for(scope, dashboard, panel, variable_values) do
    variables = DashboardVariables.list(dashboard)

    case Dashboards.get_authored_dashboard(scope, dashboard.id, load: []) do
      {:ok, _dashboard} ->
        {:ok, panel_result(scope, panel, variable_values, variables),
         preview_trend_query(scope, panel, variable_values, variables)}

      {:error, :not_found} ->
        {:error, :access_lost}

      {:error, %Forbidden{}} ->
        {:error, :access_lost}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  What a panel renders from. A camera grid reads its own pages, so its result is
  only the query with the variables filled in.
  """
  def panel_result(_scope, %{visual_type: visual_type} = panel, variable_values, variables)
      when visual_type in [:camera_grid, "camera_grid"] do
    query = DashboardVariables.substitute(panel.srql_query, variable_values, variables)
    {:ok, %{query: query, rows: [], row_count: 0, fields: [], compatible_visuals: [:table, :camera_grid]}}
  end

  def panel_result(scope, panel, variable_values, variables),
    do: preview_panel_query(scope, panel, variable_values, variables)

  def trend_results(scope, panels, variable_values, variables \\ []) do
    Map.new(panels, fn panel ->
      {panel.id, preview_trend_query(scope, panel, variable_values, variables)}
    end)
  end

  @doc """
  Runs a panel's query. `:time` replaces the query's own time range, such as
  `last_24h`; the caller must have checked it.
  """
  def preview_panel_query(scope, panel, variable_values, variables \\ [], opts \\ []) do
    query =
      panel.srql_query
      |> DashboardVariables.substitute(variable_values, variables)
      |> put_time(opts[:time])

    query = aggregate_panel_query(panel, query)
    limit = row_limit(panel)

    # A camera grid has no default time range: it shows every camera its query selects.
    Dashboards.preview_authored_query(scope, query,
      limit: limit,
      max_limit: limit,
      default_time?: Map.get(panel, :visual_type) not in [:camera_grid, "camera_grid"]
    )
  end

  def preview_trend_query(scope, panel, variable_values, variables \\ []) do
    query =
      panel
      |> Map.get(:visual_config, %{})
      |> Map.get("trend_query")

    case query do
      value when is_binary(value) and value != "" ->
        Dashboards.preview_authored_query(scope, DashboardVariables.substitute(value, variable_values, variables),
          limit: @preview_limit,
          max_limit: @preview_limit
        )

      _ ->
        nil
    end
  end

  def clone_targets(scope, dashboard) do
    scope
    |> Dashboards.list_authored_dashboards(%{status: [:draft, :active], limit: 200})
    |> Enum.reject(&(&1.id == dashboard.id))
    |> Enum.sort_by(&String.downcase(&1.title || ""))
  end

  def default_clone_target_id([target | _]), do: target.id
  def default_clone_target_id(_targets), do: ""

  @doc "The most rows a panel's query may return."
  def row_limit(%{visual_type: visual_type}) when visual_type in [:stat, "stat", :count, "count", :pivot, "pivot"],
    do: @aggregate_render_limit

  def row_limit(_panel), do: @preview_limit

  defp put_time(query, nil), do: query
  defp put_time(query, range), do: QueryTokens.put_time(query, range)

  defp aggregate_panel_query(%{visual_type: visual_type} = panel, query)
       when visual_type in [:stat, "stat", :count, "count"] and is_binary(query) do
    binding = Map.get(panel, :data_binding, %{}) || %{}
    value_field = Map.get(binding, "value_field")

    with false <- stats_query?(query),
         {:ok, expression, alias_name} <- aggregate_expression(Stat.aggregate(panel), value_field) do
      query <> " stats:" <> srql_string_literal("#{expression} as #{alias_name}")
    else
      _ -> query
    end
  end

  defp aggregate_panel_query(_panel, query), do: query

  defp aggregate_expression("count", value_field) when value_field in [nil, ""], do: {:ok, "count()", "count"}

  defp aggregate_expression("count", _value_field), do: :skip

  defp aggregate_expression(aggregate, value_field)
       when aggregate in ["sum", "avg", "min", "max"] and is_binary(value_field) do
    if srql_identifier?(value_field) do
      {:ok, "#{aggregate}(#{value_field})", value_field}
    else
      :skip
    end
  end

  defp aggregate_expression(_aggregate, _value_field), do: :skip

  @doc "Whether the query aggregates its rows itself."
  def stats_query?(query), do: Regex.match?(~r/(^|\s)stats:/i, query)

  defp srql_identifier?(value), do: Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_.]*$/, value)

  defp srql_string_literal(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    ~s("#{escaped}")
  end
end
