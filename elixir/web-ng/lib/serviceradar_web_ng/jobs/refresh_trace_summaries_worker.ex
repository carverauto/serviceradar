defmodule ServiceRadarWebNG.Jobs.RefreshTraceSummariesWorker do
  @moduledoc """
  Oban worker that incrementally refreshes the otel_trace_summaries table.
  """

  use Oban.Worker, queue: :web_maintenance, max_attempts: 3

  alias ServiceRadar.Jobs.RefreshTraceSummariesWorker

  # A stopped run starts over with all spans since the last one.
  @impl Oban.Worker
  def timeout(_job), do: to_timeout(hour: 3)

  @impl Oban.Worker
  def perform(job) do
    RefreshTraceSummariesWorker.perform(job)
  end

  defdelegate upsert_sql, to: RefreshTraceSummariesWorker
  defdelegate cleanup_batch_sql, to: RefreshTraceSummariesWorker
end
