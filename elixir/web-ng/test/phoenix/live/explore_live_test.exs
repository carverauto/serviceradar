defmodule ServiceRadarWebNGWeb.ExploreLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.ExploreLive.Index
  alias ServiceRadarWebNGWeb.SRQL.ResultPresenter
  alias ServiceRadarWebNGWeb.SRQL.ResultViewer

  @moduletag :db_free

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

  def query(query, opts) do
    if pid = get_in(opts, [:scope, :test_pid]) do
      send(pid, {:explore_query, query, opts})
    end

    Process.get(:explore_query_response, {:ok, %{"results" => []}})
  end

  describe "ResultPresenter" do
    test "omits empty and unknown placeholder columns while preserving 0, 0.0, and false" do
      rows = [
        %{
          "name" => "vm-alpha",
          "agent_id" => "unknown",
          "gateway_id" => "",
          "metadata" => "{}",
          "tags" => "[]",
          "uptime_seconds" => 0,
          "cpu_pct" => 0.0,
          "active" => false
        }
      ]

      table = ResultPresenter.build_generic_table(%{query: "in:vms"}, rows)

      assert "name" in table.columns
      assert "uptime_seconds" in table.columns
      assert "cpu_pct" in table.columns
      assert "active" in table.columns
      refute "agent_id" in table.columns
      refute "gateway_id" in table.columns
      refute "metadata" in table.columns
      refute "tags" in table.columns
    end

    test "recursively decodes JSON strings and emits zero raw JSON in generic cells" do
      nested = Jason.encode!(%{"region" => "us-example", "tier" => Jason.encode!(%{"zone" => "a"})})
      cell = ResultPresenter.format_generic_cell("properties", nested)

      assert {:chips, chips, 0} = cell
      assert Enum.any?(chips, &(&1 =~ "us-example"))
      assert Enum.all?(chips, &(not String.contains?(&1, "{")))
    end

    test "builds KPI stat cards for single-row stats and bar chart for grouped stats" do
      single =
        ResultPresenter.build_summary_visual(
          %{query: ~s|in:devices stats:"count() as total"|},
          [%{"total" => 42}]
        )

      assert %{kind: :stat_cards, cards: [%{label: "Total", value: "42"}]} = single

      grouped =
        ResultPresenter.build_summary_visual(
          %{query: ~s|in:devices stats:"count() as total by vendor_name"|},
          [
            %{"vendor_name" => "Vendor A", "total" => 10},
            %{"vendor_name" => "Vendor B", "total" => 25}
          ]
        )

      assert %{kind: :bar, chart: %{type: :axis, style: "bar", points: points}} = grouped
      assert length(points) == 2
    end

    test "builds line chart for downsample queries and summary cards for metric rows" do
      downsample =
        ResultPresenter.build_summary_visual(
          %{query: "in:logs bucket:5m agg:count"},
          [
            %{"bucket" => "2026-06-15T00:00:00Z", "count" => 4},
            %{"bucket" => "2026-06-15T00:05:00Z", "count" => 9}
          ]
        )

      assert %{kind: :line, chart: %{type: :axis, style: "line", points: [_, _]}} = downsample

      metric_rows = [
        %{
          "timestamp" => "2026-06-15T00:00:00Z",
          "metric_name" => "cpu_utilization_pct",
          "value" => 62.5,
          "device_id" => "sr:11111111-2222-3333-4444-555555555555"
        },
        %{
          "timestamp" => "2026-06-15T00:01:00Z",
          "metric_name" => "if_response_ns",
          "value" => 2_500_000,
          "device_id" => "gnmi-collector:site-a:collector-01",
          "metric_type" => "gnmi",
          "tags" => %{"producer_kind" => "collector", "worker" => "core-0"}
        }
      ]

      assert %{kind: :metric_cards, cards: [card_cpu, card_gnmi]} =
               ResultPresenter.build_summary_visual(%{query: "in:timeseries_metrics"}, metric_rows)

      assert card_cpu.visual_type == :gauge
      assert card_cpu.formatted_latest == "62.5%"
      assert card_gnmi.collector_target? == true
      assert card_gnmi.formatted_latest == "2.5 ms"
    end
  end

  describe "ExploreLive.Index and ResultViewer" do
    test "mounts, loads grouped stats query, renders bar summary, and opens/closes detail modal" do
      query_str = ~s|in:devices stats:"count() as total by vendor_name"|
      rows = [%{"vendor_name" => "Vendor A", "total" => 12}, %{"vendor_name" => "Vendor B", "total" => 7}]
      Process.put(:explore_query_response, {:ok, %{"results" => rows}})

      {:ok, socket} = Index.mount(%{}, %{}, connected_socket())

      {:noreply, socket} =
        Index.handle_params(%{"q" => query_str}, "/explore?q=#{URI.encode_www_form(query_str)}", socket)

      assert_receive {:explore_query, ^query_str, _opts}
      assert socket.assigns.query_shape == :stats
      assert socket.assigns.results == rows

      html = render_viewer(socket)
      doc = LazyHTML.from_fragment(html)
      assert Enum.any?(LazyHTML.query(doc, "#explore-result-summary-chart"))
      assert LazyHTML.text(LazyHTML.query(doc, "#explore-result-table")) =~ "Vendor A"

      {:noreply, opened} = Index.handle_event("open_srql_result_detail", %{"index" => "0"}, socket)
      assert opened.assigns.selected_result.index == 0

      modal_html = render_viewer(opened)
      assert modal_html =~ "explore-result-detail-modal"
      assert modal_html =~ "Record Details"

      {:noreply, closed} = Index.handle_event("close_srql_result_detail", %{}, opened)
      assert is_nil(closed.assigns.selected_result)
    end

    test "opens metric detail modal and switches chart mode" do
      query_str = "in:timeseries_metrics metric_type:gnmi limit:10"

      rows = [
        %{
          "timestamp" => "2026-06-15T00:00:00Z",
          "metric_name" => "icmp_response_time_ns",
          "metric_type" => "icmp",
          "value" => 250_000,
          "device_id" => "sr:11111111-2222-3333-4444-555555555555",
          "tags" => Jason.encode!(%{"interface" => "eth0"})
        }
      ]

      Process.put(:explore_query_response, {:ok, %{"results" => rows}})

      {:ok, socket} = Index.mount(%{}, %{}, connected_socket())
      {:noreply, socket} = Index.handle_params(%{"q" => query_str}, "/explore", socket)
      {:noreply, socket} = Index.handle_event("open_srql_result_detail", %{"index" => "0"}, socket)
      {:noreply, socket} = Index.handle_event("select_srql_result_chart_mode", %{"mode" => "bar"}, socket)

      assert socket.assigns.chart_mode == "bar"
      html = render_viewer(socket)
      assert html =~ "Metric Details"
      assert html =~ "Bar Chart"
      assert html =~ "250 µs"
      refute html =~ ~s({"interface":"eth0"})
    end
  end

  defp connected_socket do
    %Socket{transport_pid: self(), assigns: %{__changed__: %{}, current_scope: %{test_pid: self()}}}
  end

  defp render_viewer(socket) do
    render_component(&ResultViewer.render/1,
      rows: socket.assigns.results,
      srql: socket.assigns.srql,
      limit: socket.assigns.limit,
      current_page: socket.assigns.pagination_page,
      timezone: "Etc/UTC",
      base_path: "/explore",
      id_prefix: "explore-result",
      selected_result: socket.assigns.selected_result,
      series_rows: socket.assigns.series_rows,
      series_loading: socket.assigns.series_loading,
      series_error: socket.assigns.series_error,
      chart_mode: socket.assigns.chart_mode
    )
  end
end
