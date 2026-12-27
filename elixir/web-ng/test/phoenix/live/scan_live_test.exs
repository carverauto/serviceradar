defmodule ServiceRadarWebNGWeb.ScanLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ServiceRadarWebNG.ScanPolicyHelpers

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Devices.ManualDeviceCreator

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    user = AshTestHelpers.admin_user_fixture()
    %{conn: log_in_user(conn, user), scope: Scope.for_user(user)}
  end

  test "renders the ad-hoc scan console for an authorized user", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/scans")

    assert html =~ "Ad-hoc Network Scan"
    assert html =~ "Egress agent"
    assert html =~ "Run scan"
  end

  test "validate reports valid and invalid target counts", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/scans")

    html =
      render_change(view, "validate", %{
        "scan" => %{"targets" => "10.0.0.1\nnot-an-ip\n10.0.0.2"}
      })

    assert html =~ "2 valid"
    assert html =~ "1 invalid"
  end

  test "run_scan without a mode surfaces a validation error", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/scans")

    html =
      render_submit(view, "run_scan", %{
        "scan" => %{
          "targets" => "10.0.0.1",
          "agent_id" => "agent-1",
          "mode_icmp" => "false",
          "mode_tcp" => "false",
          "mode_mtr" => "false"
        }
      })

    assert html =~ "Select at least one scan mode"
  end

  test "a policy restricted to inventory applies to a user who cannot read it" do
    restrict_scans_to_inventory!()
    AshTestHelpers.device_fixture(%{ip: "192.0.2.61"})
    agent_id = "agent-scan-policy-#{System.unique_integer([:positive])}"

    {:ok, view, _html} = build_conn() |> log_in_user(scan_viewer_fixture()) |> live(~p"/scans")

    html = run_scan(view, agent_id, "192.0.2.61\n198.51.100.61")

    assert html =~ "1 target(s) are not in inventory."
    assert html =~ "These targets are not in inventory"
    assert scan_command_targets(agent_id) == []
    assert scan_runs(agent_id) == []

    # The agent has no live control session, so the command is recorded and not delivered.
    html = run_scan(view, agent_id, "192.0.2.61")
    assert html =~ "Failed to start scan"
    refute html =~ "1 target(s) are not in inventory."
    refute html =~ "These targets are not in inventory"
    refute html =~ "missing device(s) to inventory"
    assert scan_command_targets(agent_id) == [["192.0.2.61"]]
  end

  test "a scan that cannot be dispatched ends its run as failed", %{conn: conn} do
    agent_id = "agent-scan-undispatched-#{System.unique_integer([:positive])}"

    # A connected agent that does not offer ad-hoc scans.
    AshTestHelpers.register_control_session!(agent_id, "default")

    {:ok, view, _html} = live(conn, ~p"/scans")

    assert run_scan(view, agent_id, "192.0.2.64") =~ "Failed to start scan: {:agent_capability_missing,"

    assert [%{status: :failed, error: error}] = scan_runs(agent_id)
    assert error == ~s({:agent_capability_missing, "#{agent_id}", "scan.run_adhoc"})
  end

  test "adding a missing address does not count a device that now has another address", %{conn: conn, scope: scope} do
    restrict_scans_to_inventory!()

    {:ok, device} = ManualDeviceCreator.create(scope, %{ip: "192.0.2.65"})
    device |> Ash.Changeset.for_update(:update, %{ip: "192.0.2.66"}) |> Ash.update!(scope: scope)

    {:ok, view, _html} = live(conn, ~p"/scans")

    agent_id = "agent-scan-readdressed-#{System.unique_integer([:positive])}"
    assert run_scan(view, agent_id, "192.0.2.65\n198.51.100.65") =~ "2 target(s) are not in inventory."

    html = view |> element(~s(button[phx-click="add_missing"])) |> render_click()

    assert html =~
             "Added 1 device(s) to inventory (1 failed). " <>
               "1 target(s) belong to an existing device with a different address."

    missing = view |> element("span.font-mono") |> render()
    assert missing =~ "192.0.2.65"
    refute missing =~ "198.51.100.65"
  end

  test "adding every missing address clears the page error", %{conn: conn} do
    restrict_scans_to_inventory!()
    agent_id = "agent-scan-all-added-#{System.unique_integer([:positive])}"

    {:ok, view, _html} = live(conn, ~p"/scans")

    run_scan(view, agent_id, "198.51.100.66")
    assert has_element?(view, ".sr-ui-alert-error", "1 target(s) are not in inventory.")

    html = view |> element(~s(button[phx-click="add_missing"])) |> render_click()

    refute has_element?(view, ".sr-ui-alert-error")
    refute html =~ "These targets are not in inventory"
  end

  test "an address whose device cannot be created stays in the missing list" do
    restrict_scans_to_inventory!()
    agent_id = "agent-scan-add-failed-#{System.unique_integer([:positive])}"

    # The page offers the button to a user who may import devices, but creating one needs devices.create.
    user = scan_viewer_fixture(["devices.import"])
    {:ok, view, _html} = build_conn() |> log_in_user(user) |> live(~p"/scans")

    assert run_scan(view, agent_id, "198.51.100.67") =~ "1 target(s) are not in inventory."

    html = view |> element(~s(button[phx-click="add_missing"])) |> render_click()

    assert html =~ "Added 0 device(s) to inventory (1 failed)."
    assert view |> element("span.font-mono") |> render() =~ "198.51.100.67"
  end

  defp run_scan(view, agent_id, targets) do
    render_submit(view, "run_scan", %{"scan" => %{"targets" => targets, "agent_id" => agent_id}})
  end
end
