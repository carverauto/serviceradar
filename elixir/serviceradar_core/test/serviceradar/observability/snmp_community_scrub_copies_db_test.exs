defmodule ServiceRadar.Observability.SnmpCommunityScrubCopiesDBTest do
  @moduledoc "Rows that repeat the text of a trap that another row holds."
  # The first row of a day creates a chunk, which locks the table until the test ends.
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SnmpCommunityScrubFixtures

  alias ServiceRadar.TestSupport

  @moduletag :integration

  # Every value below is invented.
  @community community()
  @head head()
  @text text()
  @redacted_text redacted_text()
  @now now()
  @later DateTime.shift(@now, hour: 2)

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "redacts a copy inside another trap's attributes when the traps are on separate pages" do
    first = insert_log!(@head <> "blue", String.replace(attributes(), @community, "blue"))

    second_attrs =
      attributes()
      |> String.replace(@community, "blue team")
      |> Jason.decode!()
      |> Map.put("note", @head <> "blue")
      |> Jason.encode!()

    second =
      insert_log!(@head <> "blue team", second_attrs, time: ~U[2026-01-07 10:20:30Z])

    assert :ok = run_to_end(insert_job!())
    assert row("logs", first)["body"] == @head <> "[REDACTED]"
    assert row("logs", second)["body"] == @head <> "[REDACTED]"
    assert Jason.decode!(row("logs", second)["attributes"])["note"] == @head <> "[REDACTED]"
  end

  test "redacts what an action kept of a trap, also while it waits, and no other input" do
    log = insert_log!(@text, attributes())

    inputs = %{
      "note" => @text,
      "event" => %{
        "message" => @text,
        "unmapped" => %{"log_attributes" => Jason.decode!(attributes())}
      },
      "extra_vars" => %{"api_token" => "example-token"}
    }

    # An action that needs an approval can stay pending for ever.
    actions =
      for state <- ["succeeded", "polling", "pending"] do
        insert!(
          """
          INSERT INTO platform.northbound_action_invocations
            (action_id, target_snapshots, error_message, input_values, state)
          VALUES ('example.ticket', ARRAY[$1::jsonb, '{"position": 2}'::jsonb], $2, $3, $4)
          RETURNING id
          """,
          [%{"message" => @text}, @text, inputs, state]
        )
      end

    assert :ok = run_to_end(insert_job!())

    for id <- actions do
      assert %{
               "target_snapshots" => [%{"message" => @redacted_text}, %{"position" => 2}],
               "error_message" => @redacted_text,
               "input_values" => %{
                 "note" => @redacted_text,
                 "event" => %{"message" => @redacted_text, "unmapped" => unmapped},
                 "extra_vars" => %{"api_token" => "example-token"}
               }
             } = row("northbound_action_invocations", id)

      assert unmapped == %{"log_attributes" => redacted_attributes()}
    end

    assert row("logs", log)["body"] == @redacted_text
  end

  test "finds a quoted copy inside a serialized action note and keeps the operator argument" do
    text = ~s(link "down")
    masked = ~s([REDACTED] "down")
    log = insert_log!(text, String.replace(attributes(), @community, "link"))

    # The quotes are escaped once in the note and again in the JSONB input column.
    note = Jason.encode!(%{"message" => [text], "args" => [text]})

    action =
      insert!(
        """
        INSERT INTO platform.northbound_action_invocations (action_id, input_values, state)
        VALUES ('example.ticket', $1, 'pending') RETURNING id
        """,
        [%{"note" => note}]
      )

    extra_vars = %{
      "message" => text,
      "body" => text,
      "title" => text,
      "description" => [text],
      "group_summary" => [[text]],
      "nested" => %{"message" => text},
      "payload" => Jason.encode!(%{"message" => text})
    }

    ansible =
      insert!(
        """
        INSERT INTO platform.northbound_action_invocations (action_id, input_values, state)
        VALUES ('ansible.playbook.example', $1, 'pending') RETURNING id
        """,
        [%{"extra_vars" => extra_vars}]
      )

    for _pass <- 1..2 do
      job = insert_job!()
      assert :ok = run_to_end(job)
      refute inspect(reload(job).args) =~ "link"

      assert %{"body" => ^masked, "attributes" => attrs} = row("logs", log)
      assert Jason.decode!(attrs) == redacted_attributes()

      stored = row("northbound_action_invocations", action)["input_values"]["note"]
      assert Jason.decode!(stored) == %{"message" => [masked], "args" => [text]}

      assert row("northbound_action_invocations", ansible)["input_values"] == %{
               "extra_vars" => extra_vars
             }
    end
  end

  test "redacts the last deduplication key of an event handler, and its history" do
    insert_log!(@text, attributes())

    provider =
      insert!(
        """
        INSERT INTO platform.northbound_action_providers (name, provider_type)
        VALUES ('example', 'example') RETURNING id
        """,
        []
      )

    descriptor =
      insert!(
        """
        INSERT INTO platform.northbound_action_descriptors (provider_id, action_id, label, scopes)
        VALUES ($1, 'example.ticket', 'Example', ARRAY['event']) RETURNING id
        """,
        [provider]
      )

    metadata = %{"last_dedupe_key" => @text, "api_token" => "example-token"}

    handler =
      insert!(
        """
        INSERT INTO platform.northbound_action_event_handlers (name, descriptor_id, metadata)
        VALUES ('example', $1, $2) RETURNING id
        """,
        [descriptor, metadata]
      )

    version =
      insert!(
        """
        INSERT INTO platform.northbound_action_event_handler_versions
          (version_action_type, version_action_name, version_source_id, changes,
           version_action_inputs)
        VALUES ('update', 'record_triggered', $1, $2, $2) RETURNING id
        """,
        [handler, %{"metadata" => metadata}]
      )

    assert :ok = run_to_end(insert_job!())

    redacted = %{metadata | "last_dedupe_key" => @redacted_text}
    assert row("northbound_action_event_handlers", handler)["metadata"] == redacted

    assert %{"changes" => changes, "version_action_inputs" => action_inputs} =
             row("northbound_action_event_handler_versions", version)

    assert [changes, action_inputs] == List.duplicate(%{"metadata" => redacted}, 2)
  end

  test "reads a copy again that changes between the read and the write" do
    log = insert_log!(@text, attributes())
    alert = insert_alert!(@text, @text, %{"kept" => 1})
    test = self()

    # The alert engine updates the alert right after the sweep has read it. Only a sweep looks for
    # the name of a group value.
    handler = fn _event, _measurements, %{query: query}, _config ->
      if self() == test and query =~ ~r/SELECT.*FROM platform\.alerts.*snmp\.community/s do
        :telemetry.detach("#{inspect(test)}-race")
        query!(~s(UPDATE platform.alerts SET metadata = '{"kept": 2}' WHERE id = $1), [alert])
        send(test, :raced)
      end
    end

    job = insert_job!()
    assert {:snooze, 300} = run(job, @now)

    :telemetry.attach("#{inspect(test)}-race", [:service_radar, :repo, :query], handler, nil)
    assert {:snooze, 3600} = run(job, @later)
    assert_received :raced

    assert %{"title" => @redacted_text, "metadata" => %{"kept" => 2}} = row("alerts", alert)
    assert row("logs", log)["body"] == @redacted_text
  end

  test "an interrupted sweep continues, and the trap keeps its text until it is over" do
    log = insert_log!(@text, attributes())
    alerts = for n <- 1..3, do: insert_alert!(@text, "notice #{n}", %{})
    job = insert_job_at!("cnpg.logs")

    # The sweep can checkpoint on other tables before it reaches the first alert.
    step = fn ->
      assert {:snooze, 60} = run(job, @later, page_rows: 1, run_ms: 0)
      refute inspect(reload(job).args) =~ @community
      assert row("logs", log)["body"] == @text
      Enum.count(alerts, &(row("alerts", &1)["title"] == @redacted_text))
    end

    assert Enum.any?(1..10, fn _run -> step.() == 1 end)

    for count <- 2..3 do
      assert step.() == count
    end

    assert {:snooze, 3600} = run(job, @later, page_rows: 1)
    assert row("logs", log)["body"] == @redacted_text
  end

  test "a sweep begins again when its page is gone" do
    first = insert_log!(@text, attributes())
    other = @head <> "other-value"

    second =
      insert_log!(other, String.replace(attributes(), @community, "other-value"),
        time: ~U[2026-01-05 10:20:31Z]
      )

    alert = insert_alert!(other, nil, %{})
    job = insert_job_at!("cnpg.logs")

    # The run stops in the sweep for the first log, behind the alerts.
    assert Enum.any?(1..10, fn _run ->
             run(job, @later, page_rows: 1, run_ms: 0)
             reload(job).args["sweep"]["target"] == "cnpg.notification_deliveries"
           end)

    query!("DELETE FROM platform.logs WHERE id = $1", [first])

    assert {:snooze, 3600} = run(job, @later, page_rows: 1)
    assert row("logs", second)["body"] == @head <> "[REDACTED]"
    assert row("alerts", alert)["title"] == @head <> "[REDACTED]"
  end

  test "redacts a copy whose own trap is gone when another trap shows the community" do
    insert_log!(@text, attributes())
    gone = "SNMP trap 1.3.6.1.4.1.99999.0.2 from 198.51.100.7: "
    alert = insert_alert!(gone <> @community, "example-value center is open", %{})
    bare_log = insert_log!(gone <> @community, nil)

    assert :ok = run_to_end(insert_job!())

    assert %{"title" => title, "description" => "example-value center is open"} =
             row("alerts", alert)

    assert title == gone <> "[REDACTED]"
    assert row("logs", bare_log)["body"] == gone <> "[REDACTED]"
  end

  test "redacts a community that begins with the one of an earlier trap" do
    longer = @community <> " team"
    insert_log!(@text, attributes())

    insert_log!(@head <> longer, String.replace(attributes(), @community, longer),
      time: ~U[2026-01-07 10:20:30Z]
    )

    alert = insert_alert!(@head <> longer <> " on host01", nil, %{})

    assert :ok = run_to_end(insert_job!())
    assert row("alerts", alert)["title"] == @redacted_text <> " on host01"
  end

  test "finds the copies of a text that a custom trap rule wrote" do
    words = "notice from 192.0.2.10 with \"key\" "
    log = insert_log!(words <> @community <> " received", attributes())

    text = words <> @community <> " received"
    alert = insert_alert!(text, nil, %{"note" => "Seen: " <> text})

    # An event with the varbinds of the trap, but with a text of its own.
    log_attributes = Jason.decode!(attributes())
    event = insert_event!("Fired", %{"log_attributes" => log_attributes, "note" => text})

    assert :ok = run_to_end(insert_job!())

    assert row("ocsf_events", event)["unmapped"] ==
             %{
               "log_attributes" => redacted_attributes(),
               "note" => words <> "[REDACTED] received"
             }

    assert row("logs", log)["body"] == words <> "[REDACTED] received"

    assert %{"title" => title, "metadata" => %{"note" => note}} = row("alerts", alert)
    assert title == words <> "[REDACTED] received"
    assert note == "Seen: " <> words <> "[REDACTED] received"
  end

  test "redacts a copy with text behind it, as an alert template writes it" do
    insert_log!(@text, attributes())
    alert = insert_alert!(@text <> " on host01", "snmp.detail=#{@community} (1/3 in 300s)", %{})

    assert :ok = run_to_end(insert_job!())

    assert %{"title" => title, "description" => description} = row("alerts", alert)
    assert title == @redacted_text <> " on host01"
    assert description == "snmp.detail=[REDACTED] (1/3 in 300s)"
  end

  test "finds a custom text with control characters in a document" do
    words = "notice\e[1m from\v192.0.2.10 "
    insert_log!(words <> @community, attributes())
    event = insert_event!("Fired", %{"note" => words <> @community})

    assert :ok = run_to_end(insert_job!())
    assert row("ocsf_events", event)["unmapped"] == %{"note" => words <> "[REDACTED]"}
  end

  test "counts a copy that no stored trap explains, and leaves it" do
    alert = insert_alert!(@head <> "synthetic notice", nil, %{})
    before = row("alerts", alert)

    assert {:cancel, result} = run_to_end(insert_job!())
    assert result =~ "1 rows could not be checked"
    assert row("alerts", alert) == before
  end
end
