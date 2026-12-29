defmodule ServiceRadar.Observability.AlertEvaluationInboxAdmissionTest do
  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog
  import ServiceRadar.TestSupport.AlertInbox

  alias Ash.Notifier.Notification
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Observability.AlertEvaluationLane
  alias ServiceRadar.Observability.AlertEvaluationReceipt
  alias ServiceRadar.Observability.StatefulAlertEngine.Completion
  alias ServiceRadar.Observability.StatefulAlertEngine.Inbox
  alias ServiceRadar.Observability.StatefulAlertEngine.Input
  alias ServiceRadar.Observability.StatefulAlertEngine.Owner
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.AlertInbox.DeliveredNotifier

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup {ServiceRadar.TestSupport.AlertInbox, :setup_inbox}

  test "invalid accepted input receives an audited terminal receipt", %{rule: rule, actor: actor} do
    assert {:ok, keys} = Inbox.admit(:event, [event()])

    Repo.query!(
      "UPDATE platform.alert_evaluation_work SET payload = jsonb_set(payload, '{time}', '123') WHERE rule_id = $1",
      [Ecto.UUID.dump!(rule.id)]
    )

    assert {:ok, {:processed, :failed}} = Owner.advance(rule.id)
    assert [] = work(rule, actor)

    assert [%{disposition: :failed, details: %{"reason" => "invalid_accepted_input"}}] =
             Ash.read!(AlertEvaluationReceipt, actor: actor)

    assert {:error, :evaluation_permanently_failed} = Completion.await(keys, 1_000)
  end

  test "receipt pruning respects replay retention and never prunes pending work", %{
    rule: rule,
    actor: actor
  } do
    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    assert {:ok, :ok} = AlertEvaluationReceipt.prune(DateTime.shift(DateTime.utc_now(), day: 6))
    assert [_] = Ash.read!(AlertEvaluationReceipt, actor: actor)
    assert {:ok, :ok} = AlertEvaluationReceipt.prune(DateTime.shift(DateTime.utc_now(), day: 8))
    assert [] = Ash.read!(AlertEvaluationReceipt, actor: actor)
    assert [%{position: 2}] = work(rule, actor)
  end

  test "prepared rejects admission and draining finishes accepted work without accepting more", %{
    rule: rule,
    actor: actor
  } do
    Application.put_env(:serviceradar_core, :alert_evaluation_mode, :prepared)
    assert {:error, :alert_evaluation_not_activated} = Inbox.admit(:event, [event()])
    assert [] = work(rule, actor)

    Application.put_env(:serviceradar_core, :alert_evaluation_mode, :active)
    assert {:ok, [_]} = Inbox.admit(:event, [event()])

    Application.put_env(:serviceradar_core, :alert_evaluation_mode, :draining)
    assert {:error, :alert_evaluation_draining} = Inbox.admit(:event, [event()])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert [] = work(rule, actor)
    assert [%{disposition: :completed}] = Ash.read!(AlertEvaluationReceipt, actor: actor)
  end

  # Admission reserves input positions with an atomic Ash update inside its
  # transaction. Without collecting the notification Ash logs it as missed on
  # every admitted batch.
  @tag sandbox: :unboxed
  test "admission logs no missed Ash notifications", %{rule: rule, actor: actor} do
    log = capture_log(fn -> assert {:ok, [_]} = Inbox.admit(:event, [event()]) end)

    refute log =~ "Missed"
    assert [%{position: 1}] = work(rule, actor)
  end

  # Notifications handed to notify_after_commit/1 inside transact/2 reach their
  # notifiers once the outermost transaction commits, and never after a rollback.
  for {label, outcome} <- [
        {"commits", :commit},
        {"rolls back", :rollback},
        {"commits after a nested one", :nested}
      ] do
    @tag sandbox: :unboxed, outcome: outcome
    test "notifications queued in a transaction are delivered only when it #{label}", %{
      outcome: outcome
    } do
      notification = %Notification{
        resource: AlertEvaluationLane,
        domain: ServiceRadar.Observability,
        data: %AlertEvaluationLane{},
        for: [DeliveredNotifier],
        metadata: %{test_pid: self(), tag: outcome}
      }

      result =
        Inbox.transact(2_000, fn ->
          case outcome do
            :commit ->
              NotificationQueue.notify_after_commit([notification])

            :rollback ->
              NotificationQueue.notify_after_commit([notification])
              Repo.rollback(:test)

            :nested ->
              assert {:ok, :ok} =
                       Inbox.transact(2_000, fn ->
                         NotificationQueue.notify_after_commit([notification])
                       end)

              refute_received {:delivered, :nested}
              :ok
          end
        end)

      case outcome do
        :rollback ->
          assert result == {:error, :test}
          refute_receive {:delivered, :rollback}, 100

        _committed ->
          assert {:ok, :ok} = result
          assert_received {:delivered, ^outcome}
          refute_receive {:delivered, ^outcome}, 100
      end
    end
  end

  # send_renotify/4 opens its own Repo.transaction, outside transact/2 when the
  # continuation scan runs it. That transaction owns the same queue.
  @tag sandbox: :unboxed
  test "a plain transaction delivers queued notifications only after it commits" do
    delivered = fn tag ->
      %Notification{
        resource: AlertEvaluationLane,
        domain: ServiceRadar.Observability,
        data: %AlertEvaluationLane{},
        for: [DeliveredNotifier],
        metadata: %{test_pid: self(), tag: tag}
      }
    end

    assert {:ok, :committed} =
             NotificationQueue.with_queue(fn ->
               Repo.transaction(fn ->
                 NotificationQueue.notify_after_commit([delivered.(:plain_commit)])
                 :committed
               end)
             end)

    assert_received {:delivered, :plain_commit}
    refute_receive {:delivered, :plain_commit}, 100

    assert {:error, :test} =
             NotificationQueue.with_queue(fn ->
               Repo.transaction(fn ->
                 NotificationQueue.notify_after_commit([delivered.(:plain_rollback)])
                 Repo.rollback(:test)
               end)
             end)

    refute_receive {:delivered, :plain_rollback}, 100

    assert {:error, :outer} =
             Inbox.transact(2_000, fn ->
               assert {:ok, :saved} =
                        NotificationQueue.with_queue(fn ->
                          Repo.transaction(fn ->
                            NotificationQueue.notify_after_commit([delivered.(:outer_rollback)])
                            :saved
                          end)
                        end)

               refute_received {:delivered, :outer_rollback}
               Repo.rollback(:outer)
             end)

    refute_receive {:delivered, :outer_rollback}, 100
  end

  test "shared pending overload admits the prefix that fits and reserves no further positions",
       %{rule: rule, actor: actor} do
    Application.put_env(:serviceradar_core, :alert_evaluation_limits, pending_count: 2)
    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    first = %{event() | message: "synthetic first"}
    second = %{event() | message: "synthetic second"}
    assert {:error, {:overloaded, :pending_count}} = Inbox.admit(:event, [first, second])

    assert [%{position: 1}, %{position: 2, payload: %{"message" => "synthetic first"}}] =
             work(rule, actor)

    assert [%{next_position: 2}] = Ash.read!(AlertEvaluationLane, actor: actor)
    assert [] = Ash.read!(AlertEvaluationReceipt, actor: actor)
  end

  test "a batch larger than one transaction's work limit is admitted in one call",
       %{rule: rule, actor: actor} do
    ensure_metric_publisher!()
    inputs = for index <- 1..5, do: %{event() | message: "synthetic work #{index}"}
    Application.put_env(:serviceradar_core, :alert_evaluation_limits, batch_work: 2)

    chunked_before = runtime_count({:events, :alert_event, :chunked})
    rejected_before = runtime_count({:rejection, :alert_event, :count_full})

    assert {:ok, keys} = Inbox.admit(:event, inputs)
    assert length(keys) == 5
    assert messages(rule, actor) == Enum.map(1..5, &"synthetic work #{&1}")
    assert Enum.map(work(rule, actor), & &1.position) == [1, 2, 3, 4, 5]
    assert runtime_count({:events, :alert_event, :chunked}) == chunked_before + 2
    assert runtime_count({:rejection, :alert_event, :count_full}) == rejected_before
  end

  test "a refused retry that admits nothing is not counted as a chunk",
       %{rule: rule, actor: actor} do
    ensure_metric_publisher!()
    Application.put_env(:serviceradar_core, :alert_evaluation_limits, rule_count: 1)
    assert {:ok, [_]} = Inbox.admit(:event, [%{event() | message: "synthetic holder"}])

    chunked_before = runtime_count({:events, :alert_event, :chunked})
    rejected_before = runtime_count({:rejection, :alert_event, :count_full})

    assert {:error, {:overloaded, :rule_count}} =
             Inbox.admit(:event, [%{event() | message: "synthetic waiting"}])

    assert messages(rule, actor) == ["synthetic holder"]
    assert runtime_count({:events, :alert_event, :chunked}) == chunked_before
    assert runtime_count({:rejection, :alert_event, :count_full}) == rejected_before + 1
  end

  test "a batch over its rule's byte budget is admitted in order, one budget-sized chunk per retry",
       %{rule: rule, actor: actor} do
    ensure_metric_publisher!()
    inputs = for index <- 1..5, do: %{event() | message: "synthetic chunk #{index}"}
    {:ok, %{bytes: record_bytes}} = Input.prepare(:event, hd(inputs))
    occurrence_bytes = record_bytes + byte_size(Jason.encode!(Input.revision(rule)))

    # Two occurrences fit the rule's budget; the batch of five never would.
    Application.put_env(:serviceradar_core, :alert_evaluation_limits,
      rule_bytes: div(5 * occurrence_bytes, 2)
    )

    chunked_before = runtime_count({:events, :alert_event, :chunked})

    assert {:error, {:overloaded, :rule_bytes}} = Inbox.admit(:event, inputs)
    assert messages(rule, actor) == ["synthetic chunk 1", "synthetic chunk 2"]
    drain(rule, 2)

    assert {:error, {:overloaded, :rule_bytes}} = Inbox.admit(:event, inputs)
    assert messages(rule, actor) == ["synthetic chunk 3", "synthetic chunk 4"]
    assert [3, 4] == Enum.map(work(rule, actor), & &1.position)
    drain(rule, 2)

    assert {:ok, keys} = Inbox.admit(:event, inputs)
    assert length(keys) == 5
    assert [%{position: 5, payload: %{"message" => "synthetic chunk 5"}}] = work(rule, actor)
    assert runtime_count({:events, :alert_event, :chunked}) == chunked_before + 2
  end

  test "an occurrence larger than the byte budget is skipped with a counted reason, not its batch",
       %{rule: rule, actor: actor} do
    ensure_metric_publisher!()
    Application.put_env(:serviceradar_core, :alert_evaluation_limits, rule_bytes: 2_048)
    oversized = %{event() | message: String.duplicate("x", 4_096)}
    first = %{event() | message: "synthetic before"}
    last = %{event() | message: "synthetic after"}
    skipped_before = runtime_count({:rejection, :alert_event, :record_too_large})

    {{:ok, [_, _, _] = keys}, log} =
      with_log(fn -> Inbox.admit(:event, [first, oversized, last]) end)

    assert messages(rule, actor) == ["synthetic before", "synthetic after"]
    assert log =~ "skipped 1 event occurrence(s) larger than the 2048-byte admission budget"
    assert runtime_count({:rejection, :alert_event, :record_too_large}) == skipped_before + 1

    # A redelivery admits nothing twice and neither recounts nor relogs the skip.
    redelivery_log =
      capture_log(fn -> assert {:ok, ^keys} = Inbox.admit(:event, [first, oversized, last]) end)

    assert length(work(rule, actor)) == 2
    refute redelivery_log =~ "admission budget"
    assert runtime_count({:rejection, :alert_event, :record_too_large}) == skipped_before + 1
  end

  test "an invalid timestamp rejects every occurrence before durable admission", %{
    rule: rule,
    actor: actor
  } do
    assert {:error, {:invalid_payload, _}} =
             Inbox.admit(:event, [event(), %{event() | time: 123}])

    assert [] = work(rule, actor)
    assert [] = Ash.read!(AlertEvaluationLane, actor: actor)
  end

  test "nonmatching input consumes no capacity but recovery input retains its order", %{
    rule: rule,
    actor: actor
  } do
    rule =
      rule
      |> Ash.Changeset.for_update(
        :update,
        %{match: %{"body_contains" => "open", "recovery" => %{"body_contains" => "clear"}}},
        actor: actor
      )
      |> Ash.update!()

    Application.put_env(:serviceradar_core, :alert_evaluation_limits, pending_count: 2)
    assert {:ok, []} = Inbox.admit(:event, [event()])

    assert {:ok, [_, _]} =
             Inbox.admit(:event, [%{event() | message: "open"}, %{event() | message: "clear"}])

    assert [%{position: 1}, %{position: 2}] = work(rule, actor)
  end
end
