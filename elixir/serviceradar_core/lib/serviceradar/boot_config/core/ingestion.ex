defmodule ServiceRadar.BootConfig.Core.Ingestion do
  @moduledoc false

  import Config

  alias ServiceRadar.BootConfig.Env

  def configure(cluster_enabled, cloak_key) do
    topology_v2_contract_consumption_enabled =
      "SERVICERADAR_TOPOLOGY_V2_CONSUMPTION_ENABLED"
      |> System.get_env("true")
      |> String.downcase()
      |> Kernel.in(["1", "true", "yes", "on"])

    # Automated MTR defaults on (issue #4542).
    #
    # This sits inside the `config_env() == :prod` block above, so the default is
    # a release default only. The dev/test base is config/config.exs, which
    # deliberately keeps all four flags false so the test suite does not start the
    # baseline/trigger/consensus workers. Set MTR_AUTOMATION_ENABLED=false to turn
    # the automation off; the three specific flags fall back to this value.
    mtr_automation_enabled = Env.boolean("MTR_AUTOMATION_ENABLED", true)
    mtr_retention_days = "MTR_RETENTION_DAYS" |> Env.integer(30) |> max(1) |> min(395)

    sweep_srql_page_limit =
      "SWEEP_SRQL_PAGE_LIMIT"
      |> System.get_env()
      |> case do
        nil -> nil
        "" -> nil
        value -> Env.parse_integer(value)
      end

    sync_ingestor_batch_concurrency =
      "SYNC_INGESTOR_BATCH_CONCURRENCY"
      |> System.get_env()
      |> case do
        nil -> nil
        "" -> nil
        value -> Env.parse_integer(value)
      end

    sync_ingestor_coalesce_ms =
      "SYNC_INGESTOR_COALESCE_MS"
      |> System.get_env()
      |> case do
        nil -> nil
        "" -> nil
        value -> Env.parse_integer(value)
      end

    sync_ingestor_max_inflight =
      "SYNC_INGESTOR_MAX_INFLIGHT"
      |> System.get_env()
      |> case do
        nil -> nil
        "" -> nil
        value -> Env.parse_integer(value)
      end

    sync_ingestor_queue_max_chunks =
      "SYNC_INGESTOR_QUEUE_MAX_CHUNKS"
      |> System.get_env()
      |> case do
        nil -> nil
        "" -> nil
        value -> Env.parse_integer(value)
      end

    sync_ingestor_worker_timeout_ms =
      case Env.parse_integer(System.get_env("SYNC_INGESTOR_WORKER_TIMEOUT_MS") || "") do
        ms when is_integer(ms) and ms > 0 -> ms
        _ -> nil
      end

    plugin_storage_defaults = Application.get_env(:serviceradar_core, :plugin_storage, [])

    plugin_storage_overrides =
      []
      |> then(fn acc ->
        case System.get_env("PLUGIN_STORAGE_PUBLIC_URL") do
          nil -> acc
          "" -> acc
          value -> Keyword.put(acc, :public_url, value)
        end
      end)
      |> then(fn acc ->
        case Env.secret("PLUGIN_STORAGE_SIGNING_SECRET", "PLUGIN_STORAGE_SIGNING_SECRET_FILE") do
          nil -> acc
          "" -> acc
          value -> Keyword.put(acc, :signing_secret, value)
        end
      end)
      |> then(fn acc ->
        case System.get_env("PLUGIN_STORAGE_DOWNLOAD_TTL_SECONDS") do
          nil ->
            acc

          "" ->
            acc

          value ->
            case Integer.parse(value) do
              {parsed, ""} -> Keyword.put(acc, :download_ttl_seconds, parsed)
              _ -> acc
            end
        end
      end)

    # Agent-command history retention. The cleanup worker prunes terminal-state
    # rows (completed/failed/expired/canceled/offline) older than the window using
    # a batched, set-based DELETE. Default window is 2 days (short-term audit /
    # troubleshooting table); the sweep self-reschedules hourly by default.
    config :serviceradar_core, ServiceRadar.Edge.AgentCommandCleanupWorker,
      retention_days: "AGENT_COMMAND_RETENTION_DAYS" |> Env.integer(2) |> max(1),
      reschedule_seconds:
        "AGENT_COMMAND_CLEANUP_INTERVAL_SECONDS" |> Env.integer(3_600) |> max(60)

    # Milliseconds between ingestion lane metric frames (one timeseries_metrics row per
    # lane metric per core node each frame).
    config :serviceradar_core, ServiceRadar.Ingestion.RuntimeMetrics,
      interval_ms:
        "SERVICERADAR_INGESTION_METRICS_INTERVAL_MS" |> Env.integer(30_000) |> max(1_000)

    # Heartbeat for the canonical-topology rebuild change-detection skip: when the
    # observed graph is structurally unchanged, still rebuild at most once per this
    # window so property-only edge changes are bounded to one heartbeat of staleness.
    # Lower it in prod (faster discovery) to tighten that bound; the default kills the
    # per-report churn for a mostly-static demo topology.
    config :serviceradar_core, ServiceRadar.NetworkDiscovery.TopologyGraph,
      canonical_rebuild_heartbeat_ms:
        Env.integer("SERVICERADAR_TOPOLOGY_CANONICAL_REBUILD_HEARTBEAT_MS", 3_600_000),
      # Starvation guard (fj #4378): a rebuild whose canonical edge count after
      # the upsert is at or below this floor while mapper evidence exists is
      # treated as starved (stale prune skipped, starvation signal raised).
      # 0 = only an empty canonical graph triggers via the count term; the
      # evidence-freshness term catches the first fatal run regardless.
      canonical_rebuild_min_upsert_floor:
        "SERVICERADAR_TOPOLOGY_CANONICAL_REBUILD_MIN_UPSERT_FLOOR"
        |> Env.integer(0)
        |> max(0),
      # Mass-deletion guardrail: refuse a single stale-prune pass that would
      # delete more than this percentage of the canonical edges (default 50%).
      canonical_prune_max_fraction:
        "SERVICERADAR_TOPOLOGY_CANONICAL_PRUNE_MAX_PERCENT"
        |> Env.integer(50)
        |> max(1)
        |> min(100)
        |> Kernel./(100),
      # Operator override for the guardrail: set to force a legitimate large
      # prune (e.g. after a deliberate topology cutover), then unset.
      canonical_prune_guard_override:
        Env.boolean("SERVICERADAR_TOPOLOGY_CANONICAL_PRUNE_GUARD_OVERRIDE", false)

    # Change-detection skip-guard for workload-identity snapshot upserts (fj #33).
    # persist_snapshot/1 runs once per agent status; on a stable cluster the
    # container->identity content rarely changes, so the guard fingerprints that
    # content and skips the redundant workload_identity_current upsert when it is
    # unchanged, refreshing observed_at at most once per heartbeat. Set
    # SERVICERADAR_WORKLOAD_IDENTITY_SKIP_GUARD=0 to always write (disable). The
    # table is not retention-pruned, so the heartbeat only bounds observed_at
    # staleness (default 30 min).
    config :serviceradar_core, ServiceRadar.WorkloadIdentity,
      skip_guard_enabled: System.get_env("SERVICERADAR_WORKLOAD_IDENTITY_SKIP_GUARD", "1") != "0",
      skip_guard_heartbeat_ms:
        Env.integer("SERVICERADAR_WORKLOAD_IDENTITY_SKIP_GUARD_HEARTBEAT_MS", 1_800_000)

    config :serviceradar_core,
      cluster_enabled: cluster_enabled

    config :serviceradar_core,
      device_enrichment_rules_dir:
        System.get_env(
          "DEVICE_ENRICHMENT_RULES_DIR",
          "/var/lib/serviceradar/rules/device-enrichment"
        )

    config :serviceradar_core,
      env: :prod,
      cloak_key: cloak_key

    config :serviceradar_core,
      mapper_topology_edge_stale_minutes:
        Env.integer("SERVICERADAR_MAPPER_TOPOLOGY_EDGE_STALE_MINUTES", 180)

    config :serviceradar_core,
      mtr_automation_enabled: mtr_automation_enabled,
      mtr_retention_days: mtr_retention_days,
      mtr_automation_baseline_enabled:
        Env.boolean("MTR_AUTOMATION_BASELINE_ENABLED", mtr_automation_enabled),
      mtr_automation_trigger_enabled:
        Env.boolean("MTR_AUTOMATION_TRIGGER_ENABLED", mtr_automation_enabled),
      mtr_automation_consensus_enabled:
        Env.boolean("MTR_AUTOMATION_CONSENSUS_ENABLED", mtr_automation_enabled)

    # Prefix-tag flow enrichment (LPM trie). Defaults match config.exs; operators
    # enable enrichment only after migration 20260718010000 is applied everywhere.
    config :serviceradar_core,
      prefix_tag_enrichment_enabled:
        Env.boolean("SERVICERADAR_PREFIX_TAG_ENRICHMENT_ENABLED", false),
      prefix_tag_provider_trie_enabled:
        Env.boolean("SERVICERADAR_PREFIX_TAG_PROVIDER_TRIE_ENABLED", true),
      threat_intel_engine_match_enabled:
        Env.boolean("SERVICERADAR_THREAT_INTEL_ENGINE_MATCH_ENABLED", true),
      geo_tag_derivation_enabled: Env.boolean("SERVICERADAR_GEO_TAG_DERIVATION_ENABLED", false),
      prefix_tags_loader_enabled: Env.boolean("SERVICERADAR_PREFIX_TAGS_LOADER_ENABLED", true)

    config :serviceradar_core,
      run_startup_migrations:
        System.get_env("SERVICERADAR_CORE_RUN_MIGRATIONS", "false") in ~w(true 1 yes)

    # Status handler for agent-gateway push results (core-elx only)
    config :serviceradar_core,
      status_handler_enabled: System.get_env("STATUS_HANDLER_ENABLED", "true") in ~w(true 1 yes)

    config :serviceradar_core,
      sweep_srql_page_limit: sweep_srql_page_limit || 500

    config :serviceradar_core,
      sync_ingestor_async: System.get_env("SYNC_INGESTOR_ASYNC", "true") in ~w(true 1 yes)

    config :serviceradar_core,
      sync_ingestor_batch_concurrency: sync_ingestor_batch_concurrency || 2

    config :serviceradar_core,
      sync_ingestor_coalesce_ms: sync_ingestor_coalesce_ms || 250

    config :serviceradar_core,
      sync_ingestor_max_inflight: sync_ingestor_max_inflight || 2

    config :serviceradar_core,
      sync_ingestor_queue_max_chunks: sync_ingestor_queue_max_chunks || 10

    config :serviceradar_core,
      sync_ingestor_worker_timeout_ms: sync_ingestor_worker_timeout_ms || 120_000

    # Endpoint attachment identity promotion (fix-topology-evidence-pipeline-
    # resilience, task 3.1/3.3): when enabled, FDB/UniFi-client topology
    # neighbors mint provisional MAC-keyed `sr:` devices instead of being
    # suppressed, so switch<->host attachment edges can render. Default off for
    # one release; enable on demo first and watch device_identifiers growth and
    # inventory counts.
    config :serviceradar_core,
      topology_endpoint_identity_promotion_enabled:
        Env.boolean("SERVICERADAR_TOPOLOGY_ENDPOINT_IDENTITY_PROMOTION", false)

    config :serviceradar_core,
      topology_v2_contract_consumption_enabled: topology_v2_contract_consumption_enabled

    if plugin_storage_overrides != [] do
      config :serviceradar_core,
             :plugin_storage,
             Keyword.merge(plugin_storage_defaults, plugin_storage_overrides)
    end
  end
end
