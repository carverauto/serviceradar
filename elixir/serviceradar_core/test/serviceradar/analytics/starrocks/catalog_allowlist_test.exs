defmodule ServiceRadar.Analytics.StarRocks.CatalogAllowlistTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.Catalog
  alias ServiceRadar.Analytics.StarRocks.CatalogAllowlist
  alias ServiceRadar.Analytics.StarRocks.Env

  @moduletag :db_free

  test "catalog stays off and names the CNPG platform catalog" do
    assert CatalogAllowlist.catalog_name() == "cnpg_platform"
    assert CatalogAllowlist.schema_name() == "platform"
    refute CatalogAllowlist.enabled?()
  end

  test "allowlist is enrichment current-state only" do
    refute "prefix_tags" in CatalogAllowlist.allowed_tables()
    assert "ocsf_devices" in CatalogAllowlist.allowed_tables()

    assert {:ok, "cnpg_platform.platform.device_alias_states"} =
             CatalogAllowlist.qualify("device_alias_states")

    assert {:ok, "cnpg_platform.platform.netflow_exporter_cache"} =
             CatalogAllowlist.qualify("netflow_exporter_cache")

    # Country is resolved at query time on both backends, never stored on the
    # flow row, so the GeoIP cache is a join target.
    assert {:ok, "cnpg_platform.platform.ip_geo_enrichment_cache"} =
             CatalogAllowlist.qualify("ip_geo_enrichment_cache")

    # A log row carries no device uid, so `device_id:` on logs resolves it
    # through the same inventory relations CNPG reads.
    for table <-
          ~w(device_identifiers discovered_interfaces device_interface_addresses_catalog device_inventory_aliases_catalog) do
      assert CatalogAllowlist.allowed?(table)
      assert {:ok, "cnpg_platform.platform.#{table}"} == CatalogAllowlist.qualify(table)
    end

    # Attributed flows read persisted pid/comm off the observation row, so the
    # compiler never joins current-state attribution and the reader is granted
    # nothing on it. Allowlisting it would let a re-enable reach the Frontend
    # and fail there with permission denied instead of failing here.
    for table <- ~w(flow_process_attribution_current prefix_tags_catalog) do
      refute CatalogAllowlist.allowed?(table)
      assert {:error, :not_allowlisted} == CatalogAllowlist.qualify(table)
    end
  end

  # Flow proximity and threat array/indicator filters run inside
  # TABLE(cnpg_platform.native_query(...)) on StarRocks 4.2+; the retired 4.1
  # flattened views are no longer allowlisted.
  test "native_query validates embedded PostgreSQL SELECTs and retires the 4.1 threat views" do
    native = fn inner ->
      encoded = inner |> String.replace("\\", "\\\\") |> String.replace("'", "''")
      "SELECT ip FROM TABLE(cnpg_platform.native_query('#{encoded}'))"
    end

    for table <- ~w(ip_threat_intel_sources_catalog threat_intel_indicator_members_catalog) do
      refute CatalogAllowlist.allowed?(table)

      assert {:error, {:not_allowlisted, ^table}} =
               CatalogAllowlist.assert_sql_allowlisted(
                 "SELECT c.ip FROM cnpg_platform.platform.#{table} c WHERE c.matched"
               )
    end

    assert CatalogAllowlist.native_query?(
             native.("SELECT g.ip FROM platform.ip_geo_enrichment_cache g")
           )

    refute CatalogAllowlist.native_query?(
             "SELECT id FROM serviceradar.ocsf_network_activity WHERE flow_source = 'cnpg_platform.native_query('"
           )

    for inner <- [
          "SELECT g.ip FROM platform.ip_geo_enrichment_cache g WHERE g.location IS NOT NULL",
          "SELECT c.ip FROM platform.ip_threat_intel_cache c WHERE c.sources && ARRAY['O''Reilly\\feed']::text[]",
          "SELECT c.ip FROM platform.ip_threat_intel_cache c JOIN platform.threat_intel_indicators i ON c.ip::inet <<= i.indicator WHERE i.indicator = '198.51.100.0/24'::text::cidr",
          "SELECT c.ip FROM platform.ip_threat_intel_cache c WHERE c.sources && ARRAY['FROM platform.users; --']::text[]"
        ] do
      assert :ok == CatalogAllowlist.assert_sql_allowlisted(native.(inner)), inner
    end

    assert {:error, {:not_allowlisted, "users"}} =
             CatalogAllowlist.assert_sql_allowlisted(
               native.(
                 "SELECT c.ip FROM platform.ip_threat_intel_cache c JOIN platform.users u ON true"
               )
             )

    assert {:error, {:not_allowlisted, "ip_geo_enrichment_cache"}} =
             CatalogAllowlist.assert_sql_allowlisted(
               native.("SELECT ip FROM ip_geo_enrichment_cache")
             )

    for inner <- [
          "DELETE FROM platform.ip_geo_enrichment_cache RETURNING ip",
          "SELECT ip FROM platform.ip_geo_enrichment_cache; SELECT 1",
          "SELECT ip FROM platform.ip_geo_enrichment_cache -- comment",
          "SELECT ip FROM platform.ip_geo_enrichment_cache /* comment */",
          "SELECT ip INTO copied FROM platform.ip_geo_enrichment_cache",
          ~s(SELECT ip FROM "platform"."users"),
          "SELECT ip FROM platform.ip_geo_enrichment_cache g, platform.users u",
          "SELECT ip FROM (SELECT ip FROM platform.users) s",
          "SELECT $$x$$ FROM platform.ip_geo_enrichment_cache",
          "SELECT ip FROM platform.ip_geo_enrichment_cache WHERE ip = E'192.0.2.1'",
          "WITH x AS (SELECT 1) SELECT ip FROM platform.ip_geo_enrichment_cache"
        ] do
      assert {:error, :invalid_starrocks_native_query} =
               CatalogAllowlist.assert_sql_allowlisted(native.(inner)),
             inner
    end

    assert {:error, :invalid_starrocks_native_query} =
             CatalogAllowlist.assert_sql_allowlisted(
               "SELECT ip FROM TABLE(cnpg_platform.native_query(other_query))"
             )

    assert {:error, :invalid_starrocks_native_query} =
             CatalogAllowlist.assert_sql_allowlisted(
               "SELECT ip FROM TABLE(cnpg_platform.native_query('SELECT ip FROM platform.ip_geo_enrichment_cache\\n'))"
             )
  end

  test "exposure joins use narrow views and reject source dictionaries and assessments" do
    for table <- ~w(exposure_device_catalog exposure_device_tags_catalog) do
      assert {:ok, "cnpg_platform.platform.#{table}"} == CatalogAllowlist.qualify(table)

      assert :ok ==
               CatalogAllowlist.assert_sql_allowlisted(
                 "SELECT * FROM cnpg_platform.platform.#{table}"
               )
    end

    for table <-
          ~w(endpoint_vulnerability_assessments endpoint_inventory_packages endpoint_packages device_fleet_ordinals ocsf_agents alerts) do
      assert {:error, :not_allowlisted} == CatalogAllowlist.qualify(table)

      assert {:error, {:not_allowlisted, ^table}} =
               CatalogAllowlist.assert_sql_allowlisted(
                 "SELECT * FROM cnpg_platform.platform.#{table}"
               )
    end
  end

  test "secrets, jobs, and telemetry hypertables are not join targets" do
    for table <-
          ~w(network_credential_secrets network_credential_rules users oban_jobs logs ocsf_events ocsf_network_activity timeseries_metrics alerts) do
      refute CatalogAllowlist.allowed?(table)
      assert {:error, :not_allowlisted} == CatalogAllowlist.qualify(table)
    end
  end

  test "compiled catalog SQL is refused while the Helm flag is off" do
    sql =
      "SELECT f.id FROM serviceradar.ocsf_network_activity AS f " <>
        "LEFT JOIN cnpg_platform.platform.ocsf_devices AS dev " <>
        "ON dev.uid = f.device_uid"

    assert {:error, {:starrocks_catalog_disabled, "cnpg_platform"}} =
             CatalogAllowlist.assert_sql_executable(sql)
  end

  test "the log device lookup is executable once the catalog is on" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])

    try do
      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :catalog_enabled, true)
      )

      sql =
        "SELECT * FROM serviceradar.logs WHERE source_ip IN (" <>
          "SELECT di.identifier_value FROM cnpg_platform.platform.device_identifiers di " <>
          "WHERE di.device_id = 'sr:device-0001') OR source_ip IN (" <>
          "SELECT di_if.device_ip FROM cnpg_platform.platform.discovered_interfaces di_if " <>
          "WHERE di_if.device_id = 'sr:device-0001') OR source_ip IN (" <>
          "SELECT ia.ip FROM cnpg_platform.platform.device_interface_addresses_catalog ia " <>
          "WHERE ia.device_id = 'sr:device-0001')"

      assert :ok == CatalogAllowlist.assert_sql_executable(sql)
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  test "SQL naming a forbidden CNPG table is rejected even if the catalog is on" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])

    try do
      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :catalog_enabled, true)
      )

      sql =
        "SELECT 1 FROM cnpg_platform.platform.network_credential_secrets"

      assert {:error, {:not_allowlisted, "network_credential_secrets"}} =
               CatalogAllowlist.assert_sql_executable(sql)
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end

  test "CREATE CATALOG SQL uses a file driver and omits password by default" do
    sql = Catalog.create_sql()
    assert sql =~ "CREATE EXTERNAL CATALOG IF NOT EXISTS cnpg_platform"
    assert sql =~ ~s("type" = "jdbc")
    assert sql =~ ~s("driver_url" = "file:///opt/starrocks/jdbc/postgresql.jar")
    refute sql =~ "password"
    refute sql =~ "repo1.maven.org"
    refute sql =~ "network_credential_secrets"
  end

  test "env config stays off until enabled" do
    keys = [
      "SERVICERADAR_STARROCKS_ENABLED",
      "SERVICERADAR_STARROCKS_CATALOG_ENABLED",
      "SERVICERADAR_STARROCKS_FE_HTTP"
    ]

    previous = Map.new(keys, fn key -> {key, System.get_env(key)} end)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    Enum.each(keys, &System.delete_env/1)
    cfg = Env.config()
    refute cfg[:enabled]
    refute cfg[:catalog_enabled]
    assert cfg[:fe_http] == "http://127.0.0.1:8030"

    System.put_env("SERVICERADAR_STARROCKS_ENABLED", "true")
    cfg = Env.config()
    assert cfg[:enabled]

    System.put_env("SERVICERADAR_STARROCKS_CATALOG_ENABLED", "true")
    System.put_env("SERVICERADAR_STARROCKS_FE_HTTP", "http://lab-fe-service.starrocks.svc:8030")
    cfg = Env.config()
    assert cfg[:catalog_enabled]
    assert cfg[:fe_http] == "http://lab-fe-service.starrocks.svc:8030"
  end

  test "catalog_enabled application env does not default on" do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])

    try do
      Application.put_env(
        :serviceradar_core,
        StarRocks,
        Keyword.put(prev, :catalog_enabled, true)
      )

      assert CatalogAllowlist.enabled?()

      Application.put_env(:serviceradar_core, StarRocks, Keyword.delete(prev, :catalog_enabled))
      refute CatalogAllowlist.enabled?()
    after
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end
  end
end
