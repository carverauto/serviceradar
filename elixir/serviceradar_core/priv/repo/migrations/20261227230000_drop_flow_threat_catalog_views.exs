defmodule ServiceRadar.Repo.Migrations.DropFlowThreatCatalogViews do
  @moduledoc """
  Retires the StarRocks 4.1 `_catalog` views and `latitude`/`longitude` reader
  grant now that StarRocks 4.2+ runs `near*`, `threat_source`, and
  `threat_indicator` through `cnpg_platform.native_query(...)`.

  Re-asserts the direct column-scoped grants that `native_query` needs on
  `platform.ip_geo_enrichment_cache` (`location`), `platform.ip_threat_intel_cache`
  (`sources`), and `platform.threat_intel_indicators` (`indicator`,
  `expires_at`), revokes the unused `latitude`/`longitude` grant on the geo
  cache, and drops `platform.threat_intel_indicator_members_catalog` and
  `platform.ip_threat_intel_sources_catalog`.

  Startup-safe and idempotent: lock wait is bounded by `SET LOCAL lock_timeout`,
  grants and revokes are guarded on role and relation existence, and view drops
  use `IF EXISTS`.
  """

  use Ecto.Migration

  @role "serviceradar_starrocks_reader"
  @native_grants [
    {"ip_geo_enrichment_cache", "ip, expires_at, location"},
    {"ip_threat_intel_cache", "ip, matched, expires_at, sources, max_severity"},
    {"threat_intel_indicators", "indicator, expires_at"}
  ]
  @dropped_views [
    {"threat_intel_indicator_members_catalog",
     "ip, matched, expires_at, indicator, indicator_family, first_ip_hex, last_ip_hex, indicator_expires_at"},
    {"ip_threat_intel_sources_catalog", "ip, matched, expires_at, source"}
  ]

  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    for {table, columns} <- @native_grants do
      execute("""
      DO $$
      BEGIN
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{@role}')
           AND EXISTS (
             SELECT 1 FROM information_schema.tables
             WHERE table_schema = 'platform' AND table_name = '#{table}'
           ) THEN
          GRANT SELECT (#{columns}) ON platform.#{table} TO #{@role};
        END IF;
      END $$;
      """)
    end

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{@role}')
         AND EXISTS (
           SELECT 1 FROM information_schema.tables
           WHERE table_schema = 'platform' AND table_name = 'ip_geo_enrichment_cache'
         ) THEN
        REVOKE SELECT (latitude, longitude) ON platform.ip_geo_enrichment_cache FROM #{@role};
      END IF;
    END $$;
    """)

    for {view, columns} <- @dropped_views do
      execute("""
      DO $$
      BEGIN
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{@role}')
           AND to_regclass('platform.#{view}') IS NOT NULL THEN
          REVOKE SELECT (#{columns}) ON platform.#{view} FROM #{@role};
        END IF;
      END $$;
      """)

      execute("DROP VIEW IF EXISTS platform.#{view}")
    end
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")

    execute("""
    CREATE OR REPLACE VIEW platform.ip_threat_intel_sources_catalog AS
    SELECT c.ip, c.matched, c.expires_at, s.source
    FROM platform.ip_threat_intel_cache c
    CROSS JOIN LATERAL unnest(c.sources) AS s(source)
    WHERE c.matched AND c.expires_at > (now() AT TIME ZONE 'utc')
    """)

    execute("""
    CREATE OR REPLACE VIEW platform.threat_intel_indicator_members_catalog AS
    SELECT c.ip, c.matched, c.expires_at,
           i.indicator::text AS indicator,
           family(i.indicator) AS indicator_family,
           substring(encode(inet_send(network(i.indicator)::inet), 'hex') from 9) AS first_ip_hex,
           substring(encode(inet_send(broadcast(i.indicator)), 'hex') from 9) AS last_ip_hex,
           i.expires_at AS indicator_expires_at
    FROM platform.ip_threat_intel_cache c
    JOIN platform.threat_intel_indicators i ON c.ip::inet <<= i.indicator
    WHERE c.matched AND c.expires_at > (now() AT TIME ZONE 'utc')
      AND (i.expires_at IS NULL OR i.expires_at > (now() AT TIME ZONE 'utc'))
    """)

    for {relation, columns} <-
          [
            {"ip_threat_intel_sources_catalog", "ip, matched, expires_at, source"},
            {"threat_intel_indicator_members_catalog",
             "ip, matched, expires_at, indicator, indicator_family, first_ip_hex, last_ip_hex, indicator_expires_at"},
            {"ip_geo_enrichment_cache", "latitude, longitude"}
          ] do
      execute("""
      DO $$
      BEGIN
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{@role}') THEN
          GRANT SELECT (#{columns}) ON platform.#{relation} TO #{@role};
        END IF;
      END $$;
      """)
    end
  end
end
