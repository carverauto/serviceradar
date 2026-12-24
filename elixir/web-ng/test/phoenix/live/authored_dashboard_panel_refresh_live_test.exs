defmodule ServiceRadarWebNGWeb.AuthoredDashboardPanelRefreshLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.Users
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelRefresh

  @moduletag :web_ng_shared_fixture_db

  defmodule EventsStub do
    @moduledoc false
    def query(_query, _opts) do
      message = Application.fetch_env!(:serviceradar_web_ng, :panel_refresh_test_message)
      {:ok, %{"results" => [%{"message" => message}]}}
    end
  end

  setup %{conn: conn} do
    previous = Application.fetch_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, EventsStub)
    store_event("Door opened")

    on_exit(fn ->
      Application.delete_env(:serviceradar_web_ng, :panel_refresh_test_message)

      case previous do
        {:ok, module} -> Application.put_env(:serviceradar_web_ng, :srql_module, module)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)

    {:ok, conn: conn, scope: Scope.for_user(admin_user_fixture())}
  end

  test "an events table shows a new event when its timer fires", %{conn: conn, scope: scope} do
    {dashboard, panel} = dashboard!(scope)
    view = open(conn, scope.user, dashboard)
    assert has_element?(view, "#authored-dashboard-panels", "Door opened")

    store_event("Window opened")
    due(view, panel)

    assert render_async(view, 5_000) =~ "Window opened"
  end

  test "a viewer leaves the dashboard at the first reload after it became private", %{conn: conn, scope: scope} do
    {dashboard, panel} = dashboard!(scope)
    view = open(conn, viewer_user_fixture(), dashboard)

    {:ok, _dashboard} = Dashboards.update_authored_dashboard(scope, dashboard, %{visibility: :private})
    due(view, panel)

    assert_redirect(view, "/analytics", 5_000)
  end

  test "a viewer deactivated after opening the dashboard gets no new rows and leaves it", %{conn: conn, scope: scope} do
    {dashboard, panel} = dashboard!(scope)
    viewer = viewer_user_fixture()
    view = open(conn, viewer, dashboard)

    {:ok, _viewer} = Users.deactivate(viewer, actor: SystemActor.system(:test))
    store_event("Window opened")
    due(view, panel)

    assert_redirect(view, "/analytics", 5_000)
  end

  test "an interval below the minimum is refused, and a stored one does not block other changes", %{scope: scope} do
    {_dashboard, panel} = dashboard!(scope)

    assert {:error, {:invalid_refresh_interval_seconds, 3, 5, 86_400}} =
             Dashboards.update_authored_panel(scope, panel, %{refresh_interval_seconds: 3})

    old = panel |> Ash.Changeset.for_update(:update, %{refresh_interval_seconds: 3}) |> Ash.update!(scope: scope)
    assert {:ok, %{position: 4}} = Dashboards.update_authored_panel(scope, old, %{position: 4})
  end

  defp dashboard!(scope) do
    {:ok, dashboard} =
      Dashboards.create_authored_dashboard(scope, %{
        title: "Synthetic refresh #{System.unique_integer([:positive])}",
        status: :active,
        visibility: :public
      })

    {:ok, panel} =
      Dashboards.create_authored_panel(scope, %{
        dashboard_id: dashboard.id,
        title: "Events",
        srql_query: "in:events",
        visual_type: :table,
        refresh_interval_seconds: 5
      })

    {dashboard, panel}
  end

  defp open(conn, user, dashboard) do
    path = ~p"/dashboard/#{Dashboards.authored_dashboard_route_ref(dashboard)}"
    {:ok, view, _html} = conn |> log_in_user(user) |> live(path)
    render_async(view, 5_000)
    # What the DashboardPanels hook reports.
    view |> element("#authored-dashboard-panels") |> render_hook("dashboard_tab_visibility", %{"visible" => true})
    view
  end

  defp due(view, panel), do: send(view.pid, {PanelRefresh, {:due, panel.id}})

  defp store_event(message), do: Application.put_env(:serviceradar_web_ng, :panel_refresh_test_message, message)
end
