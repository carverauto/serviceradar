defmodule ServiceRadar.Observability.SnmpCommunityScrubLimitsDBTest do
  @moduledoc "Statements that take too long and texts that are too large."
  # The first row of a day creates a chunk, which locks the table until the test ends.
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SnmpCommunityScrubFixtures

  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Observability.SnmpCommunityScrub.Page
  alias ServiceRadar.Observability.SnmpCommunityScrub.Postgres
  alias ServiceRadar.Observability.SnmpCommunityScrub.Target
  alias ServiceRadar.TestSupport

  @moduletag :integration

  # Every value below is invented.
  @text text()
  @later DateTime.shift(now(), hour: 2)

  # Has no end, so the server reaches the time limit however fast it is. A lock would need a
  # second connection, which only a serial test may have.
  @endless "(WITH RECURSIVE n AS (SELECT 1 UNION ALL SELECT 1 FROM n) SELECT count(*)::text FROM n)"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "reads a smaller part of a table after the server ended a statement at its time limit" do
    ids = %{
      "cnpg.logs" => insert_log!(@text, nil, time: ~U[2026-01-05 10:30:00Z]),
      "cnpg.alerts" => insert_alert!(@text, nil, %{})
    }

    # A table without a time column is read in the order of its ids.
    for {name, cursor} <- [
          {"cnpg.logs", {~N[2026-01-05 10:00:00], nil}},
          {"cnpg.alerts", {nil, nil}}
        ] do
      target = Enum.find(Target.all(false), &(&1.name == name))
      read = &Page.read(&1, {:copies, []}, cursor, 3_600, &2, &3)

      assert {:ok, [], ^cursor, 4} = read.(%{target | origin: @endless}, 1, statement_ms: 200)

      assert {:error, {:too_long, _skip}} =
               read.(%{target | origin: @endless}, 20_000, statement_ms: 200)

      assert {:ok, rows, _next, _part} = read.(target, 4, [])
      assert Ecto.UUID.load!(ids[name]) in Enum.map(rows, & &1.id)
    end
  end

  test "the first statement timeout stops a page of CNPG updates" do
    target = Enum.find(Target.all(false), &(&1.name == "cnpg.logs"))
    ids = for _ <- 1..2, do: @text |> insert_log!(nil) |> Ecto.UUID.load!()
    cursor = {~N[2026-01-05 10:00:00], nil}
    assert {:ok, rows, _, _} = Page.read(target, {:copies, []}, cursor, 3_600, 1, [])

    changes = for row <- rows, row.id in ids, do: {row, %{row.columns | "body" => "clean"}}
    assert length(changes) == 2
    blocked = %{target | id: "COALESCE((#{@endless})::uuid, id)"}

    assert {:error, {:too_long, 0}} = Postgres.update(blocked, changes, statement_ms: 200)
  end

  test "a failed warehouse read waits for an outage but ends incomplete on refusal" do
    job = insert_job_at!("starrocks.logs")
    versions = Enum.map(Schema.migrations(), &[&1.version])

    attempt = fn reason ->
      query = fn
        "SELECT version" <> _ -> {:ok, versions}
        _ -> {:error, reason}
      end

      run(job, @later, warehouse?: true, warehouse_query: query)
    end

    assert {:snooze, 300} = attempt.(:unavailable)
    assert {:cancel, result} = attempt.(:refused)
    assert result =~ "starrocks.logs"
    assert result =~ "incomplete"
  end

  test "counts a row whose text is too large for a pattern, and goes on" do
    text = "SNMP community: example-value, password " <> String.duplicate("a_", 1_000_000) <> "="
    large = insert_log!(text, nil, source: "syslog")
    log = insert_log!("SNMP community: " <> community(), nil, source: "syslog")

    assert {:snooze, 3600} = run(insert_job_at!("cnpg.logs"), @later)
    assert row("logs", large)["body"] == text
    assert row("logs", log)["body"] == "SNMP community: [REDACTED]"

    assert {:cancel, result} = run(insert_job_at!("cnpg.logs"), @later)
    assert result =~ "1 rows could not be checked"
  end

  test "reports a copy of a trap in a row with a text that is too large for a pattern" do
    text = "unit 7 sent #{community()} today"
    note = "password " <> String.duplicate("a_", 1_000_000) <> "="
    log = insert_log!(text, attributes())
    alert = insert_alert!(text, note, %{})

    assert {:cancel, result} = run_to_end(insert_job!())
    assert result =~ "0 rows could not be written and 1 rows could not be checked"
    assert row("logs", log)["body"] == "unit 7 sent [REDACTED] today"

    assert %{"title" => "unit 7 sent [REDACTED] today", "description" => ^note} =
             row("alerts", alert)
  end
end
