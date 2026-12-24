defmodule ServiceRadarWebNGWeb.MobileBootstrapDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Dashboards.DashboardPackage
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Repo
  alias ServiceRadar.Test.CameraAccessFixtures
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards

  @moduletag :web_ng_shared_fixture_db

  test "a signed-in phone gets its user, permissions and features" do
    viewer = viewer_user_fixture()
    {:ok, viewer} = User.update_timezone_preference(viewer, %{timezone: "America/Chicago"}, actor: viewer)

    body = viewer |> phone() |> bootstrap() |> json_response(200)

    assert body["user"] == %{
             "id" => viewer.id,
             "email" => to_string(viewer.email),
             "display_name" => viewer.display_name,
             "role" => "viewer",
             "timezone" => "America/Chicago"
           }

    assert "devices.view" in body["permissions"]
    refute "settings.rbac.manage" in body["permissions"]
    assert %{"available" => true, "reason" => nil} = Enum.find(body["features"], &(&1["id"] == "devices"))
  end

  test "the home dashboard is the one the web opens, and null when the web opens a page" do
    admin = admin_user_fixture()
    title = "Mobile home #{System.unique_integer([:positive])}"

    {:ok, dashboard} =
      Dashboards.create_authored_dashboard(Scope.for_user(admin), %{
        title: title,
        description: "",
        visibility: :public,
        status: :active
      })

    viewer = viewer_user_fixture()
    token = phone(viewer)

    homepage = %{"kind" => "dashboard", "target_type" => "authored", "target_id" => dashboard.id}
    {:ok, viewer} = User.update_homepage_preference(viewer, homepage, actor: viewer)

    home = token |> bootstrap() |> json_response(200) |> Map.fetch!("home_dashboard")
    assert %{"type" => "authored", "native" => false, "id" => id, "title" => ^title, "path" => path} = home
    assert id == dashboard.id
    assert build_conn() |> log_in_user(viewer) |> get(~p"/") |> redirected_to() == path

    {:ok, _viewer} = User.update_homepage_preference(viewer, %{"kind" => "overview"}, actor: viewer)
    assert %{"home_dashboard" => nil} = token |> bootstrap() |> json_response(200)
  end

  test "a package dashboard the user can read opens dashboards without analytics.view" do
    # A public dashboard that another test left behind would be readable too. The
    # sandbox rolls this back.
    Repo.query!("UPDATE platform.dashboard_instances SET enabled = false")

    user = user_without_analytics()
    token = phone(user)
    dashboards = fn body -> Enum.find(body["features"], &(&1["id"] == "dashboards")) end

    # Someone else's private dashboard does not count.
    private_package_dashboard!(viewer_user_fixture())
    body = token |> bootstrap() |> json_response(200)
    refute "analytics.view" in body["permissions"]
    assert %{"available" => false, "reason" => "permission_required"} = dashboards.(body)

    instance = private_package_dashboard!(user)
    homepage = %{"kind" => "dashboard", "target_type" => "package", "target_id" => instance.route_slug}
    {:ok, _user} = User.update_homepage_preference(user, homepage, actor: user)

    body = token |> bootstrap() |> json_response(200)
    assert %{"available" => true, "reason" => nil} = dashboards.(body)

    assert body["home_dashboard"] == %{
             "type" => "package",
             "id" => instance.route_slug,
             "title" => instance.name,
             "native" => false,
             "path" => "/dashboards/#{instance.route_slug}"
           }
  end

  test "a grant on a device group opens cameras without a fleet-wide camera permission" do
    user = CameraAccessFixtures.user!(["devices.view"])
    token = phone(user)
    cameras = fn -> Enum.find(json_response(bootstrap(token), 200)["features"], &(&1["id"] == "cameras")) end

    assert %{"available" => false, "reason" => "permission_required"} = cameras.()

    CameraAccessFixtures.grant!(user, CameraAccessFixtures.group!(), ["devices.cameras.view"])
    assert %{"available" => true, "reason" => nil} = cameras.()
  end

  test "bootstrap needs a signed-in user" do
    assert build_conn() |> get("/api/mobile/v1/bootstrap") |> json_response(401)
  end

  defp user_without_analytics do
    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "mobile-no-analytics-#{System.unique_integer([:positive])}", permissions: ["devices.view"]},
        actor: system_actor(),
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, user} =
      User.update_role_profile(viewer_user_fixture(), %{role_profile_id: profile.id}, actor: system_actor())

    user
  end

  defp private_package_dashboard!(owner) do
    unique = System.unique_integer([:positive])

    renderer = %{
      "kind" => "browser_module",
      "interface_version" => "dashboard-browser-module-v1",
      "artifact" => "renderer.js",
      "sha256" => String.duplicate("a", 64),
      "trust" => "trusted"
    }

    manifest = %{
      "schema_version" => 1,
      "id" => "com.example.mobile.#{unique}",
      "name" => "Mobile package",
      "version" => "0.1.0",
      "renderer" => renderer,
      "data_frames" => [%{"id" => "devices", "query" => "in:devices limit:1", "encoding" => "json_rows"}],
      "capabilities" => ["srql.execute"]
    }

    package =
      DashboardPackage
      |> Ash.Changeset.for_create(:create, %{
        dashboard_id: manifest["id"],
        name: manifest["name"],
        version: manifest["version"],
        manifest: manifest,
        renderer: renderer,
        wasm_object_key: "dashboards/test/#{unique}.js",
        content_hash: renderer["sha256"],
        verification_status: "verified"
      })
      |> Ash.create!(actor: system_actor())
      |> Ash.Changeset.for_update(:enable, %{})
      |> Ash.update!(actor: system_actor())

    {:ok, instance} =
      Dashboards.create_instance(
        package,
        %{
          name: "Mobile package #{unique}",
          route_slug: "mobile-package-#{unique}",
          enabled: true,
          visibility: :private,
          owner_id: owner.id
        },
        actor: system_actor()
      )

    instance
  end

  defp phone(user) do
    {_grant, tokens} = sign_in(user, installation())
    tokens.access_token
  end

  defp bootstrap(token) do
    build_conn() |> put_req_header("authorization", "Bearer #{token}") |> get("/api/mobile/v1/bootstrap")
  end
end
