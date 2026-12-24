defmodule ServiceRadarWebNGWeb.DeviceLive.FlowFilterClickTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Lifecycle
  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.BrowserClick
  alias ServiceRadarWebNGWeb.DeviceLive.FlowComponents.Widgets
  alias ServiceRadarWebNGWeb.DeviceLive.Show

  @moduletag :db_free

  defmodule EmptySRQL do
    @moduledoc false
    def query(_query, _opts), do: {:ok, %{"results" => [], "pagination" => %{}}}
  end

  setup do
    previous = Application.fetch_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, EmptySRQL)

    on_exit(fn ->
      case previous do
        {:ok, module} -> Application.put_env(:serviceradar_web_ng, :srql_module, module)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)
  end

  test "clicking a top-N row filters the device's flows to that row" do
    html =
      render_component(&Widgets.top_n_widget/1,
        title: "Top ports",
        icon: "hero-arrow-up",
        items_json: Jason.encode!([%{"label" => "443", "value" => 2048}]),
        filter_field: "dst_port"
      )

    params = BrowserClick.params(html, ~s(button[phx-click="topn_filter"]))

    assert {:noreply, socket} = Show.handle_event("topn_filter", params, flows_socket())
    assert socket.assigns.flow_active_topn == %{field: "dst_port", value: "443"}
  end

  test "clicking a facet value turns that facet on" do
    html =
      render_component(&Widgets.facet_group/1,
        label: "Protocol",
        field: "protocol_group",
        items: [%{label: "tcp"}],
        active_facets: %{}
      )

    params = BrowserClick.params(html, ~s(button[phx-click="facet_toggle"]))

    assert {:noreply, socket} = Show.handle_event("facet_toggle", params, flows_socket())
    assert socket.assigns.flow_active_facets == %{"protocol_group" => "tcp"}
  end

  defp flows_socket do
    %Socket{
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      router: ServiceRadarWebNGWeb.Router,
      private: %{live_temp: %{}, lifecycle: %Lifecycle{}},
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: nil,
        device_uid: "sr:router-1",
        srql: %{},
        flow_active_facets: %{}
      }
    }
  end
end
