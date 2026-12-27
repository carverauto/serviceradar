defmodule ServiceRadar.Repo.Migrations.WidenBgpRoutingInfoArraysToBigint do
  @moduledoc """
  Widens `platform.bgp_routing_info.as_path` and `bgp_communities` from
  `integer[]` to `bigint[]` so 4-byte ASNs and unsigned 32-bit BGP community
  values above `2_147_483_647` can be stored without overflowing signed 32-bit
  PostgreSQL integers.
  """

  use Ecto.Migration

  def up do
    execute("DROP INDEX IF EXISTS platform.idx_bgp_routing_dedup")
    execute("DROP INDEX IF EXISTS platform.idx_bgp_routing_communities")

    execute("""
    ALTER TABLE platform.bgp_routing_info
      ALTER COLUMN as_path TYPE bigint[] USING as_path::bigint[],
      ALTER COLUMN bgp_communities TYPE bigint[] USING bgp_communities::bigint[]
    """)

    execute("""
    CREATE INDEX idx_bgp_routing_communities
    ON platform.bgp_routing_info USING gin (bgp_communities)
    """)

    execute("""
    CREATE UNIQUE INDEX idx_bgp_routing_dedup
    ON platform.bgp_routing_info USING btree (
      "timestamp",
      source_protocol,
      as_path,
      COALESCE(bgp_communities, ARRAY[]::bigint[]),
      COALESCE((src_ip)::text, ''::text),
      COALESCE((dst_ip)::text, ''::text)
    )
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS platform.idx_bgp_routing_dedup")
    execute("DROP INDEX IF EXISTS platform.idx_bgp_routing_communities")

    execute("""
    ALTER TABLE platform.bgp_routing_info
      ALTER COLUMN as_path TYPE integer[] USING as_path::integer[],
      ALTER COLUMN bgp_communities TYPE integer[] USING bgp_communities::integer[]
    """)

    execute("""
    CREATE INDEX idx_bgp_routing_communities
    ON platform.bgp_routing_info USING gin (bgp_communities)
    """)

    execute("""
    CREATE UNIQUE INDEX idx_bgp_routing_dedup
    ON platform.bgp_routing_info USING btree (
      "timestamp",
      source_protocol,
      as_path,
      COALESCE(bgp_communities, ARRAY[]::integer[]),
      COALESCE((src_ip)::text, ''::text),
      COALESCE((dst_ip)::text, ''::text)
    )
    """)
  end
end
