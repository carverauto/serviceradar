defmodule ServiceRadar.Observability.AlertEvaluationInboxReplayTest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.AlertInbox

  alias ServiceRadar.Ingestion.RuntimeMetrics, as: MetricPublisher
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Observability.AlertEvaluationLane
  alias ServiceRadar.Observability.AlertEvaluationReceipt
  alias ServiceRadar.Observability.StatefulAlertEngine.Completion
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

  # Disposition may still rewrite an on-subject finding, so the anomaly-open
  # rule keeps it; an event on another subject can never match and must not
  # reach the rule's inbox or its byte budget.
  test "an anomaly-open rule admits on-subject findings and nothing from another subject", %{
    rule: rule,
    actor: actor
  } do
    seeded =
      Enum.find(
        ServiceRadar.Observability.RuleSeeder.default_stateful_rules(),
        &(&1[:name] == "causal_prediction_health_finding")
      )

    rule =
      rule
      |> Ash.Changeset.for_update(:update, %{match: seeded[:match]}, actor: actor)
      |> Ash.update!()

    finding = fn state ->
      %{
        event()
        | message: "synthetic finding #{state}",
          log_name: "signals.analytics.predictions.v2|identity=sr:host01|metric=cpu",
          unmapped: %{
            "signal_type" => "prediction",
            "event_type" => "anomaly",
            "anomaly" => %{"series_key" => "host01|cpu", "state" => state}
          }
      }
    end

    other_subject = %{
      event()
      | message: "synthetic shell spawned",
        log_name: "falco.logs",
        severity_id: 5,
        unmapped: %{"rule" => "Synthetic Terminal Shell"}
    }

    assert {:ok, []} = Inbox.admit(:event, [other_subject])
    assert [] = work(rule, actor)

    assert {:ok, [_, _]} =
             Inbox.admit(:event, [
               other_subject,
               finding.("pending_seasonal_disposition"),
               finding.("anomaly_open")
             ])

    assert messages(rule, actor) == [
             "synthetic finding pending_seasonal_disposition",
             "synthetic finding anomaly_open"
           ]
  end

  test "editing a rule does not change the revision already accepted", %{rule: rule, actor: actor} do
    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    rule |> Ash.Changeset.for_update(:update, %{threshold: 1}, actor: actor) |> Ash.update!()
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    assert [%{alert_id: nil, bucket_counts: %{"1767225600" => 1}}] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)
  end

  test "cleanup preserves authoritative snapshots until all accepted inputs finish", %{
    rule: rule,
    actor: actor
  } do
    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    assert [snapshot] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    cutoff = DateTime.shift(@time, day: 31)

    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    assert {:ok, :kept} = Owner.cleanup_snapshot(rule.id, snapshot.id, cutoff)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, :deleted} = Owner.cleanup_snapshot(rule.id, snapshot.id, cutoff)

    assert [] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    assert length(Ash.read!(AlertEvaluationReceipt, actor: actor)) == 2
  end

  test "cleanup never removes the identity of an open incident", %{rule: rule, actor: actor} do
    rule =
      rule |> Ash.Changeset.for_update(:update, %{threshold: 1}, actor: actor) |> Ash.update!()

    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    assert [snapshot] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    assert is_binary(snapshot.alert_id)

    assert {:ok, :kept} =
             Owner.cleanup_snapshot(rule.id, snapshot.id, DateTime.shift(@time, day: 31))

    assert %{alert_id: alert_id} = Ash.get!(StatefulAlertRuleState, snapshot.id, actor: actor)
    assert alert_id == snapshot.alert_id
  end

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

    assert Enum.any?(rows, &(&1 == ["recovered", "snmp.community=[REDACTED]|site=lab"]))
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
    second_time = DateTime.shift(first_time, second: 120)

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

  test "cleanup removes a stale snapshot whose incident alert retention already deleted", %{
    rule: rule,
    actor: actor
  } do
    rule =
      rule |> Ash.Changeset.for_update(:update, %{threshold: 1}, actor: actor) |> Ash.update!()

    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    assert [%{alert_id: alert_id} = snapshot] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    # Alerts retention hard-deletes by id; the snapshot keeps the dangling reference.
    assert %{num_rows: 1} =
             Repo.query!("DELETE FROM platform.alerts WHERE id = $1", [Ecto.UUID.dump!(alert_id)])

    cutoff = DateTime.shift(@time, day: 31)
    assert {:ok, :deleted} = Owner.cleanup_snapshot(rule.id, snapshot.id, cutoff)
    # A cleanup that rechecks after another run deleted the snapshot reports it kept.
    assert {:ok, :kept} = Owner.cleanup_snapshot(rule.id, snapshot.id, cutoff)

    assert [] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)
  end

  test "equal occurrences remain distinct and source replay survives changed batch boundaries", %{
    rule: rule,
    actor: actor
  } do
    first = event()
    second = event()
    assert {:ok, keys} = Inbox.admit(:event, [first, second])
    assert length(keys) == 2
    assert {:ok, [_]} = Inbox.admit(:event, [second])
    assert {:ok, [_]} = Inbox.admit(:event, [first])
    assert [%{position: 1}, %{position: 2}] = work(rule, actor)

    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, [_]} = Inbox.admit(:event, [first])
    assert [] = work(rule, actor)
    assert length(Ash.read!(AlertEvaluationReceipt, actor: actor)) == 2
  end

  test "replayed admission keeps receipt keys while inserting only new work", %{
    rule: rule,
    actor: actor
  } do
    parent = self()

    request = fn "metrics.ingestion_lanes", body, _opts ->
      send(parent, {:alert_metric_frame, body})
      {:ok, %{body: Jason.encode!(%{stream: "SYNTHETIC_METRICS", seq: 1})}}
    end

    start_supervised!({MetricPublisher, interval_ms: 20, publish_opts: [request: request]})

    first = event()
    second = event()
    third = event()
    assert {:ok, keys} = Inbox.admit(:event, [first, second])
    assert [%{position: 1}, %{position: 2}] = work(rule, actor)
    assert [%{next_position: 2}] = Ash.read!(AlertEvaluationLane, actor: actor)

    assert {:ok, replay_pending} = Inbox.admit(:event, [first, second])
    assert Enum.sort(replay_pending) == Enum.sort(keys)
    assert [%{position: 1}, %{position: 2}] = work(rule, actor)
    assert [%{next_position: 2}] = Ash.read!(AlertEvaluationLane, actor: actor)

    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, receipts} = Completion.await(keys, 1_000)
    assert Enum.all?(receipts, &(&1.disposition == :completed))

    assert {:ok, replay_completed} = Inbox.admit(:event, [first, second])
    assert Enum.sort(replay_completed) == Enum.sort(keys)
    assert [] = work(rule, actor)
    assert {:ok, replay_receipts} = Completion.await(replay_completed, 1_000)
    assert Enum.all?(replay_receipts, &(&1.disposition == :completed))

    assert {:ok, mixed} = Inbox.admit(:event, [second, third])
    assert length(mixed) == 2
    assert Enum.at(keys, 1) in mixed
    assert [%{position: 3}] = work(rule, actor)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, mixed_receipts} = Completion.await(mixed, 1_000)
    assert Enum.all?(mixed_receipts, &(&1.disposition == :completed))
    assert [] = work(rule, actor)

    # Observe deltas through the real publisher, including any frames emitted
    # during the DB calls. The final gauge identifies the last observation.
    marker = 4_242
    MetricPublisher.record(:alert_event, :state, %{payload_bytes: marker})

    assert admitted_wire_total(marker, 0, System.monotonic_time(:millisecond) + 2_000) == 3.0
  end

  test "numeric source ids admit through the canonical contract and redeliver deduplicated", %{
    rule: rule,
    actor: actor
  } do
    first = event()
    numeric = %{event() | id: 71_904}
    empty = %{event() | id: ""}
    assert {:ok, keys} = Inbox.admit(:event, [first, numeric, empty])
    assert length(keys) == 3
    assert [%{position: 1}, %{position: 2}, %{position: 3}] = work(rule, actor)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, receipts} = Completion.await(keys, 1_000)
    assert Enum.all?(receipts, &(&1.disposition == :completed))
    assert {:ok, replay_keys} = Inbox.admit(:event, [numeric])
    assert replay_keys == [Enum.at(keys, 1)]
    assert [] = work(rule, actor)
    assert {:ok, [%{disposition: :completed}]} = Completion.await(replay_keys, 1_000)
    assert {:ok, empty_replay_keys} = Inbox.admit(:event, [empty])
    assert empty_replay_keys == [Enum.at(keys, 2)]
    assert [] = work(rule, actor)
    assert {:ok, [%{disposition: :completed}]} = Completion.await(empty_replay_keys, 1_000)

    assert [snapshot] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    assert "71904" in snapshot.diagnostics["source_event_ids"]
    assert "" in snapshot.diagnostics["source_event_ids"]
  end

  test "fresh owners recover every count and diagnostics within one bucket", %{
    rule: rule,
    actor: actor
  } do
    first = event()
    second = %{event() | time: DateTime.shift(@time, second: 1)}
    assert {:ok, [_, _]} = Inbox.admit(:event, [first, second])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    assert [snapshot] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    assert snapshot.bucket_counts == %{"1767225600" => 2}
    assert snapshot.first_seen_at == @time
    assert snapshot.last_seen_at == second.time
    assert Enum.sort(snapshot.diagnostics["source_event_ids"]) == Enum.sort([first.id, second.id])
    assert [] = work(rule, actor)
  end

  test "a disabled rule records cancellation rather than dropping accepted input", %{
    rule: rule,
    actor: actor
  } do
    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    rule |> Ash.Changeset.for_update(:update, %{enabled: false}, actor: actor) |> Ash.update!()
    assert {:ok, {:processed, :cancelled}} = Owner.advance(rule.id)
    assert [] = work(rule, actor)

    assert [%{disposition: :cancelled, position: 1}] =
             Ash.read!(AlertEvaluationReceipt, actor: actor)

    assert [] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)
  end

  test "disabling and re-enabling cannot revive input accepted before disable", %{
    rule: rule,
    actor: actor
  } do
    assert {:ok, [_]} = Inbox.admit(:event, [event()])

    rule =
      rule |> Ash.Changeset.for_update(:update, %{enabled: false}, actor: actor) |> Ash.update!()

    rule |> Ash.Changeset.for_update(:update, %{enabled: true}, actor: actor) |> Ash.update!()
    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    assert {:ok, {:processed, :cancelled}} = Owner.advance(rule.id)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert [] = work(rule, actor)

    assert [%{bucket_counts: %{"1767225600" => 1}}] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)
  end

  test "raw replay truncation preserves accepted input until its cancellation receipt", %{
    rule: rule,
    actor: actor
  } do
    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    Repo.query!("TRUNCATE TABLE platform.stateful_alert_rules CASCADE")
    assert [%{position: 1}] = work(rule, actor)
    assert {:ok, {:processed, :cancelled}} = Owner.advance(rule.id)
    assert [%{disposition: :cancelled}] = Ash.read!(AlertEvaluationReceipt, actor: actor)
    assert [] = work(rule, actor)
  end

  test "maintenance waits behind accepted input and receipts retain the actual resolved count", %{
    rule: rule,
    actor: actor
  } do
    rule =
      rule |> Ash.Changeset.for_update(:update, %{threshold: 1}, actor: actor) |> Ash.update!()

    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    now = DateTime.shift(@time, day: 2)

    assert {:ok, barrier} =
             Inbox.admit_maintenance(rule.name, DateTime.shift(@time, day: 1), now, MapSet.new())

    assert [%{position: 1, signal: :event}, %{position: 2, signal: :maintenance}] =
             work(rule, actor)

    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    assert [open] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    assert is_binary(open.alert_id)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    assert {:ok, [%{resolved_count: 1, disposition: :completed}]} =
             Completion.await(barrier, 1_000)

    assert [%{alert_id: nil}] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    assert [] = work(rule, actor)
  end
end
