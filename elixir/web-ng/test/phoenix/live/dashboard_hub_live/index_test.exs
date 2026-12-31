defmodule ServiceRadarWebNGWeb.DashboardHubLive.IndexTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DashboardHubLive.Index

  @moduletag :db_free

  test "disconnected mount renders loading placeholder instead of blank page" do
    socket = %Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope:
          Scope.for_user(%{id: "00000000-0000-0000-0000-000000000001", email: "viewer@example.test", role: :viewer})
      }
    }

    {:ok, mounted} = Index.mount(%{}, %{}, socket)

    assert mounted.assigns.loading?
    assert is_nil(mounted.assigns.view)

    html = render_component(&Index.render/1, mounted.assigns)
    assert html =~ "Loading dashboards..."
  end
end
