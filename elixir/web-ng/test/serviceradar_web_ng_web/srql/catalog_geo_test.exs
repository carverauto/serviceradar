defmodule ServiceRadarWebNGWeb.SRQL.CatalogGeoTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @moduletag :db_free

  @executable_geo_filters ~w(
    site_code
    site_name
    location_source
    location_pinned
    has_location
    near
  )

  @projected_geo_fields ~w(
    location
    latitude
    longitude
    site_code
    site_name
    location_source
    location_pinned
    has_location
  )

  test "devices catalog exposes only executable geo filters while advertising all projected geo result fields" do
    devices = Catalog.entity("devices")

    for field <- @executable_geo_filters do
      assert field in devices.filter_fields, "expected #{field} in devices.filter_fields"
    end

    for unsupported_filter <- ~w(location latitude longitude) do
      refute unsupported_filter in devices.filter_fields,
             "unexpected non-filterable field #{unsupported_filter} in devices.filter_fields"

      refute unsupported_filter in Map.get(devices, :numeric_fields, []),
             "unexpected numeric filter #{unsupported_filter} in devices.numeric_fields"
    end

    structured_devices = Catalog.structured()["entities"]["devices"]

    for projected <- @projected_geo_fields do
      assert projected in structured_devices["result_fields"],
             "expected #{projected} in devices structured result_fields"
    end

    assert "location_pinned" in devices.boolean_fields
    assert "has_location" in devices.boolean_fields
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
  end
end
