defmodule ServiceRadar.Jobs.TimeLimitTest do
  use ExUnit.Case, async: true

  alias Oban.Job
  alias Oban.Worker
  alias ServiceRadar.Jobs.TimeLimit

  @moduletag :db_free

  defmodule OwnLimit do
    @moduledoc false
    use Worker

    @impl Worker
    def perform(_job), do: :ok

    @impl Worker
    def timeout(%Job{args: %{"ms" => ms}}), do: ms
  end

  test "a job without a limit of its own gets the default, whoever generated its worker" do
    worker = ServiceRadar.Jobs.JobSchedule.IdentityReconciliationScheduler
    assert worker.timeout(%Job{}) == :infinity
    assert limit(Worker.to_string(worker)) == TimeLimit.default()

    # A job left over from a version that still had its worker.
    assert limit("ServiceRadar.Jobs.SyntheticRemovedWorker") == TimeLimit.default()
  end

  test "a worker keeps its own limit, up to the age at which a job counts as lost" do
    name = Worker.to_string(OwnLimit)
    assert limit(name, %{"ms" => 1_000}) == 1_000
    assert limit(name, %{"ms" => to_timeout(day: 1)}) == TimeLimit.longest()
    assert TimeLimit.rescue_after() > TimeLimit.longest()
  end

  # A renamed worker would silently fall back to the default, and a run that needs
  # longer would then never finish.
  test "every worker with a longer limit exists and gets it" do
    for {"ServiceRadar." <> _ = name, limit} <- TimeLimit.longer() do
      assert {:ok, worker} = Worker.from_string(name)
      assert {name, worker.timeout(%Job{args: %{}})} == {name, :infinity}
      assert limit(name) == limit
    end
  end

  defp limit(worker, args \\ %{}), do: TimeLimit.limit(%Job{worker: worker, args: args})
end
