defmodule ServiceRadar.Dashboards.CameraGridTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Catalog.PackManifest
  alias ServiceRadar.Dashboards.CameraGrid

  @pin_a "00000000-0000-4000-8000-00000000000a"
  @pin_b "00000000-0000-4000-8000-00000000000b"

  test "a grid with every option, or none, is valid" do
    full = %{
      "page_size" => 64,
      "pinned_camera_ids" => [@pin_b, @pin_a],
      "tour_interval_seconds" => 20,
      "show_offline" => false
    }

    assert CameraGrid.validate("in:cameras group:T1", full) == :ok
    assert CameraGrid.validate("in:cameras", nil) == :ok

    assert CameraGrid.settings(full) == %{
             page_size: 64,
             pinned_camera_ids: [@pin_b, @pin_a],
             tour_interval_seconds: 20,
             show_offline: false
           }

    assert %{pinned_camera_ids: [], tour_interval_seconds: nil, show_offline: true} =
             CameraGrid.settings(%{})
  end

  test "the query must select cameras" do
    for query <- [
          "in:cameras",
          "group:\"Gate B12\" IN:Cameras",
          "in:camera_sources sort:name:asc",
          ~s|in:cameras name:"in:devices stats:none"|
        ] do
      assert CameraGrid.validate(query, %{}) == :ok, query
    end

    for query <- [
          "in:devices",
          "group:T1",
          ~s|name:"in:cameras"|,
          "in:cameras in:devices",
          ~s|in:cameras stats:"count() as total by vendor"|,
          ~s|IN:cameras STATS:"count() as total by vendor"|,
          "",
          nil
        ] do
      assert {:error, message} = CameraGrid.validate(query, %{})
      assert message =~ "camera grid", inspect(query)
    end
  end

  test "refuses options outside the format, naming the option" do
    for {config, option} <- [
          {%{"page_size" => 12}, "page_size"},
          {%{"page_size" => "16"}, "page_size"},
          {%{"pinned_camera_ids" => @pin_a}, "pinned_camera_ids"},
          {%{"pinned_camera_ids" => ["front-door"]}, "pinned_camera_ids"},
          {%{"pinned_camera_ids" => [@pin_a, @pin_b, @pin_a]}, "pinned_camera_ids"},
          {%{"tour_interval_seconds" => 0}, "tour_interval_seconds"},
          {%{"tour_interval_seconds" => 20.5}, "tour_interval_seconds"},
          {%{"show_offline" => "no"}, "show_offline"},
          {["page_size"], "options"}
        ] do
      assert {:error, message} = CameraGrid.validate("in:cameras", config)
      assert message =~ option, inspect(config)
    end
  end

  test "a solution pack's camera grid follows the same rules" do
    pack = fn query, config ->
      PackManifest.validate_dashboard_doc(
        %{
          "version" => 1,
          "slug" => "terminal-wall",
          "title" => "Terminal wall",
          "panels" => [
            %{
              "title" => "Gates",
              "srql_query" => query,
              "visual_type" => "camera_grid",
              "visual_config" => config,
              "layout" => %{"x" => 0, "y" => 0, "w" => 12, "h" => 12}
            }
          ]
        },
        "dashboards/wall.json"
      )
    end

    assert {:ok, _doc} = pack.("in:cameras group:T1", %{"page_size" => 9})

    assert {:error, [%{code: "invalid_camera_grid"}]} =
             pack.("in:devices", %{})

    assert {:error, [%{code: "invalid_camera_grid"}]} =
             pack.("in:cameras", %{"page_size" => 7})
  end
end
