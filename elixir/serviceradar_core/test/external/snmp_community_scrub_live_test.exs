defmodule ServiceRadar.External.SnmpCommunityScrubLiveTest do
  @moduledoc false

  # Runs a pass of the job that redacts stored SNMP communities over the logs
  # and events of a disposable StarRocks warehouse. The rows are stored as the writer
  # stores them, and the job's statements go through the real MySQL client: how
  # StarRocks reads a string, orders a page, updates a row and words an error is
  # nothing that another engine can show. Excluded by default (`:external`); run with
  #
  #   SERVICERADAR_TEST_STARROCKS_HOST=127.0.0.1 SERVICERADAR_TEST_STARROCKS_PORT=9030 \
  #   SERVICERADAR_TEST_STARROCKS_HTTP=http://127.0.0.1:8030 \
  #   SERVICERADAR_TEST_STARROCKS_USER=... SERVICERADAR_TEST_STARROCKS_PASSWORD=... \
  #   mix test --include external test/external/snmp_community_scrub_live_test.exs
  #
  # Each test creates its own database `snmp_scrub_live_<n>`, and one test an
  # account `snmp_scrub_live_<n>`, and drops them afterwards. The user needs
  # CREATE DATABASE and CREATE USER, and a Stream Load has to reach the compute
  # node that the Frontend names. Point it at a scratch warehouse, never a
  # deployment's. Every value is invented.

  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.LoadSupervisor
  alias ServiceRadar.Analytics.StarRocks.MySQL
  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.SchemaMigrator
  alias ServiceRadar.Observability.SnmpCommunityScrub.Pass
  alias ServiceRadar.Observability.SnmpCommunityScrub.Target
  alias ServiceRadar.Observability.SnmpCommunityScrub.Warehouse

  @moduletag :external
  @moduletag :starrocks_live
  @moduletag timeout: 600_000

  @before ~N[2026-01-10 00:00:00]
  @head "SNMP trap 1.3.6.1.4.1.99999.0.1 from 192.0.2.10: "
  # Without the word "community", so that no row is found only because of its value. Every
  # character that SQL, JSON, a pattern or a character set can treat in its own way.
  @community "example-'va\"lue\\n\\ 50%_[a]*(b)$ \0 \u00e4\u6f22 \u{1F389}!"
  # The words of a custom trap rule, with the same characters.
  @words "it's a \"notice\" \\ \\n 100%_of \0 \u00fc\u6f22\u{1F389}; -- /* x */ for "
  @noon ~U[2026-01-05 12:00:00.123456Z]

  setup do
    name = "snmp_scrub_live_#{System.unique_integer([:positive])}"

    env = %{
      "SERVICERADAR_STARROCKS_DATABASE" => name,
      "SERVICERADAR_STARROCKS_FE_HTTP" => required_env("SERVICERADAR_TEST_STARROCKS_HTTP"),
      "SERVICERADAR_STARROCKS_FE_HOST" => required_env("SERVICERADAR_TEST_STARROCKS_HOST"),
      "SERVICERADAR_STARROCKS_FE_QUERY_PORT" =>
        System.get_env("SERVICERADAR_TEST_STARROCKS_PORT", "9030"),
      "SERVICERADAR_STARROCKS_USER" => required_env("SERVICERADAR_TEST_STARROCKS_USER"),
      "SERVICERADAR_STARROCKS_PASSWORD" =>
        System.get_env("SERVICERADAR_TEST_STARROCKS_PASSWORD", "")
    }

    previous = Map.new(env, fn {key, _value} -> {key, System.get_env(key)} end)
    System.put_env(env)

    {:ok, admin} =
      Env.config() |> MySQL.connection_opts() |> Keyword.drop([:name, :database]) |> connect()

    on_exit(fn -> System.put_env(previous) end)
    # Fails when the database exists: only one that this test created is dropped.
    query!(admin, "CREATE DATABASE #{name}")
    on_exit(fn -> admin_query!("DROP DATABASE #{name} FORCE") end)

    create_tables!(admin, name)
    {:ok, _pool} = Env.config() |> MySQL.connection_opts() |> connect()
    start_supervised!(LoadSupervisor)
    {:ok, name: name, admin: admin}
  end

  for page_rows <- 1..3 do
    test "redacts traps, events and copies and nothing else, #{page_rows} rows a page" do
      store_history!()
      before = {rows("logs"), rows("events")}
      assert before |> elem(0) |> inspect(limit: :infinity) |> String.contains?("example-")

      {pass, statements} = run_pass(page_rows: unquote(page_rows))

      assert %{"unresolved" => 0, "unchecked" => 0} = pass.counts
      # No statement holds a community, not even the end of one.
      refute Enum.any?(statements, &(&1 =~ "example-" or &1 =~ "50%_[a]"))

      logs = rows("logs")
      events = rows("events")
      check_logs(logs)
      check_events(events)

      # Only the listed columns differ, and only in rows that held a community.
      changed = changed_columns(elem(before, 0), logs) ++ changed_columns(elem(before, 1), events)
      assert length(changed) == pass.counts["changed"]

      assert changed |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort() ==
               ["attributes", "body", "message", "unmapped"]

      refute Enum.any?(changed, fn {id, _columns} -> id =~ "bgp" or id =~ "plain" end)

      {again, statements} = run_pass(page_rows: unquote(page_rows))
      assert %{"changed" => 0, "unresolved" => 0, "unchecked" => 0} = again.counts
      refute Enum.any?(statements, &String.starts_with?(&1, "UPDATE"))
      assert {rows("logs"), rows("events")} == {logs, events}
    end
  end

  test "redacts a document of the largest size that a column takes" do
    # Every quote and backslash doubles in the document, and again in the statement.
    note = String.duplicate(~s("\\), 200_000)
    attributes = "large" |> trap() |> Map.put("note", note)
    body = String.duplicate("line's\n", 145_000) <> "SNMP_COMMUNITY=example-value"

    store!(:logs, [
      log("large", @noon, body, attributes),
      log("small", @noon, @head <> "large", trap("large"))
    ])

    {pass, statements} = run_pass()

    assert %{"changed" => 2, "unresolved" => 0} = pass.counts
    assert statements |> Enum.map(&byte_size/1) |> Enum.max() > 2_000_000
    assert [large, small] = rows("logs")
    assert large["body"] == String.replace(body, "example-value", "[REDACTED]")
    assert Jason.decode!(large["attributes"]) == Map.put(redacted_trap(), "note", note)
    assert small["body"] == @head <> "[REDACTED]"
  end

  test "a row that retention drops after it was read stays away", ctx do
    store!(:logs, [
      log("dropped", ~U[2026-01-04 12:00:00Z], @head <> "example-value", trap("example-value")),
      log("kept", @noon, @head <> "example-value", trap("example-value"))
    ])

    target = Enum.find(Target.all(true), &(&1.name == "starrocks.logs"))
    # In front of the first UPDATE, the pass has read the row that goes away.
    drop = fn
      "UPDATE" <> _ = sql ->
        if Process.put(:dropped, true) == nil,
          do: query!(ctx.admin, "ALTER TABLE #{ctx.name}.logs DROP PARTITION p20260104 FORCE")

        query(sql)

      sql ->
        query(sql)
    end

    finish(Pass.resume(Pass.new_position(), [target], @before, warehouse_query: drop))

    assert Process.get(:dropped)
    assert [%{"id" => "kept", "body" => @head <> "[REDACTED]"}] = rows("logs")
  end

  test "no statement opens more than the day it reads", ctx do
    noons = for day <- 4..6, do: DateTime.new!(Date.new!(2026, 1, day), ~T[12:00:00])

    store!(
      :logs,
      for(noon <- noons, do: log("trap-#{noon.day}", noon, @head <> "abc", trap("abc")))
    )

    target = Enum.find(Target.all(true), &(&1.name == "starrocks.logs"))
    test = self()

    recorded = fn sql ->
      send(test, {:statement, sql})
      query(sql)
    end

    opts = [warehouse_query: recorded]
    day = ~N[2026-01-05 00:00:00]
    next_day = ~N[2026-01-06 00:00:00]

    assert Warehouse.next_time(target, day, opts) == {:ok, ~N[2026-01-05 12:00:00]}

    assert {:ok, [row]} =
             Warehouse.page(target, {:copies, ["abc"]}, {day, nil}, next_day, 200, opts)

    assert {:ok, [^row]} =
             Warehouse.page(target, {:candidates, @before}, {day, nil}, next_day, 200, opts)

    assert {:ok, %{written: 1}} =
             Warehouse.update(target, [{row, %{row.columns | "body" => "a"}}], opts)

    statements = received_statements()
    assert length(statements) == 4

    for sql <- statements do
      {:ok, plan} = query("EXPLAIN " <> sql)
      scans = plan |> List.flatten() |> Enum.filter(&(&1 =~ "partitions="))
      assert [scan] = scans
      assert scan =~ "partitions=1/3"
    end
  end

  test "is ready once every migration is in the ledger", ctx do
    assert Warehouse.ready?([])
    last = Schema.migrations() |> Enum.map(& &1.version) |> Enum.max()

    query!(
      ctx.admin,
      "DELETE FROM #{ctx.name}.#{SchemaMigrator.ledger_table()} WHERE version = #{last}"
    )

    refute Warehouse.ready?([])
  end

  describe "the errors of the warehouse" do
    setup do
      rows = for n <- 1..8, do: log("trap-#{n}", @noon, @head <> "abc", trap("abc"))
      store!(:logs, rows)
      target = Enum.find(Target.all(true), &(&1.name == "starrocks.logs"))
      {:ok, rows} = Warehouse.page(target, {:candidates, @before}, {nil, nil}, nil, 200, [])
      changes = for row <- rows, do: {row, %{row.columns | "body" => "changed"}}
      {:ok, target: target, changes: changes}
    end

    test "a value that is too long is refused, and only its row", ctx do
      [{row, columns} | others] = ctx.changes
      too_long = %{columns | "body" => String.duplicate("a", 1_048_577)}

      assert Warehouse.update(ctx.target, others ++ [{row, too_long}], []) ==
               {:ok, %{written: 7, missed: [], refused: [row]}}

      bodies = Map.new(rows("logs"), &{&1["id"], &1["body"]})
      assert bodies[row.id] == @head <> "abc"
      assert Enum.count(bodies, fn {_id, body} -> body == "changed" end) == 7
    end

    test "a statement that is wrong is refused" do
      for sql <- ["UPDATE logs SET WHERE", "UPDATE logs SET no_such_column = 1 WHERE id = 'a'"] do
        assert {:error, {:starrocks_mysql, message}} = MySQL.query(sql, timeout: 60_000)
        assert Warehouse.error_kind(message) == :refused, message
        # The message is the server's alone. A statement can hold any words.
        refute message =~ "insert_timeout"
      end
    end

    test "a missing privilege, a time limit and an ended statement are not a row's fault", ctx do
      query!(ctx.admin, "CREATE USER '#{ctx.name}' IDENTIFIED BY 'example-password'")
      on_exit(fn -> admin_query!("DROP USER '#{ctx.name}'") end)
      query!(ctx.admin, "GRANT SELECT ON TABLE #{ctx.name}.logs TO USER '#{ctx.name}'")

      {:ok, _reader} =
        Env.config()
        |> Keyword.merge(user: ctx.name, password: "example-password")
        |> MySQL.connection_opts()
        |> Keyword.merge(name: :snmp_scrub_live_reader, pool_size: 1)
        |> connect()

      test = self()

      reader = fn sql ->
        send(test, :sent)

        case MySQL.query(sql, conn: :snmp_scrub_live_reader, timeout: 60_000) do
          {:ok, %{rows: rows}} -> {:ok, rows}
          {:error, {:starrocks_mysql, message}} -> {:error, Warehouse.error_kind(message)}
        end
      end

      assert {:ok, [_ | _]} = reader.("SELECT id FROM #{ctx.name}.logs")
      assert_received :sent

      assert {:error, :unavailable} =
               Warehouse.update(ctx.target, ctx.changes, warehouse_query: reader)

      # The chunk is not halved.
      assert_received :sent
      refute_received :sent

      slow = "UPDATE #{ctx.name}.logs SET body = 'slow' WHERE id = 'trap-1' AND sleep(30)"
      limited = "UPDATE /*+ SET_VAR(insert_timeout = 1) */" <> String.trim_leading(slow, "UPDATE")

      assert {:error, %MyXQL.Error{message: message}} =
               MyXQL.query(ctx.admin, limited, [], query_type: :text)

      assert message =~ "reached its timeout"
      assert Warehouse.error_kind(message) == :too_long

      assert Enum.all?(rows("logs"), &(&1["body"] == @head <> "abc"))
    end
  end

  # Rows

  defp store_history! do
    route = %{"bgp" => %{"community" => "64500:100"}}
    midnight = ~U[2026-01-06 00:00:00.000000Z]
    custom = trap(@community)

    store!(:logs, [
      log("trap", @noon, @head <> @community, trap(@community)),
      log("custom", DateTime.shift(@noon, day: 1), @words <> @community <> " received", custom),
      log("bgp-1", @noon, "it's route\\ community 64500:100", route),
      log("bgp-2", midnight, "community\0 64500:100", nil),
      log("plain-1", @noon, nil, nil),
      log("plain-2", @noon, "a \\ notice '%_' \u{1F389}", %{"path" => "C:\\it's"}),
      # The end of a window, the start of the next, and both around midnight.
      log("edge-1", ~U[2026-01-05 12:59:59.999999Z], @head <> "abc", trap("abc")),
      log("edge-2", ~U[2026-01-05 13:00:00.000000Z], @head <> "abc", trap("abc")),
      log("edge-3", ~U[2026-01-05 23:59:59.999999Z], @head <> "abc", trap("abc")),
      log("edge-4", midnight, @head <> "abc", trap("abc")),
      # No body, and the varbind alone.
      log("nil-body", @noon, nil, trap("abc"))
      # More rows of one time than a page takes, told apart by their ids alone.
      | for(n <- 1..5, do: log("same-#{n}", @noon, @head <> "abc", trap("abc")))
    ])

    store!(:events, [
      event("promoted", @noon, @head <> @community, %{"log_attributes" => trap(@community)}),
      # Copies of the text, without the attributes that explain it.
      event("copy", DateTime.shift(@noon, day: 3), "Rule fired: " <> @head <> @community, %{
        "note" => @head <> @community
      }),
      event("custom-copy", midnight, @words <> @community <> " received", %{
        "note" => "Rule fired: " <> @words <> @community <> " received"
      }),
      # Found by the words as the document spells them.
      event("custom-note", midnight, nil, %{"note" => @words <> @community <> " received"}),
      event("plain-event", @noon, "an event", nil),
      event("bgp-event", @noon, "community 64500:100", route)
    ])
  end

  defp check_logs(logs) do
    body = Map.new(logs, &{&1["id"], &1["body"]})
    attributes = Map.new(logs, &{&1["id"], &1["attributes"] && Jason.decode!(&1["attributes"])})
    traps = ["trap", "edge-1", "edge-2", "edge-3", "edge-4" | for(n <- 1..5, do: "same-#{n}")]

    for id <- traps, do: assert(body[id] == @head <> "[REDACTED]", id)
    for id <- ["custom", "nil-body" | traps], do: assert(attributes[id] == redacted_trap(), id)
    assert body["custom"] == @words <> "[REDACTED] received"
    assert body["nil-body"] == nil
  end

  defp check_events(events) do
    message = Map.new(events, &{&1["id"], &1["message"]})
    unmapped = Map.new(events, &{&1["id"], &1["unmapped"] && Jason.decode!(&1["unmapped"])})
    custom = @words <> "[REDACTED] received"

    assert message["promoted"] == @head <> "[REDACTED]"
    assert unmapped["promoted"] == %{"log_attributes" => redacted_trap()}
    assert message["copy"] == "Rule fired: " <> @head <> "[REDACTED]"
    assert unmapped["copy"] == %{"note" => @head <> "[REDACTED]"}
    assert message["custom-copy"] == custom
    assert unmapped["custom-copy"] == %{"note" => "Rule fired: " <> custom}
    assert unmapped["custom-note"] == %{"note" => custom}
  end

  defp trap(community), do: trap(community, "OCTET STRING: " <> community)
  defp redacted_trap, do: trap("[REDACTED]", "[REDACTED]")

  defp trap(community, value) do
    %{
      "serviceradar.ingest" => %{"subject" => "logs.snmp"},
      "snmp" => %{
        "version" => "V2C",
        "community" => community,
        "detail" => community,
        "varbinds" => [%{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => value}]
      }
    }
  end

  defp log(id, time, body, attributes) do
    %{
      id: id,
      timestamp: time,
      observed_timestamp: time,
      severity_text: "WARN",
      severity_number: 13,
      body: body,
      source: if(attributes["snmp"], do: "snmp", else: "syslog"),
      source_ip: "192.0.2.10",
      attributes: attributes,
      resource_attributes: ~s({ "site" : "SITE01" }),
      created_at: time
    }
  end

  defp event(id, time, message, unmapped) do
    %{
      id: id,
      time: time,
      class_uid: 1008,
      category_uid: 1,
      type_uid: 100_801,
      activity_id: 1,
      severity_id: 4,
      severity: "High",
      message: message,
      log_name: "events.ocsf.processed",
      metadata: %{"product" => %{"name" => "example"}},
      unmapped: unmapped,
      device: %{"hostname" => "host01.example.com"},
      created_at: time
    }
  end

  defp store!(dataset, rows) do
    count = length(rows)
    config = Env.config() |> Keyword.take([:fe_http, :database, :user, :password]) |> Map.new()

    assert {:ok, %{loaded: ^count}} = Destination.persist_warehouse(dataset, rows, config: config)
  end

  # The job

  defp run_pass(opts \\ []) do
    test = self()

    recorded = fn sql ->
      send(test, {:statement, sql})
      query(sql)
    end

    targets = Enum.filter(Target.all(true), &(&1.store == Warehouse))
    opts = Keyword.put(opts, :warehouse_query, recorded)
    pass = finish(Pass.resume(Pass.new_position(), targets, @before, opts))
    {pass, received_statements()}
  end

  defp finish(%{target: nil} = pass), do: pass

  defp finish(pass) do
    assert {:ok, next} = Pass.step(pass)
    finish(next)
  end

  defp received_statements do
    receive do
      {:statement, sql} -> [sql | received_statements()]
    after
      0 -> []
    end
  end

  # The warehouse

  defp query(sql) do
    with {:ok, %{rows: rows}} <- MySQL.query(sql, timeout: 300_000), do: {:ok, rows}
  end

  defp rows(table) do
    {:ok, %{columns: columns, rows: rows}} =
      MySQL.query("SELECT * FROM #{Env.table(table)} ORDER BY id")

    Enum.map(rows, &(columns |> Enum.zip(&1) |> Map.new()))
  end

  defp changed_columns(before, now) do
    assert Enum.map(before, & &1["id"]) == Enum.map(now, & &1["id"])

    for {old, new} <- Enum.zip(before, now), old != new do
      {old["id"], for({column, value} <- old, value != new[column], do: column)}
    end
  end

  # The shipped statements for logs, events and the ledger, and no other table.
  defp create_tables!(admin, database) do
    migrations =
      for migration <- Schema.migrations() do
        statements =
          Enum.filter(
            migration.statements,
            &(&1 =~ ~r/^(CREATE TABLE IF NOT EXISTS|ALTER TABLE) serviceradar\.(logs|events)\s/)
          )

        %{migration | statements: statements}
      end

    assert {:ok, [_ | _]} =
             SchemaMigrator.migrate(
               query: &admin_query(admin, &1),
               database: database,
               create_database: false,
               migrations: migrations,
               replication_num: 1,
               retention_days: [],
               try_lock: fn run -> run.(fn -> :ok end) end,
               workload_groups: fn _query -> :ok end
             )
  end

  defp admin_query(admin, sql) do
    case MyXQL.query(admin, sql, [], query_type: :text, timeout: 300_000) do
      {:ok, result} -> {:ok, %{rows: result.rows || [], num_rows: result.num_rows}}
      {:error, %MyXQL.Error{message: message}} -> {:error, {:starrocks_mysql, message}}
      {:error, reason} -> {:error, reason}
    end
  end

  # The connections of the test are closed when it exits.
  defp admin_query!(sql) do
    {:ok, admin} =
      Env.config() |> MySQL.connection_opts() |> Keyword.drop([:name, :database]) |> connect()

    query!(admin, sql)
  end

  defp query!(conn, sql), do: MyXQL.query!(conn, sql, [], query_type: :text)
  defp connect(opts), do: MyXQL.start_link(Keyword.put_new(opts, :pool_size, 1))

  defp required_env(name) do
    System.get_env(name) || raise "set #{name} to run the StarRocks live tests"
  end
end
