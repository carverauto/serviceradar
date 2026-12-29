defmodule ServiceRadar.Jobs.JobSupervisionDbTest do
  @moduledoc """
  A job that hangs, a server that stops and a server that vanishes, with a running Oban.

  The queue has one slot, as small as a queue can be.
  """
  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Oban.Job
  alias ServiceRadar.Inventory.AgentLinkRepairWorker
  alias ServiceRadar.Inventory.BumblebeeCatalogRefreshWorker
  alias ServiceRadar.Inventory.BumblebeeCatalogScheduler
  alias ServiceRadar.Jobs.JobHealth
  alias ServiceRadar.Jobs.JobHealthMonitor
  alias ServiceRadar.Jobs.JobSupervisionDbTest
  alias ServiceRadar.Jobs.SelfScheduledJobKeeper
  alias ServiceRadar.Jobs.ServerHeartbeat
  alias ServiceRadar.Jobs.TimeLimit
  alias ServiceRadar.Observability.IpEnrichmentCleanupWorker
  alias ServiceRadar.Observability.StatefulAlertCleanupWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @moduletag :capture_log

  @oban __MODULE__.Oban
  @queue :job_supervision_test

  defmodule HangingWorker do
    @moduledoc false
    use Oban.Worker, queue: :job_supervision_test, max_attempts: 3

    @impl Oban.Worker
    def perform(%Job{id: id, args: args}) do
      if args["trap_exits"], do: Process.flag(:trap_exit, true)
      send(JobSupervisionDbTest, {:running, id, self()})
      receive do: (:never -> :ok)
    end
  end

  defmodule QuickWorker do
    @moduledoc false
    use Oban.Worker, queue: :job_supervision_test

    @impl Oban.Worker
    def perform(%Job{id: id}) do
      send(JobSupervisionDbTest, {:ran, id})
      :ok
    end
  end

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    Process.register(self(), __MODULE__)
    node = "host01-#{System.unique_integer([:positive])}"

    {:ok,
     node: node,
     config: [
       name: @oban,
       repo: Repo,
       prefix: "platform",
       node: node,
       queues: [{@queue, 1}],
       notifier: Oban.Notifiers.Isolated,
       peer: false,
       plugins: false,
       stage_interval: 50,
       shutdown_grace_period: 50
     ]}
  end

  test "a server that stops returns the job it was running, uncharged", ctx do
    children = ServiceRadar.Application.oban_children(ctx.config)
    start_supervised!(supervisor(children))

    job = Oban.insert!(@oban, HangingWorker.new(%{}))
    assert_receive {:running, id, _pid} when id == job.id, 10_000

    # Taken by a producer this server does not know.
    foreign = executing!(ctx.node)

    stop_supervised!(:server)

    assert %Job{state: "available", attempt: 1, max_attempts: 4, errors: [error]} =
             Repo.reload!(job)

    assert error["error"] ==
             "the server #{ctx.node} stopped while this job ran; returned without charging the attempt"

    assert %Job{state: "executing"} = Repo.reload!(foreign)
  end

  for {name, args, expectation} <- [
        {"is stopped", %{}, :timeout},
        {"and ignores its exit is killed", %{"trap_exits" => true}, :killed}
      ] do
    test "a job that hangs #{name} at its limit, and the next one runs", ctx do
      start_supervised!({JobHealthMonitor, oban: ctx.config})

      # The watchdog covers the database acknowledgement too. A slow write
      # by the next job must not trigger the hanging worker's 300ms limit.
      worker = Oban.Worker.to_string(HangingWorker)

      limit = fn
        %Job{worker: ^worker} -> 300
        job -> TimeLimit.limit(job)
      end

      start_supervised!({TimeLimit, oban_name: @oban, limit: limit, stop_grace: 100})

      start_supervised!({Oban, ctx.config})

      hung = Oban.insert!(@oban, HangingWorker.new(unquote(Macro.escape(args))))
      assert_receive {:running, id, hung_pid} when id == hung.id, 10_000

      next = Oban.insert!(@oban, QuickWorker.new(%{}))
      assert_receive {:ran, id} when id == next.id, 10_000

      # Oban records the failed attempt in a separate task. The next worker
      # can send :ran before either job's state has been persisted.
      assert eventually(fn -> Repo.reload!(next).state == "completed" end)
      assert eventually(fn -> Repo.reload!(hung).state == "retryable" end)

      {expected_oban_error, expected_interruption} =
        expected_interruption_reasons(unquote(expectation), worker, hung_pid)

      assert %Job{state: "retryable", attempt: 1, max_attempts: 3, errors: [error]} =
               Repo.reload!(hung)

      assert error["error"] == expected_oban_error

      # It counts towards the alert for jobs that are interrupted repeatedly.
      assert eventually(fn ->
               send(JobHealthMonitor, :record)
               :sys.get_state(JobHealthMonitor, 60_000)
               match?(%JobHealth{interruptions: 1}, Repo.get(JobHealth, worker))
             end)

      assert %JobHealth{interruptions: 1, last_interruption: interruption} =
               Repo.get!(JobHealth, worker)

      assert interruption == expected_interruption
    end
  end

  test "jobs of a vanished server are rescued while every slot of the queue is busy", ctx do
    start_supervised!({JobHealthMonitor, oban: ctx.config})

    # A gap longer than three beats resets the healthy window. Allow for
    # ordinary database round trips while keeping the one-second loss limit.
    start_supervised!(
      {ServerHeartbeat, oban: ctx.config, interval_ms: 250, lost_after_seconds: 1}
    )

    start_supervised!({Oban, ctx.config})

    long = Oban.insert!(@oban, HangingWorker.new(%{}))
    assert_receive {:running, id, _pid} when id == long.id, 10_000

    gone = "host02-#{System.unique_integer([:positive])}"

    Repo.query!(
      """
      INSERT INTO platform.oban_server_heartbeats (node, started_at, last_seen)
      SELECT $1, at, at FROM (SELECT timezone('UTC', now()) - interval '1 hour' AS at) AS past
      """,
      [gone]
    )

    orphan = executing!(gone)

    assert eventually(fn -> Repo.reload!(orphan).state == "available" end)

    assert %Job{state: "available", errors: [error]} = Repo.reload!(orphan)
    assert error["error"] == "the server running this job is gone; the attempt counts"
    # The job of this server runs on.
    assert %Job{state: "executing", errors: []} = Repo.reload!(long)
  end

  test "a self-scheduling job whose last run was discarded is scheduled again" do
    config = Application.get_env(:serviceradar_core, BumblebeeCatalogRefreshWorker, [])

    on_exit(fn ->
      Application.put_env(:serviceradar_core, BumblebeeCatalogRefreshWorker, config)
    end)

    Application.put_env(
      :serviceradar_core,
      BumblebeeCatalogRefreshWorker,
      Keyword.put(config, :enabled, true)
    )

    for {scheduler, worker} <- [
          {SelfScheduledJobKeeper, StatefulAlertCleanupWorker},
          {BumblebeeCatalogScheduler, BumblebeeCatalogRefreshWorker}
        ] do
      name = Oban.Worker.to_string(worker)
      jobs = from(j in Job, where: j.worker == ^name)
      pending = from(j in jobs, where: j.state in ["available", "scheduled"])
      Repo.delete_all(jobs)

      keeper = start_supervised!(scheduler)
      assert eventually(fn -> Repo.exists?(pending) end)

      Repo.update_all(jobs, set: [state: "discarded", discarded_at: DateTime.utc_now()])

      # The next of its regular checks.
      send(keeper, :ensure_jobs)
      assert eventually(fn -> Repo.exists?(pending) end)
    end
  end

  test "a run inserts its next run while it is itself executing" do
    for worker <- [AgentLinkRepairWorker, IpEnrichmentCleanupWorker] do
      queue = worker.__opts__()[:queue]
      queue_name = to_string(queue)
      name = Oban.Worker.to_string(worker)
      jobs = from(j in Job, where: j.worker == ^name)
      # Drain only this test's job: the sandbox rolls these deletes back.
      Repo.delete_all(from(j in Job, where: j.queue == ^queue_name))

      Oban.insert!(worker.new(%{}))
      Oban.drain_queue(queue: queue, with_safety: false)

      assert [%Job{meta: %{"self_scheduled_in" => seconds}}] =
               Repo.all(from(j in jobs, where: j.state == "scheduled"))

      assert seconds > 0
    end
  end

  defp supervisor(children) do
    %{
      id: :server,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
    }
  end

  defp executing!(node) do
    %{}
    |> HangingWorker.new()
    |> Ecto.Changeset.change(
      state: "executing",
      attempt: 1,
      attempted_at: DateTime.shift(DateTime.utc_now(), minute: -10),
      attempted_by: [node, Ecto.UUID.generate()]
    )
    |> Repo.insert!()
  end

  defp expected_interruption_reasons(:timeout, worker, _pid) do
    reason = "#{worker} timed out after 300ms"
    {"** (Oban.TimeoutError) #{reason}", reason}
  end

  defp expected_interruption_reasons(:killed, _worker, pid) do
    {"** (EXIT from #{inspect(pid)}) killed", "its process was killed"}
  end

  defp eventually(check, attempts \\ 200) do
    cond do
      check.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(check, attempts - 1)
    end
  end
end
