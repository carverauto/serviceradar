defmodule ServiceRadar.Analytics.StarRocks.FlowConsumersReadsTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.FlowConsumers

  @moduletag :db_free

  @cutoff ~U[2025-01-01 00:00:00Z]
  @now ~U[2025-01-02 12:00:00Z]
  @early ~U[2025-01-01 06:00:00Z]

  setup do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])
    on_exit(fn -> Application.put_env(:serviceradar_core, StarRocks, prev) end)
    %{prev: prev}
  end

  defp recording(rows) do
    parent = self()

    fn sql ->
      send(parent, {:sql, sql})
      {:ok, %{rows: rows}}
    end
  end

  # Answers the two freshness probes with the given high-water marks and
  # records every other statement.
  defp recording_with_marks(raw_max, mv_max, rows) do
    parent = self()

    fn
      "SELECT MAX(`time`) FROM serviceradar.ocsf_network_activity WHERE " <> _ ->
        mark(raw_max)

      "SELECT MAX(`bucket`) FROM serviceradar.ocsf_network_activity_hourly WHERE " <> _ ->
        mark(mv_max)

      "SELECT IS_ACTIVE," <> _ ->
        {:ok, %{rows: [["true", "SUCCESS", 15]]}}

      sql ->
        send(parent, {:sql, sql})
        {:ok, %{rows: rows}}
    end
  end

  defp mark({:error, _reason} = error), do: error
  defp mark(value), do: {:ok, %{rows: [[value]]}}

  test "a whole-hour bucket reads the hourly rollup while it is fresh, oldest bucket first" do
    query =
      recording_with_marks(~N[2025-01-02 10:20:00], ~N[2025-01-02 10:00:00], [[:b, 1, 2, 3]])

    assert {:ok, [[:b, 1, 2, 3]]} =
             FlowConsumers.traffic_rows(@cutoff, 21_600, 96, query: query, now: @now)

    assert_received {:sql, sql}

    assert sql =~
             "FROM serviceradar.ocsf_network_activity_hourly WHERE bucket >= '2025-01-01T00:00:00Z'"

    assert sql =~ "time_slice(bucket, INTERVAL 21600 SECOND)"
    assert sql =~ "SUM(bytes_total) AS bytes_total"
    assert sql =~ "ORDER BY 1 DESC LIMIT 96) recent ORDER BY bucket ASC"
    refute sql =~ "sampling_rate"
  end

  test "a stale rollup reads the raw table over the same bucket and window" do
    query = recording_with_marks(~N[2025-01-02 10:20:00], ~N[2024-12-30 00:00:00], [])

    assert {:ok, []} = FlowConsumers.traffic_rows(@cutoff, 21_600, 96, query: query, now: @now)

    assert_received {:sql, sql}
    assert sql =~ "FROM serviceradar.ocsf_network_activity WHERE `time` >= '2025-01-01T00:00:00Z'"
    refute sql =~ "_hourly"
    assert sql =~ "time_slice(`time`, INTERVAL 21600 SECOND)"
    assert sql =~ "* GREATEST(COALESCE(sampling_rate, 1), 1)) AS bytes_total"
  end

  test "a rollup whose freshness cannot be probed reads the raw table" do
    for {raw_max, mv_max} <- [
          {{:error, :starrocks_mysql_not_started}, ~N[2025-01-02 10:00:00]},
          {~N[2025-01-02 10:20:00], {:error, :unknown_table}},
          {~N[2025-01-02 10:20:00], nil}
        ] do
      query = recording_with_marks(raw_max, mv_max, [])

      assert {:ok, []} = FlowConsumers.traffic_rows(@cutoff, 3_600, 96, query: query, now: @now)

      assert_received {:sql, sql}
      assert sql =~ "FROM serviceradar.ocsf_network_activity WHERE `time` >="
      refute sql =~ "_hourly"
    end
  end

  test "the scan starts no earlier than the buckets that can be drawn" do
    now = ~U[2025-04-01 12:07:30Z]
    cutoff = DateTime.shift(now, day: -90)

    assert {:ok, []} =
             FlowConsumers.traffic_rows(cutoff, 900, 96, query: recording([]), now: now)

    assert_received {:sql, raw_sql}
    assert raw_sql =~ "WHERE `time` >= '2025-03-31T12:00:00Z'"

    query = recording_with_marks(~N[2025-04-01 12:05:00], ~N[2025-04-01 12:00:00], [])
    assert {:ok, []} = FlowConsumers.traffic_rows(cutoff, 3_600, 96, query: query, now: now)

    assert_received {:sql, rollup_sql}
    assert rollup_sql =~ "ocsf_network_activity_hourly WHERE bucket >= '2025-03-28T12:00:00Z'"
  end

  test "a cutoff newer than the drawable span still bounds the scan" do
    cutoff = ~U[2025-01-02 11:10:20Z]

    assert {:ok, []} =
             FlowConsumers.traffic_rows(cutoff, 900, 96, query: recording([]), now: @now)

    assert_received {:sql, sql}
    assert sql =~ "WHERE `time` >= '2025-01-02T11:00:00Z'"
  end

  test "a finer bucket reads the raw table with the rollup's sampling weighting" do
    assert {:ok, []} =
             FlowConsumers.traffic_rows(@cutoff, 900, 96, query: recording([]), now: @early)

    assert_received {:sql, sql}
    assert sql =~ "FROM serviceradar.ocsf_network_activity WHERE `time` >= '2025-01-01T00:00:00Z'"
    refute sql =~ "_hourly"
    assert sql =~ "* GREATEST(COALESCE(sampling_rate, 1), 1)) AS bytes_total"
    assert sql =~ "COUNT(*) AS flow_count"
  end

  test "the address probes match either end, or the exporter, within the window" do
    assert {:ok, true} =
             FlowConsumers.seen_for_ip?("192.0.2.10", @cutoff, query: recording([[1]]))

    assert_received {:sql, sql}
    assert sql =~ "(src_endpoint_ip = '192.0.2.10' OR dst_endpoint_ip = '192.0.2.10')"
    assert sql =~ "`time` >= '2025-01-01T00:00:00Z'"
    assert sql =~ "LIMIT 1"

    assert {:ok, false} =
             FlowConsumers.seen_for_sampler?("2001:db8::1", @cutoff, query: recording([]))

    assert_received {:sql, sql}
    assert sql =~ "sampler_address = '2001:db8::1'"
  end

  test "anything that is not an address matches no flow and never reaches the warehouse" do
    never = fn _sql -> flunk("a value that is not an address was sent to the warehouse") end

    for value <- [
          "192.0.2.10' OR '1'='1",
          "host01.example.com",
          "",
          "192.0.2.0/24",
          "192.0.2",
          " 192.0.2.10",
          "192.0.2.10\n",
          "fe80::1%eth0",
          "fe80::1%eth0'",
          "fe80::1%eth0\\",
          nil,
          42
        ] do
      assert {:ok, false} = FlowConsumers.seen_for_ip?(value, @cutoff, query: never)
      assert {:ok, false} = FlowConsumers.seen_for_sampler?(value, @cutoff, query: never)
    end
  end

  test "seen_for_any? checks deduplicated valid IPs and samplers in one unsorted LIMIT 1 query" do
    assert {:ok, true} =
             FlowConsumers.seen_for_any?(
               ["192.0.2.10", "192.0.2.10", "not-an-ip", "2001:db8::1"],
               ["198.51.100.1", "198.51.100.1", "bad' OR '1'='1"],
               @cutoff,
               query: recording([[1]])
             )

    assert_received {:sql, sql}

    assert sql ==
             "SELECT 1 FROM serviceradar.ocsf_network_activity " <>
               "WHERE `time` >= '2025-01-01T00:00:00Z' " <>
               "AND (src_endpoint_ip IN ('192.0.2.10', '2001:db8::1') " <>
               "OR dst_endpoint_ip IN ('192.0.2.10', '2001:db8::1') " <>
               "OR sampler_address IN ('198.51.100.1')) LIMIT 1"

    refute_received {:sql, _}
  end

  test "seen_for_any? omits empty clauses and skips querying when nothing valid remains" do
    assert {:ok, false} =
             FlowConsumers.seen_for_any?(["192.0.2.10"], [], @cutoff, query: recording([]))

    assert_received {:sql, ip_only_sql}

    assert ip_only_sql =~
             "(src_endpoint_ip IN ('192.0.2.10') OR dst_endpoint_ip IN ('192.0.2.10'))"

    refute ip_only_sql =~ "sampler_address"

    assert {:ok, false} =
             FlowConsumers.seen_for_any?([], ["198.51.100.1"], @cutoff, query: recording([]))

    assert_received {:sql, sampler_only_sql}
    assert sampler_only_sql =~ "AND sampler_address IN ('198.51.100.1') LIMIT 1"
    refute sampler_only_sql =~ "src_endpoint_ip"

    never = fn _sql -> flunk("expected no warehouse query when no valid addresses remain") end
    assert {:ok, false} = FlowConsumers.seen_for_any?([], [], @cutoff, query: never)

    assert {:ok, false} =
             FlowConsumers.seen_for_any?(["bad", nil], ["fe80::1%eth0"], @cutoff, query: never)
  end

  test "seen_for_any? chunks lists over 200 addresses and stops on the first matching chunk" do
    valid_ips = for n <- 0..204, do: "2001:db8::#{Integer.to_string(n, 16)}"

    parent = self()

    first_chunk_hits = fn sql ->
      send(parent, {:sql, sql})
      {:ok, %{rows: [[1]]}}
    end

    assert {:ok, true} =
             FlowConsumers.seen_for_any?(valid_ips, ["198.51.100.1"], @cutoff,
               query: first_chunk_hits
             )

    assert_received {:sql, _first}
    refute_received {:sql, _second}

    assert {:ok, false} =
             FlowConsumers.seen_for_any?(valid_ips, ["198.51.100.1"], @cutoff,
               query: recording([])
             )

    assert_received {:sql, _c1}
    assert_received {:sql, _c2}
    assert_received {:sql, _c3}
    refute_received {:sql, _c4}
  end

  test "a warehouse error is returned, not swallowed" do
    failing = fn _sql -> {:error, :starrocks_mysql_not_started} end

    assert {:error, :starrocks_mysql_not_started} =
             FlowConsumers.traffic_rows(@cutoff, 900, 96, query: failing)

    assert {:error, :starrocks_mysql_not_started} =
             FlowConsumers.seen_for_ip?("192.0.2.10", @cutoff, query: failing)

    assert {:error, :starrocks_mysql_not_started} =
             FlowConsumers.seen_for_any?(["192.0.2.10"], [], @cutoff, query: failing)
  end
end
