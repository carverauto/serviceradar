defmodule ServiceRadar.Jobs.JobHealthDbTest do
  @moduledoc """
  A recurring job that stops completing, or keeps being interrupted, is reported once
  per episode, and its recovery too.
  """
  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Oban.Job
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Jobs.JobHealth
  alias ServiceRadar.Jobs.JobHealthMonitor
  alias ServiceRadar.Jobs.JobSchedule
  alias ServiceRadar.Jobs.SelfScheduling
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.NATS.DurablePublishWorker
  alias ServiceRadar.Observability.StatefulAlertCleanupWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration
  @moduletag :capture_log

  @every_five_minutes {"*/5 * * * *", "Etc/UTC"}
  @start ~U[2031-01-01 00:01:00.000000Z]

  defmodule CronWorker do
    @moduledoc false
    use Oban.Worker, queue: :job_health_test

    @impl Oban.Worker
    def perform(_job), do: :ok
  end

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, name: "Synthetic.Worker#{System.unique_integer([:positive])}"}
  end

  test "a cron job that stops completing is reported once, and so is its recovery", %{name: name} do
    :ok = JobHealth.expect(%{name => @every_five_minutes}, @start)

    # Due at 00:05, 00:10 and 00:15, plus the time a run may take.
    :ok = JobHealth.evaluate([name], at(29))
    assert events(name) == []

    for minute <- [31, 32, 60], do: :ok = JobHealth.evaluate([name], at(minute))
    assert events(name) == ["background_job_overdue_start"]
    assert [%{status: :pending, title: title, description: description} = alert] = alerts(name)
    assert title =~ "no longer completes"
    assert description =~ name

    Oban.drain_queue(queue: :events)

    assert %{rows: [["background_job_overdue_start", ^name]]} =
             Repo.query!(
               """
               SELECT status_code, metadata->>'correlation_uid'
               FROM platform.ocsf_events
               WHERE id = $1 AND time = $2
               """,
               [Ecto.UUID.dump!(alert.event_id), alert.event_time]
             )

    :ok = JobHealth.completed(%{name => @every_five_minutes}, at(61))
    :ok = JobHealth.evaluate([name], at(62))
    assert events(name) == ["background_job_overdue_start", "background_job_overdue_end"]
    assert [%{status: :resolved}] = alerts(name)

    # The next episode is reported again.
    :ok = JobHealth.evaluate([name], at(120))
    assert List.last(events(name)) == "background_job_overdue_start"

    # Both alerts can carry the same `triggered_at`, which has whole seconds, so their order is open.
    assert name |> alerts() |> Enum.map(& &1.status) |> Enum.sort() == [:pending, :resolved]
  end

  test "a server does not report a cron job it no longer schedules", %{name: name} do
    :ok = JobHealth.expect(%{name => @every_five_minutes}, @start)
    :ok = JobHealth.evaluate([], at(60))
    assert events(name) == []
  end

  test "an outage of the whole installation does not make every job overdue at once", %{
    name: name
  } do
    :ok = JobHealth.expect(%{name => @every_five_minutes}, @start)

    # Everything was down for a day.
    :ok = JobHealth.expect(%{name => @every_five_minutes}, at(1_440))
    :ok = JobHealth.evaluate([name], at(1_441))
    assert events(name) == []

    :ok = JobHealth.evaluate([name], at(1_470))
    assert events(name) == ["background_job_overdue_start"]
  end

  test "the start of a server without a crontab does not postpone the jobs of others", %{
    name: name
  } do
    :ok = JobHealth.expect(%{name => @every_five_minutes}, @start)
    :ok = JobHealth.expect(%{}, at(29))
    :ok = JobHealth.evaluate([name], at(31))
    assert events(name) == ["background_job_overdue_start"]
  end

  test "a job that is registered later does not postpone the jobs of others", %{name: name} do
    added = "#{name}.added"
    yesterday = DateTime.shift(DateTime.utc_now(), day: -1)
    :ok = JobHealth.expect(Map.new([name, added], &{&1, @every_five_minutes}), yesterday)
    %JobHealth{overdue_at: overdue_at} = Repo.get!(JobHealth, name)

    start_supervised!({JobHealthMonitor, oban: [repo: Repo, prefix: "platform", plugins: []]})
    :ok = JobHealthMonitor.expect(%{added => @every_five_minutes})
    :sys.get_state(JobHealthMonitor, 60_000)

    # The added job may not have run during an outage, so it does get more time.
    assert DateTime.after?(Repo.get!(JobHealth, added).overdue_at, DateTime.utc_now())
    assert Repo.get!(JobHealth, name).overdue_at == overdue_at
  end

  test "a self-scheduling job is expected from the next run it inserted" do
    name = Oban.Worker.to_string(StatefulAlertCleanupWorker)
    Repo.delete_all(from(j in Job, where: j.worker == ^name))

    {:ok, next} =
      StatefulAlertCleanupWorker
      |> SelfScheduling.successor_changeset(%{}, 3_600)
      |> Repo.insert()

    :ok = JobHealth.completed(%{name => nil}, DateTime.utc_now())
    later = DateTime.shift(next.scheduled_at, hour: 3)

    # Switched off: the next run was removed on purpose.
    Repo.delete!(next)
    :ok = JobHealth.evaluate([], later)
    assert events(name) == []

    # Still meant to run, but it does not complete.
    Repo.insert!(StatefulAlertCleanupWorker.new(%{}))
    :ok = JobHealth.evaluate([], later)
    assert events(name) == ["background_job_overdue_start"]
  end

  test "repeated interruptions are reported, and end after a quiet period", %{name: name} do
    :ok = JobHealth.interrupted(name, 2, "timed out", at(0))
    :ok = JobHealth.evaluate([], at(1))
    assert events(name) == []

    :ok = JobHealth.interrupted(name, 1, "its server host02 is gone", at(10))
    :ok = JobHealth.interrupted(name, 4, "its server host02 is gone", at(11))
    for minute <- [12, 13], do: :ok = JobHealth.evaluate([], at(minute))
    assert events(name) == ["background_job_interrupted_start"]
    assert [%{status: :pending, description: description}] = alerts(name)
    assert description =~ "7 times: its server host02 is gone"

    :ok = JobHealth.evaluate([], at(400))
    assert events(name) == ["background_job_interrupted_start", "background_job_interrupted_end"]
    assert [%{status: :resolved}] = alerts(name)

    # Interruptions of the past do not count.
    :ok = JobHealth.interrupted(name, 2, "timed out", at(401))
    :ok = JobHealth.evaluate([], at(402))
    assert length(events(name)) == 2
  end

  test "jobs that stop together share one alert, which ends with the last of them", %{name: name} do
    names = for n <- 1..5, do: "#{name}.#{n}"
    :ok = JobHealth.expect(Map.new(names, &{&1, @every_five_minutes}), @start)
    :ok = JobHealth.evaluate(names, at(60))

    assert [%{status: :pending, title: "5 background jobs" <> _}] = alerts("overdue")
    for name <- names, do: assert(events(name) == ["background_job_overdue_start"])

    [last | others] = names
    :ok = JobHealth.completed(Map.new(others, &{&1, @every_five_minutes}), at(61))
    assert [%{status: :pending}] = alerts("overdue")

    :ok = JobHealth.completed(%{last => @every_five_minutes}, at(62))
    assert [%{status: :resolved}] = alerts("overdue")
  end

  test "the monitor records a cron job that completes, and a job schedule that stands still" do
    worker = Oban.Worker.to_string(CronWorker)
    key = "synthetic-#{System.unique_integer([:positive])}"
    schedule = stale_schedule!(key)

    start_supervised!(
      {JobHealthMonitor,
       oban: [
         repo: Repo,
         prefix: "platform",
         plugins: [{Oban.Plugins.Cron, crontab: [{"*/5 * * * *", CronWorker}]}]
       ]}
    )

    :sys.get_state(JobHealthMonitor, 60_000)

    assert %JobHealth{schedule: "cron", interval_seconds: 300, last_completed_at: nil} =
             Repo.get!(JobHealth, worker)

    Repo.insert!(CronWorker.new(%{}))
    Oban.drain_queue(queue: :job_health_test)
    for message <- [:record, :check], do: send(JobHealthMonitor, message)
    :sys.get_state(JobHealthMonitor, 60_000)

    assert %JobHealth{last_completed_at: %DateTime{}} = Repo.get!(JobHealth, worker)

    assert %JobHealth{overdue_at: %DateTime{} = overdue_at} =
             Repo.get!(JobHealth, "job schedule #{key}")

    :ok = JobHealth.evaluate([], DateTime.shift(overdue_at, second: 1))
    assert events("job schedule #{key}") == ["background_job_overdue_start"]

    set_last_enqueued!(schedule, DateTime.utc_now())
    send(JobHealthMonitor, :check)
    :sys.get_state(JobHealthMonitor, 60_000)
    assert List.last(events("job schedule #{key}")) == "background_job_overdue_end"
  end

  test "a run on demand counts as completed for a job that is registered later" do
    worker = Oban.Worker.to_string(CronWorker)
    start_supervised!({JobHealthMonitor, oban: [repo: Repo, prefix: "platform", plugins: []]})
    :ok = JobHealthMonitor.expect(%{worker => @every_five_minutes})
    :sys.get_state(JobHealthMonitor, 60_000)
    assert %JobHealth{last_completed_at: nil} = Repo.get!(JobHealth, worker)

    Repo.insert!(CronWorker.new(%{}))
    Oban.drain_queue(queue: :job_health_test)
    send(JobHealthMonitor, :record)
    :sys.get_state(JobHealthMonitor, 60_000)

    assert %JobHealth{schedule: "cron", last_completed_at: %DateTime{}} =
             Repo.get!(JobHealth, worker)
  end

  test "interruptions that cannot be recorded are counted once, and completions are kept", %{
    name: name
  } do
    start_supervised!({JobHealthMonitor, oban: [repo: Repo, prefix: "platform", plugins: []]})
    completed = Oban.Worker.to_string(CronWorker)
    Repo.insert!(%JobHealth{name: completed, schedule: "self"})

    Repo.insert!(CronWorker.new(%{}))
    Oban.drain_queue(queue: :job_health_test)
    JobHealthMonitor.interrupted("#{name}.1", "timed out")
    # PostgreSQL does not store this character.
    JobHealthMonitor.interrupted("#{name}.2", "\0")
    send(JobHealthMonitor, :record)
    :sys.get_state(JobHealthMonitor, 60_000)

    assert %JobHealth{last_completed_at: %DateTime{} = completed_at} =
             Repo.get!(JobHealth, completed)

    JobHealthMonitor.interrupted("#{name}.2", "timed out")
    send(JobHealthMonitor, :record)
    :sys.get_state(JobHealthMonitor, 60_000)

    assert %JobHealth{interruptions: 1} = Repo.get!(JobHealth, "#{name}.1")
    assert %JobHealth{interruptions: 2} = Repo.get!(JobHealth, "#{name}.2")
    assert %JobHealth{last_completed_at: ^completed_at} = Repo.get!(JobHealth, completed)
  end

  defp at(minutes), do: DateTime.shift(~U[2031-01-01 00:00:00.000000Z], minute: minutes)

  # The outbox of the events, in the order they were published.
  defp events(name) do
    worker = Oban.Worker.to_string(DurablePublishWorker)

    from(j in Job, where: j.worker == ^worker, order_by: j.id, select: j.args)
    |> Repo.all()
    |> Enum.map(&Jason.decode!(&1["body"]))
    |> Enum.filter(&(get_in(&1, ["metadata", "correlation_uid"]) == name))
    |> Enum.map(& &1["status_code"])
  end

  defp alerts(suffix) do
    actor = SystemActor.system(:job_health_db_test)

    Alert
    |> Ash.Query.filter(contains(source_id, "background_jobs:"))
    |> Ash.Query.sort(triggered_at: :asc)
    |> Ash.read!(actor: actor)
    |> then(fn
      %{results: alerts} -> alerts
      alerts -> alerts
    end)
    |> Enum.filter(&String.ends_with?(&1.source_id, ":" <> suffix))
  end

  defp stale_schedule!(key) do
    JobSchedule
    |> Ash.Changeset.for_create(:create, %{
      job_key: key,
      cron: "*/5 * * * *",
      timezone: "Etc/UTC",
      args: %{},
      enabled: true
    })
    |> Ash.create!(actor: SystemActor.system(:job_health_db_test))
    |> set_last_enqueued!(DateTime.shift(DateTime.utc_now(), hour: -4))
  end

  defp set_last_enqueued!(schedule, time) do
    schedule
    |> Ash.Changeset.for_update(:update_last_enqueued, %{last_enqueued_at: time})
    |> Ash.update!(actor: SystemActor.system(:job_health_db_test))
  end
end
