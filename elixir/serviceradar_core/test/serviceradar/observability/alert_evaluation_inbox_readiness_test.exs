defmodule ServiceRadar.Observability.AlertEvaluationInboxReadinessTest do
  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog
  import ServiceRadar.TestSupport.AlertInbox

  alias ServiceRadar.Observability.StatefulAlertEngine.EvaluationWorker
  alias ServiceRadar.Observability.StatefulAlertEngine.Inbox
  alias ServiceRadar.Observability.StatefulAlertEngine.PeerReadiness
  alias ServiceRadar.Observability.StatefulAlertEngine.RecoveryWorker
  alias ServiceRadar.Observability.StatefulAlertEngine.Rollout
  alias ServiceRadar.Observability.StatefulAlertEngine.RuntimeMetrics, as: AlertRuntimeMetrics
  alias ServiceRadar.Observability.StatefulAlertEngine.SchemaCapability
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.BusySandbox

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup {ServiceRadar.TestSupport.AlertInbox, :setup_inbox}

  # The durable-evaluation schema is a deployment fact. Once confirmed it answers every
  # readiness check -- this node's admission and each peer's -- with no catalog query, so
  # admission never waits for a pooled connection just to learn the schema is still there.
  test "short-timeout alert evaluation DB callers name their caller, record store_unavailable, and recover without data loss, while readiness needs no database",
       %{rule: rule, actor: actor} do
    ensure_metric_publisher!()
    assert {:ok, [_]} = Inbox.admit(:event, [event()])

    Repo.query!(
      "UPDATE platform.alert_evaluation_work SET available_at = timezone('utc', now()) WHERE rule_id = $1::uuid",
      [Ecto.UUID.dump!(rule.id)]
    )

    Repo.query!(
      "DELETE FROM platform.oban_jobs WHERE worker = $1 AND args->>'rule_id' = $2",
      [Oban.Worker.to_string(EvaluationWorker), rule.id]
    )

    parent = self()
    handler_id = "alert-short-timeout-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [
        [:serviceradar, :stateful_alert_engine, :capability_query_failed],
        [:serviceradar, :stateful_alert_engine, :sample_health_failed],
        [:serviceradar, :stateful_alert_engine, :receipt_prune_failed],
        [:serviceradar, :stateful_alert_engine, :recovery_failed],
        [:service_radar, :repo, :query]
      ],
      fn event_name, _measurements, metadata, _config ->
        case event_name do
          [:service_radar, :repo, :query] ->
            caller = Keyword.get(metadata[:options] || [], :caller)

            if caller do
              send(
                parent,
                {:repo_query_caller, caller, Keyword.get(metadata[:options], :timeout_ms)}
              )
            end

          _ ->
            send(parent, {:alert_caller_failed, event_name, metadata})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    old_writer = Application.get_env(:serviceradar_core, :telemetry_writer)
    Application.put_env(:serviceradar_core, :telemetry_writer, enabled: true)

    on_exit(fn ->
      if is_nil(old_writer) do
        Application.delete_env(:serviceradar_core, :telemetry_writer)
      else
        Application.put_env(:serviceradar_core, :telemetry_writer, old_writer)
      end
    end)

    before_store_failures = alert_maintenance_store_failures()
    before_retries = alert_maintenance_retries()

    log =
      BusySandbox.with_held_connection(fn repo, _holder ->
        capture_log([level: :warning], fn ->
          # The admission above confirmed the schema; no connection is needed to repeat it.
          assert {:evaluator, {:ok, capability}} =
                   :erpc.call(
                     node(),
                     fn ->
                       BusySandbox.with_repo(repo, &PeerReadiness.readiness/0)
                     end,
                     5_000
                   )

          assert capability == Rollout.capability_name()

          assert {:error, %DBConnection.ConnectionError{reason: :queue_timeout}} =
                   AlertRuntimeMetrics.sample_health()

          assert {:error, %DBConnection.ConnectionError{reason: :queue_timeout}} =
                   RecoveryWorker.perform(%Oban.Job{args: %{}})
        end)
      end)

    refute_received {:repo_query_caller, {SchemaCapability, :present?}, _}
    assert_receive {:repo_query_caller, {AlertRuntimeMetrics, :sample_health}, 1_000}, 1_000
    assert_receive {:repo_query_caller, {RecoveryWorker, :recover_ready_rules}, 2_000}, 1_000

    assert_receive {:alert_caller_failed,
                    [:serviceradar, :stateful_alert_engine, :sample_health_failed],
                    %{caller: {AlertRuntimeMetrics, :sample_health}}},
                   1_000

    assert_receive {:alert_caller_failed,
                    [:serviceradar, :stateful_alert_engine, :recovery_failed],
                    %{caller: {RecoveryWorker, :recover_ready_rules}}},
                   1_000

    refute_received {:alert_caller_failed,
                     [:serviceradar, :stateful_alert_engine, :capability_query_failed], _}

    assert alert_maintenance_store_failures() == before_store_failures + 2
    assert alert_maintenance_retries() == before_retries + 1

    refute log =~ "Alert evaluation capability query failed"

    assert length(
             String.split(
               log,
               "Could not sample alert evaluation health ({ServiceRadar.Observability.StatefulAlertEngine.RuntimeMetrics, :sample_health})"
             )
           ) == 2

    assert length(
             String.split(
               log,
               "Alert evaluation recovery scan failed ({ServiceRadar.Observability.StatefulAlertEngine.RecoveryWorker, :recover_ready_rules})"
             )
           ) == 2

    # Accepted work remains intact and the next recovery scan enqueues its wake-up.
    assert [%{position: 1}] = work(rule, actor)
    assert :ok = RecoveryWorker.perform(%Oban.Job{args: %{}})
    assert %{success: 1} = Oban.drain_queue(queue: :alerts)
    assert [] = work(rule, actor)
  end
end
