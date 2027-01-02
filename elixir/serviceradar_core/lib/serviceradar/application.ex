defmodule ServiceRadar.Application do
  @moduledoc """
  ServiceRadar Core Application.

  Starts the core supervision tree including:
  - Database connection pool (Repo)
  - Oban job processor
  - Cluster supervisor (libcluster + Horde)
  - ProcessRegistry (singleton Horde registry + DynamicSupervisor)

  ## Instance Isolation

  Each instance runs its own ERTS cluster with isolated resources.
  Isolation is handled by infrastructure (separate deployments, databases,
  NATS credentials).

  ProcessRegistry provides a singleton Horde registry for cross-node
  process discovery within a single instance.

  This application can run standalone or as a dependency of
  serviceradar_web or serviceradar_agent_gateway.

  ## Configuration

  - `:repo_enabled` - Whether to start the database connection pool (default: true)
    - core-elx: true (central coordinator with DB access)
    - web-ng: true (web frontend with DB access)
    - agent-gateway: false (edge component, no direct DB access)
  - `:oban_enabled` - Whether to start Oban job processor (default: true)
  - `:cluster_enabled` - Whether ERTS distribution is enabled (default: false)
  - `:cluster_coordinator` - Whether to run ClusterSupervisor/ClusterHealth (default: same as cluster_enabled)
    - core-elx: true (it's the coordinator)
    - web-ng, agent-gateway: false (they join cluster but don't coordinate)
  - `:registries_enabled` - Whether to start ProcessRegistry (default: true)
  - `:start_ash_oban_scheduler` - Whether to start AshOban schedulers (default: false)
    - Only core-elx should set this to true
  - `:status_handler_enabled` - Whether to start StatusHandler for agent push results (default: false)
    - core-elx: true (handles agent-gateway status updates)
    - web-ng: false (doesn't process agent updates)

  ## DB Access Boundaries

  Only core-elx and web-ng have direct database access. Edge components (gateways, agents)
  communicate with the database via:
  1. Horde registries for process discovery (synced via ERTS)
  2. gRPC calls to core-elx for data operations
  3. NATS JetStream for event streaming

  This ensures edge components remain stateless and can be deployed in untrusted networks.
  """
  use Application

  alias ServiceRadar.Application.Children

  require Logger

  @impl true
  def start(_type, _args) do
    {:ok, recovery_gate} = ServiceRadarRecordingControl.RecoveryGate.load(System.get_env(), nil)
    Application.put_env(:serviceradar_core, :nvr_recovery_gate, recovery_gate)
    ServiceRadar.TelemetryWriter.Settings.init_cache()

    ensure_started(:telemetry)
    ensure_started(:ash_state_machine)
    ensure_started(:ssl)
    ensure_started(:req)

    children =
      [
        ServiceRadar.Security.PeerCertificatePolicySupervisor.child(),
        # Encryption vault for AshCloak (must start before repo for encrypted field access)
        Children.vault_child(),

        # Database (can be disabled for standalone tests)
        Children.repo_child(),
        Children.control_repo_child(),
        Children.starrocks_schema_migrator_child(),
        # Before the pool, so the sessions it opens can report a failed pin.
        Children.starrocks_workload_pinner_child(),
        Children.starrocks_mysql_child(),
        Children.starrocks_rollup_freshness_cache_child(),
        ServiceRadar.Analytics.StarRocks.LoadSupervisor,

        # Supervise asynchronous config dependency notifications so shutdown and
        # database ownership boundaries can drain them deterministically.
        Children.dependency_dispatcher_task_supervisor_child(),
        Children.reload_task_supervisor_child(),

        # Sweep lease refreshes outlive the gateway call that starts them.
        ServiceRadar.SweepJobs.LeaseRefresh.task_supervisor_child(),

        # Startup migrations (core-elx only, after repo)
        Children.startup_migrations_child(),

        # PubSub for cluster events (always needed)
        {Phoenix.PubSub, name: ServiceRadar.PubSub},

        # Which core-elx node hosts each camera relay (:pg scope on every node)
        ServiceRadar.Camera.RelayHosts,

        # Which core-elx nodes host a local CUE evaluator Port worker pool (:pg scope)
        ServiceRadar.NetworkConfig.CueEvalHosts,
        Children.cue_eval_pool_child(),

        # Which node hosts the coordinator's sync ingestion queue (:pg scope on
        # every node). Any Core replica can enqueue work.
        ServiceRadar.Inventory.SyncIngestorQueue.Directory,

        # WebRTC ICE credential mint rate limiter (bounded ETS sliding window)
        ServiceRadar.WebRTC.IceCredentials.MintLimiter,

        # RBAC permission cache (shared ETS, must start after PubSub)
        ServiceRadar.Identity.RBAC.Cache,

        # Runtime feature toggle cache (shared ETS + PubSub + :nodeup refresh)
        ServiceRadar.Security.RuntimeFeatureSettingsRuntime,

        # Passive visibility rollup cache (shared ETS, lock-free reads)
        ServiceRadar.Inventory.PassiveVisibility.Cache,
        Children.passive_change_detector_task_supervisor_child(),

        # Applies stored warehouse retention; subscribes to setting changes, so
        # it starts after PubSub.
        Children.starrocks_retention_child(),

        # Minimal HTTP client for background jobs (GeoLite downloads, optional ipinfo refresh)
        Children.finch_child(),

        # Local registry for process lookups (gateways, agents)
        {Registry, keys: :unique, name: ServiceRadar.LocalRegistry},

        # Runtime publications for agent-gateway-served auxiliary artifacts
        ServiceRadar.Edge.AgentArtifacts,

        # Owns the Store source-name ETS registry. Start it before Oban so due
        # materializer jobs cannot race the supervised owner during boot.
        Children.prefix_tags_registry_child(),

        # Oban job processor (can be disabled for standalone tests)
        Children.oban_children(),
        Children.oban_failure_event_reporter_child(),

        # AshOban schedulers for Ash resource triggers
        Children.ash_oban_scheduler_children(),

        # NOTE: grpc 1.0 starts the GRPC.Client.Supervisor DynamicSupervisor
        # automatically via GRPC.Client.Application (mod: in grpc's mix.exs), so
        # no manual client-supervisor child is required here anymore.
        Children.datasvc_client_child(),

        # NATS JetStream connection supervisor (fault-tolerant with auto-reconnect)
        Children.nats_connection_child(),
        Children.managed_certificate_nats_child(),
        Children.gnmi_credential_redeem_responder_child(),
        ServiceRadar.EventWriter.AnomalyEpisodeGuardTables.child(),
        ServiceRadar.TelemetryWriter.Supervisor.child(),

        # Evaluation workers run on every core, so each node needs its own
        # bounded JetStream metric accumulator rather than a coordinator ETS.
        Children.ingestion_metrics_child(),

        # Builds the vulnerability fleet index of this node once the node has
        # started, and keeps it current (web-ng pages and core read it).
        Children.vulnerability_fleet_keeper_child(),

        # Confirms the durable alert-evaluation schema once, so admission and
        # peer readiness answers do not query the catalog per batch.
        Children.alert_schema_capability_child(),

        # Owns the short-lived cache of a passing alert-evaluation peer check,
        # which admission runs once per ingest batch.
        Children.alert_peer_readiness_child(),

        # Long-lived ETS owners for Horizon upstream resolution and egress rollout gate caches.
        ServiceRadar.Integrations.HorizonUpstream,
        ServiceRadar.NetworkDiscovery.TopologyGraph.EgressRolloutGate,

        # Event batcher for high-frequency NATS events
        Children.event_batcher_child(),

        # Task supervisor for sync ingestion work

        # Sync ingestion queue/coalescer

        # Holds partial discovery snapshots and the per-scope supersession
        # watermarks. Bounded three ways (TTL, set count, part count); a
        # producer cannot grow it.
        ServiceRadar.Inventory.Discovery.Buffer,

        # Bounded endpoint inventory ingestion admission queue
        Children.endpoint_inventory_ingestor_task_supervisor_child(),
        Children.endpoint_inventory_ingestor_queue_child(),

        # Out-of-band, report-only anomaly disposition reporter. AnalyticsSignals
        # casts persisted class-2004 anomaly findings here; it drives
        # AnomalyDisposition.report_finding/2 (telemetry only) OFF the alert hot path.
        Children.anomaly_disposition_reporter_child(),

        # Short-TTL ETS cache for event-writer device correlation (one DB
        # lookup per device instead of per event under load)
        Children.device_correlation_cache_child(),

        # Per-node prefix-tag LPM trie loader (core-elx + web-ng when repo is on;
        # agent-gateway excluded via repo_enabled? false). Hosting-provider LPM
        # uses the `provider` trie (ProviderSource) — no cross-batch ETS cache.
        Children.prefix_tags_loader_child(),
        Children.snmp_mib_catalog_loader_child(),
        # Installs the docs bundles shipped in the image (core-elx only); a temporary
        # task, so a failed load never blocks startup.
        Children.docs_bundle_loader_child(),

        # Camera control sessions opened on this node.
        Children.camera_ptz_session_child(),

        # Horde registries (always started for registration support)
        Children.registry_children(),

        # Cluster-aware rate limiter (per-node ETS + Horde-discovered
        # peer broadcast). Must start after ProcessRegistry so it can
        # register {:rate_limiter, node()} on init.
        ServiceRadar.Security.RateLimiter,

        # Non-blocking SecurityEvent recorder (per-node bounded queue with one
        # supervised persistence batch in flight).
        Children.security_events_task_supervisor_child(),
        ServiceRadar.Security.Events,

        # Service heartbeat (self-reporting for Elixir services)
        Children.service_heartbeat_child(),

        # Per-pod MMDB fetch for emptyDir volumes (Oban only runs on one replica)
        Children.geoip_bootstrap_child(),

        # SPIFFE certificate expiry monitoring
        Children.cert_monitor_child(),

        # Cluster infrastructure (only if clustering is enabled)
        Children.cluster_children(),

        # Records this release's edge contract registry epoch and owns the
        # node's verified-registry cache. Core nodes only.
        Children.contract_registry_node_child(),

        # Coordinator-only duties for core-elx candidates
        Children.coordinator_children()
      ]
      |> List.flatten()
      |> Enum.reject(&is_nil/1)

    opts = [strategy: :one_for_one, name: ServiceRadar.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @doc false
  defdelegate oban_children(config), to: Children

  defp ensure_started(app) do
    case Application.ensure_all_started(app) do
      {:ok, _} ->
        :ok

      {:error, {^app, reason}} ->
        Logger.error("Failed to start #{app}: #{inspect(reason)}")
        :error

      {:error, reason} ->
        Logger.error("Failed to start #{app}: #{inspect(reason)}")
        :error
    end
  end
end
