defmodule ServiceRadarWebNG.Dashboards.Authored.PanelConfigTest do
  @moduledoc """
  The panel shape rules every write path shares: the editor turns each layout
  coordinate into text and each `*_field` binding entry into a field name, so a
  map or a number there makes the panel uneditable.
  """
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Authored.PanelConfig
  alias ServiceRadarWebNG.Dashboards.Definition

  @moduletag :db_free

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

  test "panel creation refuses a non-integer layout coordinate and a numeric binding field" do
    base = %{dashboard_id: Ecto.UUID.generate(), title: "Panel", srql_query: "in:devices", visual_type: :table}

    assert {:error, {:non_integer_layout, "layout.x", %{}}} =
             Dashboards.create_authored_panel(nil, Map.put(base, :layout, %{"x" => %{}}))

    assert {:error, {:invalid_field_reference, "data_binding.value_field", 7}} =
             Dashboards.create_authored_panel(nil, Map.put(base, :data_binding, %{"value_field" => 7}))
  end

  test "catalog import refuses a non-integer layout coordinate but keeps a partial layout" do
    panel = fn layout ->
      %{"title" => "Panel", "srql_query" => "in:devices", "visual_type" => "table", "layout" => layout}
    end

    definition = fn layout ->
      %{"version" => 1, "slug" => "example", "title" => "Example", "panels" => [panel.(layout)]}
    end

    assert {:error, message} = Definition.validate(definition.(%{"x" => %{}}), "c.json", catalog: true)
    assert message =~ ~s(c.json panel 0: layout is malformed)

    assert {:ok, %{panels: [%{layout: %{"w" => 6}}]}} =
             Definition.validate(definition.(%{"w" => 6}), "c.json", catalog: true)
  end
end
