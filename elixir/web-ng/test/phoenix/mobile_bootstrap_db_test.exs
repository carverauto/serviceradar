defmodule ServiceRadarWebNGWeb.MobileBootstrapDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Identity.User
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
    assert %{"type" => "authored", "id" => id, "title" => ^title, "path" => path} = home
    assert id == dashboard.id
    assert build_conn() |> log_in_user(viewer) |> get(~p"/") |> redirected_to() == path

    {:ok, _viewer} = User.update_homepage_preference(viewer, %{"kind" => "overview"}, actor: viewer)
    assert %{"home_dashboard" => nil} = token |> bootstrap() |> json_response(200)
  end

  test "bootstrap needs a signed-in user" do
    assert build_conn() |> get("/api/mobile/v1/bootstrap") |> json_response(401)
  end

  defp phone(user) do
    {_grant, tokens} = sign_in(user, installation())
    tokens.access_token
  end

  defp bootstrap(token) do
    build_conn() |> put_req_header("authorization", "Bearer #{token}") |> get("/api/mobile/v1/bootstrap")
  end
end
