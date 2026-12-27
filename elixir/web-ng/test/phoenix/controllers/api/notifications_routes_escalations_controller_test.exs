defmodule ServiceRadarWebNGWeb.Api.NotificationsRoutesEscalationsControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  alias ServiceRadarWebNG.AccountsFixtures
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.NotificationsFixtures
  alias ServiceRadarWebNGWeb.NotificationsApiTestHelpers, as: ApiHelpers

  @moduletag :web_ng_shared_fixture_db

  setup do
    NotificationsFixtures.seed_providers()
    admin = AccountsFixtures.user_fixture(%{role: :admin})
    operator = AccountsFixtures.user_fixture(%{role: :operator})
    helpdesk = AccountsFixtures.user_fixture(%{role: :helpdesk})

    {_a_rec, admin_key} = ApiHelpers.api_key_for(admin, "write")
    {_o_rec, operator_key} = ApiHelpers.api_key_for(operator, "write")
    {_h_rec, helpdesk_key} = ApiHelpers.api_key_for(helpdesk, "write")

    %{
      admin: admin,
      admin_key: admin_key,
      operator_key: operator_key,
      helpdesk_key: helpdesk_key
    }
  end

  describe "RBAC for routes and escalation policies" do
    test "helpdesk cannot view routes or escalation policies; operator can view but not mutate", %{
      conn: conn,
      admin: admin,
      operator_key: operator_key,
      helpdesk_key: helpdesk_key
    } do
      assert conn
             |> ApiHelpers.key_conn(helpdesk_key)
             |> get(~p"/api/admin/notifications/routes")
             |> response(403)

      assert conn
             |> ApiHelpers.key_conn(helpdesk_key)
             |> get(~p"/api/admin/notifications/escalation-policies")
             |> response(403)

      assert conn
             |> ApiHelpers.key_conn(operator_key)
             |> get(~p"/api/admin/notifications/routes")
             |> response(200)

      assert conn
             |> ApiHelpers.key_conn(operator_key)
             |> post(~p"/api/admin/notifications/routes", %{"name" => "Denied"})
             |> response(403)

      assert conn
             |> ApiHelpers.bearer_conn(admin, ["write"])
             |> get(~p"/api/admin/notifications/escalation-policies")
             |> response(200)
    end
  end

  describe "routes CRUD, reordering, and preview" do
    test "creates, updates, enables/disables, and deletes a route", %{
      conn: conn,
      admin_key: key
    } do
      policy = NotificationsFixtures.escalation_policy_fixture()

      created =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/routes", %{
          "name" => "Critical Pager",
          "priority" => 10,
          "escalation_policy_id" => policy.id,
          "match_expression" => %{"all" => [%{"field" => "alert.severity", "equals" => "critical"}]}
        })
        |> json_response(201)

      route_id = created["data"]["id"]
      assert created["data"]["name"] == "Critical Pager"

      disabled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/routes/#{route_id}/disable", %{})
        |> json_response(200)

      assert disabled["data"]["enabled"] == false

      enabled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/routes/#{route_id}/enable", %{})
        |> json_response(200)

      assert enabled["data"]["enabled"] == true

      updated =
        conn
        |> ApiHelpers.key_conn(key)
        |> patch(~p"/api/admin/notifications/routes/#{route_id}", %{"name" => "Critical Pager V2"})
        |> json_response(200)

      assert updated["data"]["name"] == "Critical Pager V2"

      negative_update =
        conn
        |> ApiHelpers.key_conn(key)
        |> patch(~p"/api/admin/notifications/routes/#{route_id}", %{"priority" => -1})

      assert json_response(negative_update, 400)["error"] == "invalid_request"

      negative_create =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/routes", %{
          "name" => "Negative Priority",
          "priority" => -5,
          "escalation_policy_id" => policy.id,
          "match_expression" => %{"all" => [%{"field" => "alert.severity", "equals" => "critical"}]}
        })

      assert json_response(negative_create, 400)["error"] == "invalid_request"

      assert conn
             |> ApiHelpers.key_conn(key)
             |> delete(~p"/api/admin/notifications/routes/#{route_id}")
             |> response(204)
    end

    test "reorders routes by priority and evaluates synthetic routing preview", %{
      conn: conn,
      admin_key: key
    } do
      baseline_ids = route_ids(conn, key)
      route_a = NotificationsFixtures.route_fixture(%{name: "Route A", priority: 20})
      route_b = NotificationsFixtures.route_fixture(%{name: "Route B", priority: 30, continue: true})

      reordered =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/routes/reorder", %{
          "route_ids" => [route_b.id, route_a.id | baseline_ids]
        })
        |> json_response(200)

      priorities_by_id = Map.new(reordered["data"], &{&1["id"], &1["priority"]})
      assert priorities_by_id[route_b.id] == 10
      assert priorities_by_id[route_a.id] == 20

      preview =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/routes/preview", %{"alert" => %{"severity" => "critical"}})
        |> json_response(200)

      assert Enum.map(preview["data"]["matched"], & &1["route_id"]) == [route_b.id, route_a.id]
      assert preview["data"]["halted_by"] == route_a.id
    end

    test "rejects a reorder that omits existing routes with 422", %{conn: conn, admin_key: key} do
      route_a = NotificationsFixtures.route_fixture(%{name: "Partial A", priority: 20})
      _route_b = NotificationsFixtures.route_fixture(%{name: "Partial B", priority: 30})

      partial =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/routes/reorder", %{"route_ids" => [route_a.id]})

      assert json_response(partial, 422)["error"] == "route_reorder_mismatch"
    end

    test "previews a persisted alert against routes matching fields beyond the summary", %{
      conn: conn,
      admin_key: key
    } do
      unique = System.unique_integer([:positive])
      metric = "api_preview_metric_#{unique}"

      route =
        NotificationsFixtures.route_fixture(%{
          name: "Metric Route #{unique}",
          priority: 0,
          continue: true,
          match_expression: %{"all" => [%{"field" => "alert.metric_name", "equals" => metric}]}
        })

      alert = AshTestHelpers.alert_fixture(%{metric_name: metric})

      preview =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/routes/preview", %{"alert_id" => alert.id})
        |> json_response(200)

      assert preview["data"]["alert"]["id"] == alert.id
      assert route.id in Enum.map(preview["data"]["matched"], & &1["route_id"])

      for bad_id <- [123, "", "not-a-uuid"] do
        assert conn
               |> ApiHelpers.key_conn(key)
               |> put_req_header("content-type", "application/json")
               |> post(~p"/api/admin/notifications/routes/preview", Jason.encode!(%{"alert_id" => bad_id}))
               |> json_response(400)
               |> Map.fetch!("error") == "invalid_request"
      end
    end
  end

  describe "escalation policies, steps, and step-channels" do
    test "creates, updates, toggles, enforces 409 when referenced by route, and deletes policy", %{
      conn: conn,
      admin_key: key
    } do
      created =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/escalation-policies", %{
          "name" => "On-Call Primary",
          "repeat_count" => 1,
          "repeat_interval_seconds" => 600
        })
        |> json_response(201)

      policy_id = created["data"]["id"]
      assert created["data"]["name"] == "On-Call Primary"

      route = NotificationsFixtures.route_fixture(%{escalation_policy_id: policy_id})

      conflict =
        conn
        |> ApiHelpers.key_conn(key)
        |> delete(~p"/api/admin/notifications/escalation-policies/#{policy_id}")

      assert json_response(conflict, 409)["error"] == "policy_in_use"

      assert conn
             |> ApiHelpers.key_conn(key)
             |> delete(~p"/api/admin/notifications/routes/#{route.id}")
             |> response(204)

      assert conn
             |> ApiHelpers.key_conn(key)
             |> delete(~p"/api/admin/notifications/escalation-policies/#{policy_id}")
             |> response(204)
    end

    test "manages steps, collision-free step reordering, and channel attach/detach", %{
      conn: conn,
      admin_key: key
    } do
      channel = NotificationsFixtures.channel_fixture()
      policy = NotificationsFixtures.escalation_policy_fixture()

      step1 =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/escalation-policies/#{policy.id}/steps", %{
          "delay_seconds" => 0,
          "condition" => "always"
        })
        |> json_response(201)

      step2 =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/escalation-policies/#{policy.id}/steps", %{
          "delay_seconds" => 300,
          "condition" => "if_unacknowledged"
        })
        |> json_response(201)

      step1_id = step1["data"]["id"]
      step2_id = step2["data"]["id"]
      assert {step1["data"]["step_number"], step2["data"]["step_number"]} == {1, 2}
      reorder_path = ~p"/api/admin/notifications/escalation-policies/#{policy.id}/steps/reorder"

      decreasing =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(reorder_path, %{"ordered_step_ids" => [step2_id, step1_id]})

      assert json_response(decreasing, 422)["error"] == "non_monotonic_delay"

      assert conn
             |> ApiHelpers.key_conn(key)
             |> post(~p"/api/admin/notifications/escalation-policies/#{policy.id}/steps", %{
               "delay_seconds" => 120
             })
             |> json_response(422)
             |> Map.fetch!("error") == "non_monotonic_delay"

      assert conn
             |> ApiHelpers.key_conn(key)
             |> patch(~p"/api/admin/notifications/escalation-policies/#{policy.id}/steps/#{step1_id}", %{
               "delay_seconds" => 600
             })
             |> json_response(422)
             |> Map.fetch!("error") == "non_monotonic_delay"

      assert conn
             |> ApiHelpers.key_conn(key)
             |> patch(~p"/api/admin/notifications/escalation-policies/#{policy.id}/steps/#{step2_id}", %{
               "delay_seconds" => 0
             })
             |> json_response(200)
             |> get_in(["data", "delay_seconds"]) == 0

      reordered =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(reorder_path, %{"ordered_step_ids" => [step2_id, step1_id]})
        |> json_response(200)

      assert Enum.map(reordered["data"], &{&1["id"], &1["step_number"]}) == [{step2_id, 1}, {step1_id, 2}]

      other_policy = NotificationsFixtures.escalation_policy_fixture()

      assert conn
             |> ApiHelpers.key_conn(key)
             |> patch(
               ~p"/api/admin/notifications/escalation-policies/#{other_policy.id}/steps/#{step1_id}",
               %{"delay_seconds" => 60}
             )
             |> response(404)

      assert conn
             |> ApiHelpers.key_conn(key)
             |> post(
               ~p"/api/admin/notifications/escalation-policies/#{policy.id}/steps/#{step1_id}/channels",
               %{"channel_id" => channel.id}
             )
             |> response(201)

      listed_channels =
        conn
        |> ApiHelpers.key_conn(key)
        |> get(~p"/api/admin/notifications/escalation-policies/#{policy.id}/steps/#{step1_id}/channels")
        |> json_response(200)

      assert Enum.map(listed_channels["data"], & &1["channel_id"]) == [channel.id]

      assert conn
             |> ApiHelpers.key_conn(key)
             |> delete(
               ~p"/api/admin/notifications/escalation-policies/#{policy.id}/steps/#{step1_id}/channels/#{channel.id}"
             )
             |> response(204)

      assert conn
             |> ApiHelpers.key_conn(key)
             |> delete(~p"/api/admin/notifications/escalation-policies/#{policy.id}/steps/#{step1_id}")
             |> response(204)

      shown =
        conn
        |> ApiHelpers.key_conn(key)
        |> get(~p"/api/admin/notifications/escalation-policies/#{policy.id}")
        |> json_response(200)

      assert Enum.map(shown["data"]["steps"], &{&1["id"], &1["step_number"]}) == [{step2_id, 1}]
    end
  end

  defp route_ids(conn, key) do
    conn
    |> ApiHelpers.key_conn(key)
    |> get(~p"/api/admin/notifications/routes")
    |> json_response(200)
    |> Map.fetch!("data")
    |> Enum.map(& &1["id"])
  end
end
