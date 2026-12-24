defmodule ServiceRadarWebNG.Dashboards.AuthoredPanelConfigTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards

  @moduletag :db_free

  test "panel creation refuses a non-integer layout coordinate and a numeric binding field" do
    base = %{dashboard_id: Ecto.UUID.generate(), title: "Panel", srql_query: "in:devices", visual_type: :table}

    assert {:error, {:non_integer_layout, "layout.x", %{}}} =
             Dashboards.create_authored_panel(nil, Map.put(base, :layout, %{"x" => %{}}))

    assert {:error, {:invalid_field_reference, "data_binding.value_field", 7}} =
             Dashboards.create_authored_panel(nil, Map.put(base, :data_binding, %{"value_field" => 7}))
  end
end
