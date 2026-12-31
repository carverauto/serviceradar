defmodule ServiceRadar.Observability.SnmpCommunityScrubCopiesDBTest do
  @moduledoc "Rows that repeat the text of a trap that another row holds."
  # The first row of a day creates a chunk, which locks the table until the test ends.
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SnmpCommunityScrubFixtures

  alias ServiceRadar.Notifications.Dedupe
  alias ServiceRadar.Notifications.Grouping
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

  test "redacts the event, the alert and the notifications made from a trap" do
    log = insert_log!(@text, attributes())

    event =
      insert_event!(@text, %{"log_attributes" => Jason.decode!(attributes()), "kept" => "yes"})

    fired = insert_event!("Rule fired: " <> @text, %{"group_values" => %{"source" => "snmp"}})
    alert = insert_alert!(@text, @text, %{"summary" => "Rule fired: " <> @text, "kept" => 7})

    snapshot =
      Grouping.aggregate_snapshots(
        for id <- ["alert-1", "alert-2"],
            do: %{"id" => id, "severity" => "warning", "title" => @text, "description" => @text}
      )

    delivery =
      insert!(
        "INSERT INTO platform.notification_deliveries (alert_snapshot) VALUES ($1) RETURNING id",
        [snapshot]
      )

    history = insert_history!("body=#{@text}|site=SITE01")

    assert :ok = run_to_end(insert_job!())

    assert row("logs", log)["body"] == @redacted_text

    event = row("ocsf_events", event)
    assert event["message"] == @redacted_text
    assert event["unmapped"] == %{"log_attributes" => redacted_attributes(), "kept" => "yes"}
    assert row("ocsf_events", fired)["message"] == "Rule fired: " <> @redacted_text

    assert %{
             "title" => @redacted_text,
             "description" => @redacted_text,
             "metadata" => %{"summary" => "Rule fired: " <> @redacted_text, "kept" => 7}
           } = row("alerts", alert)

    assert row("notification_deliveries", delivery)["alert_snapshot"] ==
             snapshot
             |> Jason.encode!()
             |> String.replace(@community, "[REDACTED]")
             |> Jason.decode!()

    assert row("stateful_alert_rule_histories", history)["group_key"] ==
             "body=#{@redacted_text}|site=SITE01"
  end

  test "an incident keeps its identity when the template of its route made its key" do
    insert_log!(@text, attributes())
    rule = insert_rule!(["snmp.community", "site"])

    # Both templates make the same key of this alert, but not of the redacted one. One route
    # has its template now, and the other one had it before.
    lower = "{{ alert.group_key | lower }}"
    plain = "{{ alert.group_key }}"
    group_key = "snmp.community=#{@community}|site=site01"
    assert String.downcase(group_key) == group_key

    changed = insert_route!("two", nil)

    insert!(
      """
      INSERT INTO platform.notification_route_versions
        (version_action_type, version_action_name, version_source_id, changes)
      VALUES ('create', 'create', $1::text::uuid, $2) RETURNING id
      """,
      [changed, %{"name" => "example-two", "dedupe_key_template" => plain}]
    )

    metadata = %{"incident_rule_id" => rule, "incident_group_key" => group_key}
    alert = insert_alert!(@text, nil, metadata)

    deliveries =
      for {route, template} <- [{insert_route!("one", lower), lower}, {changed, plain}] do
        delivery =
          insert!(
            """
            INSERT INTO platform.notification_deliveries (alert_id, dedupe_key, alert_snapshot, route_id)
            VALUES ($1, $2, $3, $4::text::uuid) RETURNING id
            """,
            [
              alert,
              group_key,
              %{"id" => Ecto.UUID.load!(alert), "title" => @text, "metadata" => metadata},
              route
            ]
          )

        {delivery, template}
      end

    assert :ok = run_to_end(insert_job!())

    for {delivery, template} <- deliveries do
      assert {:ok, redacted} =
               Dedupe.dedupe_key(row("alerts", alert), %{dedupe_key_template: template})

      assert redacted != group_key
      assert row("notification_deliveries", delivery)["dedupe_key"] == redacted
    end
  end

  test "an incident that was notified keeps its identity" do
    insert_log!(@text, attributes())
    rule = insert_rule!(["snmp.community", "site"])

    incidents =
      for group_key <- ["body=#{@text}|site=SITE01", "snmp.community=#{@community}|site=SITE01"] do
        metadata = %{"incident_rule_id" => rule, "incident_group_key" => group_key}
        alert = insert_alert!("notice", nil, metadata)
        {:ok, dedupe_key} = Dedupe.dedupe_key(row("alerts", alert))

        delivery =
          insert!(
            "INSERT INTO platform.notification_deliveries (alert_id, dedupe_key) VALUES ($1, $2) RETURNING id",
            [alert, dedupe_key]
          )

        alert_uuid = Ecto.UUID.load!(alert)

        scoped_group =
          "alert=#{alert_uuid}|" <> String.replace(group_key, @community, "[REDACTED]")

        {alert, delivery, "rule=#{rule}|group=#{scoped_group}"}
      end

    assert :ok = run_to_end(insert_job!())

    for {alert, delivery, redacted} <- incidents do
      assert row("notification_deliveries", delivery)["dedupe_key"] == redacted
      assert Dedupe.dedupe_key(row("alerts", alert)) == {:ok, redacted}
    end
  end

  test "two active alerts grouped by snmp.community alone keep distinct incident and delivery keys" do
    rule = insert_rule!(["snmp.community"])

    [first, second] =
      for community <- ["alpha-community", "beta-community"] do
        metadata = %{
          "incident_rule_id" => rule,
          "incident_group_key" => "snmp.community=#{community}",
          "incident_group_values" => %{"snmp.community" => community}
        }

        alert = insert_alert!("notice", nil, metadata)
        {:ok, dedupe_key} = Dedupe.dedupe_key(row("alerts", alert))

        delivery =
          insert!(
            """
            INSERT INTO platform.notification_deliveries (alert_id, dedupe_key, alert_snapshot)
            VALUES ($1, $2, $3) RETURNING id
            """,
            [
              alert,
              dedupe_key,
              %{"id" => Ecto.UUID.load!(alert), "title" => "notice", "metadata" => metadata}
            ]
          )

        {alert, delivery}
      end

    assert :ok = run_to_end(insert_job!())

    {first_alert, first_delivery} = first
    {second_alert, second_delivery} = second

    first_key = row("notification_deliveries", first_delivery)["dedupe_key"]
    second_key = row("notification_deliveries", second_delivery)["dedupe_key"]

    assert first_key != second_key
    assert Dedupe.dedupe_key(row("alerts", first_alert)) == {:ok, first_key}
    assert Dedupe.dedupe_key(row("alerts", second_alert)) == {:ok, second_key}
    refute first_key =~ "alpha-community"
    refute second_key =~ "beta-community"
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

    # With no time to run, every run ends after one page of the sweep.
    for count <- 1..3 do
      assert {:snooze, 60} = run(job, @later, page_rows: 1, run_ms: 0)
      refute inspect(reload(job).args) =~ @community
      assert Enum.count(alerts, &(row("alerts", &1)["title"] == @redacted_text)) == count
      assert row("logs", log)["body"] == @text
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

  test "redacts a group key that ends with a community of several words" do
    community = "example value; part two"
    # The trap's own text does not show it.
    snmp = %{"community" => community, "detail" => "link down", "varbinds" => []}
    log = insert_log!(@head <> "link down", Jason.encode!(%{"snmp" => snmp}))
    group_key = "site=SITE01|snmp.community=" <> community

    alert =
      insert_alert!("triggered for #{group_key} (1/3 in 300s)", nil, %{
        "incident_group_key" => group_key,
        "incident_group_values" => %{"site" => "SITE01", "snmp.community" => community}
      })

    event = insert_event!("Fired", %{"correlation_uid" => "stateful_rule:1:" <> group_key})

    delivery =
      insert!(
        "INSERT INTO platform.notification_deliveries (dedupe_key) VALUES ($1) RETURNING id",
        ["rule=1|group=#{group_key}"]
      )

    assert :ok = run_to_end(insert_job!())

    redacted = "site=SITE01|snmp.community=[REDACTED]"

    assert %{"title" => title, "metadata" => metadata} = row("alerts", alert)
    assert title == "triggered for #{redacted} (1/3 in 300s)"

    assert metadata == %{
             "incident_group_key" => redacted,
             "incident_group_values" => %{"site" => "SITE01", "snmp.community" => "[REDACTED]"}
           }

    assert row("ocsf_events", event)["unmapped"]["correlation_uid"] ==
             "stateful_rule:1:" <> redacted

    assert row("notification_deliveries", delivery)["dedupe_key"] == "rule=1|group=" <> redacted

    assert Jason.decode!(row("logs", log)["attributes"])["snmp"] ==
             %{snmp | "community" => "[REDACTED]"}
  end

  test "counts a group key when nothing tells where its community ends" do
    key = &"snmp.community=#{&1}|site=SITE01"

    alert =
      insert_alert!("snmp.community=example value", nil, %{"group_key" => key.("example value")})

    assert {:cancel, result} = run_to_end(insert_job!())
    assert result =~ "1 rows could not be checked"

    assert %{"title" => title, "metadata" => metadata} = row("alerts", alert)
    refute title =~ "example"
    assert metadata == %{"group_key" => key.("[REDACTED]")}
  end

  test "takes the end of a community in a group key from the names that the rules group by" do
    insert_rule!(["snmp.community", "site"])
    rule_key = "snmp.community=example value|site=SITE01"
    history = insert_history!(rule_key)

    assert :ok = run_to_end(insert_job!())
    redacted = "snmp.community=[REDACTED]|site=SITE01"
    assert row("stateful_alert_rule_histories", history)["group_key"] == redacted

    # No rule groups by this name, so it can be a part of the community.
    insert_history!("snmp.community=example|part=two")
    assert {:cancel, result} = run_to_end(insert_job!())
    assert result =~ "1 rows could not be checked"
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

  defp insert_history!(group_key) do
    insert!(
      """
      INSERT INTO platform.stateful_alert_rule_histories
        (event_time, created_at, rule_id, group_key, event_type, details)
      VALUES ($1, $1, gen_random_uuid(), $2, 'fired', '{}') RETURNING id
      """,
      [@now, group_key]
    )
  end

  defp insert_route!(name, template) do
    policy =
      insert!(
        "INSERT INTO platform.notification_escalation_policies (name) VALUES ($1) RETURNING id::text",
        ["example-" <> name]
      )

    insert!(
      """
      INSERT INTO platform.notification_routes (name, escalation_policy_id, dedupe_key_template)
      VALUES ($1, $2::text::uuid, $3) RETURNING id::text
      """,
      ["example-" <> name, policy, template]
    )
  end

  defp insert_rule!(group_by) do
    insert!(
      """
      INSERT INTO platform.stateful_alert_rules (name, group_by) VALUES ('example', $1)
      RETURNING id::text
      """,
      [group_by]
    )
  end
end
