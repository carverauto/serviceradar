defmodule ServiceRadarWebNG.JobCatalogTest.FakeIntegrationSource do
  @moduledoc false

  def list_by_type(:armis, actor: _actor) do
    {:ok,
     [
       %{
         id: "source-1",
         name: "Primary Armis",
         northbound_last_run_at: ~U[2026-04-13 18:00:00Z]
       }
     ]}
  end
end

defmodule ServiceRadarWebNG.JobCatalogTest do
  use ExUnit.Case, async: false

  alias Oban.Plugins.Cron
  alias ServiceRadar.Integrations.ArmisNorthboundRunWorker
  alias ServiceRadar.Inventory.DeviceHostnameRdnsSettings.Scheduler
  alias ServiceRadar.Jobs.RefreshTraceSummariesWorker
  alias ServiceRadar.Jobs.SettingsBackupDestination.ExportScheduler
  alias ServiceRadar.ObjectStore.RetentionWorker, as: ObjectStoreRetentionWorker
  alias ServiceRadarWebNG.Jobs.JobCatalog

  @moduletag :db_free

  @plugin_blob_retention_worker Module.concat([
                                  "ServiceRadarWebNG",
                                  "Plugins",
                                  "BlobRetentionWorker"
                                ])

  @dashboard_package_retention_worker Module.concat([
                                        "ServiceRadarWebNG",
                                        "Dashboards",
                                        "PackageRetentionWorker"
                                      ])

  setup do
    original = Application.get_env(:serviceradar_web_ng, :job_catalog_integration_source_module)

    Application.put_env(
      :serviceradar_web_ng,
      :job_catalog_integration_source_module,
      ServiceRadarWebNG.JobCatalogTest.FakeIntegrationSource
    )

    on_exit(fn ->
      case original do
        nil ->
          Application.delete_env(:serviceradar_web_ng, :job_catalog_integration_source_module)

        value ->
          Application.put_env(:serviceradar_web_ng, :job_catalog_integration_source_module, value)
      end
    end)

    :ok
  end

  test "manual_jobs exposes source-specific Armis northbound entries" do
    job = Enum.find(JobCatalog.manual_jobs(), &(&1.id == "manual:armis_northbound:source-1"))

    assert job.id == "manual:armis_northbound:source-1"
    assert job.name == "Armis northbound: Primary Armis"
    assert job.source == :manual
    assert job.cron == "manual"
    assert job.queue == :integrations
    assert job.worker == ArmisNorthboundRunWorker
    assert job.last_run_at == ~U[2026-04-13 18:00:00Z]
    assert job.args_filter == %{"integration_source_id" => "source-1"}
    assert job.integration_source_id == "source-1"
  end

  test "manual_jobs exposes object store retention maintenance entries" do
    jobs = JobCatalog.manual_jobs()

    assert release_job = Enum.find(jobs, &(&1.id == "manual:object_store_release_retention"))
    assert release_job.name == "Object store release retention"
    assert release_job.source == :manual
    assert release_job.cron == "manual"
    assert release_job.queue == :maintenance
    assert release_job.worker == ObjectStoreRetentionWorker
    assert release_job.args_filter == %{"manual" => true}

    assert plugin_job = Enum.find(jobs, &(&1.id == "manual:plugin_blob_retention"))
    assert plugin_job.name == "Plugin blob retention"
    assert plugin_job.source == :manual
    assert plugin_job.cron == "manual"
    assert plugin_job.queue == :web_maintenance
    assert plugin_job.worker == @plugin_blob_retention_worker
    assert plugin_job.args_filter == %{"manual" => true}
  end

  test "manual_jobs exposes dashboard package retention entry" do
    jobs = JobCatalog.manual_jobs()

    assert job = Enum.find(jobs, &(&1.id == "manual:dashboard_package_retention"))
    assert job.name == "Dashboard package retention"
    assert job.source == :manual
    assert job.cron == "manual"
    assert job.queue == :web_maintenance
    assert job.worker == @dashboard_package_retention_worker
    assert job.args_filter == %{"manual" => true}
  end

  test "get_job can resolve manual Armis entries from the unified catalog" do
    assert {:ok, job} = JobCatalog.get_job("manual:armis_northbound:source-1")
    assert job.source == :manual
    assert job.integration_source_id == "source-1"
  end

  test "get_job can resolve manual retention entries from the unified catalog" do
    assert {:ok, release_job} = JobCatalog.get_job("manual:object_store_release_retention")
    assert release_job.source == :manual
    assert release_job.worker == ObjectStoreRetentionWorker

    assert {:ok, plugin_job} = JobCatalog.get_job("manual:plugin_blob_retention")
    assert plugin_job.source == :manual
    assert plugin_job.worker == @plugin_blob_retention_worker
  end

  test "ash_oban hostname rDNS catalog entry points Run at the scheduler" do
    job =
      Enum.find(
        JobCatalog.ash_oban_jobs(),
        &(&1.resource == ServiceRadar.Inventory.DeviceHostnameRdnsSettings)
      )

    assert job
    assert job.worker == ServiceRadar.Inventory.DeviceHostnameRdnsSettings.Worker
    assert job.scheduler == Scheduler

    assert JobCatalog.ash_oban_trigger_module(job) ==
             Scheduler
  end

  test "ash_oban settings backup destination catalog entry registers ExportWorker and ExportScheduler" do
    assert {:ok, job} = JobCatalog.get_job("ash_oban:settings_backup_destination:export")
    assert job.source == :ash_oban
    assert job.resource == ServiceRadar.Jobs.SettingsBackupDestination
    assert job.cron == "* * * * *"
    assert job.queue == :maintenance
    assert job.worker == ServiceRadar.Jobs.SettingsBackupDestination.ExportWorker
    assert job.scheduler == ExportScheduler
    assert job.description =~ "object storage"

    assert JobCatalog.ash_oban_trigger_module(job) ==
             ExportScheduler
  end

  test "trigger_job delegates manual Armis entries to the worker entrypoint" do
    job = Enum.find(JobCatalog.manual_jobs(), &(&1.id == "manual:armis_northbound:source-1"))

    assert {:error, reason} = JobCatalog.trigger_job(job)
    refute reason == :no_worker
  end

  test "trigger_job delegates manual retention entries to worker entrypoints" do
    jobs = JobCatalog.manual_jobs()

    release_job = Enum.find(jobs, &(&1.id == "manual:object_store_release_retention"))
    plugin_job = Enum.find(jobs, &(&1.id == "manual:plugin_blob_retention"))

    assert {:error, release_reason} = JobCatalog.trigger_job(release_job)
    assert {:error, plugin_reason} = JobCatalog.trigger_job(plugin_job)

    refute release_reason == :no_worker
    refute plugin_reason == :no_worker
  end

  test "trigger_job delegates dashboard package retention to its worker" do
    job = Enum.find(JobCatalog.manual_jobs(), &(&1.id == "manual:dashboard_package_retention"))

    assert {:error, reason} = JobCatalog.trigger_job(job)
    refute reason == :no_worker
  end

  @tag :db_free
  test "workers whose last segment is Worker get a parent-module name and copy" do
    capacity =
      JobCatalog.worker_label(ServiceRadar.Observability.CapacityForecasting.Worker)

    assert capacity.name == "Capacity forecasting"
    assert capacity.description =~ "capacity forecast"
    refute capacity.name == ""
    refute capacity.description == "No description available"

    seasonal =
      JobCatalog.worker_label(ServiceRadar.Observability.SeasonalDisposition.Worker)

    assert seasonal.name == "Seasonal disposition"
    assert seasonal.description =~ "seasonal"
    refute seasonal.name == ""
    refute seasonal.description == "No description available"
  end

  @tag :db_free
  test "workers with a descriptive last segment keep a humanized name" do
    label =
      JobCatalog.worker_label(ServiceRadar.Observability.SeasonalDisposition.EdgeBaselineProducer)

    assert label.name == "Edge baseline producer"
    assert is_binary(label.description) and label.description != ""
    refute label.description == "No description available"
  end

  @tag :db_free
  test "ServiceRadarWebNG.Jobs does not expose an uncalled ng_job_schedules catalog or scheduler" do
    assert {:module, ServiceRadarWebNG.Jobs} = Code.ensure_loaded(ServiceRadarWebNG.Jobs)
    assert ServiceRadarWebNG.Jobs.__info__(:functions) == []
    assert {:error, :nofile} = Code.ensure_loaded(ServiceRadarWebNG.Jobs.Schedule)
  end

  describe "cron_jobs/0" do
    setup do
      original_oban = Application.fetch_env(:serviceradar_core, Oban)

      on_exit(fn ->
        case original_oban do
          {:ok, value} -> Application.put_env(:serviceradar_core, Oban, value)
          :error -> Application.delete_env(:serviceradar_core, Oban)
        end
      end)

      :ok
    end

    test "resolves normalized Oban.Cron plugin tuples" do
      config =
        Oban.Config.new(
          repo: ServiceRadar.Repo,
          plugins: [
            {Cron,
             crontab: [
               {"*/2 * * * *", RefreshTraceSummariesWorker, queue: :maintenance}
             ]}
          ]
        )

      assert [{Oban.Cron, _}] = config.plugins

      Application.put_env(:serviceradar_core, Oban,
        repo: ServiceRadar.Repo,
        plugins: config.plugins
      )

      assert {:ok, job} =
               JobCatalog.get_job("cron:ServiceRadar.Jobs.RefreshTraceSummariesWorker")

      assert job.source == :cron_plugin
      assert job.worker == RefreshTraceSummariesWorker
      assert job.queue == :maintenance
      assert job.cron == "*/2 * * * *"
    end

    test "falls back to CoreCrontab when local Oban has a plugin list without Cron" do
      Application.put_env(:serviceradar_core, Oban,
        repo: ServiceRadar.Repo,
        plugins: [{Oban.Plugins.Pruner, max_age: 604_800}]
      )

      assert {:ok, job} =
               JobCatalog.get_job("cron:ServiceRadar.Jobs.RefreshTraceSummariesWorker")

      assert job.source == :cron_plugin
      assert job.worker == RefreshTraceSummariesWorker
      assert job.queue == :maintenance
      assert is_binary(job.cron)
    end

    test "returns empty list when Oban plugins are false or Oban is disabled" do
      Application.put_env(:serviceradar_core, Oban, repo: ServiceRadar.Repo, plugins: false)
      assert JobCatalog.cron_jobs() == []

      Application.put_env(:serviceradar_core, Oban, false)
      assert JobCatalog.cron_jobs() == []
    end

    test "count_all_jobs/0 matches list_all_jobs/0 across enabled and disabled cron configs" do
      config =
        Oban.Config.new(
          repo: ServiceRadar.Repo,
          plugins: [
            {Cron,
             crontab: [
               {"*/2 * * * *", RefreshTraceSummariesWorker, queue: :maintenance}
             ]}
          ]
        )

      Application.put_env(:serviceradar_core, Oban,
        repo: ServiceRadar.Repo,
        plugins: config.plugins
      )

      enabled_jobs = JobCatalog.list_all_jobs()
      assert JobCatalog.count_all_jobs() == length(enabled_jobs)
      assert Enum.any?(enabled_jobs, &(&1.id == "manual:armis_northbound:source-1"))
      assert Enum.any?(enabled_jobs, &(&1.id == "cron:ServiceRadar.Jobs.RefreshTraceSummariesWorker"))

      Application.put_env(:serviceradar_core, Oban, false)

      disabled_jobs = JobCatalog.list_all_jobs()
      assert JobCatalog.count_all_jobs() == length(disabled_jobs)
      assert JobCatalog.count_all_jobs() == length(enabled_jobs) - 1
    end
  end
end
