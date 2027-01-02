defmodule ServiceRadarWebNGWeb.Api.AdminAgentControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.AshTestHelpers,
    only: [
      admin_user_fixture: 0,
      operator_user_fixture: 0,
      viewer_user_fixture: 0,
      system_actor: 0
    ]

  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Infrastructure.K8sInventoryClusterBinding
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  describe "POST /api/admin/agents/:uid/retire and DELETE /api/admin/agents/:uid" do
    test "rejects unauthenticated callers", %{conn: conn} do
      assert conn |> post(~p"/api/admin/agents/agent-unauth/retire", %{}) |> response(401)
      assert conn |> delete(~p"/api/admin/agents/agent-unauth") |> response(401)
    end

    test "rejects viewers and operators without settings.edge.manage", %{conn: conn} do
      uid = unique_uid("rbac")
      register_agent!(uid)

      for user <- [viewer_user_fixture(), operator_user_fixture()] do
        user_conn = authed(conn, user)
        assert user_conn |> post(~p"/api/admin/agents/#{uid}/retire", %{}) |> json_response(403)
        assert user_conn |> delete(~p"/api/admin/agents/#{uid}") |> json_response(403)
      end
    end

    test "retires an agent idempotently, rejects deleting while connected, and deletes once retired",
         %{conn: conn} do
      admin_conn = authed(conn, admin_user_fixture())
      uid = unique_uid("lifecycle")
      register_agent!(uid)

      # Deleting a connected agent is rejected with 409.
      conflict = admin_conn |> delete(~p"/api/admin/agents/#{uid}") |> json_response(409)
      assert conflict["error"] == "agent_still_active"

      # Retiring transitions to :superseded with superseded_at set and superseded_by nil.
      retired =
        admin_conn
        |> post(~p"/api/admin/agents/#{uid}/retire", %{"reason" => "Retired host"})
        |> json_response(200)

      assert retired["data"]["uid"] == uid
      assert retired["data"]["status"] == "superseded"
      assert is_binary(retired["data"]["superseded_at"])
      assert is_nil(retired["data"]["superseded_by"])
      assert retired["data"]["retired_reason"] == "Retired host"

      # Repeating retire is idempotent.
      retired_again =
        admin_conn
        |> post(~p"/api/admin/agents/#{uid}/retire", %{"reason" => "Second call"})
        |> json_response(200)

      assert retired_again["data"]["superseded_at"] == retired["data"]["superseded_at"]

      # Deleting the retired agent succeeds with 204 and removes it.
      assert admin_conn |> delete(~p"/api/admin/agents/#{uid}") |> response(204)
      assert {:error, _} = Agent.get_by_uid(uid, actor: system_actor())
      assert admin_conn |> delete(~p"/api/admin/agents/#{uid}") |> json_response(404)
    end

    test "returns 409 agent_in_use when blocking references exist", %{conn: conn} do
      admin_conn = authed(conn, admin_user_fixture())
      uid = unique_uid("in-use")
      register_agent!(uid)

      K8sInventoryClusterBinding
      |> Ash.Changeset.for_create(
        :create,
        %{cluster_id: unique_uid("cluster"), agent_id: uid, partition_id: "default"},
        actor: system_actor()
      )
      |> Ash.create!()

      admin_conn |> post(~p"/api/admin/agents/#{uid}/retire", %{}) |> json_response(200)

      conflict = admin_conn |> delete(~p"/api/admin/agents/#{uid}") |> json_response(409)
      assert conflict["error"] == "agent_in_use"
      assert conflict["blockers"] == %{"k8s_inventory_cluster_bindings" => 1}
    end

    test "returns 404 for unknown agent uid", %{conn: conn} do
      admin_conn = authed(conn, admin_user_fixture())
      uid = unique_uid("missing")

      assert admin_conn |> post(~p"/api/admin/agents/#{uid}/retire", %{}) |> json_response(404)
      assert admin_conn |> delete(~p"/api/admin/agents/#{uid}") |> json_response(404)
    end
  end

  defp register_agent!(uid) do
    Agent
    |> Ash.Changeset.for_create(:register_connected, %{uid: uid, name: uid}, actor: system_actor())
    |> Ash.create!()
  end

  defp unique_uid(prefix), do: "agent-#{prefix}-#{System.unique_integer([:positive])}"

  defp authed(conn, user) do
    {:ok, token, _claims} = Guardian.create_access_token(user)
    Plug.Conn.put_req_header(conn, "authorization", "Bearer #{token}")
  end
end
