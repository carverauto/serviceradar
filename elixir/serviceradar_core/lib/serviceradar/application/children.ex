defmodule ServiceRadar.Application.Children do
  @moduledoc false

  alias ServiceRadar.Observability.StatefulAlertEngine.PeerReadiness

  require Logger

  def ingestion_metrics_child do
    if alert_evaluator_role?(), do: ServiceRadar.Ingestion.RuntimeMetrics
  end

  def alert_schema_capability_child do
    if repo_enabled?() and alert_evaluator_role?(),
      do: ServiceRadar.Observability.StatefulAlertEngine.SchemaCapability
  end

  def alert_peer_readiness_child do
    if alert_evaluator_role?(),
      do: PeerReadiness
  end

  defp alert_evaluator_role?, do: PeerReadiness.evaluator?()

  def vault_child do
    if Application.get_env(:serviceradar_core, :vault_enabled, true) do
      ServiceRadar.Vault
    end
  end

  def camera_ptz_session_child do
    if repo_enabled?(), do: ServiceRadar.Camera.PtzSession.Supervisor
  end

  def cue_eval_pool_child do
    ServiceRadar.NetworkConfig.CueEvalPool
  end

  def repo_child do
    if repo_enabled?() do
      ServiceRadar.Repo
    end
  end

  def control_repo_child do
    if control_repo_enabled?() do
      ServiceRadar.ControlRepo
    end
  end

  # Serialised across replicas with a PostgreSQL advisory lock, so it only
  # starts where the repo does.
  def starrocks_schema_migrator_child do
    if repo_enabled?() do
      ServiceRadar.Analytics.StarRocks.SchemaMigrator.child_spec([])
    end
  end

  def starrocks_workload_pinner_child do
    if ServiceRadar.Analytics.StarRocks.Env.config()[:enabled] do
      ServiceRadar.Analytics.StarRocks.Workload.Pinner
    end
  end

  def starrocks_mysql_child do
    ServiceRadar.Analytics.StarRocks.MySQL.child_spec([])
  end

  def starrocks_rollup_freshness_cache_child do
    ServiceRadar.Analytics.StarRocks.RollupFreshnessCache.child_spec([])
  end

  def starrocks_retention_child do
    ServiceRadar.Analytics.StarRocks.Retention.child_spec([])
  end

  def finch_child do
    if Application.get_env(:serviceradar_core, :http_client_enabled, true) do
      # CAStore, and no SERVICERADAR_EGRESS_PROXY hop: the pool connects
      # directly, and hosts outside the deployment go through
      # ServiceRadar.HTTP.EgressClient (ServiceRadar.HTTP.EgressProxy says why).
      # Release images are intentionally minimal and may not include OS CA
      # bundles.
      #
      # Call sites opt in with `finch: [name: ServiceRadar.Finch]` (see
      # ServiceRadar.HTTP.EgressProxy.req_opts/1). Do not set
      # Req.default_options(finch: ...): Req 0.7 raises if a request also
      # passes :connect_options, and several clients do that on purpose
      # (SNI-to-IP, verify_none, connect timeouts).
      opts = [name: ServiceRadar.Finch]

      opts =
        case ServiceRadar.HTTP.EgressProxy.finch_pools() do
          nil -> opts
          pools -> Keyword.put(opts, :pools, pools)
        end

      {Finch, opts}
    end
  end

  @doc false
  # Oban comes last. Its jobs are then watched from the first one on, and the
  # heartbeat stops after it and can return the jobs it left unfinished.
  def oban_children, do: oban_children(oban_config())

  def oban_children(nil), do: []

  def oban_children(config) do
    if repo_enabled?() and Keyword.get(config, :testing, :disabled) == :disabled do
      [
        {ServiceRadar.Jobs.TimeLimit, oban_name: Keyword.get(config, :name, Oban)},
        {ServiceRadar.Jobs.JobHealthMonitor, oban: config},
        {ServiceRadar.Jobs.ServerHeartbeat, oban: config},
        {Oban, config}
      ]
    else
      [{Oban, config}]
    end
  end

  defp oban_config do
    if Application.get_env(:serviceradar_core, :oban_enabled, true) do
      case Application.get_env(:serviceradar_core, Oban) do
        config when is_list(config) -> config
        disabled when disabled in [nil, false] -> nil
      end
    end
  end

  def oban_failure_event_reporter_child do
    enabled =
      repo_enabled?() &&
        Application.get_env(:serviceradar_core, :oban_enabled, true) &&
        Application.get_env(:serviceradar_core, :oban_failure_events_enabled, true)

    if enabled do
      ServiceRadar.Observability.ObanFailureEventReporter
    end
  end

  def startup_migrations_child do
    if Application.get_env(:serviceradar_core, :run_startup_migrations, false) do
      ServiceRadar.Cluster.StartupMigrations
    end
  end

  def ash_oban_scheduler_children do
    # Only start AshOban schedulers if explicitly enabled
    # web-ng should set :start_ash_oban_scheduler to false (core-elx handles scheduling)
    oban_enabled =
      Application.get_env(:serviceradar_core, :oban_enabled, true) &&
        Application.get_env(:serviceradar_core, Oban)

    scheduler_enabled = Application.get_env(:serviceradar_core, :start_ash_oban_scheduler, false)

    if oban_enabled && scheduler_enabled do
      # AshOban schedules via Oban.Plugins.Cron; no additional children needed.
      []
    else
      []
    end
  end

  def dependency_dispatcher_task_supervisor_child do
    {Task.Supervisor, name: ServiceRadar.AgentConfig.DependencyDispatcher.TaskSupervisor}
  end

  def reload_task_supervisor_child do
    {Task.Supervisor, name: ServiceRadar.Reload.TaskSupervisor}
  end

  defp config_invalidator_task_supervisor_child do
    {Task.Supervisor,
     name: ServiceRadar.AgentConfig.ConfigInvalidator.TaskSupervisor, max_children: 4}
  end

  def endpoint_inventory_ingestor_task_supervisor_child do
    {Task.Supervisor, name: ServiceRadar.EndpointInventoryIngestor.TaskSupervisor}
  end

  def passive_change_detector_task_supervisor_child do
    {Task.Supervisor,
     name: ServiceRadar.Inventory.PassiveChangeDetector.TaskSupervisor,
     max_children:
       Application.get_env(:serviceradar_core, :passive_change_detector_max_concurrency, 8)}
  end

  def endpoint_inventory_ingestor_queue_child do
    ServiceRadar.Inventory.EndpointInventoryIngestorQueue
  end

  def security_events_task_supervisor_child do
    {Task.Supervisor, name: ServiceRadar.Security.Events.TaskSupervisor}
  end

  def anomaly_disposition_reporter_child do
    if repo_enabled?() do
      ServiceRadar.Observability.AnomalyDispositionReporter
    end
  end

  def device_correlation_cache_child do
    if repo_enabled?() do
      ServiceRadar.EventWriter.DeviceCorrelationCache
    end
  end

  def prefix_tags_registry_child do
    # Always start when repo is on — independent of Loader — so Store.sources/0
    # keeps a stable ETS owner even with SERVICERADAR_PREFIX_TAGS_LOADER_ENABLED=false.
    if repo_enabled?() do
      ServiceRadar.PrefixTags.Registry
    end
  end

  def vulnerability_fleet_keeper_child do
    if repo_enabled?() and
         Application.get_env(:serviceradar_core, :vulnerability_fleet_keeper_enabled, true) do
      ServiceRadar.VulnerabilityData.FleetKeeper
    end
  end

  def docs_bundle_loader_child do
    if repo_enabled?() and
         Application.get_env(:serviceradar_core, :docs_bundle_loader_enabled, false) do
      ServiceRadar.Docs.BundleLoader
    end
  end

  def prefix_tags_loader_child do
    if repo_enabled?() and
         Application.get_env(:serviceradar_core, :prefix_tags_loader_enabled, true) do
      ServiceRadar.PrefixTags.Loader
    end
  end

  def snmp_mib_catalog_loader_child do
    if repo_enabled?() and
         Application.get_env(:serviceradar_core, :snmp_mib_loader_enabled, true) do
      ServiceRadar.SNMP.MibCatalogLoader
    end
  end

  def registry_children do
    if Application.get_env(:serviceradar_core, :registries_enabled, true) do
      # ProcessRegistry provides Horde registry + DynamicSupervisor as child_specs
      process_registry_specs =
        if Process.whereis(ServiceRadar.ProcessRegistry.registry_name()) ||
             Process.whereis(ServiceRadar.ProcessRegistry.supervisor_name()) do
          []
        else
          ServiceRadar.ProcessRegistry.child_specs()
        end

      config_children =
        if repo_enabled?() do
          [
            # Agent config server (compilation orchestration)
            ServiceRadar.AgentConfig.ConfigServer,
            # Coalesced config rebuilds. The task supervisor caps concurrent
            # compiles so a LiveView toggle storm cannot run them in-process.
            config_invalidator_task_supervisor_child(),
            ServiceRadar.AgentConfig.ConfigInvalidator
          ]
        else
          []
        end

      process_registry_specs ++
        [
          # Gateway tracker (ETS-based)
          ServiceRadar.GatewayTracker,
          # Agent tracker for Go agents that push status to gateways
          ServiceRadar.AgentTracker,
          # Identity cache for device lookups (ETS-based with TTL)
          ServiceRadar.Identity.IdentityCache,
          # Agent config cache (ETS-based)
          ServiceRadar.AgentConfig.ConfigCache,
          # Last warning per subject, so a persistent config warning logs once (ETS-based)
          ServiceRadar.AgentConfig.WarningLedger,
          # Recent catalog-driven agent config diagnostics
          ServiceRadar.AgentConfig.DependencyDiagnostics
        ] ++ config_children
    else
      []
    end
  end

  def datasvc_client_child do
    if datasvc_enabled?() do
      ServiceRadar.DataService.Client
    end
  end

  defp repo_enabled? do
    Application.get_env(:serviceradar_core, :repo_enabled, true) != false
  end

  defp control_repo_enabled? do
    repo_enabled?() &&
      Application.get_env(:serviceradar_core, :control_repo_enabled, false) != false
  end

  defp datasvc_enabled? do
    case System.get_env("DATASVC_ENABLED") do
      nil ->
        datasvc_connectivity_configured?() or
          Application.get_env(:serviceradar_core, :datasvc_enabled, true)

      "" ->
        datasvc_connectivity_configured?() or
          Application.get_env(:serviceradar_core, :datasvc_enabled, true)

      value when value in ["true", "1", "yes"] ->
        true

      _ ->
        false
    end
  end

  defp datasvc_connectivity_configured? do
    Enum.any?(["DATASVC_ADDRESS", "DATASVC_HOST", "DATASVC_PORT"], fn env_name ->
      case System.get_env(env_name) do
        value when is_binary(value) -> String.trim(value) != ""
        _ -> false
      end
    end)
  end

  def cluster_children do
    cluster_enabled = Application.get_env(:serviceradar_core, :cluster_enabled, false)

    if cluster_enabled do
      [ServiceRadar.ClusterSupervisor]
    else
      []
    end
  end

  def nats_connection_child do
    if nats_enabled?() do
      ServiceRadar.NATS.Supervisor
    end
  end

  defp nats_enabled? do
    case System.get_env("NATS_ENABLED") do
      nil -> Application.get_env(:serviceradar_core, :nats_enabled, false)
      value when value in ["true", "1", "yes"] -> true
      _ -> false
    end
  end

  # Tests leave this flag false, so the suite does not open a broker connection.
  def managed_certificate_nats_child do
    if repo_enabled?() and nats_enabled?() and
         Application.get_env(:serviceradar_core, :status_handler_enabled, false) do
      ServiceRadar.NATS.ManagedCertificateSupervisor
    end
  end

  def gnmi_credential_redeem_responder_child do
    if repo_enabled?() and nats_enabled?() and
         Application.get_env(:serviceradar_core, :status_handler_enabled, false) do
      ServiceRadar.Gnmi.CredentialRedeemResponder
    end
  end

  def event_batcher_child do
    if event_batcher_enabled?() do
      ServiceRadar.Infrastructure.EventBatcher
    end
  end

  defp event_batcher_enabled? do
    case System.get_env("EVENT_BATCHER_ENABLED") do
      nil -> Application.get_env(:serviceradar_core, :event_batcher_enabled, true)
      value when value in ["true", "1", "yes"] -> true
      _ -> false
    end
  end

  def geoip_bootstrap_child do
    geolite? = env_flag_enabled?("GEOLITE_MMDB_DOWNLOAD_ENABLED")
    ipinfo? = env_flag_enabled?("IPINFO_MMDB_DOWNLOAD_ENABLED")

    if geolite? or ipinfo? do
      {Task,
       fn ->
         try do
           if geolite? do
             _ = ServiceRadar.Observability.GeoLiteMmdbDownloadWorker.sync_missing_files()
           end

           if ipinfo? do
             _ = ServiceRadar.Observability.IpinfoMmdbDownloadWorker.sync_missing_files()
           end
         rescue
           error ->
             Logger.warning("GeoIP MMDB bootstrap failed: #{Exception.message(error)}")
         end
       end}
    end
  end

  defp env_flag_enabled?(name) do
    name
    |> System.get_env("false")
    |> String.downcase()
    |> Kernel.in(["1", "true", "yes", "on"])
  end

  def service_heartbeat_child do
    if service_heartbeat_enabled?() do
      ServiceRadar.Infrastructure.ServiceHeartbeat
    end
  end

  defp service_heartbeat_enabled? do
    case System.get_env("SERVICE_HEARTBEAT_ENABLED") do
      nil -> Application.get_env(:serviceradar_core, :service_heartbeat_enabled, true)
      value when value in ["true", "1", "yes"] -> true
      _ -> false
    end
  end

  def cert_monitor_child do
    enabled =
      case System.get_env("SPIFFE_CERT_MONITOR_ENABLED") do
        nil -> Application.get_env(:serviceradar_core, :spiffe_cert_monitor_enabled, true)
        value -> value in ~w(true 1 yes)
      end

    if enabled and ServiceRadar.SPIFFE.certs_available?() do
      ServiceRadar.SPIFFE.CertMonitor
    end
  end

  # A live core node is one that can hold the coordinator; only those record and
  # sign under contract registry epochs.
  def contract_registry_node_child do
    if repo_enabled?() and Application.get_env(:serviceradar_core, :cluster_coordinator, false) do
      ServiceRadar.Edge.ContractRegistryNode
    end
  end

  def coordinator_children do
    cluster_enabled = Application.get_env(:serviceradar_core, :cluster_enabled, false)
    coordinator_candidate = Application.get_env(:serviceradar_core, :cluster_coordinator, false)

    cond do
      not repo_enabled?() or not coordinator_candidate ->
        []

      cluster_enabled ->
        [
          {DynamicSupervisor,
           name: ServiceRadar.Cluster.CoordinatorRuntimeSupervisor, strategy: :one_for_one},
          ServiceRadar.Cluster.CoordinatorManager
        ]

      true ->
        ServiceRadar.Cluster.CoordinatorChildren.children()
    end
  end
end
