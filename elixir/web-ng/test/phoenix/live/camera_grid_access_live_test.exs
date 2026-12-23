defmodule ServiceRadarWebNGWeb.CameraGridAccessLiveTest do
  @moduledoc """
  A camera grid on a saved dashboard, through real SRQL and camera access: a
  viewer whose only camera access is a device group grant gets that group's
  cameras, pinned ones included, and no others.
  """
  # Device group writes flush the shared RBAC cache, so stay serial.
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest
  import ServiceRadar.Test.CameraAccessFixtures, only: [camera!: 2, grant!: 3, group!: 0, user!: 1]

  alias ServiceRadar.Identity.RBAC
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards

  @moduletag :web_ng_shared_fixture_db

  setup do
    on_exit(&RBAC.invalidate_all_caches/0)
  end

  test "pages the cameras the viewer may see, the pinned one first, and follows the dashboard's variables", %{
    conn: conn
  } do
    gate = group!()

    [first, second, third] =
      for name <- ["Gate 1", "Gate 2", "Gate 3"], do: camera!([gate], %{display_name: name, vendor: "vendor-a"})

    offline = camera!([gate], %{display_name: "Gate 4", vendor: "vendor-a", availability_status: "offline"})
    other_vendor = camera!([gate], %{display_name: "Gate 5", vendor: "vendor-b"})
    elsewhere = camera!([], %{display_name: "Gate 0", vendor: "vendor-a"})

    member = user!(["analytics.view"])
    grant!(member, gate, ["devices.cameras.view"])

    owner = Scope.for_user(admin_user_fixture())

    {:ok, dashboard} =
      Dashboards.create_authored_dashboard(owner, %{
        title: "Synthetic wall #{System.unique_integer([:positive])}",
        status: :active,
        visibility: :public,
        variables: %{"vendor" => %{"default" => "vendor-a"}}
      })

    {:ok, _panel} =
      Dashboards.create_authored_panel(owner, %{
        dashboard_id: dashboard.id,
        title: "Gates",
        srql_query: "in:cameras vendor:$vendor sort:name:asc",
        visual_type: "camera_grid",
        visual_config: %{"page_size" => 2, "pinned_camera_ids" => [elsewhere.id, third.id]},
        layout: %{"x" => 0, "y" => 0, "w" => 12, "h" => 12}
      })

    {:ok, view, _html} =
      conn |> log_in_user(member) |> live(~p"/dashboard/#{Dashboards.authored_dashboard_route_ref(dashboard)}")

    render_async(view, 5_000)
    grid = grid(view)
    assert tiles(grid) == [third.id, first.id]

    grid |> element("button", "Next") |> render_click()
    render_async(grid, 5_000)
    assert tiles(grid) == [second.id, offline.id]
    assert has_element?(grid, "[data-camera-id='#{offline.id}']", "Camera is offline")
    refute render(grid) =~ elsewhere.id

    # The pinned camera stays first whatever the query selects.
    render_change(view, "change_variable", %{"variables" => %{"vendor" => "vendor-b"}})
    assert view |> grid() |> tiles() == [third.id, other_vendor.id]
  end

  test "a camera grid that does not read cameras, or has an unknown page size, is not saved" do
    owner = Scope.for_user(admin_user_fixture())

    {:ok, dashboard} =
      Dashboards.create_authored_dashboard(owner, %{title: "Synthetic wall #{System.unique_integer([:positive])}"})

    panel = %{dashboard_id: dashboard.id, title: "Wall", srql_query: "in:cameras", visual_type: "camera_grid"}

    assert {:error, "a camera grid's query must be in:cameras"} =
             Dashboards.create_authored_panel(owner, %{panel | srql_query: "in:devices"})

    assert {:error, "page_size" <> _rest} =
             Dashboards.create_authored_panel(owner, Map.put(panel, :visual_config, %{"page_size" => 5}))
  end

  defp grid(view) do
    [grid] = live_children(view)
    render_async(grid, 5_000)
    grid
  end

  defp tiles(grid) do
    grid
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-camera-id]")
    |> LazyHTML.attribute("data-camera-id")
  end
end
