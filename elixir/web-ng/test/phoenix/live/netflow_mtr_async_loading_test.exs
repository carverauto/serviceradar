defmodule ServiceRadarWebNGWeb.NetflowMtrAsyncLoadingTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DiagnosticsLive.Mtr, as: MtrLive
  alias ServiceRadarWebNGWeb.DiagnosticsLive.Mtr.View, as: MtrView
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize, as: NetflowVisualize
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.View.ChartPanel
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.View.FlowsPanel

  @moduletag :db_free

  defmodule SRQLStub do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    def query(query) when is_binary(query), do: query(query, %{})

    @impl true
    def query(query, opts) when is_binary(query) do
      if pid = :persistent_term.get({__MODULE__, :test_pid}, nil) do
        send(pid, {:srql_query, self(), query, opts})
      end

      results =
        if String.contains?(query, "downsample") do
          [%{"timestamp" => "2026-08-30T18:00:00Z", "series" => "tcp", "value" => 512}]
        else
          [
            %{
              "id" => "flow-1",
              "time" => "2026-08-30T18:00:00Z",
              "src_endpoint_ip" => "192.0.2.10",
              "dst_endpoint_ip" => "198.51.100.20",
              "src_endpoint_port" => 50_000,
              "dst_endpoint_port" => 443,
              "protocol_num" => 6,
              "protocol_name" => "tcp",
              "packets_total" => 4,
              "bytes_total" => 512
            }
          ]
        end

      {:ok, %{"results" => results, "pagination" => %{}, "error" => nil}}
    end

    @impl true
    def query_request(%{"query" => query}) when is_binary(query), do: query(query, %{})
    def query_request(_payload), do: {:error, :invalid_request}
  end

  setup do
    previous_srql = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, SRQLStub)
    :persistent_term.put({SRQLStub, :test_pid}, self())

    on_exit(fn ->
      :persistent_term.erase({SRQLStub, :test_pid})

      if is_nil(previous_srql) do
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      else
        Application.put_env(:serviceradar_web_ng, :srql_module, previous_srql)
      end
    end)

    :ok
  end

  describe "NetflowLive.Visualize async loading" do
    test "disconnected handle_params runs no SRQL queries and renders loading indicators" do
      socket = mounted_socket(NetflowVisualize, connected?: false)
      params = %{"q" => "in:flows time:last_1h"}

      {:noreply, disconnected_socket} =
        NetflowVisualize.handle_params(params, "http://localhost/observability/flows?q=in%3Aflows", socket)

      refute_received {:srql_query, _, _, _}
      refute_received {:phoenix, :async_result, _}
      assert disconnected_socket.assigns.netflow_chart_loading? == true
      assert disconnected_socket.assigns.netflow_flows_loading? == true
      assert disconnected_socket.assigns.netflow_chart_request_ref == nil
      assert disconnected_socket.assigns.netflow_flows_request_ref == nil

      visualize_assigns = Map.put(disconnected_socket.assigns, :timezone, "Etc/UTC")
      chart_html = render_component(&ChartPanel.render/1, visualize: visualize_assigns)
      flows_html = render_component(&FlowsPanel.render/1, visualize: visualize_assigns)
      assert chart_html =~ "netflow-chart-loading"
      assert flows_html =~ "netflow-flows-loading"
    end

    test "connected handle_params dispatches chart and flows asynchronously and ignores stale refs" do
      socket = mounted_socket(NetflowVisualize, connected?: true)
      caller = self()

      {:noreply, first_socket} =
        NetflowVisualize.handle_params(
          %{"q" => "in:flows time:last_1h"},
          "http://localhost/observability/flows?q=in%3Aflows+time%3Alast_1h",
          socket
        )

      refute_received {:srql_query, ^caller, _, _}

      first_chart_ref = first_socket.assigns.netflow_chart_request_ref
      first_flows_ref = first_socket.assigns.netflow_flows_request_ref
      assert is_reference(first_chart_ref)
      assert is_reference(first_flows_ref)
      assert first_socket.assigns.netflow_chart_loading? == true
      assert first_socket.assigns.netflow_flows_loading? == true

      stale_chart = await_async_result({:netflow_chart_load, first_chart_ref})
      stale_flows = await_async_result({:netflow_flows_load, first_flows_ref})

      # Navigate to a new query before applying the first round's results.
      {:noreply, second_socket} =
        NetflowVisualize.handle_params(
          %{"q" => "in:flows time:last_6h"},
          "http://localhost/observability/flows?q=in%3Aflows+time%3Alast_6h",
          first_socket
        )

      second_chart_ref = second_socket.assigns.netflow_chart_request_ref
      second_flows_ref = second_socket.assigns.netflow_flows_request_ref
      refute second_chart_ref == first_chart_ref
      refute second_flows_ref == first_flows_ref

      # Stale {:ok, ...} and {:exit, ...} from the first round are ignored.
      {:noreply, after_stale_chart} =
        NetflowVisualize.handle_async({:netflow_chart_load, first_chart_ref}, {:ok, stale_chart}, second_socket)

      assert after_stale_chart.assigns.netflow_chart_loading? == true
      assert after_stale_chart.assigns.netflow_chart_request_ref == second_chart_ref

      {:noreply, after_stale_exit} =
        NetflowVisualize.handle_async({:netflow_flows_load, first_flows_ref}, {:exit, :cancelled}, after_stale_chart)

      assert after_stale_exit.assigns.netflow_flows_loading? == true
      assert after_stale_exit.assigns.netflow_flows_request_ref == second_flows_ref

      {:noreply, after_stale_flows} =
        NetflowVisualize.handle_async({:netflow_flows_load, first_flows_ref}, {:ok, stale_flows}, after_stale_exit)

      assert after_stale_flows.assigns.netflow_flows_loading? == true
      assert after_stale_flows.assigns.netflow_flows_request_ref == second_flows_ref

      # Current round transitions cleanly out of loading.
      fresh_chart = await_async_result({:netflow_chart_load, second_chart_ref})
      fresh_flows = await_async_result({:netflow_flows_load, second_flows_ref})

      {:noreply, chart_loaded} =
        NetflowVisualize.handle_async({:netflow_chart_load, second_chart_ref}, {:ok, fresh_chart}, after_stale_flows)

      {:noreply, both_loaded} =
        NetflowVisualize.handle_async({:netflow_flows_load, second_flows_ref}, {:ok, fresh_flows}, chart_loaded)

      assert both_loaded.assigns.netflow_chart_loading? == false
      assert both_loaded.assigns.netflow_flows_loading? == false
      assert both_loaded.assigns.netflow_chart_request_ref == nil
      assert both_loaded.assigns.netflow_flows_request_ref == nil
    end

    test "connected handle_params with open=first opens flow context asynchronously after flows load" do
      socket = mounted_socket(NetflowVisualize, connected?: true)

      {:noreply, loading_socket} =
        NetflowVisualize.handle_params(
          %{"q" => "in:flows time:last_1h", "open" => "first"},
          "http://localhost/observability/flows?q=in%3Aflows&open=first",
          socket
        )

      assert loading_socket.assigns.netflow_open_first_pending? == true
      assert loading_socket.assigns.selected_flow == nil

      flows_ref = loading_socket.assigns.netflow_flows_request_ref
      synthetic_flow = %{"id" => "flow-synthetic-1", "src_endpoint_ip" => "192.0.2.10"}

      synthetic_result = %{
        flows: [synthetic_flow],
        flows_pagination: %{},
        rdns_map: %{},
        geo_iso2_map: %{},
        flows_window: nil
      }

      {:noreply, opened_socket} =
        NetflowVisualize.handle_async({:netflow_flows_load, flows_ref}, {:ok, synthetic_result}, loading_socket)

      open_ref = opened_socket.assigns.netflow_open_flow_request_ref
      assert is_reference(open_ref)
      assert opened_socket.assigns.netflow_open_first_pending? == false
      assert opened_socket.assigns.selected_flow == synthetic_flow

      {:noreply, context_loaded} =
        NetflowVisualize.handle_async(
          {:netflow_open_flow, open_ref},
          {:ok, %{src_device_uid: "sr:synthetic-1"}},
          opened_socket
        )

      assert context_loaded.assigns.netflow_open_flow_request_ref == nil
      assert context_loaded.assigns.selected_flow_context == %{src_device_uid: "sr:synthetic-1"}
    end

    test "handle_async exits clear loading state without crashing" do
      socket = mounted_socket(NetflowVisualize, connected?: true)

      {:noreply, loading_socket} =
        NetflowVisualize.handle_params(
          %{"q" => "in:flows time:last_1h"},
          "http://localhost/observability/flows?q=in%3Aflows",
          socket
        )

      chart_ref = loading_socket.assigns.netflow_chart_request_ref
      flows_ref = loading_socket.assigns.netflow_flows_request_ref

      {:noreply, after_chart_exit} =
        NetflowVisualize.handle_async({:netflow_chart_load, chart_ref}, {:exit, :timeout}, loading_socket)

      {:noreply, after_both_exits} =
        NetflowVisualize.handle_async({:netflow_flows_load, flows_ref}, {:exit, :killed}, after_chart_exit)

      assert after_both_exits.assigns.netflow_chart_loading? == false
      assert after_both_exits.assigns.netflow_flows_loading? == false
      assert after_both_exits.assigns.netflow_chart_empty_state.kind == :query_error
      assert after_both_exits.assigns.flows == []
    end
  end

  describe "DiagnosticsLive.Mtr async loading" do
    test "disconnected handle_params skips MtrData queries and renders loading indicator" do
      socket = mounted_socket(MtrLive, connected?: false)

      {:noreply, disconnected_socket} =
        MtrLive.handle_params(%{}, "http://localhost/diagnostics/mtr", socket)

      refute_received {:phoenix, :async_result, _}
      assert disconnected_socket.assigns.loading_diagnostics? == true
      assert disconnected_socket.assigns.diagnostics_request_ref == nil
      assert disconnected_socket.assigns.traces == []

      html = render_component(&MtrView.render/1, disconnected_socket.assigns)
      assert html =~ "mtr-diagnostics-loading"
    end

    test "connected handle_params dispatches refresh asynchronously and ignores stale refs" do
      socket = mounted_socket(MtrLive, connected?: true)

      {:noreply, first_socket} =
        MtrLive.handle_params(%{"target" => "192.0.2.10"}, "http://localhost/diagnostics/mtr", socket)

      first_ref = first_socket.assigns.diagnostics_request_ref
      assert is_reference(first_ref)
      assert first_socket.assigns.loading_diagnostics? == true

      {:noreply, second_socket} =
        MtrLive.handle_params(%{"target" => "198.51.100.20"}, "http://localhost/diagnostics/mtr", first_socket)

      second_ref = second_socket.assigns.diagnostics_request_ref
      assert is_reference(second_ref)
      refute second_ref == first_ref

      stale_result = %{
        traces: [%{"id" => "stale-trace", "target" => "192.0.2.10"}],
        total_count: 1,
        current_page: 1,
        limit: 25,
        trace_coverage: %{trace_count: 1, reached_count: 1, failed_count: 0, earliest_time: nil, latest_time: nil},
        mtr_retention_status: %{configured_days: 30, status: :healthy, tables: %{}},
        pending_jobs: [],
        bulk_jobs: []
      }

      {:noreply, after_stale_ok} =
        MtrLive.handle_async({:refresh_diagnostics, first_ref}, {:ok, stale_result}, second_socket)

      assert after_stale_ok.assigns.loading_diagnostics? == true
      assert after_stale_ok.assigns.diagnostics_request_ref == second_ref
      assert after_stale_ok.assigns.traces == []

      {:noreply, after_stale_exit} =
        MtrLive.handle_async({:refresh_diagnostics, first_ref}, {:exit, :cancelled}, after_stale_ok)

      assert after_stale_exit.assigns.loading_diagnostics? == true
      assert after_stale_exit.assigns.diagnostics_request_ref == second_ref

      fresh_result = %{
        traces: [%{"id" => "fresh-trace", "target" => "198.51.100.20"}],
        total_count: 1,
        current_page: 1,
        limit: 25,
        trace_coverage: %{trace_count: 1, reached_count: 1, failed_count: 0, earliest_time: nil, latest_time: nil},
        mtr_retention_status: %{configured_days: 30, status: :healthy, tables: %{}},
        pending_jobs: [],
        bulk_jobs: []
      }

      {:noreply, loaded_socket} =
        MtrLive.handle_async({:refresh_diagnostics, second_ref}, {:ok, fresh_result}, after_stale_exit)

      assert loaded_socket.assigns.loading_diagnostics? == false
      assert loaded_socket.assigns.diagnostics_request_ref == nil
      assert [%{"id" => "fresh-trace"}] = loaded_socket.assigns.traces
      assert loaded_socket.assigns.total_count == 1
    end

    test "handle_async exit clears loading state without crashing" do
      socket = mounted_socket(MtrLive, connected?: true)

      {:noreply, loading_socket} =
        MtrLive.handle_params(%{}, "http://localhost/diagnostics/mtr", socket)

      ref = loading_socket.assigns.diagnostics_request_ref

      {:noreply, failed_socket} =
        MtrLive.handle_async({:refresh_diagnostics, ref}, {:exit, :timeout}, loading_socket)

      assert failed_socket.assigns.loading_diagnostics? == false
      assert failed_socket.assigns.diagnostics_request_ref == nil
    end
  end

  defp mounted_socket(view, opts) do
    connected? = Keyword.fetch!(opts, :connected?)

    unconnected = %Socket{
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      view: view,
      root_pid: nil,
      transport_pid: nil,
      private: %{live_temp: %{}, lifecycle: %Phoenix.LiveView.Lifecycle{}},
      assigns: %{
        __changed__: %{},
        flash: %{},
        live_action: nil,
        current_scope:
          Scope.for_user(%{
            id: "00000000-0000-0000-0000-000000000001",
            email: "operator@example.com",
            role: :operator,
            timezone: "Etc/UTC"
          })
      }
    }

    {:ok, mounted} = view.mount(%{}, %{}, unconnected)

    if connected? do
      %{mounted | root_pid: self(), transport_pid: self()}
    else
      mounted
    end
  end

  defp await_async_result(expected_name) do
    receive do
      {:phoenix, :async_result, {:start, {_async_ref, _cid, ^expected_name, {:ok, result}}}} ->
        result
    after
      5_000 ->
        flunk("timed out waiting for async result #{inspect(expected_name)}")
    end
  end
end
