defmodule ServiceRadar.Observability.AlertEvaluationInboxSnmpTest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.AlertInbox

  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Observability.StatefulAlertEngine.Inbox
  alias ServiceRadar.Observability.StatefulAlertEngine.Owner
  alias ServiceRadar.Observability.StatefulAlertRuleState
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.SnmpCommunityScrubFixtures, as: Scrub

  require Ash.Query

  @moduletag :integration
  @time ~U[2026-01-01 00:00:00.000000Z]

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup {ServiceRadar.TestSupport.AlertInbox, :setup_inbox}

  test "a stale open trap group prevents clean completion without changing the incident",
       context do
    %{rule: rule, actor: actor} = context
    rule = group_traps(rule, actor)
    snapshot = admit_trap(rule, actor, "historical-value")

    assert {:ok, :kept} =
             Owner.cleanup_snapshot(rule.id, snapshot.id, DateTime.shift(@time, day: 31))

    job = Scrub.insert_job!()
    assert {:cancel, reason} = Scrub.run_to_end(job)
    args = Scrub.reload(job).args
    assert args["unresolved"] == 1
    refute inspect({reason, args}) =~ "historical-value"
    retained = Ash.get!(StatefulAlertRuleState, snapshot.id, actor: actor)
    assert retained.group_key == snapshot.group_key
    assert retained.group_values == snapshot.group_values
    assert retained.alert_id == snapshot.alert_id
    assert retained.bucket_counts == snapshot.bucket_counts
  end

  test "matching a restored trap group keeps the incident and its distinct masked delivery key",
       context do
    %{rule: rule, actor: actor} = context
    rule = group_traps(rule, actor)

    for value <- ["example-first", "example-second"] do
      snapshot = admit_trap(rule, actor, value)
      assert is_binary(snapshot.alert_id)
      assert snapshot.group_key == "snmp.community=#{value}|site=lab"

      matched = admit_trap(rule, actor, value)
      assert matched.id == snapshot.id
      assert matched.alert_id == snapshot.alert_id
      alert = Ash.get!(Alert, matched.alert_id, actor: actor)
      assert alert.metadata["incident_occurrence_count"] == 2

      assert alert.metadata["incident_group_key"] ==
               "alert=#{alert.id}|snmp.community=[REDACTED]|site=lab"

      assert alert.metadata["incident_group_values"] == %{
               "snmp.community" => "[REDACTED]",
               "site" => "lab"
             }

      refute inspect({alert.title, alert.description, alert.metadata}) =~ value

      assert %{rows: [[history_key]]} =
               Repo.query!(
                 "SELECT group_key FROM platform.stateful_alert_rule_histories WHERE alert_id = $1",
                 [Ecto.UUID.dump!(alert.id)]
               )

      assert history_key == "snmp.community=[REDACTED]|site=lab"
    end
  end

  test "scrub before evaluation keeps queued trap groups distinct, preserves recovery, and masks outputs",
       %{rule: rule, actor: actor} do
    rule =
      rule
      |> Ash.Changeset.for_update(
        :update,
        %{
          threshold: 2,
          group_by: ["snmp.community", "site"],
          match: %{
            "subject_prefix" => "synthetic.check",
            "attribute_equals" => %{"kind" => "trap"},
            "recovery" => %{
              "subject_prefix" => "synthetic.check",
              "attribute_equals" => %{"kind" => "clear"}
            }
          }
        },
        actor: actor
      )
      |> Ash.update!()

    assert {:ok, [_, _]} =
             Inbox.admit(:event, [
               trap_event("alpha-value", "trap"),
               trap_event("beta-value", "trap")
             ])

    assert {:cancel, reason} = Scrub.run_to_end(Scrub.insert_job!())
    assert reason =~ "2 rows could not be written"
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    snapshots =
      StatefulAlertRuleState
      |> Ash.Query.filter(rule_id == ^rule.id)
      |> Ash.read!(actor: actor)
      |> Enum.sort_by(& &1.group_key)

    assert Enum.map(snapshots, & &1.group_key) == [
             "snmp.community=alpha-value|site=lab",
             "snmp.community=beta-value|site=lab"
           ]

    assert Enum.all?(
             snapshots,
             &(is_nil(&1.alert_id) and &1.bucket_counts == %{"1767225600" => 1})
           )

    assert {:ok, [_]} = Inbox.admit(:event, [trap_event("alpha-value", "trap")])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    fired =
      StatefulAlertRuleState
      |> Ash.Query.filter(
        rule_id == ^rule.id and group_key == "snmp.community=alpha-value|site=lab"
      )
      |> Ash.read_one!(actor: actor)

    assert is_binary(fired.alert_id)

    assert {:ok, [_]} = Inbox.admit(:event, [trap_event("alpha-value", "clear")])
    assert {:cancel, _} = Scrub.run_to_end(Scrub.insert_job!())
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    recovered = Ash.get!(StatefulAlertRuleState, fired.id, actor: actor)
    assert is_nil(recovered.alert_id)
    assert Ash.get!(Alert, fired.alert_id, actor: actor).status == :resolved

    assert %{rows: rows} =
             Repo.query!(
               "SELECT event_type, group_key FROM platform.stateful_alert_rule_histories WHERE alert_id = $1 ORDER BY event_time, event_type",
               [Ecto.UUID.dump!(fired.alert_id)]
             )

    assert ["recovered", "snmp.community=[REDACTED]|site=lab"] in rows
    refute inspect(rows) =~ "alpha-value"
  end

  test "evaluating a queued trap masks alert outputs even when the rule does not group by community",
       %{rule: rule, actor: actor} do
    rule =
      rule
      |> Ash.Changeset.for_update(:update, %{threshold: 1, group_by: ["site"]}, actor: actor)
      |> Ash.update!()

    assert {:ok, [_]} = Inbox.admit(:event, [trap_event("unguarded-secret", "trap")])
    assert {:cancel, _} = Scrub.run_to_end(Scrub.insert_job!())
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    assert [%{alert_id: alert_id}] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    alert = Ash.get!(Alert, alert_id, actor: actor)
    assert alert.description == "SNMP trap from 192.0.2.22: [REDACTED]"
    refute inspect({alert.title, alert.description, alert.metadata}) =~ "unguarded-secret"

    # The queued input is gone and the site's group carries no trap text.
    assert :ok = Scrub.run_to_end(Scrub.insert_job!())
  end

  test "renotifying an open trap group writes a masked history key while keeping evaluator identity",
       %{rule: rule, actor: actor} do
    rule =
      rule
      |> Ash.Changeset.for_update(
        :update,
        %{
          threshold: 1,
          group_by: ["snmp.community", "site"],
          window_seconds: 300,
          cooldown_seconds: 3_600,
          renotify_seconds: 60
        },
        actor: actor
      )
      |> Ash.update!()

    first_time = DateTime.truncate(DateTime.utc_now(), :second)
    second_time = DateTime.shift(first_time, minute: 2)

    snapshot = admit_trap(rule, actor, "renotify-secret", first_time)
    assert is_binary(snapshot.alert_id)

    updated = admit_trap(rule, actor, "renotify-secret", second_time)
    assert updated.id == snapshot.id
    assert updated.group_key == "snmp.community=renotify-secret|site=lab"
    assert DateTime.compare(updated.last_notification_at, second_time) == :eq

    assert %{rows: rows} =
             Repo.query!(
               "SELECT event_type, group_key FROM platform.stateful_alert_rule_histories WHERE alert_id = $1",
               [Ecto.UUID.dump!(snapshot.alert_id)]
             )

    assert ["renotify", "snmp.community=[REDACTED]|site=lab"] in rows
    refute inspect(rows) =~ "renotify-secret"
  end

  test "replayed detail and body groups keep their lookup identity but mask every incident copy",
       %{rule: rule, actor: actor} do
    rule =
      rule
      |> Ash.Changeset.for_update(
        :update,
        %{
          threshold: 2,
          group_by: ["snmp.detail", "body", "site"],
          window_seconds: 300,
          cooldown_seconds: 3_600,
          renotify_seconds: 60
        },
        actor: actor
      )
      |> Ash.update!()

    start = DateTime.utc_now()
    value = "queued-example"
    original = "snmp.detail=#{value}|body=SNMP trap from 192.0.2.22: #{value}|site=lab"
    masked = "snmp.detail=[REDACTED]|body=SNMP trap from 192.0.2.22: [REDACTED]|site=lab"

    advance = fn minutes ->
      trap =
        value
        |> trap_event("trap", DateTime.shift(start, minute: minutes))
        |> put_in([:unmapped, "log_attributes", "snmp", "detail"], value)

      assert {:ok, [_]} = Inbox.admit(:event, [trap])
      assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

      StatefulAlertRuleState
      |> Ash.Query.filter(rule_id == ^rule.id)
      |> Ash.read_one!(actor: actor)
    end

    assert %{alert_id: nil, group_key: ^original} = advance.(0)
    fired = advance.(0)
    alert_id = fired.alert_id
    assert is_binary(alert_id)

    assert_masked = fn matched, count ->
      assert matched.id == fired.id
      assert matched.alert_id == alert_id
      assert matched.group_key == original
      assert matched.group_values["snmp.detail"] == value
      alert = Ash.get!(Alert, alert_id, actor: actor)
      assert alert.metadata["incident_occurrence_count"] == count
      assert alert.metadata["incident_group_key"] == "alert=#{alert.id}|" <> masked

      assert alert.metadata["incident_group_values"] == %{
               "snmp.detail" => "[REDACTED]",
               "body" => "SNMP trap from 192.0.2.22: [REDACTED]",
               "site" => "lab"
             }

      refute inspect({alert.title, alert.description, alert.metadata}) =~ value
    end

    assert_masked.(fired, 1)

    # Once the input is gone, only the late snapshot retains the unlabelled copies.
    assert [] =
             Scrub.query!("SELECT 1 FROM platform.alert_evaluation_work WHERE rule_id = $1", [
               Ecto.UUID.dump!(rule.id)
             ])

    job = Scrub.insert_job!()
    assert {:cancel, reason} = Scrub.run_to_end(job, DateTime.shift(fired.inserted_at, hour: -2))
    args = Scrub.reload(job).args
    assert args["unchecked"] == 1
    assert args["unresolved"] == 0
    refute inspect({reason, args}) =~ value

    assert_masked.(advance.(2), 2)

    # The original window expires before the cooldown. The first input resolves
    # the alert and the second reaches the threshold without reopening it.
    assert %{alert_id: nil, group_key: ^original} = advance.(8)
    assert Ash.get!(Alert, alert_id, actor: actor).status == :resolved
    assert %{alert_id: nil, group_key: ^original} = advance.(9)

    assert [
             ["fired", ^masked],
             ["renotify", ^masked],
             ["recovered", ^masked],
             ["cooldown", ^masked]
           ] =
             Scrub.query!(
               "SELECT event_type, group_key FROM platform.stateful_alert_rule_histories WHERE rule_id = $1 ORDER BY event_time",
               [Ecto.UUID.dump!(rule.id)]
             )
  end

  test "replayed custom-text trap grouped by unmapped note preserves identity and masks outputs",
       %{rule: rule, actor: actor} do
    rule =
      rule
      |> Ash.Changeset.for_update(
        :update,
        %{threshold: 1, group_by: ["note", "site"], window_seconds: 300, cooldown_seconds: 3_600},
        actor: actor
      )
      |> Ash.update!()

    value = "custom-note-secret"
    custom_text = "unit 7 sent #{value} today"
    masked_text = "unit 7 sent [REDACTED] today"

    trap = %{
      event()
      | time: @time,
        message: custom_text,
        unmapped: %{
          "log_attributes" => %{
            "snmp" => %{"community" => value, "varbinds" => []},
            "site" => "lab",
            "kind" => "trap"
          },
          "note" => custom_text
        }
    }

    assert {:ok, [_]} = Inbox.admit(:event, [trap])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    snapshot =
      StatefulAlertRuleState
      |> Ash.Query.filter(rule_id == ^rule.id)
      |> Ash.read_one!(actor: actor)

    assert snapshot.group_key == "note=#{custom_text}|site=lab"
    assert is_binary(snapshot.alert_id)

    alert = Ash.get!(Alert, snapshot.alert_id, actor: actor)

    assert alert.metadata["incident_group_key"] ==
             "alert=#{alert.id}|note=#{masked_text}|site=lab"

    assert alert.metadata["incident_group_values"] == %{"note" => masked_text, "site" => "lab"}
    refute inspect({alert.title, alert.description, alert.metadata}) =~ value

    assert [["fired", "note=" <> ^masked_text <> "|site=lab"]] =
             Scrub.query!(
               "SELECT event_type, group_key FROM platform.stateful_alert_rule_histories WHERE alert_id = $1",
               [Ecto.UUID.dump!(alert.id)]
             )
  end

  defp group_traps(rule, actor) do
    rule
    |> Ash.Changeset.for_update(:update, %{threshold: 1, group_by: ["snmp.community", "site"]},
      actor: actor
    )
    |> Ash.update!()
  end

  defp trap_event(value, kind, time \\ @time) do
    attributes = %{
      "snmp" => %{"community" => value, "varbinds" => []},
      "site" => "lab",
      "kind" => kind
    }

    %{
      event()
      | time: time,
        message: "SNMP trap from 192.0.2.22: #{value}",
        unmapped: %{"log_attributes" => attributes}
    }
  end

  defp admit_trap(rule, actor, value, time \\ @time) do
    trap = trap_event(value, "trap", time)

    assert {:ok, [_]} = Inbox.admit(:event, [trap])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    key = "snmp.community=#{value}|site=lab"

    StatefulAlertRuleState
    |> Ash.Query.filter(rule_id == ^rule.id and group_key == ^key)
    |> Ash.read_one!(actor: actor)
  end
end
