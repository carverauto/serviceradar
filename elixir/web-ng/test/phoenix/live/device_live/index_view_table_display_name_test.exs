defmodule ServiceRadarWebNGWeb.DeviceLive.IndexViewTableDisplayNameTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DeviceLive.IndexView.Table

  @moduletag :db_free

  test "prefers non-IP hostname over name, ip, and uid" do
    label =
      render_primary_link_label(%{
        "uid" => "sr:device-1",
        "hostname" => "core-switch-01.example.net",
        "name" => "192.0.2.10",
        "ip" => "192.0.2.10"
      })

    assert label == "core-switch-01.example.net"
  end

  test "falls back to name when hostname is missing or blank" do
    for blank_hostname <- [nil, "", "   "] do
      label =
        render_primary_link_label(%{
          "uid" => "sr:device-2",
          "hostname" => blank_hostname,
          "name" => "access-ap-02",
          "ip" => "192.0.2.20"
        })

      assert label == "access-ap-02"
    end
  end

  test "prefers non-IP name over IP-literal hostname" do
    label =
      render_primary_link_label(%{
        "uid" => "sr:device-3",
        "hostname" => "192.0.2.30",
        "name" => "wan-gateway-03",
        "ip" => "192.0.2.30"
      })

    assert label == "wan-gateway-03"
  end

  test "falls back to ip before raw sr: device_uid when hostname and name are blank" do
    label =
      render_primary_link_label(%{
        "uid" => "sr:device-4",
        "hostname" => "",
        "name" => "  ",
        "ip" => "192.0.2.40"
      })

    assert label == "192.0.2.40"
  end

  test "falls back to IP-literal name before device_uid when hostname is absent" do
    label =
      render_primary_link_label(%{
        "uid" => "sr:device-5",
        "hostname" => nil,
        "name" => "2001:db8::50",
        "ip" => "192.0.2.50"
      })

    assert label == "2001:db8::50"
  end

  test "falls back to device_uid only when hostname, name, and ip are all missing or blank" do
    label =
      render_primary_link_label(%{
        "uid" => "sr:device-6",
        "hostname" => nil,
        "name" => "",
        "ip" => "   "
      })

    assert label == "sr:device-6"
  end

  test "applies hostname -> name -> ip -> dash fallback when uid is not a binary" do
    assert render_unlinked_label(%{
             "hostname" => nil,
             "name" => "branch-fw-07",
             "ip" => "192.0.2.70"
           }) == "branch-fw-07"

    assert render_unlinked_label(%{
             "hostname" => "",
             "name" => nil,
             "ip" => "192.0.2.71"
           }) == "192.0.2.71"

    assert render_unlinked_label(%{
             "hostname" => nil,
             "name" => "",
             "ip" => ""
           }) == "—"
  end

  test "omits per-row Ansible launch link even with ansible.runs.launch permission" do
    scope = %Scope{
      user: %{id: "user-1", timezone: "Etc/UTC"},
      permissions: MapSet.new(["ansible.runs.launch"])
    }

    html =
      render_table(
        %{
          "uid" => "sr:awx-device-1",
          "hostname" => "awx-host-01.example.net",
          "ip" => "192.0.2.80",
          "metadata" => %{"awx" => %{"host_id" => 101}},
          "discovery_sources" => ["awx"]
        },
        scope
      )

    assert html =~ "awx-host-01.example.net"
    refute html =~ "/ansible/launch"
    refute html =~ "hero-play-circle"
  end

  defp render_primary_link_label(row) do
    row
    |> render_table()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("tbody tr td:nth-child(2) a")
    |> LazyHTML.text()
    |> String.trim()
  end

  defp render_unlinked_label(row) do
    row
    |> render_table()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("tbody tr td:nth-child(2) span.truncate")
    |> LazyHTML.text()
    |> String.trim()
  end

  defp render_table(row, current_scope \\ %{user: %{timezone: "Etc/UTC"}}) do
    render_component(&Table.render/1,
      devices: [row],
      selected_devices: MapSet.new(),
      all_selected: false,
      icmp_sparklines: %{},
      icmp_error: nil,
      availability_by_device: %{},
      composite_verdicts_by_device: %{},
      snmp_presence: %{},
      sysmon_presence: %{},
      sysmon_profiles_by_device: %{},
      agent_device_uids: MapSet.new(),
      total_device_count: 1,
      current_page: 1,
      pagination: %{},
      srql: %{query: "in:devices"},
      limit: 20,
      devices_return_path: "/devices",
      current_scope: current_scope
    )
  end
end
