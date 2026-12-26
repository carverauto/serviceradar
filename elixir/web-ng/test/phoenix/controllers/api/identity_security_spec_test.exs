defmodule ServiceRadarWebNGWeb.Api.IdentitySecuritySpecTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.OpenAPI.AdminSpec
  alias ServiceRadarWebNGWeb.OpenAPI.IdentitySecuritySpec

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
      {"/api/admin/user-groups/{id}", "patch"},
      {"/api/admin/user-groups/{id}", "delete"},
      {"/api/admin/user-groups/{id}/members", "post"},
      {"/api/admin/user-groups/{id}/members/{user_id}", "delete"},
      {"/api/admin/user-groups/{id}/homepage", "put"},
      {"/api/admin/user-groups/{id}/role-profile", "put"},
      {"/api/admin/user-groups/{id}/role-profile", "delete"},
      {"/api/admin/user-groups/{id}/dashboard-grants", "get"},
      {"/api/admin/user-groups/{id}/dashboard-grants", "post"},
      {"/api/admin/user-groups/{id}/dashboard-grants/{target_id}", "delete"},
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

  test "removal operations accept one identifier convention" do
    paths = AdminSpec.document()["paths"]

    refute get_in(paths, ["/api/admin/user-groups/{id}/members", "delete"])
    refute get_in(paths, ["/api/admin/user-groups/{id}/dashboard-grants", "delete"])
  end

  test "dashboard grant operations declare their page schema, required source, and view-only grants" do
    spec = AdminSpec.document()
    paths = spec["paths"]
    schemas = spec["components"]["schemas"]

    list = get_in(paths, ["/api/admin/user-groups/{id}/dashboard-grants", "get"])

    assert get_in(list, ["responses", "200", "content", "application/json", "schema"]) ==
             %{"$ref" => "#/components/schemas/DashboardGrantPage"}

    page = schemas["DashboardGrantPage"]
    assert Enum.sort(page["required"]) == ["dashboards", "group_id", "more", "source"]

    assert get_in(page, ["properties", "dashboards", "items"]) ==
             %{"$ref" => "#/components/schemas/DashboardAudienceRow"}

    for {path, method} <- [
          {"/api/admin/user-groups/{id}/dashboard-grants", "get"},
          {"/api/admin/user-groups/{id}/dashboard-grants/{target_id}", "delete"}
        ] do
      source = Enum.find(get_in(paths, [path, method, "parameters"]), &(&1["name"] == "source"))
      assert source["in"] == "query"
      assert source["required"] == true
      assert source["schema"]["enum"] == ["authored", "package"]
    end

    refute Map.has_key?(schemas["DashboardGrantRequest"]["properties"], "access")
  end

  test "sudo operations require the browser session with its CSRF header and never advertise bearer authentication" do
    document = AdminSpec.document()
    paths = document["paths"]

    assert get_in(document, ["components", "securitySchemes", "csrfToken"]) == %{
             "type" => "apiKey",
             "in" => "header",
             "name" => "x-csrf-token"
           }

    for {path, method} <- [
          {"/api/v1/user/email", "put"},
          {"/api/v1/user/password", "put"},
          {"/api/v1/user/api-credentials", "post"},
          {"/api/v1/user/api-credentials/{id}/revoke", "post"},
          {"/api/v1/user/api-credentials/{id}", "delete"},
          {"/api/v1/user/docs-search-credentials", "post"},
          {"/api/v1/user/docs-search-credentials/{id}/rotate", "post"},
          {"/api/v1/user/docs-search-credentials/{id}/revoke", "post"},
          {"/api/v1/user/docs-search-credentials/{id}", "delete"}
        ] do
      assert get_in(paths, [path, method, "security"]) == [%{"sessionAuth" => [], "csrfToken" => []}],
             "#{String.upcase(method)} #{path} must require sessionAuth with csrfToken only"
    end
  end

  test "interactive mutations pair the browser session with its CSRF header and keep bearer as an alternative" do
    paths = AdminSpec.document()["paths"]

    for {path, method} <- [
          {"/api/v1/mcp-sessions/{id}", "delete"},
          {"/api/v1/mobile-devices/{id}", "delete"},
          {"/api/v1/user/preferences", "patch"}
        ] do
      assert get_in(paths, [path, method, "security"]) == [
               %{"sessionAuth" => [], "csrfToken" => []},
               %{"bearerAuth" => []}
             ],
             "#{String.upcase(method)} #{path} must require csrfToken with sessionAuth"
    end

    for path <- ["/api/v1/mcp-sessions", "/api/v1/mobile-devices", "/api/v1/user/preferences"] do
      assert get_in(paths, [path, "get", "security"]) == [%{"sessionAuth" => []}, %{"bearerAuth" => []}]
    end
  end

  test "operations document the conflict and retryable failures they return" do
    paths = AdminSpec.document()["paths"]

    assert get_in(paths, ["/api/admin/auth/lockouts/{id}/unlock", "post", "responses", "409"])

    for {path, method} <- [
          {"/api/v1/cli-sessions/{jti}", "delete"},
          {"/api/v1/mcp-sessions/{id}", "delete"},
          {"/api/v1/mobile-devices", "get"},
          {"/api/v1/mobile-devices/{id}", "delete"}
        ] do
      assert get_in(paths, [path, method, "responses", "503"]), "#{String.upcase(method)} #{path} must document 503"
    end
  end

  test "homepage updates accept only the encoded choice" do
    schemas = IdentitySecuritySpec.schemas()

    assert schemas["UserGroupHomepageUpdate"]["properties"] |> Map.keys() |> Enum.sort() == ["choice", "priority"]
    assert schemas["UserGroupHomepageUpdate"]["required"] == ["choice"]
    assert schemas["UserPreferencesUpdate"]["properties"] |> Map.keys() |> Enum.sort() == ["homepage_choice", "timezone"]
  end

  test "identity security schemas never emit an empty required array" do
    schemas = IdentitySecuritySpec.schemas()

    for {name, schema} <- schemas, Map.has_key?(schema, "required") do
      assert schema["required"] != [], "schema #{name} has an empty required array"
    end

    for name <- ~w(
          CliAuthPolicyUpdate AuthLockoutUnlockRequest UserPreferencesUpdate UserGroupUpdate
        ) do
      refute Map.has_key?(schemas[name], "required"), "schema #{name} should omit required"
    end
  end
end
