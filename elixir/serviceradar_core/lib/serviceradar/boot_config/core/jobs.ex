defmodule ServiceRadar.BootConfig.Core.Jobs do
  @moduledoc false

  import Config

  alias ServiceRadar.Notifications.ContinuationWorker, as: NotificationContinuationWorker
  alias ServiceRadar.Notifications.DeliveryRetentionWorker, as: NotificationRetentionWorker
  alias ServiceRadar.Notifications.DispatchSchedule
  alias ServiceRadar.Notifications.PluginTarget, as: NotificationPluginTarget
  alias ServiceRadar.Notifications.ReceiptWorker, as: NotificationReceiptWorker
  alias ServiceRadar.Notifications.SilenceExpiryWorker, as: NotificationSilenceExpiryWorker
  alias ServiceRadar.Observability.CapacityForecasting.Worker, as: CapacityForecastingWorker
  alias ServiceRadar.Observability.ProductionSchedule
  alias ServiceRadar.Observability.SeasonalDisposition.Worker, as: SeasonalDispositionWorker

  def configure do
    oban_notifier =
      case "OBAN_NOTIFIER" |> System.get_env("postgres") |> String.downcase() do
        value when value in ["pg", "process_group", "process-groups"] -> Oban.Notifiers.PG
        _ -> Oban.Notifiers.Postgres
      end

    # Oban configuration
    capacity_forecasting_enabled =
      "SERVICERADAR_CAPACITY_FORECASTING_ENABLED"
      |> System.get_env("true")
      |> String.downcase()
      |> Kernel.in(["1", "true", "yes", "on"])

    capacity_forecasting_horizon_seconds =
      String.to_integer(
        System.get_env("SERVICERADAR_CAPACITY_FORECASTING_HORIZON_SECONDS") || "7776000"
      )

    capacity_forecasting_warning_horizon_seconds =
      String.to_integer(
        System.get_env("SERVICERADAR_CAPACITY_FORECASTING_WARNING_HORIZON_SECONDS") ||
          Integer.to_string(capacity_forecasting_horizon_seconds)
      )

    capacity_forecasting_emit_verdicts =
      "SERVICERADAR_CAPACITY_FORECASTING_EMIT_VERDICTS"
      |> System.get_env("true")
      |> String.downcase()
      |> Kernel.in(["1", "true", "yes", "on"])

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
    # so this is what keeps a routine rollout from throwing work away. The pod's
    # terminationGracePeriodSeconds must exceed it (the chart sets both); keep in
    # step with serviceradar_core_elx's runtime.exs.
    oban_shutdown_grace_period_ms =
      "OBAN_SHUTDOWN_GRACE_PERIOD_MS"
      |> System.get_env(Integer.to_string(to_timeout(minute: 1)))
      |> String.to_integer()

    config :serviceradar_core, CapacityForecastingWorker,
      enabled: capacity_forecasting_enabled,
      horizon_seconds: capacity_forecasting_horizon_seconds,
      warning_horizon_seconds: capacity_forecasting_warning_horizon_seconds,
      emit_verdicts?: capacity_forecasting_emit_verdicts,
      min_points:
        String.to_integer(System.get_env("SERVICERADAR_CAPACITY_FORECASTING_MIN_POINTS") || "24"),
      seasonal_period:
        String.to_integer(
          System.get_env("SERVICERADAR_CAPACITY_FORECASTING_SEASONAL_PERIOD") || "24"
        ),
      # Comma-separated source names; the worker validates against the known
      # source list at run time. A non-empty Settings value overrides this.
      default_source_opt_ins: ProductionSchedule.capacity_source_opt_ins()

    # Notification continuation, silence expiry, and delivery retention. Built by
    # ServiceRadar.Notifications.DispatchSchedule so this tree and
    # serviceradar_core_elx's runtime.exs cannot drift; unset env leaves each
    # worker's own defaults authoritative.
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

    config :serviceradar_core, Oban,
      engine: Oban.Engines.Basic,
      repo: ServiceRadar.Repo,
      prefix: System.get_env("OBAN_SCHEMA", "platform"),
      notifier: oban_notifier,
      shutdown_grace_period: oban_shutdown_grace_period_ms,
      queues: [
        default: String.to_integer(System.get_env("OBAN_QUEUE_DEFAULT") || "10"),
        exposure_preparation: 1,
        exposure_publication: 1,
        exposure_reconciliation: 1,
        maintenance: String.to_integer(System.get_env("OBAN_QUEUE_MAINTENANCE") || "2"),
        alert_recovery: String.to_integer(System.get_env("OBAN_QUEUE_ALERT_RECOVERY") || "1"),
        # Each world builder owns a complete native graph. Keep one per core.
        topology_world: 1,
        # Mapper graph projection (TopologyProjectionWorker): bounded so a slow
        # graph backend backs up jobs, not the result-ingestion lane.
        topology_projection:
          String.to_integer(System.get_env("OBAN_QUEUE_TOPOLOGY_PROJECTION") || "2"),
        monitoring: String.to_integer(System.get_env("OBAN_QUEUE_MONITORING") || "5"),
        declarative_checks:
          String.to_integer(System.get_env("OBAN_QUEUE_DECLARATIVE_CHECKS") || "5"),
        alerts: String.to_integer(System.get_env("OBAN_QUEUE_ALERTS") || "5"),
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
        # workers declared these queues but they were never configured here, so
        # every ansible job (including git repository syncs) sat `available`
        # forever and catalog/pulse/retention never executed.
        ansible_catalog: String.to_integer(System.get_env("OBAN_QUEUE_ANSIBLE_CATALOG") || "4"),
        ansible_pulse: String.to_integer(System.get_env("OBAN_QUEUE_ANSIBLE_PULSE") || "4"),
        ansible_retention:
          String.to_integer(System.get_env("OBAN_QUEUE_ANSIBLE_RETENTION") || "1")
      ],
      plugins: [
        {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
        {Oban.Plugins.Lifeline, rescue_after: oban_lifeline_rescue_after_ms},
        {Oban.Plugins.Cron, crontab: ServiceRadar.Jobs.CoreCrontab.cron_entries()}
      ],
      peer: Oban.Peers.Database

    config :serviceradar_core,
           SeasonalDispositionWorker,
           ProductionSchedule.seasonal_disposition_worker_config()

    # Operator-set stale thresholds for the scheduled anomaly workers; the
    # worker modules' own defaults apply when unset.
    for {key, value} <- ProductionSchedule.app_env() do
      config :serviceradar_core, key, value
    end

    ServiceRadar.BootConfig.ObjectStoreRetention.configure()
  end
end
