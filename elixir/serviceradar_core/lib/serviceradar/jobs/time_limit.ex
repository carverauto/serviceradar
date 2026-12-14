defmodule ServiceRadar.Jobs.TimeLimit do
  @moduledoc """
  Gives every background job a time limit and stops the jobs that exceed it.

  Oban lets a job run forever unless its worker defines `timeout/1`. One job that
  hangs then holds its queue slot, and a worker that is unique over `executing`
  cannot be enqueued again. This applies to all workers, also to those that
  AshOban generates, without any change to them:

    * a worker that defines `timeout/1` (or an AshOban trigger with `timeout`)
      keeps that limit;
    * a worker listed in `@longer` gets the limit stated there;
    * every other worker gets #{div(to_timeout(minute: 15), 60_000)} minutes.

  ## What happens at the limit

  The job process is stopped with the `Oban.TimeoutError` that Oban itself uses,
  so Oban records a failed attempt with that reason, retries or discards the job,
  and `ServiceRadar.Observability.ObanFailureEventReporter` reports it. A process
  that does not stop on that, because it traps exits, is killed seconds later.

  The watch over a job starts with the `[:oban, :job, :start]` event, in a
  process of its own per job. It is started before Oban, so no job runs without.

  ## Choosing a limit

  Add a worker to `@longer`, or in an application above this one a `timeout/1` to
  the worker, when a run can take longer than the default in a large installation,
  above all when a stopped run starts over from the beginning: a limit it cannot
  meet then never lets it finish. `longest/0` bounds every limit, because
  `Oban.Plugins.Lifeline` assumes that no run is older than `rescue_after/0`.
  """

  alias Oban.TimeoutError
  alias Oban.Worker

  require Logger

  @default to_timeout(minute: 15)
  @longest to_timeout(hour: 6)
  @stop_grace to_timeout(second: 5)
  @handler {__MODULE__, :job_start}

  @longer [
    # One statement of the copy may run for four hours in the warehouse. A stopped
    # run continues with the next hour of data.
    {to_timeout(hour: 6), ["ServiceRadar.Jobs.MigrateStarRocksTraceTablesWorker"]},

    # Up to 100 query batches of two minutes. A stopped run starts at its cursor.
    {to_timeout(hour: 4), ["ServiceRadar.Observability.ThreatIntelRetrohuntWorker"]},

    # A stopped run loses its work and starts over, and what it has to do grows
    # with the fleet or with the time since the last run.
    {to_timeout(hour: 3),
     [
       "ServiceRadar.Inventory.EndpointVulnerabilityMatchWorker",
       "ServiceRadar.Jobs.RefreshTraceSummariesWorker"
     ]},

    # Work in proportion to the fleet or to all stored history, or several
    # statements of up to ten minutes.
    {to_timeout(hour: 2),
     [
       "ServiceRadar.Camera.StreamSecretScrubWorker",
       "ServiceRadar.Inventory.AdvisoryFeeds.OrdinalBackfillWorker",
       "ServiceRadar.Inventory.ExposureSnapshotPublisherWorker",
       "ServiceRadar.Observability.CapacityForecasting.Worker",
       "ServiceRadar.Observability.DataRetentionWorker",
       "ServiceRadar.Observability.SeasonalDisposition.EdgeBaselineProducer",
       "ServiceRadar.Observability.SeasonalDisposition.Worker",
       "ServiceRadar.PrefixTags.NetboxImportWorker"
     ]},
    {to_timeout(hour: 1),
     [
       # One request or lookup after the other, each with its own timeout.
       "ServiceRadar.Catalog.CatalogSyncWorker",
       "ServiceRadar.Integrations.ArmisNorthboundRunWorker",
       "ServiceRadar.Inventory.DeviceHostnameRdnsSettings.Worker",
       "ServiceRadar.Inventory.WebPropertyDiscoveryWorker",
       "ServiceRadar.ObjectStore.RetentionWorker",

       # A download whose length depends on the size of the file and the line.
       "ServiceRadar.Inventory.BumblebeeCatalogRefreshWorker",
       "ServiceRadar.Observability.GeoLiteMmdbDownloadWorker",
       "ServiceRadar.Observability.IpinfoMmdbDownloadWorker",
       "ServiceRadar.Observability.ThreatIntelFeedRefreshWorker",

       # Deletes in batches until nothing is left or a batch limit is reached.
       "ServiceRadar.Automation.Ansible.RetentionWorker",
       "ServiceRadar.Credentials.BrokerRetentionWorker",
       "ServiceRadar.Edge.AgentCommandCleanupWorker",
       "ServiceRadar.Edge.EdgeLedgerRetentionWorker",
       "ServiceRadar.Inventory.DeviceCleanupWorker",
       "ServiceRadar.Inventory.DeviceIdentifierGcWorker",
       "ServiceRadar.Jobs.AlertsRetentionWorker",
       "ServiceRadar.Notifications.DeliveryRetentionWorker",
       "ServiceRadar.Security.AuditVersionRetentionWorker",
       "ServiceRadar.SweepJobs.SweepDataCleanupWorker",

       # Reads or rewrites every device, job or record once.
       "ServiceRadar.Edge.AgentCommandRecordScrubWorker",
       "ServiceRadar.Integrations.ArmisNorthboundConflictAuditWorker",
       "ServiceRadar.Inventory.Availability.ReconcileWorker",
       "ServiceRadar.Inventory.EndpointPackageSetBuildWorker",
       "ServiceRadar.Inventory.Identity.AwxSourceRetirementWorker",
       "ServiceRadar.Inventory.Identity.SourceRetirementWorker",
       "ServiceRadar.Jobs.JobSchedule.IdentityReconciliationWorker",
       "ServiceRadar.Jobs.RefreshLogsSeverityStatsWorker",
       "ServiceRadar.NetworkDiscovery.MapperJobSNMPCredentialBackfillWorker",
       "ServiceRadar.Observability.NetflowExporterCacheRefreshWorker",
       "ServiceRadar.Observability.NetflowInterfaceCacheRefreshWorker",
       "ServiceRadar.Observability.NetflowSecurityRefreshWorker",
       "ServiceRadar.Plugins.PluginUpdatePolicyBackfillWorker",
       "ServiceRadar.PrefixTags.DnsPolicyMaterializeWorker",
       "ServiceRadar.PrefixTags.ThreatIntelMaterializeWorker",
       "ServiceRadar.SNMPProfiles.SNMPTargetCredentialBackfillWorker"
     ]}
  ]

  @limits for {limit, workers} <- @longer, worker <- workers, into: %{}, do: {worker, limit}

  @doc "The limit of a worker that states none, in milliseconds."
  @spec default() :: pos_integer()
  def default, do: @default

  @doc "The longest limit any job can have, in milliseconds."
  @spec longest() :: pos_integer()
  def longest, do: @longest

  @doc """
  The age in milliseconds from which an `executing` job cannot be running any more.

  This is for rescuers that can only go by age.
  """
  @spec rescue_after() :: pos_integer()
  def rescue_after, do: @longest + to_timeout(hour: 1)

  @doc "The workers that have a longer limit, with that limit in milliseconds."
  @spec longer() :: %{String.t() => pos_integer()}
  def longer, do: @limits

  @doc "The time limit of `job` in milliseconds."
  @spec limit(Oban.Job.t()) :: pos_integer()
  def limit(%Oban.Job{worker: name} = job) do
    with {:ok, worker} <- Worker.from_string(name),
         limit when is_integer(limit) <- worker.timeout(job) do
      min(limit, @longest)
    else
      _no_limit_of_its_own -> Map.get(@limits, name, @default)
    end
  end

  @doc """
  Options: `:oban_name` (default `Oban`). Tests may set `:name`, `:limit`, a
  function that replaces `limit/1`, and `:stop_grace`.
  """
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    with {:ok, pid} <- Task.Supervisor.start_link(name: name) do
      handler = {@handler, name}
      :telemetry.detach(handler)

      :ok =
        :telemetry.attach(handler, [:oban, :job, :start], &__MODULE__.watch/4, %{
          oban_name: Keyword.get(opts, :oban_name, Oban),
          supervisor: name,
          limit: Keyword.get(opts, :limit, &__MODULE__.limit/1),
          stop_grace: Keyword.get(opts, :stop_grace, @stop_grace)
        })

      {:ok, pid}
    end
  end

  @doc false
  # Runs in the job process.
  def watch(_event, _measurements, %{job: job, conf: %{name: name}}, %{oban_name: name} = to) do
    args = [self(), job.worker, to.limit.(job), to.stop_grace]
    {:ok, _pid} = Task.Supervisor.start_child(to.supervisor, __MODULE__, :guard, args)
    :ok
  catch
    # Telemetry removes a handler that fails, and with it the limit of every later job.
    kind, reason ->
      Logger.error("Background job runs without a time limit",
        worker: job.worker,
        reason: Exception.format_banner(kind, reason)
      )
  end

  def watch(_event, _measurements, _metadata, _config), do: :ok

  @doc false
  def guard(job_process, worker, limit, stop_grace) do
    monitor = Process.monitor(job_process)

    with :running <- await_end(monitor, limit),
         Process.exit(job_process, TimeoutError.exception({worker, limit})),
         :running <- await_end(monitor, stop_grace) do
      Logger.error("Background job did not stop at its time limit and was killed",
        worker: worker
      )

      Process.exit(job_process, :kill)
    end
  end

  defp await_end(monitor, timeout) do
    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ended
    after
      timeout -> :running
    end
  end
end
