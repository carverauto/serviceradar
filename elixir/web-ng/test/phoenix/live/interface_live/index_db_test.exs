defmodule ServiceRadarWebNGWeb.InterfaceLive.IndexDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Repo

  @moduletag :web_ng_shared_fixture_db

  test "the list shows how many interfaces match, not only how many are on the page", %{conn: conn} do
    device = "interface-list-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now(:second)

    Repo.insert_all("ocsf_devices", [%{uid: device}])

    Repo.insert_all(
      "discovered_interfaces",
      for(n <- 1..3, do: %{device_id: device, interface_uid: "port-#{n}", timestamp: now})
    )

    query = ~s(in:interfaces device_id:"#{device}" time:last_7d sort:timestamp:desc limit:2)
    conn = log_in_user(conn, AshTestHelpers.admin_user_fixture())

    {:ok, _view, html} = live(conn, ~p"/interfaces?#{[q: query]}")

    assert html =~ "Showing 2 of 3 results"
    assert html =~ "Page 1 of 2"
  end
end
