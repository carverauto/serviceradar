defmodule ServiceRadar.Analytics.StarRocks.PartitionRebuildTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Analytics.StarRocks.PartitionRebuild
  alias ServiceRadar.Analytics.StarRocks.Retention
  alias ServiceRadar.Analytics.StarRocks.Schema

  @moduletag :db_free

  @migrations Schema.build([
                {"0001_flows.sql",
                 """
                 CREATE TABLE IF NOT EXISTS serviceradar.flows (
                   id VARCHAR(64) NOT NULL,
                   `time` DATETIME NOT NULL,
                   bytes BIGINT,
                   app VARCHAR(64)
                 )
                 PRIMARY KEY (id, `time`)
                 PARTITION BY date_trunc('day', `time`)
                 DISTRIBUTED BY HASH(id) BUCKETS 16
                 PROPERTIES ("replication_num" = "3", "partition_live_number" = "90");
                 """},
                {"0002_metrics.sql",
                 """
                 CREATE TABLE IF NOT EXISTS serviceradar.metrics (
                   `timestamp` DATETIME NOT NULL,
                   series VARCHAR(64) NOT NULL,
                   value DOUBLE
                 )
                 PRIMARY KEY (`timestamp`, series)
                 PARTITION BY date_trunc('day', `timestamp`)
                 DISTRIBUTED BY HASH(series) BUCKETS 16
                 PROPERTIES ("replication_num" = "3", "partition_live_number" = "90");
                 """},
                {"0003_metrics_hourly.sql",
                 """
                 CREATE MATERIALIZED VIEW IF NOT EXISTS serviceradar.metrics_hourly
                 PARTITION BY day
                 DISTRIBUTED BY HASH(series) BUCKETS 8
                 REFRESH ASYNC
                 PROPERTIES ("replication_num" = "3")
                 AS
                 SELECT date_trunc('day', `timestamp`) AS day, series, SUM(value) AS value
                 FROM serviceradar.metrics
                 GROUP BY date_trunc('day', `timestamp`), series;
                 """}
              ])

  # A warehouse reduced to what the rebuild asks of one: which tables exist and
  # whether they are partitioned, their columns, the hours they hold, and a log
  # of what it was sent. CREATE, SWAP, the per-hour copy and DROP all act on that
  # state, so a second run sees what the first one left behind.
  defp start_warehouse(tables) do
    {:ok, agent} = Agent.start_link(fn -> %{tables: tables, sent: [], fail_on: nil} end)
    agent
  end

  # Held hours, as `YYYY-MM-DD HH:00:00`. A bare date stands for its first hour.
  defp old(columns, held), do: %{kind: :unpartitioned, columns: columns, hours: hours(held)}
  defp new(columns, held), do: %{kind: :partitioned, columns: columns, hours: hours(held)}

  # A partitioned table and the sort key information_schema reports for it.
  defp sorted(columns, held, sort_key), do: Map.put(new(columns, held), :sort_key, sort_key)

  # A rollup and the refresh type information_schema reports for it.
  defp view(refresh), do: Map.put(new([], []), :refresh, refresh)

  defp hours(held), do: Enum.map(held, &if(byte_size(&1) == 10, do: "#{&1} 00:00:00", else: &1))

  defp run(agent, overrides \\ %{}) do
    %{
      query: fn sql -> Agent.get_and_update(agent, &answer(&1, sql)) end,
      database: "warehouse",
      replication_num: 1,
      migrations: @migrations,
      sleep: fn ms -> Agent.update(agent, &%{&1 | sent: &1.sent ++ ["sleep #{ms}"]}) end,
      retention_days: [{"flows", 90}]
    }
    |> Map.merge(overrides)
    |> PartitionRebuild.run()
  end

  defp sent(agent), do: Agent.get(agent, & &1.sent)
  defp clear(agent), do: Agent.update(agent, &%{&1 | sent: []})
  defp tables(agent), do: Agent.get(agent, & &1.tables)
  defp kinds(agent), do: Map.new(tables(agent), fn {name, table} -> {name, table.kind} end)

  defp ok(rows \\ []), do: {:ok, %{columns: [], rows: rows}}

  # The warehouse's clock: every fixture hour lies within a few days before it.
  @today ~D[2025-01-10]

  # The day an hour listing reads, in days from today: the midnight its lower
  # bound names, as `date_trunc('day', UTC_TIMESTAMP())` moved by an interval.
  defp day_offset(sql) do
    bound =
      ~r/WHERE `\w+` >= (?:DATE_(ADD|SUB)\()?date_trunc\('day', UTC_TIMESTAMP\(\)\)(?:, INTERVAL (\d+) DAY\))?/

    case Regex.run(bound, sql) do
      [_] -> 0
      [_, "ADD", days] -> String.to_integer(days)
      [_, "SUB", days] -> -String.to_integer(days)
    end
  end

  defp answer(state, "SELECT TABLE_NAME, PARTITION_KEY, SORT_KEY" <> _) do
    rows =
      Enum.map(state.tables, fn {name, table} ->
        [name, if(table.kind == :partitioned, do: "`time`", else: ""), Map.get(table, :sort_key)]
      end)

    {ok(rows), state}
  end

  defp answer(state, "SELECT COLUMN_NAME" <> _ = sql) do
    [_, table] = Regex.run(~r/table_name = '(\w+)'/, sql)
    {ok(Enum.map(state.tables[table].columns, &[&1])), state}
  end

  defp answer(state, "SELECT TABLE_NAME, REFRESH_TYPE" <> _) do
    rows =
      for {name, %{refresh: refresh}} <- state.tables, do: [name, refresh]

    {ok(rows), state}
  end

  defp answer(
         state,
         "SELECT /*+ SET_VAR(query_timeout = 14400) */ DISTINCT date_trunc('hour'" <> _ = sql
       ) do
    [_, table] = Regex.run(~r/FROM warehouse\.(\w+) /, sql)
    day = @today |> Date.add(day_offset(sql)) |> Date.to_iso8601()

    hours =
      state.tables[table].hours
      |> Enum.filter(&String.starts_with?(&1, day))
      |> Enum.uniq()
      |> Enum.sort(:desc)
      |> Enum.map(&[&1])

    {ok(hours), state}
  end

  defp answer(state, sql) do
    state = %{state | sent: state.sent ++ [sql |> String.split("\n") |> hd() |> String.trim()]}

    if state.fail_on && String.contains?(sql, state.fail_on),
      do: {{:error, {:starrocks_mysql, "boom"}}, state},
      else: {ok(), apply_ddl(state, sql)}
  end

  # The catch-up's anti-join, for tables that model their rows (key =>
  # {hour, value}): the copy's rows of the hour whose key the table lacks.
  defp catch_up(state, table, copy, hour) do
    case {state.tables[table], state.tables[copy]} do
      {%{rows: rows}, %{rows: copy_rows}} ->
        carried =
          for {key, {^hour, _value} = row} <- copy_rows, not Map.has_key?(rows, key), do: {key, row}

        update_in(state.tables[table].rows, &Map.merge(&1, Map.new(carried)))

      _ ->
        state
    end
  end

  defp apply_ddl(state, sql) do
    cond do
      match = Regex.run(~r/^CREATE TABLE IF NOT EXISTS warehouse\.(\w+__rebuild) \(/, sql) ->
        [_, copy] = match
        columns = ~r/^\s+`?(\w+)`? [A-Z]/m |> Regex.scan(sql) |> Enum.map(&List.last/1)

        sort_key =
          case Regex.run(~r/ORDER BY \(([^)]*)\)/, sql) do
            [_, keys] ->
              keys |> String.split(", ") |> Enum.map_join(", ", &"`#{String.trim(&1, "`")}`")

            nil ->
              nil
          end

        put_in(state.tables, Map.put_new(state.tables, copy, sorted(columns, [], sort_key)))

      match =
          Regex.run(
            ~r/^INSERT INTO warehouse\.(\w+__rebuild) .* >= '(\d{4}-\d\d-\d\d \d\d:00:00)'/,
            sql
          ) ->
        [_, copy, hour] = match
        update_in(state.tables[copy].hours, &[hour | &1])

      match =
          Regex.run(
            ~r/^INSERT INTO warehouse\.(\w+) .* FROM warehouse\.(\w+__rebuild) o .* WHERE o\.`\w+` >= '(\d{4}-\d\d-\d\d \d\d:00:00)'/s,
            sql
          ) ->
        [_, table, copy, hour] = match
        catch_up(state, table, copy, hour)

      match = Regex.run(~r/^ALTER TABLE warehouse\.(\w+) SWAP WITH (\w+)$/, sql) ->
        [_, table, copy] = match
        swapped = %{table => state.tables[copy], copy => state.tables[table]}
        %{state | tables: Map.merge(state.tables, swapped)}

      match = Regex.run(~r/^CREATE MATERIALIZED VIEW IF NOT EXISTS warehouse\.(\w+)\s/, sql) ->
        [_, name] = match
        refresh = if sql =~ ~r/REFRESH\s+DEFERRED\s+MANUAL/, do: "MANUAL", else: "ASYNC"
        put_in(state.tables, Map.put_new(state.tables, name, view(refresh)))

      match = Regex.run(~r/^ALTER MATERIALIZED VIEW warehouse\.(\w+) REFRESH ASYNC/, sql) ->
        [_, name] = match
        put_in(state.tables[name].refresh, "ASYNC")

      match = Regex.run(~r/^DROP MATERIALIZED VIEW IF EXISTS warehouse\.(\w+)$/, sql) ->
        [_, view] = match
        %{state | tables: Map.delete(state.tables, view)}

      match = Regex.run(~r/^DROP TABLE IF EXISTS warehouse\.(\w+) FORCE$/, sql) ->
        [_, table] = match
        %{state | tables: Map.delete(state.tables, table)}

      true ->
        state
    end
  end

  test "a fresh warehouse, and one already partitioned, are left entirely alone" do
    fresh = start_warehouse(%{})
    assert run(fresh) == :ok
    assert sent(fresh) == []

    current = start_warehouse(%{"flows" => new(["id", "time"], ["2025-01-02"])})
    assert run(current) == :ok
    assert sent(current) == []
  end

  test "a table is copied an hour at a time, refreshed, swapped, caught up an hour at a time, and dropped" do
    # The old table predates `app`, so only the columns both sides have are copied.
    agent =
      start_warehouse(%{
        "flows" => old(["id", "time", "bytes"], ["2025-01-01", "2025-01-02", "2025-01-03"])
      })

    assert run(agent) == :ok
    assert kinds(agent) == %{"flows" => :partitioned}

    copy =
      "INSERT INTO warehouse.flows__rebuild (`id`, `time`, `bytes`) SELECT `id`, `time`, `bytes` FROM warehouse.flows WHERE "

    catch_up =
      "INSERT INTO warehouse.flows (`id`, `time`, `bytes`) SELECT o.`id`, o.`time`, o.`bytes` FROM warehouse.flows__rebuild o "

    first_hour = fn column, date ->
      "#{column} >= '#{date} 00:00:00' AND #{column} < DATE_ADD('#{date} 00:00:00', INTERVAL 1 HOUR)"
    end

    caught_up = fn date ->
      catch_up <>
        "LEFT ANTI JOIN warehouse.flows n ON o.`id` = n.`id` AND o.`time` = n.`time` AND #{first_hour.("n.`time`", date)} " <>
        "WHERE #{first_hour.("o.`time`", date)}"
    end

    pass = Enum.map(["2025-01-03", "2025-01-02", "2025-01-01"], caught_up)

    # The days attribution is still reaching, before anything else.
    assert sent(agent) ==
             [
               "CREATE TABLE IF NOT EXISTS warehouse.flows__rebuild (",
               # Newest first, so the days people look at are ready soonest.
               copy <> first_hour.("`time`", "2025-01-03"),
               copy <> first_hour.("`time`", "2025-01-02"),
               copy <> first_hour.("`time`", "2025-01-01"),
               # Rows changed in place since their day was copied: the two most
               # recent days again, while nothing else writes the new table.
               copy <> first_hour.("`time`", "2025-01-03"),
               copy <> first_hour.("`time`", "2025-01-02"),
               "DROP MATERIALIZED VIEW IF EXISTS warehouse.flows_hourly",
               "ALTER TABLE warehouse.flows SWAP WITH flows__rebuild"
             ] ++
               Enum.take(pass, 2) ++
               pass ++
               ["sleep 5000"] ++
               pass ++
               ["DROP TABLE IF EXISTS warehouse.flows__rebuild FORCE"]

    clear(agent)
    assert run(agent) == :ok
    assert sent(agent) == []
  end

  test "no statement copies or catches up more than an hour, and the hours tile each day exactly" do
    # One full day and a sparse one: the full day must come out as 24 one-hour
    # ranges with no gap and no overlap, the sparse one as only its held hours.
    full_day = for h <- 0..23, do: "2025-01-02 #{String.pad_leading("#{h}", 2, "0")}:00:00"
    sparse_day = ["2025-01-03 05:00:00", "2025-01-03 17:00:00"]
    agent = start_warehouse(%{"flows" => old(["id", "time"], full_day ++ sparse_day)})

    assert run(agent) == :ok
    assert kinds(agent) == %{"flows" => :partitioned}

    range = ~r/`time` >= '([^']+)' AND \S+ < DATE_ADD\('([^']+)', INTERVAL 1 HOUR\)/

    # Every data statement is bounded to one hour, on every side it reads.
    ranges = fn statement ->
      bounds = Regex.scan(range, statement, capture: :all_but_first)
      assert bounds != [], "unbounded statement: #{statement}"
      assert Enum.all?(bounds, fn [from, to] -> from == to end)
      refute statement =~ "INTERVAL 1 DAY"
      bounds |> Enum.map(&hd/1) |> Enum.uniq()
    end

    {before_swap, after_swap} = Enum.split_while(sent(agent), &(not (&1 =~ "SWAP WITH")))
    copies = Enum.filter(before_swap, &(&1 =~ "INSERT INTO"))
    catch_ups = Enum.filter(after_swap, &(&1 =~ "INSERT INTO"))

    assert Enum.all?(copies ++ catch_ups, &(length(ranges.(&1)) == 1))

    # The first copy covers what the old table holds, once each.
    first_copy = copies |> Enum.take(length(full_day ++ sparse_day)) |> Enum.flat_map(ranges)
    assert Enum.sort(first_copy) == Enum.sort(full_day ++ sparse_day)

    # Taken as half-open hour ranges, the full day's slices tile it exactly.
    starts =
      first_copy
      |> Enum.filter(&String.starts_with?(&1, "2025-01-02"))
      |> Enum.map(&NaiveDateTime.from_iso8601!/1)
      |> Enum.sort(NaiveDateTime)

    ends = Enum.map(starts, &NaiveDateTime.add(&1, 3600))
    assert hd(starts) == ~N[2025-01-02 00:00:00]
    assert List.last(ends) == ~N[2025-01-03 00:00:00]
    assert Enum.drop(starts, 1) == Enum.drop(ends, -1)
  end

  test "the rollups stay until every copy is done, so the slow part costs readers nothing" do
    agent =
      start_warehouse(%{
        "flows" => old(["id", "time"], ["2025-01-02"]),
        "metrics" => old(["timestamp", "series", "value"], ["2025-01-02"])
      })

    assert run(agent, %{retention_days: [{"flows", 90}, {"metrics", 90}]}) == :ok

    assert kinds(agent) == %{
             "flows" => :partitioned,
             "metrics" => :partitioned,
             "metrics_hourly" => :partitioned
           }

    statements = sent(agent)
    last_copy = Enum.find_index(statements, &(&1 =~ "INSERT INTO warehouse.metrics__rebuild"))
    first_drop = Enum.find_index(statements, &(&1 =~ "DROP MATERIALIZED VIEW"))
    assert last_copy < first_drop

    # A cut-over table gets its rollup back only once every table is cut over.
    last_drop =
      Enum.find_index(statements, &(&1 =~ "DROP TABLE IF EXISTS warehouse.metrics__rebuild"))

    rollup = Enum.find_index(statements, &(&1 =~ "CREATE MATERIALIZED VIEW"))
    assert last_drop < rollup

    # The catch-up joins on each table's own key.
    assert Enum.any?(
             statements,
             &(&1 =~ "ON o.`timestamp` = n.`timestamp` AND o.`series` = n.`series`")
           )
  end

  test "one table that cannot be rebuilt does not keep the others unpartitioned" do
    agent =
      start_warehouse(%{
        "flows" => old(["id", "time"], ["2025-01-02"]),
        "metrics" => old(["timestamp", "series", "value"], ["2025-01-02"])
      })

    Agent.update(agent, &%{&1 | fail_on: "INSERT INTO warehouse.flows__rebuild"})

    assert {:error, {:partition_rebuild, [{"flows", {:copy, "2025-01-02 00:00:00", _}}]}} =
             run(agent, %{retention_days: [{"flows", 90}, {"metrics", 90}]})

    assert kinds(agent)["metrics"] == :partitioned
    assert kinds(agent)["flows"] == :unpartitioned
    # The table that failed kept its rollup: nothing of it was cut over.
    refute "DROP MATERIALIZED VIEW IF EXISTS warehouse.flows_hourly" in sent(agent)
  end

  test "when a table fails, the tables that did cut over get their rollup back" do
    agent =
      start_warehouse(%{
        "flows" => old(["id", "time"], ["2025-01-02"]),
        "metrics" => old(["timestamp", "series", "value"], ["2025-01-02"])
      })

    Agent.update(agent, &%{&1 | fail_on: "INSERT INTO warehouse.flows__rebuild"})
    parent = self()

    query = fn sql ->
      if sql =~ "CREATE MATERIALIZED VIEW", do: send(parent, {:rollup, sql})
      Agent.get_and_update(agent, &answer(&1, sql))
    end

    # The failure is still reported: the migration that owns the rollups waits.
    assert {:error, {:partition_rebuild, [{"flows", {:copy, "2025-01-02 00:00:00", _}}]}} =
             run(agent, %{query: query, retention_days: [{"flows", 90}, {"metrics", 90}]})

    statements = sent(agent)

    swap =
      Enum.find_index(
        statements,
        &(&1 == "ALTER TABLE warehouse.metrics SWAP WITH metrics__rebuild")
      )

    drop =
      Enum.find_index(
        statements,
        &(&1 == "DROP TABLE IF EXISTS warehouse.metrics__rebuild FORCE")
      )

    rollup =
      Enum.find_index(
        statements,
        &(&1 == "CREATE MATERIALIZED VIEW IF NOT EXISTS warehouse.metrics_hourly")
      )

    assert swap < drop
    assert drop < rollup
    assert Enum.count(statements, &(&1 =~ "CREATE MATERIALIZED VIEW")) == 1

    # Retargeted like every other shipped statement.
    assert_received {:rollup, sql}
    assert sql =~ "FROM warehouse.metrics"
    assert sql =~ ~s("replication_num" = "1")
    refute sql =~ "serviceradar."
  end

  test "a rollup that could not be restored is restored by the next run, once" do
    agent =
      start_warehouse(%{
        "flows" => old(["id", "time"], ["2025-01-02"]),
        "metrics" => old(["timestamp", "series", "value"], ["2025-01-02"]),
        "metrics_hourly" => view("ASYNC")
      })

    retention = %{retention_days: [{"flows", 90}, {"metrics", 90}]}
    flows_copy = "INSERT INTO warehouse.flows__rebuild"
    Agent.update(agent, &%{&1 | fail_on: [flows_copy, "CREATE MATERIALIZED VIEW"]})

    assert {:error, {:partition_rebuild, failures}} = run(agent, retention)
    assert [{"flows", {:copy, "2025-01-02 00:00:00", _}}, {"metrics", {:rollup, _}}] = failures
    assert kinds(agent)["metrics"] == :partitioned
    refute Map.has_key?(kinds(agent), "metrics_hourly")

    # `metrics` has nothing left to rebuild, and `flows` is still failing.
    Agent.update(agent, &%{&1 | fail_on: flows_copy, sent: []})

    assert {:error, {:partition_rebuild, [{"flows", {:copy, "2025-01-02 00:00:00", _}}]}} =
             run(agent, retention)

    assert "CREATE MATERIALIZED VIEW IF NOT EXISTS warehouse.metrics_hourly" in sent(agent)
    refute Enum.any?(sent(agent), &(&1 =~ "warehouse.metrics SWAP"))
    assert kinds(agent)["metrics_hourly"] == :partitioned

    clear(agent)
    assert {:error, _} = run(agent, retention)
    refute Enum.any?(sent(agent), &(&1 =~ "MATERIALIZED VIEW"))
  end

  test "a table an earlier run cut over gets its rollup back; one still holding its old table waits" do
    agent =
      start_warehouse(%{
        "flows" => old(["id", "time"], ["2025-01-02"]),
        "metrics" => new(["timestamp", "series", "value"], ["2025-01-02"])
      })

    retention = %{retention_days: [{"flows", 90}, {"metrics", 90}]}
    Agent.update(agent, &%{&1 | fail_on: "INSERT INTO warehouse.flows__rebuild"})

    assert {:error, {:partition_rebuild, [{"flows", _}]}} = run(agent, retention)
    assert "CREATE MATERIALIZED VIEW IF NOT EXISTS warehouse.metrics_hourly" in sent(agent)

    unfinished =
      start_warehouse(%{
        "metrics" => new(["timestamp", "series", "value"], ["2025-01-02"]),
        "metrics__rebuild" => old(["timestamp", "series", "value"], ["2025-01-02"])
      })

    Agent.update(unfinished, &%{&1 | fail_on: "LEFT ANTI JOIN"})

    assert {:error, {:partition_rebuild, [{"metrics", {:catch_up, "2025-01-02 00:00:00", _}}]}} =
             run(unfinished, %{retention_days: [{"metrics", 90}]})

    refute Enum.any?(sent(unfinished), &(&1 =~ "MATERIALIZED VIEW"))
  end

  test "the newest days are caught up straight after the swap, before the warehouse is asked anything" do
    agent =
      start_warehouse(%{
        "flows" => old(["id", "time"], ["2025-01-01", "2025-01-02", "2025-01-03"])
      })

    parent = self()

    query = fn sql ->
      send(parent, {:sql, sql})
      Agent.get_and_update(agent, &answer(&1, sql))
    end

    assert run(agent, %{query: query}) == :ok

    next_sql = fn ->
      receive do
        {:sql, sql} -> sql
      after
        0 -> nil
      end
    end

    everything = next_sql |> Stream.repeatedly() |> Enum.take_while(& &1)

    [_swap, first, second, third | _] = Enum.drop_while(everything, &(not (&1 =~ "SWAP WITH")))

    assert first =~ "LEFT ANTI JOIN"
    assert first =~ "o.`time` >= '2025-01-03 00:00:00'"
    assert second =~ "LEFT ANTI JOIN"
    assert second =~ "o.`time` >= '2025-01-02 00:00:00'"
    assert String.starts_with?(third, "SELECT ")
  end

  test "a runner that has lost the migration lock stops before its next statement" do
    agent =
      start_warehouse(%{
        "flows" => old(["id", "time"], ["2025-01-01", "2025-01-02", "2025-01-03"])
      })

    parent = self()

    query = fn sql ->
      send(parent, {:sql, sql})
      Agent.get_and_update(agent, &answer(&1, sql))
    end

    # Held until the first day has been copied, lost before the second.
    still_locked = fn ->
      if Enum.any?(sent(agent), &(&1 =~ "INSERT INTO")), do: raise("lock lost"), else: :ok
    end

    assert_raise RuntimeError, "lock lost", fn ->
      run(agent, %{query: query, still_locked: still_locked})
    end

    assert List.last(sent(agent)) =~ ">= '2025-01-03 00:00:00'"
    assert Enum.count(sent(agent), &(&1 =~ "INSERT INTO")) == 1
    assert kinds(agent) == %{"flows" => :unpartitioned, "flows__rebuild" => :partitioned}

    # Nothing reached the warehouse after the copy the lock was lost behind.
    next_sql = fn ->
      receive do
        {:sql, sql} -> sql
      after
        0 -> nil
      end
    end

    received = next_sql |> Stream.repeatedly() |> Enum.take_while(& &1)
    assert List.last(received) =~ "INSERT INTO warehouse.flows__rebuild"
  end

  test "listing a table's hours carries its own timeout, which the server's default would cut short" do
    agent = start_warehouse(%{"flows" => old(["id", "time"], ["2025-01-02"])})
    parent = self()

    query = fn sql ->
      if sql =~ "DISTINCT date_trunc", do: send(parent, {:days, sql})
      Agent.get_and_update(agent, &answer(&1, sql))
    end

    assert run(agent, %{query: query}) == :ok
    assert_received {:days, sql}
    assert String.starts_with?(sql, "SELECT /*+ SET_VAR(query_timeout = 14400) */ DISTINCT ")
  end

  test "a table's hours are listed one day a statement, newest day first, across the whole window" do
    agent = start_warehouse(%{"flows" => old(["id", "time"], ["2025-01-02"])})
    parent = self()

    query = fn sql ->
      if sql =~ "DISTINCT date_trunc", do: send(parent, {:days, sql})
      Agent.get_and_update(agent, &answer(&1, sql))
    end

    assert run(agent, %{query: query, retention_days: [{"flows", 3}]}) == :ok

    listing =
      fn ->
        receive do
          {:days, sql} -> sql
        after
          0 -> nil
        end
      end
      |> Stream.repeatedly()
      |> Enum.take_while(& &1)
      |> Enum.take(5)

    # Each statement reads one day, [midnight, the next midnight), and the
    # first listing walks from tomorrow (the future slack) back to the day the
    # three-day window starts in.
    upper = fn sql ->
      [_, bound] = Regex.run(~r/ AND `time` < (.+?) AND `time` >= DATE_SUB\(UTC_TIMESTAMP/, sql)
      day_offset("WHERE `time` >= " <> bound)
    end

    assert Enum.map(listing, &day_offset/1) == [1, 0, -1, -2, -3]
    assert Enum.map(listing, upper) == [2, 1, 0, -1, -2]
  end

  test "a table another runner swapped during the copy is finished, never swapped back" do
    agent = start_warehouse(%{"flows" => old(["id", "time"], ["2025-01-01", "2025-01-02"])})

    # The plan is made on the first read of the layout. By the second, just
    # before the cut-over, a runner that took over the lock has swapped already.
    query = fn sql ->
      if String.starts_with?(sql, "SELECT TABLE_NAME") and sent(agent) != [] do
        Agent.update(
          agent,
          &apply_ddl(&1, "ALTER TABLE warehouse.flows SWAP WITH flows__rebuild")
        )
      end

      Agent.get_and_update(agent, &answer(&1, sql))
    end

    assert run(agent, %{query: query}) == :ok
    assert kinds(agent) == %{"flows" => :partitioned}
    hours = tables(agent)["flows"].hours
    assert hours |> Enum.uniq() |> Enum.sort() == ["2025-01-01 00:00:00", "2025-01-02 00:00:00"]

    statements = sent(agent)
    refute Enum.any?(statements, &(&1 =~ ~r/SWAP|MATERIALIZED VIEW/))
    assert Enum.count(statements, &(&1 =~ "LEFT ANTI JOIN")) == 4
    assert List.last(statements) == "DROP TABLE IF EXISTS warehouse.flows__rebuild FORCE"
  end

  test "a layout that is neither arrangement at the cut-over stops before the swap" do
    agent = start_warehouse(%{"flows" => old(["id", "time"], ["2025-01-02"])})

    query = fn sql ->
      if String.starts_with?(sql, "SELECT TABLE_NAME") and sent(agent) != [] do
        Agent.update(agent, &put_in(&1.tables["flows"].kind, :partitioned))
      end

      Agent.get_and_update(agent, &answer(&1, sql))
    end

    assert {:error, {:partition_rebuild, [{"flows", :unexpected_layout}]}} =
             run(agent, %{query: query})

    refute Enum.any?(sent(agent), &(&1 =~ ~r/SWAP|DROP/))
  end

  test "the copy is created with the operator's retention, not the DDL default" do
    agent = start_warehouse(%{"flows" => old(["id", "time"], [])})
    parent = self()

    query = fn sql ->
      if sql =~ "CREATE TABLE", do: send(parent, {:create, sql})
      Agent.get_and_update(agent, &answer(&1, sql))
    end

    assert run(agent, %{query: query, retention_days: [{"flows", 180}]}) == :ok
    assert_received {:create, sql}
    assert sql =~ ~s("partition_live_number" = "180")
    refute sql =~ ~s("partition_live_number" = "90")
    assert sql =~ ~s("replication_num" = "1")
    refute sql =~ "serviceradar."
  end

  test "a copy that fails keeps the days it finished, and the next run copies only the rest" do
    agent =
      start_warehouse(%{
        "flows" => old(["id", "time"], ["2025-01-01", "2025-01-02", "2025-01-03"])
      })

    Agent.update(agent, &%{&1 | fail_on: ">= '2025-01-02 00:00:00'"})

    assert {:error,
            {:partition_rebuild,
             [{"flows", {:copy, "2025-01-02 00:00:00", {:starrocks_mysql, "boom"}}}]}} =
             run(agent)

    # The live table and its rollup were never touched.
    assert kinds(agent) == %{"flows" => :unpartitioned, "flows__rebuild" => :partitioned}
    refute Enum.any?(sent(agent), &(&1 =~ ~r/SWAP|MATERIALIZED VIEW/))
    assert tables(agent)["flows__rebuild"].hours == ["2025-01-03 00:00:00"]

    Agent.update(agent, &%{&1 | fail_on: nil, sent: []})
    assert run(agent) == :ok
    assert kinds(agent) == %{"flows" => :partitioned}

    # Before the swap: the two unfinished days, then the refresh of the two newest.
    copies =
      agent
      |> sent()
      |> Enum.take_while(&(not (&1 =~ "SWAP")))
      |> Enum.filter(&(&1 =~ "INSERT INTO warehouse.flows__rebuild"))
      |> Enum.map(&(~r/>= '(\S+) / |> Regex.run(&1) |> List.last()))

    assert copies == ["2025-01-02", "2025-01-01", "2025-01-03", "2025-01-02"]
  end

  test "a run that died after the swap is finished, not repeated" do
    # `flows` is already the new table; `flows__rebuild` still holds the old rows.
    agent =
      start_warehouse(%{
        "flows" => new(["id", "time", "bytes", "app"], ["2025-01-02"]),
        "flows__rebuild" => old(["id", "time", "bytes"], ["2025-01-02"])
      })

    assert run(agent) == :ok
    assert kinds(agent) == %{"flows" => :partitioned}

    statements = sent(agent)
    refute Enum.any?(statements, &(&1 =~ ~r/SWAP|CREATE TABLE|MATERIALIZED VIEW/))
    # One day held, two passes.
    assert Enum.count(statements, &(&1 =~ "LEFT ANTI JOIN")) == 2
    assert List.last(statements) == "DROP TABLE IF EXISTS warehouse.flows__rebuild FORCE"
  end

  test "an arrangement this module never produces is an error, not a guess" do
    both_new = start_warehouse(%{"flows" => new(["id"], []), "flows__rebuild" => new(["id"], [])})
    assert {:error, {:partition_rebuild, [{"flows", :unexpected_layout}]}} = run(both_new)
    assert sent(both_new) == []

    both_old = start_warehouse(%{"flows" => old(["id"], []), "flows__rebuild" => old(["id"], [])})
    assert {:error, {:partition_rebuild, [{"flows", :unexpected_layout}]}} = run(both_old)
    assert sent(both_old) == []
  end

  test "a table with no partitioned definition in this release is an error, not a silent skip" do
    agent = start_warehouse(%{"mystery" => old(["id"], [])})

    assert {:error, {:partition_rebuild, [{"mystery", :no_partitioned_definition}]}} =
             run(agent, %{retention_days: [{"mystery", 30}]})

    assert sent(agent) == []
  end

  test "an unpartitioned table whose shipped CREATE is DUPLICATE KEY is refused, not rebuilt" do
    agent =
      start_warehouse(%{
        "flow_process_attribution_observations" => old(["observed_at", "partition"], [])
      })

    assert {:error,
            {:partition_rebuild,
             [{"flow_process_attribution_observations", :unsupported_key_model}]}} =
             run(agent, %{
               migrations: Schema.migrations(),
               retention_days: [{"flow_process_attribution_observations", 30}]
             })

    assert sent(agent) == []
  end

  @sorted_migrations Schema.build([
                       {"0001_metrics.sql",
                        """
                        CREATE TABLE IF NOT EXISTS serviceradar.metrics (
                          `timestamp` DATETIME NOT NULL,
                          series VARCHAR(64) NOT NULL,
                          value DOUBLE
                        )
                        PRIMARY KEY (`timestamp`, series)
                        PARTITION BY date_trunc('day', `timestamp`)
                        DISTRIBUTED BY HASH(series) BUCKETS 4
                        ORDER BY (series, `timestamp`)
                        PROPERTIES ("replication_num" = "3", "partition_live_number" = "90");
                        """},
                       {"0002_metrics_hourly.sql",
                        """
                        CREATE MATERIALIZED VIEW IF NOT EXISTS serviceradar.metrics_hourly
                        PARTITION BY day
                        DISTRIBUTED BY HASH(series) BUCKETS 1
                        REFRESH DEFERRED MANUAL
                        PROPERTIES ("replication_num" = "3")
                        AS
                        SELECT date_trunc('day', `timestamp`) AS day, series, SUM(value) AS value
                        FROM serviceradar.metrics
                        GROUP BY date_trunc('day', `timestamp`), series;

                        ALTER MATERIALIZED VIEW serviceradar.metrics_hourly REFRESH ASYNC EVERY(INTERVAL 5 MINUTE);
                        """}
                     ])

  # StarRocks' in-place ORDER BY rewrites the whole table in one job, which a
  # node with little headroom cancels; the rebuild path holds every statement
  # to an hour. The swap drops the rollup, and nothing pending recreates it, so
  # the run does, schedule included: created DEFERRED MANUAL without its ALTER
  # it would never refresh.
  test "a partitioned table without its shipped sort key is rebuilt, and gets its rollup back on schedule" do
    agent =
      start_warehouse(%{
        "metrics" =>
          sorted(
            ["timestamp", "series", "value"],
            ["2025-01-02 00:00:00", "2025-01-02 01:00:00"],
            "`timestamp`, `series`"
          ),
        "metrics_hourly" => view("ASYNC")
      })

    retention = %{migrations: @sorted_migrations, retention_days: [{"metrics", 90}]}
    assert run(agent, retention) == :ok

    statements = sent(agent)
    refute Enum.any?(statements, &(&1 =~ ~r/^ALTER TABLE warehouse\.metrics ORDER BY/))
    assert Enum.count(statements, &(&1 =~ "INSERT INTO warehouse.metrics__rebuild")) >= 2

    tail =
      Enum.drop_while(
        statements,
        &(&1 != "DROP TABLE IF EXISTS warehouse.metrics__rebuild FORCE")
      )

    assert [
             "DROP TABLE IF EXISTS warehouse.metrics__rebuild FORCE",
             "CREATE MATERIALIZED VIEW IF NOT EXISTS warehouse.metrics_hourly",
             "ALTER MATERIALIZED VIEW warehouse.metrics_hourly REFRESH ASYNC EVERY(INTERVAL 5 MINUTE)"
           ] = tail

    assert tables(agent)["metrics"].sort_key == "`series`, `timestamp`"
    assert Map.has_key?(tables(agent), "metrics_hourly")

    # The table now has the shipped sort key, so the next run does nothing.
    clear(agent)
    assert run(agent, retention) == :ok
    assert sent(agent) == []
  end

  test "a run that stopped after dropping the old table, before the rollup came back, restores it next time" do
    agent =
      start_warehouse(%{
        "metrics" =>
          sorted(["timestamp", "series", "value"], ["2025-01-02"], "`timestamp`, `series`"),
        "metrics_hourly" => view("ASYNC")
      })

    retention = %{migrations: @sorted_migrations, retention_days: [{"metrics", 90}]}
    dropped = "DROP TABLE IF EXISTS warehouse.metrics__rebuild FORCE"

    still_locked = fn ->
      if dropped in sent(agent), do: raise("lock lost"), else: :ok
    end

    assert_raise RuntimeError, "lock lost", fn ->
      run(agent, Map.put(retention, :still_locked, still_locked))
    end

    assert List.last(sent(agent)) == dropped
    assert kinds(agent) == %{"metrics" => :partitioned}

    # Nothing is left to rebuild, but the rollup is still missing.
    clear(agent)
    assert run(agent, retention) == :ok

    assert sent(agent) == [
             "CREATE MATERIALIZED VIEW IF NOT EXISTS warehouse.metrics_hourly",
             "ALTER MATERIALIZED VIEW warehouse.metrics_hourly REFRESH ASYNC EVERY(INTERVAL 5 MINUTE)"
           ]

    assert tables(agent)["metrics_hourly"].refresh == "ASYNC"
  end

  test "a rollup created but never given its schedule gets only its ALTER next time" do
    agent =
      start_warehouse(%{
        "metrics" =>
          sorted(["timestamp", "series", "value"], ["2025-01-02"], "`series`, `timestamp`"),
        "metrics_hourly" => view("MANUAL")
      })

    retention = %{migrations: @sorted_migrations, retention_days: [{"metrics", 90}]}
    assert run(agent, retention) == :ok

    assert sent(agent) == [
             "ALTER MATERIALIZED VIEW warehouse.metrics_hourly REFRESH ASYNC EVERY(INTERVAL 5 MINUTE)"
           ]

    clear(agent)
    assert run(agent, retention) == :ok
    assert sent(agent) == []
  end

  test "a warehouse whose rollups exist on their shipped schedule is sent nothing" do
    agent =
      start_warehouse(%{
        "metrics" =>
          sorted(["timestamp", "series", "value"], ["2025-01-02"], "`series`, `timestamp`"),
        "metrics_hourly" => view("ASYNC")
      })

    assert run(agent, %{migrations: @sorted_migrations, retention_days: [{"metrics", 90}]}) == :ok
    assert sent(agent) == []

    # 0003 ships its rollup REFRESH ASYNC with no ALTER after it, so a view
    # reporting MANUAL there is not this module's to reschedule.
    manual =
      start_warehouse(%{
        "metrics" => new(["timestamp", "series", "value"], ["2025-01-02"]),
        "metrics_hourly" => view("MANUAL")
      })

    assert run(manual, %{retention_days: [{"metrics", 90}]}) == :ok
    assert sent(manual) == []
  end

  test "a copy an older release began on another sort key is dropped and the table rebuilt" do
    agent =
      start_warehouse(%{
        "metrics" => old(["timestamp", "series", "value"], ["2025-01-02"]),
        "metrics__rebuild" =>
          sorted(["timestamp", "series", "value"], ["2025-01-02"], "`timestamp`, `series`")
      })

    assert run(agent, %{migrations: @sorted_migrations, retention_days: [{"metrics", 90}]}) ==
             :ok

    assert [
             "DROP TABLE IF EXISTS warehouse.metrics__rebuild FORCE",
             "CREATE TABLE IF NOT EXISTS warehouse.metrics__rebuild (" | _
           ] = sent(agent)

    assert Enum.count(sent(agent), &(&1 =~ "SWAP WITH")) == 1
    assert Map.keys(tables(agent)) == ["metrics", "metrics_hourly"]
    assert tables(agent)["metrics"].sort_key == "`series`, `timestamp`"
    assert Enum.uniq(tables(agent)["metrics"].hours) == ["2025-01-02 00:00:00"]
  end

  test "a swap an older release left unfinished is finished, and the next run moves it onto the sort key" do
    agent =
      start_warehouse(%{
        "metrics" =>
          sorted(["timestamp", "series", "value"], ["2025-01-02"], "`timestamp`, `series`"),
        "metrics__rebuild" => old(["timestamp", "series", "value"], ["2025-01-02"])
      })

    retention = %{migrations: @sorted_migrations, retention_days: [{"metrics", 90}]}
    assert run(agent, retention) == :ok
    refute Enum.any?(sent(agent), &(&1 =~ ~r/SWAP|CREATE/))
    assert List.last(sent(agent)) == "DROP TABLE IF EXISTS warehouse.metrics__rebuild FORCE"
    assert Map.keys(tables(agent)) == ["metrics"]

    clear(agent)
    assert run(agent, retention) == :ok
    assert Enum.count(sent(agent), &(&1 =~ "SWAP WITH")) == 1
    assert tables(agent)["metrics"].sort_key == "`series`, `timestamp`"
    assert tables(agent)["metrics_hourly"].refresh == "ASYNC"
  end

  # 0022 now creates otel_traces sorted (timestamp, trace_id), the partitioned
  # trace layout only a new warehouse gets. An existing warehouse's span table
  # keeps the legacy layout 0022 shipped before: sorted (trace_id, timestamp).
  @spans_columns ["trace_id", "span_id", "timestamp"]
  @trace_retention %{migrations: Schema.migrations(), retention_days: [{"otel_traces", 30}]}

  test "an unpartitioned legacy span table is rebuilt onto the legacy layout" do
    agent = start_warehouse(%{"otel_traces" => old(@spans_columns, ["2025-01-02"])})

    assert run(agent, @trace_retention) == :ok

    assert kinds(agent) == %{"otel_traces" => :partitioned}
    assert tables(agent)["otel_traces"].sort_key == "`trace_id`, `timestamp`"
    assert Enum.count(sent(agent), &(&1 =~ "SWAP WITH")) == 1
  end

  test "a span table rebuild an earlier release left after its swap is finished" do
    # The swapped-out copy holds a span written during the swap that the
    # canonical table lacks, and an older version of a span the canonical
    # table has since rewritten.
    canonical =
      @spans_columns
      |> sorted(["2025-01-02"], "`trace_id`, `timestamp`")
      |> Map.put(:rows, %{"shared" => {"2025-01-02 00:00:00", "newer"}})

    copy =
      @spans_columns
      |> old(["2025-01-02", "2025-01-02 05:00:00"])
      |> Map.put(:rows, %{
        "shared" => {"2025-01-02 00:00:00", "older"},
        "copy-only" => {"2025-01-02 05:00:00", "during swap"}
      })

    agent = start_warehouse(%{"otel_traces" => canonical, "otel_traces__rebuild" => copy})

    assert run(agent, @trace_retention) == :ok

    assert kinds(agent) == %{"otel_traces" => :partitioned}

    assert tables(agent)["otel_traces"].rows == %{
             "shared" => {"2025-01-02 00:00:00", "newer"},
             "copy-only" => {"2025-01-02 05:00:00", "during swap"}
           }

    refute Map.has_key?(tables(agent), "otel_traces__rebuild")
    refute Enum.any?(sent(agent), &(&1 =~ ~r/SWAP|CREATE TABLE/))
  end

  test "a span table on either trace layout is left alone" do
    for sort_key <- ["`trace_id`, `timestamp`", "`timestamp`, `trace_id`"] do
      spans = sorted(@spans_columns, ["2025-01-02"], sort_key)
      agent = start_warehouse(%{"otel_traces" => spans})

      assert run(agent, @trace_retention) == :ok

      assert sent(agent) == []
      assert tables(agent)["otel_traces"] == spans
    end
  end

  test "every table this release retains can be rebuilt from the schema it ships" do
    statements = Enum.flat_map(Schema.migrations(), & &1.statements)

    # Only tables that can predate partitioning are rebuilt: a DUPLICATE KEY
    # table such as flow_process_attribution_observations is created
    # partitioned, so it never needs a rebuild and is refused one instead.
    shipped_create = fn table ->
      statements
      |> Enum.filter(
        &Regex.match?(~r/^CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+\S+\.#{table}\s*\(/i, &1)
      )
      |> List.last()
    end

    retention =
      [retention_days: []]
      |> Retention.days_by_table()
      |> Enum.filter(fn {table, _days} ->
        case shipped_create.(table) do
          nil -> false
          create -> create =~ ~r/(?:PRIMARY|UNIQUE)\s+KEY\s*\(/i
        end
      end)

    shipped_columns = fn table ->
      create =
        Enum.find(statements, &(&1 =~ ~r/^CREATE TABLE IF NOT EXISTS serviceradar\.#{table} \(/))

      ~r/^\s+`?(\w+)`? [A-Z]/m |> Regex.scan(create) |> Enum.map(&List.last/1)
    end

    agent =
      start_warehouse(
        Map.new(retention, fn {table, _days} ->
          {table, old(shipped_columns.(table), ["2025-01-02"])}
        end)
      )

    # The real parser, over the real files: a CREATE it cannot read fails here.
    assert run(agent, %{migrations: Schema.migrations(), retention_days: retention}) == :ok
    rebuilt = Map.new(retention, fn {table, _days} -> {table, :partitioned} end)
    assert Map.take(kinds(agent), Map.keys(rebuilt)) == rebuilt

    # Each cut-over table that ships a rollup has it back, from the real files.
    assert Map.has_key?(kinds(agent), "timeseries_metrics_hourly")

    swaps = Enum.filter(sent(agent), &(&1 =~ "SWAP WITH"))
    assert length(swaps) == length(retention)
  end
end
