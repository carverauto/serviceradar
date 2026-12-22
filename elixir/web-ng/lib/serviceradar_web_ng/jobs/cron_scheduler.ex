defmodule ServiceRadarWebNG.Jobs.CronScheduler do
  @moduledoc """
  Starts the jobs that web-ng runs by a cron expression.

  Add a web-ng job here and not to a crontab: web-ng is never the Oban leader, and
  `Oban.Plugins.Cron` does nothing without one. A worker in this list has
  `schedule/0`, its cron expression or `nil` while the job is disabled. The rest is
  done by `ServiceRadar.Jobs.CronChain`.
  """

  use ServiceRadar.ObanEnsureScheduled,
    workers: [
      ServiceRadarWebNG.Dashboards.ReportScannerWorker,
      ServiceRadarWebNG.Dashboards.PackageRetentionWorker,
      ServiceRadarWebNG.Plugins.BlobRetentionWorker
    ],
    label: "Scheduled web job",
    named_start?: true

  @doc "Workers that web-ng runs by a cron expression, disabled ones included."
  @spec workers() :: [module()]
  def workers, do: @scheduled_workers

  @doc "The child specs to supervise: none while every job is disabled."
  @spec children() :: [module()]
  def children, do: if(Enum.any?(workers(), & &1.schedule()), do: [__MODULE__], else: [])
end
