defmodule ServiceRadarWebNGWeb.SRQL.NcmCatalogTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @moduletag :db_free

  @ncm_aliases %{
    "network_config_revisions" => "network_config_revisions",
    "config_revisions" => "network_config_revisions",
    "ncm_revisions" => "network_config_revisions",
    "network_config_stanzas" => "network_config_stanzas",
    "config_stanzas" => "network_config_stanzas",
    "ncm_stanzas" => "network_config_stanzas",
    "network_config_compliance" => "network_config_compliance",
    "config_compliance" => "network_config_compliance",
    "ncm_compliance" => "network_config_compliance",
    "ncm_executions" => "ncm_executions",
    "ncm_execution" => "ncm_executions",
    "config_executions" => "ncm_executions"
  }

  test "every NCM SRQL entity and alias maps in Catalog and EntityAccess" do
    aliases = Catalog.entity_aliases()

    for {name, canonical} <- @ncm_aliases do
      if name != canonical do
        assert Map.get(aliases, name) == canonical,
               "expected #{name} alias to map to #{canonical}"
      end

      entry = Catalog.entity(name)
      assert entry.id == canonical
      assert entry.default_sort_field == ""
      assert EntityAccess.permission_for_entity(name) == {:ok, "ncm.configs.view"}
    end
  end
end
