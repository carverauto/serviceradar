defmodule ServiceRadar.Dashboards.PanelConfigTest do
  @moduledoc """
  The panel shape rules every write path shares: the editor turns each layout
  coordinate into text and each `*_field` binding entry into a field name, so a
  map or a number there makes the panel uneditable.
  """
  use ExUnit.Case, async: true

  alias ServiceRadar.Dashboards.Definition
  alias ServiceRadar.Dashboards.PanelConfig

  describe "validate_layout/1" do
    test "accepts integer, absent or null coordinates, including partial and off-grid layouts" do
      for layout <- [
            nil,
            %{},
            %{"w" => 6},
            %{"x" => 0, "y" => 0, "w" => 12, "h" => 8},
            %{"x" => 8, "y" => -2, "w" => 12, "h" => 0},
            %{"x" => nil},
            %{x: 1, y: 2}
          ] do
        assert PanelConfig.validate_layout(layout) == :ok, inspect(layout)
      end
    end

    test "refuses a coordinate that is not an integer, and a layout that is not a map" do
      for {layout, reason} <- [
            {%{"x" => %{}}, {:non_integer_layout, "layout.x", %{}}},
            {%{"y" => [1]}, {:non_integer_layout, "layout.y", [1]}},
            {%{"w" => "6"}, {:non_integer_layout, "layout.w", "6"}},
            {%{"h" => 2.5}, {:non_integer_layout, "layout.h", 2.5}},
            {%{w: true}, {:non_integer_layout, "layout.w", true}},
            {[1, 2], {:invalid_layout, [1, 2]}}
          ] do
        assert PanelConfig.validate_layout(layout) == {:error, reason}
      end
    end
  end

  describe "validate_data_binding/1" do
    test "accepts string, empty or null field references and keys that are not fields" do
      binding = %{
        "label_field" => "addr",
        "value_field" => "",
        "status_field" => nil,
        "dataset" => "panel_0a1b2c3d4e",
        "aggregate" => "count",
        "empty_value" => 0
      }

      assert PanelConfig.validate_data_binding(binding) == :ok
    end

    test "refuses a field reference that is not a string, for every *_field key" do
      for key <-
            ~w(value_field label_field numerator_field denominator_field row_field column_field time_field status_field),
          value <- [7, %{"x" => 1}, ["a"], false] do
        assert PanelConfig.validate_data_binding(%{key => value}) ==
                 {:error, {:invalid_field_reference, "data_binding.#{key}", value}}
      end
    end
  end

  describe "v1.1 binding and display config rules" do
    test "validate_data_binding/1 accepts valid series_fields and refuses malformed ones" do
      assert :ok =
               PanelConfig.validate_data_binding(%{
                 "series_fields" => [%{"field" => "a", "label" => "A"}, %{"field" => "b"}]
               })

      assert {:error, {:invalid_series_fields, []}} =
               PanelConfig.validate_data_binding(%{"series_fields" => []})

      assert {:error, {:invalid_series_field, _}} =
               PanelConfig.validate_data_binding(%{"series_fields" => [%{"label" => "No field"}]})
    end

    test "validate_display_config/2 validates thresholds, column metadata, and kpi_items" do
      fields = [%{name: "lcp_ms"}, %{name: "route"}]

      display = %{
        "thresholds" => %{"direction" => "lower_is_better", "warning" => 2500, "critical" => 4000},
        "kpi_items" => [
          %{
            "field" => "lcp_ms",
            "label" => "LCP",
            "unit" => "ms",
            "aggregate" => "avg",
            "thresholds" => %{"warning" => 2500, "critical" => 4000}
          }
        ],
        "table_columns" => [
          %{
            "field" => "lcp_ms",
            "label" => "LCP",
            "unit" => "ms",
            "thresholds" => [%{"value" => 2500, "tone" => "warning"}]
          }
        ]
      }

      assert :ok = PanelConfig.validate_display_config(display, fields)

      assert {:error, {:missing_kpi_item_field, "missing"}} =
               PanelConfig.validate_display_config(
                 %{"kpi_items" => [%{"field" => "missing"}]},
                 fields
               )

      assert {:error, {:invalid_threshold_direction, "sideways"}} =
               PanelConfig.validate_thresholds(%{
                 "direction" => "sideways",
                 "warning" => 1,
                 "critical" => 2
               })
    end
  end

  test "catalog import refuses a non-integer layout coordinate but keeps a partial layout" do
    panel = fn layout ->
      %{
        "title" => "Panel",
        "srql_query" => "in:devices",
        "visual_type" => "table",
        "layout" => layout
      }
    end

    definition = fn layout ->
      %{"version" => 1, "slug" => "example", "title" => "Example", "panels" => [panel.(layout)]}
    end

    assert {:error, message} =
             Definition.validate(definition.(%{"x" => %{}}), "c.json", catalog: true)

    assert message =~ ~s(c.json panel 0: layout is malformed)

    assert {:ok, %{panels: [%{layout: %{"w" => 6}}]}} =
             Definition.validate(definition.(%{"w" => 6}), "c.json", catalog: true)
  end
end
