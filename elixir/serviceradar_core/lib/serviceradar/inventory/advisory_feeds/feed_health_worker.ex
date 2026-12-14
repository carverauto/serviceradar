defmodule ServiceRadar.Inventory.AdvisoryFeeds.FeedHealthWorker do
  @moduledoc """
  Checks every ten minutes whether an advisory feed is overdue.

  It is a job of its own, because the runs of an overdue feed are the ones that
  fail, are cut off or never start.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.Inventory.AdvisoryFeeds.FeedHealth
  alias ServiceRadar.Jobs.SelfScheduling
  alias ServiceRadar.SweepJobs.ObanSupport

  @interval_seconds 600

  @doc "Queues the check unless it is queued already."
  @spec ensure_scheduled() :: {:ok, Oban.Job.t()} | {:error, term()}
  def ensure_scheduled, do: %{} |> new() |> ObanSupport.safe_insert()

  @impl Oban.Worker
  def perform(_job) do
    with :ok <- FeedHealth.check(),
         {:ok, _job} <- SelfScheduling.insert_successor(__MODULE__, %{}, @interval_seconds) do
      :ok
    end
  end
end
