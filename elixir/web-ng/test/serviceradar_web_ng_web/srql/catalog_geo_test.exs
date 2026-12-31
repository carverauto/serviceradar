defmodule ServiceRadarWebNGWeb.SRQL.CatalogGeoTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @moduletag :db_free

  @geo_fields ~w(
    location
    latitude
    longitude
    site_code
    site_name
    location_source
    location_pinned
    has_location
    near
  )

  test "devices catalog advertises geographic fields, pin status, and near filter" do
    devices = Catalog.entity("devices")

    for field <- @geo_fields do
      assert field in devices.filter_fields, "expected #{field} in devices.filter_fields"
    end

    assert "location_pinned" in devices.boolean_fields
    assert "has_location" in devices.boolean_fields
    assert "latitude" in devices.numeric_fields
    assert "longitude" in devices.numeric_fields
    assert "near" in devices.exact_fields

    assert devices.known_values["location_source"] == [
             "manual",
             "netbox",
             "armis",
             "starlink",
             "snmp"
           ]

    assert devices.known_values["location_pinned"] == ["true", "false"]
    assert devices.known_values["has_location"] == ["true", "false"]

    assert Catalog.filter_ops(devices, "near") == ["equals", "not_equals"]
    assert Catalog.filter_ops(devices, "location_pinned") == ["equals", "not_equals"]
    assert Catalog.filter_ops(devices, "has_location") == ["equals", "not_equals"]
    assert Catalog.filter_ops(devices, "latitude") == ["equals", "not_equals", "gt", "gte", "lt", "lte"]
    assert Catalog.filter_ops(devices, "longitude") == ["equals", "not_equals", "gt", "gte", "lt", "lte"]
  end
end
