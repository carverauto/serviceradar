defmodule ServiceRadarWebNGWeb.Api.OpenapiControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: true

  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNGWeb.OpenAPI.AdminSpec

  @moduletag :web_ng_shared_fixture_db

  describe "GET /api/admin/openapi" do
    test "returns admin OpenAPI document for admin user", %{conn: conn} do
      admin = AshTestHelpers.admin_user_fixture()

      conn =
        conn
        |> log_in_user(admin)
        |> get(~p"/api/admin/openapi")

      assert conn.status == 200
      body = json_response(conn, 200)

      assert body["openapi"] == "3.0.3"
      assert get_in(body, ["paths", "/api/admin/bmp-settings", "get"])
      assert get_in(body, ["paths", "/api/admin/bmp-settings", "put"])
      assert get_in(body, ["paths", "/api/admin/users", "get"])
      assert get_in(body, ["paths", "/api/admin/edge-packages/{id}/download", "post"])
      assert get_in(body, ["paths", "/api/admin/plugin-packages/{id}/approve", "post"])
      assert get_in(body, ["paths", "/api/admin/plugin-assignments/{id}", "get"])
      assert get_in(body, ["paths", "/api/admin/network-credential-rules", "post"])
      assert get_in(body, ["paths", "/api/admin/network-credential-secrets/{id}/rotate", "post"])
      assert get_in(body, ["paths", "/api/admin/ansible-controllers", "post"])
      assert get_in(body, ["paths", "/api/admin/collectors/{id}/download", "post"])
      assert get_in(body, ["paths", "/api/admin/notifications/channels", "get"])
      assert get_in(body, ["paths", "/api/admin/notifications/deliveries/{id}", "get"])
      assert get_in(body, ["paths", "/api/admin/jobs", "get"])
      assert get_in(body, ["paths", "/api/admin/jobs/{id}/trigger", "post"])
      assert get_in(body, ["paths", "/api/admin/edge/dead-letters", "get"])
      assert get_in(body, ["paths", "/api/admin/netperf/policies", "post"])
      assert get_in(body, ["paths", "/api/v1/diagnostics/mtr", "post"])
      assert get_in(body, ["paths", "/api/v1/northbound-actions/launch", "post"])
      assert get_in(body, ["paths", "/api/v1/alerts/bulk/acknowledge", "post"])
      assert get_in(body, ["paths", "/api/v1/devices/{uid}/endpoint-inventory/scan", "post"])
      assert get_in(body, ["paths", "/api/v1/cli-sessions", "get"])
      assert get_in(body, ["paths", "/api/v1/mcp-sessions", "get"])
      assert get_in(body, ["paths", "/api/v1/mobile-devices", "get"])
      assert get_in(body, ["paths", "/api/admin/cli-auth-policy", "put"])
      assert get_in(body, ["paths", "/api/admin/auth/lockouts/{id}/unlock", "post"])
      assert get_in(body, ["paths", "/api/admin/user-groups/{id}/homepage", "put"])
      assert get_in(body, ["paths", "/api/admin/user-groups/{id}/dashboard-grants", "post"])
      assert get_in(body, ["paths", "/api/v1/user/preferences", "patch"])
      assert get_in(body, ["paths", "/api/v1/user/api-credentials/{id}/revoke", "post"])
      assert get_in(body, ["paths", "/api/admin/users/{id}/password", "post"])
      assert get_in(body, ["components", "schemas", "BmpSettings"])
      assert get_in(body, ["components", "schemas", "NotificationChannel"])
      assert get_in(body, ["components", "schemas", "CliSessionList"])
      assert get_in(body, ["components", "schemas", "UserPreferences"])
    end

    test "returns 403 for viewer", %{conn: conn} do
      viewer = AshTestHelpers.viewer_user_fixture()

      conn =
        conn
        |> log_in_user(viewer)
        |> get(~p"/api/admin/openapi")

      assert conn.status == 403
    end
  end

  describe "GET /api/docs/v1/admin/openapi.json" do
    test "returns public published OpenAPI document without authentication", %{conn: conn} do
      conn = get(conn, ~p"/api/docs/v1/admin/openapi.json")

      assert conn.status == 200
      body = json_response(conn, 200)

      assert body["openapi"] == "3.0.3"
      assert body["x-serviceradar-doc-version"] == "v1"
      assert body["x-serviceradar-doc-surface"] == "admin"
      assert body["x-serviceradar-doc-source"] == "serviceradar-web-ng"
      assert body["x-serviceradar-doc-artifact-path"] == AdminSpec.portal_artifact_path()
      assert get_in(body, ["paths", "/api/admin/users", "get"])
      assert get_in(body, ["paths", "/api/admin/notifications/providers/upload", "post"])
      assert get_in(body, ["paths", "/api/admin/users/{id}/password", "post"])
      assert get_in(body, ["paths", "/api/v1/user/preferences", "get"])
      assert get_in(body, ["components", "schemas", "BmpSettings"])
      assert get_in(body, ["components", "schemas", "NotificationDelivery"])
      assert get_in(body, ["components", "schemas", "AdminSetPasswordResult"])
    end
  end

  describe "GET /api/v2/open_api" do
    test "returns the Ash JSON:API OpenAPI document for an authenticated user", %{conn: conn} do
      conn =
        conn
        |> log_in_user(AshTestHelpers.viewer_user_fixture())
        |> get(~p"/api/v2/open_api")

      assert conn.status == 200
      body = json_response(conn, 200)

      assert body["openapi"] =~ "3.0"
      assert get_in(body, ["info", "title"]) == "ServiceRadar API"
      assert get_in(body, ["info", "version"]) == "2.0.0"
      assert is_map(body["paths"])
      # Operation paths carry the /api/v2 mount prefix so the console targets
      # the right URLs.
      assert Map.has_key?(body["paths"], "/api/v2/devices")
      assert Map.has_key?(body["paths"], "/api/v2/notification-channels")
      assert Map.has_key?(body["paths"], "/api/v2/notification-routes")
    end

    test "requires authentication (401 for anonymous callers)", %{conn: conn} do
      conn = get(conn, ~p"/api/v2/open_api")

      assert conn.status == 401
    end
  end

  describe "GET /api/v2/swaggerui" do
    test "renders the API console for an authenticated user", %{conn: conn} do
      conn =
        conn
        |> log_in_user(AshTestHelpers.viewer_user_fixture())
        |> get(~p"/api/v2/swaggerui")

      assert conn.status == 200
      body = html_response(conn, 200)

      assert body =~ "Swagger UI"
      assert body =~ "/api/v2/open_api"
    end

    test "redirects unauthenticated users to log in", %{conn: conn} do
      conn = get(conn, ~p"/api/v2/swaggerui")

      assert redirected_to(conn) == ~p"/users/log-in"
    end
  end

  describe "GET /api/v2/redoc" do
    test "renders Redoc for an authenticated user", %{conn: conn} do
      conn =
        conn
        |> log_in_user(AshTestHelpers.viewer_user_fixture())
        |> get(~p"/api/v2/redoc")

      assert conn.status == 200
      body = html_response(conn, 200)

      assert body =~ "ReDoc"
      assert body =~ "/api/v2/open_api"
    end

    test "redirects unauthenticated users to log in", %{conn: conn} do
      conn = get(conn, ~p"/api/v2/redoc")

      assert redirected_to(conn) == ~p"/users/log-in"
    end
  end
end
