defmodule ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigrationTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigration
  alias ServiceRadar.Jobs.MigrateStarRocksTraceTablesWorker

  @moduletag :db_free

  @today ~D[2026-06-15]
  @now DateTime.new!(@today, ~T[12:00:00], "Etc/UTC")
  @span_columns ~w(trace_id span_id timestamp parent_span_id name kind start_time_unix_nano
                   end_time_unix_nano service_name status_code created_at)

  # A stateful warehouse model covering tables_config, columns, materialized_views,
  # hourly span listings, backfill copies, catch-up anti-joins, summary derivation
  # bounds/writes/coverage checks, SWAP, ALTER retention, and DROP.
  defp start_warehouse(tables, opts \\ []) do
    {:ok, agent} =
      Agent.start_link(fn ->
        %{
          tables: tables,
          sent: [],
          events: [],
          watermark: nil,
          catch_up_counts: Keyword.get(opts, :catch_up_counts, [0]),
          post_swap_catch_up_counts: Keyword.get(opts, :post_swap_catch_up_counts, [0]),
          on_sql: Keyword.get(opts, :on_sql),
          fail_on_sql: Keyword.get(opts, :fail_on_sql),
          clock_ms: 1_000
        }
      end)

    agent
  end

  defp legacy_spans(hours) do
    %{
      partition_key: "`timestamp`",
      sort_key: "`trace_id`, `timestamp`",
      primary_key: "`trace_id`, `span_id`, `timestamp`",
      columns: @span_columns,
      hours: hours,
      live_partitions: 365
    }
  end

  defp partitioned_spans(hours) do
    %{
      partition_key: "`timestamp`",
      sort_key: "`timestamp`, `trace_id`",
      primary_key: "`trace_id`, `span_id`, `timestamp`",
      columns: @span_columns,
      hours: hours,
      live_partitions: 365
    }
  end

  defp legacy_summaries do
    %{
      partition_key: "",
      sort_key: "`timestamp`",
      primary_key: "`trace_id`",
      columns: ~w(trace_id timestamp span_count error_count refreshed_at),
      hours: [],
      live_partitions: nil
    }
  end

  defp partitioned_summaries(live \\ 365) do
    %{
      partition_key: "`day`",
      sort_key: "`timestamp`",
      primary_key: "`trace_id`, `day`",
      columns: ~w(trace_id day timestamp span_count error_count refreshed_at created_at),
      hours: [],
      live_partitions: live
    }
  end

  defp view(refresh), do: %{refresh: refresh}

  defp run_migration(agent, overrides \\ []) do
    base_opts = [
      query: fn sql -> Agent.get_and_update(agent, &answer(&1, sql)) end,
      database: "warehouse",
      replication_num: 1,
      migrations: Schema.migrations(),
      retention_days: 7,
      throttle_ms: 10,
      sleep: fn ms ->
        Agent.update(agent, &%{&1 | events: &1.events ++ [{:sleep, ms}]})
      end,
      now_fn: fn -> @now end,
      monotonic_ms: fn -> Agent.get(agent, & &1.clock_ms) end,
      try_lock: fn fun -> fun.(fn -> :ok end) end,
      with_summary_lock: fn fun ->
        Agent.update(agent, &%{&1 | events: &1.events ++ [:summary_lock_acquired]})

        case fun.(fn wm ->
               Agent.update(
                 agent,
                 &%{&1 | watermark: wm, events: &1.events ++ [{:watermark, wm}]}
               )

               {:ok, wm}
             end) do
          {:ok, _} = ok ->
            Agent.update(agent, &%{&1 | events: &1.events ++ [:summary_lock_committed]})
            ok

          {:error, _} = err ->
            Agent.update(
              agent,
              &%{&1 | watermark: nil, events: &1.events ++ [:summary_lock_rolled_back]}
            )

            err
        end
      end,
      write_gate: %{
        pause_cluster: fn ms ->
          Agent.update(agent, &%{&1 | events: &1.events ++ [{:pause, ms}]})
          :ok
        end,
        drain_cluster: fn ms ->
          Agent.update(agent, &%{&1 | events: &1.events ++ [{:drain, ms}]})
          :ok
        end,
        resume_cluster: fn ->
          Agent.update(agent, &%{&1 | events: &1.events ++ [:resume]})
          :ok
        end
      },
      forget_layout_cluster: fn ->
        Agent.update(agent, &%{&1 | events: &1.events ++ [:forget_layout]})
        :ok
      end
    ]

    TraceTableOnlineMigration.run(Keyword.merge(base_opts, overrides))
  end

  defp state_of(agent), do: Agent.get(agent, & &1)

  defp ok(rows \\ [], num_rows \\ 0), do: {:ok, %{columns: [], rows: rows, num_rows: num_rows}}

  defp day_offset(sql) do
    bound =
      ~r/WHERE `\w+` >= (?:DATE_(ADD|SUB)\()?date_trunc\('day', UTC_TIMESTAMP\(\)\)(?:, INTERVAL (\d+) DAY\))?/

    case Regex.run(bound, sql) do
      [_] -> 0
      [_, "ADD", days] -> String.to_integer(days)
      [_, "SUB", days] -> -String.to_integer(days)
    end
  end

  defp answer(state, sql) do
    state = maybe_run_hook(state, sql)

    case maybe_fail_sql(state, sql) do
      {:error, _} = err ->
        {err, record_sent(state, sql)}

      :ok ->
        answer_sql(state, sql)
    end
  end

  defp maybe_fail_sql(%{fail_on_sql: fun} = state, sql) when is_function(fun, 2),
    do: fun.(state, sql)

  defp maybe_fail_sql(_state, _sql), do: :ok

  defp answer_sql(state, sql) do
    cond do
      String.starts_with?(sql, "SELECT TABLE_NAME, PARTITION_KEY, SORT_KEY, PRIMARY_KEY") ->
        rows =
          for {name, t} <- state.tables, Map.has_key?(t, :primary_key) do
            [name, t.partition_key, t.sort_key, t.primary_key]
          end

        {ok(rows), state}

      String.starts_with?(sql, "SELECT COLUMN_NAME") ->
        [_, table] = Regex.run(~r/table_name = '(\w+)'/, sql)
        {ok(Enum.map(state.tables[table].columns, &[&1])), state}

      String.starts_with?(sql, "SELECT TABLE_NAME, REFRESH_TYPE") ->
        rows = for {name, %{refresh: refresh}} <- state.tables, do: [name, refresh]
        {ok(rows), state}

      String.starts_with?(
        sql,
        "SELECT /*+ SET_VAR(query_timeout = 14400) */ DISTINCT date_trunc('hour'"
      ) ->
        [_, table] = Regex.run(~r/FROM warehouse\.(\w+) /, sql)
        day = @today |> Date.add(day_offset(sql)) |> Date.to_iso8601()

        hours =
          state.tables[table].hours
          |> Enum.filter(&String.starts_with?(&1, day))
          |> Enum.uniq()
          |> Enum.sort(:desc)
          |> Enum.map(&[&1])

        {ok(hours), state}

      String.starts_with?(sql, "SELECT DISTINCT date_trunc('hour', `timestamp`) FROM ") ->
        [_, table] = Regex.run(~r/FROM warehouse\.(\w+) /, sql)

        hours =
          state.tables[table].hours
          |> Enum.uniq()
          |> Enum.sort(:desc)
          |> Enum.map(&[&1])

        {ok(hours), state}

      sql =~ ~r/SELECT date_trunc\('day', `timestamp`\), MIN\(`timestamp`\), MAX\(`timestamp`\)/ ->
        [_, table] = Regex.run(~r/FROM warehouse\.(\w+)/, sql)
        [_, day_str] = Regex.run(~r/`timestamp` >= '(\d{4}-\d{2}-\d{2}) 00:00:00/, sql)

        matched =
          state.tables[table].hours
          |> Enum.filter(&String.starts_with?(&1, day_str))
          |> Enum.sort()

        rows =
          case matched do
            [] -> []
            hours -> [["#{day_str} 00:00:00", hd(hours), List.last(hours)]]
          end

        {ok(rows), record_sent(state, sql)}

      sql =~ ~r/SELECT 1 FROM cand\s+WHERE NOT/i ->
        {ok([]), record_sent(state, sql)}

      true ->
        state = record_sent(state, sql)
        apply_mutation(state, sql)
    end
  end

  defp maybe_run_hook(%{on_sql: fun} = state, sql) when is_function(fun, 2), do: fun.(state, sql)
  defp maybe_run_hook(state, _sql), do: state

  defp record_sent(state, sql) do
    first_line = sql |> String.trim_leading() |> String.split("\n") |> hd() |> String.trim()
    %{state | sent: state.sent ++ [first_line]}
  end

  defp apply_mutation(state, sql) do
    cond do
      match = Regex.run(~r/^CREATE TABLE IF NOT EXISTS warehouse\.(\w+__migrate) \(/, sql) ->
        [_, staging] = match

        live =
          case Regex.run(~r/"partition_live_number"\s*=\s*"(\d+)"/, sql) do
            [_, n] -> String.to_integer(n)
            _ -> nil
          end

        table_state =
          if staging == "otel_traces__migrate" do
            %{partitioned_spans([]) | live_partitions: live}
          else
            partitioned_summaries(live)
          end

        {ok(), %{state | tables: Map.put_new(state.tables, staging, table_state)}}

      sql =~ ~r/^INSERT INTO warehouse\.otel_traces__migrate .*LEFT ANTI JOIN/s ->
        [_, hour] = Regex.run(~r/WHERE o\.`timestamp` >= '([^']+)'/, sql)
        {count, rest} = pop_catch_up_count(state.catch_up_counts)

        state =
          if count > 0 do
            update_in(state.tables["otel_traces__migrate"].hours, &Enum.uniq([hour | &1]))
          else
            state
          end

        state =
          %{
            state
            | catch_up_counts: rest,
              events: state.events ++ [{:catch_up, "otel_traces__migrate", hour, count}]
          }

        {ok([], count), state}

      sql =~ ~r/^INSERT INTO warehouse\.otel_traces .*LEFT ANTI JOIN/s ->
        [_, hour] = Regex.run(~r/WHERE o\.`timestamp` >= '([^']+)'/, sql)
        {count, rest} = pop_catch_up_count(state.post_swap_catch_up_counts)

        state =
          if count > 0 do
            state
            |> update_in([:tables, "otel_traces", :hours], &Enum.uniq([hour | &1]))
            |> Map.update!(:events, &(&1 ++ [{:post_swap_catch_up, hour, count}]))
          else
            state
          end

        {ok([], count), %{state | post_swap_catch_up_counts: rest}}

      sql =~ ~r/^INSERT INTO warehouse\.otel_traces__migrate / ->
        [_, hour] = Regex.run(~r/WHERE `timestamp` >= '([^']+)'/, sql)

        state =
          update_in(state.tables["otel_traces__migrate"].hours, &Enum.uniq([hour | &1]))

        {ok([], 10), state}

      sql =~ ~r/^\s*INSERT INTO warehouse\.otel_trace_summaries__migrate / ->
        [_, day_str] = Regex.run(~r/`timestamp` >= '(\d{4}-\d{2}-\d{2}) 00:00:00/, sql)
        state = %{state | events: state.events ++ [{:derive_day, day_str}]}
        {ok([], 1), state}

      sql =~ ~r/^\s*INSERT INTO warehouse\.otel_trace_summaries / ->
        [_, day_str] = Regex.run(~r/`timestamp` >= '(\d{4}-\d{2}-\d{2}) 00:00:00/, sql)
        state = %{state | events: state.events ++ [{:post_swap_derive_day, day_str}]}
        {ok([], 1), state}

      match = Regex.run(~r/^ALTER TABLE warehouse\.(\w+) SWAP WITH (\w+)$/, sql) ->
        [_, a, b] = match
        tables = %{state.tables | a => state.tables[b], b => state.tables[a]}
        state = %{state | tables: tables, events: state.events ++ [{:swap, a, b}]}
        {ok(), state}

      match = Regex.run(~r/^DROP TABLE IF EXISTS warehouse\.(\w+) FORCE$/, sql) ->
        [_, name] = match

        state = %{
          state
          | tables: Map.delete(state.tables, name),
            events: state.events ++ [{:drop_table, name}]
        }

        {ok(), state}

      match = Regex.run(~r/^DROP MATERIALIZED VIEW IF EXISTS warehouse\.(\w+)$/, sql) ->
        [_, view_name] = match
        state = %{state | tables: Map.delete(state.tables, view_name)}
        {ok(), %{state | events: state.events ++ [{:drop_view, view_name}]}}

      match = Regex.run(~r/^CREATE MATERIALIZED VIEW IF NOT EXISTS warehouse\.(\w+)\b/s, sql) ->
        [_, view_name] = match
        refresh = if sql =~ ~r/REFRESH DEFERRED MANUAL/i, do: "MANUAL", else: "ASYNC"
        {ok(), %{state | tables: Map.put(state.tables, view_name, view(refresh))}}

      match = Regex.run(~r/^ALTER MATERIALIZED VIEW warehouse\.(\w+)\s+REFRESH ASYNC/i, sql) ->
        [_, view_name] = match
        {ok(), %{state | tables: Map.put(state.tables, view_name, view("ASYNC"))}}

      match =
          Regex.run(
            ~r/^ALTER TABLE warehouse\.(\w+) SET \("partition_live_number" = "(\d+)"\)$/,
            sql
          ) ->
        [_, table, days] = match

        state = put_in(state.tables[table].live_partitions, String.to_integer(days))

        {ok(), state}

      true ->
        {ok(), state}
    end
  end

  defp pop_catch_up_count([]), do: {0, []}
  defp pop_catch_up_count([h]), do: {h, [0]}
  defp pop_catch_up_count([h | t]), do: {h, t}

  describe "warehouse-state classification and no-op" do
    test "returns {:ok, :already_partitioned} without issuing DDL or pausing writers" do
      agent =
        start_warehouse(%{
          "otel_traces" => partitioned_spans(["2026-06-15 10:00:00"]),
          "otel_trace_summaries" => partitioned_summaries(),
          "traces_stats_5m" => view("ASYNC"),
          "spans_red_1h" => view("ASYNC")
        })

      assert {:ok, :already_partitioned} = run_migration(agent)

      s = state_of(agent)
      assert s.sent == []
      assert s.events == []
    end

    test "returns {:error, :migration_in_progress} when the advisory lock is busy" do
      agent =
        start_warehouse(%{
          "otel_traces" => legacy_spans(["2026-06-15 10:00:00"]),
          "otel_trace_summaries" => legacy_summaries()
        })

      assert {:error, :migration_in_progress} =
               run_migration(agent, try_lock: fn _fun -> :busy end)

      assert state_of(agent).sent == []
    end
  end

  describe "full online migration" do
    test "backfills throttled hours, derives days ascending, pauses & swaps in order, restores rollups, and cleans up" do
      hours = [
        "2026-06-15 10:00:00",
        "2026-06-14 23:00:00",
        "2026-06-13 08:00:00"
      ]

      agent =
        start_warehouse(
          %{
            "otel_traces" => legacy_spans(hours),
            "otel_trace_summaries" => legacy_summaries(),
            "traces_stats_5m" => view("ASYNC"),
            "spans_red_1h" => view("ASYNC")
          },
          catch_up_counts: [0]
        )

      assert {:ok, :migrated} = run_migration(agent, retention_days: 14, throttle_ms: 25)

      s = state_of(agent)

      # Canonical tables are now partitioned with configured retention; staging tables dropped.
      assert s.tables["otel_traces"].sort_key == "`timestamp`, `trace_id`"
      assert s.tables["otel_trace_summaries"].primary_key == "`trace_id`, `day`"
      assert s.tables["otel_trace_summaries"].live_partitions == 14
      refute Map.has_key?(s.tables, "otel_traces__migrate")
      refute Map.has_key?(s.tables, "otel_trace_summaries__migrate")

      # Rollups restored with ASYNC refresh schedule.
      assert s.tables["traces_stats_5m"].refresh == "ASYNC"
      assert s.tables["spans_red_1h"].refresh == "ASYNC"

      # Throttled between the 3 backfill hours (2 sleeps).
      assert Enum.count(s.events, &(&1 == {:sleep, 25})) == 2

      # Summaries derived in ascending event-time day order.
      derived_days = for {:derive_day, d} <- s.events, do: d
      assert Enum.take(derived_days, 3) == ["2026-06-13", "2026-06-14", "2026-06-15"]

      # Cutover ordering: summary lock -> pause -> drain -> drop rollups ->
      # swap spans -> swap summaries -> forget -> watermark -> resume -> commit.
      cutover_events =
        Enum.filter(s.events, fn
          :summary_lock_acquired -> true
          {:pause, _} -> true
          {:drain, _} -> true
          {:drop_view, _} -> true
          {:swap, _, _} -> true
          :forget_layout -> true
          {:watermark, _} -> true
          :resume -> true
          :summary_lock_committed -> true
          _ -> false
        end)

      assert [
               :summary_lock_acquired,
               {:pause, 15_000},
               {:drain, 5_000},
               {:drop_view, "traces_stats_5m"},
               {:drop_view, "spans_red_1h"},
               {:swap, "otel_traces", "otel_traces__migrate"},
               {:swap, "otel_trace_summaries", "otel_trace_summaries__migrate"},
               :forget_layout,
               {:watermark, watermark},
               :resume,
               :summary_lock_committed,
               :forget_layout
             ] = cutover_events

      assert DateTime.compare(watermark, DateTime.shift(@now, second: -30)) == :eq
    end
  end

  describe "resumability from warehouse state" do
    test "resumes partial backfill without re-copying already-present hours" do
      agent =
        start_warehouse(%{
          "otel_traces" => legacy_spans(["2026-06-15 10:00:00", "2026-06-14 09:00:00"]),
          "otel_trace_summaries" => legacy_summaries(),
          "otel_traces__migrate" => partitioned_spans(["2026-06-15 10:00:00"]),
          "otel_trace_summaries__migrate" => partitioned_summaries(7),
          "traces_stats_5m" => view("ASYNC"),
          "spans_red_1h" => view("ASYNC")
        })

      assert {:ok, :migrated} = run_migration(agent)

      # Only the missing hour (2026-06-14 09:00:00) was copied in backfill (no LEFT ANTI JOIN).
      backfill_inserts =
        Enum.filter(state_of(agent).sent, fn line ->
          String.starts_with?(line, "INSERT INTO warehouse.otel_traces__migrate") and
            not String.contains?(line, "LEFT ANTI JOIN")
        end)

      assert length(backfill_inserts) == 1
      assert hd(backfill_inserts) =~ "2026-06-14 09:00:00"
    end

    test "runs pass-1 full-retention anti-join on resumed backfill even when max_catch_up_passes is 0" do
      agent =
        start_warehouse(
          %{
            "otel_traces" => legacy_spans(["2026-06-15 10:00:00", "2026-06-14 09:00:00"]),
            "otel_trace_summaries" => legacy_summaries(),
            "otel_traces__migrate" => partitioned_spans(["2026-06-15 10:00:00"]),
            "otel_trace_summaries__migrate" => partitioned_summaries(7),
            "traces_stats_5m" => view("ASYNC"),
            "spans_red_1h" => view("ASYNC")
          },
          catch_up_counts: [5, 0]
        )

      assert {:ok, :migrated} = run_migration(agent, max_catch_up_passes: 0)

      events = state_of(agent).events
      pause_idx = Enum.find_index(events, &match?({:pause, _}, &1))
      assert is_integer(pause_idx)
      pre_pause = Enum.take(events, pause_idx)

      assert {:catch_up, "otel_traces__migrate", "2026-06-15 10:00:00", 5} in pre_pause
      assert {:catch_up, "otel_traces__migrate", "2026-06-14 09:00:00", 0} in pre_pause
    end

    test "resumes interrupted migration between swap 1 and swap 2 (:finish_swap)" do
      agent =
        start_warehouse(%{
          "otel_traces" => partitioned_spans(["2026-06-15 10:00:00"]),
          "otel_trace_summaries" => legacy_summaries(),
          "otel_traces__migrate" => legacy_spans(["2026-06-15 10:00:00"]),
          "otel_trace_summaries__migrate" => partitioned_summaries(7)
        })

      assert {:ok, :migrated} = run_migration(agent, retention_days: 7)

      s = state_of(agent)
      assert s.tables["otel_traces"].sort_key == "`timestamp`, `trace_id`"
      assert s.tables["otel_trace_summaries"].primary_key == "`trace_id`, `day`"
      refute Map.has_key?(s.tables, "otel_traces__migrate")
      refute Map.has_key?(s.tables, "otel_trace_summaries__migrate")
      assert s.tables["traces_stats_5m"].refresh == "ASYNC"
      assert s.tables["spans_red_1h"].refresh == "ASYNC"

      swaps = for {:swap, a, b} <- s.events, do: {a, b}
      assert swaps == [{"otel_trace_summaries", "otel_trace_summaries__migrate"}]
      assert s.watermark
    end

    test "resumes post-swap cleanup without pausing writers or re-swapping" do
      agent =
        start_warehouse(%{
          "otel_traces" => partitioned_spans(["2026-06-15 10:00:00"]),
          "otel_trace_summaries" => partitioned_summaries(365),
          "otel_traces__migrate" => legacy_spans(["2026-06-15 10:00:00"]),
          "otel_trace_summaries__migrate" => legacy_summaries()
        })

      assert {:ok, :migrated} = run_migration(agent, retention_days: 21)

      s = state_of(agent)
      assert s.tables["otel_trace_summaries"].live_partitions == 21
      refute Map.has_key?(s.tables, "otel_traces__migrate")
      refute Map.has_key?(s.tables, "otel_trace_summaries__migrate")
      assert s.tables["traces_stats_5m"].refresh == "ASYNC"
      assert s.tables["spans_red_1h"].refresh == "ASYNC"
      refute Enum.any?(s.events, &match?({:pause, _}, &1))
      refute Enum.any?(s.events, &match?({:swap, _, _}, &1))
    end

    test "catches up late spans from swapped-out otel_traces__migrate before dropping it on full migration and resume" do
      agent =
        start_warehouse(
          %{
            "otel_traces" => legacy_spans(["2026-06-15 10:00:00"]),
            "otel_trace_summaries" => legacy_summaries(),
            "traces_stats_5m" => view("ASYNC"),
            "spans_red_1h" => view("ASYNC")
          },
          post_swap_catch_up_counts: [3]
        )

      assert {:ok, :migrated} = run_migration(agent)

      s = state_of(agent)
      refute Map.has_key?(s.tables, "otel_traces__migrate")

      catch_up_idx =
        Enum.find_index(s.events, &(&1 == {:post_swap_catch_up, "2026-06-15 10:00:00", 3}))

      derive_idx = Enum.find_index(s.events, &(&1 == {:post_swap_derive_day, "2026-06-15"}))
      drop_idx = Enum.find_index(s.events, &(&1 == {:drop_table, "otel_traces__migrate"}))

      assert is_integer(catch_up_idx)
      assert is_integer(derive_idx)
      assert is_integer(drop_idx)
      assert catch_up_idx < derive_idx and derive_idx < drop_idx

      resume_agent =
        start_warehouse(
          %{
            "otel_traces" => partitioned_spans(["2026-06-15 10:00:00"]),
            "otel_trace_summaries" => partitioned_summaries(7),
            "otel_traces__migrate" => legacy_spans(["2026-06-15 10:00:00"]),
            "otel_trace_summaries__migrate" => legacy_summaries()
          },
          post_swap_catch_up_counts: [2]
        )

      assert {:ok, :migrated} = run_migration(resume_agent)

      rs = state_of(resume_agent)
      assert {:post_swap_catch_up, "2026-06-15 10:00:00", 2} in rs.events
      assert {:post_swap_derive_day, "2026-06-15"} in rs.events
      refute Map.has_key?(rs.tables, "otel_traces__migrate")
    end

    test "resumes post-swap cleanup cleanly when otel_traces__migrate was already dropped" do
      agent =
        start_warehouse(%{
          "otel_traces" => partitioned_spans(["2026-06-15 10:00:00"]),
          "otel_trace_summaries" => partitioned_summaries(7),
          "otel_trace_summaries__migrate" => legacy_summaries()
        })

      assert {:ok, :migrated} = run_migration(agent)

      s = state_of(agent)
      refute Map.has_key?(s.tables, "otel_trace_summaries__migrate")
      assert s.tables["traces_stats_5m"].refresh == "ASYNC"
      assert s.tables["spans_red_1h"].refresh == "ASYNC"
    end
  end

  describe "pause bound abort" do
    test "aborts cleanly without swapping, resumes writers, and leaves legacy authoritative when drain exceeds pause bound" do
      agent =
        start_warehouse(%{
          "otel_traces" => legacy_spans(["2026-06-15 10:00:00"]),
          "otel_trace_summaries" => legacy_summaries(),
          "traces_stats_5m" => view("ASYNC"),
          "spans_red_1h" => view("ASYNC")
        })

      write_gate = %{
        pause_cluster: fn ms ->
          Agent.update(agent, &%{&1 | events: &1.events ++ [{:pause, ms}]})
          :ok
        end,
        drain_cluster: fn _ms -> {:error, :pause_bound_exceeded} end,
        resume_cluster: fn ->
          Agent.update(agent, &%{&1 | events: &1.events ++ [:resume]})
          :ok
        end
      }

      assert {:error, :pause_bound_exceeded} =
               run_migration(agent, write_gate: write_gate, pause_bound_ms: 5_000)

      s = state_of(agent)
      # Legacy tables remain untouched and authoritative; rollups not dropped.
      assert s.tables["otel_traces"].sort_key == "`trace_id`, `timestamp`"
      assert s.tables["otel_trace_summaries"].primary_key == "`trace_id`"
      assert s.tables["traces_stats_5m"].refresh == "ASYNC"
      assert s.tables["spans_red_1h"].refresh == "ASYNC"
      assert s.watermark == nil
      assert :resume in s.events
      assert :summary_lock_rolled_back in s.events
      refute Enum.any?(s.events, &match?({:swap, _, _}, &1))

      # A subsequent retry resumes from the already-backfilled staging tables and succeeds.
      assert {:ok, :migrated} = run_migration(agent)
      assert state_of(agent).tables["otel_traces"].sort_key == "`timestamp`, `trace_id`"
    end

    test "aborts cleanly without swapping when final catch-up consumes the pause budget" do
      agent =
        start_warehouse(
          %{
            "otel_traces" => legacy_spans(["2026-06-15 10:00:00"]),
            "otel_trace_summaries" => legacy_summaries(),
            "traces_stats_5m" => view("ASYNC"),
            "spans_red_1h" => view("ASYNC")
          },
          on_sql: fn state, sql ->
            # Advance synthetic monotonic clock past the pause bound during final catch-up.
            if String.starts_with?(sql, "SELECT DISTINCT date_trunc('hour', `timestamp`) FROM ") do
              %{state | clock_ms: state.clock_ms + 20_000}
            else
              state
            end
          end
        )

      assert {:error, :pause_bound_exceeded} = run_migration(agent, pause_bound_ms: 15_000)

      s = state_of(agent)
      assert s.tables["otel_traces"].sort_key == "`trace_id`, `timestamp`"
      assert s.tables["otel_trace_summaries"].primary_key == "`trace_id`"
      assert :resume in s.events
      assert :summary_lock_rolled_back in s.events
      refute Enum.any?(s.events, &match?({:swap, _, _}, &1))
    end

    test "re-checks pause deadline after dropping views, aborts without swapping, and restores rollups" do
      agent =
        start_warehouse(
          %{
            "otel_traces" => legacy_spans(["2026-06-15 10:00:00"]),
            "otel_trace_summaries" => legacy_summaries(),
            "traces_stats_5m" => view("ASYNC"),
            "spans_red_1h" => view("ASYNC")
          },
          on_sql: fn state, sql ->
            if sql == "DROP MATERIALIZED VIEW IF EXISTS warehouse.spans_red_1h" do
              %{state | clock_ms: state.clock_ms + 20_000}
            else
              state
            end
          end
        )

      assert {:error, :pause_bound_exceeded} = run_migration(agent, pause_bound_ms: 15_000)

      s = state_of(agent)
      assert s.tables["otel_traces"].sort_key == "`trace_id`, `timestamp`"
      assert s.tables["otel_trace_summaries"].primary_key == "`trace_id`"
      assert s.tables["traces_stats_5m"].refresh == "ASYNC"
      assert s.tables["spans_red_1h"].refresh == "ASYNC"
      assert :resume in s.events
      assert :summary_lock_rolled_back in s.events
      refute Enum.any?(s.events, &match?({:swap, _, _}, &1))
    end

    test "restores rollups on legacy tables when swap 1 fails after drop_views" do
      agent =
        start_warehouse(
          %{
            "otel_traces" => legacy_spans(["2026-06-15 10:00:00"]),
            "otel_trace_summaries" => legacy_summaries(),
            "traces_stats_5m" => view("ASYNC"),
            "spans_red_1h" => view("ASYNC")
          },
          fail_on_sql: fn _state, sql ->
            if sql == "ALTER TABLE warehouse.otel_traces SWAP WITH otel_traces__migrate" do
              {:error, {:starrocks_mysql, "swap rejected"}}
            else
              :ok
            end
          end
        )

      assert {:error, {:starrocks_mysql, "swap rejected"}} = run_migration(agent)

      s = state_of(agent)
      assert s.tables["otel_traces"].sort_key == "`trace_id`, `timestamp`"
      assert s.tables["otel_trace_summaries"].primary_key == "`trace_id`"
      assert s.tables["traces_stats_5m"].refresh == "ASYNC"
      assert s.tables["spans_red_1h"].refresh == "ASYNC"
      assert :resume in s.events
      assert :summary_lock_rolled_back in s.events
      refute Enum.any?(s.events, &match?({:swap, _, _}, &1))
    end
  end

  describe "MigrateStarRocksTraceTablesWorker.parse_opts/1" do
    test "parses valid integer tuning overrides and ignores retention_days and invalid values" do
      opts =
        MigrateStarRocksTraceTablesWorker.parse_opts(%{
          "throttle_ms" => 0,
          "catch_up_threshold" => 250,
          "max_catch_up_passes" => 5,
          "pause_bound_ms" => 10_000,
          "drain_timeout_ms" => 3_000,
          "retention_days" => 30,
          "unknown_key" => 999
        })

      assert Keyword.get(opts, :throttle_ms) == 0
      assert Keyword.get(opts, :catch_up_threshold) == 250
      assert Keyword.get(opts, :max_catch_up_passes) == 5
      assert Keyword.get(opts, :pause_bound_ms) == 10_000
      assert Keyword.get(opts, :drain_timeout_ms) == 3_000
      refute Keyword.has_key?(opts, :retention_days)
      refute Keyword.has_key?(opts, :unknown_key)

      rejected =
        MigrateStarRocksTraceTablesWorker.parse_opts(%{
          "throttle_ms" => -1,
          "max_catch_up_passes" => 0,
          "pause_bound_ms" => 0,
          "retention_days" => 30,
          "drain_timeout_ms" => "5000"
        })

      assert rejected == []
    end
  end
end
