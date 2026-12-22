defmodule ServiceRadarWebNGWeb.Api.MobileDashboardControllerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn

  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.MobileDashboardController

  @moduletag :db_free

  test "malformed input is refused before anything is read" do
    panel = %{"id" => "site01", "panel_id" => "1"}
    layer = %{"slug" => "terminal-map", "panel_id" => "1", "layer_id" => "sites"}

    for {action, params} <- [
          {:index, %{"page" => "-1"}},
          {:index, %{"page" => "two"}},
          {:index, %{"folder" => %{"a" => "1"}}},
          {:show, %{"id" => "site01", "folder" => ["1"]}},
          {:search, %{"q" => "wall", "page" => %{"a" => "1"}}},
          {:search, %{"q" => ["wall"]}},
          {:search, %{"q" => "wall\0"}},
          {:favorite, %{"type" => "folder", "id" => "site01", "favorite" => true}},
          {:favorite, %{"type" => "authored", "id" => "site01", "favorite" => "true"}},
          {:favorite, %{"type" => "authored", "favorite" => true}},
          {:panel_data, Map.put(panel, "time", "last_24h limit:9999")},
          {:panel_data, Map.put(panel, "time", "last_90d")},
          {:panel_data, Map.put(panel, "variables", ["site"])},
          {:panel_data, Map.put(panel, "variables", nil)},
          {:panel_data, Map.put(panel, "variables", false)},
          {:panel_data, Map.put(panel, "variables", %{"site" => %{"a" => 1}})},
          {:panel_data, Map.put(panel, "folder", 1)},
          {:package_panel_data, Map.put(layer, "time", "last_90d")},
          {:layer_data, Map.put(layer, "variables", %{"site" => %{"a" => 1}})}
        ] do
      assert %{"error" => "invalid_request"} = action |> call(params) |> json_response(400)
    end
  end

  # This lane has no database, so each read fails as it does in an outage.
  test "a read that fails is a 503 to try again, never an empty answer" do
    folder = "00000000-0000-4000-8000-0000000000f1"

    for {action, params} <- [
          {:index, %{}},
          {:index, %{"folder" => folder}},
          {:search, %{"q" => "wall"}},
          {:show, %{"id" => "site01"}},
          {:show_package, %{"slug" => "terminal-map"}},
          {:package_panel_data, %{"slug" => "terminal-map", "panel_id" => "1"}},
          {:layer_data, %{"slug" => "terminal-map", "panel_id" => "1", "layer_id" => "sites"}},
          {:panel_data, %{"id" => "site01", "panel_id" => "1", "time" => "last_1h"}},
          {:favorite, %{"type" => "package", "id" => "terminal-map", "favorite" => true}}
        ] do
      {conn, _log} = with_log(fn -> call(action, params) end)

      assert %{"error" => "temporarily_unavailable"} = json_response(conn, 503)
      assert get_resp_header(conn, "retry-after") == ["5"]
    end
  end

  defp call(action, params) do
    user = %User{id: "00000000-0000-4000-8000-000000000001", role: :operator, status: :active}
    permissions = MapSet.new(["analytics.view"])

    build_conn()
    |> assign(:current_scope, Scope.for_user(user, permissions: permissions))
    |> then(&apply(MobileDashboardController, action, [&1, params]))
  end
end
