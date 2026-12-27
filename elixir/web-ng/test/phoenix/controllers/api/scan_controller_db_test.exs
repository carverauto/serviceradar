defmodule ServiceRadarWebNGWeb.Api.ScanControllerDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.ScanPolicyHelpers

  alias ServiceRadarWebNG.AshTestHelpers

  @moduletag :web_ng_shared_fixture_db

  describe "POST /api/v1/scans with a scan policy restricted to inventory" do
    setup %{conn: conn} do
      restrict_scans_to_inventory!()
      AshTestHelpers.device_fixture(%{ip: "192.0.2.51"})

      %{
        conn: log_in_api_user(conn, scan_viewer_fixture()),
        agent_id: "agent-scan-policy-#{System.unique_integer([:positive])}"
      }
    end

    test "refuses the targets outside inventory for a user who cannot read the policy", %{
      conn: conn,
      agent_id: agent_id
    } do
      conn = post(conn, ~p"/api/v1/scans", %{"agent_id" => agent_id, "targets" => ["192.0.2.51", "198.51.100.51"]})

      assert json_response(conn, 409) == %{
               "error" => "targets_not_in_inventory",
               "missing" => ["198.51.100.51"]
             }

      assert scan_command_targets(agent_id) == []
      assert scan_runs(agent_id) == []
    end

    test "sends the command when every target is in inventory", %{conn: conn, agent_id: agent_id} do
      conn = post(conn, ~p"/api/v1/scans", %{"agent_id" => agent_id, "targets" => ["192.0.2.51"]})

      # The agent has no live control session, so the command is recorded and not delivered.
      assert json_response(conn, 502)["error"] == "dispatch_failed"
      assert scan_command_targets(agent_id) == [["192.0.2.51"]]
      assert [%{status: :failed}] = scan_runs(agent_id)
    end
  end
end
