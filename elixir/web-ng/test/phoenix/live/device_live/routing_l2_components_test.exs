defmodule ServiceRadarWebNGWeb.DeviceLive.RoutingL2ComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Plug.Conn

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.SubnetExplorerController
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceTable
  alias ServiceRadarWebNGWeb.DeviceLive.RoutingL2Components
  alias ServiceRadarWebNGWeb.SRQL.Catalog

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

  test "renders interactive L2 switching sub-tabs including Neighbours and device routing panel" do
    vlans_html =
      render_component(&RoutingL2Components.l2_switching_panel/1,
        subtab: "vlans",
        vlans: [
          %{
            vlan_id: 100,
            name: "CORP_DATA",
            status: "active",
            tagged_ports: ["Ethernet49/1"],
            untagged_ports: ["Ethernet1/1"]
          }
        ]
      )

    assert vlans_html =~ ~s(phx-click="switch_l2_subtab")
    assert vlans_html =~ "Neighbours"
    assert vlans_html =~ "CORP_DATA"
    assert vlans_html =~ "Ethernet49/1"

    neighbours_html =
      render_component(&RoutingL2Components.l2_switching_panel/1,
        subtab: "neighbours",
        neighbours: [
          %{
            protocol: "lldp",
            local_if_name: "Ethernet49/1",
            neighbor_name: "spine-1.example.net",
            neighbor_id: "sr:spine-1",
            neighbor_port: "Ethernet1/1",
            neighbor_ip: "192.0.2.1"
          }
        ]
      )

    assert neighbours_html =~ "spine-1.example.net"
    assert neighbours_html =~ "192.0.2.1"

    routing_html =
      render_component(&RoutingL2Components.device_routing_panel/1,
        bgp_peers: [
          %{
            vrf: "default",
            peer_ip: "198.51.100.2",
            remote_asn: 64_500,
            state: "established",
            source: "bmp",
            prefixes_received: 42,
            prefixes_advertised: 12
          }
        ],
        igp_adjacencies: [
          %{
            protocol: "isis",
            level_or_area: "L2",
            interface_name: "Ethernet1/1",
            neighbor_id: "02:00:5e:00:00:02",
            neighbor_ip: "192.0.2.2",
            state: "up"
          }
        ],
        bfd_sessions: [
          %{
            remote_ip: "192.0.2.2",
            interface_name: "Ethernet1/1",
            state: "up",
            flaps_1h: 0,
            flaps_24h: 0,
            is_flapping: false
          }
        ],
        l2vpn_services: [
          %{
            service_type: "vpls",
            service_name: "VPLS-1001",
            oper_state: "up",
            pe_count: 4,
            mac_fdb_count: 950,
            mac_fdb_limit: 1000
          }
        ]
      )

    assert routing_html =~ "198.51.100.2"
    assert routing_html =~ "VPLS-1001"
    assert routing_html =~ "Ethernet1/1"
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

  test "SubnetExplorerLive pagination preserves q and cidr query parameters" do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        filter_q: "192.0",
        filter_cidr: "192.0.2.0/24"
      }
    }

    {:noreply, patched} =
      ServiceRadarWebNGWeb.SubnetExplorerLive.Index.handle_event("paginate", %{"page" => "2"}, socket)

    assert {:live, :patch, %{to: to}} = patched.redirected
    uri = URI.parse(to)
    assert uri.path == "/subnets"
    assert URI.decode_query(uri.query) == %{"page" => "2", "q" => "192.0", "cidr" => "192.0.2.0/24"}
  end
end
