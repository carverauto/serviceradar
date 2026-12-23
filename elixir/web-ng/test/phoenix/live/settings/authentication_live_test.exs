defmodule ServiceRadarWebNGWeb.Settings.AuthenticationLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.AshTestHelpers

  @moduletag :web_ng_shared_fixture_db

  test "treats password-only mode as SSO disabled and repairs a contradictory saved flag", %{conn: conn} do
    Repo.query!("""
    UPDATE platform.auth_settings
       SET mode = 'password_only',
           is_enabled = true,
           updated_at = now()
    """)

    admin = AshTestHelpers.admin_user_fixture()

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/settings/authentication")

    assert has_element?(
             view,
             "#authentication-status[data-auth-mode='password_only'][data-sso-enabled='false']"
           )

    assert has_element?(view, "#authentication-settings-form input[name='settings[is_enabled]'][disabled]")

    # The checkbox is disabled, so a browser never submits it. A stale or
    # hand-crafted client still can; pass the contradictory flag outside the
    # form's validated fields the way such a client would.
    view
    |> form("#authentication-settings-form", %{"settings" => %{"mode" => "password_only"}})
    |> render_submit(%{"settings" => %{"is_enabled" => "true"}})

    assert %{rows: [[false]]} = Repo.query!("SELECT is_enabled FROM platform.auth_settings LIMIT 1")
  end

  test "saves the mobile sign-in limits, and says which one it refuses", %{conn: conn} do
    admin = AshTestHelpers.admin_user_fixture()
    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/settings/authentication")

    html = submit_limits(view, 91, 120, 12)
    assert html =~ "must be from 1 to 90 days"
    assert has_element?(view, "input[name='settings[mobile_idle_days]'][value='91']")
    refute saved_limits() == [91, 120, 12]

    html = submit_limits(view, 14, 60, 12)
    refute html =~ "must be from"
    assert saved_limits() == [14, 60, 12]
  end

  defp submit_limits(view, idle, absolute, unverified) do
    view
    |> form("#authentication-settings-form", %{
      "settings" => %{
        "mode" => "password_only",
        "mobile_idle_days" => idle,
        "mobile_absolute_days" => absolute,
        "mobile_unverified_sso_hours" => unverified
      }
    })
    |> render_submit()
  end

  defp saved_limits do
    %{rows: [limits]} =
      Repo.query!("""
      SELECT mobile_idle_days, mobile_absolute_days, mobile_unverified_sso_hours
        FROM platform.auth_settings
       LIMIT 1
      """)

    limits
  end
end
