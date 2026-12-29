defmodule ServiceRadar.TestSupport.AlertInbox do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ingestion.RuntimeMetrics, as: MetricPublisher
  alias Serviceradar.Metric.V1.MetricBatch
  alias ServiceRadar.Observability.AlertEvaluationWork
  alias ServiceRadar.Observability.StatefulAlertEngine.Inbox
  alias ServiceRadar.Observability.StatefulAlertEngine.Owner
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.Repo

  require Ash.Query

  @time ~U[2026-01-01 00:00:00.000000Z]

  defmodule DeliveredNotifier do
    @moduledoc false
    use Ash.Notifier

    @impl Ash.Notifier
    def notify(%{metadata: %{test_pid: pid, tag: tag}}) do
      send(pid, {:delivered, tag})
      :ok
    end
  end

  def setup_inbox(context) do
    old_limits = Application.get_env(:serviceradar_core, :alert_evaluation_limits)
    old_mode = Application.get_env(:serviceradar_core, :alert_evaluation_mode)
    Application.put_env(:serviceradar_core, :alert_evaluation_mode, :active)

    on_exit(fn ->
      if old_mode do
        Application.put_env(:serviceradar_core, :alert_evaluation_mode, old_mode)
      else
        Application.delete_env(:serviceradar_core, :alert_evaluation_mode)
      end

      if old_limits do
        Application.put_env(:serviceradar_core, :alert_evaluation_limits, old_limits)
      else
        Application.delete_env(:serviceradar_core, :alert_evaluation_limits)
      end
    end)

    # The serial sandbox rolls this back. Only the test's rule is eligible;
    # seeded rules must not make capacity assertions depend on their inventory.
    enabled_before =
      Repo.query!("SELECT id FROM platform.stateful_alert_rules WHERE enabled").rows

    cleanup_jobs_before =
      Repo.query!(
        "SELECT id FROM platform.oban_jobs WHERE worker = 'ServiceRadar.Observability.StatefulAlertCleanupWorker'"
      ).rows

    Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = FALSE")
    actor = SystemActor.system(:alert_engine)

    rule =
      StatefulAlertRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "synthetic-inbox-#{Ash.UUID.generate()}",
          signal: :event,
          match: %{"always" => true},
          group_by: [],
          threshold: 100,
          window_seconds: 120,
          bucket_seconds: 60
        },
        actor: actor
      )
      |> Ash.create!()

    if context[:sandbox] == :unboxed do
      on_exit(fn ->
        cleanup_unboxed(rule.name)

        Repo.query!(
          "DELETE FROM platform.oban_jobs WHERE worker = 'ServiceRadar.Observability.StatefulAlertCleanupWorker' AND NOT (id = ANY($1::bigint[]))",
          [Enum.map(cleanup_jobs_before, &hd/1)]
        )

        assert Enum.sort(
                 Repo.query!(
                   "SELECT id FROM platform.oban_jobs WHERE worker = 'ServiceRadar.Observability.StatefulAlertCleanupWorker'"
                 ).rows
               ) == Enum.sort(cleanup_jobs_before)

        Repo.query!(
          "UPDATE platform.stateful_alert_rules SET enabled = TRUE WHERE id = ANY($1::uuid[])",
          [Enum.map(enabled_before, &hd/1)]
        )
      end)
    end

    {:ok, rule: rule, actor: actor}
  end

  def ensure_metric_publisher! do
    if !Process.whereis(MetricPublisher) do
      start_supervised!(
        {MetricPublisher, interval_ms: 60_000, publish_opts: [request: fn _, _, _ -> :ok end]}
      )
    end
  end

  def alert_maintenance_store_failures,
    do: runtime_count({:rejection, :alert_maintenance, :store_unavailable})

  def alert_maintenance_retries, do: runtime_count({:events, :alert_maintenance, :retry})

  def runtime_count(key) do
    case :ets.lookup(MetricPublisher, key) do
      [{_key, count}] -> count
      [] -> 0
    end
  end

  def admitted_wire_total(marker, total, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:alert_metric_frame, body} ->
        metrics =
          body
          |> MetricBatch.decode()
          |> Map.fetch!(:metrics)
          |> Enum.filter(fn metric ->
            Enum.any?(metric.tags, &(&1.key == "lane" and &1.value == "alert_event"))
          end)

        total =
          Enum.reduce(metrics, total, fn
            %{name: "result_ingestion_events_admitted", points: [%{value: count} | _]}, sum ->
              sum + count

            _, sum ->
              sum
          end)

        if Enum.any?(metrics, fn
             %{name: "result_ingestion_payload_bytes", points: [%{value: value} | _]}
             when value == marker ->
               true

             _ ->
               false
           end) do
          total
        else
          admitted_wire_total(marker, total, deadline)
        end
    after
      remaining -> flunk("admission metric never reached the final JetStream observation")
    end
  end

  def work(rule, actor) do
    AlertEvaluationWork
    |> Ash.Query.filter(rule_id == ^rule.id)
    |> Ash.Query.sort(position: :asc)
    |> Ash.read!(actor: actor)
  end

  def messages(rule, actor), do: Enum.map(work(rule, actor), & &1.payload["message"])

  def drain(rule, count) do
    for _ <- 1..count, do: assert({:ok, {:processed, :completed}} = Owner.advance(rule.id))
  end

  def event do
    %{
      id: Ash.UUID.generate(),
      time: @time,
      message: "synthetic input",
      severity_id: 4,
      log_name: "synthetic.check",
      log_provider: "example.collector",
      unmapped: %{}
    }
  end

  def fence_free?(rule_id) do
    Repo.transaction(fn ->
      %{rows: [[free?]]} =
        Repo.query!(
          "SELECT pg_try_advisory_xact_lock(hashtextextended($1, 0))",
          [Inbox.evaluation_key(rule_id)]
        )

      free?
    end) == {:ok, true}
  end

  def wait_until(predicate, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    wait_until_deadline(predicate, deadline)
  end

  defp wait_until_deadline(predicate, deadline) do
    cond do
      predicate.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(10)
        wait_until_deadline(predicate, deadline)
    end
  end

  defp cleanup_unboxed(name) do
    %{rows: rows} =
      Repo.query!(
        "SELECT id::text FROM platform.stateful_alert_rules WHERE name = $1 OR name = $1 || '-fast'",
        [name]
      )

    ids = Enum.map(rows, &hd/1)

    Repo.query!(
      """
      DELETE FROM platform.oban_jobs
      WHERE args->>'alert_id' IN (
        SELECT id::text FROM platform.alerts
        WHERE metadata->>'incident_rule_id' = ANY($1::text[])
      ) OR (worker = 'ServiceRadar.NATS.DurablePublishWorker' AND EXISTS (
        SELECT 1 FROM unnest($1::text[]) rule_id
        WHERE position(rule_id in coalesce(args->>'body', '')) > 0
      ))
      """,
      [ids]
    )

    Repo.query!(
      "DELETE FROM platform.oban_jobs WHERE worker = $1 AND args->>'rule_id' = ANY($2::text[])",
      ["ServiceRadar.Observability.StatefulAlertEngine.EvaluationWorker", ids]
    )

    for table <-
          ~w(alert_evaluation_work alert_evaluation_receipts alert_evaluation_lanes stateful_alert_rule_histories stateful_alert_rule_states) do
      Repo.query!("DELETE FROM platform.#{table} WHERE rule_id::text = ANY($1::text[])", [ids])
    end

    Repo.query!(
      "DELETE FROM platform.alerts WHERE metadata->>'incident_rule_id' = ANY($1::text[])",
      [ids]
    )

    Repo.query!(
      "DELETE FROM platform.ocsf_events WHERE metadata #>> '{serviceradar,rule_id}' = ANY($1::text[])",
      [ids]
    )

    Repo.query!("DELETE FROM platform.stateful_alert_rules WHERE id::text = ANY($1::text[])", [
      ids
    ])

    # AshEvents has no rule foreign key. Its create and update events
    # survive the rule deletion and contaminate later audit-history tests.
    params = [Atom.to_string(StatefulAlertRule), Enum.map(ids, &Ecto.UUID.dump!/1)]

    Repo.query!(
      "DELETE FROM platform.api_events WHERE resource = $1 AND record_id = ANY($2::uuid[])",
      params
    )

    assert %{rows: []} =
             Repo.query!(
               "SELECT id FROM platform.api_events WHERE resource = $1 AND record_id = ANY($2::uuid[])",
               params
             )

    assert Repo.query!(
             "SELECT count(*) FROM platform.alert_evaluation_work WHERE rule_id::text = ANY($1::text[])",
             [ids]
           ).rows ==
             [[0]]
  end

  def alert_count(rule_id) do
    Repo.query!(
      "SELECT count(*) FROM platform.alerts WHERE metadata->>'incident_rule_id' = $1",
      [rule_id]
    ).rows
    |> hd()
    |> hd()
  end

  def history_count(rule_id) do
    Repo.query!(
      "SELECT count(*) FROM platform.stateful_alert_rule_histories WHERE rule_id = $1",
      [Ecto.UUID.dump!(rule_id)]
    ).rows
    |> hd()
    |> hd()
  end
end
