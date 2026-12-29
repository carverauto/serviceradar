defmodule ServiceRadarCoreElx.ProductionJobsConfigTest do
  # Guard against config drift between serviceradar_core and this release
  # wrapper: the deployed image only evaluates THIS tree's runtime.exs, so a
  # worker scheduled solely in serviceradar_core/config/runtime.exs never runs
  # in production. Evaluates the release runtime config the way a prod boot
  # would (required env stubbed) and asserts the Oban crontab is complete.
  use ServiceRadarCoreElx.ProductionConfigCase, async: false

  alias Oban.Plugins.Cron
  alias Oban.Plugins.Lifeline
  alias Oban.Pruner
  alias ServiceRadar.Edge.AgentCommandCleanupWorker
  alias ServiceRadar.Jobs.RootSpanRatioWorker
  alias ServiceRadar.Jobs.SecurityEventsRetentionWorker
  alias ServiceRadar.Jobs.SettingsBackupDestination.ExportScheduler
  alias ServiceRadar.Jobs.TimeLimit
  alias ServiceRadar.Observability.ApiEventsRetentionWorker
  alias ServiceRadar.Observability.CapacityForecasting.Worker
  alias ServiceRadar.Observability.StatefulAlertEngine.RecoveryWorker
  alias ServiceRadar.Security.AuditVersionRetentionWorker

  @core_base_config Path.expand("../../../serviceradar_core/config/config.exs", __DIR__)
  @core_dev_config Path.expand("../../../serviceradar_core/config/dev.exs", __DIR__)
  @core_runtime_config Path.expand("../../../serviceradar_core/config/runtime.exs", __DIR__)

  @required_production_workers [
    ServiceRadar.CompositeChecks.TickWorker,
    ServiceRadar.Edge.EdgeLedgerRetentionWorker,
    ServiceRadar.Edge.RemoteAccessRecordingReaperWorker,
    ServiceRadar.Edge.RemoteAccessSessionReaperWorker,
    ServiceRadar.Edge.RemoteAccessVersionRetentionWorker,
    ServiceRadar.Inventory.ExposureReconciliationWorker,
    ServiceRadar.Jobs.AlertsRetentionWorker,
    ServiceRadar.Jobs.PruneStaleAgentsWorker,
    RootSpanRatioWorker,
    SecurityEventsRetentionWorker,
    ApiEventsRetentionWorker,
    AuditVersionRetentionWorker,
    ServiceRadar.Jobs.RefreshLogsSeverityStatsWorker,
    ExportScheduler,
    ServiceRadar.EventWriter.LifecycleAdmissionDrainWorker,
    ServiceRadar.Observability.AnomalyAddonConfigProjector,
    ServiceRadar.Observability.AnomalyAlertLivenessWorker,
    ServiceRadar.Observability.AnomalyEpisodeStaleCloseWorker,
    ServiceRadar.Observability.AnomalyIngestSilenceWorker,
    Worker,
    ServiceRadar.Observability.DataRetentionWorker,
    ServiceRadar.Observability.PluginResultAttemptPruneWorker,
    ServiceRadar.Observability.ResolveStaleAnomaliesWorker,
    RecoveryWorker,
    ServiceRadar.Observability.SeasonalBaselineFreshnessWorker,
    ServiceRadar.Observability.SeasonalDisposition.EdgeBaselineProducer,
    ServiceRadar.Observability.SeasonalDisposition.Worker,
    ServiceRadar.SweepJobs.LeasePassWorker
  ]
  test "prod Oban crontab schedules every required production worker" do
    oban_config = read_prod_config()[:serviceradar_core][Oban]
    assert Keyword.keyword?(oban_config)

    crontab =
      oban_config
      |> Keyword.fetch!(:plugins)
      |> Enum.find_value([], fn
        {Cron, opts} -> Keyword.get(opts, :crontab, [])
        _other -> nil
      end)

    scheduled = Enum.map(crontab, &elem(&1, 1))

    for worker <- @required_production_workers do
      assert worker in scheduled, "missing production cron entry for #{inspect(worker)}"
    end
  end

  test "every worker with a cron entry in either config appears in the effective crontab of the core_elx release" do
    core_base_workers =
      @core_base_config
      |> Config.Reader.read!(env: :prod)
      |> oban_crontab()
      |> Enum.map(&elem(&1, 1))

    core_runtime_workers =
      @core_runtime_config
      |> Config.Reader.read!(env: :prod)
      |> oban_crontab()
      |> Enum.map(&elem(&1, 1))

    core_elx_crontab = oban_crontab(read_prod_config())
    core_elx_workers = Enum.map(core_elx_crontab, &elem(&1, 1))

    expected_workers = Enum.uniq(core_base_workers ++ core_runtime_workers ++ core_elx_workers)
    missing = expected_workers -- core_elx_workers

    assert missing == [],
           "workers scheduled in serviceradar_core config are missing from serviceradar_core_elx crontab: #{inspect(missing)}"
  end

  test "alert recovery is scheduled on its own queue, off maintenance" do
    oban = read_prod_config()[:serviceradar_core][Oban]
    queues = Keyword.fetch!(oban, :queues)

    assert queues[:alert_recovery] == 1
    assert is_integer(queues[:maintenance]) and queues[:maintenance] > 0

    entry =
      oban
      |> Keyword.fetch!(:plugins)
      |> Enum.find_value(fn
        {Cron, opts} ->
          Enum.find(Keyword.get(opts, :crontab, []), fn
            {_expr, RecoveryWorker, _opts} -> true
            _other -> false
          end)

        _other ->
          nil
      end)

    assert {"* * * * *", RecoveryWorker, cron_opts} = entry
    assert cron_opts[:queue] == :alert_recovery
  end

  test "agent command retention is reachable from the environment" do
    block = AgentCommandCleanupWorker
    assert read_prod_config()[:serviceradar_core][block][:retention_days] == 2

    with_env("AGENT_COMMAND_RETENTION_DAYS", "9")

    assert read_prod_config()[:serviceradar_core][block][:retention_days] == 9
  end

  # The chart sets these env vars on the core pod. Only this release's
  # runtime.exs is evaluated there.
  @audit_history_cron [
    {"23 3 * * *", SecurityEventsRetentionWorker, [queue: :maintenance]},
    {"51 3 * * *", ApiEventsRetentionWorker, [queue: :maintenance]},
    {"53 3 * * *", AuditVersionRetentionWorker, [queue: :maintenance]}
  ]

  @audit_version_defaults [
    ansible_playbook_run_days: 90,
    northbound_action_invocation_days: 90,
    northbound_action_event_handler_days: 90,
    network_credential_secret_days: 180,
    network_credential_rule_days: 180,
    proxmox_console_session_days: 180,
    ansible_controller_days: 180,
    ansible_playbook_days: 180,
    ansible_playbook_schedule_days: 180,
    ansible_playbook_repository_days: 180,
    northbound_action_provider_days: 180,
    northbound_action_descriptor_days: 180,
    visibility_profile_days: 180,
    auth_lockout_days: 180,
    authored_dashboard_days: 180,
    dashboard_report_schedule_days: 180,
    sweep_group_days: 180
  ]

  @audit_retention_env [
    "API_EVENTS_RETENTION_DAYS",
    "SECURITY_EVENTS_RETENTION_DAYS",
    "AUDIT_VERSION_RETENTION_BATCH_SIZE",
    "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_RUN_DAYS",
    "AUDIT_RETENTION_NORTHBOUND_ACTION_INVOCATION_DAYS",
    "AUDIT_RETENTION_NORTHBOUND_ACTION_EVENT_HANDLER_DAYS",
    "AUDIT_RETENTION_NETWORK_CREDENTIAL_SECRET_DAYS",
    "AUDIT_RETENTION_NETWORK_CREDENTIAL_RULE_DAYS",
    "AUDIT_RETENTION_PROXMOX_CONSOLE_SESSION_DAYS",
    "AUDIT_RETENTION_ANSIBLE_CONTROLLER_DAYS",
    "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_DAYS",
    "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_SCHEDULE_DAYS",
    "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_REPOSITORY_DAYS",
    "AUDIT_RETENTION_NORTHBOUND_ACTION_PROVIDER_DAYS",
    "AUDIT_RETENTION_NORTHBOUND_ACTION_DESCRIPTOR_DAYS",
    "AUDIT_RETENTION_VISIBILITY_PROFILE_DAYS",
    "AUDIT_RETENTION_AUTH_LOCKOUT_DAYS",
    "AUDIT_RETENTION_AUTHORED_DASHBOARD_DAYS",
    "AUDIT_RETENTION_DASHBOARD_REPORT_SCHEDULE_DAYS",
    "AUDIT_RETENTION_SWEEP_GROUP_DAYS"
  ]

  test "audit history retention is scheduled and reads its windows from the environment" do
    Enum.each(@audit_retention_env, &with_env(&1, nil))

    crontab = oban_crontab(read_prod_config())

    for entry <- @audit_history_cron do
      assert entry in crontab
      assert Enum.count(crontab, &(elem(&1, 1) == elem(entry, 1))) == 1
    end

    release = read_prod_config()[:serviceradar_core]
    assert release[ApiEventsRetentionWorker][:retention_days] == 90
    assert release[SecurityEventsRetentionWorker][:retention_days] == 90

    version = release[AuditVersionRetentionWorker]
    assert version[:batch_size] == 10_000

    for {key, days} <- @audit_version_defaults do
      assert version[key] == days
    end

    with_env("API_EVENTS_RETENTION_DAYS", "0")
    with_env("SECURITY_EVENTS_RETENTION_DAYS", "0")
    with_env("AUDIT_RETENTION_AUTH_LOCKOUT_DAYS", "0")
    with_env("AUDIT_RETENTION_ANSIBLE_PLAYBOOK_RUN_DAYS", "0")
    with_env("AUDIT_VERSION_RETENTION_BATCH_SIZE", "25")

    release = read_prod_config()[:serviceradar_core]
    assert release[ApiEventsRetentionWorker][:retention_days] == 1
    assert release[SecurityEventsRetentionWorker][:retention_days] == 1

    version = release[AuditVersionRetentionWorker]
    assert version[:auth_lockout_days] == 0
    assert version[:ansible_playbook_run_days] == 0
    assert version[:batch_size] == 25
    assert version[:sweep_group_days] == 180
  end

  defp oban_crontab(config) do
    config[:serviceradar_core][Oban]
    |> Keyword.fetch!(:plugins)
    |> Enum.find_value([], fn
      {Cron, opts} -> Keyword.get(opts, :crontab, [])
      _other -> nil
    end)
  end

  test "prod Oban configures the dedicated nvr_archive queue with env override" do
    with_env("OBAN_QUEUE_NVR_ARCHIVE", nil)
    queues = read_prod_config()[:serviceradar_core][Oban][:queues]
    assert queues[:nvr_archive] == 2

    with_env("OBAN_QUEUE_NVR_ARCHIVE", "4")
    queues_override = read_prod_config()[:serviceradar_core][Oban][:queues]
    assert queues_override[:nvr_archive] == 4
  end

  # It goes by age alone: below the longest time limit it would start a second run of
  # a job that still runs.
  test "prod Oban rescues by age only what no time limit allows, whatever is configured" do
    with_env("OBAN_LIFELINE_RESCUE_AFTER_MS", "60000")
    plugins = read_prod_config()[:serviceradar_core][Oban][:plugins]

    assert {Lifeline, opts} = List.keyfind(plugins, Lifeline, 0)
    assert opts[:rescue_after] > TimeLimit.longest()
  end

  test "prod Oban crontab schedules the NVR member jobs on maintenance" do
    crontab = oban_crontab(read_prod_config())
    assert {"* * * * *", ServiceRadarCoreElx.CameraRecording.LocalRetentionJob, [queue: :maintenance]} in crontab
    assert {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.NVRReconcileJob, [queue: :maintenance]} in crontab
  end

  test "prod Oban crontab schedules object retention, the archive space warnings and the recount" do
    crontab = oban_crontab(read_prod_config())

    for {schedule, worker, queue} <- [
          {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.ArchiveRetentionJob, :nvr_archive},
          {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.ArchiveCapacityAlertsJob, :maintenance},
          {"27 2 * * *", ServiceRadarCoreElx.CameraRecording.ArchiveTotalsRecountJob, :maintenance}
        ] do
      assert {schedule, worker, [queue: queue]} in crontab
    end
  end

  test "prod Oban crontab deduplicates SettingsBackupDestination.ExportScheduler when AshOban is enabled" do
    prev_domains = Application.get_env(:serviceradar_core, :ash_domains)
    Application.put_env(:serviceradar_core, :ash_domains, [ServiceRadar.Jobs])

    on_exit(fn ->
      case prev_domains do
        nil -> Application.delete_env(:serviceradar_core, :ash_domains)
        domains -> Application.put_env(:serviceradar_core, :ash_domains, domains)
      end
    end)

    worker = ExportScheduler

    for scheduler_enabled <- ["false", "true"] do
      with_env("SERVICERADAR_ASH_OBAN_SCHEDULER_ENABLED", scheduler_enabled)

      crontab = oban_crontab(read_prod_config())
      matches = Enum.filter(crontab, &(elem(&1, 1) == worker))

      assert [{"* * * * *", ^worker, opts}] = matches
      assert Keyword.get(opts, :queue) == :maintenance
      assert Keyword.get(opts, :priority) == 0

      job = worker.new(%{}, opts)
      assert job.valid?
      assert Ecto.Changeset.get_field(job, :priority) == 0
      assert Ecto.Changeset.get_field(job, :queue) == "maintenance"
    end
  end

  test "both core and core_elx runtime configs parse hub certificate-authorization and leaf listener flags" do
    for {auth_env, leaf_env, expected_auth, expected_leaf} <- [
          {nil, nil, false, false},
          {"false", "false", false, false},
          {"1", "yes", false, false},
          {"true", "false", true, false},
          {"false", "true", false, true},
          {"true", "true", true, true}
        ] do
      with_env("SERVICERADAR_NATS_CERTIFICATE_AUTHORIZATION_ENABLED", auth_env)
      with_env("SERVICERADAR_NATS_LEAF_LISTENER_ENABLED", leaf_env)

      for path <- [@core_runtime_config, @runtime_config] do
        serviceradar_cfg = Config.Reader.read!(path, env: :prod)[:serviceradar]

        assert serviceradar_cfg[:nats_certificate_authorization_enabled] == expected_auth,
               "expected nats_certificate_authorization_enabled=#{expected_auth} in #{path} for #{inspect(auth_env)}"

        assert serviceradar_cfg[:nats_leaf_listener_enabled] == expected_leaf,
               "expected nats_leaf_listener_enabled=#{expected_leaf} in #{path} for #{inspect(leaf_env)}"
      end
    end
  end

  test "core and core_elx Oban configs retain finished jobs for 7 days via Pruner" do
    configs = [
      {@runtime_config, :prod},
      {@core_base_config, :prod},
      {@core_base_config, :dev},
      {@core_dev_config, :dev},
      {@core_runtime_config, :prod}
    ]

    for {path, env} <- configs do
      oban_opts = Config.Reader.read!(path, env: env)[:serviceradar_core][Oban]
      conf = Oban.Config.new(oban_opts)

      assert {Pruner, pruner_opts} = List.keyfind(conf.plugins, Pruner, 0),
             "expected Oban.Pruner in #{path} (env: #{env})"

      assert pruner_opts[:max_age] == 604_800,
             "expected Oban.Pruner max_age == 604_800 in #{path} (env: #{env}), got: #{inspect(pruner_opts)}"
    end
  end
end
