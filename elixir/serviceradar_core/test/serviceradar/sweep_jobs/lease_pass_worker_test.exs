defmodule ServiceRadar.SweepJobs.LeasePassWorkerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.SweepJobs.LeasePassWorker

  @moduletag :db_free

  test "ticks dedupe over pending states with no period" do
    # The insert-time contract Oban enforces: a pending tick conflicts forever, and an
    # `executing` row never blocks a tick.
    assert %{period: :infinity, states: [:available, :scheduled]} =
             LeasePassWorker.new(%{}).changes.unique
  end

  test "the execution backstop is the provisional fifteen minutes" do
    assert LeasePassWorker.timeout_ms() == 15 * 60_000
    assert LeasePassWorker.timeout(%Oban.Job{}) == LeasePassWorker.timeout_ms()
  end
end
