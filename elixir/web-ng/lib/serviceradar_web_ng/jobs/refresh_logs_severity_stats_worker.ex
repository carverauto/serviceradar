defmodule ServiceRadarWebNG.Jobs.RefreshLogsSeverityStatsWorker do
  @moduledoc """
  Oban worker that refreshes the logs_severity_stats_5m continuous aggregate.
  """

  use Oban.Worker, queue: :web_maintenance, max_attempts: 3

  alias ServiceRadar.Jobs.RefreshLogsSeverityStatsWorker

  # Aggregates all logs since the last run.
  @impl Oban.Worker
  def timeout(_job), do: to_timeout(hour: 1)

  @impl Oban.Worker
  def perform(job) do
    RefreshLogsSeverityStatsWorker.perform(job)
  end

  defdelegate refresh_sql, to: RefreshLogsSeverityStatsWorker
end
