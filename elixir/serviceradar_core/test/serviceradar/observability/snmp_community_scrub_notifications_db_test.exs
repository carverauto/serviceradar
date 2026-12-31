defmodule ServiceRadar.Observability.SnmpCommunityScrubNotificationsDBTest do
  @moduledoc "Notification and incident identities after historical trap cleanup."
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
