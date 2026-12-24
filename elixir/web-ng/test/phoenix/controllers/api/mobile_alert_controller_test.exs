defmodule ServiceRadarWebNGWeb.Api.MobileAlertControllerTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]

  alias ServiceRadarWebNGWeb.Api.MobileAlertController

  @moduletag :db_free

  test "a snooze has one of the durations the apps offer, not the free minutes of the web" do
    for params <- [
          %{},
          %{"duration" => "2h"},
          %{"duration" => 3600},
          %{"duration" => "custom", "custom_minutes" => "10080"}
        ] do
      conn = MobileAlertController.snooze(build_conn(), Map.put(params, "id", "00000000-0000-4000-8000-0000000000e1"))
      assert %{"error" => "invalid_request"} = json_response(conn, 400)
    end
  end
end
