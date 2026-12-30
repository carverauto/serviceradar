defmodule ServiceRadarWebNGWeb.HandleParamsSSRGateTest do
  use ExUnit.Case, async: false

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.BGPLive.Index, as: BGPLiveIndex
  alias ServiceRadarWebNGWeb.MetricLive.Show, as: MetricLiveShow
  alias ServiceRadarWebNGWeb.NetflowLive.Dashboard, as: NetflowDashboard
  alias ServiceRadarWebNGWeb.ServiceLive.Show, as: ServiceLiveShow
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Actions, as: NetworksActions

  @moduletag :db_free

  defmodule FailingSRQLStub do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query(query, _opts \\ %{}) do
      if pid = :persistent_term.get({ServiceRadarWebNGWeb.HandleParamsSSRGateTest, :pid}, nil) do
        send(pid, {:srql_called, query})
      end

      {:error, :unexpected_ssr_query}
    end

    @impl true
    def query_request(%{"query" => query}), do: query(query)
    def query_request(_payload), do: {:error, :invalid_request}
  end

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, FailingSRQLStub)
    :persistent_term.put({__MODULE__, :pid}, self())

    on_exit(fn ->
      :persistent_term.erase({__MODULE__, :pid})

      if is_nil(previous) do
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      else
        Application.put_env(:serviceradar_web_ng, :srql_module, previous)
      end
    end)

    scope = %Scope{
      user: %{
        email: "operator@example.com",
        role: :admin,
        timezone: "Etc/UTC"
      },
      permissions: MapSet.new(["settings.networks.manage", "observability.events.view"])
    }

    %{scope: scope}
  end

  defp disconnected_socket(scope) do
    %Socket{
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      transport_pid: nil,
      assigns: %{__changed__: %{}, flash: %{}, current_scope: scope}
    }
  end

  test "NetflowLive.Dashboard syncs URL params without querying SRQL on disconnected render", %{scope: scope} do
    {:ok, mounted} = NetflowDashboard.mount(%{}, %{}, disconnected_socket(scope))

    {:noreply, socket} =
      NetflowDashboard.handle_params(
        %{
          "tw" => "6h",
          "unit" => "pps",
          "metric" => "packets",
          "section" => "topn",
          "q" => "in:flows src_ip:192.0.2.10"
        },
        "https://example.test/flows",
        mounted
      )

    assert socket.assigns.time_window == "6h"
    assert socket.assigns.unit_mode == "pps"
    assert socket.assigns.metric_mode == "packets"
    assert socket.assigns.section == "topn"
    assert socket.assigns.query == "in:flows src_ip:192.0.2.10"
    assert socket.assigns.loading == true
    assert socket.assigns.top_talkers == []
    refute_received {:srql_called, _}
  end

  test "BGPLive.Index initializes empty stats and skips DB/SRQL loads on disconnected render", %{scope: scope} do
    {:ok, mounted} = BGPLiveIndex.mount(%{}, %{}, disconnected_socket(scope))

    {:noreply, socket} =
      BGPLiveIndex.handle_params(
        %{
          "time_range" => "last_6h",
          "source_protocol" => "netflow",
          "as" => "64512",
          "community" => "65536"
        },
        "https://example.test/observability/bgp",
        mounted
      )

    assert socket.assigns.time_range == "last_6h"
    assert socket.assigns.source_protocol == "netflow"
    assert socket.assigns.selected_as == 64_512
    assert socket.assigns.selected_community == 65_536
    assert socket.assigns.has_data == false
    assert socket.assigns.traffic_data == []
    assert socket.assigns.horizon_bgp_events == []
    assert socket.assigns[:_bgp_loaded] != true
    refute_received {:srql_called, _}
  end

  test "MetricLive.Show prefills SRQL bar and skips queries on disconnected render", %{scope: scope} do
    {:ok, mounted} = MetricLiveShow.mount(%{}, %{}, disconnected_socket(scope))

    {:noreply, socket} =
      MetricLiveShow.handle_params(
        %{"span_id" => "0bd8613253e905b1"},
        "https://example.test/observability/metrics/0bd8613253e905b1",
        mounted
      )

    assert socket.assigns.span_id == "0bd8613253e905b1"
    assert socket.assigns.metric == nil
    assert socket.assigns.recent == []
    assert socket.assigns.histogram == nil
    assert socket.assigns.error == nil
    assert socket.assigns.srql.loading == true
    assert socket.assigns.srql.page_path == "/observability/metrics/0bd8613253e905b1"
    assert socket.assigns.srql.query =~ ~s(span_id:"0bd8613253e905b1")
    refute_received {:srql_called, _}
  end

  test "ServiceLive.Show skips both primary and fallback SRQL queries on disconnected render", %{scope: scope} do
    {:ok, mounted} = ServiceLiveShow.mount(%{}, %{}, disconnected_socket(scope))

    params = %{
      "service_name" => "Synthetic Check",
      "service_type" => "plugin",
      "gateway_id" => "gateway-a",
      "agent_id" => "agent-a",
      "partition" => "default"
    }

    {:noreply, socket} =
      ServiceLiveShow.handle_params(
        params,
        "https://example.test/services/check",
        mounted
      )

    assert socket.assigns.history == []
    assert socket.assigns.service == nil
    assert socket.assigns.srql.loading == true
    assert socket.assigns.history_params == params
    refute_received {:srql_called, _}
  end

  test "Settings.NetworksLive.Index.Actions skips agent, credential, and SRQL count loads when disconnected", %{
    scope: scope
  } do
    socket = disconnected_socket(scope)

    discovery = NetworksActions.apply_action(socket, :discovery, %{})
    assert discovery.assigns.mapper_agents == []

    new_mapper = NetworksActions.apply_action(socket, :new_mapper_job, %{})
    assert new_mapper.assigns.mapper_agents == []
    assert new_mapper.assigns.mapper_unifi_credential_options == []
    assert new_mapper.assigns.mapper_snmp_credential_options == []

    new_profile = NetworksActions.apply_action(socket, :new_profile, %{})
    assert new_profile.assigns.banner_preview_device_count == nil
    refute_received {:srql_called, _}
  end
end
