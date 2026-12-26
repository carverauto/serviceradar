defmodule ServiceRadar.Repo.Migrations.AddDeviceScaleNetworkAndAvailabilityIndexes do
  @moduledoc """
  Adds partial scale indexes on `platform.ocsf_devices` for 50k-device queries:

  - Standalone `availability_changed_at DESC NULLS LAST, uid ASC` sort and range filters
  - 5-minute UTC `availability_changed_at` bucket grouping (`date_bin`)
  - Network `/24` IPv4 and `/64` IPv6 grouping (`COALESCE(..., 'Unknown')`)
  - GiST `inet_ops` index over the primary `inet` expression for CIDR/range filters

  All expressions use pure built-in `IMMUTABLE` PostgreSQL SQL primitives (no `STABLE`
  `pg_input_is_valid`, no PL/pgSQL `EXCEPTION` blocks, and no `search_path`-sensitive
  custom functions) with `INCLUDE` columns so grouped queries can execute as `Index Only Scan`.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @availability_changed_index "ocsf_devices_availability_changed_at_live_idx"
  @availability_changed_5m_index "ocsf_devices_availability_changed_at_5m_live_idx"
  @network_bucket_index "ocsf_devices_network_bucket_live_idx"
  @primary_ip_gist_index "ocsf_devices_primary_ip_inet_gist_idx"

  @live_predicate "deleted_at IS NULL AND COALESCE(is_active, true) = true AND source_retired_at IS NULL"

  @trimmed_ip "NULLIF(btrim(split_part(ip, ',', 1)), '')"
  @ipv4_octet "0*(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"
  @ipv4_regex "\\A(" <>
                "#{@ipv4_octet}(\\.#{@ipv4_octet}){3}(/0*([0-9]|[12][0-9]|3[0-2]))?" <>
                "|#{@ipv4_octet}(\\.#{@ipv4_octet}){2}/0*([0-9]|[12][0-9]|3[01])" <>
                "|#{@ipv4_octet}\\.#{@ipv4_octet}/0*([0-9]|1[0-9]|2[0-3])" <>
                "|#{@ipv4_octet}/0*([0-9]|1[0-5])" <>
                ")\\Z"
  @embedded_ipv4_octet "(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9][0-9]|[0-9])"
  @embedded_ipv4_addr "#{@embedded_ipv4_octet}(\\.#{@embedded_ipv4_octet}){3}"
  @h "[0-9a-fA-F]{1,4}"
  @ipv6_regex "\\A((" <>
                "(#{@h}:){7}#{@h}" <>
                "|(#{@h}:){1,7}:" <>
                "|(#{@h}:){1,6}:#{@h}" <>
                "|(#{@h}:){1,5}(:#{@h}){1,2}" <>
                "|(#{@h}:){1,4}(:#{@h}){1,3}" <>
                "|(#{@h}:){1,3}(:#{@h}){1,4}" <>
                "|(#{@h}:){1,2}(:#{@h}){1,5}" <>
                "|#{@h}:((:#{@h}){1,6})" <>
                "|:((:#{@h}){1,7}|:)" <>
                "|(#{@h}:){6}#{@embedded_ipv4_addr}" <>
                "|:(:(#{@h}:){0,5}#{@embedded_ipv4_addr})" <>
                "|(#{@h}:){1}:(#{@h}:){0,4}#{@embedded_ipv4_addr}" <>
                "|(#{@h}:){2}:(#{@h}:){0,3}#{@embedded_ipv4_addr}" <>
                "|(#{@h}:){3}:(#{@h}:){0,2}#{@embedded_ipv4_addr}" <>
                "|(#{@h}:){4}:(#{@h}:)?#{@embedded_ipv4_addr}" <>
                "|(#{@h}:){5}:#{@embedded_ipv4_addr}" <>
                "))(/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8]))?\\Z"

  @safe_ip_expr "(CASE WHEN #{@trimmed_ip} ~ '#{@ipv4_regex}' THEN #{@trimmed_ip}::inet WHEN #{@trimmed_ip} ~ '#{@ipv6_regex}' THEN #{@trimmed_ip}::inet ELSE NULL END)"

  @network_bucket_expr "COALESCE(CASE WHEN #{@safe_ip_expr} IS NULL THEN NULL WHEN family(#{@safe_ip_expr}) = 4 THEN text(network(set_masklen(#{@safe_ip_expr}, 24))) WHEN family(#{@safe_ip_expr}) = 6 THEN text(network(set_masklen(#{@safe_ip_expr}, 64))) ELSE NULL END, 'Unknown')"

  @availability_5m_expr "date_bin('5 minutes'::interval, availability_changed_at AT TIME ZONE 'UTC', '1970-01-01 00:00:00+00'::timestamptz)"

  def up do
    Enum.each(index_definitions(), fn {name, create} ->
      case index_state(name) do
        :valid ->
          :ok

        :invalid ->
          execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{name}")
          execute(create)

        :missing ->
          execute(create)
      end
    end)
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@primary_ip_gist_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@network_bucket_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@availability_changed_5m_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@availability_changed_index}")
  end

  defp index_definitions do
    [
      {@availability_changed_index,
       """
       CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@availability_changed_index}
       ON platform.ocsf_devices (availability_changed_at DESC NULLS LAST, uid ASC)
       WHERE #{@live_predicate}
       """},
      {@availability_changed_5m_index,
       """
       CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@availability_changed_5m_index}
       ON platform.ocsf_devices ((#{@availability_5m_expr}))
       INCLUDE (availability_changed_at)
       WHERE #{@live_predicate}
       """},
      {@network_bucket_index,
       """
       CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@network_bucket_index}
       ON platform.ocsf_devices ((#{@network_bucket_expr}))
       INCLUDE (ip)
       WHERE #{@live_predicate}
       """},
      {@primary_ip_gist_index,
       """
       CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@primary_ip_gist_index}
       ON platform.ocsf_devices USING gist ((#{@safe_ip_expr}) inet_ops)
       WHERE #{@live_predicate}
       """}
    ]
  end

  defp index_state(name) do
    %{rows: rows} =
      repo().query!(
        """
        SELECT COALESCE(i.indisvalid AND i.indisready AND i.indislive, false)
        FROM pg_class AS c
        JOIN pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_index AS i ON i.indexrelid = c.oid
        WHERE n.nspname = 'platform' AND c.relname = $1
        """,
        [name]
      )

    case rows do
      [] -> :missing
      [[true]] -> :valid
      [[false]] -> :invalid
    end
  end
end
