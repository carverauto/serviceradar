defmodule ServiceRadarWebNG.Jobs.JobCatalog do
  @moduledoc """
  Unified catalog of background jobs from all sources.

  This module provides a unified view of:
  1. Oban.Plugins.Cron jobs (config-based system maintenance)
  2. AshOban triggered jobs (resource-based scheduled actions)
  3. Self-scheduling workers (workers that implement `ensure_scheduled/0` and re-schedule themselves),
     among them web-ng's own scheduled jobs (`ServiceRadarWebNG.Jobs.CronScheduler`)

  The old ng_job_schedules table approach is deprecated in favor of:
  - Using Oban.Plugins.Cron for simple, fixed-schedule maintenance jobs of core
  - Using AshOban triggers for resource-action based scheduling
  - Using self-scheduling workers for dynamic/feature-gated periodic work (e.g. netflow enrichment)
  """

  alias Oban.Cron.Expression
  alias Oban.Worker
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.OnboardingPackage
  alias ServiceRadar.Integrations.ArmisNorthboundRunWorker
  alias ServiceRadar.Integrations.IntegrationSource
  alias ServiceRadar.Inventory.DeviceHostnameRdnsSettings
  alias ServiceRadar.Jobs.CoreCrontab
  alias ServiceRadar.Jobs.SettingsBackupDestination
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Monitoring.PollingSchedule
  alias ServiceRadar.Monitoring.ServiceCheck
  alias ServiceRadar.Oban.Router
  alias ServiceRadar.ObjectStore.RetentionWorker, as: ObjectStoreRetentionWorker
  alias ServiceRadar.VulnerabilityService.CheckWorker, as: VulnerabilityCheckWorker
  alias ServiceRadarWebNG.Jobs.CronScheduler

  @dashboard_package_retention_worker Module.concat([
                                        "ServiceRadarWebNG",
                                        "Dashboards",
                                        "PackageRetentionWorker"
                                      ])

  @plugin_blob_retention_worker Module.concat([
                                  "ServiceRadarWebNG",
                                  "Plugins",
                                  "BlobRetentionWorker"
                                ])

  @active_states ["available", "scheduled", "executing", "retryable"]

  @type job_entry :: %{
          id: String.t(),
          name: String.t(),
          description: String.t(),
          source: :cron_plugin | :ash_oban | :self_scheduling | :manual,
          cron: String.t() | nil,
          queue: atom(),
          enabled: boolean(),
          worker: module() | nil,
          scheduler: module() | nil,
          resource: module() | nil,
          action: atom() | nil,
          last_run_at: DateTime.t() | nil,
          next_run_at: DateTime.t() | nil,
          args_filter: map() | nil,
          integration_source_id: String.t() | nil
        }

  @doc """
  List all scheduled jobs from all sources.
  """
  @spec list_all_jobs() :: [job_entry()]
  def list_all_jobs do
    cron = build_cron_jobs()
    ash_oban = build_ash_oban_jobs()
    self_scheduling = build_self_scheduling_jobs()
    retention = build_retention_jobs()
    armis = armis_northbound_jobs()

    last_runs =
      (cron ++ ash_oban ++ self_scheduling)
      |> unfiltered_worker_strs()
      |> fetch_last_runs()

    self_state =
      self_scheduling
      |> unfiltered_worker_strs()
      |> fetch_self_scheduling_state()

    retention_last_runs = fetch_filtered_last_runs(retention)

    Enum.map(cron, &attach_last_run(&1, last_runs)) ++
      Enum.map(ash_oban, &attach_last_run(&1, last_runs)) ++
      Enum.map(self_scheduling, fn job ->
        job
        |> attach_last_run(last_runs)
        |> attach_self_scheduling_state(self_state)
      end) ++
      Enum.map(retention, &attach_filtered_last_run(&1, retention_last_runs)) ++
      armis
  end

  @doc """
  Count all jobs across all catalog sources without querying Oban job history.
  """
  @spec count_all_jobs() :: non_neg_integer()
  def count_all_jobs do
    cron_job_count() + ash_oban_job_count() + length(self_scheduling_workers()) + manual_job_count()
  end

  @doc """
  Human-readable name and description for a worker module.

  Used by the Jobs admin list. Modules whose last segment is `Worker` are
  labeled from the parent (CapacityForecasting.Worker -> "Capacity forecasting")
  instead of rendering a blank name.
  """
  @spec worker_label(module()) :: %{name: String.t(), description: String.t()}
  def worker_label(worker) when is_atom(worker) do
    %{name: worker_name(worker), description: worker_description(worker)}
  end

  @doc """
  Get a single job by its ID.
  """
  @spec get_job(String.t()) :: {:ok, job_entry()} | {:error, :not_found}
  def get_job(id) do
    case Enum.find(list_all_jobs(), &(&1.id == id)) do
      nil -> {:error, :not_found}
      job -> {:ok, job}
    end
  end

  @doc """
  List jobs with optional filters, sorting, and pagination.

  ## Options
  - `:source` - filter by :cron_plugin or :ash_oban
  - `:search` - search by name (case-insensitive)
  - `:enabled` - filter by enabled status
  - `:sort_by` - field to sort by (:name, :source, :cron, :last_run_at, :next_run_at)
  - `:sort_dir` - sort direction (:asc or :desc)
  - `:page` - page number (1-indexed)
  - `:per_page` - items per page

  Returns `{jobs, total_count}` when pagination is used, or just `jobs` otherwise.
  """
  @spec list_jobs(keyword()) :: [job_entry()] | {[job_entry()], non_neg_integer()}
  def list_jobs(filters \\ []) do
    jobs =
      list_all_jobs()
      |> maybe_filter_source(filters[:source])
      |> maybe_filter_search(filters[:search])
      |> maybe_filter_enabled(filters[:enabled])
      |> maybe_sort(filters[:sort_by], filters[:sort_dir])

    case {filters[:page], filters[:per_page]} do
      {nil, _} ->
        jobs

      {_, nil} ->
        jobs

      {page, per_page} when is_integer(page) and is_integer(per_page) ->
        total = length(jobs)
        offset = (page - 1) * per_page
        paginated = jobs |> Enum.drop(offset) |> Enum.take(per_page)
        {paginated, total}
    end
  end

  defp maybe_filter_source(jobs, nil), do: jobs
  defp maybe_filter_source(jobs, source), do: Enum.filter(jobs, &(&1.source == source))

  defp maybe_filter_search(jobs, nil), do: jobs
  defp maybe_filter_search(jobs, ""), do: jobs

  defp maybe_filter_search(jobs, search) do
    search_lower = String.downcase(search)

    Enum.filter(jobs, fn job ->
      String.contains?(String.downcase(job.name), search_lower) ||
        String.contains?(String.downcase(job.description), search_lower)
    end)
  end

  defp maybe_filter_enabled(jobs, nil), do: jobs
  defp maybe_filter_enabled(jobs, enabled), do: Enum.filter(jobs, &(&1.enabled == enabled))

  defp maybe_sort(jobs, nil, _dir), do: jobs

  defp maybe_sort(jobs, field, dir) when field in [:name, :source, :cron, :last_run_at, :next_run_at] do
    sorter = fn job ->
      value = Map.get(job, field)
      # Handle nil values - put them at the end
      case value do
        nil -> {1, nil}
        v -> {0, v}
      end
    end

    case dir do
      :desc -> Enum.sort_by(jobs, sorter, :desc)
      _ -> Enum.sort_by(jobs, sorter, :asc)
    end
  end

  defp maybe_sort(jobs, _field, _dir), do: jobs

  @doc """
  List jobs configured via Oban.Plugins.Cron in config.
  """
  @spec cron_jobs() :: [job_entry()]
  def cron_jobs do
    jobs = build_cron_jobs()
    last_runs = jobs |> unfiltered_worker_strs() |> fetch_last_runs()
    Enum.map(jobs, &attach_last_run(&1, last_runs))
  end

  defp build_cron_jobs do
    case get_cron_config() do
      nil ->
        []

      crontab ->
        Enum.map(crontab, fn entry ->
          {cron_expr, worker, opts} = parse_cron_entry(entry)

          %{
            id: "cron:#{inspect(worker)}",
            name: worker_name(worker),
            description: worker_description(worker),
            source: :cron_plugin,
            cron: cron_expr,
            queue: Keyword.get(opts, :queue, :default),
            enabled: true,
            worker: worker,
            resource: nil,
            action: nil,
            last_run_at: nil,
            next_run_at: next_run_at(cron_expr),
            args_filter: nil,
            integration_source_id: nil
          }
        end)
    end
  end

  defp cron_job_count do
    case get_cron_config() do
      nil -> 0
      crontab -> length(crontab)
    end
  end

  @doc """
  List jobs configured via AshOban triggers on resources.
  """
  @spec ash_oban_jobs() :: [job_entry()]
  def ash_oban_jobs do
    jobs = build_ash_oban_jobs()
    last_runs = jobs |> unfiltered_worker_strs() |> fetch_last_runs()
    Enum.map(jobs, &attach_last_run(&1, last_runs))
  end

  defp build_ash_oban_jobs do
    Enum.flat_map(ash_oban_resources(), &resource_triggers/1)
  end

  defp ash_oban_job_count do
    Enum.reduce(ash_oban_resources(), 0, fn resource, acc ->
      acc + length(safe_oban_triggers(resource))
    end)
  end

  @doc """
  List manually triggerable jobs that are scoped to specific resources.
  """
  @spec manual_jobs() :: [job_entry()]
  def manual_jobs do
    retention = build_retention_jobs()
    filtered_last_runs = fetch_filtered_last_runs(retention)
    Enum.map(retention, &attach_filtered_last_run(&1, filtered_last_runs)) ++ armis_northbound_jobs()
  end

  defp manual_job_count do
    length(build_retention_jobs()) + length(list_armis_sources())
  end

  @doc """
  List periodic jobs implemented as self-scheduling workers.

  These workers aren't configured in `Oban.Plugins.Cron` and aren't AshOban triggers; instead
  they insert their next run from `perform/1` and expose `ensure_scheduled/0` to seed the first run.
  """
  @spec self_scheduling_jobs() :: [job_entry()]
  def self_scheduling_jobs do
    jobs = build_self_scheduling_jobs()
    worker_strs = unfiltered_worker_strs(jobs)
    last_runs = fetch_last_runs(worker_strs)
    self_state = fetch_self_scheduling_state(worker_strs)

    Enum.map(jobs, fn job ->
      job
      |> attach_last_run(last_runs)
      |> attach_self_scheduling_state(self_state)
    end)
  end

  defp build_self_scheduling_jobs do
    Enum.map(self_scheduling_workers(), fn worker ->
      %{
        id: "self:#{inspect(worker)}",
        name: worker_name(worker),
        description: worker_description(worker),
        source: :self_scheduling,
        cron: self_schedule_hint(worker),
        queue: worker_queue(worker),
        enabled: false,
        worker: worker,
        resource: nil,
        action: nil,
        last_run_at: nil,
        next_run_at: nil,
        args_filter: nil,
        integration_source_id: nil
      }
    end)
  end

  defp ash_oban_resources do
    [
      PollingSchedule,
      ServiceCheck,
      Alert,
      OnboardingPackage,
      DeviceHostnameRdnsSettings,
      SettingsBackupDestination
    ]
  end

  defp resource_triggers(resource) do
    resource
    |> safe_oban_triggers()
    |> Enum.map(&trigger_entry(resource, &1))
  end

  defp safe_oban_triggers(resource) do
    AshOban.Info.oban_triggers(resource)
  rescue
    _ -> []
  end

  defp trigger_entry(resource, trigger) do
    worker = trigger.worker_module_name || trigger.worker

    %{
      id: "ash_oban:#{resource_id(resource)}:#{trigger.name}",
      name: "#{resource_label(resource)}: #{humanize_trigger_name(trigger.name)}",
      description: resource_description(resource),
      source: :ash_oban,
      cron: trigger.scheduler_cron,
      queue: trigger.queue,
      enabled: true,
      worker: worker,
      scheduler: trigger.scheduler_module_name || trigger.scheduler,
      resource: resource,
      action: trigger.action,
      last_run_at: nil,
      next_run_at: next_run_at(trigger.scheduler_cron),
      args_filter: nil,
      integration_source_id: nil
    }
  end

  @doc """
  Get recent job runs for a worker.

  ## Options
  - `:limit` - maximum number of runs to return (default: 5)
  """
  @spec get_recent_runs(job_entry() | module(), keyword()) :: [map()]
  def get_recent_runs(worker_or_job, opts \\ [])

  def get_recent_runs(%{} = job, opts) do
    get_recent_runs(job.worker, Keyword.put_new(opts, :args_filter, Map.get(job, :args_filter)))
  end

  def get_recent_runs(worker, opts) do
    import Ecto.Query

    limit = Keyword.get(opts, :limit, 5)
    worker_str = Worker.to_string(worker)
    args_filter = Keyword.get(opts, :args_filter)

    try do
      Oban.Job
      |> where([j], j.worker == ^worker_str)
      |> maybe_filter_args(args_filter)
      |> order_by([j], desc: j.inserted_at)
      |> limit(^limit)
      |> ServiceRadar.Repo.all(prefix: oban_prefix())
    rescue
      _ -> []
    end
  end

  @doc """
  Trigger a manual run of a job.

  For cron jobs, this inserts a new job into the Oban queue.
  For AshOban jobs, this triggers the scheduled action.
  """
  @spec trigger_job(job_entry()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def trigger_job(%{source: :cron_plugin, worker: worker}) when not is_nil(worker) do
    job = worker.new(%{})
    Oban.insert(job)
  rescue
    e -> {:error, Exception.message(e)}
  end

  # AshOban workers match `%{"primary_key" => ...}`. Empty args crash
  # perform/1 with FunctionClauseError. The scheduler accepts `{}` and
  # inserts one worker job per due record.
  def trigger_job(%{source: :ash_oban} = entry) do
    case ash_oban_trigger_module(entry) do
      nil ->
        {:error, :no_worker}

      module ->
        Router.insert(module.new(%{}))
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  def trigger_job(%{source: :self_scheduling, worker: worker}) when not is_nil(worker) do
    if worker in CronScheduler.workers() do
      worker.enqueue_manual()
    else
      Router.insert(worker.new(%{}))
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  def trigger_job(%{source: :manual, worker: ArmisNorthboundRunWorker, integration_source_id: integration_source_id})
      when is_binary(integration_source_id) do
    ArmisNorthboundRunWorker.enqueue_now(integration_source_id)
  rescue
    e -> {:error, Exception.message(e)}
  end

  def trigger_job(%{source: :manual, worker: ObjectStoreRetentionWorker}) do
    ObjectStoreRetentionWorker.enqueue_manual()
  rescue
    e -> {:error, Exception.message(e)}
  end

  def trigger_job(%{source: :manual, worker: worker}) when worker == @plugin_blob_retention_worker do
    apply(worker, :enqueue_manual, [])
  rescue
    e -> {:error, Exception.message(e)}
  end

  def trigger_job(%{source: :manual, worker: worker}) when worker == @dashboard_package_retention_worker do
    apply(worker, :enqueue_manual, [])
  rescue
    e -> {:error, Exception.message(e)}
  end

  def trigger_job(_job), do: {:error, :no_worker}

  @doc false
  def ash_oban_trigger_module(%{scheduler: scheduler}) when not is_nil(scheduler), do: scheduler
  def ash_oban_trigger_module(%{worker: worker}) when not is_nil(worker), do: worker
  def ash_oban_trigger_module(_entry), do: nil

  @doc """
  Get execution statistics for a worker over a time period.

  Returns hourly buckets of job execution counts by state.

  ## Options
  - `:hours` - number of hours to look back (default: 24)
  """
  @spec get_execution_stats(job_entry() | module(), keyword()) :: [map()]
  def get_execution_stats(worker_or_job, opts \\ [])

  def get_execution_stats(%{} = job, opts) do
    get_execution_stats(
      job.worker,
      Keyword.put_new(opts, :args_filter, Map.get(job, :args_filter))
    )
  end

  def get_execution_stats(worker, opts) do
    import Ecto.Query

    hours = Keyword.get(opts, :hours, 24)
    worker_str = Worker.to_string(worker)
    args_filter = Keyword.get(opts, :args_filter)

    try do
      since = DateTime.shift(DateTime.utc_now(), hour: -hours)

      # Get attempted/executed jobs in the time range
      jobs =
        Oban.Job
        |> where([j], j.worker == ^worker_str)
        |> where([j], j.state in ["completed", "discarded", "cancelled", "retryable", "executing"])
        |> where(
          [j],
          fragment(
            "coalesce(?, ?, ?, ?, ?)",
            j.completed_at,
            j.discarded_at,
            j.cancelled_at,
            j.attempted_at,
            j.inserted_at
          ) >= ^since
        )
        |> maybe_filter_args(args_filter)
        |> select([j], %{
          state: j.state,
          inserted_at: j.inserted_at,
          attempted_at: j.attempted_at,
          completed_at: j.completed_at,
          discarded_at: j.discarded_at,
          cancelled_at: j.cancelled_at
        })
        |> ServiceRadar.Repo.all(prefix: oban_prefix())

      # Bucket by effective execution/activity hour
      jobs
      |> Enum.group_by(fn job ->
        timestamp =
          job.completed_at || job.discarded_at || job.cancelled_at || job.attempted_at ||
            job.inserted_at

        timestamp
        |> DateTime.truncate(:second)
        |> Map.put(:minute, 0)
        |> Map.put(:second, 0)
      end)
      |> Enum.map(fn {hour, jobs_in_hour} ->
        %{
          hour: hour,
          total: length(jobs_in_hour),
          completed: Enum.count(jobs_in_hour, &(&1.state == "completed")),
          failed: Enum.count(jobs_in_hour, &(&1.state in ["discarded", "cancelled"])),
          retrying: Enum.count(jobs_in_hour, &(&1.state == "retryable"))
        }
      end)
      |> Enum.sort_by(& &1.hour, DateTime)
    rescue
      _ -> []
    end
  end

  @doc """
  Get aggregated execution stats for a worker.

  ## Options
  - `:hours` - number of hours to look back (default: 24)
  """
  @spec get_aggregated_stats(job_entry() | module(), keyword()) :: map()
  def get_aggregated_stats(worker_or_job, opts \\ [])

  def get_aggregated_stats(%{} = job, opts) do
    get_aggregated_stats(
      worker_from_job(job),
      Keyword.put_new(opts, :args_filter, Map.get(job, :args_filter))
    )
  end

  def get_aggregated_stats(worker, opts) do
    import Ecto.Query

    hours = Keyword.get(opts, :hours, 24)
    worker_str = Worker.to_string(worker)
    args_filter = Keyword.get(opts, :args_filter)

    try do
      since = DateTime.shift(DateTime.utc_now(), hour: -hours)

      stats =
        Oban.Job
        |> where([j], j.worker == ^worker_str)
        |> where([j], j.state in ["completed", "discarded", "cancelled", "retryable", "executing"])
        |> where(
          [j],
          fragment(
            "coalesce(?, ?, ?, ?, ?)",
            j.completed_at,
            j.discarded_at,
            j.cancelled_at,
            j.attempted_at,
            j.inserted_at
          ) >= ^since
        )
        |> maybe_filter_args(args_filter)
        |> select([j], %{
          state: j.state,
          attempt: j.attempt,
          attempted_at: j.attempted_at,
          completed_at: j.completed_at
        })
        |> ServiceRadar.Repo.all(prefix: oban_prefix())

      total = length(stats)
      completed = Enum.count(stats, &(&1.state == "completed"))
      failed = Enum.count(stats, &(&1.state in ["discarded", "cancelled"]))
      retried = Enum.count(stats, &(&1.attempt > 1))

      # Calculate average duration for completed jobs
      durations =
        stats
        |> Enum.filter(&(&1.state == "completed" && &1.completed_at && &1.attempted_at))
        |> Enum.map(fn job ->
          DateTime.diff(job.completed_at, job.attempted_at, :millisecond)
        end)

      avg_duration = if durations == [], do: nil, else: Enum.sum(durations) / length(durations)

      %{
        total: total,
        completed: completed,
        failed: failed,
        retried: retried,
        success_rate: if(total > 0, do: completed / total * 100, else: 0),
        avg_duration_ms: avg_duration
      }
    rescue
      _ -> %{total: 0, completed: 0, failed: 0, retried: 0, success_rate: 0, avg_duration_ms: nil}
    end
  end

  # Get Oban.Plugins.Cron configuration
  defp get_cron_config do
    {source, plugins} = get_oban_plugins()

    crontab =
      Enum.find_value(plugins, fn
        {plugin, opts} when plugin in [Oban.Cron, Oban.Plugins.Cron] and is_list(opts) ->
          Keyword.get(opts, :crontab, [])

        _ ->
          nil
      end)

    cond do
      is_list(crontab) -> crontab
      source == :local -> CoreCrontab.cron_entries()
      true -> nil
    end
  end

  defp get_oban_plugins do
    case coordinator_node() do
      {:ok, node} ->
        case :rpc.call(node, Oban, :config, [Oban], 5_000) do
          %Oban.Config{plugins: plugins} when is_list(plugins) ->
            {:coordinator, plugins}

          _ ->
            local_oban_plugins()
        end

      :error ->
        local_oban_plugins()
    end
  rescue
    _ -> local_oban_plugins()
  end

  defp local_oban_plugins do
    case Application.get_env(:serviceradar_core, Oban, []) do
      oban_config when is_list(oban_config) ->
        case Keyword.get(oban_config, :plugins) do
          plugins when is_list(plugins) -> {:local, plugins}
          _ -> {:disabled, []}
        end

      _ ->
        # Some environments set `config :serviceradar_core, Oban, false` to disable Oban.
        {:disabled, []}
    end
  rescue
    _ -> {:disabled, []}
  end

  defp coordinator_node do
    case ServiceRadar.Cluster.ClusterStatus.find_coordinator() do
      nil -> :error
      node -> {:ok, node}
    end
  rescue
    _ -> :error
  end

  # Parse a crontab entry which can be {cron, worker} or {cron, worker, opts}
  defp parse_cron_entry({cron, worker}) when is_binary(cron) and is_atom(worker) do
    {cron, worker, []}
  end

  defp parse_cron_entry({cron, worker, opts}) when is_binary(cron) and is_atom(worker) do
    {cron, worker, opts}
  end

  # Modules whose last segment is just `Worker` used to render as a blank
  # name (`"Worker"` -> strip suffix -> ""). Production releases also strip
  # `@moduledoc`, so `Code.fetch_docs/1` cannot fill the description.
  @worker_copy %{
    VulnerabilityCheckWorker => %{
      name: "Vulnerability checks",
      description: "Check installed packages against the held vulnerability data and apply the results to devices."
    },
    ServiceRadar.Observability.CapacityForecasting.Worker => %{
      name: "Capacity forecasting",
      description: "Refresh long-horizon capacity forecasts from SRQL CAGGs."
    },
    ServiceRadar.Observability.SeasonalDisposition.Worker => %{
      name: "Seasonal disposition",
      description: "Dispose central-seasonal anomalies from the hour-of-week profile."
    }
  }

  defp worker_name(worker) when is_atom(worker) do
    case Map.get(@worker_copy, worker) do
      %{name: name} -> name
      _ -> humanize_worker_module(worker)
    end
  end

  defp worker_description(worker) when is_atom(worker) do
    case Map.get(@worker_copy, worker) do
      %{description: description} ->
        description

      _ ->
        case fetch_worker_doc(worker) do
          nil -> "Scheduled #{worker_name(worker)} job."
          doc -> doc
        end
    end
  end

  defp humanize_worker_module(worker) do
    parts = Module.split(worker)
    last = List.last(parts)

    label =
      if last in ["Worker", "Job"] and length(parts) > 1 do
        Enum.at(parts, -2)
      else
        String.replace(last, ~r/(Worker|Job)$/, "")
      end

    case label |> Macro.underscore() |> String.replace("_", " ") |> String.trim() do
      "" -> inspect(worker)
      name -> String.capitalize(name)
    end
  end

  defp fetch_worker_doc(worker) do
    case Code.fetch_docs(worker) do
      {:docs_v1, _, _, _, %{"en" => doc}, _, _} ->
        doc |> String.split("\n") |> List.first() |> String.trim()

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  # Humanize AshOban trigger name
  defp humanize_trigger_name(name) when is_atom(name) do
    name
    |> Atom.to_string()
    |> String.replace("_", " ")
    |> String.capitalize()
  end

  defp resource_label(resource) when is_atom(resource) do
    resource
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
    |> String.replace("_", " ")
    |> String.capitalize()
  end

  defp resource_id(resource) when is_atom(resource) do
    resource
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
  end

  defp resource_description(PollingSchedule), do: "Executes polling schedules for service checks"

  defp resource_description(ServiceCheck), do: "Executes scheduled service checks"

  defp resource_description(Alert), do: "Sends alert notifications for active alert rules"

  defp resource_description(OnboardingPackage), do: "Expires edge onboarding packages"

  defp resource_description(DeviceHostnameRdnsSettings), do: "Resolves reverse-DNS hostnames onto inventory devices"

  defp resource_description(SettingsBackupDestination),
    do: "Exports declarative ServiceRadar settings to customer object storage"

  defp resource_description(_), do: "Executes scheduled actions for Ash resources"

  defp build_retention_jobs do
    [
      %{
        id: "manual:object_store_release_retention",
        name: "Object store release retention",
        description: "Manually queue cleanup for retained agent release artifacts in ServiceRadar object storage.",
        source: :manual,
        cron: "manual",
        queue: :maintenance,
        enabled: true,
        worker: ObjectStoreRetentionWorker,
        resource: nil,
        action: nil,
        last_run_at: nil,
        next_run_at: nil,
        args_filter: %{"manual" => true},
        integration_source_id: nil
      },
      %{
        id: "manual:plugin_blob_retention",
        name: "Plugin blob retention",
        description: "Manually queue cleanup for stale or orphaned plugin package blobs.",
        source: :manual,
        cron: "manual",
        queue: :web_maintenance,
        enabled: true,
        worker: @plugin_blob_retention_worker,
        resource: nil,
        action: nil,
        last_run_at: nil,
        next_run_at: nil,
        args_filter: %{"manual" => true},
        integration_source_id: nil
      },
      %{
        id: "manual:dashboard_package_retention",
        name: "Dashboard package retention",
        description: "Manually queue cleanup of old dashboard package versions and their WASM blobs.",
        source: :manual,
        cron: "manual",
        queue: :web_maintenance,
        enabled: true,
        worker: @dashboard_package_retention_worker,
        resource: nil,
        action: nil,
        last_run_at: nil,
        next_run_at: nil,
        args_filter: %{"manual" => true},
        integration_source_id: nil
      }
    ]
  end

  defp armis_northbound_jobs do
    Enum.map(list_armis_sources(), &armis_northbound_job/1)
  end

  defp list_armis_sources do
    actor = SystemActor.system(:job_catalog)

    integration_source_module()
    |> apply(:list_by_type, [:armis, [actor: actor]])
    |> case do
      {:ok, sources} when is_list(sources) -> sources
      _ -> []
    end
  rescue
    _ -> []
  end

  defp armis_northbound_job(source) do
    %{
      id: "manual:armis_northbound:#{source.id}",
      name: "Armis northbound: #{source.name}",
      description: "Manually queue a northbound availability sync for the #{source.name} Armis source.",
      source: :manual,
      cron: "manual",
      queue: :integrations,
      enabled: true,
      worker: ArmisNorthboundRunWorker,
      resource: nil,
      action: nil,
      last_run_at: Map.get(source, :northbound_last_run_at),
      next_run_at: nil,
      args_filter: %{"integration_source_id" => source.id},
      integration_source_id: source.id
    }
  end

  defp unfiltered_worker_strs(jobs) do
    jobs
    |> Enum.flat_map(fn
      %{worker: worker} when is_atom(worker) and not is_nil(worker) -> [Worker.to_string(worker)]
      _ -> []
    end)
    |> Enum.uniq()
  end

  defp attach_last_run(%{worker: worker} = job, last_runs) when is_atom(worker) and not is_nil(worker) do
    %{job | last_run_at: Map.get(last_runs, Worker.to_string(worker))}
  end

  defp attach_last_run(job, _last_runs), do: job

  defp attach_self_scheduling_state(%{worker: worker} = job, self_state) when is_atom(worker) and not is_nil(worker) do
    worker_str = Worker.to_string(worker)

    %{
      job
      | enabled: Map.has_key?(self_state, worker_str),
        next_run_at: Map.get(self_state, worker_str)
    }
  end

  defp attach_self_scheduling_state(job, _self_state), do: job

  defp attach_filtered_last_run(%{worker: worker, args_filter: args_filter} = job, filtered_last_runs)
       when is_atom(worker) and not is_nil(worker) and is_map(args_filter) and args_filter != %{} do
    %{job | last_run_at: Map.get(filtered_last_runs, {Worker.to_string(worker), args_filter})}
  end

  defp attach_filtered_last_run(job, _filtered_last_runs), do: job

  defp fetch_last_runs([]), do: %{}

  defp fetch_last_runs(worker_strs) do
    import Ecto.Query

    unique_workers = Enum.uniq(worker_strs)

    Oban.Job
    |> where([j], j.worker in ^unique_workers)
    |> where([j], j.state == "completed")
    |> group_by([j], j.worker)
    |> select([j], {j.worker, max(j.completed_at)})
    |> ServiceRadar.Repo.all(prefix: oban_prefix())
    |> Map.new()
  rescue
    _ -> %{}
  end

  defp fetch_filtered_last_runs(jobs) do
    jobs
    |> Enum.reduce(%{}, &group_worker_by_args_filter/2)
    |> Enum.reduce(%{}, &fetch_args_filter_last_runs/2)
  end

  defp group_worker_by_args_filter(%{worker: worker, args_filter: args_filter}, acc)
       when is_atom(worker) and not is_nil(worker) and is_map(args_filter) and args_filter != %{} do
    worker_str = Worker.to_string(worker)
    Map.update(acc, args_filter, [worker_str], &[worker_str | &1])
  end

  defp group_worker_by_args_filter(_job, acc), do: acc

  defp fetch_args_filter_last_runs({args_filter, worker_strs}, acc) do
    import Ecto.Query

    unique_workers = Enum.uniq(worker_strs)

    results =
      try do
        Oban.Job
        |> where([j], j.worker in ^unique_workers)
        |> where([j], j.state == "completed")
        |> maybe_filter_args(args_filter)
        |> group_by([j], j.worker)
        |> select([j], {j.worker, max(j.completed_at)})
        |> ServiceRadar.Repo.all(prefix: oban_prefix())
      rescue
        _ -> []
      end

    Enum.reduce(results, acc, fn {worker_str, completed_at}, map ->
      Map.put(map, {worker_str, args_filter}, completed_at)
    end)
  end

  defp fetch_self_scheduling_state([]), do: %{}

  defp fetch_self_scheduling_state(worker_strs) do
    import Ecto.Query

    unique_workers = Enum.uniq(worker_strs)

    rows =
      Oban.Job
      |> where([j], j.worker in ^unique_workers)
      |> where([j], j.state in ^@active_states)
      |> group_by([j], [j.worker, j.state])
      |> select([j], {j.worker, j.state, min(j.scheduled_at)})
      |> ServiceRadar.Repo.all(prefix: oban_prefix())

    Enum.reduce(rows, %{}, fn {worker, state, min_scheduled_at}, acc ->
      next_at = if state == "scheduled", do: min_scheduled_at
      Map.update(acc, worker, next_at, fn existing -> existing || next_at end)
    end)
  rescue
    _ -> %{}
  end

  defp oban_prefix do
    case Application.get_env(:serviceradar_core, Oban) do
      config when is_list(config) -> Keyword.get(config, :prefix, "platform")
      _ -> "platform"
    end
  rescue
    _ -> "platform"
  end

  defp maybe_filter_args(query, nil), do: query
  defp maybe_filter_args(query, args_filter) when args_filter == %{}, do: query

  defp maybe_filter_args(query, args_filter) when is_map(args_filter) do
    import Ecto.Query

    Enum.reduce(args_filter, query, fn {key, value}, scoped_query ->
      key = to_string(key)
      value = to_string(value)

      where(scoped_query, [j], fragment("? ->> ? = ?", j.args, ^key, ^value))
    end)
  end

  defp worker_queue(worker) when is_atom(worker) do
    case Keyword.get(worker.__info__(:attributes), :oban_worker) do
      [{opts}] when is_list(opts) -> Keyword.get(opts, :queue, :default)
      _ -> :default
    end
  rescue
    _ -> :default
  end

  defp self_schedule_hint(worker) when is_atom(worker) do
    config = Application.get_env(:serviceradar_core, worker, [])
    seconds = Keyword.get(config, :reschedule_seconds)

    cond do
      worker in CronScheduler.workers() -> worker.schedule() || "disabled"
      is_integer(seconds) and seconds > 0 -> "every #{format_seconds(seconds)}"
      true -> "self"
    end
  rescue
    _ -> "self"
  end

  defp format_seconds(seconds) when is_integer(seconds) and seconds > 0 do
    cond do
      rem(seconds, 3600) == 0 -> "#{div(seconds, 3600)}h"
      rem(seconds, 60) == 0 -> "#{div(seconds, 60)}m"
      true -> "#{seconds}s"
    end
  end

  defp worker_from_job(%{worker: worker}), do: worker

  defp integration_source_module do
    Application.get_env(
      :serviceradar_web_ng,
      :job_catalog_integration_source_module,
      IntegrationSource
    )
  end

  defp self_scheduling_workers do
    [
      # Inventory + cleanup
      ServiceRadar.Inventory.InterfaceThresholdWorker,
      ServiceRadar.Inventory.DeviceRiskAssessmentWorker,
      VulnerabilityCheckWorker,
      ServiceRadar.Inventory.DeviceCleanupWorker,
      ServiceRadar.Edge.AgentCommandCleanupWorker,

      # Observability / netflow periodic workers
      ServiceRadar.Observability.GeoLiteMmdbDownloadWorker,
      ServiceRadar.Observability.IpinfoMmdbDownloadWorker,
      ServiceRadar.Observability.IpEnrichmentRefreshWorker,
      ServiceRadar.Observability.IpEnrichmentCleanupWorker,
      ServiceRadar.Observability.NetflowExporterCacheRefreshWorker,
      ServiceRadar.Observability.NetflowInterfaceCacheRefreshWorker,
      ServiceRadar.Observability.ThreatIntelFeedRefreshWorker,
      ServiceRadar.Observability.NetflowSecurityRefreshWorker,
      ServiceRadar.Observability.StatefulAlertCleanupWorker,

      # Sweep jobs
      ServiceRadar.SweepJobs.SweepMonitorWorker,
      ServiceRadar.SweepJobs.SweepDataCleanupWorker

      # Scheduled by web-ng itself
      | CronScheduler.workers()
    ]
  end

  defp next_run_at(cron) when is_binary(cron) do
    case Expression.parse(cron) do
      {:ok, expr} ->
        now = DateTime.utc_now()

        case Expression.next_at(expr, now) do
          %DateTime{} = next -> next
          _ -> nil
        end

      _ ->
        nil
    end
  end
end
