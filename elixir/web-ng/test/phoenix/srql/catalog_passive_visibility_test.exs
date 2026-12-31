defmodule ServiceRadarWebNGWeb.SRQL.CatalogPassiveVisibilityTest do
  @moduledoc """
  DB-free contract tests for passive visibility filter fields, static
  completions, and stats grouping dimensions on `in:devices`.
  """
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.SRQL.Native
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @moduletag :db_free

  test "devices catalog registers passive visibility filter fields, stats fields, and static completions" do
    devices = Catalog.entity("devices")

    for field <- ~w(dpi_protocol ja4 ja4s hassh passive_os classification_source unclassified) do
      assert field in devices.filter_fields, "expected #{field} in devices.filter_fields"
    end

    assert "unclassified" in devices.boolean_fields
    assert devices.known_values["unclassified"] == ["true", "false"]
    assert "gnmi.candidate" in devices.known_values["dpi_protocol"]
    assert "modbus_tcp" in devices.known_values["dpi_protocol"]
    assert "tls" in devices.known_values["dpi_protocol"]
    assert "passive" in devices.known_values["classification_source"]

    for stat_field <- ~w(classification_source passive_os_family ja4 hassh confidence_tier) do
      assert stat_field in devices.stats_fields, "expected #{stat_field} in devices.stats_fields"
    end
  end

  test "Rust translator accepts passive visibility filters and grouped stats queries" do
    query =
      "in:devices dpi_protocol:(modbus_tcp,gnmi.candidate) ja4:% hassh:% passive_os:Linux classification_source:passive unclassified:false limit:10"

    assert {:ok, json} = Native.translate(query, nil, nil, nil, nil)
    decoded = Jason.decode!(json)
    assert decoded["sql"] =~ "jsonb_exists_any"
    assert decoded["sql"] =~ "NOT (COALESCE(type_id, 0) = 0"

    stats_query =
      ~s{in:devices stats:"count() as count by confidence_tier" limit:10}

    assert {:ok, stats_json} = Native.translate(stats_query, nil, nil, nil, nil)
    assert Jason.decode!(stats_json)["sql"] =~ "confidence_tier"
  end
end
