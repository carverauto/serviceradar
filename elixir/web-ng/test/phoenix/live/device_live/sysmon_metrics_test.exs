defmodule ServiceRadarWebNGWeb.DeviceLive.SysmonMetricsTest do
  use ExUnit.Case, async: false

  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries, as: TimeseriesPlugin
  alias ServiceRadarWebNGWeb.DeviceLive.SysmonMetrics

  @moduletag :db_free

  defmodule RecordingSRQLStub do
    @moduledoc false

    @behaviour ServiceRadarWebNG.SRQLBehaviour

    def query(query) when is_binary(query), do: query(query, %{})
    def query(_query), do: {:error, :invalid_query}

    @impl true
    def query_request(%{"query" => query}) when is_binary(query), do: query(query, %{})
    def query_request(_payload), do: {:error, :invalid_request}

    @impl true
    def query(query, opts) when is_binary(query) do
      responder = Application.fetch_env!(:serviceradar_web_ng, :sysmon_metrics_test_responder)
      responder.(query, opts)
    end
  end

  defp cpu_section do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)
    now = DateTime.truncate(DateTime.utc_now(), :second)
    older = DateTime.shift(now, minute: -5)

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      cond do
        String.contains?(query, ~s|metric_type:"sysmon.cpu"|) and String.contains?(query, "series:core_id") ->
          assert query =~ "bucket:5m"
          assert query =~ "agg:max"
          assert query =~ "series:core_id"
          assert query =~ ~s|device_id:"sysmon-core-test"|
          assert query =~ "limit:20000"

          {:ok,
           %{
             "results" =>
               [
                 %{
                   "timestamp" => DateTime.to_iso8601(now),
                   "value" => 42.4,
                   "core_id" => 0
                 },
                 %{
                   "timestamp" => DateTime.to_iso8601(now),
                   "value" => 91.2,
                   "core_id" => 1
                 },
                 %{
                   "timestamp" => DateTime.to_iso8601(older),
                   "value" => 99.9,
                   "core_id" => 0
                 }
               ] ++
                 Enum.map(2..7, fn core_id ->
                   %{
                     "timestamp" => DateTime.to_iso8601(now),
                     "value" => 10.0 + core_id,
                     "core_id" => core_id
                   }
                 end),
             "pagination" => %{}
           }}

        String.contains?(query, ~s|metric_type:"sysmon.cpu"|) ->
          assert query =~ "bucket:5m"
          assert query =~ "agg:avg"
          refute query =~ "series:core_id"
          assert query =~ ~s|device_id:"sysmon-core-test"|
          assert query =~ "limit:400"

          {:ok,
           %{
             "results" => [
               %{
                 "timestamp" => DateTime.to_iso8601(older),
                 "value" => 25.0
               },
               %{
                 "timestamp" => DateTime.to_iso8601(now),
                 "value" => 33.3
               }
             ],
             "pagination" => %{}
           }}

        String.contains?(query, "in:timeseries_metrics") ->
          {:ok, %{"results" => [], "pagination" => %{}}}

        true ->
          {:ok, %{"results" => [], "pagination" => %{}}}
      end
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    [cpu | _] =
      SysmonMetrics.load_metric_sections(
        RecordingSRQLStub,
        [~s|device_id:"sysmon-core-test"|],
        :scope,
        thresholds: %{"cpu_warning" => "80", "cpu_critical" => "95"}
      )

    cpu
  end

  test "CPU section renders overall utilization plus top-core drilldown" do
    cpu = cpu_section()
    assert cpu.key == "cpu"
    assert cpu.subtitle == "last 24h · 5m buckets · overall + top 6 of 8 cores by max"
    assert cpu.query =~ "agg:avg"
    refute cpu.query =~ "series:core_id"
    assert cpu.query =~ "limit:400"
    assert cpu.header_value == 33.3
    assert cpu.header_stats == %{min: 25.0, max: 33.3, avg: 29.15}

    timeseries_panels = Enum.filter(cpu.panels, &(&1.plugin == TimeseriesPlugin))
    assert length(timeseries_panels) == 2

    [overall_panel, core_panel] = timeseries_panels
    assert MapSet.new(overall_panel.assigns.series_points, &elem(&1, 0)) == MapSet.new(["Overall utilization"])
    refute Map.get(core_panel.assigns, :combine_all_series, false)
    assert core_panel.assigns.compact_title == "Top cores"

    displayed_cores = MapSet.new(core_panel.assigns.series_points, &elem(&1, 0))
    assert displayed_cores == MapSet.new(~w(0 1 4 5 6 7))

    assert %{
             value: 95.0,
             label: "CPU critical",
             severity: :critical,
             series: nil
           } in core_panel.assigns.reference_lines

    assert %{
             value: 80.0,
             label: "CPU warning",
             severity: :warning,
             series: nil
           } in core_panel.assigns.reference_lines
  end

  test "metric sections honor a caller-provided absolute time range" do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      if String.contains?(query, "in:timeseries_metrics") do
        assert query =~ "time:[2026-06-26T06:30:00Z,2026-06-26T08:30:00Z]"
        assert query =~ "bucket:1m"
        send(owner_pid(), {:detail_metric_query, query})
      end

      {:ok, %{"results" => [], "pagination" => %{}}}
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    sections =
      SysmonMetrics.load_metric_sections(
        RecordingSRQLStub,
        [~s|device_id:"sysmon-detail-test"|],
        :scope,
        time_range: "[2026-06-26T06:30:00Z,2026-06-26T08:30:00Z]",
        bucket: "1m",
        window_label: "around Jun 26 07:30 UTC"
      )

    assert Enum.all?(sections, &is_nil(&1.error))

    assert Enum.map(sections, & &1.subtitle) == [
             "around Jun 26 07:30 UTC · overall utilization",
             "around Jun 26 07:30 UTC · used percent",
             "around Jun 26 07:30 UTC · used percent"
           ]
  end

  test "a custom range is labelled without its raw token, and picks its own bucket" do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      if String.contains?(query, "in:timeseries_metrics"), do: send(owner_pid(), {:custom_range_query, query})
      {:ok, %{"results" => [], "pagination" => %{}}}
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    sections =
      SysmonMetrics.load_metric_sections(
        RecordingSRQLStub,
        [~s|device_id:"sysmon-custom-range-test"|],
        :scope,
        time_range: "[2025-01-01T00:00:00Z,2025-01-31T00:00:00Z]"
      )

    assert [subtitle | _] = Enum.map(sections, & &1.subtitle)
    assert subtitle == "custom range · 6h buckets · overall utilization"

    assert_received {:custom_range_query, query}
    assert query =~ "time:[2025-01-01T00:00:00Z,2025-01-31T00:00:00Z]"
    assert query =~ "bucket:6h"
  end

  test "the probe reads one raw row by default and buckets across a selected window" do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      send(self(), {:presence_probe, query})
      {:ok, %{"results" => [%{"value" => 1.0}], "pagination" => %{}}}
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    identity = %{agent_id: "agent-presence-probe-test"}
    tokens = [~s|agent_id:"agent-presence-probe-test"|]
    absolute = "[2025-01-01T00:00:00Z,2025-01-31T00:00:00Z]"

    assert SysmonMetrics.resolve_sysmon_filter_tokens(RecordingSRQLStub, identity, :scope) == tokens
    assert_received {:presence_probe, default_query}
    assert default_query =~ "time:last_24h"
    assert default_query =~ "limit:1"
    refute default_query =~ "sort:"
    refute default_query =~ "bucket:"
    refute default_query =~ "agg:"

    assert SysmonMetrics.resolve_sysmon_filter_tokens(RecordingSRQLStub, identity, :scope, time_range: "last_30d") ==
             tokens

    assert_received {:presence_probe, long_query}
    assert long_query =~ "time:last_30d"
    assert long_query =~ "bucket:6h"
    assert long_query =~ "limit:1"
    refute long_query =~ "sort:"
    refute long_query =~ "last_24h"

    assert SysmonMetrics.resolve_sysmon_filter_tokens(RecordingSRQLStub, identity, :scope, time_range: absolute) ==
             tokens

    assert_received {:presence_probe, absolute_query}
    assert absolute_query =~ "time:#{absolute}"
    assert absolute_query =~ "bucket:6h"
    assert absolute_query =~ "limit:1"
    refute absolute_query =~ "sort:"
    refute absolute_query =~ "last_24h"
  end

  test "a device silent in the selected window resolves to no filters" do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      rows = if String.contains?(query, "time:last_30d"), do: [%{"value" => 1.0}], else: []
      {:ok, %{"results" => rows, "pagination" => %{}}}
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    identity = %{agent_id: "agent-silent-for-a-day"}

    assert SysmonMetrics.resolve_sysmon_filter_tokens(RecordingSRQLStub, identity, :scope) == []

    assert SysmonMetrics.resolve_sysmon_filter_tokens(RecordingSRQLStub, identity, :scope, time_range: "last_30d") ==
             [~s|agent_id:"agent-silent-for-a-day"|]
  end

  describe "load_device_metrics/4" do
    setup do
      previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)
      on_exit(fn -> restore_env(:sysmon_metrics_test_responder, previous_responder) end)
      :ok
    end

    defp respond_with(rows_for) do
      test_pid = self()

      Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
        send(test_pid, {:device_metrics_query, query})
        {:ok, %{"results" => rows_for.(query), "pagination" => %{}}}
      end)
    end

    defp issued_queries do
      fn ->
        receive do
          {:device_metrics_query, query} -> query
        after
          0 -> nil
        end
      end
      |> Stream.repeatedly()
      |> Enum.take_while(&is_binary/1)
    end

    defp probe?(query), do: String.ends_with?(query, "limit:1")

    test "the default window resolves the device once, with the unbucketed single-row probe" do
      respond_with(fn query -> if probe?(query), do: [%{"value" => 1.0}], else: [] end)

      result =
        SysmonMetrics.load_device_metrics(RecordingSRQLStub, %{agent_id: "agent-default-window"}, :scope, "last_24h")

      assert result.sysmon_presence

      assert [probe] = Enum.filter(issued_queries(), &probe?/1)
      assert probe =~ "time:last_24h"
      assert probe =~ "limit:1"
      refute probe =~ "sort:"
      refute probe =~ "bucket:"
    end

    test "a window with no data empties the charts and leaves live presence and processes alone" do
      empty_window = "[2025-01-01T00:00:00Z,2025-01-31T00:00:00Z]"

      process_row = %{
        "timestamp" => "2025-03-01T00:00:00Z",
        "value" => 12.5,
        "tags" => %{"pid" => 4242, "name" => "example-daemon"}
      }

      respond_with(fn query ->
        cond do
          String.contains?(query, empty_window) -> []
          String.contains?(query, "process.cpu_usage") -> [process_row]
          true -> [%{"value" => 1.0}]
        end
      end)

      identity = %{agent_id: "agent-reporting-now"}
      default = SysmonMetrics.load_device_metrics(RecordingSRQLStub, identity, :scope, "last_24h")
      _ = issued_queries()

      result = SysmonMetrics.load_device_metrics(RecordingSRQLStub, identity, :scope, empty_window)

      assert result.sysmon_presence
      assert [%{"name" => "example-daemon", "cpu_usage" => 12.5}] = result.process_metrics
      assert result.process_metrics == default.process_metrics
      assert result.metric_sections == []

      queries = issued_queries()
      assert Enum.any?(queries, &(probe?(&1) and &1 =~ "time:last_24h" and not (&1 =~ "bucket:")))
      assert Enum.any?(queries, &(probe?(&1) and &1 =~ "time:#{empty_window}" and &1 =~ "bucket:6h"))
    end

    test "a device that is not reporting has no presence and no sections on the default window" do
      respond_with(fn _query -> [] end)

      result =
        SysmonMetrics.load_device_metrics(RecordingSRQLStub, %{agent_id: "agent-never-reported"}, :scope, "last_24h")

      assert result == %{metric_sections: [], process_metrics: [], sysmon_presence: false}
    end
  end

  test "a window reaching past raw retention gets a bucket of at least an hour" do
    now = ~U[2025-06-30 00:00:00Z]

    # Three days would pick 15m, which SRQL serves from raw samples that are gone. An hourly
    # bucket lets SRQL read the rollup, which it does only for a window of six hours or more.
    assert SysmonMetrics.Query.bucket_for_time_range("[2025-06-01T00:00:00Z,2025-06-04T00:00:00Z]", now) == "1h"
    assert SysmonMetrics.Query.bucket_for_time_range("[2025-06-27T00:00:00Z,2025-06-30T00:00:00Z]", now) == "15m"
    assert SysmonMetrics.Query.bucket_for_time_range("last_24h", now) == "5m"
    assert SysmonMetrics.Query.bucket_for_time_range("last_30d", now) == "6h"

    assert SysmonMetrics.Query.beyond_raw_retention?("last_30d", now)
    refute SysmonMetrics.Query.beyond_raw_retention?("last_7d", now)
    refute SysmonMetrics.Query.beyond_raw_retention?("nonsense", now)
  end

  test "CPU section attributes a failed per-core query to the core response" do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      cond do
        String.contains?(query, ~s|metric_type:"sysmon.cpu"|) and String.contains?(query, "series:core_id") ->
          {:error, :statement_timeout}

        String.contains?(query, ~s|metric_type:"sysmon.cpu"|) ->
          {:ok, %{"results" => [%{"timestamp" => "2026-07-18T04:05:00Z", "value" => 12.5}]}}

        true ->
          {:ok, %{"results" => []}}
      end
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    [cpu | _] =
      SysmonMetrics.load_metric_sections(
        RecordingSRQLStub,
        [~s|device_id:"sysmon-core-timeout"|],
        :scope
      )

    assert cpu.error == "CPU core SRQL error: :statement_timeout"
    refute cpu.error =~ "unexpected CPU overall"
  end

  test "load_metric_sections runs CPU overall, CPU per-core, memory, and disk queries concurrently in order" do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)
    barrier = start_barrier(4, self())
    ts = "2026-07-18T04:05:00Z"

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      key =
        cond do
          String.contains?(query, ~s|metric_type:"sysmon.cpu"|) and String.contains?(query, "series:core_id") ->
            :cpu_core

          String.contains?(query, ~s|metric_type:"sysmon.cpu"|) ->
            :cpu_overall

          String.contains?(query, ~s|metric_type:"sysmon.memory"|) ->
            :memory

          String.contains?(query, ~s|metric_type:"sysmon.disk"|) ->
            :disk
        end

      send(barrier, {:enter, key, self()})

      receive do
        :barrier_release -> :ok
        :barrier_timeout -> exit(:barrier_timeout)
      after
        2_500 -> exit(:barrier_timeout)
      end

      rows =
        case key do
          :cpu_overall -> [%{"timestamp" => ts, "value" => 22.5}]
          :cpu_core -> [%{"timestamp" => ts, "value" => 35.0, "core_id" => 0}]
          :memory -> [%{"timestamp" => ts, "value" => 61.0}]
          :disk -> [%{"timestamp" => ts, "value" => 44.0}]
        end

      {:ok, %{"results" => rows, "pagination" => %{}}}
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    sections =
      SysmonMetrics.load_metric_sections(
        RecordingSRQLStub,
        [~s|device_id:"sysmon-parallel-test"|],
        :scope
      )

    assert_received {:barrier_released, [:cpu_core, :cpu_overall, :disk, :memory]}
    assert Enum.map(sections, & &1.key) == ["cpu", "memory", "disk"]
    assert Enum.all?(sections, &is_nil(&1.error))
    assert Enum.map(sections, & &1.header_value) == [22.5, 61.0, 44.0]
  end

  test "load_metric_sections isolates an exiting query without crashing sibling sections" do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)
    ts = "2026-07-18T04:05:00Z"

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      cond do
        String.contains?(query, ~s|metric_type:"sysmon.cpu"|) and String.contains?(query, "series:core_id") ->
          exit(:core_boom)

        String.contains?(query, ~s|metric_type:"sysmon.cpu"|) ->
          {:ok, %{"results" => [%{"timestamp" => ts, "value" => 12.5}]}}

        String.contains?(query, ~s|metric_type:"sysmon.memory"|) ->
          {:ok, %{"results" => [%{"timestamp" => ts, "value" => 58.0}]}}

        String.contains?(query, ~s|metric_type:"sysmon.disk"|) ->
          {:ok, %{"results" => [%{"timestamp" => ts, "value" => 41.0}]}}
      end
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    [cpu, memory, disk] =
      SysmonMetrics.load_metric_sections(
        RecordingSRQLStub,
        [~s|device_id:"sysmon-exit-isolation-test"|],
        :scope
      )

    assert cpu.key == "cpu"
    assert cpu.error == "CPU core SRQL error: :core_boom"
    assert memory.key == "memory"
    assert is_nil(memory.error)
    assert memory.header_value == 58.0
    assert disk.key == "disk"
    assert is_nil(disk.error)
    assert disk.header_value == 41.0
  end

  test "process metrics carry a per-process CPU history series for sparklines" do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)
    now = DateTime.truncate(DateTime.utc_now(), :second)
    # Several CPU samples spread across the window for one process so the
    # sparkline has a real history series; a single latest-only sample (the
    # pre-§31.1 behavior) hides process spikes.
    cpu_offsets_values = [{-480, 5.0}, {-360, 22.0}, {-240, 41.0}, {-120, 13.0}, {0, 64.0}]

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      cond do
        String.contains?(query, ~s|metric_name:"process.cpu_usage"|) ->
          cpu_rows =
            Enum.map(cpu_offsets_values, fn {offset, value} ->
              dt = now |> DateTime.shift(second: offset) |> DateTime.truncate(:second)

              %{
                "timestamp" => DateTime.to_iso8601(dt),
                "value" => value,
                "tags" => %{"pid" => "4242", "name" => "nginx", "status" => "Running"}
              }
            end)

          {:ok, %{"results" => cpu_rows, "pagination" => %{}}}

        String.contains?(query, ~s|metric_name:"process.memory_usage"|) ->
          {:ok,
           %{
             "results" => [
               %{
                 "timestamp" => DateTime.to_iso8601(now),
                 "value" => 1_048_576,
                 "tags" => %{"pid" => "4242", "name" => "nginx", "status" => "Running"}
               }
             ],
             "pagination" => %{}
           }}

        true ->
          {:ok, %{"results" => [], "pagination" => %{}}}
      end
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    [row] =
      SysmonMetrics.load_process_metrics(
        RecordingSRQLStub,
        [~s|device_id:"sysmon-process-sparkline-test"|],
        :scope
      )

    assert Map.get(row, "name") == "nginx"
    assert Map.get(row, "pid") == "4242"

    # The latest CPU sample is retained as the headline value…
    assert parse_number(Map.get(row, "cpu_usage")) == 64.0
    # …and the full history series is attached for the sparkline, time-sorted
    # ascending so the line renders oldest → newest.
    sparkline = Map.get(row, "_cpu_sparkline")
    assert is_list(sparkline) and length(sparkline) == 5
    assert Enum.map(sparkline, &elem(&1, 1)) == [5.0, 22.0, 41.0, 13.0, 64.0]

    unix_list = Enum.map(sparkline, fn {dt, _} -> DateTime.to_unix(dt, :millisecond) end)
    assert unix_list == Enum.sort(unix_list)
  end

  test "process metrics decode StarRocks JSON-string tags and preserve CNPG map parity" do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)
    older_ts = "2027-01-02T00:00:00Z"
    latest_ts = "2027-01-02T00:01:00Z"

    worker_tags_json =
      Jason.encode!(%{
        "pid" => "42",
        "name" => "worker",
        "status" => "sleep",
        "start_time" => "2027-01-01T12:00:00Z"
      })

    mixed_cpu_tags_json =
      Jason.encode!(%{
        "pid" => "77",
        "name" => "mixed-proc",
        "status" => "run"
      })

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      cond do
        String.contains?(query, ~s|metric_name:"process.cpu_usage"|) ->
          {:ok,
           %{
             "results" => [
               %{
                 "timestamp" => older_ts,
                 "value" => 12.5,
                 "tags" => worker_tags_json
               },
               %{
                 "timestamp" => latest_ts,
                 "value" => 31.0,
                 "tags" => worker_tags_json
               },
               %{
                 "timestamp" => latest_ts,
                 "value" => 18.0,
                 "tags" => mixed_cpu_tags_json
               },
               %{
                 "timestamp" => latest_ts,
                 "value" => 4.5,
                 "tags" => %{"pid" => 99, "name" => "helper", "status" => "sleep"}
               }
             ],
             "pagination" => %{}
           }}

        String.contains?(query, ~s|metric_name:"process.memory_usage"|) ->
          {:ok,
           %{
             "results" => [
               %{
                 "timestamp" => latest_ts,
                 "value" => 2_097_152,
                 "tags" => worker_tags_json
               },
               %{
                 "timestamp" => latest_ts,
                 "value" => 1_048_576,
                 "tags" => %{"pid" => 77, "name" => "mixed-proc", "status" => "run"}
               },
               %{
                 "timestamp" => latest_ts,
                 "value" => 524_288,
                 "tags" => %{"pid" => 99, "name" => "helper", "status" => "sleep"}
               }
             ],
             "pagination" => %{}
           }}

        true ->
          {:ok, %{"results" => [], "pagination" => %{}}}
      end
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    rows =
      SysmonMetrics.load_process_metrics(
        RecordingSRQLStub,
        [~s|device_id:"sysmon-process-starrocks-test"|],
        :scope
      )

    assert [worker, mixed, helper] = rows

    assert worker["name"] == "worker"
    assert worker["pid"] == "42"
    assert worker["status"] == "sleep"
    assert worker["start_time"] == "2027-01-01T12:00:00Z"
    assert parse_number(worker["cpu_usage"]) == 31.0
    assert worker["memory_usage"] == 2_097_152
    assert Enum.map(worker["_cpu_sparkline"], &elem(&1, 1)) == [12.5, 31.0]

    assert mixed["name"] == "mixed-proc"
    assert mixed["pid"] == "77"
    assert parse_number(mixed["cpu_usage"]) == 18.0
    assert mixed["memory_usage"] == 1_048_576

    assert helper["name"] == "helper"
    assert helper["pid"] == 99
    assert parse_number(helper["cpu_usage"]) == 4.5
    assert helper["memory_usage"] == 524_288
  end

  test "process metrics ignore invalid, non-object, and malformed-pid tags without raising" do
    previous_responder = Application.get_env(:serviceradar_web_ng, :sysmon_metrics_test_responder)
    ts = "2027-01-02T00:01:00Z"

    Application.put_env(:serviceradar_web_ng, :sysmon_metrics_test_responder, fn query, _opts ->
      cond do
        String.contains?(query, ~s|metric_name:"process.cpu_usage"|) ->
          {:ok,
           %{
             "results" => [
               %{"timestamp" => ts, "value" => 1.0, "tags" => "{not valid json"},
               %{"timestamp" => ts, "value" => 2.0, "tags" => ~s|["not","an","object"]|},
               %{"timestamp" => ts, "value" => 3.0, "tags" => "42"},
               %{"timestamp" => ts, "value" => 4.0, "tags" => ""},
               %{"timestamp" => ts, "value" => 5.0, "tags" => ~s|{"pid":"   ","name":"blank-pid"}|},
               %{"timestamp" => ts, "value" => 6.0, "tags" => ~s|{"pid":{},"name":"map-pid"}|},
               %{"timestamp" => ts, "value" => 7.0, "tags" => nil},
               %{
                 "timestamp" => ts,
                 "value" => 8.0,
                 "tags" => ~s|{"pid":"42","name":"worker","status":"sleep"}|
               }
             ],
             "pagination" => %{}
           }}

        String.contains?(query, ~s|metric_name:"process.memory_usage"|) ->
          {:ok, %{"results" => [], "pagination" => %{}}}

        true ->
          {:ok, %{"results" => [], "pagination" => %{}}}
      end
    end)

    on_exit(fn ->
      restore_env(:sysmon_metrics_test_responder, previous_responder)
    end)

    assert [%{"pid" => "42", "name" => "worker", "status" => "sleep"}] =
             SysmonMetrics.load_process_metrics(
               RecordingSRQLStub,
               [~s|device_id:"sysmon-process-invalid-tags-test"|],
               :scope
             )
  end

  test "core markers stay on the matching chart and host markers stay on the overview" do
    cpu = cpu_section()

    row = %{
      "time" => "2025-02-04T12:00:00Z",
      "metric_name" => "cpu.usage_percent",
      "message" => "breach confirmed after 3/3 consecutive anomalous slots",
      "anomaly_disposition" => %{"action" => "escalate"}
    }

    key =
      "v2:tag_#{Base.encode16("core_id")}=#{Base.encode16("4")}:tag_#{Base.encode16("label")}=#{Base.encode16("CPU4")}"

    rows = [
      row,
      Map.put(row, "series_key", key),
      Map.put(row, "series_key", "sysmon.cpu:host:CPU1"),
      Map.put(row, "source_identity", %{"tags" => %{"core_id" => 0}}),
      Map.put(row, "source_identity", %{"tags" => %{"core_id" => 99}})
    ]

    [%{panels: [overall, cores]}] = SysmonMetrics.annotate_metric_sections([cpu], %{anomaly_rows: rows})
    assert [%{series: nil}] = overall.assigns.annotations
    assert Enum.sort(Enum.map(cores.assigns.annotations, & &1.series)) == ~w(0 1 4)
    assert Enum.all?(cores.assigns.annotations, &(&1.label == "3 readings in a row were outside the expected range."))
  end

  test "anomaly annotations prefer the edge episode peak time over the emitted finding time" do
    start_dt = ~U[2026-06-19 12:01:00Z]
    peak_dt = ~U[2026-06-19 12:03:00Z]
    end_dt = ~U[2026-06-19 12:08:00Z]

    section = %{
      key: "cpu",
      panels: [
        %{
          id: "cpu",
          assigns: %{series_points: [{"usage_percent", []}]}
        }
      ]
    }

    row = %{
      "time" => "2026-06-19T12:05:00Z",
      "severity" => "High",
      "metric_name" => "cpu.usage_percent",
      "message" => "CPU saturation anomaly",
      "anomaly_disposition" => %{"action" => "escalate"},
      "metadata" => %{
        "finding_info" => %{
          "dimensions" => %{
            "episode_started_at_unix_nano" => DateTime.to_unix(start_dt, :nanosecond),
            "episode_ended_at_unix_nano" => DateTime.to_unix(end_dt, :nanosecond),
            "episode_peak_at_unix_nano" => DateTime.to_unix(peak_dt, :nanosecond)
          }
        },
        "source_identity" => %{"series_key" => "sysmon.cpu:host:CPU1"}
      }
    }

    [%{panels: [%{assigns: assigns}]}] =
      SysmonMetrics.annotate_metric_sections([section], %{anomaly_rows: [row]}, row)

    assert [
             %{
               dt: selected_dt,
               start_dt: selected_start_dt,
               end_dt: selected_end_dt,
               label: "Selected peak: CPU saturation anomaly",
               severity: "High",
               series: nil
             },
             %{
               dt: row_dt,
               start_dt: row_start_dt,
               end_dt: row_end_dt,
               label: "Peak: CPU saturation anomaly",
               severity: "High",
               series: nil
             }
           ] = assigns.annotations

    assert DateTime.compare(selected_dt, peak_dt) == :eq
    assert DateTime.compare(row_dt, peak_dt) == :eq
    assert DateTime.compare(selected_start_dt, start_dt) == :eq
    assert DateTime.compare(row_start_dt, start_dt) == :eq
    assert DateTime.compare(selected_end_dt, end_dt) == :eq
    assert DateTime.compare(row_end_dt, end_dt) == :eq
  end

  test "anomaly annotations fall back to emitted finding time without episode peak metadata" do
    section = %{
      key: "cpu",
      panels: [
        %{
          id: "cpu",
          assigns: %{series_points: [{"avg", []}]}
        }
      ]
    }

    row = %{
      "time" => "2026-06-19T12:05:00Z",
      "severity" => "warning",
      "metric_name" => "cpu.usage_percent",
      "message" => "CPU saturation anomaly",
      "anomaly_disposition" => %{"action" => "escalate"},
      "metadata" => %{
        "source_identity" => %{"series_key" => "sysmon.cpu:host:CPU1"}
      }
    }

    [%{panels: [%{assigns: assigns}]}] =
      SysmonMetrics.annotate_metric_sections([section], %{anomaly_rows: [row]})

    assert [
             %{
               dt: ~U[2026-06-19 12:05:00Z],
               label: "CPU saturation anomaly",
               series: nil
             }
           ] = assigns.annotations
  end

  test "seasonal annotations mark the scored hour rather than its later evaluation" do
    section = %{key: "cpu", panels: [%{id: "cpu", assigns: %{series_points: [{"Overall utilization", []}]}}]}

    row = %{
      "time" => "2026-01-08T10:20:00Z",
      "metric_context_time" => "2026-01-08T09:30:00Z",
      "metric_class" => "cpu",
      "seasonal_disposition" => %{
        "bucket_started_at" => "2026-01-08T09:00:00Z",
        "bucket_ended_at" => "2026-01-08T10:00:00Z"
      }
    }

    [%{panels: [%{assigns: assigns}]}] = SysmonMetrics.annotate_metric_sections([section], %{anomaly_rows: []}, row)

    assert [%{dt: ~U[2026-01-08 09:30:00Z], start_dt: ~U[2026-01-08 09:00:00Z], end_dt: ~U[2026-01-08 10:00:00Z]}] =
             assigns.annotations
  end

  test "CPU annotations ignore edge-only findings without central escalation" do
    section = %{
      key: "cpu",
      panels: [
        %{
          id: "cpu",
          assigns: %{series_points: [{"avg", []}]}
        }
      ]
    }

    row = %{
      "time" => "2026-06-19T12:05:00Z",
      "severity" => "warning",
      "metric_name" => "cpu.usage_percent",
      "message" => "CPU edge spike without central disposition",
      "metadata" => %{
        "source_identity" => %{"series_key" => "sysmon.cpu:host:CPU1"}
      }
    }

    [%{panels: [%{assigns: assigns}]}] =
      SysmonMetrics.annotate_metric_sections([section], %{anomaly_rows: [row]})

    assert Map.get(assigns, :annotations, []) == []
  end

  defp owner_pid do
    case Process.get(:"$callers") do
      [_ | _] = callers -> List.last(callers)
      _ -> self()
    end
  end

  defp start_barrier(expected_count, notify_pid) do
    spawn_link(fn -> barrier_loop(expected_count, notify_pid, []) end)
  end

  defp barrier_loop(expected_count, notify_pid, waiting) do
    receive do
      {:enter, key, from} ->
        waiting = [{key, from} | waiting]

        if length(waiting) == expected_count do
          keys = waiting |> Enum.map(&elem(&1, 0)) |> Enum.sort()
          Enum.each(waiting, fn {_key, pid} -> send(pid, :barrier_release) end)
          send(notify_pid, {:barrier_released, keys})
        else
          barrier_loop(expected_count, notify_pid, waiting)
        end
    after
      2_000 ->
        Enum.each(waiting, fn {_key, pid} -> send(pid, :barrier_timeout) end)
        send(notify_pid, {:barrier_timeout, Enum.map(waiting, &elem(&1, 0))})
    end
  end

  defp parse_number(value) when is_number(value), do: value * 1.0
  defp parse_number(_), do: nil

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
