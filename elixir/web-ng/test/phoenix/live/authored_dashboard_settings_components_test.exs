defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.SettingsComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [to_form: 2]
  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.SettingsComponents

  @moduletag :unit
  @moduletag :db_free

  @kept_grant %{
    id: "grant-1",
    subject_type: :user,
    subject_user: %{display_name: "Synthetic Viewer", email: "viewer@example.com"},
    access: :view
  }

  test "choosing Private when the grants could not be reread warns that access is withdrawn" do
    html = render_private(grants_unknown?: true, access_grants: [])

    assert html =~ ~s(id="dashboard-private-warning")
    refute html =~ ~s(id="dashboard-private-notice")
  end

  test "choosing Private on a private dashboard with known kept grants shows the dormant-grant notice" do
    html = render_private(grants_unknown?: false, access_grants: [@kept_grant])

    assert html =~ ~s(id="dashboard-private-notice")
    refute html =~ ~s(id="dashboard-private-warning")
  end

  defp render_private(opts) do
    render_component(&SettingsComponents.sharing_settings/1,
      dashboard: %{id: "dashboard-1", visibility: :private},
      visibility: :private,
      grants_unknown?: Keyword.fetch!(opts, :grants_unknown?),
      access_grants: Keyword.fetch!(opts, :access_grants),
      user_grant_form: to_form(%{}, as: :grant),
      group_grant_form: to_form(%{}, as: :grant),
      show_pickers?: false
    )
  end
end
