defmodule ServiceRadar.Inventory.DeviceScaleIndexesDbTest do
  @moduledoc """
  Verifies the 50k-device scale indexes migration and PostgreSQL query planner
  index selection under `enable_seqscan = on` after `VACUUM ANALYZE`.

  Runs unboxed (`sandbox: :unboxed`) because `CREATE INDEX CONCURRENTLY`,
  `DROP INDEX CONCURRENTLY`, and `VACUUM ANALYZE` cannot execute inside a
  transaction block. Cleans up all committed synthetic device rows in `on_exit`
  while preserving the migration's indexes.
  """

  use ServiceRadar.DataCase, async: false

  alias Ecto.Migration.Runner
  alias ServiceRadar.Repo
  alias ServiceRadar.Repo.Migrations.AddDeviceScaleNetworkAndAvailabilityIndexes, as: Migration

  @moduletag :integration
  @moduletag sandbox: :unboxed
  @moduletag timeout: to_timeout(minute: 5)

  @migration_version 20_261_226_201_000
  @migration_path Path.expand(
                    "../../../priv/repo/migrations/20261226201000_add_device_scale_network_and_availability_indexes.exs",
                    __DIR__
                  )
  @external_resource @migration_path
  Code.require_file(@migration_path)

  @index_names [
    "ocsf_devices_availability_changed_at_live_idx",
    "ocsf_devices_availability_changed_at_5m_live_idx",
    "ocsf_devices_network_bucket_live_idx",
    "ocsf_devices_primary_ip_inet_gist_idx"
  ]

  @trimmed_ip "NULLIF(btrim(split_part(ip, ',', 1)), '')"
  @ipv4_octet "(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)"
  @ipv4_addr "#{@ipv4_octet}(\\.#{@ipv4_octet}){3}"
  @ipv4_regex "\\A#{@ipv4_addr}(/([0-9]|[12][0-9]|3[0-2]))?\\Z"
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

  @safe_ip_expr "(CASE WHEN #{@trimmed_ip} ~ '#{@ipv4_regex}' THEN #{@trimmed_ip}::inet " <>
                  "WHEN #{@trimmed_ip} ~ '#{@ipv6_regex}' THEN #{@trimmed_ip}::inet ELSE NULL END)"

  @network_bucket_expr "COALESCE(CASE WHEN #{@safe_ip_expr} IS NULL THEN NULL " <>
                         "WHEN family(#{@safe_ip_expr}) = 4 THEN text(network(set_masklen(#{@safe_ip_expr}, 24))) " <>
                         "WHEN family(#{@safe_ip_expr}) = 6 THEN text(network(set_masklen(#{@safe_ip_expr}, 64))) " <>
                         "ELSE NULL END, 'Unknown')"

  @availability_5m_expr "date_bin('5 minutes'::interval, availability_changed_at AT TIME ZONE 'UTC', " <>
                          "'1970-01-01 00:00:00+00'::timestamptz)"

  setup do
    partition = "scale-test-#{System.unique_integer([:positive])}"
    uid_prefix = "serviceradar:scale-#{System.unique_integer([:positive])}-"

    on_exit(fn ->
      cleanup_devices(uid_prefix)
      ensure_indexes_up()
    end)

    %{partition: partition, uid_prefix: uid_prefix}
  end

  test "migration down and up cleanly drop and recreate all four concurrent indexes" do
    assert Enum.sort(existing_index_names()) == Enum.sort(@index_names)

    migrate(:down)
    assert existing_index_names() == []

    migrate(:up)
    assert Enum.sort(existing_index_names()) == Enum.sort(@index_names)
  end

  test "50k synthetic rows use indexes under enable_seqscan = on and preserve edge-case parity",
       %{
         partition: partition,
         uid_prefix: uid_prefix
       } do
    seed_50k_devices(partition, uid_prefix)
    Repo.query!("VACUUM ANALYZE platform.ocsf_devices", [], timeout: 60_000)

    assert_plan_uses_index(
      """
      SELECT uid, availability_changed_at
      FROM ocsf_devices
      WHERE deleted_at IS NULL
        AND COALESCE(is_active, true) = true
        AND source_retired_at IS NULL
      ORDER BY availability_changed_at DESC NULLS LAST, uid ASC
      LIMIT 100
      """,
      "ocsf_devices_availability_changed_at_live_idx",
      ["Index Only Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      """
      SELECT uid, availability_changed_at
      FROM ocsf_devices
      WHERE deleted_at IS NULL
        AND COALESCE(is_active, true) = true
        AND source_retired_at IS NULL
        AND availability_changed_at >= ('2026-01-01T02:30:00Z'::timestamptz AT TIME ZONE 'UTC')
      ORDER BY availability_changed_at DESC NULLS LAST, uid ASC
      LIMIT 100
      """,
      "ocsf_devices_availability_changed_at_live_idx",
      ["Index Only Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      """
      SELECT jsonb_build_object(
        'availability_changed_at', #{@availability_5m_expr},
        'n', COUNT(*)
      ) AS payload
      FROM ocsf_devices
      WHERE deleted_at IS NULL
        AND COALESCE(is_active, true) = true
        AND source_retired_at IS NULL
      GROUP BY #{@availability_5m_expr}
      ORDER BY COUNT(*) DESC
      LIMIT 20
      """,
      "ocsf_devices_availability_changed_at_5m_live_idx",
      ["Index Only Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      """
      SELECT jsonb_build_object(
        'network', #{@network_bucket_expr},
        'n', COUNT(*)
      ) AS payload
      FROM ocsf_devices
      WHERE deleted_at IS NULL
        AND COALESCE(is_active, true) = true
        AND source_retired_at IS NULL
      GROUP BY #{@network_bucket_expr}
      ORDER BY COUNT(*) DESC
      LIMIT 20
      """,
      "ocsf_devices_network_bucket_live_idx",
      ["Index Only Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      """
      SELECT uid
      FROM ocsf_devices
      WHERE deleted_at IS NULL
        AND COALESCE(is_active, true) = true
        AND source_retired_at IS NULL
        AND #{@safe_ip_expr} IS NOT NULL
        AND #{@safe_ip_expr} <<= '10.0.10.0/24'::text::cidr
      LIMIT 100
      """,
      "ocsf_devices_primary_ip_inet_gist_idx",
      ["Bitmap Index Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      """
      SELECT uid
      FROM ocsf_devices
      WHERE deleted_at IS NULL
        AND COALESCE(is_active, true) = true
        AND source_retired_at IS NULL
        AND #{@safe_ip_expr} IS NOT NULL
        AND #{@safe_ip_expr} >= '10.0.10.10'::text::inet
        AND #{@safe_ip_expr} <= '10.0.10.50'::text::inet
      LIMIT 100
      """,
      "ocsf_devices_primary_ip_inet_gist_idx",
      ["Bitmap Index Scan", "Index Scan"]
    )

    assert_network_and_bucket_edge_cases(partition, uid_prefix)
  end

  defp assert_network_and_bucket_edge_cases(partition, uid_prefix) do
    edge_uid = "#{uid_prefix}edge-"

    {:ok, _} =
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL platform.skip_inventory_rollup = 'on'")

        Repo.query!(
          """
          INSERT INTO platform.ocsf_devices (
            uid, partition, ip, is_active, availability_state, availability_changed_at
          ) VALUES
            ($1 || '1', $2, '192.0.2.42', true, 'available', '2026-01-10 00:04:59.999999'::timestamp),
            ($1 || '2', $2, '  198.51.100.77 , 203.0.113.10 ', true, 'available', '2026-01-10 00:05:00'::timestamp),
            ($1 || '3', $2, '2001:db8:abcd:0001::42/64', true, 'available', '1969-12-31 23:57:00'::timestamp),
            ($1 || '4', $2, 'fe80::1%eth0', true, 'unknown', NULL),
            ($1 || '5', $2, 'not-an-ip', true, 'unknown', '2026-01-10 00:00:00'::timestamp),
            ($1 || '6', $2, '', true, 'unknown', '2026-01-10 00:00:00'::timestamp),
            ($1 || '7', $2, NULL, true, 'unknown', NULL),
            ($1 || '8', $2, '::ffff:010.0.0.1', true, 'unknown', NULL),
            ($1 || '9', $2, '1:2:3:4:5:6:010.0.0.1', true, 'unknown', NULL),
            ($1 || '10', $2, '2001:db8::192.0.2.01', true, 'unknown', NULL)
          """,
          [edge_uid, partition]
        )
      end)

    network_rows =
      Repo.query!(
        """
        SELECT #{@network_bucket_expr} AS net, COUNT(*)::bigint
        FROM ocsf_devices
        WHERE starts_with(uid, $1)
        GROUP BY #{@network_bucket_expr}
        ORDER BY 1
        """,
        [edge_uid]
      ).rows

    assert network_rows == [
             ["192.0.2.0/24", 1],
             ["198.51.100.0/24", 1],
             ["2001:db8:abcd:1::/64", 1],
             ["Unknown", 7]
           ]

    bucket_parity_rows =
      Repo.query!(
        """
        SELECT uid,
               jsonb_build_object(
                 'bucket', #{@availability_5m_expr},
                 'legacy', to_timestamp(floor(extract(epoch from (availability_changed_at AT TIME ZONE 'UTC')) / 300) * 300)
               )
        FROM ocsf_devices
        WHERE starts_with(uid, $1)
        ORDER BY uid
        """,
        [edge_uid]
      ).rows

    for [_uid, %{"bucket" => bucket, "legacy" => legacy}] <- bucket_parity_rows do
      assert bucket == legacy

      if is_binary(bucket) do
        assert String.ends_with?(bucket, "+00:00")
      end
    end
  end

  defp seed_50k_devices(partition, uid_prefix) do
    {:ok, _} =
      Repo.transaction(
        fn ->
          Repo.query!("SET LOCAL platform.skip_inventory_rollup = 'on'")

          Repo.query!(
            """
            INSERT INTO platform.ocsf_devices (
              uid, partition, ip, hostname, name, type, vendor_name, is_active, is_available,
              availability_state, availability_changed_at, deleted_at, source_retired_at, last_seen_time
            )
            SELECT
              $1 || g,
              $2,
              CASE
                WHEN g % 50 = 0 THEN NULL
                WHEN g % 50 = 1 THEN ''
                WHEN g % 50 = 2 THEN 'invalid-host-' || g
                WHEN g % 50 = 3 THEN '192.0.2.999-' || g
                WHEN g % 10 = 0 THEN '2001:db8:' || to_hex((g / 250) % 65536) || '::' || to_hex((g % 250) + 1)
                WHEN g % 7 = 0 THEN '10.1.' || ((g / 250) % 250) || '.' || ((g % 250) + 1) || ', 203.0.113.10'
                ELSE '10.' || ((g / 62500) % 250) || '.' || ((g / 250) % 250) || '.' || ((g % 250) + 1)
              END,
              'host-' || g || '.example.com',
              'device-' || g,
              CASE WHEN g % 3 = 0 THEN 'Router' WHEN g % 3 = 1 THEN 'Switch' ELSE 'Server' END,
              CASE WHEN g % 2 = 0 THEN 'Acme' ELSE 'ExampleNet' END,
              (g % 40 <> 0),
              (g % 4 <> 0),
              CASE WHEN g % 4 <> 0 THEN 'available' ELSE 'unavailable' END,
              CASE WHEN g % 20 = 0 THEN NULL ELSE ('2026-01-01 00:00:00'::timestamp + ((g % 10000) || ' seconds')::interval) END,
              CASE WHEN g % 33 = 0 THEN '2026-01-02 00:00:00'::timestamp ELSE NULL END,
              CASE WHEN g % 45 = 0 THEN '2026-01-02 00:00:00'::timestamp ELSE NULL END,
              '2026-01-10 00:00:00'::timestamp - ((g % 3600) || ' seconds')::interval
            FROM generate_series(1, 50000) AS g
            """,
            [uid_prefix, partition],
            timeout: 60_000
          )
        end,
        timeout: 60_000
      )
  end

  defp assert_plan_uses_index(sql, expected_index, expected_node_types) do
    {:ok, plan_root} =
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL enable_seqscan = on")
        [[[root]]] = Repo.query!("EXPLAIN (FORMAT JSON) #{sql}").rows
        root
      end)

    nodes = collect_plan_nodes(plan_root["Plan"])
    node_types = Enum.map(nodes, & &1["Node Type"])
    index_names = Enum.map(nodes, & &1["Index Name"])

    refute "Seq Scan" in node_types,
           "expected index plan using #{expected_index}, got Seq Scan in #{inspect(nodes)}"

    assert Enum.any?(nodes, fn node ->
             node["Index Name"] == expected_index and node["Node Type"] in expected_node_types
           end),
           "expected #{inspect(expected_node_types)} on #{expected_index}, " <>
             "got nodes: #{inspect(Enum.zip(node_types, index_names))}"
  end

  defp collect_plan_nodes(nil), do: []

  defp collect_plan_nodes(node) when is_map(node) do
    children = Map.get(node, "Plans", [])
    [node | Enum.flat_map(children, &collect_plan_nodes/1)]
  end

  defp existing_index_names do
    List.flatten(
      Repo.query!(
        """
        SELECT indexname
        FROM pg_indexes
        WHERE schemaname = 'platform'
          AND tablename = 'ocsf_devices'
          AND indexname = ANY($1)
        ORDER BY indexname
        """,
        [@index_names]
      ).rows
    )
  end

  defp cleanup_devices(uid_prefix) do
    Repo.transaction(
      fn ->
        Repo.query!("SET LOCAL platform.skip_inventory_rollup = 'on'")

        Repo.query!(
          "DELETE FROM platform.availability_invalidations WHERE starts_with(device_uid, $1)",
          [uid_prefix],
          timeout: 60_000
        )

        Repo.query!(
          "DELETE FROM platform.device_fleet_ordinals WHERE starts_with(uid, $1)",
          [uid_prefix],
          timeout: 60_000
        )

        Repo.query!(
          "DELETE FROM platform.ocsf_devices WHERE starts_with(uid, $1)",
          [uid_prefix],
          timeout: 60_000
        )

        assert [[0]] =
                 Repo.query!(
                   "SELECT count(*)::bigint FROM platform.availability_invalidations WHERE starts_with(device_uid, $1)",
                   [uid_prefix]
                 ).rows

        assert [[0]] =
                 Repo.query!(
                   "SELECT count(*)::bigint FROM platform.device_fleet_ordinals WHERE starts_with(uid, $1)",
                   [uid_prefix]
                 ).rows

        assert [[0]] =
                 Repo.query!(
                   "SELECT count(*)::bigint FROM platform.ocsf_devices WHERE starts_with(uid, $1)",
                   [uid_prefix]
                 ).rows
      end,
      timeout: 60_000
    )

    Repo.query!("VACUUM ANALYZE platform.ocsf_devices", [], timeout: 60_000)
  end

  defp ensure_indexes_up do
    if Enum.sort(existing_index_names()) != Enum.sort(@index_names) do
      migrate(:up)
    end
  end

  defp migrate(direction) do
    Runner.run(Repo, Repo.config(), @migration_version, Migration, :forward, direction, direction,
      log: false
    )
  end
end
