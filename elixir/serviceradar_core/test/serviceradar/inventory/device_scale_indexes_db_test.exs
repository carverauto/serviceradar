defmodule ServiceRadar.Inventory.DeviceScaleIndexesDbTest do
  @moduledoc """
  Verifies the 50k-device scale indexes migration and PostgreSQL query planner
  index selection under `enable_seqscan = on` after `VACUUM ANALYZE`, for the
  SQL that the SRQL translator emits.

  Runs unboxed (`sandbox: :unboxed`) because `CREATE INDEX CONCURRENTLY`,
  `DROP INDEX CONCURRENTLY`, and `VACUUM ANALYZE` cannot execute inside a
  transaction block. Cleans up all committed synthetic device rows in `on_exit`
  while preserving the migration's indexes.
  """

  use ServiceRadar.DataCase, async: false

  alias Ecto.Migration.Runner
  alias ServiceRadar.Observability.SRQLRunner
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

  setup do
    partition = "scale-test-#{System.unique_integer([:positive])}"
    uid_prefix = "serviceradar:scale-#{System.unique_integer([:positive])}-"

    on_exit(fn ->
      cleanup_devices(uid_prefix)
      ensure_indexes_up()
    end)

    %{partition: partition, uid_prefix: uid_prefix}
  end

  test "migration down and up cleanly drop and recreate all four concurrent indexes as valid" do
    assert index_states() == valid_states()

    migrate(:down)
    assert index_states() == []

    migrate(:up)
    assert index_states() == valid_states()
  end

  test "migration up rebuilds an index left invalid by an interrupted concurrent build",
       %{partition: partition, uid_prefix: uid_prefix} do
    migrate(:down)
    poison_uid = "#{uid_prefix}poison"

    {:ok, _} =
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL platform.skip_inventory_rollup = 'on'")

        Repo.query!(
          "INSERT INTO platform.ocsf_devices (uid, partition, ip, is_active) VALUES ($1, $2, '192.0.2.10', true)",
          [poison_uid, partition]
        )
      end)

    assert {:error, %Postgrex.Error{postgres: %{code: :division_by_zero}}} =
             Repo.query("""
             CREATE INDEX CONCURRENTLY ocsf_devices_network_bucket_live_idx
             ON platform.ocsf_devices ((1 / (CASE WHEN uid = '#{poison_uid}' THEN 0 ELSE 1 END)))
             WHERE deleted_at IS NULL AND COALESCE(is_active, true) = true AND source_retired_at IS NULL
             """)

    assert index_states() == [{"ocsf_devices_network_bucket_live_idx", false}]

    migrate(:up)
    assert index_states() == valid_states()
  end

  test "50k synthetic rows use indexes under enable_seqscan = on and preserve edge-case parity",
       %{
         partition: partition,
         uid_prefix: uid_prefix
       } do
    seed_50k_devices(partition, uid_prefix)
    Repo.query!("VACUUM ANALYZE platform.ocsf_devices", [], timeout: 60_000)

    assert_plan_uses_index(
      "in:devices sort:availability_changed_at:desc limit:100",
      "ocsf_devices_availability_changed_at_live_idx",
      ["Index Only Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      "in:devices availability_changed_at:>=2026-01-01T02:30:00Z sort:availability_changed_at:desc limit:100",
      "ocsf_devices_availability_changed_at_live_idx",
      ["Index Only Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      ~s|in:devices stats:"count() as n by availability_changed_at"|,
      "ocsf_devices_availability_changed_at_5m_live_idx",
      ["Index Only Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      ~s|in:devices stats:"count() as n by network"|,
      "ocsf_devices_network_bucket_live_idx",
      ["Index Only Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      "in:devices limit:100",
      "ocsf_devices_default_list_order_live_idx",
      ["Index Only Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      ~s|in:devices ip:"10.0.10.0/24" limit:100|,
      ["ocsf_devices_primary_ip_inet_gist_idx", "ocsf_devices_default_list_order_live_idx"],
      ["Bitmap Index Scan", "Index Scan"]
    )

    assert_plan_uses_index(
      "in:devices ip:10.0.10.10-10.0.10.50 limit:100",
      ["ocsf_devices_primary_ip_inet_gist_idx", "ocsf_devices_default_list_order_live_idx"],
      ["Bitmap Index Scan", "Index Scan"]
    )

    assert_network_and_bucket_edge_cases(partition, uid_prefix)
  end

  defp assert_network_and_bucket_edge_cases(partition, uid_prefix) do
    edge_uid = "#{uid_prefix}edge-"
    edge_partition = "#{partition}-edge"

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
            ($1 || '10', $2, '2001:db8::192.0.2.01', true, 'unknown', NULL),
            ($1 || '11', $2, '203.0.113/24', true, 'unknown', NULL),
            ($1 || '12', $2, '192.0.2.200/024', true, 'unknown', NULL),
            ($1 || '13', $2, '10/8', true, 'unknown', NULL),
            ($1 || '14', $2, '203.0.113', true, 'unknown', NULL),
            ($1 || '15', $2, '203.0.113/32', true, 'unknown', NULL)
          """,
          [edge_uid, edge_partition]
        )
      end)

    assert srql_groups(
             ~s|in:devices partition:"#{edge_partition}" stats:"count() as n by network"|,
             "network"
           ) ==
             [
               {"10.0.0.0/24", 1},
               {"192.0.2.0/24", 2},
               {"198.51.100.0/24", 1},
               {"2001:db8:abcd:1::/64", 1},
               {"203.0.113.0/24", 1},
               {"Unknown", 9}
             ]

    buckets =
      srql_groups(
        ~s|in:devices partition:"#{edge_partition}" stats:"count() as n by availability_changed_at"|,
        "availability_changed_at"
      )

    assert buckets == [
             {nil, 10},
             {"1969-12-31T23:55:00+00:00", 1},
             {"2026-01-10T00:00:00+00:00", 3},
             {"2026-01-10T00:05:00+00:00", 1}
           ]

    %{rows: legacy_rows} =
      Repo.query!(
        """
        SELECT jsonb_build_object(
                 'bucket', to_timestamp(floor(extract(epoch from (availability_changed_at AT TIME ZONE 'UTC')) / 300) * 300)
               ) ->> 'bucket',
               COUNT(*)::bigint
        FROM ocsf_devices
        WHERE partition = $1
        GROUP BY 1
        """,
        [edge_partition]
      )

    assert buckets == legacy_rows |> Enum.map(fn [bucket, n] -> {bucket, n} end) |> Enum.sort()
  end

  defp srql_groups(query, key) do
    {:ok, rows} = SRQLRunner.query(query)

    rows
    |> Enum.map(fn %{"payload" => payload} -> {payload[key], payload["n"]} end)
    |> Enum.sort()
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

  defp assert_plan_uses_index(srql, expected_index_or_indexes, expected_node_types) do
    expected_indexes = List.wrap(expected_index_or_indexes)
    parent = self()

    query_fn = fn sql, params ->
      {:ok, plan} =
        Repo.transaction(fn ->
          Repo.query!("SET LOCAL enable_seqscan = on")
          [[[root]]] = Repo.query!("EXPLAIN (FORMAT JSON) #{sql}", params).rows
          root
        end)

      send(parent, {:srql_plan, plan})
      Repo.query(sql, params)
    end

    assert {:ok, _page} = SRQLRunner.query_page(srql, query_fn: query_fn)
    assert_received {:srql_plan, plan_root}

    nodes = collect_plan_nodes(plan_root["Plan"])
    node_types = Enum.map(nodes, & &1["Node Type"])
    index_names = Enum.map(nodes, & &1["Index Name"])

    refute "Seq Scan" in node_types,
           "expected index plan using #{inspect(expected_indexes)}, got Seq Scan in #{inspect(nodes)}"

    assert Enum.any?(nodes, fn node ->
             node["Index Name"] in expected_indexes and node["Node Type"] in expected_node_types
           end),
           "expected #{inspect(expected_node_types)} on #{inspect(expected_indexes)}, " <>
             "got nodes: #{inspect(Enum.zip(node_types, index_names))}"
  end

  defp collect_plan_nodes(nil), do: []

  defp collect_plan_nodes(node) when is_map(node) do
    children = Map.get(node, "Plans", [])
    [node | Enum.flat_map(children, &collect_plan_nodes/1)]
  end

  defp index_states do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT c.relname, COALESCE(i.indisvalid AND i.indisready AND i.indislive, false)
        FROM pg_class AS c
        JOIN pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_index AS i ON i.indexrelid = c.oid
        WHERE n.nspname = 'platform' AND c.relname = ANY($1)
        ORDER BY c.relname
        """,
        [@index_names]
      )

    Enum.map(rows, fn [name, valid] -> {name, valid} end)
  end

  defp valid_states, do: @index_names |> Enum.sort() |> Enum.map(&{&1, true})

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
    if index_states() != valid_states() do
      migrate(:up)
    end
  end

  defp migrate(direction) do
    Runner.run(Repo, Repo.config(), @migration_version, Migration, :forward, direction, direction,
      log: false
    )
  end
end
