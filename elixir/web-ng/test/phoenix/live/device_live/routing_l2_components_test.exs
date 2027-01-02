defmodule ServiceRadarWebNGWeb.DeviceLive.RoutingL2ComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Plug.Conn

  alias Phoenix.LiveView.Lifecycle
  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.RoutingController
  alias ServiceRadarWebNGWeb.Api.SubnetExplorerController
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceMountAssigns
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceTable
  alias ServiceRadarWebNGWeb.DeviceLive.RoutingL2Components
  alias ServiceRadarWebNGWeb.RoutingLive.Components, as: FleetRoutingComponents
  alias ServiceRadarWebNGWeb.SRQL.Catalog
  alias ServiceRadarWebNGWeb.SubnetExplorerLive.Index

  defmodule FakeDeviceL2Queries do
    @moduledoc false
    def list_fdb_entries(%{limit: limit, offset: offset}) do
      1..55
      |> Enum.map(fn n ->
        %{
          id: "fdb-#{n}",
          vlan_id: 100,
          mac_address: "02:00:5e:00:00:#{String.pad_leading(Integer.to_string(n, 16), 2, "0")}",
          if_name: "Ethernet1/#{n}",
          entry_status: "learned"
        }
      end)
      |> Enum.drop(offset)
      |> Enum.take(limit)
    end
  end

  defmodule FakeDeviceRoutingQueries do
    @moduledoc false
    def list_bgp_peers(%{limit: limit, offset: offset}) do
      1..52
      |> Enum.map(fn n ->
        %{
          id: "bgp-#{n}",
          vrf: "default",
          peer_ip: "198.51.100.#{n}",
          remote_asn: 64_496 + rem(n, 16),
          state: "established",
          source: "bmp",
          prefixes_received: n,
          prefixes_advertised: 1
        }
      end)
      |> Enum.drop(offset)
      |> Enum.take(limit)
    end

    def list_igp_adjacencies(_), do: []
    def list_bfd_sessions(_), do: {:ok, []}
    def list_l2vpn_services(_), do: []
  end

  @moduletag :db_free

  test "renders linked inline LAG member badges inside InterfaceTable for Port-Channel rows" do
    interfaces = [
      %{
        "interface_uid" => "if-po2000",
        "if_name" => "Port-Channel2000",
        "if_index" => 100
      },
      %{
        "interface_uid" => "if-eth55",
        "if_name" => "Ethernet55/1",
        "if_index" => 55
      },
      %{
        "interface_uid" => "if-eth56",
        "if_name" => "Ethernet56/1",
        "if_index" => 56
      }
    ]

    lag_map = %{
      "Port-Channel2000" => [
        %{member_if_name: "Ethernet55/1"},
        %{member_if_name: "Ethernet56/1"}
      ]
    }

    html =
      render_component(&InterfaceTable.table/1,
        interfaces: interfaces,
        selected_interfaces: MapSet.new(),
        favorited_interfaces: MapSet.new(),
        device_uid: "sr:leaf-1",
        timezone: "Etc/UTC",
        can_edit: false,
        interface_metrics_busy: false,
        lag_members_by_interface: lag_map
      )

    assert html =~ ~s(href="/devices/sr%3Aleaf-1/interfaces/if-eth55")
    assert html =~ ~s(href="/devices/sr%3Aleaf-1/interfaces/if-eth56")
    assert html =~ "Ethernet55/1"
    assert html =~ "Ethernet56/1"
  end

  test "renders streamed interactive L2 switching sub-tabs with pagination and streamed device routing panel" do
    vlans_html =
      render_component(&RoutingL2Components.l2_switching_panel/1,
        subtab: "vlans",
        vlans: [
          {"device-l2-vlan-100",
           %{
             vlan_id: 100,
             name: "CORP_DATA",
             status: "active",
             tagged_ports: ["Ethernet49/1"],
             untagged_ports: ["Ethernet1/1"]
           }}
        ],
        pages: %{"vlans" => 1},
        has_next: %{"vlans" => true},
        row_counts: %{"vlans" => 1}
      )

    assert vlans_html =~ ~s(phx-click="switch_l2_subtab")
    assert vlans_html =~ ~s(phx-update="stream")
    assert vlans_html =~ ~s(phx-click="paginate_l2")
    assert vlans_html =~ "Neighbours"
    assert vlans_html =~ "CORP_DATA"
    assert vlans_html =~ "Ethernet49/1"

    neighbours_html =
      render_component(&RoutingL2Components.l2_switching_panel/1,
        subtab: "neighbours",
        neighbours: [
          {"device-l2-neighbour-1",
           %{
             protocol: "lldp",
             local_if_name: "Ethernet49/1",
             neighbor_name: "spine-1.example.net",
             neighbor_id: "sr:spine-1",
             neighbor_port: "Ethernet1/1",
             neighbor_ip: "192.0.2.1"
           }}
        ],
        pages: %{"neighbours" => 1},
        has_next: %{"neighbours" => false},
        row_counts: %{"neighbours" => 1}
      )

    assert neighbours_html =~ "spine-1.example.net"
    assert neighbours_html =~ "192.0.2.1"

    routing_html =
      render_component(&RoutingL2Components.device_routing_panel/1,
        bgp_peers: [
          {"device-routing-bgp-1",
           %{
             vrf: "default",
             peer_ip: "198.51.100.2",
             remote_asn: 64_500,
             state: "established",
             source: "bmp",
             prefixes_received: 42,
             prefixes_advertised: 12
           }}
        ],
        igp_adjacencies: [
          {"device-routing-igp-1",
           %{
             protocol: "isis",
             level_or_area: "L2",
             interface_name: "Ethernet1/1",
             neighbor_id: "02:00:5e:00:00:02",
             neighbor_ip: "192.0.2.2",
             state: "up"
           }}
        ],
        bfd_sessions: [
          {"device-routing-bfd-1",
           %{
             local_ip: "192.0.2.1",
             remote_ip: "192.0.2.2",
             interface_name: "Ethernet1/1",
             state: "up",
             flaps_1h: 0,
             flaps_24h: 0,
             is_flapping: false
           }}
        ],
        l2vpn_services: [
          {"device-routing-l2vpn-1",
           %{
             service_type: "vpls",
             service_name: "VPLS-1001",
             oper_state: "up",
             pe_count: 4,
             mac_fdb_count: 950,
             mac_fdb_limit: 1000
           }}
        ],
        pages: %{"bgp" => 1, "igp" => 1, "bfd" => 1, "l2vpn" => 1},
        has_next: %{"bgp" => true, "igp" => false, "bfd" => false, "l2vpn" => false},
        row_counts: %{"bgp" => 1, "igp" => 1, "bfd" => 1, "l2vpn" => 1}
      )

    assert routing_html =~ ~s(phx-update="stream")
    assert routing_html =~ ~s(phx-click="paginate_routing")
    assert routing_html =~ "198.51.100.2"
    assert routing_html =~ "192.0.2.1"
    assert routing_html =~ "VPLS-1001"
    assert routing_html =~ "Ethernet1/1"

    fleet_bgp_html =
      render_component(&FleetRoutingComponents.bgp_table/1,
        peers: [
          {"bgp-1",
           %{
             device_uid: "sr:edge-1",
             vrf: "default",
             peer_ip: "198.51.100.2",
             remote_asn: 64_500,
             state: "established",
             source: "bmp",
             address_families: %{},
             prefixes_received: 100,
             prefixes_advertised: 20,
             updates_in: 10_000,
             updates_out: 10,
             uptime_seconds: 3600
           }}
        ],
        sparklines: %{{"sr:edge-1", "default", "198.51.100.2"} => %{in: [0.0, 5.0], out: [0.0, 2.0]}}
      )

    assert fleet_bgp_html =~ "BGP inbound and outbound update sparkline"
    assert fleet_bgp_html =~ "stroke-dasharray"

    fleet_bfd_html =
      render_component(&FleetRoutingComponents.bfd_table/1,
        sessions: [
          {"bfd-1",
           %{
             device_uid: "sr:edge-1",
             local_ip: "192.0.2.1",
             remote_ip: "192.0.2.2",
             interface_name: "Ethernet1/1",
             state: "up",
             flaps_1h: 0,
             flaps_24h: 0,
             is_flapping: false,
             timeline: []
           }},
          {"bfd-2",
           %{
             device_uid: "sr:edge-1",
             local_ip: "192.0.2.9",
             remote_ip: "192.0.2.2",
             interface_name: "Ethernet1/1",
             state: "down",
             flaps_1h: 3,
             flaps_24h: 3,
             is_flapping: true,
             timeline: []
           }}
        ],
        flapping_only: false,
        summary: %{by_os: [], periods: []}
      )

    assert fleet_bfd_html =~ "Local IP"
    assert fleet_bfd_html =~ "192.0.2.1"
    assert fleet_bfd_html =~ "192.0.2.9"

    unavailable_bfd_html =
      render_component(&FleetRoutingComponents.bfd_table/1,
        sessions: [],
        flapping_only: false,
        summary: nil,
        error: "BFD telemetry backend is temporarily unavailable."
      )

    assert unavailable_bfd_html =~ "bfd-unavailable-alert"
    assert unavailable_bfd_html =~ "BFD telemetry backend is temporarily unavailable."
    refute unavailable_bfd_html =~ "No BFD sessions match the current filter."
    refute unavailable_bfd_html =~ "Multi-Period Session State"

    unresolved_neighbours_html =
      render_component(&RoutingL2Components.l2_switching_panel/1,
        subtab: "neighbours",
        neighbours: [
          {"device-l2-neighbour-01944f00-0000-7000-8000-000000000001",
           %{
             id: "01944f00-0000-7000-8000-000000000001",
             protocol: "lldp",
             local_if_name: "Ethernet1/1",
             neighbor_name: "",
             neighbor_id: "02:00:5e:00:00:aa",
             neighbor_port: "swp1",
             neighbor_ip: ""
           }},
          {"device-l2-neighbour-01944f00-0000-7000-8000-000000000002",
           %{
             id: "01944f00-0000-7000-8000-000000000002",
             protocol: "lldp",
             local_if_name: "Ethernet1/1",
             neighbor_name: "  ",
             neighbor_id: "02:00:5e:00:00:bb",
             neighbor_port: "swp2",
             neighbor_ip: nil
           }}
        ],
        pages: %{"neighbours" => 1},
        has_next: %{"neighbours" => false},
        row_counts: %{"neighbours" => 2}
      )

    assert unresolved_neighbours_html =~ "02:00:5e:00:00:aa"
    assert unresolved_neighbours_html =~ "02:00:5e:00:00:bb"
    assert unresolved_neighbours_html =~ "swp1"
    assert unresolved_neighbours_html =~ "swp2"
  end

  test "RoutingController.bfd returns 503 when BFD query backend is unavailable" do
    conn =
      :get
      |> Plug.Test.conn("/api/v1/routing/bfd")
      |> assign(:current_scope, %Scope{user: nil, permissions: MapSet.new(["observability.events.view"])})
      |> RoutingController.bfd(%{})

    assert conn.status == 503
    assert Jason.decode!(conn.resp_body) == %{"error" => "bfd_telemetry_unavailable"}
  end

  test "DeviceTabRuntime paginates device L2 and routing tables into LiveView streams" do
    scope = %Scope{
      user: nil,
      permissions: MapSet.new(["devices.view", "observability.events.view"])
    }

    base_socket =
      DeviceMountAssigns.assign_defaults(
        %Socket{
          assigns: %{__changed__: %{}, current_scope: scope},
          private: %{lifecycle: %Lifecycle{}, live_temp: %{}}
        },
        default_limit: 50,
        flows_limit: 50,
        logs_limit: 50
      )

    page1 =
      DeviceTabRuntime.load_l2_data(base_socket, "sr:sw-1",
        subtab: "fdb",
        page: 1,
        l2_queries: FakeDeviceL2Queries
      )

    assert page1.assigns.l2_pages["fdb"] == 1
    assert page1.assigns.l2_has_next["fdb"] == true
    assert page1.assigns.l2_row_counts["fdb"] == 50

    page2 =
      DeviceTabRuntime.load_l2_data(page1, "sr:sw-1",
        subtab: "fdb",
        page: 2,
        l2_queries: FakeDeviceL2Queries
      )

    assert page2.assigns.l2_pages["fdb"] == 2
    assert page2.assigns.l2_has_next["fdb"] == false
    assert page2.assigns.l2_row_counts["fdb"] == 5

    bgp_p1 =
      DeviceTabRuntime.load_routing_data(base_socket, "sr:sw-1",
        section: "bgp",
        page: 1,
        routing_queries: FakeDeviceRoutingQueries
      )

    assert bgp_p1.assigns.routing_pages["bgp"] == 1
    assert bgp_p1.assigns.routing_has_next["bgp"] == true
    assert bgp_p1.assigns.routing_row_counts["bgp"] == 50

    bgp_p2 =
      DeviceTabRuntime.load_routing_data(bgp_p1, "sr:sw-1",
        section: "bgp",
        page: 2,
        routing_queries: FakeDeviceRoutingQueries
      )

    assert bgp_p2.assigns.routing_pages["bgp"] == 2
    assert bgp_p2.assigns.routing_has_next["bgp"] == false
    assert bgp_p2.assigns.routing_row_counts["bgp"] == 2
  end

  test "DeviceTabRuntime authorizes l2 and routing device tabs via shared RBAC" do
    l2_scope = %Scope{user: nil, permissions: MapSet.new(["devices.view"])}
    routing_scope = %Scope{user: nil, permissions: MapSet.new(["observability.events.view"])}
    empty_scope = %Scope{user: nil, permissions: MapSet.new()}

    assert DeviceTabRuntime.normalize_requested_tab("l2", "details") == "l2"
    assert DeviceTabRuntime.normalize_requested_tab("routing", "details") == "routing"

    assert DeviceTabRuntime.authorize_active_tab("l2", %{}, l2_scope) == "l2"
    assert DeviceTabRuntime.authorize_active_tab("l2", %{}, empty_scope) == "details"

    assert DeviceTabRuntime.authorize_active_tab("routing", %{}, routing_scope) == "routing"
    assert DeviceTabRuntime.authorize_active_tab("routing", %{}, l2_scope) == "details"
  end

  test "SubnetExplorerController rejects unauthorized callers and returns sanitized error on invalid CIDR" do
    conn =
      :get
      |> Plug.Test.conn("/api/v1/ipam/subnets")
      |> assign(:current_scope, %Scope{user: nil, permissions: MapSet.new()})
      |> SubnetExplorerController.explore(%{})

    assert conn.status == 403
    assert Jason.decode!(conn.resp_body) == %{"error" => "forbidden"}

    invalid_conn =
      :get
      |> Plug.Test.conn("/api/v1/ipam/subnets?cidr=bad-cidr")
      |> assign(:current_scope, %Scope{user: nil, permissions: MapSet.new(["devices.view"])})
      |> SubnetExplorerController.explore(%{"cidr" => "bad-cidr"})

    assert invalid_conn.status == 422
    decoded = Jason.decode!(invalid_conn.resp_body)
    assert decoded["error"] == "invalid_cidr"
    refute decoded["error"] =~ ":"
  end

  test "SRQL catalog routes all 9 routing/L2 entities to /explore and advertises canonical BFD admindown state" do
    entities =
      ~w(bgp_peers igp_adjacencies bfd_sessions l2vpn_services vlans stp_ports arp_entries fdb_entries subnets)

    for id <- entities do
      entry = Catalog.entity(id)
      assert entry.route == "/explore", "expected #{id} to route to /explore, got #{inspect(entry.route)}"
    end

    bfd = Catalog.entity("bfd_sessions")
    assert "admindown" in bfd.known_values["state"]
    refute "adminDown" in bfd.known_values["state"]

    l2vpn = Catalog.entity("l2vpn_services")
    assert "mac_fdb_utilization_pct" in l2vpn.filter_fields
    assert "mac_fdb_utilization_pct" in l2vpn.numeric_fields
  end

  test "SubnetExplorerLive pagination preserves q and cidr query parameters and gates routing details by permission" do
    socket = %Socket{
      assigns: %{
        __changed__: %{},
        filter_q: "192.0",
        filter_cidr: "192.0.2.0/24"
      }
    }

    {:noreply, patched} =
      Index.handle_event("paginate", %{"page" => "2"}, socket)

    assert {:live, :patch, %{to: to}} = patched.redirected
    uri = URI.parse(to)
    assert uri.path == "/subnets"
    assert URI.decode_query(uri.query) == %{"page" => "2", "q" => "192.0", "cidr" => "192.0.2.0/24"}

    l2_only_socket = %Socket{
      assigns: %{
        __changed__: %{},
        current_scope: %Scope{user: nil, permissions: MapSet.new(["devices.view"])}
      },
      private: %{lifecycle: %Lifecycle{}, live_temp: %{}}
    }

    {:ok, mounted_l2} = Index.mount(%{}, %{}, l2_only_socket)
    assert mounted_l2.assigns.authorized?
    refute mounted_l2.assigns.can_view_routing?

    routing_socket = %Socket{
      assigns: %{
        __changed__: %{},
        current_scope: %Scope{
          user: nil,
          permissions: MapSet.new(["devices.view", "observability.events.view"])
        }
      },
      private: %{lifecycle: %Lifecycle{}, live_temp: %{}}
    }

    {:ok, mounted_routing} = Index.mount(%{}, %{}, routing_socket)
    assert mounted_routing.assigns.authorized?
    assert mounted_routing.assigns.can_view_routing?
  end

  defmodule FailingL2Queries do
    @moduledoc false
    def list_vlans(_), do: {:error, :db_unavailable}
    def list_stp_ports(_), do: {:error, :db_unavailable}
    def list_arp_entries(_), do: {:error, :db_unavailable}
    def list_fdb_entries(_), do: {:error, :db_unavailable}
    def list_device_neighbours(_, _), do: {:error, :db_unavailable}
  end

  defmodule FailingRoutingQueries do
    @moduledoc false
    def list_bgp_peers(_), do: {:error, :db_unavailable}
    def list_igp_adjacencies(_), do: {:error, :db_unavailable}
    def list_bfd_sessions(_), do: {:error, :db_unavailable}
    def list_l2vpn_services(_), do: {:error, :db_unavailable}
  end

  test "DeviceTabRuntime preserves query errors distinctly from empty inventory and components render error rows" do
    scope = %Scope{
      user: nil,
      permissions: MapSet.new(["devices.view", "observability.events.view"])
    }

    socket =
      DeviceMountAssigns.assign_defaults(
        %Socket{
          assigns: %{__changed__: %{}, current_scope: scope},
          private: %{lifecycle: %Lifecycle{}, live_temp: %{}}
        },
        default_limit: 50,
        flows_limit: 50,
        logs_limit: 50
      )

    l2_failed =
      DeviceTabRuntime.load_l2_data(socket, "sr:edge-1",
        subtab: "vlans",
        l2_queries: FailingL2Queries
      )

    assert l2_failed.assigns.l2_errors["vlans"] == "Unable to load VLANs right now."

    l2_error_html =
      render_component(&RoutingL2Components.l2_switching_panel/1,
        subtab: "vlans",
        vlans: [],
        errors: l2_failed.assigns.l2_errors
      )

    assert l2_error_html =~ "Unable to load VLANs right now."
    refute l2_error_html =~ "No VLANs persisted."

    l2_empty_html =
      render_component(&RoutingL2Components.l2_switching_panel/1,
        subtab: "vlans",
        vlans: [],
        errors: %{}
      )

    assert l2_empty_html =~ "No VLANs persisted."
    refute l2_empty_html =~ "Unable to load VLANs right now."

    routing_failed =
      DeviceTabRuntime.load_routing_data(socket, "sr:edge-1",
        section: :all,
        routing_queries: FailingRoutingQueries
      )

    assert routing_failed.assigns.routing_errors["bgp"] == "Unable to load BGP peers right now."
    assert routing_failed.assigns.routing_errors["bfd"] == "Unable to load BFD sessions right now."

    routing_error_html =
      render_component(&RoutingL2Components.device_routing_panel/1,
        bgp_peers: [],
        igp_adjacencies: [],
        bfd_sessions: [],
        l2vpn_services: [],
        errors: routing_failed.assigns.routing_errors
      )

    assert routing_error_html =~ "Unable to load BFD sessions right now."
    refute routing_error_html =~ "No BFD sessions for this device."

    routing_empty_html =
      render_component(&RoutingL2Components.device_routing_panel/1,
        bgp_peers: [],
        igp_adjacencies: [],
        bfd_sessions: [],
        l2vpn_services: [],
        errors: %{}
      )

    assert routing_empty_html =~ "No BFD sessions for this device."
    refute routing_empty_html =~ "Unable to load BFD sessions right now."
  end
end
