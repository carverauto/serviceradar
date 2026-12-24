defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelParamsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Dashboards.CameraGrid
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelParams

  @moduletag :db_free

  test "stores capacity forecast mode in display config" do
    attrs =
      PanelParams.attrs(%{
        "title" => "Interface runway",
        "srql_query" => "in:capacity_forecasts status:projected limit:25",
        "visual_type" => "line",
        "capacity_forecast_mode" => "capacity_forecast",
        "time_field" => "forecasted_at",
        "value_field" => "projected_value"
      })

    assert attrs.display_config["capacity_forecast"] == true
  end

  test "round-trips capacity forecast mode from a panel" do
    panel = %{
      dataset_key: "capacity",
      title: "Interface runway",
      srql_query: "in:capacity_forecasts status:projected limit:25",
      visual_type: :line,
      data_binding: %{"time_field" => "forecasted_at", "value_field" => "projected_value"},
      display_config: %{"capacity_forecast" => true},
      visual_config: %{},
      layout: %{}
    }

    assert PanelParams.from_panel(panel)["capacity_forecast_mode"] == "capacity_forecast"
  end

  test "the refresh interval is saved as given, and a stored one below the minimum is shown as the minimum" do
    saved = fn value -> PanelParams.attrs(%{"refresh_interval_seconds" => value}).refresh_interval_seconds end
    assert Enum.map(["30", " 5 ", "", "3", "2.5", "soon"], saved) == [30, 5, 0, 3, "2.5", "soon"]

    panel = %{
      dataset_key: "events",
      title: "Events",
      srql_query: "in:events",
      visual_type: :table,
      data_binding: %{},
      display_config: %{},
      visual_config: %{},
      layout: %{},
      refresh_interval_seconds: 3
    }

    assert PanelParams.from_panel(panel)["refresh_interval_seconds"] == "5"
  end

  describe "a camera grid" do
    @pins ["00000000-0000-4000-8000-00000000000b", "00000000-0000-4000-8000-00000000000a"]

    test "is saved with the options the editor shows, and nothing from the fields of another visual" do
      config = %{
        "page_size" => 36,
        "pinned_camera_ids" => @pins,
        "show_offline" => false,
        "tour_interval_seconds" => 45
      }

      panel = %{
        dataset_key: "wall",
        title: "Gates",
        srql_query: "in:cameras",
        visual_type: :camera_grid,
        data_binding: %{},
        display_config: %{},
        visual_config: config,
        layout: %{}
      }

      params = PanelParams.from_panel(panel)
      assert PanelParams.attrs(params).visual_config == config

      hidden = %{"label_field" => "display_name", "table_columns" => "vendor", "caption" => "Cameras"}
      attrs = params |> Map.merge(hidden) |> Map.put("camera_tour_seconds", "") |> PanelParams.attrs()
      assert attrs.data_binding == %{"dataset" => "wall"}
      assert attrs.display_config == %{}
      refute Map.has_key?(attrs.visual_config, "tour_interval_seconds")
    end

    test "passes on a number it cannot read, so saving refuses it" do
      attrs =
        PanelParams.attrs(
          Map.merge(PanelParams.default(), %{"visual_type" => "camera_grid", "camera_tour_seconds" => "2m"})
        )

      assert {:error, "tour_interval_seconds" <> _} = CameraGrid.validate("in:cameras", attrs.visual_config)
    end

    test "stores no refresh interval, even one entered before switching to it that could not be saved" do
      camera_grid = fn seconds ->
        PanelParams.default()
        |> Map.merge(%{"visual_type" => "camera_grid", "refresh_interval_seconds" => seconds})
        |> PanelParams.attrs()
        |> Map.fetch!(:refresh_interval_seconds)
      end

      assert Enum.map(["30", "3", "soon"], camera_grid) == [0, 0, 0]
    end

    test "opens and duplicates without a stored refresh interval" do
      panel = %{
        dataset_key: "wall",
        title: "Gates",
        srql_query: "in:cameras",
        builder_state: %{},
        visual_type: :camera_grid,
        data_binding: %{},
        display_config: %{},
        visual_config: %{},
        field_metadata: %{},
        layout: %{},
        metadata: %{},
        refresh_interval_seconds: 30
      }

      assert PanelParams.from_panel(panel)["refresh_interval_seconds"] == "0"
      assert PanelParams.duplicate_attrs(panel, %{id: "dashboard", panels: [panel]}).refresh_interval_seconds == 0
    end
  end
end
