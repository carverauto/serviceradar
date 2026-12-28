defmodule ServiceRadar.BootConfig.Release.Jobs do
  @moduledoc false

  import Config

  alias Oban.Plugins.Cron
  alias ServiceRadar.BootConfig.Env
  alias ServiceRadar.Jobs.AlertsRetentionWorker
  alias ServiceRadar.Jobs.RefreshTraceSummariesWorker
  alias ServiceRadar.Jobs.SecurityEventsRetentionWorker
  alias ServiceRadar.Notifications.ContinuationWorker, as: NotificationContinuationWorker
  alias ServiceRadar.Notifications.DeliveryRetentionWorker, as: NotificationRetentionWorker
  alias ServiceRadar.Notifications.DispatchSchedule
  alias ServiceRadar.Notifications.PluginTarget, as: NotificationPluginTarget
  alias ServiceRadar.Notifications.ReceiptWorker, as: NotificationReceiptWorker
  alias ServiceRadar.Notifications.SilenceExpiryWorker, as: NotificationSilenceExpiryWorker
  alias ServiceRadar.Observability.ApiEventsRetentionWorker
  alias ServiceRadar.Observability.CapacityForecasting.Worker, as: CapacityForecastingWorker
  alias ServiceRadar.Observability.DataRetentionWorker
  alias ServiceRadar.Observability.ProductionSchedule
  alias ServiceRadar.Observability.SeasonalDisposition.Worker, as: SeasonalDispositionWorker
  alias ServiceRadar.OutboundMail.RuntimeConfig
  alias ServiceRadar.Security.AuditVersionRetentionWorker

  def configure do
    oban_enabled = System.get_env("SERVICERADAR_CORE_OBAN_ENABLED", "true") in ~w(true 1 yes)
    oban_node = System.get_env("OBAN_NODE")

    oban_notifier =
      case "OBAN_NOTIFIER" |> System.get_env("postgres") |> String.downcase() do
        value when value in ["pg", "process_group", "process-groups"] -> Oban.Notifiers.PG
        _ -> Oban.Notifiers.Postgres
      end

    alerts_retention_days = Env.integer("ALERT_RETENTION_DAYS", 3)
    alerts_retention_batch_size = Env.integer("ALERT_RETENTION_BATCH_SIZE", 10_000)
    alerts_retention_max_batches = Env.integer("ALERT_RETENTION_MAX_BATCHES", 100)

    observability_retention_batch_size =
      "SERVICERADAR_OBSERVABILITY_RETENTION_BATCH_SIZE" |> Env.integer(50_000) |> max(1)

    trace_summary_retention_days =
      "SERVICERADAR_TRACE_SUMMARY_RETENTION_DAYS" |> Env.integer(3) |> max(1)

    otel_traces_retention_days =
      "SERVICERADAR_OTEL_TRACES_RETENTION_DAYS" |> Env.integer(3) |> max(1)

    logs_retention_days = "SERVICERADAR_LOGS_RETENTION_DAYS" |> Env.integer(30) |> max(1)

    otel_traces_chunk_interval_hours =
      "SERVICERADAR_OTEL_TRACES_CHUNK_INTERVAL_HOURS" |> Env.integer(6) |> max(1)

    logs_chunk_interval_hours =
      "SERVICERADAR_LOGS_CHUNK_INTERVAL_HOURS" |> Env.integer(24) |> max(1)

    otel_metrics_retention_days =
      "SERVICERADAR_OTEL_METRICS_RETENTION_DAYS" |> Env.integer(30) |> max(1)

    otel_metric_points_retention_days =
      "SERVICERADAR_OTEL_METRIC_POINTS_RETENTION_DAYS" |> Env.integer(30) |> max(1)

    ocsf_events_retention_days =
      "SERVICERADAR_OCSF_EVENTS_RETENTION_DAYS" |> Env.integer(14) |> max(1)

    raw_metrics_retention_days =
      "SERVICERADAR_RAW_METRICS_RETENTION_DAYS" |> Env.integer(7) |> max(1)

    capacity_forecasts_retention_days =
      "SERVICERADAR_CAPACITY_FORECASTS_RETENTION_DAYS" |> Env.integer(395) |> max(1)

    adhoc_scan_results_retention_days =
      "SERVICERADAR_ADHOC_SCAN_RESULTS_RETENTION_DAYS" |> Env.integer(30) |> max(1)

    service_status_retention_days =
      "SERVICERADAR_SERVICE_STATUS_RETENTION_DAYS" |> Env.integer(14) |> max(1)

    endpoint_inventory_history_retention_days =
      "SERVICERADAR_ENDPOINT_INVENTORY_HISTORY_RETENTION_DAYS" |> Env.integer(395) |> max(1)

    spans_red_retention_days =
      "SERVICERADAR_SPANS_RED_RETENTION_DAYS" |> Env.integer(90) |> max(1)

    otel_metrics_hourly_stats_retention_days =
      "SERVICERADAR_OTEL_METRICS_HOURLY_STATS_RETENTION_DAYS" |> Env.integer(90) |> max(1)

    # Unset or invalid stays nil, and the worker applies the 14-day migration
    # default.
    traces_stats_retention_days =
      case System.get_env("SERVICERADAR_TRACES_STATS_RETENTION_DAYS") do
        value when value in [nil, ""] ->
          nil

        value ->
          case Integer.parse(value) do
            {int, ""} when int > 0 -> int
            _ -> nil
          end
      end

    otel_metrics_chunk_interval_hours =
      "SERVICERADAR_OTEL_METRICS_CHUNK_INTERVAL_HOURS" |> Env.integer(24) |> max(1)

    otel_metric_points_chunk_interval_hours =
      "SERVICERADAR_OTEL_METRIC_POINTS_CHUNK_INTERVAL_HOURS" |> Env.integer(6) |> max(1)

    ocsf_events_chunk_interval_hours =
      "SERVICERADAR_OCSF_EVENTS_CHUNK_INTERVAL_HOURS" |> Env.integer(6) |> max(1)

    raw_metrics_chunk_interval_hours =
      "SERVICERADAR_RAW_METRICS_CHUNK_INTERVAL_HOURS" |> Env.integer(24) |> max(1)

    capacity_forecasts_chunk_interval_hours =
      "SERVICERADAR_CAPACITY_FORECASTS_CHUNK_INTERVAL_HOURS" |> Env.integer(24) |> max(1)

    # Missing, blank, or non-positive means no ceiling. The worker then keeps
    # each dataset's own window. A positive value caps raw CNPG telemetry.
    cnpg_telemetry_default_days =
      case System.get_env("SERVICERADAR_CNPG_TELEMETRY_DEFAULT_DAYS") do
        value when value in [nil, ""] ->
          nil

        value ->
          case Integer.parse(value) do
            {int, ""} when int > 0 -> int
            _ -> nil
          end
      end

    # Enable AshOban scheduler - core-elx is the only service that should run schedulers
    ash_oban_scheduler_enabled =
      System.get_env("SERVICERADAR_ASH_OBAN_SCHEDULER_ENABLED", "true") in ~w(true 1 yes)

    capacity_forecasting_enabled =
      "SERVICERADAR_CAPACITY_FORECASTING_ENABLED"
      |> System.get_env("true")
      |> String.downcase()
      |> Kernel.in(["1", "true", "yes", "on"])

    capacity_forecasting_horizon_seconds =
      "SERVICERADAR_CAPACITY_FORECASTING_HORIZON_SECONDS"
      |> System.get_env("7776000")
      |> String.to_integer()

    capacity_forecasting_warning_horizon_seconds =
      "SERVICERADAR_CAPACITY_FORECASTING_WARNING_HORIZON_SECONDS"
      |> System.get_env(Integer.to_string(capacity_forecasting_horizon_seconds))
      |> String.to_integer()

    capacity_forecasting_emit_verdicts =
      "SERVICERADAR_CAPACITY_FORECASTING_EMIT_VERDICTS"
      |> System.get_env("true")
      |> String.downcase()
      |> Kernel.in(["1", "true", "yes", "on"])

    # Mirrors serviceradar_core's runtime.exs.
    # Lifeline rescues by age alone. It is the last resort, for jobs whose server has
    # no heartbeat (ServiceRadar.Jobs.OrphanRescue), and must never take a live job
    # away, so it waits longer than any job may run.
    oban_lifeline_rescue_after_ms =
      "OBAN_LIFELINE_RESCUE_AFTER_MS"
      |> System.get_env("0")
      |> String.to_integer()
      |> max(ServiceRadar.Jobs.TimeLimit.rescue_after())

    # How long a stopping node waits for executing jobs before killing them. A job
    # killed here starts over on another node (ServiceRadar.Jobs.ServerHeartbeat),
    # so this is what keeps a routine rollout from throwing work away. The chart renders it from
    # core.obanShutdownGracePeriodSeconds and keeps the pod's
    # terminationGracePeriodSeconds above it. Mirrors serviceradar_core's
    # runtime.exs.
    oban_shutdown_grace_period_ms =
      "OBAN_SHUTDOWN_GRACE_PERIOD_MS"
      |> System.get_env(Integer.to_string(to_timeout(minute: 1)))
      |> String.to_integer()

    oban_config = [
      engine: Oban.Engines.Basic,
      repo: ServiceRadar.Repo,
      prefix: "platform",
      notifier: oban_notifier,
      shutdown_grace_period: oban_shutdown_grace_period_ms,
      queues: [
        default: String.to_integer(System.get_env("OBAN_QUEUE_DEFAULT") || "10"),
        exposure_preparation: 1,
        exposure_publication: 1,
        exposure_reconciliation: 1,
        maintenance: String.to_integer(System.get_env("OBAN_QUEUE_MAINTENANCE") || "2"),
        # StatefulAlertEngine.RecoveryWorker's queue. Kept in step with
        # serviceradar_core's runtime.exs; without it the recovery scan never runs here.
        alert_recovery: String.to_integer(System.get_env("OBAN_QUEUE_ALERT_RECOVERY") || "1"),
        topology_world: 1,
        # Mapper graph projection (TopologyProjectionWorker). Kept in step with
        # serviceradar_core's runtime.exs.
        topology_projection:
          String.to_integer(System.get_env("OBAN_QUEUE_TOPOLOGY_PROJECTION") || "2"),
        alerts: String.to_integer(System.get_env("OBAN_QUEUE_ALERTS") || "5"),
        monitoring: String.to_integer(System.get_env("OBAN_QUEUE_MONITORING") || "5"),
        declarative_checks:
          String.to_integer(System.get_env("OBAN_QUEUE_DECLARATIVE_CHECKS") || "5"),
        service_checks: String.to_integer(System.get_env("OBAN_QUEUE_SERVICE_CHECKS") || "10"),
        notifications: String.to_integer(System.get_env("OBAN_QUEUE_NOTIFICATIONS") || "5"),
        onboarding: String.to_integer(System.get_env("OBAN_QUEUE_ONBOARDING") || "3"),
        events: String.to_integer(System.get_env("OBAN_QUEUE_EVENTS") || "10"),
        sweeps: String.to_integer(System.get_env("OBAN_QUEUE_SWEEPS") || "20"),
        edge: String.to_integer(System.get_env("OBAN_QUEUE_EDGE") || "10"),
        integrations: String.to_integer(System.get_env("OBAN_QUEUE_INTEGRATIONS") || "5"),
        nats_accounts: String.to_integer(System.get_env("OBAN_QUEUE_NATS_ACCOUNTS") || "3"),
        # Ansible automation queues: catalog sync (AWX job templates + git
        # playbook repositories), run pulse/health/watchdog, and retention. The
        # workers declared these queues but no release configured them, so every
        # ansible job sat `available` forever and runs never advanced.
        ansible_catalog: String.to_integer(System.get_env("OBAN_QUEUE_ANSIBLE_CATALOG") || "4"),
        ansible_pulse: String.to_integer(System.get_env("OBAN_QUEUE_ANSIBLE_PULSE") || "4"),
        ansible_retention:
          String.to_integer(System.get_env("OBAN_QUEUE_ANSIBLE_RETENTION") || "1"),
        # NVR block archive uploads (ArchiveBlockJob). Bounded concurrency keeps
        # core-to-NVR archive traffic aligned with the NVR's single archive slot per member.
        nvr_archive: String.to_integer(System.get_env("OBAN_QUEUE_NVR_ARCHIVE") || "2")
      ],
      plugins: [
        {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
        # An orphaned `executing` row blocks every insert of a worker that is unique
        # over it, so one must never stay for good.
        {Oban.Plugins.Lifeline, rescue_after: oban_lifeline_rescue_after_ms},
        {Cron, crontab: []}
      ],
      peer: Oban.Peers.Database
    ]

    oban_config =
      if oban_node do
        Keyword.put(oban_config, :node, oban_node)
      else
        oban_config
      end

    oban_config =
      if ash_oban_scheduler_enabled do
        domains = Application.get_env(:serviceradar_core, :ash_domains, [])
        AshOban.config(domains, oban_config)
      else
        oban_config
      end

    extra_cron_entries =
      ServiceRadar.Jobs.CoreCrontab.cron_entries() ++
        [
          {"* * * * *", ServiceRadarCoreElx.CameraRecording.LocalRetentionJob,
           queue: :maintenance},
          {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.NVRReconcileJob,
           queue: :maintenance},
          {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.ArchiveRetentionJob,
           queue: :nvr_archive},
          {"*/5 * * * *", ServiceRadarCoreElx.CameraRecording.ArchiveCapacityAlertsJob,
           queue: :maintenance},
          {"27 2 * * *", ServiceRadarCoreElx.CameraRecording.ArchiveTotalsRecountJob,
           queue: :maintenance}
        ]

    add_cron_entries = fn config, entries ->
      extra_workers = MapSet.new(entries, &elem(&1, 1))

      plugins =
        config
        |> Keyword.get(:plugins, [])
        |> Enum.map(fn
          {Cron, opts} ->
            crontab =
              opts
              |> Keyword.get(:crontab, [])
              |> Enum.reject(&MapSet.member?(extra_workers, elem(&1, 1)))

            {Cron, Keyword.put(opts, :crontab, crontab ++ entries)}

          other ->
            other
        end)

      Keyword.put(config, :plugins, plugins)
    end

    oban_config = add_cron_entries.(oban_config, extra_cron_entries)

    # The mailer is derived from the environment by
    # `ServiceRadar.OutboundMail.RuntimeConfig`, the same module
    # `serviceradar_core`'s own runtime configuration uses, so one set of
    # variables cannot resolve to two different adapters. `SERVICERADAR_LOCAL_MAILER`
    # still selects the in-memory development mailbox; `SERVICERADAR_MAILER_ADAPTER`
    # and `SMTP_RELAY_*` are what a deployment that actually sends mail sets.
    mailer_env = System.get_env()
    local_mailer = RuntimeConfig.local?(mailer_env)

    config :serviceradar_core, AlertsRetentionWorker,
      retention_days: alerts_retention_days,
      batch_size: alerts_retention_batch_size,
      max_batches: alerts_retention_max_batches

    config :serviceradar_core, ApiEventsRetentionWorker,
      retention_days: "API_EVENTS_RETENTION_DAYS" |> Env.integer(90) |> max(1)

    # Audit-history retention (Settings -> Audit -> History tables). Two tiers:
    # 90 days for execution-tier version tables, 180 days for config-audit-trail
    # version tables. Every version-table window treats 0 as disabled.
    config :serviceradar_core, AuditVersionRetentionWorker,
      batch_size: "AUDIT_VERSION_RETENTION_BATCH_SIZE" |> Env.integer(10_000) |> max(1),
      ansible_playbook_run_days:
        "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_RUN_DAYS" |> Env.integer(90) |> max(0),
      northbound_action_invocation_days:
        "AUDIT_RETENTION_NORTHBOUND_ACTION_INVOCATION_DAYS" |> Env.integer(90) |> max(0),
      northbound_action_event_handler_days:
        "AUDIT_RETENTION_NORTHBOUND_ACTION_EVENT_HANDLER_DAYS" |> Env.integer(90) |> max(0),
      network_credential_secret_days:
        "AUDIT_RETENTION_NETWORK_CREDENTIAL_SECRET_DAYS" |> Env.integer(180) |> max(0),
      network_credential_rule_days:
        "AUDIT_RETENTION_NETWORK_CREDENTIAL_RULE_DAYS" |> Env.integer(180) |> max(0),
      proxmox_console_session_days:
        "AUDIT_RETENTION_PROXMOX_CONSOLE_SESSION_DAYS" |> Env.integer(180) |> max(0),
      ansible_controller_days:
        "AUDIT_RETENTION_ANSIBLE_CONTROLLER_DAYS" |> Env.integer(180) |> max(0),
      ansible_playbook_days:
        "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_DAYS" |> Env.integer(180) |> max(0),
      ansible_playbook_schedule_days:
        "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_SCHEDULE_DAYS" |> Env.integer(180) |> max(0),
      ansible_playbook_repository_days:
        "AUDIT_RETENTION_ANSIBLE_PLAYBOOK_REPOSITORY_DAYS" |> Env.integer(180) |> max(0),
      northbound_action_provider_days:
        "AUDIT_RETENTION_NORTHBOUND_ACTION_PROVIDER_DAYS" |> Env.integer(180) |> max(0),
      northbound_action_descriptor_days:
        "AUDIT_RETENTION_NORTHBOUND_ACTION_DESCRIPTOR_DAYS" |> Env.integer(180) |> max(0),
      visibility_profile_days:
        "AUDIT_RETENTION_VISIBILITY_PROFILE_DAYS" |> Env.integer(180) |> max(0),
      auth_lockout_days: "AUDIT_RETENTION_AUTH_LOCKOUT_DAYS" |> Env.integer(180) |> max(0),
      authored_dashboard_days:
        "AUDIT_RETENTION_AUTHORED_DASHBOARD_DAYS" |> Env.integer(180) |> max(0),
      dashboard_report_schedule_days:
        "AUDIT_RETENTION_DASHBOARD_REPORT_SCHEDULE_DAYS" |> Env.integer(180) |> max(0),
      sweep_group_days: "AUDIT_RETENTION_SWEEP_GROUP_DAYS" |> Env.integer(180) |> max(0)

    config :serviceradar_core, CapacityForecastingWorker,
      enabled: capacity_forecasting_enabled,
      horizon_seconds: capacity_forecasting_horizon_seconds,
      warning_horizon_seconds: capacity_forecasting_warning_horizon_seconds,
      emit_verdicts?: capacity_forecasting_emit_verdicts,
      min_points: "SERVICERADAR_CAPACITY_FORECASTING_MIN_POINTS" |> Env.integer(24) |> max(1),
      seasonal_period:
        "SERVICERADAR_CAPACITY_FORECASTING_SEASONAL_PERIOD" |> Env.integer(24) |> max(1),
      # Comma-separated source names; the worker validates against the known
      # source list at run time. A non-empty Settings value overrides this.
      default_source_opt_ins: ProductionSchedule.capacity_source_opt_ins()

    config :serviceradar_core, DataRetentionWorker,
      batch_size: observability_retention_batch_size,
      trace_summary_retention_days: trace_summary_retention_days,
      otel_traces_retention_days: otel_traces_retention_days,
      logs_retention_days: logs_retention_days,
      otel_metrics_retention_days: otel_metrics_retention_days,
      otel_metric_points_retention_days: otel_metric_points_retention_days,
      ocsf_events_retention_days: ocsf_events_retention_days,
      raw_metrics_retention_days: raw_metrics_retention_days,
      capacity_forecasts_retention_days: capacity_forecasts_retention_days,
      adhoc_scan_results_retention_days: adhoc_scan_results_retention_days,
      service_status_retention_days: service_status_retention_days,
      endpoint_inventory_history_retention_days: endpoint_inventory_history_retention_days,
      spans_red_retention_days: spans_red_retention_days,
      traces_stats_retention_days: traces_stats_retention_days,
      otel_metrics_hourly_stats_retention_days: otel_metrics_hourly_stats_retention_days,
      cnpg_telemetry_default_days: cnpg_telemetry_default_days,
      otel_traces_chunk_interval_hours: otel_traces_chunk_interval_hours,
      logs_chunk_interval_hours: logs_chunk_interval_hours,
      otel_metrics_chunk_interval_hours: otel_metrics_chunk_interval_hours,
      otel_metric_points_chunk_interval_hours: otel_metric_points_chunk_interval_hours,
      ocsf_events_chunk_interval_hours: ocsf_events_chunk_interval_hours,
      raw_metrics_chunk_interval_hours: raw_metrics_chunk_interval_hours,
      capacity_forecasts_chunk_interval_hours: capacity_forecasts_chunk_interval_hours,
      timeseries_metrics_retention_days:
        "SERVICERADAR_TIMESERIES_METRICS_RETENTION_DAYS" |> Env.integer(7) |> max(1),
      timeseries_metrics_compress_after_hours:
        "SERVICERADAR_TIMESERIES_METRICS_COMPRESS_AFTER_HOURS" |> Env.integer(2) |> max(1),
      timeseries_metrics_chunk_interval_hours:
        "SERVICERADAR_TIMESERIES_METRICS_CHUNK_INTERVAL_HOURS" |> Env.integer(4) |> max(1),
      # DataRetentionWorker floors this at 7 days, clear of the rollups' 5-day refresh window.
      hourly_rollup_retention_days:
        "SERVICERADAR_HOURLY_ROLLUP_RETENTION_DAYS" |> Env.integer(395) |> max(1),
      sweep_host_result_retention_days:
        "SERVICERADAR_SWEEP_HOST_RESULT_RETENTION_DAYS" |> Env.integer(7) |> max(1),
      sweep_execution_retention_days:
        "SERVICERADAR_SWEEP_EXECUTION_RETENTION_DAYS" |> Env.integer(30) |> max(1),
      trivy_retention_days: "SERVICERADAR_TRIVY_RETENTION_DAYS" |> Env.integer(30) |> max(1),
      endpoint_inventory_retention_days:
        "SERVICERADAR_ENDPOINT_INVENTORY_RETENTION_DAYS" |> Env.integer(30) |> max(1),
      dataset_snapshot_retention_days:
        "SERVICERADAR_DATASET_SNAPSHOT_RETENTION_DAYS" |> Env.integer(2) |> max(1),
      dataset_snapshot_keep_last:
        "SERVICERADAR_DATASET_SNAPSHOT_KEEP_LAST" |> Env.integer(1) |> max(0),
      topology_link_retention_days:
        "SERVICERADAR_TOPOLOGY_LINK_RETENTION_DAYS" |> Env.integer(30) |> max(1)

    # Notification continuation, silence expiry, and delivery retention. Kept in
    # step with serviceradar_core's own runtime.exs through
    # ServiceRadar.Notifications.DispatchSchedule -- this one is what the release
    # actually loads.
    config :serviceradar_core,
           NotificationContinuationWorker,
           DispatchSchedule.continuation_worker_config()

    # The platform-resident serviceradar-agent that runs :control_plane wasm
    # notification plugins (design D3, tasks 3.3.1). There is deliberately no
    # default: guessing an agent id would dispatch notifications to whichever
    # agent happened to match, so an unset value fails the delivery with
    # `platform_agent_unconfigured` instead.
    config :serviceradar_core,
           NotificationPluginTarget,
           platform_agent_uid: System.get_env("SERVICERADAR_NOTIFICATION_PLATFORM_AGENT_ID"),
           platform_agent_partition_id:
             System.get_env("SERVICERADAR_NOTIFICATION_PLATFORM_AGENT_PARTITION")

    config :serviceradar_core,
           NotificationReceiptWorker,
           DispatchSchedule.receipt_worker_config()

    config :serviceradar_core,
           NotificationRetentionWorker,
           DispatchSchedule.delivery_retention_worker_config()

    config :serviceradar_core,
           NotificationSilenceExpiryWorker,
           DispatchSchedule.silence_expiry_worker_config()

    config :serviceradar_core, Oban, if(oban_enabled, do: oban_config, else: false)

    config :serviceradar_core, RefreshTraceSummariesWorker,
      retention_days: trace_summary_retention_days

    config :serviceradar_core,
           SeasonalDispositionWorker,
           ProductionSchedule.seasonal_disposition_worker_config()

    # Closes SecurityEventsRetentionWorker's config gap: its window was a
    # hardcoded Elixir default with no Helm/env override. Default stays 90,
    # so this is a no-op at deploy time unless an operator sets the var.
    # Event windows clamp at 1 day; 0 is not a disable. Kept in step with
    # serviceradar_core's runtime.exs -- this file is what the release loads.
    config :serviceradar_core, SecurityEventsRetentionWorker,
      retention_days: "SECURITY_EVENTS_RETENTION_DAYS" |> Env.integer(90) |> max(1)

    # Milliseconds between ingestion lane metric frames (one timeseries_metrics row per
    # lane metric per core node each frame).
    config :serviceradar_core, ServiceRadar.Ingestion.RuntimeMetrics,
      interval_ms:
        "SERVICERADAR_INGESTION_METRICS_INTERVAL_MS" |> Env.integer(30_000) |> max(1_000)

    config :serviceradar_core, :oban_enabled, oban_enabled

    ServiceRadar.BootConfig.ObjectStoreRetention.configure()

    config :serviceradar_core, :start_ash_oban_scheduler, ash_oban_scheduler_enabled

    config :serviceradar_core,
      dgraph_url: System.get_env("DGRAPH_URL"),
      dgraph_host: System.get_env("DGRAPH_HOST"),
      dgraph_port: Env.integer("DGRAPH_PORT", 9080),
      dgraph_tls_mode: System.get_env("DGRAPH_TLS_MODE", "disable")

    # Operator-set stale thresholds for the scheduled anomaly workers; the
    # worker modules' own defaults apply when unset.
    for {key, value} <- ProductionSchedule.app_env() do
      config :serviceradar_core, key, value
    end

    config :serviceradar_core,
           ServiceRadar.Mailer,
           RuntimeConfig.mailer_config(mailer_env)

    if local_mailer do
      config :swoosh, local: true
    else
      # Left as prod.exs set it (`Swoosh.ApiClient.Req`) rather than forced to
      # `false`: an API adapter with no HTTP client raises on every send, and
      # this branch is now reached by a deployment that configured a real one.
      config :swoosh, local: false
    end
  end
end
