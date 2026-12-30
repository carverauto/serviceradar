defmodule ServiceRadarWebNGWeb.DashboardHubLive.Srql do
  @moduledoc """
  The hub's `in:dashboards` SRQL top bar: its assign and its builder events.

  A submitted query becomes a catalog search (`Items.search_filters/1`), so the
  bar searches the whole catalog rather than the folder on screen.
  """

  use ServiceRadarWebNGWeb, :verified_routes

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_patch: 2]

  alias ServiceRadarWebNGWeb.SRQL.Builder, as: SRQLBuilder
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  @dashboard_entities ~w(dashboards dashboard authored_dashboards authored_dashboard)

  @default_query "in:dashboards limit:100"
  @current_path "/dashboards"

  def default_query, do: @default_query

  def assign_srql(socket, query), do: assign(socket, :srql, srql(query))

  def handle_event("srql_change", %{"q" => query}, socket) do
    {:noreply, update(socket, %{draft: query})}
  end

  def handle_event("srql_submit", params, socket) do
    raw_query =
      params
      |> Map.get("q", socket.assigns.srql[:draft] || @default_query)
      |> to_string()
      |> String.trim()

    entity = SRQLPage.entity_from_query(raw_query)

    if is_binary(entity) and entity not in @dashboard_entities do
      {:noreply, SRQLPage.handle_event(socket, "srql_submit", params, fallback_path: "/dashboard")}
    else
      query = normalize(raw_query)
      {:noreply, push_patch(socket, to: ~p"/dashboards?#{%{q: query}}")}
    end
  end

  def handle_event("srql_reset", _params, socket) do
    {:noreply, push_patch(socket, to: ~p"/dashboards")}
  end

  def handle_event("srql_builder_toggle", _params, socket) do
    {:noreply, update(socket, %{builder_open: !socket.assigns.srql[:builder_open]})}
  end

  def handle_event("srql_builder_change", %{"builder" => params}, socket) do
    builder = SRQLBuilder.update(socket.assigns.srql[:builder], params)
    query = SRQLBuilder.build(builder)
    {:noreply, update(socket, %{builder: builder, draft: query, query: query})}
  end

  def handle_event("srql_builder_add_filter", _params, socket) do
    builder = socket.assigns.srql[:builder] || SRQLBuilder.default_state("dashboards", 100)
    next = %{"field" => "title", "op" => "contains", "value" => ""}
    builder = Map.put(builder, "filters", (Map.get(builder, "filters", []) || []) ++ [next])
    query = SRQLBuilder.build(builder)
    {:noreply, update(socket, %{builder: builder, draft: query, query: query})}
  end

  def handle_event("srql_builder_remove_filter", %{"idx" => idx}, socket) do
    builder = socket.assigns.srql[:builder] || SRQLBuilder.default_state("dashboards", 100)
    index = parse_int(idx)

    filters =
      builder
      |> Map.get("filters", [])
      |> Enum.with_index()
      |> Enum.reject(fn {_filter, i} -> i == index end)
      |> Enum.map(fn {filter, _i} -> filter end)

    builder = Map.put(builder, "filters", filters)
    query = SRQLBuilder.build(builder)
    {:noreply, update(socket, %{builder: builder, draft: query, query: query})}
  end

  def handle_event("srql_builder_apply", _params, socket) do
    query = SRQLBuilder.build(socket.assigns.srql[:builder] || %{})
    {:noreply, update(socket, %{query: query, draft: query})}
  end

  def handle_event("srql_builder_run", _params, socket) do
    query = SRQLBuilder.build(socket.assigns.srql[:builder] || %{})
    {:noreply, push_patch(socket, to: ~p"/dashboards?#{%{q: query}}")}
  end

  def normalize(query) when is_binary(query) do
    query = String.trim(query)

    cond do
      query == "" -> @default_query
      String.contains?(query, "in:dashboards") -> query
      true -> "in:dashboards #{query} limit:100"
    end
  end

  def normalize(_query), do: @default_query

  defp srql(query) do
    query = normalize(query)

    {supported?, builder} =
      case SRQLBuilder.parse(query) do
        {:ok, builder} -> {true, builder}
        {:error, _reason} -> {false, SRQLBuilder.default_state("dashboards", 100)}
      end

    %{
      enabled: true,
      placement: :topbar,
      entity: "dashboards",
      page_path: @current_path,
      query: query,
      draft: query,
      error: nil,
      loading: false,
      builder_available: true,
      builder_open: false,
      builder_supported: supported?,
      builder_sync: supported?,
      builder: builder
    }
  end

  defp update(socket, attrs), do: assign(socket, :srql, Map.merge(socket.assigns.srql, attrs))

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _ -> -1
    end
  end

  defp parse_int(value) when is_integer(value), do: value
  defp parse_int(_value), do: -1
end
