defmodule ServiceRadar.Observability.PluginResultIngestorResultsRouterTest do
  use ServiceRadar.Observability.PluginResultIngestorTestSupport

  alias ServiceRadar.Admission.Lane
  alias ServiceRadar.Ingestion.ResultIngestor
  alias ServiceRadar.Ingestion.RuntimeMetrics
  alias ServiceRadar.Observability.PluginResultAttemptPruneWorker
  alias ServiceRadar.Observability.PluginResultQuarantine
  alias ServiceRadar.TestSupport.BusySandbox

  defmodule BudgetIngestor do
    @moduledoc false

    def ingest(payload, status) do
      Application.fetch_env!(:serviceradar_core, :plugin_result_ingestor_test_fun).(
        payload,
        status
      )
    end
  end

  describe "retained delivery that exceeds the worker budget" do
    setup do
      previous_ingestor = Application.get_env(:serviceradar_core, :plugin_result_ingestor)
      previous_fun = Application.get_env(:serviceradar_core, :plugin_result_ingestor_test_fun)

      previous_max =
        Application.get_env(:serviceradar_core, :plugin_result_quarantine_max_timeouts)

      # The killed worker must not hold the shared sandbox connection, so the
      # over-budget handler sleeps outside any transaction.
      Application.put_env(:serviceradar_core, :plugin_result_ingestor, BudgetIngestor)

      on_exit(fn ->
        restore_env(:plugin_result_ingestor, previous_ingestor)
        restore_env(:plugin_result_ingestor_test_fun, previous_fun)
        restore_env(:plugin_result_quarantine_max_timeouts, previous_max)
      end)

      %{lane: start_retained_lane!()}
    end

    test "an execution timeout commits an attempt row that a later success clears", %{lane: lane} do
      test_pid = self()
      calls = :counters.new(1, [])

      put_ingest_fun(fn payload, _status ->
        :counters.add(calls, 1, 1)
        send(test_pid, {:ingest, payload["summary"]})
        if :counters.get(calls, 1) == 1, do: Process.sleep(30_000)
        :ok
      end)

      status = retained_status("over-budget-once")

      assert {:error, :execution_timeout} = admit_and_await(lane, status)
      assert_receive {:ingest, "over-budget-once"}
      assert [[1, 1, "active", "execution_timeout"]] = attempt_rows(status.agent_id)

      assert :ok = admit_and_await(lane, status)
      assert_receive {:ingest, "over-budget-once"}
      assert [] = attempt_rows(status.agent_id)
    end

    test "a result that keeps exceeding its budget is quarantined, acknowledged and retryable",
         %{lane: lane} do
      test_pid = self()
      Application.put_env(:serviceradar_core, :plugin_result_quarantine_max_timeouts, 2)

      put_ingest_fun(fn payload, _status ->
        send(test_pid, {:ingest, payload["summary"]})
        if payload["summary"] == "always-over-budget", do: Process.sleep(30_000)
        :ok
      end)

      over_budget = retained_status("always-over-budget")
      later = retained_status("within-budget", over_budget.agent_id)

      for attempt <- 1..2 do
        assert {:error, :execution_timeout} = admit_and_await(lane, over_budget)
        assert_receive {:ingest, "always-over-budget"}

        expected_state = if attempt == 2, do: "quarantined", else: "active"

        assert [[^attempt, ^attempt, ^expected_state, "execution_timeout"]] =
                 attempt_rows(over_budget.agent_id)
      end

      assert [%{state: "quarantined", payload_bytes: payload_bytes, result_key: result_key}] =
               PluginResultQuarantine.list_quarantined(agent_id: over_budget.agent_id)

      assert payload_bytes == byte_size(over_budget.message)

      # The redelivery is acknowledged without running the handlers again, so
      # the agent's retained queue drains and its later results are ingested.
      assert :ok = admit_and_await(lane, over_budget)
      refute_receive {:ingest, "always-over-budget"}, 200

      assert :ok = admit_and_await(lane, later)
      assert_receive {:ingest, "within-budget"}

      assert [[2, 2, "quarantined", "execution_timeout"]] =
               attempt_rows(over_budget.agent_id)

      # A retryable persistence error must leave the only retained copy
      # quarantined, so a second retry still finds it.
      put_ingest_fun(fn payload, _status ->
        send(test_pid, {:ingest, payload["summary"]})
        {:error, :persistence_failed}
      end)

      assert {:error, :persistence_failed} =
               PluginResultQuarantine.retry_quarantined(over_budget.agent_id, result_key)

      assert_receive {:ingest, "always-over-budget"}

      assert [[2, 2, "quarantined", "execution_timeout"]] =
               attempt_rows(over_budget.agent_id)

      assert [%{state: "quarantined", result_key: ^result_key}] =
               PluginResultQuarantine.list_quarantined(agent_id: over_budget.agent_id)

      put_ingest_fun(fn payload, _status ->
        send(test_pid, {:ingest, payload["summary"]})
        :ok
      end)

      assert :ok = PluginResultQuarantine.retry_quarantined(over_budget.agent_id, result_key)
      assert_receive {:ingest, "always-over-budget"}
      assert [] = attempt_rows(over_budget.agent_id)
    end
  end

  describe "attempt row retention prune (#6061)" do
    setup do
      previous_active =
        Application.get_env(:serviceradar_core, :plugin_result_attempt_active_retention_days)

      previous_quarantine =
        Application.get_env(:serviceradar_core, :plugin_result_quarantine_retention_days)

      previous_batch_size =
        Application.get_env(:serviceradar_core, :plugin_result_attempt_prune_batch_size)

      on_exit(fn ->
        restore_env(:plugin_result_attempt_active_retention_days, previous_active)
        restore_env(:plugin_result_quarantine_retention_days, previous_quarantine)
        restore_env(:plugin_result_attempt_prune_batch_size, previous_batch_size)
      end)

      :ok
    end

    test "prunes expired active and quarantined attempt rows while keeping recent ones" do
      suffix = System.unique_integer([:positive])
      agent_id = "prune-agent-#{suffix}"
      now = DateTime.truncate(DateTime.utc_now(), :microsecond)

      on_exit(fn ->
        Repo.query!(
          "DELETE FROM platform.plugin_result_ingestion_attempts WHERE agent_id = $1",
          [agent_id]
        )
      end)

      insert_attempt_row!(agent_id, "active-expired-#{suffix}", "active",
        last_attempt_at: DateTime.shift(now, day: -8)
      )

      insert_attempt_row!(agent_id, "active-recent-#{suffix}", "active",
        last_attempt_at: DateTime.shift(now, day: -2)
      )

      insert_attempt_row!(agent_id, "quarantined-mid-#{suffix}", "quarantined",
        quarantined_at: DateTime.shift(now, week: -2),
        last_attempt_at: DateTime.shift(now, week: -2)
      )

      insert_attempt_row!(agent_id, "quarantined-expired-#{suffix}", "quarantined",
        quarantined_at: DateTime.shift(now, day: -31),
        last_attempt_at: DateTime.shift(now, day: -31)
      )

      insert_attempt_row!(agent_id, "quarantined-null-ts-expired-#{suffix}", "quarantined",
        quarantined_at: nil,
        last_attempt_at: DateTime.shift(now, week: -5)
      )

      assert :ok = PluginResultAttemptPruneWorker.perform(%Oban.Job{args: %{}})

      remaining_keys =
        List.flatten(
          Repo.query!(
            """
            SELECT result_key
            FROM platform.plugin_result_ingestion_attempts
            WHERE agent_id = $1
            ORDER BY result_key
            """,
            [agent_id]
          ).rows
        )

      assert remaining_keys == [
               "active-recent-#{suffix}",
               "quarantined-mid-#{suffix}"
             ]

      # Tightening the quarantine window via application env prunes the 14-day-old row too.
      Application.put_env(:serviceradar_core, :plugin_result_quarantine_retention_days, 10)
      assert :ok = PluginResultAttemptPruneWorker.perform(%Oban.Job{args: %{}})

      remaining_after_override =
        List.flatten(
          Repo.query!(
            """
            SELECT result_key
            FROM platform.plugin_result_ingestion_attempts
            WHERE agent_id = $1
            ORDER BY result_key
            """,
            [agent_id]
          ).rows
        )

      assert remaining_after_override == ["active-recent-#{suffix}"]
    end

    test "deletes expired attempt rows in primary-key batches and records attempt_pruned metric" do
      if !Process.whereis(RuntimeMetrics) do
        start_supervised!(
          {RuntimeMetrics, interval_ms: 60_000, publish_opts: [request: fn _, _, _ -> :ok end]}
        )
      end

      suffix = System.unique_integer([:positive])
      agent_id = "prune-batch-agent-#{suffix}"
      now = DateTime.truncate(DateTime.utc_now(), :microsecond)

      on_exit(fn ->
        Repo.query!(
          "DELETE FROM platform.plugin_result_ingestion_attempts WHERE agent_id = $1",
          [agent_id]
        )
      end)

      for idx <- 1..3 do
        insert_attempt_row!(agent_id, "expired-active-#{idx}-#{suffix}", "active",
          last_attempt_at: DateTime.shift(now, day: -10)
        )
      end

      for idx <- 1..2 do
        insert_attempt_row!(agent_id, "expired-quarantined-#{idx}-#{suffix}", "quarantined",
          quarantined_at: DateTime.shift(now, day: -40),
          last_attempt_at: DateTime.shift(now, day: -40)
        )
      end

      insert_attempt_row!(agent_id, "fresh-active-#{suffix}", "active",
        last_attempt_at: DateTime.shift(now, day: -1)
      )

      before_pruned = pruned_metric_counter()

      assert {:ok, %{deleted: deleted, batches: batches}} =
               PluginResultQuarantine.prune(now: now, batch_size: 2)

      assert deleted >= 5
      assert batches >= 3
      assert pruned_metric_counter() - before_pruned == deleted

      remaining =
        List.flatten(
          Repo.query!(
            """
            SELECT result_key
            FROM platform.plugin_result_ingestion_attempts
            WHERE agent_id = $1
            """,
            [agent_id]
          ).rows
        )

      assert remaining == ["fresh-active-#{suffix}"]
    end

    test "attempt store timeout names caller, records counter and warning, and fails open" do
      if !Process.whereis(RuntimeMetrics) do
        start_supervised!(
          {RuntimeMetrics, interval_ms: 60_000, publish_opts: [request: fn _, _, _ -> :ok end]}
        )
      end

      parent = self()
      handler_id = "quarantine-timeout-#{System.unique_integer([:positive])}"
      before_failed = store_failed_metric_counter()
      status = retained_status("fail-open-on-store-timeout")

      log =
        BusySandbox.with_held_connection(fn repo, holder ->
          processor = fn result ->
            BusySandbox.with_repo(repo, fn -> ResultIngestor.process_retained_plugin(result) end)
          end

          # After the forced lookup timeout the real handler persists its failure marker.
          # Give those writes their own room inside the test lane's outer deadline.
          deadline = 25_000
          limits = [worker_timeout_ms: 20_000, gateway_call_timeout_ms: deadline]
          lane = start_retained_lane!(limits, processor)

          :telemetry.attach_many(
            handler_id,
            [
              [:serviceradar, :plugin_result_quarantine, :store_failed],
              [:service_radar, :repo, :query]
            ],
            fn event, _measurements, metadata, _config ->
              case event do
                [:serviceradar, :plugin_result_quarantine, :store_failed] ->
                  if metadata.operation == :lookup, do: send(holder, :release_sandbox)
                  send(parent, {:quarantine_store_failed, metadata})

                [:service_radar, :repo, :query] ->
                  if Keyword.get(metadata[:options] || [], :caller) ==
                       {PluginResultQuarantine, :lookup} do
                    send(parent, {:quarantine_repo_query, metadata[:options]})
                  end
              end
            end,
            nil
          )

          try do
            ExUnit.CaptureLog.capture_log([level: :warning], fn ->
              assert :ok = admit_and_await(lane, status, deadline)
            end)
          after
            :telemetry.detach(handler_id)
          end
        end)

      assert_receive {:failing_handler_ingest,
                      %{
                        "status" => "OK",
                        "summary" => "fail-open-on-store-timeout"
                      }},
                     1_000

      assert_receive {:quarantine_repo_query, options}, 1_000
      assert Keyword.get(options, :caller) == {PluginResultQuarantine, :lookup}
      assert Keyword.get(options, :timeout_ms) == 2_000

      assert_receive {:quarantine_store_failed,
                      %{
                        caller: {PluginResultQuarantine, :lookup},
                        operation: :lookup,
                        reason: %DBConnection.ConnectionError{reason: :queue_timeout}
                      }},
                     1_000

      assert store_failed_metric_counter() == before_failed + 1

      assert length(
               String.split(
                 log,
                 "Plugin result attempt store lookup ({ServiceRadar.Observability.PluginResultQuarantine, :lookup}) failed"
               )
             ) == 2
    end
  end

  defp store_failed_metric_counter do
    case :ets.lookup(RuntimeMetrics, {:events, :retained_plugin_result, :attempt_store_failed}) do
      [{_key, count}] -> count
      [] -> 0
    end
  end

  defp insert_attempt_row!(agent_id, result_key, state, opts) do
    last_attempt_at = Keyword.fetch!(opts, :last_attempt_at)
    quarantined_at = Keyword.get(opts, :quarantined_at)
    reason = if state == "quarantined", do: "execution_timeout_budget_exceeded"

    Repo.query!(
      """
      INSERT INTO platform.plugin_result_ingestion_attempts (
        agent_id, result_key, gateway_id, partition, service_type, service_name,
        observation_timestamp, payload_digest, payload_bytes, attempt_count,
        consecutive_timeout_count, state, last_outcome, last_error,
        quarantine_reason, quarantined_at, last_attempt_at, retained_status,
        inserted_at, updated_at
      )
      VALUES (
        $1, $2, 'prune-gateway', 'default', 'plugin', 'prune-service',
        $6, 'digest', 64, 3,
        3, $3, 'execution_timeout', 'worker_execution_timeout',
        $4, $5, $6, '{}'::jsonb,
        $6, $6
      )
      """,
      [agent_id, result_key, state, reason, quarantined_at, last_attempt_at]
    )
  end

  defp pruned_metric_counter do
    case :ets.lookup(RuntimeMetrics, {:events, :retained_plugin_result, :attempt_pruned}) do
      [{_key, count}] -> count
      [] -> 0
    end
  end

  defp put_ingest_fun(fun),
    do: Application.put_env(:serviceradar_core, :plugin_result_ingestor_test_fun, fun)

  defp retained_status(summary, agent_id \\ nil) do
    suffix = System.unique_integer([:positive])

    %{
      source: "plugin-result",
      service_type: "plugin",
      service_name: "budget-plugin-#{suffix}",
      partition: "default",
      agent_id: agent_id || "budget-agent-#{suffix}",
      gateway_id: "budget-gateway-#{suffix}",
      available: true,
      agent_timestamp: System.os_time(:second),
      message:
        Jason.encode!(%{
          "status" => "OK",
          "summary" => summary,
          "observed_at" => DateTime.to_iso8601(DateTime.utc_now())
        }),
      delivery_capabilities: ["plugin-result-retained:v1"]
    }
  end

  defp attempt_rows(agent_id) do
    Repo.query!(
      """
      SELECT attempt_count, consecutive_timeout_count, state, last_outcome
      FROM platform.plugin_result_ingestion_attempts
      WHERE agent_id = $1
      """,
      [agent_id]
    ).rows
  end

  defp admit_and_await(lane, status, timeout \\ 5_000) do
    reply_ref = make_ref()
    assert :ok = Lane.admit(lane, status, {self(), reply_ref})
    assert_receive {^reply_ref, result}, timeout
    result
  end

  defp start_retained_lane!(
         overrides \\ [],
         processor \\ {ResultIngestor, :process_retained_plugin, []}
       ) do
    suffix = System.unique_integer([:positive])
    task_sup = start_supervised!({Task.Supervisor, name: :"retained_task_#{suffix}"}, id: :task)

    lease_sup =
      start_supervised!({Task.Supervisor, name: :"retained_lease_#{suffix}"}, id: :lease)

    start_supervised!(
      {Lane,
       name: :"retained_lane_#{suffix}",
       lane: :retained_plugin_result,
       concurrency: 2,
       ordering: :unordered,
       task_supervisor: task_sup,
       lease_supervisor: lease_sup,
       processor: processor,
       on_execution_timeout: {PluginResultQuarantine, :record_execution_timeout, []},
       source_max_bytes: 16 * 1_024 * 1_024,
       gateway_max_ms: Keyword.get(overrides, :gateway_call_timeout_ms, 15_000),
       config:
         Keyword.merge(
           [
             max_items: 8,
             max_bytes: 1_024 * 1_024,
             max_items_per_agent: 4,
             queue_wait_ms: 500,
             worker_timeout_ms: 1_000,
             gateway_call_timeout_ms: 15_000
           ],
           overrides
         )},
      id: :lane
    )
  end
end
