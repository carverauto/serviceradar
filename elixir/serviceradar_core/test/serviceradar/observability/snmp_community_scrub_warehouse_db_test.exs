defmodule ServiceRadar.Observability.SnmpCommunityScrubWarehouseDBTest do
  @moduledoc """
  The warehouse half of the job, against two tables that stand in for StarRocks.

  The job's own SQL runs on them; only what PostgreSQL spells differently is
  translated: quoted names, `instr` and the backslash escapes of a string.
  """
  # The first row of a day creates a chunk, which locks the table until the test ends.
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SnmpCommunityScrubFixtures, only: [insert_job_at!: 1]

  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Observability.SnmpCommunityScrubWorker, as: Worker
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  # Every value below is invented. The quote and the backslash have to survive SQL.
  # It lacks the word "community", so that no row is found only because of its value.
  @community "example-'value\\"
  @head "SNMP trap 1.3.6.1.4.1.99999.0.1 from 192.0.2.10: "
  @text @head <> @community
  @redacted_text @head <> "[REDACTED]"
  @time ~N[2026-01-05 10:20:30.123456]
  @now ~U[2026-01-10 00:00:00Z]
  @later ~U[2026-01-10 02:00:00Z]

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    query!("CREATE TEMP TABLE warehouse_versions (version int)")
    for %{version: version} <- Schema.migrations(), do: insert_version!(version)

    query!("""
    CREATE TEMP TABLE warehouse_logs (
      id text, "timestamp" timestamp, body text, source text, severity_text text,
      attributes text, resource_attributes text, scope_attributes text,
      PRIMARY KEY (id, "timestamp")
    )
    """)

    query!("""
    CREATE TEMP TABLE warehouse_events (
      id text, "time" timestamp, message text, metadata text, unmapped text,
      severity text, log_name text, PRIMARY KEY (id, "time")
    )
    """)

    job = %{} |> Worker.new() |> Repo.insert!()
    {:ok, job: Repo.get!(Oban.Job, job.id)}
  end

  test "redacts the logs and events of the warehouse and nothing else in them", %{job: job} do
    log = insert_log!("log-1", @text, attributes(@community))
    # The same id at another time is another row.
    note = ~s({ "note": "plain" })
    insert_log!("log-1", "it's a \\ notice", note, ~N[2026-01-05 10:20:31], "syslog")
    insert_log!("log-3", @text, attributes(@community), ~N[2026-01-05 10:20:32])
    route = ~s({ "bgp": {"community": "64500:100"} })
    insert_log!("log-2", "route community 64500:100", route, @time, "syslog")

    insert_event!("event-1", @text, %{"log_attributes" => decoded_attributes(@community)})
    insert_event!("event-2", "Rule fired: " <> @text, %{"note" => @text})
    others = ~s(id = 'log-2' OR id = 'log-1' AND "timestamp" <> '#{@time}')
    others_before = rows("warehouse_logs", others)

    assert {:snooze, 300} = run(job, @now)
    assert {:snooze, 3600} = run(job, @later)

    assert [cleaned] = rows("warehouse_logs", ~s(id = 'log-1' AND "timestamp" = '#{@time}'))
    assert cleaned["body"] == @redacted_text
    assert Jason.decode!(cleaned["attributes"]) == decoded_attributes("[REDACTED]")
    assert Map.drop(cleaned, ["body", "attributes"]) == Map.drop(log, ["body", "attributes"])

    assert rows("warehouse_logs", others) == others_before
    assert [%{"body" => @redacted_text}] = rows("warehouse_logs", "id = 'log-3'")

    assert [promoted, fired] = rows("warehouse_events", "true")
    assert promoted["message"] == @redacted_text

    assert Jason.decode!(promoted["unmapped"]) ==
             %{"log_attributes" => decoded_attributes("[REDACTED]")}

    assert fired["message"] == "Rule fired: " <> @redacted_text
    assert Jason.decode!(fired["unmapped"]) == %{"note" => @redacted_text}

    flush()
    assert :ok = run(job, @later)
    refute_received {:statement, "UPDATE" <> _}
  end

  test "still redacts what CNPG kept from before the warehouse", %{job: job} do
    [[id]] =
      query!(
        """
        INSERT INTO platform.logs ("timestamp", body, source, attributes)
        VALUES ($1, $2, 'snmp', $3) RETURNING id
        """,
        [DateTime.from_naive!(@time, "Etc/UTC"), @text, attributes(@community)]
      )

    assert {:snooze, 300} = run(job, @now)
    assert {:snooze, 3600} = run(job, @later)
    assert [[@redacted_text]] = query!("SELECT body FROM platform.logs WHERE id = $1", [id])
  end

  test "sends the warehouse no statement that holds a community", %{job: job} do
    insert_log!("log-1", @text, attributes(@community))
    insert_log!("log-2", @head <> "secret words", attributes("secret words"))

    # Nothing in the event tells where a community ends.
    insert_event!("event-1", "Rule fired: " <> @head <> "secret words", %{
      "fired" => "Stateful rule Link triggered for snmp.community=secret words (1/3 in 300s)",
      "note" => @text
    })

    flush()

    assert {:snooze, 300} = run(job, @now)
    assert {:snooze, 3600} = run(job, @later)

    assert [event] = rows("warehouse_events", "true")
    assert event["message"] == "Rule fired: " <> @redacted_text

    assert Jason.decode!(event["unmapped"]) == %{
             "fired" =>
               "Stateful rule Link triggered for snmp.community=[REDACTED] (1/3 in 300s)",
             "note" => @redacted_text
           }

    statements = flush()
    assert Enum.any?(statements, &String.starts_with?(&1, "UPDATE"))
    for word <- ["example-", "secret", "words"], do: refute(Enum.any?(statements, &(&1 =~ word)))
  end

  for {kind, prefix, other} <- [
        {:standard, @head, @head},
        {:custom, "unit 7 sent ", "unit 8 sent "}
      ] do
    test "masks #{kind} copies across checkpoints without emitting sibling values", %{job: job} do
      first = unquote(prefix)
      second = unquote(other)

      one = ~N[2026-01-05 23:20:30]
      two = ~N[2026-01-06 10:20:30]
      insert_log!("log-1", first <> "alpha-secret", attributes("alpha-secret"), one)
      insert_log!("log-2", second <> "beta-secret", attributes("beta-secret"), two)

      insert_event!("event-1", "Rule fired", %{
        "first" => first <> "alpha-secret",
        "second" => second <> "beta-secret"
      })

      flush()
      assert {:snooze, 300} = run(job, @now)

      # Interrupt after the first source, then resume the stored job without its in-memory evidence.
      until_first_edit(job, 128)
      assert [event] = rows("warehouse_events", "true")

      assert Jason.decode!(event["unmapped"]) == %{
               "first" => first <> "[REDACTED]",
               "second" => second <> "beta-secret"
             }

      refute inspect(Repo.get!(Oban.Job, job.id).args) =~ "alpha-secret"

      assert {:snooze, 3600} = run(job, @later)
      assert :ok = run(job, @later)
      assert [event] = rows("warehouse_events", "true")

      assert Jason.decode!(event["unmapped"]) == %{
               "first" => first <> "[REDACTED]",
               "second" => second <> "[REDACTED]"
             }

      statements = flush()
      assert Enum.any?(statements, &String.starts_with?(&1, "UPDATE"))

      for word <- ["alpha-secret", "beta-secret"],
          do: refute(Enum.any?(statements, &(&1 =~ word)))
    end
  end

  defp until_first_edit(_job, 0), do: flunk("no copy written before checkpoint limit")

  defp until_first_edit(job, remaining) do
    assert {:snooze, 60} =
             Worker.run(Repo.get!(Oban.Job, job.id),
               now: @later,
               core_nodes: [],
               warehouse?: true,
               warehouse_query: &warehouse/1,
               page_rows: 1,
               run_ms: 0
             )

    assert [event] = rows("warehouse_events", "true")
    if event["unmapped"] =~ "alpha-secret", do: until_first_edit(job, remaining - 1)
  end

  test "finds a community in any case of letters", %{job: job} do
    insert_log!("log-1", "SNMP_COMMUNITY=example-value", nil, @time, "syslog")
    assert {:snooze, 300} = run(job, @now)
    assert {:snooze, 3600} = run(job, @later)
    assert [%{"body" => "SNMP_COMMUNITY=[REDACTED]"}] = rows("warehouse_logs", "true")
  end

  test "finds the copies of a text that a custom trap rule wrote", %{job: job} do
    words = "it's a notice with \"key\" "
    insert_log!("log-1", words <> @community, attributes(@community))
    insert_event!("event-1", words <> @community, %{"note" => words <> @community})
    assert {:snooze, 300} = run(job, @now)
    assert {:snooze, 3600} = run(job, @later)

    assert [%{"body" => body}] = rows("warehouse_logs", "true")
    assert [%{"message" => message, "unmapped" => unmapped}] = rows("warehouse_events", "true")
    assert [body, message] == List.duplicate(words <> "[REDACTED]", 2)
    assert Jason.decode!(unmapped) == %{"note" => words <> "[REDACTED]"}
  end

  # Each text is known only from its own trap, so each page needs a sweep for its copies.
  test "sweeps once a day for the copies of texts that differ", %{job: job} do
    for hour <- [0, 7, 23], day <- 5..6 do
      time = NaiveDateTime.new!(Date.new!(2026, 1, day), Time.new!(hour, 30, 0))
      text = "notice #{day}-#{hour} for " <> @community
      insert_log!("log-#{day}-#{hour}", text, attributes(@community), time)
      insert_event!("event-#{day}-#{hour}", "Rule fired: " <> text, %{})
    end

    assert {:snooze, 300} = run(job, @now)
    flush()
    assert {:snooze, 3600} = run(job, @later)

    updates = Enum.filter(flush(), &String.starts_with?(&1, "UPDATE"))
    assert Enum.count(updates, &(&1 =~ "serviceradar.logs")) == 2
    assert Enum.count(updates, &(&1 =~ "serviceradar.events")) == 2

    for row <- rows("warehouse_logs", "true"), do: assert(row["body"] =~ ~r/ for \[REDACTED\]\z/)

    for row <- rows("warehouse_events", "true"),
        do: assert(row["message"] =~ ~r/ for \[REDACTED\]\z/)
  end

  test "counts the trap rows from before the tables had attributes", %{job: job} do
    insert_log!("log-1", @text, nil)
    insert_log!("log-2", @redacted_text, nil)
    insert_event!("event-1", "Rule fired: " <> @text, nil)

    insert_event!("event-2", @head <> "synthetic notice", %{
      "log_attributes" => %{"snmp" => %{"varbinds" => []}}
    })

    assert {:snooze, 300} = run(job, @now)
    assert {:cancel, result} = run(job, @later)
    assert result =~ "2 rows could not be checked"
  end

  test "waits while the warehouse is away or has an older schema, and cancels on ledger errors",
       %{job: job} do
    insert_log!("log-1", @text, attributes(@community))
    assert {:snooze, 300} = run(job, @now)

    away = fn _sql -> {:error, :unavailable} end
    assert {:snooze, 300} = run(job, @later, away)

    refused = fn _sql -> {:error, :refused} end
    assert {:cancel, reason} = run(job, @later, refused)
    assert reason =~ "the warehouse schema"
    assert reason =~ "refused"

    timed_out = fn _sql -> {:error, :too_long} end
    assert {:snooze, 300} = run(job, @later, timed_out)
    assert Repo.get!(Oban.Job, job.id).args["settings_timeouts"] == 1
    assert {:snooze, 300} = run(job, @later, timed_out)
    assert Repo.get!(Oban.Job, job.id).args["settings_timeouts"] == 2
    assert {:cancel, reason} = run(job, @later, timed_out)
    assert reason =~ "the warehouse schema"
    assert reason =~ "too_long"

    query!(
      "DELETE FROM warehouse_versions WHERE version = (SELECT max(version) FROM warehouse_versions)"
    )

    assert {:snooze, 300} = run(job, @later)
    assert [%{"body" => @text}] = rows("warehouse_logs", "true")
  end

  test "continues at the same page when the warehouse goes away in a pass", %{job: job} do
    insert_log!("log-1", @text, attributes(@community))
    assert {:snooze, 300} = run(job, @now)

    refuse_updates = fn
      "UPDATE" <> _ -> {:error, :unavailable}
      sql -> warehouse(sql)
    end

    assert {:snooze, 300} = run(job, @later, refuse_updates)
    assert Repo.get!(Oban.Job, job.id).args["target"] == "starrocks.logs"

    assert {:snooze, 3600} = run(job, @later)
    assert [%{"body" => @redacted_text}] = rows("warehouse_logs", "true")
  end

  test "a row the warehouse refuses is found with few statements and counted", %{job: job} do
    ids = for n <- 1..16, do: "log-#{n}!"
    for id <- ids, do: insert_log!(id, @text, attributes(@community))
    assert {:snooze, 300} = run(job, @now)

    test = self()

    refuse_one = fn sql ->
      if sql =~ "UPDATE", do: send(test, :update)
      if sql =~ "UPDATE" and sql =~ "log-1!", do: {:error, :refused}, else: warehouse(sql)
    end

    assert {:snooze, 86_400} = run(job, @later, refuse_one)

    assert [%{"body" => @text}] = rows("warehouse_logs", "id = 'log-1!'")
    others = rows("warehouse_logs", "id <> 'log-1!'")
    assert Enum.all?(others, &(&1["body"] == @redacted_text))
    assert count_messages(:update) < length(ids)
  end

  test "ends when the warehouse never takes a row, and redacts the others", %{job: job} do
    insert_log!("log-1", @text, attributes(@community))
    insert_log!("log-2", "SNMP community: " <> @community, nil)
    insert_event!("event-1", "Rule fired: " <> @text, %{})
    assert {:snooze, 300} = run(job, @now)

    refuse = fn sql ->
      if sql =~ "UPDATE serviceradar.events", do: {:error, :refused}, else: warehouse(sql)
    end

    # The first pass redacts the other log. Only the two after it change nothing.
    for _pass <- 1..2, do: assert({:snooze, 86_400} = run(job, @later, refuse))
    assert {:snooze, 60} = run(job, @later, refuse)
    assert [%{"body" => @text}] = rows("warehouse_logs", "id = 'log-1'")

    assert {:cancel, result} = run(job, @later, refuse)
    assert result =~ "but 1 rows could not be written"
    assert [%{"body" => @redacted_text}] = rows("warehouse_logs", "id = 'log-1'")
  end

  test "ends with incomplete coverage when a single warehouse row persistently times out on update",
       %{
         job: job
       } do
    insert_log!("log-1", @text, attributes(@community))
    insert_log!("log-2", "SNMP community: " <> @community, nil)
    assert {:snooze, 300} = run(job, @now)

    timeout_one = fn sql ->
      if sql =~ "UPDATE serviceradar.logs" and sql =~ "log-1",
        do: {:error, :too_long},
        else: warehouse(sql)
    end

    assert {:snooze, 86_400} = run(job, @later, timeout_one)
    assert [%{"body" => "SNMP community: [REDACTED]"}] = rows("warehouse_logs", "id = 'log-2'")
    assert [%{"body" => @text}] = rows("warehouse_logs", "id = 'log-1'")

    assert {:snooze, 86_400} = run(job, @later, timeout_one)
    assert {:snooze, 60} = run(job, @later, timeout_one)
    assert {:cancel, result} = run(job, @later, timeout_one)
    assert result =~ "but 1 rows could not be written"
  end

  test "reads less of the table after a statement that took too long" do
    job = insert_job_at!("starrocks.logs")

    for minute <- [0, 20, 40] do
      time = NaiveDateTime.new!(~D[2026-01-05], Time.new!(10, minute, 30))
      insert_log!("log-#{minute}", @text, attributes(@community), time)
    end

    # Every window that ends at a full hour or a full day is too long.
    slow = fn sql, page ->
      cond do
        sql =~ ~r/`timestamp` < '[^']+ \d\d:00:00'\s+ORDER BY/ -> {:error, :too_long}
        sql =~ ~r/`timestamp` < '[^']+'\s+ORDER BY/ -> page.(sql)
        true -> warehouse(sql)
      end
    end

    # The next run begins with the smaller part.
    away = fn _sql -> {:error, :unavailable} end
    assert {:snooze, 300} = run(job, @later, &slow.(&1, away))
    assert %{"target" => "starrocks.logs", "part" => 4} = Repo.get!(Oban.Job, job.id).args

    assert {:snooze, 3600} = run(job, @later, &slow.(&1, fn sql -> warehouse(sql) end))
    logs = rows("warehouse_logs", "true")
    assert Enum.map(logs, & &1["body"]) == List.duplicate(@redacted_text, 3)
  end

  test "a trap keeps its text while the warehouse refuses a copy of it", %{job: job} do
    insert_log!("log-1", @text, attributes(@community))
    # Its text does not show the community, but a group key can repeat it.
    other = put_in(decoded_attributes(@community), ["snmp", "detail"], "link down")
    insert_log!("log-2", "another notice", Jason.encode!(other))
    insert_event!("event-1", "Rule fired: " <> @text, %{})
    assert {:snooze, 300} = run(job, @now)

    refuse = fn sql ->
      if sql =~ "UPDATE serviceradar.events", do: {:error, :refused}, else: warehouse(sql)
    end

    assert {:snooze, 86_400} = run(job, @later, refuse)

    assert [%{"body" => @text}, %{"body" => "another notice"} = other] =
             rows("warehouse_logs", "true")

    assert other["attributes"] =~ "example-"

    assert {:snooze, 3600} = run(job, @later)
    assert [%{"message" => "Rule fired: " <> @redacted_text}] = rows("warehouse_events", "true")
    assert [%{"body" => @redacted_text}, other] = rows("warehouse_logs", "true")
    refute other["attributes"] =~ "example-"
    assert :ok = run(job, @later)
  end

  defp run(job, now, warehouse \\ &warehouse/1) do
    Worker.run(Repo.get!(Oban.Job, job.id),
      now: now,
      core_nodes: [],
      warehouse?: true,
      warehouse_query: warehouse
    )
  end

  defp warehouse(sql) do
    send(self(), {:statement, sql})

    translated =
      sql
      |> String.replace("serviceradar.schema_migrations", "warehouse_versions")
      |> String.replace("serviceradar.", "warehouse_")
      |> String.replace("instr(", "strpos(")
      |> String.replace("`", ~s("))
      |> then(&Regex.replace(~r/'(?:[^'\\]|\\.)*'/s, &1, "E\\0"))

    {:ok, Repo.query!(translated).rows}
  end

  defp flush(statements \\ []) do
    receive do
      {:statement, sql} -> flush([sql | statements])
    after
      0 -> statements
    end
  end

  defp count_messages(message, count \\ 0) do
    receive do
      ^message -> count_messages(message, count + 1)
    after
      0 -> count
    end
  end

  defp decoded_attributes(community) do
    %{
      "snmp" => %{
        "version" => "V2C",
        "community" => community,
        "detail" => community,
        "varbinds" => []
      },
      "path" => "C:\\spool\\it's"
    }
  end

  defp attributes(community), do: community |> decoded_attributes() |> Jason.encode!()

  defp insert_version!(version),
    do: query!("INSERT INTO warehouse_versions VALUES ($1)", [version])

  defp insert_log!(id, body, attributes, time \\ @time, source \\ "snmp") do
    query!(
      """
      INSERT INTO warehouse_logs (id, "timestamp", body, source, severity_text, attributes)
      VALUES ($1, $2, $3, $5, 'WARN', $4)
      """,
      [id, time, body, attributes, source]
    )

    List.last(rows("warehouse_logs", "id = '#{id}'"))
  end

  defp insert_event!(id, message, unmapped) do
    query!(
      """
      INSERT INTO warehouse_events (id, "time", message, metadata, unmapped, severity)
      VALUES ($1, $2, $3, '{}', $4, 'High')
      """,
      [id, @time, message, unmapped && Jason.encode!(unmapped)]
    )
  end

  defp rows(table, where) do
    "SELECT to_jsonb(t) FROM #{table} t WHERE #{where} ORDER BY 1"
    |> query!()
    |> List.flatten()
    |> Enum.sort_by(& &1["id"])
  end

  defp query!(sql, params \\ []), do: Repo.query!(sql, params).rows
end
