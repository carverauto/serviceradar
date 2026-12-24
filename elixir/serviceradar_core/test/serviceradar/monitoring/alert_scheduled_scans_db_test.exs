defmodule ServiceRadar.Monitoring.AlertScheduledScansDbTest do
  @moduledoc """
  The two scheduled alert scans, run the way cron runs them: the generated
  scheduler with empty args, then the worker job it inserted. Nothing in a test
  hands them an actor, because a cron job has none.
  """

  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Notifications.Dispatcher
  alias ServiceRadar.Notifications.NotificationChannel
  alias ServiceRadar.Notifications.NotificationDelivery
  alias ServiceRadar.Notifications.NotificationDeliveryMember
  alias ServiceRadar.Notifications.NotificationEscalationPolicy
  alias ServiceRadar.Notifications.NotificationEscalationStep
  alias ServiceRadar.Notifications.NotificationEscalationStepChannel
  alias ServiceRadar.Notifications.NotificationProvider
  alias ServiceRadar.Notifications.NotificationRoute
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @day_in_minutes 24 * 60
  @routing_worker "ServiceRadar.Notifications.RoutingWorker"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, actor: SystemActor.system(:alert_scheduled_scans_test)}
  end

  describe ":auto_escalate" do
    test "escalates a due alert once, and it stays an open alert", %{actor: actor} do
      alert = alert_aged!(35, actor)

      scan!(:auto_escalate)
      assert [job] = worker_jobs(:auto_escalate, alert)
      assert :ok = run!(job)

      escalated = reload!(alert, actor)
      assert escalated.status == :escalated
      assert escalated.escalation_level == 1

      scan!(:auto_escalate)
      assert worker_jobs(:auto_escalate, alert) == []

      assert visible?(:active, alert, actor)
      assert_hidden_without_actor(alert)

      assert {:ok, %{status: :resolved}} =
               escalated
               |> Ash.Changeset.for_update(:resolve, %{resolved_by: "recovery"}, actor: actor)
               |> Ash.update()
    end

    test "leaves an alert older than a day alone", %{actor: actor} do
      due = alert_aged!(@day_in_minutes - 30, actor)
      old = alert_aged!(@day_in_minutes + 30, actor)

      scan!(:auto_escalate)
      assert [_job] = worker_jobs(:auto_escalate, due)
      assert worker_jobs(:auto_escalate, old) == []

      # A job that waited in the queue past the limit must not act either.
      assert :ok = run_worker(:auto_escalate, old)
      assert reload!(old, actor).status == :pending
    end

    test "an escalation does not overwrite a recovery it has not seen", %{actor: actor} do
      read_before = alert_aged!(35, actor)

      read_before
      |> Ash.Changeset.for_update(:resolve, %{resolved_by: "recovery"}, actor: actor)
      |> Ash.update!()

      assert {:error, _reason} =
               read_before
               |> Ash.Changeset.for_update(:escalate, %{}, actor: actor)
               |> Ash.update()

      assert reload!(read_before, actor).status == :resolved
    end
  end

  describe ":send_notifications" do
    test "pages a missed alert once, and only its first step", %{actor: actor} do
      source_id = "scheduled-scan-#{Ash.UUID.generate()}"
      route!(source_id, [{0, 2}, {300, 1}, {600, 1}], actor)
      alert = alert_aged!(5 * 60, actor, %{source_id: source_id})

      scan!(:send_notifications)
      assert [job] = worker_jobs(:send_notifications, alert)
      assert :ok = run!(job)
      assert reload!(alert, actor).notification_count == 1

      # The stored stamp keeps whole seconds and can lie ahead of the routing
      # instant. The first page must not wait for it.
      stamp_last_notification!(alert, DateTime.shift(DateTime.utc_now(), second: 2))

      assert [%{args: %{"lifecycle_reason" => "fire"}} = routing_job] = routing_jobs(alert)
      assert :ok = run!(routing_job)

      # Every step is overdue by hours. Each first-step channel gets one page.
      assert [%{step_number: 1} = first, %{step_number: 1} = second] = deliveries(alert, actor)
      assert first.channel_id != second.channel_id

      scan!(:send_notifications)
      assert worker_jobs(:send_notifications, alert) == []
      assert_hidden_without_actor(alert)

      # The continuation tick routes the alert again. The second step keeps its
      # distance to the first page.
      assert {:ok, %{planned: []}} = continue(alert, first.queued_at, 299, actor)
      assert {:ok, %{planned: [step_two]}} = continue(alert, first.queued_at, 300, actor)
      assert Ash.get!(NotificationDelivery, step_two, actor: actor).step_number == 2
    end

    test "a routing request that waited in the queue pages only the first step",
         %{actor: actor} do
      source_id = "scheduled-scan-#{Ash.UUID.generate()}"
      route!(source_id, [{0, 1}, {300, 1}, {600, 1}], actor)
      alert = alert_aged!(5 * 60, actor, %{source_id: source_id})

      scan!(:send_notifications)
      assert [job] = worker_jobs(:send_notifications, alert)
      assert :ok = run!(job)

      stamped_at = reload!(alert, actor).last_notification_at
      routed_at = DateTime.shift(stamped_at, minute: 6)

      assert {:ok, _plan} = Dispatcher.route(alert.id, :fire, actor: actor, now: routed_at)
      assert [%{step_number: 1} = page] = deliveries(alert, actor)
      assert DateTime.compare(page.queued_at, routed_at) == :eq
    end

    test "leaves out an alert older than a day and one that just fired", %{actor: actor} do
      due = alert_aged!(@day_in_minutes - 30, actor)
      old = alert_aged!(@day_in_minutes + 30, actor)
      fresh = alert_aged!(0, actor)

      scan!(:send_notifications)
      assert [_job] = worker_jobs(:send_notifications, due)

      for alert <- [old, fresh] do
        assert worker_jobs(:send_notifications, alert) == []
        assert_worker_skips_notification(alert, actor)
      end
    end

    test "leaves out an alert the normal path already handled", %{actor: actor} do
      due = alert_aged!(5, actor)

      # No route is set up, so this records a withheld delivery.
      decided = alert_aged!(5, actor)
      assert {:ok, _plan} = Dispatcher.route(decided.id, :fire, actor: actor)

      finished =
        for {outcome, attrs} <- [
              record_sent: %{},
              record_failed: %{},
              record_suppressed: %{suppression_reason: :silence}
            ] do
          alert = alert_aged!(5, actor)

          %{alert_id: alert.id}
          |> delivery!(actor)
          |> Ash.Changeset.for_update(outcome, attrs, actor: actor)
          |> Ash.update!()

          alert
        end

      grouped = alert_aged!(5, actor)
      join_group!(grouped, actor)

      probe = alert_aged!(5, actor, %{metadata: %{"synthetic_liveness_check" => true}})

      scan!(:send_notifications)
      assert [_job] = worker_jobs(:send_notifications, due)

      for alert <- [decided, grouped, probe | finished] do
        assert worker_jobs(:send_notifications, alert) == []
        assert_worker_skips_notification(alert, actor)
      end
    end
  end

  defp alert_aged!(minutes, actor, attrs \\ %{}) do
    alert =
      Alert
      |> Ash.Changeset.for_create(
        :trigger,
        Map.merge(
          %{
            title: "scheduled-scan-#{System.unique_integer([:positive])}",
            severity: :critical,
            source_type: :system
          },
          attrs
        ),
        actor: actor
      )
      |> Ash.create!()

    # `:trigger` always stamps the current time.
    Repo.query!(
      """
      UPDATE platform.alerts
      SET triggered_at = triggered_at - make_interval(mins => $1::integer)
      WHERE id = $2
      """,
      [minutes, Ecto.UUID.dump!(alert.id)]
    )

    alert
  end

  defp stamp_last_notification!(alert, at) do
    Repo.query!(
      "UPDATE platform.alerts SET last_notification_at = $1 WHERE id = $2",
      [at |> DateTime.truncate(:second) |> DateTime.to_naive(), Ecto.UUID.dump!(alert.id)]
    )
  end

  # A sibling merged into another alert's delivery owns a member row only.
  defp join_group!(alert, actor) do
    delivery = delivery!(%{}, actor)

    NotificationDeliveryMember
    |> Ash.Changeset.for_create(
      :attach,
      %{
        delivery_id: delivery.id,
        alert_id: alert.id,
        source_due_at: delivery.queued_at,
        alert_snapshot: %{"id" => alert.id, "title" => alert.title}
      },
      actor: actor
    )
    |> Ash.create!()
  end

  defp delivery!(attrs, actor) do
    now = DateTime.utc_now()

    NotificationDelivery
    |> Ash.Changeset.for_create(
      :record_dispatch,
      Map.merge(
        %{
          alert_snapshot: %{"id" => Ash.UUID.generate(), "title" => "scheduled scan"},
          dedupe_key: "scheduled-scan-#{Ash.UUID.generate()}",
          max_attempts: 3,
          queued_at: now,
          next_attempt_at: now
        },
        attrs
      ),
      actor: actor
    )
    |> Ash.create!()
  end

  # `steps` lists the delay and the number of channels of each step.
  defp route!(source_id, steps, actor) do
    provider =
      create!(
        NotificationProvider,
        %{
          provider_key: unique("scan-webhook"),
          provider_type: :native,
          display_name: "Scheduled scan webhook",
          capabilities: [:send, :test],
          supported_routes: [:control_plane],
          payload_formats: [:json],
          config_schema: %{},
          implementation_module: "ServiceRadar.Notifications.Transports.GenericWebhook"
        },
        actor
      )

    policy = create!(NotificationEscalationPolicy, %{name: unique("scan-policy")}, actor)

    for {{delay_seconds, channels}, step_number} <- Enum.with_index(steps, 1) do
      step =
        create!(
          NotificationEscalationStep,
          %{
            policy_id: policy.id,
            step_number: step_number,
            delay_seconds: delay_seconds,
            condition: :if_unacknowledged
          },
          actor
        )

      for _channel <- 1..channels do
        channel =
          create!(
            NotificationChannel,
            %{name: unique("scan-channel"), provider_id: provider.id, config: %{}},
            actor
          )

        NotificationEscalationStepChannel
        |> Ash.Changeset.for_create(:attach, %{step_id: step.id, channel_id: channel.id},
          actor: actor
        )
        |> Ash.create!()
      end
    end

    create!(
      NotificationRoute,
      %{
        name: unique("scan-route"),
        priority: 1,
        escalation_policy_id: policy.id,
        match_expression: %{"field" => "alert.source_id", "equals" => source_id}
      },
      actor
    )
  end

  defp create!(resource, attrs, actor) do
    resource
    |> Ash.Changeset.for_create(:create, attrs, actor: actor)
    |> Ash.create!()
  end

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp continue(alert, started_at, seconds, actor) do
    Dispatcher.route(alert.id, :escalate,
      actor: actor,
      now: DateTime.shift(started_at, second: seconds)
    )
  end

  defp deliveries(alert, actor) do
    NotificationDelivery
    |> Ash.Query.for_read(:for_alert, %{alert_id: alert.id}, actor: actor)
    |> Ash.read!()
  end

  defp trigger(name), do: AshOban.Info.oban_trigger(Alert, name)

  defp scan!(name), do: assert(:ok = trigger(name).scheduler.perform(%Oban.Job{args: %{}}))

  defp worker_jobs(name, alert) do
    worker = Oban.Worker.to_string(trigger(name).worker)

    Repo.all(
      from(job in Oban.Job,
        where:
          job.worker == ^worker and
            fragment("? -> 'primary_key' ->> 'id' = ?", job.args, ^alert.id)
      ),
      prefix: "platform"
    )
  end

  # Nothing completes a job that a test runs itself. Left in place, its
  # uniqueness would hide a second job for the same alert.
  defp run!(job) do
    {:ok, worker} = Oban.Worker.from_string(job.worker)
    result = worker.perform(job)
    Repo.delete!(job)
    result
  end

  defp run_worker(name, alert) do
    trigger(name).worker.perform(%Oban.Job{args: %{"primary_key" => %{"id" => alert.id}}})
  end

  # Both actions are atomic, so a worker answers `:ok` even when its
  # filter matched no row. The row and the routing queue are the evidence.
  defp assert_worker_skips_notification(alert, actor) do
    assert :ok = run_worker(:send_notifications, alert)
    assert reload!(alert, actor).notification_count == 0
    assert routing_jobs(alert) == []
  end

  defp routing_jobs(alert) do
    Repo.all(
      from(job in Oban.Job,
        where:
          job.worker == @routing_worker and
            fragment("? ->> 'alert_id' = ?", job.args, ^alert.id)
      ),
      prefix: "platform"
    )
  end

  defp reload!(alert, actor), do: Ash.get!(Alert, alert.id, actor: actor)

  defp visible?(action, alert, actor) do
    {:ok, alerts} =
      Alert
      |> Ash.Query.for_read(action, %{}, actor: actor, authorize?: true)
      |> Ash.Query.filter(id == ^alert.id)
      |> Ash.read()
      |> Page.unwrap()

    alerts != []
  end

  defp assert_hidden_without_actor(alert) do
    for action <- [:read, :active, :pending, :needs_notification] do
      refute visible?(action, alert, nil)
    end
  end
end
