defmodule ServiceRadar.Observability.SnmpCommunityScrubWorkerDBTest do
  # The first row of a day creates a chunk, which locks the table until the test ends.
  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog
  import ServiceRadar.TestSupport.SnmpCommunityScrubFixtures

  alias ServiceRadar.Observability.SnmpCommunityScrubWorker, as: Worker
  alias ServiceRadar.TestSupport

  @moduletag :integration

  # Every value below is invented.
  @community community()
  @text text()
  @redacted_text redacted_text()
  @now now()
  @later DateTime.shift(@now, hour: 2)

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "redacts a stored trap's log row and nothing else" do
    log = insert_log!(@text, attributes())

    route =
      insert_log!("route community 64500:100", ~s({ "bgp" : {"community": "64500:100"}}),
        source: "syslog"
      )

    log_before = row("logs", log)
    route_before = row("logs", route)

    assert :ok = run_to_end(insert_job!())

    log_after = row("logs", log)
    assert log_after["body"] == @redacted_text
    assert Jason.decode!(log_after["attributes"]) == redacted_attributes()

    unchanged = &Map.drop(&1, ["body", "attributes"])
    assert unchanged.(log_after) == unchanged.(log_before)
    assert row("logs", route) == route_before
  end

  test "finds a community in any case of letters" do
    logs =
      for text <- ["SNMP community: ", "SNMP_COMMUNITY=", "Snmp-Community="],
          do: {text, insert_log!(text <> @community, nil, source: "syslog")}

    assert :ok = run_to_end(insert_job!())

    for {text, log} <- logs, do: assert(row("logs", log)["body"] == text <> "[REDACTED]")
  end

  test "finds a refused name in a text that does not name SNMP" do
    alert = insert_alert!("Request refused, Community Name: " <> @community, nil, %{})

    assert :ok = run_to_end(insert_job!())
    assert row("alerts", alert)["title"] == "Request refused, Community Name: [REDACTED]"
  end

  test "reports pending alert inputs as unresolved without rewriting queued payloads" do
    payload = %{
      "id" => "kept",
      "message" => @text,
      "unmapped" => %{"log_attributes" => Jason.decode!(attributes())}
    }

    pending_id = Ecto.UUID.bingenerate()

    query!(
      """
      INSERT INTO platform.lifecycle_pending_admissions
        (occurrence_id, lane, event_time, event_id, occurrence)
      VALUES ($1, 'event', $2, $1, $3)
      """,
      [pending_id, @now, payload]
    )

    revision = %{"id" => Ecto.UUID.generate(), "signal" => "event", "name" => "example-rule"}
    initial_bytes = byte_size(Jason.encode!(payload)) + byte_size(Jason.encode!(revision))

    [[work_id]] =
      query!(
        """
        INSERT INTO platform.alert_evaluation_work
          (id, rule_id, source_key, position, signal, rule_revision, payload, payload_bytes, available_at)
        VALUES ($1, $2, $3, 1, 'event', $4, $5, $6, $7)
        RETURNING id
        """,
        [
          Ecto.UUID.bingenerate(),
          Ecto.UUID.dump!(revision["id"]),
          "event:source-1",
          revision,
          payload,
          initial_bytes,
          @now
        ]
      )

    job = insert_job!()
    assert {:cancel, reason} = run_to_end(job)
    assert reason =~ "2 rows could not be written"
    refute inspect({reason, reload(job).args}) =~ @community

    assert [[^payload]] =
             query!(
               "SELECT occurrence FROM platform.lifecycle_pending_admissions WHERE occurrence_id = $1",
               [pending_id]
             )

    assert [[^payload, ^initial_bytes]] =
             query!(
               "SELECT payload, payload_bytes FROM platform.alert_evaluation_work WHERE id = $1",
               [work_id]
             )
  end

  test "reports unreadable and copy-only pending alert inputs as unchecked without modifying them" do
    truncated = %{
      "body" => ~s({"event":"trap","snmp":{"community":"example-pending"},"password":"p")
    }

    copy_only = %{"message" => @text, "unmapped" => %{}}

    pending_id = Ecto.UUID.bingenerate()

    query!(
      """
      INSERT INTO platform.lifecycle_pending_admissions
        (occurrence_id, lane, event_time, event_id, occurrence)
      VALUES ($1, 'event', $2, $1, $3)
      """,
      [pending_id, @now, copy_only]
    )

    revision = %{"id" => Ecto.UUID.generate(), "signal" => "event", "name" => "example-rule"}
    initial_bytes = byte_size(Jason.encode!(truncated)) + byte_size(Jason.encode!(revision))

    [[work_id]] =
      query!(
        """
        INSERT INTO platform.alert_evaluation_work
          (id, rule_id, source_key, position, signal, rule_revision, payload, payload_bytes, available_at)
        VALUES ($1, $2, $3, 1, 'event', $4, $5, $6, $7)
        RETURNING id
        """,
        [
          Ecto.UUID.bingenerate(),
          Ecto.UUID.dump!(revision["id"]),
          "event:source-unchecked",
          revision,
          truncated,
          initial_bytes,
          @now
        ]
      )

    job = insert_job!()
    assert {:cancel, reason} = run_to_end(job)
    assert reason =~ "2 rows could not be checked"
    refute inspect({reason, reload(job).args}) =~ @community
    refute inspect({reason, reload(job).args}) =~ "example-pending"

    assert [[^copy_only]] =
             query!(
               "SELECT occurrence FROM platform.lifecycle_pending_admissions WHERE occurrence_id = $1",
               [pending_id]
             )

    assert [[^truncated, ^initial_bytes]] =
             query!(
               "SELECT payload, payload_bytes FROM platform.alert_evaluation_work WHERE id = $1",
               [work_id]
             )
  end

  test "a run that stops continues where it stopped, and a second job changes nothing" do
    # No trap, so that no page needs a sweep for its copies.
    logs = for _ <- 1..5, do: insert_log!("SNMP community: " <> @community, nil)
    job = insert_job_at!("cnpg.logs")

    # With no time to run, every run writes one page: the rows go in steps of two.
    for count <- [2, 4, 5] do
      assert {:snooze, 60} = run(job, @later, page_rows: 2, run_ms: 0)
      bodies = Enum.map(logs, &row("logs", &1)["body"])
      assert Enum.count(bodies, &(&1 == "SNMP community: [REDACTED]")) == count
    end

    assert {:snooze, 3600} = run(job, @later)
    cleaned = Enum.map(logs, &version("logs", &1))

    assert :ok = run(insert_job_at!("cnpg.logs"), @later)
    assert Enum.map(logs, &version("logs", &1)) == cleaned
  end

  test "a row that arrives after the first pass is found by the check" do
    text = "SNMP community: "
    insert_log!(text <> @community, nil)
    job = insert_job_at!("cnpg.logs")
    assert {:snooze, 3600} = run(job, @later)

    late = insert_log!(text <> @community, nil)

    assert {:snooze, 3600} = run(job, @later)
    assert row("logs", late)["body"] == text <> "[REDACTED]"
    assert :ok = run(job, @later)
  end

  test "waits until an hour after the last core node of an earlier release" do
    log = insert_log!(@text, attributes())
    job = insert_job!()
    test = self()

    ask = fn now, answer ->
      multicall = fn nodes, module, function, [], _timeout ->
        send(test, {:asked, nodes, function_exported?(module, function, 0)})
        [answer]
      end

      run(job, now, core_nodes: [:"core@host01.example.com"], multicall: multicall)
    end

    undefined = {:error, {:exception, :undef, []}}
    assert {:snooze, 300} = run(job, @now)
    assert {:snooze, 300} = ask.(@later, undefined)
    assert_received {:asked, [:"core@host01.example.com"], true}

    assert {:snooze, 60} = ask.(DateTime.shift(@later, minute: 59), {:ok, Worker.version()})
    assert row("logs", log)["body"] == @text

    assert {:snooze, 3600} = ask.(DateTime.shift(@later, hour: 1), {:ok, Worker.version()})
    assert row("logs", log)["body"] == @redacted_text
  end

  test "keeps its place while a node does not answer or is old, but then checks again" do
    insert_log!("clean", Jason.encode!(redacted_attributes()))
    job = insert_job!()
    ask = &run(job, &1, core_nodes: [:"core@host01.example.com"], multicall: &2)
    answer = fn answer -> fn _nodes, _module, _function, _args, _timeout -> [answer] end end

    # Nothing is left to redact, so this pass would be the last one.
    assert {:snooze, 300} = run(job, @now)
    assert {:snooze, _} = run(job, @later, run_ms: 0)
    place = Map.take(reload(job).args, ["target", "time", "id"])
    assert place["target"]

    for no <- [{:error, {:erpc, :timeout}}, {:error, {:exception, :undef, []}}] do
      assert {:snooze, 300} = ask.(@later, answer.(no))
      assert Map.take(reload(job).args, ["target", "time", "id"]) == place
    end

    much_later = DateTime.shift(@later, hour: 2)
    assert {:snooze, 3600} = run(job, much_later)
    assert :ok = run(job, much_later)
  end

  test "does not finish as clean when a row cannot be read, and reports only its count" do
    broken = String.slice(attributes(), 0..-3//1)
    log = insert_log!(@text, broken)
    job = insert_job!()

    logged =
      capture_log(fn ->
        assert {:cancel, result} = run_to_end(job)
        assert result =~ "1 rows could not be checked"
      end)

    assert logged =~ ~r/ended: .* could not be checked/
    refute logged =~ @community
    assert %{"body" => @text, "attributes" => ^broken} = row("logs", log)
    refute inspect(reload(job).args) =~ @community
  end

  test "counts the trap rows that hold no trap attributes, whatever else they hold" do
    ingest = ingest_attributes() |> Map.delete("bgp") |> Jason.encode!()
    insert_log!(@text, nil)
    insert_log!(@text, ingest)
    insert_log!("custom text " <> @community, ingest, source: "192.0.2.10:1620")

    # Clean, not a trap, or stored by this release.
    insert_log!(@redacted_text, ingest)
    insert_log!("custom text", nil, source: "syslog")
    insert_log!(head() <> "synthetic notice", ingest, time: @later)
    insert_log!(head() <> "bgp community", ingest, time: @later)

    assert {:cancel, result} = run_to_end(insert_job!())
    assert result =~ "3 rows could not be checked"
  end

  test "counts a row that a node of an earlier release stored after it was last seen" do
    alert = insert_alert!(head() <> "synthetic notice", nil, %{})

    query!("UPDATE platform.alerts SET created_at = $1 WHERE id = $2", [
      @now |> DateTime.shift(minute: 2) |> DateTime.to_naive(),
      alert
    ])

    assert {:cancel, result} = run_to_end(insert_job!())
    assert result =~ "1 rows could not be checked"
  end

  test "begins again when the table it was in is not listed any more" do
    log = insert_log!(@text, attributes())

    # The warehouse was disabled between two runs.
    assert {:snooze, 3600} = run(insert_job_at!("starrocks.events"), @later)
    assert row("logs", log)["body"] == @redacted_text
  end

  test "stops when another node has taken the job over" do
    job = insert_job!()
    opts = [now: @now, core_nodes: [], warehouse?: false]
    assert {:snooze, 300} = Worker.run(job, opts)

    assert {:error, :taken_over} = Worker.run(job, opts)
  end

  # The physical version of a row, which every write replaces.
  defp version(table, id) do
    [[version]] = query!("SELECT ctid::text FROM platform.#{table} WHERE id = $1", [id])
    version
  end
end
