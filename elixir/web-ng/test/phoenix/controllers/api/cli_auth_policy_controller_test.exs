defmodule ServiceRadarWebNGWeb.Api.CliAuthPolicyControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :api_auth, [])
    Application.put_env(:serviceradar_web_ng, :api_auth, Keyword.put(previous, :api_keys, ["static-policy-key"]))
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :api_auth, previous) end)
    :ok
  end

  test "static API keys and read-only tokens cannot mutate CLI auth policy" do
    admin = admin_user_fixture()

    assert build_conn()
           |> put_req_header("x-api-key", "static-policy-key")
           |> get(~p"/api/admin/cli-auth-policy")
           |> json_response(401)

    {:ok, read_token, _} = Guardian.create_api_token(admin, scopes: ["read"])

    assert build_conn()
           |> put_req_header("authorization", "Bearer #{read_token}")
           |> put(~p"/api/admin/cli-auth-policy", %{"cli_auth_enabled" => false})
           |> json_response(403)
           |> Access.get("error") == "insufficient_scope"
  end

  test "holder of cli.policy.manage (without settings.auth.manage) can read and update policy" do
    user = user_with_permissions(viewer_user_fixture(), ["cli.policy.manage"])
    conn = log_in_api_user(build_conn(), user)

    initial = conn |> get(~p"/api/admin/cli-auth-policy") |> json_response(200)
    assert is_boolean(initial["cli_auth_enabled"])

    updated =
      conn
      |> put(~p"/api/admin/cli-auth-policy", %{
        "cli_auth_enabled" => false,
        "cli_session_ttl_days" => 45,
        "cli_allowed_scopes" => ["dashboard.publish", "edge.manage"]
      })
      |> json_response(200)

    assert updated == %{
             "cli_auth_enabled" => false,
             "cli_session_ttl_days" => 45,
             "cli_allowed_scopes" => ["dashboard.publish", "edge.manage"]
           }

    # Validates TTL bounds cleanly.
    assert conn
           |> put(~p"/api/admin/cli-auth-policy", %{"cli_session_ttl_days" => 999})
           |> json_response(422)

    for body <- [
          %{"cli_auth_enabled" => "true"},
          %{"cli_session_ttl_days" => "30"},
          %{"cli_allowed_scopes" => "dashboard.publish,edge.manage"},
          %{"cli_allowed_scopes" => []},
          %{"cli_allowed_scopes" => [" "]},
          %{"cli_allowed_scopes" => ["dashboard.publish,edge.manage"]},
          %{"cli_allowed_scopes" => ["dashboard.publish edge.manage"]},
          %{"cli_allowed_scopes" => [nil]},
          %{"cli_allowed_scopes" => ["dashboard.publsh"]},
          %{"cli_allowed_scopes" => ["mobile"]},
          %{"cli_allowed_scopes" => ["settings.restore"]}
        ] do
      assert conn |> put(~p"/api/admin/cli-auth-policy", body) |> json_response(422)
    end

    assert conn |> get(~p"/api/admin/cli-auth-policy") |> json_response(200) == updated

    ttl_only = conn |> put(~p"/api/admin/cli-auth-policy", %{"cli_session_ttl_days" => 10}) |> json_response(200)
    assert ttl_only == Map.put(updated, "cli_session_ttl_days", 10)
  end

  test "without a stored policy GET returns the defaults and a partial PUT creates the policy" do
    ServiceRadar.Repo.query!("DELETE FROM platform.authorization_settings")
    user = user_with_permissions(viewer_user_fixture(), ["cli.policy.manage"])
    conn = log_in_api_user(build_conn(), user)

    defaults = %{
      "cli_auth_enabled" => true,
      "cli_session_ttl_days" => 30,
      "cli_allowed_scopes" => ["dashboard.publish", "plugin.publish", "plugins.manage", "edge.manage"]
    }

    assert conn |> get(~p"/api/admin/cli-auth-policy") |> json_response(200) == defaults

    updated =
      conn
      |> put(~p"/api/admin/cli-auth-policy", %{"cli_session_ttl_days" => 7})
      |> json_response(200)

    assert updated == Map.put(defaults, "cli_session_ttl_days", 7)
    assert conn |> get(~p"/api/admin/cli-auth-policy") |> json_response(200) == updated
  end

  test "operator without cli.policy.manage receives 403" do
    operator = operator_user_fixture()
    refute "cli.policy.manage" in Catalog.permissions_for_role(:operator)

    conn = log_in_api_user(build_conn(), operator)
    assert conn |> get(~p"/api/admin/cli-auth-policy") |> json_response(403)
    assert conn |> put(~p"/api/admin/cli-auth-policy", %{"cli_auth_enabled" => false}) |> json_response(403)
  end

  defp user_with_permissions(user, permissions) do
    actor = SystemActor.system(:cli_auth_policy_controller_test)

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "cli-policy-#{System.unique_integer([:positive])}", permissions: permissions},
        actor: actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, updated} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: actor)
    RBAC.invalidate_user_cache(updated.id)
    RBAC.clear_process_cache()
    updated
  end
end
