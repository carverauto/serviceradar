defmodule ServiceRadarWebNGWeb.SRQL.NcmCatalogTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @moduletag :db_free

  @canonical_entities [
    "network_config_revisions",
    "network_config_stanzas",
    "network_config_compliance",
    "ncm_executions"
  ]

  @removed_aliases [
    "config_revisions",
    "ncm_revisions",
    "config_stanzas",
    "ncm_stanzas",
    "config_compliance",
    "ncm_compliance",
    "ncm_execution",
    "config_executions"
  ]

  test "canonical NCM SRQL entities map in Catalog and EntityAccess and removed aliases are absent" do
    aliases = Catalog.entity_aliases()

    for entity <- @canonical_entities do
      entry = Catalog.entity(entity)
      assert entry.id == entity
      assert entry.default_sort_field == ""
      refute "device_id" in entry.filter_fields
      assert EntityAccess.permission_for_entity(entity) == {:ok, "ncm.configs.view"}
    end

    refute "status" in Catalog.entity("ncm_executions").filter_fields

    for removed <- @removed_aliases do
      refute Map.has_key?(aliases, removed), "expected removed alias #{removed} to be absent"
      assert EntityAccess.permission_for_entity(removed) == :unknown
    end

    revisions = Catalog.entity("network_config_revisions")
    assert "secrets_masked" in revisions.filter_fields
    assert "external_revision_id" in revisions.filter_fields
    assert "secrets_masked" in revisions.boolean_fields
  end
end
