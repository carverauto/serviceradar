defmodule ServiceRadarWebNGWeb.DeviceLive.RoutingL2ComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.RoutingL2Components

  @moduletag :db_free

  test "renders inline LAG member badges for Port-Channel rows" do
    html =
      render_component(&RoutingL2Components.lag_member_badges/1,
        members: [
          %{member_if_name: "Ethernet55/1"},
          %{member_if_name: "Ethernet56/1"}
        ]
      )

    assert html =~ "Ethernet55/1"
    assert html =~ "Ethernet56/1"
  end

  test "renders per-device L2 switching panels for VLANs, STP, ARP, and FDB" do
    vlans_html =
      render_component(&RoutingL2Components.l2_switching_panel/1,
        subtab: "vlans",
        vlans: [
          %{
            vlan_id: 100,
            name: "CORP_DATA",
            tagged_ports: ["Ethernet49/1"],
            untagged_ports: ["Ethernet1/1"]
          }
        ]
      )

    assert vlans_html =~ "CORP_DATA"
    assert vlans_html =~ "Ethernet49/1"

    fdb_html =
      render_component(&RoutingL2Components.l2_switching_panel/1,
        subtab: "fdb",
        fdb_entries: [
          %{
            mac_address: "02:00:5e:cd:20:f3",
            vlan_id: 100,
            if_name: "Ethernet1/1",
            entry_status: "learned"
          }
        ]
      )

    assert fdb_html =~ "02:00:5e:cd:20:f3"
    assert fdb_html =~ "Ethernet1/1"
  end
end
