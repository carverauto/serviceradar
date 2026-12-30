defmodule ServiceRadar.Repo.Migrations.AddOcsfDevicesDefaultListOrderIndex do
  @moduledoc """
  Adds a concurrent composite partial B-tree index on `platform.ocsf_devices`
  matching the exact default `in:devices` ordering emitted by
  `rust/srql/src/query/devices/order.rs`:

    ORDER BY
      CASE availability_state WHEN 'available' THEN 0 WHEN 'unavailable' THEN 1 ELSE 2 END ASC,
      <primary_ip_inet_expr> ASC,
      uid ASC
    WHERE deleted_at IS NULL AND COALESCE(is_active, true) = true AND source_retired_at IS NULL

  Without this index, PostgreSQL scans all live device rows and performs a
  parallel Top-N sort on every default `/devices` load. With all three sort keys
  and the exact partial predicate present, `LIMIT 20` is satisfied directly from
  the leading index tuples with zero sort.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @index_name "ocsf_devices_default_list_order_live_idx"
  @live_predicate "deleted_at IS NULL AND COALESCE(is_active, true) = true AND source_retired_at IS NULL"
  @availability_rank_expr "CASE availability_state WHEN 'available' THEN 0 WHEN 'unavailable' THEN 1 ELSE 2 END"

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

  def up do
    create_sql = """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index_name}
    ON platform.ocsf_devices (
      (#{@availability_rank_expr}) ASC,
      (#{@safe_ip_expr}) ASC,
      uid ASC
    )
    WHERE #{@live_predicate}
    """

    case index_state(@index_name) do
      :valid ->
        :ok

      :invalid ->
        execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@index_name}")
        execute(create_sql)

      :missing ->
        execute(create_sql)
    end
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@index_name}")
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
      [[true]] -> :valid
      [[false]] -> :invalid
      [] -> :missing
    end
  end
end
