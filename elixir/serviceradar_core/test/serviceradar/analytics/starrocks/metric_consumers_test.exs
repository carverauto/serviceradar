defmodule ServiceRadar.Analytics.StarRocks.MetricConsumersTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.MetricConsumers
  alias ServiceRadar.Observability.AnomalyIngestSilenceWorker

  @moduletag :db_free

  setup do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])

    on_exit(fn ->
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end)

    %{prev: prev}
  end

  test "metrics_alive queries StarRocks timeseries_metrics when metrics are cut over",
       %{prev: prev} do
    Application.put_env(
      :serviceradar_core,
      StarRocks,
      prev |> Keyword.put(:enabled, true) |> Keyword.put(:cutover_datasets, [])
    )

    query = fn sql ->
      assert sql =~ "serviceradar.timeseries_metrics"
      refute sql =~ "platform.timeseries_metrics"
      send(self(), {:alive_sql, sql})
      {:ok, %{rows: [[1]], num_rows: 1}}
    end

    assert {:ok, true} =
             MetricConsumers.metrics_alive?(~U[1999-06-15 12:00:00Z], query: query)

    assert_received {:alive_sql, _sql}
  end

  test "snmp_present and directional rows use StarRocks not platform.timeseries_metrics",
       %{prev: prev} do
    Application.put_env(
      :serviceradar_core,
      StarRocks,
      prev |> Keyword.put(:enabled, true) |> Keyword.put(:cutover_datasets, [])
    )

    query = fn sql ->
      assert sql =~ "serviceradar.timeseries_metrics"
      refute sql =~ "platform.timeseries_metrics"
      send(self(), {:metric_sql, sql})

      cond do
        sql =~ "LIMIT 1" ->
          {:ok, %{rows: [[1]], num_rows: 1}}

        sql =~ "MAX(value)" ->
          {:ok, %{rows: [["sr:host-alpha", 1, "ifHCInOctets", "1999-06-15 12:00:00", 1200]]}}

        true ->
          {:ok, %{rows: [["sr:host-alpha", "192.0.2.10", 1, "ifHCInOctets", 1200]]}}
      end
    end

    assert {:ok, true} = MetricConsumers.snmp_present?("sr:host-alpha", query: query)

    assert [{"sr:host-alpha", "192.0.2.10", 1, "ifHCInOctets", 1200}] ==
             MetricConsumers.directional_rows(
               ["sr:host-alpha"],
               ["192.0.2.10"],
               [1],
               ["ifHCInOctets"],
               ~U[1999-06-15 12:00:00Z],
               query: query
             )

    assert {:ok, [["sr:host-alpha", 1, "ifHCInOctets", "1999-06-15 12:00:00", 1200]]} ==
             MetricConsumers.sparkline_rows(
               [{"sr:host-alpha", 1}],
               ~U[1999-06-15 12:00:00Z],
               900,
               query: query
             )

    assert_received {:metric_sql, _}
  end

  # The caller keeps only the last 36 buckets, so the grain decides how much
  # history the panel shows. A fixed minute grain rendered ~36 minutes under the
  # same axis where CNPG's window-derived bucket rendered ~9 days.
  test "the interface sparkline buckets on the grain its caller asked for" do
    parent = self()

    query = fn sql ->
      send(parent, {:sparkline_sql, sql})
      {:ok, %{rows: []}}
    end

    for bucket_seconds <- [60, 900, 21_600] do
      assert {:ok, []} =
               MetricConsumers.sparkline_rows(
                 [{"sr:host-alpha", 1}],
                 ~U[1999-06-15 12:00:00Z],
                 bucket_seconds,
                 query: query
               )

      assert_received {:sparkline_sql, sql}
      assert sql =~ "time_slice(`timestamp`, INTERVAL #{bucket_seconds} SECOND) AS bucket"
      refute sql =~ "date_trunc('minute'"
    end
  end

  # Two independent IN lists match every device against every interface index,
  # so 80 requested pairs asked the warehouse for up to 6,400 combinations. The
  # predicate has to name the pairs the caller actually asked for.
  test "the interface sparkline filters on whole pairs rather than a cross product" do
    parent = self()

    query = fn sql ->
      send(parent, {:sparkline_sql, sql})
      {:ok, %{rows: []}}
    end

    assert {:ok, []} =
             MetricConsumers.sparkline_rows(
               [{"sr:host-alpha", 1}, {"sr:host-beta", 2}],
               ~U[1999-06-15 12:00:00Z],
               900,
               query: query
             )

    assert_received {:sparkline_sql, sql}
    assert sql =~ "(device_id = 'sr:host-alpha' AND if_index = 1)"
    assert sql =~ "(device_id = 'sr:host-beta' AND if_index = 2)"
    # The table's sort key leads with metric_type (priv/starrocks/0036); a read
    # that leaves it out scans the whole day partition of every metric.
    assert sql =~ "WHERE metric_type = 'snmp' AND"
    refute sql =~ "device_id = 'sr:host-alpha' AND if_index = 2"
    refute sql =~ "if_index IN ("

    # An unquotable device id or a non-integer index cannot become a predicate,
    # and with none left there is nothing to ask the warehouse.
    assert {:ok, []} =
             MetricConsumers.sparkline_rows(
               [{"sr:host alpha'; DROP", 1}, {"sr:host-beta", nil}],
               ~U[1999-06-15 12:00:00Z],
               900,
               query: fn _sql -> flunk("no valid pair should reach the warehouse") end
             )
  end

  test "directional rows emit scoped counter-rate SQL and decode warehouse rows" do
    parent = self()

    query = fn sql ->
      send(parent, {:directional_sql, sql})

      {:ok,
       %{
         rows: [
           ["sr:host-alpha", nil, 1, "ifHCInOctets::ifIndex", 4_000],
           [nil, "192.0.2.10", 2, "ifHCOutOctets", 9_000]
         ]
       }}
    end

    rows =
      MetricConsumers.directional_rows(
        ["sr:host-alpha"],
        ["192.0.2.10"],
        [1, 2],
        ["ifHCInOctets", "ifHCOutOctets"],
        ~U[1999-06-15 12:00:00Z],
        query: query
      )

    # A device reachable only by target IP still resolves, because the IP now
    # reaches both the scope and the tuple the topology reducer keys on.
    assert rows == [
             {"sr:host-alpha", nil, 1, "ifHCInOctets::ifIndex", 4_000},
             {nil, "192.0.2.10", 2, "ifHCOutOctets", 9_000}
           ]

    assert_received {:directional_sql, sql}

    # This asserts the emitted warehouse SQL contract. CNPG rate arithmetic
    # is exercised separately against persisted cumulative samples.
    sql = String.replace(sql, ~r/\s+/, " ")

    assert sql =~
             "ROW_NUMBER() OVER (PARTITION BY gateway_id, agent_id, series_key, device_id, target_device_ip, if_index, " <>
               "metric_name ORDER BY `timestamp` DESC)"

    assert sql =~ "sample_rank = 1"

    shared_rate =
      "TIMESTAMPDIFF(MILLISECOND, previous_timestamp, `timestamp`) / 1000.0"
      |> MetricConsumers.counter_rate_sql()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    assert sql =~ shared_rate

    # Suffixed series such as ifHCInOctets::ifIndex must still match.
    assert sql =~ "split_part(metric_name, '::', 1) IN ('ifHCInOctets','ifHCOutOctets')"

    assert sql =~
             "WHERE metric_type = 'snmp' AND (device_id IN ('sr:host-alpha') OR target_device_ip IN ('192.0.2.10'))"
  end

  test "directional rows scope on device id alone when no target IPs are known" do
    parent = self()

    query = fn sql ->
      send(parent, {:directional_sql, sql})
      {:ok, %{rows: []}}
    end

    assert [] ==
             MetricConsumers.directional_rows(
               ["sr:host-alpha"],
               [],
               [1],
               ["ifHCInOctets"],
               ~U[1999-06-15 12:00:00Z],
               query: query
             )

    assert_received {:directional_sql, sql}
    assert sql =~ "device_id IN ('sr:host-alpha')"
    refute sql =~ "target_device_ip IN ()"
  end

  test "latest interface rates use the shared counter rule", %{prev: prev} do
    Application.put_env(
      :serviceradar_core,
      StarRocks,
      prev |> Keyword.put(:enabled, true) |> Keyword.put(:cutover_datasets, [])
    )

    parent = self()

    query = fn sql ->
      send(parent, {:latest_sql, sql})
      {:ok, %{rows: [["sr:host-alpha", 7, "ifInOctets", 900.0]]}}
    end

    assert {:ok, %{{"sr:host-alpha", 7, "ifInOctets"} => 900.0}} =
             MetricConsumers.latest_interface_rates(
               [{"sr:host-alpha", 7, "ifInOctets"}],
               query: query
             )

    assert_received {:latest_sql, sql}
    sql = String.replace(sql, ~r/\s+/, " ")
    assert sql =~ "serviceradar.timeseries_metrics"
    refute sql =~ "platform.timeseries_metrics"

    assert sql =~
             "WHERE metric_type = 'snmp' AND `timestamp` > DATE_ADD(NOW(), INTERVAL -5 MINUTE)"

    assert sql =~
             "(device_id = 'sr:host-alpha' AND if_index = 7 AND metric_name = 'ifInOctets')"

    windows = Regex.scan(~r/(\w+\([^()]*\)) OVER \(PARTITION BY (.+?) ORDER BY (.+?)\)/, sql)
    producer = ~w(agent_id device_id gateway_id if_index metric_name series_key)

    assert Enum.sort(for [_, call, _, _] <- windows, do: call) ==
             ["LEAD(`timestamp`)", "LEAD(value)", "ROW_NUMBER()"]

    for [_, call, partition, order] <- windows do
      assert {call, partition |> String.split(", ") |> Enum.sort(), order} ==
               {call, producer, "`timestamp` DESC"}
    end

    assert sql =~ "sample_rank = 1"
    assert sql =~ "previous_value"
    assert sql =~ "4294967296"
    assert sql =~ "18446744073709551616"
    assert sql =~ "rate_value IS NOT NULL"

    assert {:ok, %{}} = MetricConsumers.latest_interface_rates([])

    assert {:ok, %{}} =
             MetricConsumers.latest_interface_rates(
               [{"not a device", 7, "ifInOctets"}],
               query: fn _sql -> flunk("no valid key should reach the warehouse") end
             )
  end

  test "anomaly ingest silence uses StarRocks for the metrics-alive probe", %{prev: prev} do
    Application.put_env(
      :serviceradar_core,
      StarRocks,
      prev |> Keyword.put(:enabled, true) |> Keyword.put(:cutover_datasets, [])
    )

    query = fn sql ->
      assert sql =~ "serviceradar.timeseries_metrics"
      refute sql =~ "platform.timeseries_metrics"
      send(self(), {:silence_sql, sql})
      {:ok, %{rows: [], num_rows: 0}}
    end

    assert :ok =
             AnomalyIngestSilenceWorker.run(
               query: query,
               now: ~U[1999-06-15 12:00:00Z],
               repo: :unused,
               health_recorder: fn _, _, _ ->
                 flunk("should not record while metrics are silent")
               end
             )

    assert_received {:silence_sql, _sql}
  end
end
