defmodule ServiceRadarWebNGWeb.AuthoredDashboardVisibilityLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards

  @moduletag :web_ng_shared_fixture_db

  test "choosing Private warns that grants stop applying, and a new grant shares the dashboard again", %{conn: conn} do
    owner = admin_user_fixture()
    first = viewer_user_fixture()
    second = viewer_user_fixture()
    scope = Scope.for_user(owner)

    {:ok, dashboard} =
      Dashboards.create_authored_dashboard(scope, %{
        title: "Synthetic visibility #{System.unique_integer([:positive])}",
        status: :active,
        visibility: :shared
      })

    {:ok, _grant} =
      Dashboards.grant_authored_dashboard_to_user(scope, %{
        dashboard_id: dashboard.id,
        subject_user_id: first.id,
        access: :view
      })

    {:ok, view, _html} =
      conn
      |> log_in_user(owner)
      |> live(~p"/dashboard/#{Dashboards.authored_dashboard_route_ref(dashboard)}")

    render_async(view, 5_000)
    view |> element("button[phx-click='open_settings']", "Settings") |> render_click()
    refute has_element?(view, "#dashboard-private-warning")

    private = %{"dashboard" => %{"visibility" => "private"}}
    view |> form("#dashboard-visibility-form", private) |> render_change()

    assert view |> element("#dashboard-private-warning") |> render() =~ "will lose access until you share it"
    assert visibility(scope, dashboard) == :shared

    view |> form("#dashboard-visibility-form", private) |> render_submit()

    refute has_element?(view, "#dashboard-private-warning")
    assert has_element?(view, "#dashboard-private-notice")
    assert visibility(scope, dashboard) == :private

    html =
      view
      |> form("form[phx-submit='grant_user']", %{
        "grant" => %{"subject_user_id" => second.id, "access" => "view"}
      })
      |> render_submit()

    assert html =~ "This dashboard is now Shared"
    refute has_element?(view, "#dashboard-private-notice")
    assert visibility(scope, dashboard) == :shared
  end

  test "choosing Private warns about a grant added after the page opened", %{conn: conn} do
    owner = admin_user_fixture()
    grantee = viewer_user_fixture()
    scope = Scope.for_user(owner)

    {:ok, dashboard} =
      Dashboards.create_authored_dashboard(scope, %{
        title: "Synthetic late grant #{System.unique_integer([:positive])}",
        status: :active,
        visibility: :shared
      })

    {:ok, view, _html} =
      conn
      |> log_in_user(owner)
      |> live(~p"/dashboard/#{Dashboards.authored_dashboard_route_ref(dashboard)}")

    render_async(view, 5_000)
    view |> element("button[phx-click='open_settings']", "Settings") |> render_click()

    {:ok, _grant} =
      Dashboards.grant_authored_dashboard_to_user(scope, %{
        dashboard_id: dashboard.id,
        subject_user_id: grantee.id,
        access: :view
      })

    view
    |> form("#dashboard-visibility-form", %{"dashboard" => %{"visibility" => "private"}})
    |> render_change()

    assert has_element?(view, "#dashboard-private-warning")
  end

  test "saving Private after another session shared the dashboard warns and makes it private", %{conn: conn} do
    owner = admin_user_fixture()
    grantee = viewer_user_fixture()
    scope = Scope.for_user(owner)

    {:ok, dashboard} =
      Dashboards.create_authored_dashboard(scope, %{
        title: "Synthetic shared elsewhere #{System.unique_integer([:positive])}",
        status: :active,
        visibility: :private
      })

    {:ok, view, _html} =
      conn
      |> log_in_user(owner)
      |> live(~p"/dashboard/#{Dashboards.authored_dashboard_route_ref(dashboard)}")

    render_async(view, 5_000)
    view |> element("button[phx-click='open_settings']", "Settings") |> render_click()

    {:ok, _grant} =
      Dashboards.grant_authored_dashboard_to_user(scope, %{
        dashboard_id: dashboard.id,
        subject_user_id: grantee.id,
        access: :view
      })

    assert visibility(scope, dashboard) == :shared

    private = %{"dashboard" => %{"visibility" => "private"}}
    view |> form("#dashboard-visibility-form", private) |> render_change()

    assert has_element?(view, "#dashboard-private-warning")
    refute has_element?(view, "#dashboard-private-notice")

    html = view |> form("#dashboard-visibility-form", private) |> render_submit()

    assert html =~ "Visibility updated"
    assert visibility(scope, dashboard) == :private
  end

  defp visibility(scope, dashboard) do
    {:ok, dashboard} = Dashboards.get_authored_dashboard(scope, dashboard.id)
    dashboard.visibility
  end
end
