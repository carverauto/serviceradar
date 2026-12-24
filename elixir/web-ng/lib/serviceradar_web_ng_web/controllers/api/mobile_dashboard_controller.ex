defmodule ServiceRadarWebNGWeb.Api.MobileDashboardController do
  @moduledoc """
  Dashboards for the iOS and Android apps: the catalog, favorites, and authored
  dashboards and packages with a mobile view, whose data comes one panel or map
  layer at a time.

  Every read runs with the user's scope, through the same code as the web. A
  dashboard or folder the user may not see is the same 404 as one that does not
  exist, and a failed read is a 503, never an empty answer.
  """

  use ServiceRadarWebNGWeb, :controller

  alias Ash.Error.Forbidden
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Catalog
  alias ServiceRadarWebNG.Dashboards.MapTileSource
  alias ServiceRadarWebNG.Dashboards.QueryTokens
  alias ServiceRadarWebNGWeb.Api.MobileDashboardJSON
  alias ServiceRadarWebNGWeb.Api.MobileErrors
  alias ServiceRadarWebNGWeb.Api.MobilePackage
  alias ServiceRadarWebNGWeb.Api.MobilePanelJSON
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.RuntimeData
  alias ServiceRadarWebNGWeb.DashboardHubLive.Items

  require Logger

  @max_page 100_000
  @layer_errors %{forbidden: 403, starrocks_required: 409, query_failed: 502}
  @read_errors [
    Ash.Error.Unknown,
    Ash.Error.Framework,
    Ash.Error.Invalid,
    DBConnection.ConnectionError,
    Postgrex.Error
  ]

  @doc "GET /api/mobile/v1/dashboards"
  def index(conn, params) do
    scope = conn.assigns.current_scope

    respond(conn, fn ->
      with {:ok, page} <- page(params),
           {:ok, folder_id} <- folder(params),
           {:ok, level} <- Catalog.level(scope, folder_id, page: page) do
        favorite_keys = Items.favorite_keys(scope)
        favorites = if is_nil(folder_id), do: Items.favorites_page(scope, favorite_keys, page)

        {:ok, MobileDashboardJSON.level(level, favorites, context(scope, [level, favorites], favorite_keys))}
      end
    end)
  end

  @doc "GET /api/mobile/v1/dashboards/search"
  def search(conn, params) do
    scope = conn.assigns.current_scope

    respond(conn, fn ->
      with {:ok, page} <- page(params),
           {:ok, text} <- search_text(params) do
        case Items.search_filters(text) do
          [] ->
            {:ok, MobileDashboardJSON.search(nil, %{paths: %{}, favorites: MapSet.new()})}

          filters ->
            result = Catalog.search(scope, filters, page)
            {:ok, MobileDashboardJSON.search(result, %{paths: result.paths, favorites: Items.favorite_keys(scope)})}
        end
      end
    end)
  end

  @doc "POST /api/mobile/v1/dashboards/favorite"
  def favorite(conn, params) do
    scope = conn.assigns.current_scope

    respond(conn, fn ->
      with {:ok, type, id, favorite?} <- favorite_params(params),
           {:ok, target_id} <- favorite_target(scope, type, id),
           {:ok, preference} <- Dashboards.set_dashboard_favorite(scope, type, target_id, favorite?) do
        {:ok, %{favorite: preference.favorite}}
      end
    end)
  end

  @doc "GET /api/mobile/v1/dashboards/authored/:id"
  def show(conn, %{"id" => id} = params) do
    scope = conn.assigns.current_scope

    respond(conn, fn ->
      with {:ok, folder_id} <- folder(params),
           {:ok, opened} <- open(scope, id, folder_id) do
        {:ok, MobileDashboardJSON.definition(opened, Items.favorite_keys(scope))}
      end
    end)
  end

  @doc "GET /api/mobile/v1/dashboards/package/:slug"
  def show_package(conn, %{"slug" => slug}) do
    scope = conn.assigns.current_scope

    respond(conn, fn ->
      with {:ok, %{instance: %{folder_id: folder_id}} = opened} <- MobilePackage.open(scope, slug) do
        path = scope |> Catalog.paths([folder_id]) |> Map.get(folder_id, [])
        favorites = Items.favorite_keys(scope)
        {:ok, MobileDashboardJSON.package_definition(opened, path, favorites, MapTileSource.read())}
      end
    end)
  end

  @doc "POST /api/mobile/v1/dashboards/package/:slug/panels/:panel_id/data"
  def package_panel_data(conn, %{"slug" => slug, "panel_id" => panel_id} = params) do
    scope = conn.assigns.current_scope

    respond(conn, fn ->
      with {:ok, _folder_id, variables, time} <- panel_params(params),
           {:ok, opened} <- MobilePackage.open(scope, slug),
           {:ok, %{panel: panel, stored: stored} = entry} <- MobilePackage.panel(opened, panel_id) do
        if panel.visual_type == :map do
          {:ok, MobilePanelJSON.map(panel, stored, DateTime.utc_now())}
        else
          result = MobilePackage.panel_result(scope, opened, entry, variables, time)
          trend = if shows_trend?(panel, result), do: MobilePackage.trend(scope, opened, entry, variables)
          {:ok, MobilePanelJSON.panel(panel, result, trend, DateTime.utc_now())}
        end
      end
    end)
  end

  @doc "POST /api/mobile/v1/dashboards/package/:slug/panels/:panel_id/layers/:layer_id/data"
  def layer_data(conn, %{"slug" => slug, "panel_id" => panel_id, "layer_id" => layer_id} = params) do
    scope = conn.assigns.current_scope

    respond(conn, fn ->
      with {:ok, _folder_id, variables, time} <- panel_params(params),
           {:ok, opened} <- MobilePackage.open(scope, slug),
           {:ok, panel} <- MobilePackage.panel(opened, panel_id),
           {:ok, layer} <- MobilePackage.layer(panel, layer_id) do
        {:ok, send_layer(conn, MobilePackage.layer_data(scope, opened, layer, variables, time))}
      end
    end)
  end

  defp send_layer(conn, {:ok, layer}) do
    conn
    |> put_resp_header("x-serviceradar-truncated", to_string(layer.truncated))
    |> put_resp_header("x-serviceradar-unplaced", to_string(layer.unplaced))
    |> put_resp_content_type("application/vnd.apache.arrow.file", nil)
    |> send_resp(200, layer.arrow)
  end

  defp send_layer(conn, {:error, code}) do
    conn |> put_status(Map.fetch!(@layer_errors, code)) |> json(%{error: MobilePanelJSON.error(code)})
  end

  @doc "POST /api/mobile/v1/dashboards/authored/:id/panels/:panel_id/data"
  def panel_data(conn, %{"id" => id, "panel_id" => panel_id} = params) do
    scope = conn.assigns.current_scope

    respond(conn, fn ->
      with {:ok, folder_id, variables, time} <- panel_params(params),
           {:ok, opened} <- open(scope, id, folder_id),
           {:ok, panel} <- find_panel(opened.panels, panel_id) do
        values = DashboardVariables.values(opened.variables, variables)
        result = RuntimeData.preview_panel_query(scope, panel, values, opened.variables, time: time)

        trend =
          if shows_trend?(panel, result), do: RuntimeData.preview_trend_query(scope, panel, values, opened.variables)

        {:ok, MobilePanelJSON.panel(panel, result, trend, DateTime.utc_now())}
      end
    end)
  end

  defp find_panel(panels, panel_id) do
    case Enum.find(panels, &(&1.id == panel_id)) do
      nil -> {:error, :not_found}
      panel -> {:ok, panel}
    end
  end

  defp shows_trend?(panel, {:ok, _preview}), do: panel.visual_type in [:stat, :count, :gauge, :availability]
  defp shows_trend?(_panel, {:error, _reason}), do: false

  defp favorite_target(scope, :authored, id) do
    with {:ok, dashboard} <- Dashboards.get_authored_dashboard(scope, id, load: []), do: {:ok, dashboard.id}
  end

  defp favorite_target(scope, :package, slug) do
    with {:ok, instance} <- Dashboards.get_enabled_instance_by_slug(slug, scope: scope), do: {:ok, instance.route_slug}
  end

  # What an entry needs besides its record: the folders above it and the favorites.
  defp context(scope, results, favorite_keys) do
    folder_ids =
      for result <- results, %{} = result <- [result], {_kind, %{entries: entries}} <- result, entry <- entries do
        Map.get(entry, :parent_id) || Map.get(entry, :folder_id)
      end

    %{paths: Catalog.paths(scope, folder_ids), favorites: favorite_keys}
  end

  defp page(%{"page" => page}) when is_binary(page) do
    case Integer.parse(page) do
      {number, ""} when number in 0..@max_page//1 -> {:ok, number}
      _ -> {:error, {:invalid, "page must be a number from 0"}}
    end
  end

  defp page(%{"page" => _page}), do: {:error, {:invalid, "page must be a number from 0"}}
  defp page(_params), do: {:ok, 0}

  defp open(scope, id, folder_id) do
    if String.trim(id) == "", do: {:error, :not_found}, else: RuntimeData.open(scope, id, folder_id)
  end

  # Postgres refuses a text with a null character.
  defp search_text(params) do
    text = params["q"] || ""

    if is_binary(text) and not String.contains?(text, <<0>>),
      do: {:ok, text},
      else: {:error, {:invalid, "q must be text"}}
  end

  defp folder(params) do
    case params["folder"] do
      empty when empty in [nil, ""] -> {:ok, nil}
      id when is_binary(id) -> {:ok, id}
      _ -> {:error, {:invalid, "folder must be an id"}}
    end
  end

  defp favorite_params(%{"type" => type, "id" => id, "favorite" => favorite?})
       when type in ["authored", "package"] and is_binary(id) and id != "" and is_boolean(favorite?) do
    {:ok, if(type == "authored", do: :authored, else: :package), id, favorite?}
  end

  defp favorite_params(_params), do: {:error, {:invalid, "Expected type, id and favorite"}}

  defp panel_params(params) do
    variables = Map.get(params, "variables", %{})
    time = params["time"]

    cond do
      not (is_map(variables) and Enum.all?(variables, fn {_name, value} -> is_binary(value) end)) ->
        {:error, {:invalid, "variables must map names to strings"}}

      not (is_nil(time) or time in QueryTokens.time_ranges()) ->
        {:error, {:invalid, "time must be null or one of " <> Enum.join(QueryTokens.time_ranges(), ", ")}}

      true ->
        with {:ok, folder_id} <- folder(params), do: {:ok, folder_id, variables, time}
    end
  end

  defp respond(conn, answer) do
    case answer.() do
      {:ok, %Plug.Conn{} = answered} -> answered
      {:ok, body} -> json(conn, body)
      {:error, {:invalid, message}} -> MobileErrors.invalid(conn, message)
      {:error, :not_found} -> MobileErrors.not_found(conn)
      {:error, %Forbidden{}} -> MobileErrors.not_found(conn)
      {:error, reason} -> unavailable(conn, reason)
    end
  rescue
    error in @read_errors ->
      unavailable(conn, error)
  end

  defp unavailable(conn, reason) do
    text = if is_exception(reason), do: Exception.message(reason), else: inspect(reason)
    Logger.warning("Mobile dashboard read failed: #{text}")
    MobileErrors.unavailable(conn)
  end
end
