defmodule ServiceRadar.Analytics.StarRocks.LogEventConsumersTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.LogEventConsumers
  alias ServiceRadar.Analytics.StarRocks.Rows
  alias ServiceRadar.Observability.AnomalyIngestSilenceWorker
  alias ServiceRadar.PrefixTags.DnsPolicySource
  alias ServiceRadar.PrefixTags.Store

  @moduletag :db_free

  defmodule NoTelemetryRepoStub do
    @moduledoc false

    import ExUnit.Assertions

    def query(sql, [_cutoff]) do
      cond do
        sql =~ "anomaly_episodes" -> {:ok, %{rows: [[false]]}}
        sql =~ "addon_statuses" -> {:ok, %{rows: [[false]]}}
        true -> flunk("the warehouse path must not query CNPG telemetry: #{sql}")
      end
    end
  end

  setup do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])
    Store.clear()

    on_exit(fn ->
      Store.clear()
      Application.put_env(:serviceradar_core, StarRocks, prev)
    end)

    %{prev: prev}
  end

  test "event encode flattens RPZ and anomaly fields for remaining readers" do
    encoded =
      Rows.encode(:events, [
        %{
          id: "evt-alpha-0001",
          time: ~U[1999-06-15 12:00:00Z],
          class_uid: 4003,
          src_endpoint: %{"ip" => "192.0.2.10"},
          raw_data: ~s({"firewall_rule":{"name":"hagezi-pro"}}),
          metadata: %{"service_radar" => %{"source_type" => "anomaly_detection"}}
        }
      ])

    assert hd(encoded)["src_endpoint_ip"] == "192.0.2.10"
    assert hd(encoded)["firewall_rule_name"] == "hagezi-pro"
    assert hd(encoded)["source_type"] == "anomaly_detection"
    refute Map.has_key?(hd(encoded), "bytes_in")
  end

  test "event encode keeps the documents SRQL filters by path" do
    [encoded] =
      Rows.encode(:events, [
        %{
          id: "evt-alpha-0002",
          time: ~U[1999-06-15 12:00:00Z],
          class_uid: 2004,
          category_uid: 2,
          log_level: "error",
          metadata: %{"service_radar" => %{"device_uid" => "sr:device-0001"}},
          unmapped: ~s({"event_type":"anomaly"}),
          device: %{},
          observables: [%{"name" => "hostname", "value" => "host01.example.com"}]
        }
      ])

    assert encoded["log_level"] == "error"

    assert Jason.decode!(encoded["metadata"]) == %{
             "service_radar" => %{"device_uid" => "sr:device-0001"}
           }

    assert Jason.decode!(encoded["unmapped"]) == %{"event_type" => "anomaly"}
    # An empty document is stored as one; NULL is left to mean "never written".
    assert encoded["device"] == "{}"

    assert Jason.decode!(encoded["observables"]) == [
             %{"name" => "hostname", "value" => "host01.example.com"}
           ]
  end

  test "a dropped event document is reported with its field and size" do
    handler = "document-dropped-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler,
      [:serviceradar, :starrocks, :events, :document_dropped],
      fn _event, measurements, metadata, _config ->
        send(test_pid, {:document_dropped, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    oversized = %{"blob" => String.duplicate("x", 1_048_576)}

    Rows.encode(:events, [
      %{
        id: "evt-alpha-0004",
        time: ~U[1999-06-15 12:00:00Z],
        class_uid: 2004,
        metadata: oversized,
        unmapped: "not json",
        device: %{"uid" => "sr:device-0001"},
        observables: nil
      }
    ])

    oversized_bytes = byte_size(Jason.encode!(oversized))

    assert_received {:document_dropped, %{bytes: ^oversized_bytes},
                     %{field: "metadata", reason: :too_large}}

    assert_received {:document_dropped, %{bytes: 8},
                     %{field: "unmapped", reason: :not_a_document}}

    # A document that was stored, and one that was never written, report nothing.
    refute_received {:document_dropped, _measurements, _metadata}
  end

  test "event encode drops a document wider than its warehouse column, not the event" do
    [encoded] =
      Rows.encode(:events, [
        %{
          id: "evt-alpha-0003",
          time: ~U[1999-06-15 12:00:00Z],
          class_uid: 2004,
          metadata: %{"blob" => String.duplicate("x", 1_048_576)},
          unmapped: "not json",
          device: nil
        }
      ])

    assert encoded["id"]
    assert is_nil(encoded["metadata"])
    assert is_nil(encoded["unmapped"])
    assert is_nil(encoded["device"])
  end

  test "whole-hour event windows read the rollup while row helpers stay on raw events",
       %{prev: prev} do
    Application.put_env(
      :serviceradar_core,
      StarRocks,
      Keyword.put(prev, :enabled, true)
    )

    query = fn sql ->
      refute sql =~ "platform.ocsf_events"
      send(self(), {:event_sql, sql})

      cond do
        # The rollup gate probes through the same :query seam every other
        # statement uses, so the stub answers both high-water marks: the view
        # has kept up with the table it aggregates.
        String.contains?(sql, "information_schema.materialized_views") ->
          {:ok, %{rows: [["true", "SUCCESS", 15]]}}

        String.starts_with?(sql, "SELECT MAX(`bucket`) FROM serviceradar.events_hourly WHERE ") ->
          {:ok, %{rows: [["1999-06-15 23:00:00"]], num_rows: 1}}

        String.starts_with?(sql, "SELECT MAX(`time`) FROM serviceradar.events WHERE ") ->
          {:ok, %{rows: [["1999-06-15 23:30:00"]], num_rows: 1}}

        sql =~ "SUM(total_count)" ->
          assert sql =~ "serviceradar.events_hourly"
          assert sql =~ "`bucket` >= '1999-06-15T00:00:00Z'"
          assert sql =~ "`bucket` < '1999-06-16T01:00:00Z'"
          {:ok, %{rows: [["1999-06-15 12:00:00", 6, 11]]}}

        sql =~ "class_uid = 4003" ->
          assert sql =~ "serviceradar.events"
          refute sql =~ "events_hourly"
          {:ok, %{rows: [["192.0.2.10", "hagezi-pro", "1999-06-15 12:00:00"]]}}

        sql =~ "class_uid = 2004" ->
          assert sql =~ "source_type = 'anomaly_detection'"
          refute sql =~ "events_hourly"
          {:ok, %{rows: [[1]], num_rows: 1}}

        true ->
          {:ok, %{rows: [], num_rows: 0}}
      end
    end

    assert {:ok, %{rows: [[bucket, 6, 11]]}} =
             LogEventConsumers.event_window_rows(
               ~U[1999-06-15 00:00:00Z],
               ~U[1999-06-16 00:00:00Z],
               86_400,
               query: query
             )

    assert %DateTime{} = bucket

    assert {:ok, %{rows: [["192.0.2.10", "hagezi-pro", "1999-06-15 12:00:00"]]}} =
             LogEventConsumers.dns_rpz_clients(24, 50, query: query)

    assert {:ok, true} =
             LogEventConsumers.anomaly_detection_present?(~U[1999-06-15 12:00:00Z], query: query)

    assert {:ok, %{rows: [[_, 6, 11]]}} =
             LogEventConsumers.event_window_rows(
               ~U[1999-06-15 00:00:00Z],
               ~U[1999-06-15 01:00:00Z],
               60,
               query: fn sql ->
                 refute sql =~ "events_hourly"
                 assert sql =~ "COUNT(*)"
                 assert sql =~ "`time` >= '1999-06-15T00:00:00Z'"
                 {:ok, %{rows: [["1999-06-15 00:30:00", 6, 11]]}}
               end
             )

    assert_received {:event_sql, _}
  end

  # The gate swaps the source underneath an unchanged window, so it must not be
  # able to change the answer. A whole-hour bucket is scored on the hour, so both
  # edge hours belong in the answer whole on BOTH sources; before this, the
  # rollup read them whole while the raw fallback truncated the leading hour at
  # 00:37 and the trailing hour at 00:37, silently shrinking the first and last
  # points of the chart.
  test "fresh and stale event windows score the same whole hours" do
    probe = fn mv_max ->
      fn sql ->
        cond do
          String.contains?(sql, "information_schema.materialized_views") ->
            {:ok, %{rows: [["true", "SUCCESS", 15]]}}

          String.starts_with?(sql, "SELECT MAX(`bucket`) FROM serviceradar.events_hourly WHERE ") ->
            {:ok, %{rows: [[mv_max]], num_rows: 1}}

          String.starts_with?(sql, "SELECT MAX(`time`) FROM serviceradar.events WHERE ") ->
            {:ok, %{rows: [[~N[1999-06-15 12:00:00]]], num_rows: 1}}

          true ->
            send(self(), {:window_sql, sql})
            {:ok, %{rows: [["1999-06-15 12:00:00", 6, 11]]}}
        end
      end
    end

    read = fn mv_max, start_at, end_at ->
      assert {:ok, %{rows: [[_, 6, 11]]}} =
               LogEventConsumers.event_window_rows(start_at, end_at, 21_600,
                 query: probe.(mv_max)
               )

      assert_received {:window_sql, sql}
      sql
    end

    windows = [
      {~U[1999-06-15 00:37:12Z], ~U[1999-06-16 00:37:12Z], "1999-06-15T00:00:00Z",
       "1999-06-16T01:00:00Z"},
      {~U[1999-06-15 00:00:00Z], ~U[1999-06-16 00:00:00Z], "1999-06-15T00:00:00Z",
       "1999-06-16T01:00:00Z"},
      {~U[1999-06-15 06:37:12Z], ~U[1999-06-16 06:37:12Z], "1999-06-15T06:00:00Z",
       "1999-06-16T07:00:00Z"}
    ]

    for {start_at, end_at, lower, upper} <- windows do
      fresh = read.(~N[1999-06-15 12:00:00], start_at, end_at)
      stale = read.(~N[1999-06-14 00:00:00], start_at, end_at)

      assert fresh =~ "serviceradar.events_hourly"
      assert stale =~ "serviceradar.events"
      refute stale =~ "events_hourly"

      # The view is partitioned by `day`; a `bucket`-only window scans all of it.
      assert fresh =~ "`day` >= '1999-06-15T00:00:00Z' AND `day` < '#{upper}'"
      refute stale =~ "`day`"

      for sql <- [fresh, stale] do
        assert sql =~ ">= '#{lower}'"
        assert sql =~ "< '#{upper}'"
      end
    end
  end

  test "a stale rollup view falls back to the raw StarRocks events table" do
    # The view sits a day and a half behind the table it aggregates, which is
    # staleness; the same gap against the wall clock on an idle dataset is not.
    query = fn sql ->
      cond do
        String.contains?(sql, "information_schema.materialized_views") ->
          {:ok, %{rows: [["true", "SUCCESS", 15]]}}

        String.starts_with?(sql, "SELECT MAX(`bucket`) FROM serviceradar.events_hourly WHERE ") ->
          {:ok, %{rows: [[~N[1999-06-14 00:00:00]]], num_rows: 1}}

        String.starts_with?(sql, "SELECT MAX(`time`) FROM serviceradar.events WHERE ") ->
          {:ok, %{rows: [[~N[1999-06-15 12:00:00]]], num_rows: 1}}

        true ->
          # Stale MV: the whole-hour window reads raw events, never CNPG.
          refute sql =~ "events_hourly"
          refute sql =~ "platform.ocsf_events"
          assert sql =~ "serviceradar.events"
          assert sql =~ "COUNT(*)"
          assert sql =~ "`time` >= '1999-06-15T00:00:00Z'"
          {:ok, %{rows: [["1999-06-15 12:00:00", 6, 11]]}}
      end
    end

    assert {:ok, %{rows: [[bucket, 6, 11]]}} =
             LogEventConsumers.event_window_rows(
               ~U[1999-06-15 00:00:00Z],
               ~U[1999-06-16 00:00:00Z],
               86_400,
               query: query
             )

    assert %DateTime{} = bucket
  end

  test "an idle events dataset keeps reading its rollup" do
    query = fn sql ->
      cond do
        String.contains?(sql, "information_schema.materialized_views") ->
          {:ok, %{rows: [["true", "SUCCESS", 15]]}}

        String.starts_with?(sql, "SELECT MAX(`bucket`) FROM serviceradar.events_hourly WHERE ") ->
          {:ok, %{rows: [[~N[1999-06-15 03:00:00]]], num_rows: 1}}

        String.starts_with?(sql, "SELECT MAX(`time`) FROM serviceradar.events WHERE ") ->
          {:ok, %{rows: [[~N[1999-06-15 03:40:00]]], num_rows: 1}}

        true ->
          assert sql =~ "serviceradar.events_hourly"
          assert sql =~ "SUM(total_count)"
          {:ok, %{rows: [["1999-06-15 12:00:00", 6, 11]]}}
      end
    end

    assert {:ok, %{rows: [[_bucket, 6, 11]]}} =
             LogEventConsumers.event_window_rows(
               ~U[1999-06-15 00:00:00Z],
               ~U[1999-06-16 00:00:00Z],
               86_400,
               query: query
             )
  end

  test "dns-policy reload reads StarRocks when it is enabled", %{prev: prev} do
    Application.put_env(
      :serviceradar_core,
      StarRocks,
      Keyword.put(prev, :enabled, true)
    )

    query = fn sql ->
      assert sql =~ "serviceradar.events"
      refute sql =~ "platform.ocsf_events"
      refute sql =~ "events_hourly"
      send(self(), {:dns_sql, sql})
      {:ok, %{rows: [["192.0.2.10", "hagezi-pro", ~U[1999-06-15 12:00:00Z]]]}}
    end

    assert {:ok, %{row_count: 1, snapshot_at: %DateTime{}}} =
             DnsPolicySource.reload(broadcast?: false, query: query)

    assert_received {:dns_sql, _sql}
    tags = "192.0.2.10" |> Store.lookup() |> Enum.flat_map(& &1.tags)
    assert "dns-policy:hit" in tags
    assert "dns-policy:hagezi-pro" in tags
  end

  test "anomaly ingest silence uses StarRocks for 2004 rows when it is enabled",
       %{prev: prev} do
    Application.put_env(
      :serviceradar_core,
      StarRocks,
      Keyword.put(prev, :enabled, true)
    )

    query = fn sql ->
      if sql =~ "FROM serviceradar.events " do
        send(self(), {:silence_event_sql, sql})
      else
        assert sql =~ "FROM serviceradar.timeseries_metrics "
      end

      {:ok, %{rows: [[1]], num_rows: 1}}
    end

    assert :ok =
             AnomalyIngestSilenceWorker.run(
               query: query,
               now: ~U[1999-06-15 12:00:00Z],
               repo: NoTelemetryRepoStub,
               health_recorder: fn check, healthy?, _ ->
                 send(self(), {:health, check, healthy?})
                 :ok
               end
             )

    assert_received {:silence_event_sql, _sql}
    assert_received {:health, "anomaly-ingest-silence", true}
  end

  test "snmp_traps_present? checks deduplicated IPs and hostnames in one unsorted LIMIT 1 query" do
    parent = self()

    query = fn sql ->
      send(parent, {:snmp_sql, sql})
      {:ok, %{rows: [[1]]}}
    end

    assert {:ok, true} =
             LogEventConsumers.snmp_traps_present?(
               ["192.0.2.10", "192.0.2.10", "bad' OR '1'='1", "2001:db8::1"],
               [" router-a.example.test ", "router-a.example.test", "", "node'\\one"],
               ~U[1999-06-15 12:00:00Z],
               query: query
             )

    assert_received {:snmp_sql, sql}

    assert sql ==
             "SELECT 1 FROM serviceradar.logs " <>
               "WHERE `timestamp` >= '1999-06-15T12:00:00Z' AND source = 'snmp' " <>
               "AND (source_ip IN ('192.0.2.10', '2001:db8::1') " <>
               ~s|OR service_name IN ('router-a.example.test', 'node\\'\\\\one') | <>
               ~s|OR get_json_string(resource_attributes, '$."host.name"') IN ('router-a.example.test', 'node\\'\\\\one')) | <>
               "LIMIT 1"

    refute_received {:snmp_sql, _}
  end

  test "snmp_traps_present? omits empty clauses, short-circuits empty inputs, and propagates errors" do
    parent = self()

    miss = fn sql ->
      send(parent, {:snmp_sql, sql})
      {:ok, %{rows: []}}
    end

    assert {:ok, false} =
             LogEventConsumers.snmp_traps_present?(
               ["192.0.2.10"],
               [],
               ~U[1999-06-15 12:00:00Z],
               query: miss
             )

    assert_received {:snmp_sql, ip_only_sql}
    assert ip_only_sql =~ "AND source_ip IN ('192.0.2.10') LIMIT 1"
    refute ip_only_sql =~ "service_name"

    assert {:ok, false} =
             LogEventConsumers.snmp_traps_present?(
               [],
               ["router-a.example.test"],
               ~U[1999-06-15 12:00:00Z],
               query: miss
             )

    assert_received {:snmp_sql, host_only_sql}
    assert host_only_sql =~ "service_name IN ('router-a.example.test')"
    refute host_only_sql =~ "source_ip"

    never = fn _sql -> flunk("expected no warehouse query when nothing valid remains") end

    assert {:ok, false} =
             LogEventConsumers.snmp_traps_present?([], [], ~U[1999-06-15 12:00:00Z], query: never)

    assert {:ok, false} =
             LogEventConsumers.snmp_traps_present?(
               ["not-an-ip", "fe80::1%eth0"],
               ["   ", nil],
               ~U[1999-06-15 12:00:00Z],
               query: never
             )

    failing = fn _sql -> {:error, :starrocks_mysql_not_started} end

    assert {:error, :starrocks_mysql_not_started} =
             LogEventConsumers.snmp_traps_present?(
               ["192.0.2.10"],
               [],
               ~U[1999-06-15 12:00:00Z],
               query: failing
             )
  end

  test "snmp_traps_present? chunks lists over 200 values and stops on the first matching chunk" do
    ips = for n <- 0..204, do: "2001:db8::#{Integer.to_string(n, 16)}"
    parent = self()

    hit = fn sql ->
      send(parent, {:snmp_sql, sql})
      {:ok, %{rows: [[1]]}}
    end

    assert {:ok, true} =
             LogEventConsumers.snmp_traps_present?(
               ips,
               ["router-a.example.test"],
               ~U[1999-06-15 12:00:00Z],
               query: hit
             )

    assert_received {:snmp_sql, _first}
    refute_received {:snmp_sql, _second}

    miss = fn sql ->
      send(parent, {:snmp_sql, sql})
      {:ok, %{rows: []}}
    end

    assert {:ok, false} =
             LogEventConsumers.snmp_traps_present?(
               ips,
               ["router-a.example.test"],
               ~U[1999-06-15 12:00:00Z],
               query: miss
             )

    assert_received {:snmp_sql, _c1}
    assert_received {:snmp_sql, _c2}
    assert_received {:snmp_sql, _c3}
    refute_received {:snmp_sql, _c4}
  end
end
