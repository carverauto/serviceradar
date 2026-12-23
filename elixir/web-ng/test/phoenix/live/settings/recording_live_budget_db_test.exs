defmodule ServiceRadarWebNGWeb.Settings.RecordingLiveBudgetDBTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Camera.LiveBudgetSettings
  alias ServiceRadarWebNG.AshTestHelpers

  @moduletag :web_ng_shared_fixture_db

  test "an administrator changes how many live cameras one person may watch", %{conn: conn} do
    conn = log_in_user(conn, AshTestHelpers.admin_user_fixture())
    {:ok, view, _html} = live(conn, ~p"/settings/recording?tab=live")

    view |> form("#live-budget-form", live_budget: %{per_viewer_live_limit: 24}) |> render_submit()
    assert has_element?(view, "#live-budget-notice", "Saved.")

    view |> form("#live-budget-form", live_budget: %{per_viewer_live_limit: 0}) |> render_submit()
    assert has_element?(view, "#live-budget-notice", "not saved")

    assert {:ok, %{per_viewer_live_limit: 24}} =
             LiveBudgetSettings.get_settings(actor: AshTestHelpers.system_actor())
  end
end
