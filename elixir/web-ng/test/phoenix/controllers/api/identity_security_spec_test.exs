defmodule ServiceRadarWebNGWeb.Api.IdentitySecuritySpecTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.OpenAPI.AdminSpec

  @moduletag :db_free

  test "AdminSpec includes all M3.3 session and identity security paths and schemas" do
    spec = AdminSpec.document()
    paths = spec["paths"]
    schemas = spec["components"]["schemas"]

    expected_operations = [
      {"/api/v1/cli-sessions", "get"},
      {"/api/v1/cli-sessions/{jti}", "delete"},
      {"/api/v1/mcp-sessions", "get"},
      {"/api/v1/mcp-sessions/{id}", "delete"},
      {"/api/v1/mobile-devices", "get"},
      {"/api/v1/mobile-devices/{id}", "delete"},
      {"/api/admin/cli-auth-policy", "get"},
      {"/api/admin/cli-auth-policy", "put"},
      {"/api/admin/auth/lockouts", "get"},
      {"/api/admin/auth/lockouts/{id}/unlock", "post"},
      {"/api/admin/user-groups", "get"},
      {"/api/admin/user-groups", "post"},
      {"/api/admin/user-groups/{id}/members", "post"},
      {"/api/admin/user-groups/{id}/members", "delete"},
      {"/api/admin/user-groups/{id}/members/{user_id}", "delete"},
      {"/api/admin/user-groups/{id}/homepage", "put"},
      {"/api/admin/user-groups/{id}/role-profile", "put"},
      {"/api/admin/user-groups/{id}/role-profile", "delete"},
      {"/api/admin/user-groups/{id}/dashboard-grants", "get"},
      {"/api/admin/user-groups/{id}/dashboard-grants", "post"},
      {"/api/admin/user-groups/{id}/dashboard-grants", "delete"},
      {"/api/v1/user/preferences", "get"},
      {"/api/v1/user/preferences", "patch"},
      {"/api/v1/user/email", "put"},
      {"/api/v1/user/password", "put"},
      {"/api/v1/user/api-credentials", "get"},
      {"/api/v1/user/api-credentials", "post"},
      {"/api/v1/user/api-credentials/{id}/revoke", "post"},
      {"/api/v1/user/api-credentials/{id}", "delete"},
      {"/api/v1/user/docs-search-credentials", "get"},
      {"/api/v1/user/docs-search-credentials", "post"},
      {"/api/v1/user/docs-search-credentials/{id}/rotate", "post"},
      {"/api/v1/user/docs-search-credentials/{id}/revoke", "post"},
      {"/api/v1/user/docs-search-credentials/{id}", "delete"},
      {"/api/admin/users/{id}/password", "post"}
    ]

    for {path, method} <- expected_operations do
      assert get_in(paths, [path, method]), "expected #{String.upcase(method)} #{path} in AdminSpec"
    end

    # Interactive-user-only routes must not advertise apiKeyAuth.
    for interactive_path <- [
          "/api/v1/mcp-sessions",
          "/api/v1/mobile-devices",
          "/api/v1/user/preferences",
          "/api/v1/user/email",
          "/api/v1/user/password",
          "/api/v1/user/api-credentials",
          "/api/v1/user/docs-search-credentials"
        ] do
      security =
        get_in(paths, [interactive_path, "get", "security"]) || get_in(paths, [interactive_path, "put", "security"])

      refute Enum.any?(security, &Map.has_key?(&1, "apiKeyAuth"))
    end

    for schema_name <- ~w(
      CliSessionList McpSessionList MobileDeviceList CliAuthPolicy AuthLockoutList
      UserGroup UserGroupList DashboardGrantResult UserPreferences OAuthClientWithSecret
      AdminSetPasswordResult
    ) do
      assert Map.has_key?(schemas, schema_name), "expected schema #{schema_name} in AdminSpec"
    end
  end
end
