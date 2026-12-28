defmodule ServiceRadar.BootConfig.Core.Retention do
  @moduledoc false

  import Config

  alias ServiceRadar.BootConfig.Env
  alias ServiceRadar.Jobs.RefreshTraceSummariesWorker
  alias ServiceRadar.Jobs.RootSpanRatioWorker
  alias ServiceRadar.Jobs.SecurityEventsRetentionWorker
  alias ServiceRadar.Observability.ApiEventsRetentionWorker
  alias ServiceRadar.Observability.DataRetentionWorker
  alias ServiceRadar.Security.AuditVersionRetentionWorker

  def configure do
    observability_retention_batch_size =
      "SERVICERADAR_OBSERVABILITY_RETENTION_BATCH_SIZE" |> Env.integer(50_000) |> max(1)

    # OTel retention defaults (mutually consistent ordering):
    #   otel_traces (raw spans)        3 days
    #   otel_trace_summaries           3 days (summaries never outlive spans by
    #                                  more than the configured window)
    #   logs                           30 days
    #   otel_metrics (span samples)    30 days
    #   otel_metric_points (OTLP)      30 days
    #   ocsf_events                    14 days
    trace_summary_retention_days =
      "SERVICERADAR_TRACE_SUMMARY_RETENTION_DAYS" |> Env.integer(3) |> max(1)

    otel_traces_retention_days =
      "SERVICERADAR_OTEL_TRACES_RETENTION_DAYS" |> Env.integer(3) |> max(1)

    logs_retention_days = "SERVICERADAR_LOGS_RETENTION_DAYS" |> Env.integer(30) |> max(1)

    otel_metrics_retention_days =
      "SERVICERADAR_OTEL_METRICS_RETENTION_DAYS" |> Env.integer(30) |> max(1)

    otel_metric_points_retention_days =
      "SERVICERADAR_OTEL_METRIC_POINTS_RETENTION_DAYS" |> Env.integer(30) |> max(1)

    ocsf_events_retention_days =
      "SERVICERADAR_OCSF_EVENTS_RETENTION_DAYS" |> Env.integer(14) |> max(1)

    timeseries_metrics_retention_days =
      "SERVICERADAR_TIMESERIES_METRICS_RETENTION_DAYS" |> Env.integer(7) |> max(1)

    timeseries_metrics_compress_after_hours =
      "SERVICERADAR_TIMESERIES_METRICS_COMPRESS_AFTER_HOURS" |> Env.integer(2) |> max(1)

    timeseries_metrics_chunk_interval_hours =
      "SERVICERADAR_TIMESERIES_METRICS_CHUNK_INTERVAL_HOURS" |> Env.integer(4) |> max(1)

    # cpu/memory/disk/process_metrics_hourly and timeseries_metrics_*_hourly.
    # DataRetentionWorker floors this at 7 days, clear of their 5-day refresh window.
    hourly_rollup_retention_days =
      "SERVICERADAR_HOURLY_ROLLUP_RETENTION_DAYS" |> Env.integer(395) |> max(1)

    # Root-span-ratio ingest-health signal (RootSpanRatioWorker): warn when
    # more than `threshold` of the spans ingested in the last 15 minutes are
    # root spans, once at least `min_spans` spans are present.
    root_span_ratio_threshold =
      case Float.parse(System.get_env("SERVICERADAR_ROOT_SPAN_RATIO_THRESHOLD") || "") do
        {value, ""} when value > 0.0 and value <= 1.0 -> value
        _ -> 0.85
      end

    root_span_ratio_min_spans =
      "SERVICERADAR_ROOT_SPAN_RATIO_MIN_SPANS" |> Env.integer(1000) |> max(1)

    # Chunk intervals must be small enough that retention can actually drop
    # chunks within one policy period (1h chunks for 3-day span retention,
    # 6h chunks for 30-day logs retention).
    otel_traces_chunk_interval_hours =
      "SERVICERADAR_OTEL_TRACES_CHUNK_INTERVAL_HOURS" |> Env.integer(1) |> max(1)

    logs_chunk_interval_hours =
      "SERVICERADAR_LOGS_CHUNK_INTERVAL_HOURS" |> Env.integer(6) |> max(1)

    otel_metrics_chunk_interval_hours =
      "SERVICERADAR_OTEL_METRICS_CHUNK_INTERVAL_HOURS" |> Env.integer(24) |> max(1)

    otel_metric_points_chunk_interval_hours =
      "SERVICERADAR_OTEL_METRIC_POINTS_CHUNK_INTERVAL_HOURS" |> Env.integer(6) |> max(1)

    ocsf_events_chunk_interval_hours =
      "SERVICERADAR_OCSF_EVENTS_CHUNK_INTERVAL_HOURS" |> Env.integer(6) |> max(1)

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

    # Ansible integration retention + worker cadences. RetentionWorker
    # treats `0` as "disabled" for run_detail_days; nil / unset for
    # run_summary_days means "keep forever".
    ansible_retention_run_detail_days =
      "ANSIBLE_RETENTION_RUN_DETAIL_DAYS" |> Env.integer(90) |> max(0)

    ansible_retention_run_summary_days =
      case Env.integer("ANSIBLE_RETENTION_RUN_SUMMARY_DAYS", 0) do
        n when is_integer(n) and n > 0 -> n
        _ -> nil
      end

    config :serviceradar_core, ApiEventsRetentionWorker,
      retention_days: "API_EVENTS_RETENTION_DAYS" |> Env.integer(90) |> max(1)

    # Audit-history retention (Settings -> Audit -> History tables plus the
    # api_events / security_events event logs). Two tiers, matching
    # helm/serviceradar/values.yaml `core.auditHistoryRetention`:
    # 90 days for execution/event-tier tables, 180 days for config-audit-trail
    # version tables. Every version-table window treats `0` as "disabled",
    # matching ANSIBLE_RETENTION_RUN_DETAIL_DAYS semantics.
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
      timeseries_metrics_retention_days: timeseries_metrics_retention_days,
      timeseries_metrics_compress_after_hours: timeseries_metrics_compress_after_hours,
      timeseries_metrics_chunk_interval_hours: timeseries_metrics_chunk_interval_hours,
      hourly_rollup_retention_days: hourly_rollup_retention_days,
      otel_traces_chunk_interval_hours: otel_traces_chunk_interval_hours,
      logs_chunk_interval_hours: logs_chunk_interval_hours,
      otel_metrics_chunk_interval_hours: otel_metrics_chunk_interval_hours,
      otel_metric_points_chunk_interval_hours: otel_metric_points_chunk_interval_hours,
      ocsf_events_chunk_interval_hours: ocsf_events_chunk_interval_hours,
      raw_metrics_chunk_interval_hours: raw_metrics_chunk_interval_hours,
      capacity_forecasts_chunk_interval_hours: capacity_forecasts_chunk_interval_hours,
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

    config :serviceradar_core, RefreshTraceSummariesWorker,
      retention_days: trace_summary_retention_days,
      cleanup_batch_size: "TRACE_SUMMARIES_CLEANUP_BATCH_SIZE" |> Env.integer(5_000) |> max(1),
      cleanup_time_budget_ms:
        "TRACE_SUMMARIES_CLEANUP_TIME_BUDGET_MS" |> Env.integer(10_000) |> max(1),
      probe_timeout_ms: "TRACE_SUMMARIES_PROBE_TIMEOUT_MS" |> Env.integer(30_000) |> max(1),
      upsert_timeout_ms: "TRACE_SUMMARIES_UPSERT_TIMEOUT_MS" |> Env.integer(120_000) |> max(1),
      watermark_timeout_ms:
        "TRACE_SUMMARIES_WATERMARK_TIMEOUT_MS" |> Env.integer(30_000) |> max(1),
      cleanup_timeout_ms: "TRACE_SUMMARIES_CLEANUP_TIMEOUT_MS" |> Env.integer(60_000) |> max(1),
      remaining_estimate_timeout_ms:
        "TRACE_SUMMARIES_REMAINING_ESTIMATE_TIMEOUT_MS" |> Env.integer(30_000) |> max(1)

    config :serviceradar_core, RootSpanRatioWorker,
      threshold: root_span_ratio_threshold,
      min_spans: root_span_ratio_min_spans

    # Closes SecurityEventsRetentionWorker's config gap: its window was a
    # hardcoded Elixir default with no Helm/env override. Default stays 90,
    # so this is a no-op at deploy time unless an operator sets the var.
    config :serviceradar_core, SecurityEventsRetentionWorker,
      retention_days: "SECURITY_EVENTS_RETENTION_DAYS" |> Env.integer(90) |> max(1)

    config :serviceradar_core,
      ansible_retention_run_detail_days: ansible_retention_run_detail_days,
      ansible_retention_run_summary_days: ansible_retention_run_summary_days,
      ansible_retention_interval_seconds:
        "ANSIBLE_RETENTION_INTERVAL_SECONDS" |> Env.integer(86_400) |> max(3_600),
      awx_controller_health_interval_seconds:
        "AWX_CONTROLLER_HEALTH_INTERVAL_SECONDS" |> Env.integer(30) |> max(5),
      awx_run_watchdog_interval_seconds:
        "AWX_RUN_WATCHDOG_INTERVAL_SECONDS" |> Env.integer(60) |> max(30),
      awx_schedule_evaluator_interval_seconds:
        "AWX_SCHEDULE_EVALUATOR_INTERVAL_SECONDS" |> Env.integer(60) |> max(30),
      # No default here: GitCatalogSyncWorker picks the fallback when it first needs
      # a directory, so loading this file never requires a writable temp directory.
      ansible_catalog_base_dir: System.get_env("ANSIBLE_CATALOG_BASE_DIR")
  end
end
