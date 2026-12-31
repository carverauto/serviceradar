defmodule ServiceRadarWebNG.SRQL.CatalogOpticalHardwareTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @moduletag :db_free

  @entity_alias_pairs [
    {"transceivers", ~w(transceiver optical_transceivers)},
    {"device_sensors", ~w(device_sensor hardware_sensors sensors)},
    {"device_hardware_entities", ~w(device_hardware_entity hardware_entities fru_inventory)},
    {"device_hardware_resources", ~w(device_hardware_resource hardware_resources tcam_resources)}
  ]

  test "every new optical/hardware entity and alias is registered in Catalog and EntityAccess" do
    aliases = Catalog.entity_aliases()

    for {canonical, alias_list} <- @entity_alias_pairs do
      entry = Catalog.entity(canonical)
      assert entry.id == canonical
      assert EntityAccess.permission_for_entity(canonical) == {:ok, "devices.view"}

      for alias_name <- alias_list do
        assert Map.get(aliases, alias_name) == canonical
        assert EntityAccess.permission_for_entity(alias_name) == {:ok, "devices.view"}
      end
    end
  end

  test "transceivers catalog entry exposes directional margin fields and mutually exclusive health states" do
    entry = Catalog.entity("transceivers")
    assert "rx_margin_db" in entry.filter_fields
    assert "tx_margin_db" in entry.filter_fields
    assert "rx_low_margin" in entry.boolean_fields
    assert "rx_high_margin" in entry.boolean_fields
    assert "tx_low_margin" in entry.boolean_fields
    assert "tx_high_margin" in entry.boolean_fields
    assert entry.known_values["health"] == ["ok", "warning", "alert", "no_readings"]
  end
end
