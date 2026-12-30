defmodule ServiceRadarWebNGWeb.ExploreLive.Index do
  @moduledoc """
  Universal SRQL Query Explorer (`/explore?q=...`).

  Executes any RBAC-authorized SRQL query across all 100 entities and all query
  shapes (`:rows`, `:stats`, `:downsample`) with automatic top-level
  visualizations, empty-column pruning, zero raw JSON, and clickable detail
  modals with on-demand async series history.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNGWeb.SRQL.Catalog
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage
  alias ServiceRadarWebNGWeb.SRQL.ResultPresenter
  alias ServiceRadarWebNGWeb.SRQL.ResultViewer

  @default_limit 100
  @max_limit 100
  @default_entity "devices"

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "SRQL Explorer")
     |> assign(:current_path, "/explore")
     |> assign(:results, [])
     |> assign(:limit, @default_limit)
     |> assign(:pagination_page, 1)
     |> assign(:selected_result, nil)
     |> assign(:series_rows, [])
     |> assign(:series_loading, false)
     |> assign(:series_error, nil)
     |> assign(:chart_mode, "auto")
     |> assign(:series_request_ref, nil)
     |> assign(:entity_meta, Catalog.entity(@default_entity))
     |> assign(:query_shape, :rows)
     |> SRQLPage.init(@default_entity, default_limit: @default_limit)}
  end

  @impl true
  def handle_params(params, uri, socket) do
    raw_query = Map.get(params, "q")

    entity =
      if is_binary(raw_query) and String.trim(raw_query) != "" do
        case SRQLPage.entity_from_query(raw_query) do
          nil -> @default_entity
          ent -> Catalog.entity(ent).id
        end
      else
        @default_entity
      end

    entity_meta = Catalog.entity(entity)

    socket =
      socket
      |> clear_detail_state()
      |> assign(:entity_meta, entity_meta)
      |> SRQLPage.init(entity, default_limit: @default_limit)
      |> SRQLPage.load_list(params, uri, :results,
        default_limit: @default_limit,
        max_limit: @max_limit
      )

    shape = SRQLPage.query_shape(socket.assigns.srql.query)
    {:noreply, assign(socket, :query_shape, shape)}
  end

  @impl true
  def handle_event("open_srql_result_detail", %{"index" => raw_index}, socket) do
    with {idx, ""} <- Integer.parse(to_string(raw_index)),
         row when is_map(row) <- Enum.at(socket.assigns.results, idx) do
      socket =
        socket
        |> assign(:selected_result, %{index: idx, row: row})
        |> assign(:chart_mode, "auto")
        |> assign(:series_rows, [])
        |> assign(:series_error, nil)
        |> maybe_fetch_series(row)

      {:noreply, socket}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_srql_result_detail", _params, socket) do
    {:noreply, clear_detail_state(socket)}
  end

  def handle_event("select_srql_result_chart_mode", %{"mode" => mode}, socket) do
    {:noreply, assign(socket, :chart_mode, ResultPresenter.normalize_chart_mode(mode))}
  end

  def handle_event(event, params, socket) do
    {:noreply, SRQLPage.handle_event(socket, event, params, fallback_path: "/explore")}
  end

  @impl true
  def handle_async({:srql_result_series, ref}, {:ok, {:ok, rows}}, socket) do
    if socket.assigns.series_request_ref == ref do
      {:noreply,
       socket
       |> assign(:series_rows, rows)
       |> assign(:series_loading, false)
       |> assign(:series_error, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:srql_result_series, ref}, {:ok, {:error, reason}}, socket) do
    if socket.assigns.series_request_ref == ref do
      {:noreply,
       socket
       |> assign(:series_loading, false)
       |> assign(:series_error, to_string(reason))}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:srql_result_series, ref}, {:exit, _reason}, socket) do
    if socket.assigns.series_request_ref == ref do
      {:noreply,
       socket
       |> assign(:series_loading, false)
       |> assign(:series_error, "series history request failed")}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    domain_route = dedicated_domain_route(assigns.entity_meta)
    domain_href = domain_href(domain_route, assigns.entity_meta, assigns.srql.query)
    timezone = user_timezone(assigns.current_scope)

    assigns =
      assigns
      |> assign(:domain_route, domain_route)
      |> assign(:domain_href, domain_href)
      |> assign(:timezone, timezone)

    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path={@current_path}
      srql={@srql}
      shell={:operations}
    >
      <div id="explore-live" class="mx-auto flex w-full max-w-7xl flex-col gap-4 p-6">
        <header class="flex flex-wrap items-center justify-between gap-3">
          <div class="flex flex-wrap items-center gap-2">
            <h1 class="text-lg font-semibold text-sr-ink">SRQL Explorer</h1>
            <.ui_badge :if={@entity_meta} variant="outline" size="xs">
              {@entity_meta.label}
            </.ui_badge>
            <.ui_badge variant="ghost" size="xs">
              {shape_label(@query_shape)}
            </.ui_badge>
            <span
              :if={is_nil(@srql.error) && @results != []}
              class="text-xs tabular-nums text-sr-muted"
            >
              {length(@results)} {if length(@results) == 1, do: "row", else: "rows"}
            </span>
          </div>

          <div class="flex items-center gap-2">
            <.link
              :if={@domain_href}
              id="explore-open-domain"
              navigate={@domain_href}
              class="text-sm font-medium text-sr-brand hover:underline"
            >
              Open in {@entity_meta.label}
            </.link>
          </div>
        </header>

        <ResultViewer.render
          rows={@results}
          srql={@srql}
          limit={@limit}
          current_page={@pagination_page}
          timezone={@timezone}
          base_path="/explore"
          id_prefix="explore-result"
          selected_result={@selected_result}
          series_rows={@series_rows}
          series_loading={@series_loading}
          series_error={@series_error}
          chart_mode={@chart_mode}
        />
      </div>
    </Layouts.app>
    """
  end

  defp maybe_fetch_series(socket, row) do
    if connected?(socket) and ResultPresenter.metric_row?(socket.assigns.srql, row) do
      case ResultPresenter.build_series_query(socket.assigns.srql, row) do
        query when is_binary(query) ->
          ref = make_ref()
          scope = socket.assigns.current_scope
          mod = srql_module()

          socket
          |> assign(:series_loading, true)
          |> assign(:series_request_ref, ref)
          |> start_async({:srql_result_series, ref}, fn ->
            case mod.query(query, %{limit: 200, scope: scope}) do
              {:ok, %{"results" => rows}} when is_list(rows) -> {:ok, rows}
              {:ok, _} -> {:ok, []}
              {:error, reason} -> {:error, inspect(reason)}
            end
          end)

        _ ->
          assign(socket, :series_loading, false)
      end
    else
      assign(socket, :series_loading, false)
    end
  end

  defp clear_detail_state(socket) do
    socket
    |> assign(:selected_result, nil)
    |> assign(:series_rows, [])
    |> assign(:series_loading, false)
    |> assign(:series_error, nil)
    |> assign(:chart_mode, "auto")
    |> assign(:series_request_ref, nil)
  end

  defp dedicated_domain_route(%{route: route}) when is_binary(route) and route != "" and route != "/explore", do: route
  defp dedicated_domain_route(_), do: nil

  defp domain_href(nil, _meta, _query), do: nil

  defp domain_href(route, meta, query) do
    params =
      meta
      |> Map.get(:route_params, %{})
      |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
      |> Map.new(fn {k, v} -> {to_string(k), to_string(v)} end)

    params =
      if is_binary(query) and query != "" and SRQLPage.query_shape(query) == :rows do
        Map.put(params, "q", query)
      else
        params
      end

    if params == %{} do
      route
    else
      route <> "?" <> URI.encode_query(params)
    end
  end

  defp shape_label(:stats), do: "Stats"
  defp shape_label(:downsample), do: "Time Series"
  defp shape_label(_), do: "Rows"

  defp srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  defp user_timezone(%{user: %{timezone: tz}}) when is_binary(tz) and tz != "", do: tz
  defp user_timezone(_), do: "Etc/UTC"
end
