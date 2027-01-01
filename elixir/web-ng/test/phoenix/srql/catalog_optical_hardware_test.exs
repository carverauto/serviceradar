defmodule ServiceRadarWebNG.SRQL.CatalogOpticalHardwareTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @moduletag :db_free

  @canonical_entities ~w(
    transceivers
    device_sensors
    device_hardware_entities
    device_hardware_resources
  )

  @removed_aliases ~w(
    transceiver
    optical_transceivers
    device_sensor
    hardware_sensors
    sensors
    device_hardware_entity
    hardware_entities
    fru_inventory
    device_hardware_resource
    hardware_resources
    tcam_resources
  )

  test "only the four canonical optical/hardware entities are registered in Catalog and EntityAccess" do
    aliases = Catalog.entity_aliases()

    for canonical <- @canonical_entities do
      entry = Catalog.entity(canonical)
      assert entry.id == canonical
      assert EntityAccess.permission_for_entity(canonical) == {:ok, "devices.view"}
    end

    for removed <- @removed_aliases do
      refute Map.has_key?(aliases, removed)
      assert EntityAccess.permission_for_entity(removed) == :unknown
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
