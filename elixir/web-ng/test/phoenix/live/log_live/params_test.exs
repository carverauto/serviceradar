defmodule ServiceRadarWebNGWeb.LogLive.ParamsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.Component
  alias Phoenix.LiveView.Lifecycle
  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.LogLive.Index, as: LogLiveIndex
  alias ServiceRadarWebNGWeb.NetflowVisualize.State, as: NFState

  @moduletag :db_free

  test "legacy tab query redirects via push_navigate without resolving params" do
    socket = mounted_socket()

    {:noreply, redirected} =
      LogLiveIndex.handle_params(
        %{"tab" => "events", "q" => "in:events"},
        "http://localhost/observability?tab=events&q=in%3Aevents",
        socket
      )

    assert redirected.redirected ==
             {:live, :redirect, %{kind: :replace, to: "/observability/events?q=in%3Aevents"}}

    assert redirected.assigns.active_tab == "logs"
    assert redirected.assigns.current_params == %{}
  end

  test "resolves all observability tab paths to their expected entities, limits, and service filter flags" do
    authorized_scope =
      Scope.for_user(
        %{id: "00000000-0000-0000-0000-000000000010", email: "operator@example.com", role: :operator},
        permissions:
          MapSet.new([
            "observability.logs.view",
            "observability.traces.view",
            "observability.metrics.view"
          ])
      )

    cases = [
      {"/observability/logs", "logs", "logs", 20, true},
      {"/logs", "logs", "logs", 20, true},
      {"/observability/traces", "traces", "otel_trace_summaries", 20, true},
      {"/observability/metrics", "metrics", "otel_metrics", 20, true},
      {"/observability/events", "events", "events", 20, false},
      {"/observability/alerts", "alerts", "alerts", 25, false},
      {"/observability/netflows", "netflows", "flows", 50, false}
    ]

    for {path, expected_tab, expected_entity, expected_limit, expected_picker_allowed} <- cases do
      socket = mounted_socket(scope: authorized_scope)

      {:noreply, resolved} =
        LogLiveIndex.handle_params(
          %{"service_filter" => "not_carried"},
          "http://localhost" <> path <> "?service_filter=not_carried",
          socket
        )

      assert resolved.assigns.active_tab == expected_tab
      assert resolved.assigns.srql.entity == expected_entity
      assert resolved.assigns.srql.default_limit == expected_limit
      assert resolved.assigns.srql.page_path == path
      assert resolved.assigns.limit == expected_limit
      assert resolved.assigns.service_filter_notice? == true
      assert resolved.assigns.service_filter_allowed? == expected_picker_allowed
    end

    # Without permissions or with a nil scope, the service filter is disallowed even on signal tabs.
    unauthorized_scope =
      Scope.for_user(
        %{id: "00000000-0000-0000-0000-000000000011", email: "viewer@example.com", role: :viewer},
        permissions: MapSet.new()
      )

    for scope <- [unauthorized_scope, nil] do
      {:noreply, denied} =
        LogLiveIndex.handle_params(
          %{},
          "http://localhost/observability/logs",
          mounted_socket(scope: scope)
        )

      assert denied.assigns.active_tab == "logs"
      assert denied.assigns.service_filter_allowed? == false
      assert denied.assigns.service_filter_notice? == false
    end
  end

  test "disconnected mount resolves params without starting async tab loads" do
    socket = mounted_socket()

    {:noreply, resolved} =
      LogLiveIndex.handle_params(
        %{"q" => "in:logs severity:error"},
        "http://localhost/observability/logs?q=in%3Alogs+severity%3Aerror",
        socket
      )

    assert resolved.assigns.active_tab == "logs"
    assert resolved.assigns.srql.query == "in:logs severity:error time:last_24h"
    assert resolved.assigns.srql.loading == true
    refute Map.has_key?(resolved.assigns, :tab_load_request)
    assert resolved.assigns.log_view_params == %{"q" => "in:logs severity:error"}
    assert render_component(&LogLiveIndex.render/1, resolved.assigns) =~ "Logs"
    refute_receive {:phoenix, :async_result, _}, 50
  end

  test "same-tab query change preserves loaded data while tab switch resets it, and both clear alert selection" do
    seeded_netflow = %{"src_endpoint_ip" => "192.0.2.10", "dst_endpoint_ip" => "198.51.100.20"}

    seeded =
      mounted_socket()
      |> Component.assign(:_initial_load_done, true)
      |> Component.assign(:_loaded_tab, "netflows")
      |> Component.assign(:active_tab, "netflows")
      |> Component.assign(:logs, [%{"id" => "log-1"}])
      |> Component.assign(:netflows, [seeded_netflow])
      |> Component.assign(:selected_netflow, seeded_netflow)
      |> Component.assign(:netflow_top_talkers, [%{"ip" => "192.0.2.10"}])
      |> Component.assign(:otlp_metric_names, ["http.server.duration"])
      |> Component.assign(:alert_selection, MapSet.new(["alert-1", "alert-2"]))
      |> Component.assign(:alert_bulk_result, %{updated: 2})

    # Same-tab query change keeps visible rows and panels, but invalidates alert selection.
    {:noreply, same_tab} =
      LogLiveIndex.handle_params(
        %{"q" => "in:flows time:last_6h"},
        "http://localhost/observability/netflows?q=in%3Aflows+time%3Alast_6h",
        seeded
      )

    assert same_tab.assigns.active_tab == "netflows"
    assert same_tab.assigns.netflows == [seeded_netflow]
    assert same_tab.assigns.selected_netflow == seeded_netflow
    assert same_tab.assigns.netflow_top_talkers == [%{"ip" => "192.0.2.10"}]
    assert same_tab.assigns.otlp_metric_names == ["http.server.duration"]
    assert same_tab.assigns.alert_selection == MapSet.new()
    assert same_tab.assigns.alert_bulk_result == nil

    # Cross-tab switch resets all list and panel assigns AND clears alert selection.
    {:noreply, switched} =
      LogLiveIndex.handle_params(
        %{},
        "http://localhost/observability/alerts",
        seeded
      )

    assert switched.assigns.active_tab == "alerts"
    assert switched.assigns.logs == []
    assert switched.assigns.netflows == []
    assert switched.assigns.selected_netflow == nil
    assert switched.assigns.netflow_context == nil
    assert switched.assigns.netflow_top_talkers == []
    assert switched.assigns.netflow_geo_heatmap == []
    assert switched.assigns.netflow_sankey == %{edges: [], sources: [], mids: [], dests: []}
    assert switched.assigns.otlp_metric_names == []
    assert switched.assigns.otlp_metric_series == []
    assert switched.assigns.alert_selection == MapSet.new()
    assert switched.assigns.alert_bulk_result == nil
  end

  test "netflows params apply default query, restore encoded nf state, and reject malformed values safely" do
    # Blank q on netflows gets default window query; explicit q is preserved.
    {:noreply, defaulted} =
      LogLiveIndex.handle_params(%{}, "http://localhost/observability/netflows", mounted_socket())

    assert defaulted.assigns.current_params["q"] == "in:flows time:last_1h sort:time:desc"
    assert defaulted.assigns.srql.query == "in:flows time:last_1h sort:time:desc"
    assert defaulted.assigns.netflow_view == "overview"
    assert defaulted.assigns.netflow_stack_mode == "ports"
    assert defaulted.assigns.netflow_graph_mode == "stacked"
    assert defaulted.assigns.netflow_auto_open == false

    # Encoded nf state maps graph=sankey -> view=topology, dims=[src_ip] -> stack=talkers, and time window.
    {:ok, nf_param} =
      NFState.encode_param(%{
        "graph" => "sankey",
        "time" => "last_6h",
        "dims" => ["src_ip"]
      })

    {:noreply, restored} =
      LogLiveIndex.handle_params(
        %{
          "nf" => nf_param,
          "compact" => "true",
          "talker_cidr" => "24",
          "compare" => "yesterday",
          "geo" => "src",
          "sankey_prefix" => "16",
          "open_flow" => "1"
        },
        "http://localhost/observability/netflows?nf=" <> nf_param,
        mounted_socket()
      )

    assert restored.assigns.current_params["q"] =~ "time:last_6h"
    assert restored.assigns.netflow_view == "topology"
    assert restored.assigns.netflow_stack_mode == "talkers"
    assert restored.assigns.netflow_graph_mode == "sankey"
    assert restored.assigns.netflow_compact? == true
    assert restored.assigns.netflow_talker_cidr == 24
    assert restored.assigns.netflow_compare_mode == "yesterday"
    assert restored.assigns.netflow_geo_side == "src"
    assert restored.assigns.netflow_sankey_prefix == 16
    assert restored.assigns.netflow_auto_open == true
    assert restored.assigns.netflow_viz_state["graph"] == "sankey"

    # Malformed nf and out-of-range params fall back to defaults; open_flow is ignored off netflows.
    {:noreply, fallback} =
      LogLiveIndex.handle_params(
        %{
          "nf" => "v1-not-valid-base64!!!",
          "talker_cidr" => "12",
          "compare" => "bogus",
          "geo" => "both",
          "sankey_prefix" => "8",
          "stack" => "other",
          "view" => "unknown",
          "graph" => "pie",
          "open_flow" => "1"
        },
        "http://localhost/observability/logs?open_flow=1",
        mounted_socket()
      )

    assert fallback.assigns.active_tab == "logs"
    assert fallback.assigns.netflow_viz_state == NFState.default()
    assert fallback.assigns.netflow_talker_cidr == nil
    assert fallback.assigns.netflow_compare_mode == "off"
    assert fallback.assigns.netflow_geo_side == "dst"
    assert fallback.assigns.netflow_sankey_prefix == 24
    assert fallback.assigns.netflow_stack_mode == "ports"
    assert fallback.assigns.netflow_view == "overview"
    assert fallback.assigns.netflow_graph_mode == "stacked"
    assert fallback.assigns.netflow_auto_open == false
  end

  test "metrics view and selected metric only apply on the metrics tab in points mode" do
    {:noreply, points} =
      LogLiveIndex.handle_params(
        %{"mview" => "points", "metric" => "  http.server.duration  "},
        "http://localhost/observability/metrics?mview=points&metric=http.server.duration",
        mounted_socket()
      )

    assert points.assigns.active_tab == "metrics"
    assert points.assigns.metrics_view == "points"
    assert points.assigns.otlp_selected_metric == "http.server.duration"

    {:noreply, samples} =
      LogLiveIndex.handle_params(
        %{"mview" => "samples", "metric" => "http.server.duration"},
        "http://localhost/observability/metrics?mview=samples&metric=http.server.duration",
        mounted_socket()
      )

    assert samples.assigns.metrics_view == "samples"
    assert samples.assigns.otlp_selected_metric == nil

    {:noreply, on_logs} =
      LogLiveIndex.handle_params(
        %{"mview" => "points", "metric" => "http.server.duration"},
        "http://localhost/observability/logs?mview=points&metric=http.server.duration",
        mounted_socket()
      )

    assert on_logs.assigns.active_tab == "logs"
    assert on_logs.assigns.metrics_view == "samples"
    assert on_logs.assigns.otlp_selected_metric == nil
  end

  test "live-tail flags stay on only for unchanged head navigation on the same tab" do
    base_params = %{"q" => "in:events time:last_1h"}

    live_events =
      mounted_socket()
      |> Component.assign(:_initial_load_done, true)
      |> Component.assign(:_loaded_tab, "events")
      |> Component.assign(:active_tab, "events")
      |> Component.assign(:events_live?, true)
      |> Component.assign(:logs_live?, true)
      |> Component.assign(:current_params, base_params)
      |> Component.assign(:pagination_page, 1)

    # Same tab + same tracked query params at page 1 keeps events_live? on and clears inactive tabs.
    {:noreply, kept} =
      LogLiveIndex.handle_params(
        Map.put(base_params, "service_filter", "not_carried"),
        "http://localhost/observability/events",
        live_events
      )

    assert kept.assigns.events_live? == true
    assert kept.assigns.logs_live? == false

    # Changing q disables live tail.
    {:noreply, changed_query} =
      LogLiveIndex.handle_params(
        %{"q" => "in:events severity:high"},
        "http://localhost/observability/events",
        live_events
      )

    assert changed_query.assigns.events_live? == false

    # A cursor param or pagination_page > 1 disables live tail even when q is unchanged.
    {:noreply, with_cursor} =
      LogLiveIndex.handle_params(
        Map.put(base_params, "cursor", "synthetic-cursor"),
        "http://localhost/observability/events",
        live_events
      )

    assert with_cursor.assigns.events_live? == false

    {:noreply, paged} =
      LogLiveIndex.handle_params(
        base_params,
        "http://localhost/observability/events",
        Component.assign(live_events, :pagination_page, 2)
      )

    assert paged.assigns.events_live? == false
  end

  defp mounted_socket(opts \\ []) do
    scope =
      Keyword.get_lazy(opts, :scope, fn ->
        Scope.for_user(
          %{
            id: "00000000-0000-0000-0000-000000000001",
            email: "operator@example.com",
            role: :operator,
            timezone: "Etc/UTC"
          },
          permissions: MapSet.new(["observability.logs.view"])
        )
      end)

    unconnected = %Socket{
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      view: LogLiveIndex,
      root_pid: nil,
      transport_pid: nil,
      private: %{live_temp: %{}, lifecycle: %Lifecycle{}},
      assigns: %{
        __changed__: %{},
        flash: %{},
        live_action: Keyword.get(opts, :live_action),
        current_scope: scope
      }
    }

    {:ok, mounted} = LogLiveIndex.mount(%{}, %{}, unconnected)
    mounted
  end
end
