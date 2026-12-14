defmodule ServiceRadar.Jobs.CronChainDbTest do
  @moduledoc "Jobs that run by a cron expression without the cron plugin of Oban."
  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Oban.Job
  alias ServiceRadar.Jobs.CronChain
  alias ServiceRadar.Jobs.JobHealth
  alias ServiceRadar.Jobs.JobHealthMonitor
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @moduletag :capture_log

  @yearly "0 0 1 1 *"
  @monthly "30 6 1 * *"

  defmodule ChainWorker do
    @moduledoc false
    # As strict as a worker can be, so that a run would count as its own successor.
    use Oban.Worker,
      queue: :cron_chain_test,
      max_attempts: 3,
      unique: [period: :infinity, states: :incomplete]

    @impl Oban.Worker
    def perform(_job), do: :ok
  end

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "one run is pending, at the next tick, however often servers ask for it" do
    next_year = DateTime.new!(Date.new!(Date.utc_today().year + 1, 1, 1), ~T[00:00:00])

    assert {:ok, :disabled} = CronChain.ensure_scheduled(ChainWorker, nil)
    assert jobs() == []

    assert {:ok, %Job{}} = CronChain.ensure_scheduled(ChainWorker, @yearly)
    assert {:ok, :already_scheduled} = CronChain.ensure_scheduled(ChainWorker, @yearly)
    assert [%Job{state: "scheduled"} = job] = jobs()
    assert DateTime.compare(job.scheduled_at, next_year) == :eq

    # A changed setting does not wait for the run of the old one.
    assert {:ok, :already_scheduled} = CronChain.ensure_scheduled(ChainWorker, @monthly)
    assert [%Job{id: id, scheduled_at: moved}] = jobs()
    assert id == job.id
    assert {moved.day, moved.hour, moved.minute} == {1, 6, 30}
    assert DateTime.diff(moved, DateTime.utc_now(), :day) <= 31
  end

  test "a run that is over inserts the next one, once" do
    {:ok, job} = CronChain.ensure_scheduled(ChainWorker, @yearly)
    job = executing!(job, 1)

    # It will run again itself.
    for result <- [{:error, :failed}, {:snooze, 60}] do
      assert CronChain.run(job, @yearly, fn -> result end) == result
      assert [%Job{state: "executing"}] = jobs()
    end

    # Run twice, as after the rescue from a server that was only cut off.
    for _ <- 1..2, do: assert(:ok = CronChain.run(job, @yearly, fn -> :ok end))
    assert [_this, %Job{state: "scheduled"} = next] = jobs()
    # The tick of this run is not used again, although it is still ahead by this clock.
    assert next.scheduled_at.year == job.scheduled_at.year + 1

    Repo.delete!(next)
    last = executing!(job, 3)
    assert {:error, :failed} = CronChain.run(last, @yearly, fn -> {:error, :failed} end)
    assert [_this, %Job{state: "scheduled"}] = jobs()
  end

  test "neither a manual run nor a job disabled since continues the chain" do
    manual = Oban.insert!(ChainWorker.new(%{"manual" => true}))
    assert :ok = CronChain.run(manual, @yearly, fn -> :ok end)
    assert [%Job{id: id}] = jobs()
    assert id == manual.id

    # A pending manual run does not stand in for the scheduled one.
    assert {:ok, %Job{conflict?: false} = job} = CronChain.ensure_scheduled(ChainWorker, @yearly)
    assert :ok = CronChain.run(executing!(job, 1), nil, fn -> :ok end)
    assert [_manual, %Job{state: "executing"}] = jobs()
  end

  test "a worker that never completes is reported as overdue" do
    name = Oban.Worker.to_string(ChainWorker)

    monitor =
      start_supervised!({JobHealthMonitor, oban: [repo: Repo, peer: false, plugins: false]})

    {:ok, _job} = CronChain.ensure_scheduled(ChainWorker, "* * * * *")
    :sys.get_state(monitor, 60_000)
    assert %JobHealth{overdue_at: %DateTime{}, overdue_alert: nil} = Repo.get!(JobHealth, name)

    Repo.update_all(from(h in JobHealth, where: h.name == ^name),
      set: [overdue_at: DateTime.shift(DateTime.utc_now(), minute: -1)]
    )

    send(monitor, :check)
    :sys.get_state(monitor, 60_000)
    assert %JobHealth{overdue_alert: "background_jobs:overdue" <> _} = Repo.get!(JobHealth, name)
  end

  defp jobs do
    Repo.all(
      from(j in Job, where: j.worker == ^Oban.Worker.to_string(ChainWorker), order_by: j.id)
    )
  end

  defp executing!(job, attempt) do
    job |> Ecto.Changeset.change(state: "executing", attempt: attempt) |> Repo.update!()
  end
end
