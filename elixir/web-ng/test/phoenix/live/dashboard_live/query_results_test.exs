defmodule ServiceRadarWebNGWeb.DashboardLive.QueryResultsTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.DashboardLive.Index
  alias ServiceRadarWebNGWeb.DashboardLive.Index.QueryResults
  alias ServiceRadarWebNGWeb.SRQL.Page

  @moduletag :db_free
  @query ~s(in:timeseries_metrics uid:"sr:host-alpha" metric_type:icmp time:last_1h bucket:5m agg:avg series:metric_name limit:1000)

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__)

    on_exit(fn ->
      if previous do
        Application.put_env(:serviceradar_web_ng, :srql_module, previous)
      else
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)

    :ok
  end

  test "a metric query routed to the dashboard executes with scope and displays its timestamp, series and value" do
    row = %{"timestamp" => "1999-06-15T00:00:00Z", "series" => "icmp_response_time_ns", "value" => 250_000}
    Process.put(:dashboard_query_response, {:ok, %{"results" => [row]}})

    assert Page.route_target_for_query(@query, "/devices") == {"/dashboard", %{}}
    socket = load_query()
    # The query asks for limit:1000; the results table holds at most one page.
    assert_receive {:dashboard_query, @query, %{limit: 100, scope: %{test_pid: owner}}}
    assert owner == self()
    assert socket.assigns.query_results == [row]

    document = render_results(socket)
    assert LazyHTML.text(LazyHTML.query(document, "#dashboard-query-table")) =~ "icmp_response_time_ns"
    assert LazyHTML.text(document) =~ "250,000"
    assert LazyHTML.attribute(LazyHTML.query(document, "time"), "datetime") == ["1999-06-15T00:00:00Z"]
  end

  test "empty results and query failures are displayed explicitly" do
    Process.put(:dashboard_query_response, {:ok, %{"results" => []}})
    assert load_query() |> render_results() |> LazyHTML.text() =~ "No results for this query and time window."

    Process.put(:dashboard_query_response, {:error, "invented query failure"})
    document = render_results(load_query())
    assert LazyHTML.text(LazyHTML.query(document, "#dashboard-query-error")) =~ "invented query failure"
  end

  test "pagination executes the next cursor while preserving query and scope" do
    Process.put(:dashboard_query_response, {:ok, %{"results" => [], "pagination" => %{"next_cursor" => "next-page"}}})
    socket = load_query()
    assert_receive {:dashboard_query, @query, _}

    assert {:noreply, socket} = Index.handle_event("srql_paginate", %{"cursor" => "next-page", "page" => "2"}, socket)
    assert_receive {:dashboard_query, @query, %{cursor: "next-page", scope: %{test_pid: owner}}}
    assert owner == self()
    assert socket.assigns.pagination_page == 2
  end

  def query(query, opts) do
    send(opts.scope.test_pid, {:dashboard_query, query, opts})
    Process.get(:dashboard_query_response)
  end

  test "the disconnected render runs no query" do
    Process.put(:dashboard_query_response, {:ok, %{"results" => [%{"id" => "row"}]}})
    socket = load_query(%Socket{assigns: %{__changed__: %{}, current_scope: %{test_pid: self()}}})
    refute_received {:dashboard_query, _, _}
    assert socket.assigns.query_results == []
  end

  test "preserves ordered viz columns beyond 10 columns and keeps 10-column default when viz is absent" do
    ordered_cols = for idx <- 1..15, do: "col_#{String.pad_leading(Integer.to_string(idx), 2, "0")}"
    row = Map.new(ordered_cols, fn col -> {col, "val_#{col}"} end)
    viz = %{"columns" => Enum.map(ordered_cols, &%{"name" => &1})}

    with_viz_html =
      render_component(&QueryResults.render/1,
        rows: [row],
        srql: %{error: nil, pagination: %{}, query: "in:horizon_bgp limit:5", viz: viz},
        limit: 5,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    with_viz_headers =
      with_viz_html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#dashboard-query-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert with_viz_headers == ordered_cols

    without_viz_html =
      render_component(&QueryResults.render/1,
        rows: [row],
        srql: %{error: nil, pagination: %{}, query: "in:horizon_bgp limit:5"},
        limit: 5,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    without_viz_headers =
      without_viz_html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#dashboard-query-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert length(without_viz_headers) == 10
  end

  test "falls back to row keys when viz columns do not cover aggregate or projected row shape" do
    devices_viz = %{
      "columns" => [
        %{"name" => "uid"},
        %{"name" => "hostname"},
        %{"name" => "ip"},
        %{"name" => "device_type"}
      ]
    }

    aggregate_html =
      render_component(&QueryResults.render/1,
        rows: [%{"type" => "router", "total" => 5}],
        srql: %{
          error: nil,
          pagination: %{},
          query: "in:devices stats:count() as total by type",
          viz: devices_viz
        },
        limit: 10,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    aggregate_doc = LazyHTML.from_fragment(aggregate_html)

    aggregate_headers =
      aggregate_doc
      |> LazyHTML.query("#dashboard-query-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert Enum.sort(aggregate_headers) == ["total", "type"]
    refute "uid" in aggregate_headers
    refute "hostname" in aggregate_headers
    assert LazyHTML.text(LazyHTML.query(aggregate_doc, "#dashboard-query-table tbody")) =~ "router"
    assert LazyHTML.text(LazyHTML.query(aggregate_doc, "#dashboard-query-table tbody")) =~ "5"

    ignored_alias_viz = %{"columns" => [%{"field" => "wrong"}, %{name: "also_wrong"}, :atom_col]}

    alias_html =
      render_component(&QueryResults.render/1,
        rows: [%{"event_id" => "evt-1", "pathsense_band" => "unusual"}],
        srql: %{error: nil, pagination: %{}, query: "in:horizon_bgp limit:5", viz: ignored_alias_viz},
        limit: 5,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    alias_headers =
      alias_html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#dashboard-query-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert Enum.sort(alias_headers) == ["event_id", "pathsense_band"]
  end

  defp load_query(socket \\ connected_socket()) do
    {:noreply, socket} = Index.handle_params(%{"q" => @query}, "/dashboard?#{URI.encode_query(%{"q" => @query})}", socket)
    socket
  end

  defp connected_socket do
    %Socket{transport_pid: self(), assigns: %{__changed__: %{}, current_scope: %{test_pid: self()}}}
  end

  defp render_results(socket) do
    (&QueryResults.render/1)
    |> render_component(
      rows: socket.assigns.query_results,
      srql: socket.assigns.srql,
      limit: socket.assigns.limit,
      current_page: socket.assigns.pagination_page,
      timezone: "Etc/UTC"
    )
    |> LazyHTML.from_fragment()
  end
end
