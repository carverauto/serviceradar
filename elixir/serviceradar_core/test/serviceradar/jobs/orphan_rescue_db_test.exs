defmodule ServiceRadar.Jobs.OrphanRescueDbTest do
  @moduledoc """
  Which `executing` jobs are taken away from which server, and what happens to them.
  """
  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Oban.Job
  alias ServiceRadar.Jobs.OrphanRescue
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  @prefix "platform"
  @lost_after 120

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, id: System.unique_integer([:positive])}
  end

  test "only jobs whose server is provably gone are taken away", %{id: id} do
    # A server that vanished without shutting down.
    lost = server!("lost-#{id}", started: 7_200, seen: 180)
    lost_job = executing!(lost, attempted: 600)
    last_attempt = executing!(lost, attempted: 600, attempt: 3)

    # A server that runs one job for an hour.
    live = server!("live-#{id}", started: 7_200, seen: 10)
    long_job = executing!(live, attempted: 3_600)

    # A server that came back under the same name.
    restarted = server!("restarted-#{id}", started: 300, seen: 10)
    before_restart = executing!(restarted, attempted: 600)
    after_restart = executing!(restarted, attempted: 290)

    # It has not been up long enough to exclude a second live server of that name.
    starting = server!("starting-#{id}", started: 30, seen: 10)
    undecided = executing!(starting, attempted: 600)

    # Servers of a version that writes no heartbeat: only age can tell.
    maybe_running = executing!("old-version-#{id}", attempted: 3_500)
    too_old = executing!("old-version-#{id}", attempted: 3_700)

    assert {:ok, %{available: available, discarded: discarded}} =
             OrphanRescue.rescue_lost(Repo, @prefix, @lost_after)

    assert Enum.map(available, & &1.id) == [lost_job.id, before_restart.id, too_old.id]
    assert Enum.map(discarded, & &1.id) == [last_attempt.id]

    # The attempt counts, so a job that takes its server down ends at some point.
    for job <- [lost_job, before_restart, too_old] do
      assert %Job{state: "available", attempt: 1, max_attempts: 3, errors: [error]} =
               Repo.reload!(job)

      assert %{"attempt" => 1, "at" => _, "error" => "the server running this job is gone" <> _} =
               error
    end

    assert %Job{state: "discarded", discarded_at: %DateTime{}, errors: [_reason]} =
             Repo.reload!(last_attempt)

    for job <- [long_job, after_restart, undecided, maybe_running] do
      assert %Job{state: "executing", errors: []} = Repo.reload!(job)
    end
  end

  test "a restart under the same name moves the start of a server, a second live one moves it back",
       %{id: id} do
    node = "shared-#{id}"
    first_start = DateTime.shift(DateTime.utc_now(), hour: -2)
    second_start = DateTime.shift(DateTime.utc_now(), minute: -5)

    :ok = OrphanRescue.beat(Repo, @prefix, {node, first_start}, first?: true)
    job = executing!(node, attempted: 600)

    :ok = OrphanRescue.beat(Repo, @prefix, {node, second_start}, first?: true)
    # The first server is still there.
    :ok = OrphanRescue.beat(Repo, @prefix, {node, first_start})

    assert {:ok, %{available: [], discarded: []}} =
             OrphanRescue.rescue_lost(Repo, @prefix, @lost_after)

    # It is not any more.
    :ok = OrphanRescue.beat(Repo, @prefix, {node, second_start}, first?: true)

    assert {:ok, %{available: [%{id: rescued}]}} =
             OrphanRescue.rescue_lost(Repo, @prefix, @lost_after)

    assert rescued == job.id
  end

  @tag sandbox: :unboxed
  test "two servers that rescue at once each take different jobs and never wait", %{id: id} do
    node = "lost-#{id}"

    on_exit(fn ->
      Repo.delete_all(from(j in Job, where: fragment("?[1]", j.attempted_by) == ^node))
      Repo.query!("DELETE FROM platform.oban_server_heartbeats WHERE node = $1", [node])
    end)

    server!(node, started: 7_200, seen: 180)
    [held | free] = for _ <- 1..3, do: executing!(node, attempted: 600)
    test = self()

    # The other server is in the middle of its rescue and has locked one job.
    other =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.one!(from(j in Job, where: j.id == ^held.id, lock: "FOR UPDATE"))
          send(test, :locked)
          receive do: (:finish -> :ok)
        end)
      end)

    assert_receive :locked, 10_000

    rescue_task =
      Task.async(fn -> OrphanRescue.rescue_lost(Repo, @prefix, @lost_after) end)

    assert {:ok, %{available: taken, discarded: []}} = Task.await(rescue_task, 10_000)
    assert Enum.map(taken, & &1.id) == Enum.map(free, & &1.id)

    send(other.pid, :finish)
    Task.await(other)

    assert {:ok, %{available: [%{id: rest}]}} =
             OrphanRescue.rescue_lost(Repo, @prefix, @lost_after)

    assert rest == held.id
    for job <- [held | free], do: assert(%Job{errors: [_once]} = Repo.reload!(job))
  end

  defp server!(node, started: started_ago, seen: seen_ago) do
    Repo.query!(
      """
      INSERT INTO platform.oban_server_heartbeats (node, started_at, last_seen)
      VALUES ($1,
              timezone('UTC', clock_timestamp()) - make_interval(secs => $2),
              timezone('UTC', clock_timestamp()) - make_interval(secs => $3))
      """,
      [node, started_ago, seen_ago]
    )

    node
  end

  defp executing!(node, opts) do
    %{}
    |> Job.new(worker: "Synthetic.Worker", queue: :synthetic, max_attempts: 3)
    |> Ecto.Changeset.change(
      state: "executing",
      attempt: Keyword.get(opts, :attempt, 1),
      attempted_at: DateTime.shift(DateTime.utc_now(), second: -Keyword.fetch!(opts, :attempted)),
      attempted_by: [node, Ecto.UUID.generate()]
    )
    |> Repo.insert!()
  end
end
