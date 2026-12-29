defmodule ServiceRadar.Cluster.CoordinatorChildren do
  @moduledoc """
  Supervisor for coordinator-only children.

  These processes must have a single active owner even when multiple `core`
  replicas are connected to the same ERTS cluster.
  """

  use Supervisor

  alias ServiceRadar.EventWriter.ConsumerReconciler

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts)
  end

  @impl true
  def init(_opts) do
    Supervisor.init(children(), strategy: :one_for_one)
  end

  @spec children() :: [Supervisor.child_spec()]
  def children do
    [
      cluster_health_child(),
      starrocks_node_memory_child(),
      state_monitor_child(),
      ingestion_lease_supervisor_child(),
      ingestion_supervisor_child(),
      status_handler_child(),
      command_result_coordination_supervisor_child(),
      command_status_handler_child(),
      health_check_runner_supervisor_child(),
      health_check_registrar_child(),
      template_seeder_child(),
      zen_rule_seeder_child(),
      zen_rule_sync_child(),
      gnmi_desired_state_sync_child(),
      rule_seeder_child(),
      declarative_check_pack_seeder_child(),
      notification_provider_seeder_child(),
      notification_template_seeder_child(),
      job_schedule_seeder_child(),
      device_cleanup_settings_seeder_child(),
      device_hostname_rdns_settings_seeder_child(),
      role_profile_seeder_child(),
      snmp_template_seeder_child(),
      snmp_mib_shipped_catalog_seeder_child(),
      mtr_settings_seeder_child(),
      anomaly_config_seeder_child(),
      anomaly_config_runtime_child(),
      bumblebee_catalog_source_seeder_child(),
      bumblebee_addon_package_seeder_child(),
      netprobe_addon_package_seeder_child(),
      otel_collector_addon_package_seeder_child(),
      workload_identity_addon_package_seeder_child(),
      endpoint_inventory_addon_package_seeder_child(),
      anomaly_addon_profile_seeder_child(),
      retired_producer_schedule_cleaner_child(),
      sweep_schedule_reconciler_child(),
      contract_registry_transition_child(),
      ip_enrichment_scheduler_child(),
      geolite_mmdb_scheduler_child(),
      ipinfo_mmdb_scheduler_child(),
      netflow_enrichment_dataset_scheduler_child(),
      netflow_security_scheduler_child(),
      netflow_cache_scheduler_child(),
      vulnerability_check_scheduler_child(),
      exposure_transition_relay_child(),
      exposure_dimension_relay_child(),
      device_risk_assessment_scheduler_child(),
      armis_northbound_scheduler_child(),
      mtr_baseline_scheduler_child(),
      mtr_state_trigger_worker_child(),
      mtr_consensus_worker_child(),
      topology_state_scheduler_child(),
      identity_maintenance_scheduler_child(),
      self_scheduled_job_keeper_child(),
      ansible_lifecycle_scheduler_child(),
      ansible_callback_command_recovery_scheduler_child(),
      ansible_secure_execution_recovery_scheduler_child(),
      plugin_target_policy_scheduler_child(),
      bumblebee_catalog_scheduler_child(),
      cli_auth_scheduler_child(),
      rum_policy_sync_child(),
      webrtc_relay_monitor_child(),
      Supervisor.child_spec(ServiceRadar.Camera.RecordingEventRelay, restart: :permanent),
      Supervisor.child_spec(ServiceRadar.Audit.AuditEventRelay, restart: :permanent),
      Supervisor.child_spec(ServiceRadar.Camera.RecordingEventReplay, restart: :permanent),
      event_writer_coordinator_children(),
      horizon_topology_consumer_child()
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  defp cluster_health_child do
    ServiceRadar.ClusterHealth
  end

  # One writer for warehouse node settings, and its report sits beside
  # ClusterHealth, which serves it.
  defp starrocks_node_memory_child do
    if ServiceRadar.Analytics.StarRocks.Env.config()[:enabled] do
      ServiceRadar.Analytics.StarRocks.NodeMemory
    end
  end

  # Infrastructure staleness + config-wedge evaluator. Historically referenced as a
  # coordinator singleton (EnsureStateMonitor warns when it is absent) but never
  # actually supervised anywhere; config-apply wedge detection (#4382) depends on it
  # running, so start it here on the coordinator.
  defp state_monitor_child do
    if enabled?("STATE_MONITOR_ENABLED", :state_monitor_enabled, true) do
      {ServiceRadar.Infrastructure.StateMonitor, []}
    end
  end

  # Reply leases outlive the worker tree so they can report coordinator restarts.
  # Database workers and their admission credits restart together inside that tree.
  defp ingestion_lease_supervisor_child do
    ingestion_lease_supervisor(ServiceRadar.Ingestion.LeaseSupervisor, 224)
  end

  defp ingestion_lease_supervisor(name, max_children) do
    if Application.get_env(:serviceradar_core, :status_handler_enabled, false) do
      Supervisor.child_spec({Task.Supervisor, name: name, max_children: max_children}, id: name)
    end
  end

  defp ingestion_supervisor_child do
    if Application.get_env(:serviceradar_core, :status_handler_enabled, false) do
      ServiceRadar.Ingestion.Supervisor
    end
  end

  defp status_handler_child do
    if Application.get_env(:serviceradar_core, :status_handler_enabled, false) do
      ServiceRadar.StatusHandler
    end
  end

  defp command_status_handler_child do
    if Application.get_env(:serviceradar_core, :status_handler_enabled, false) do
      ServiceRadar.AgentCommands.StatusHandler
    end
  end

  defp command_result_coordination_supervisor_child do
    if Application.get_env(:serviceradar_core, :status_handler_enabled, false) do
      {Task.Supervisor,
       name: ServiceRadar.AgentCommands.ResultCoordinationTaskSupervisor, max_children: 32}
    end
  end

  defp health_check_runner_supervisor_child do
    if enabled?("HEALTH_CHECK_RUNNER_ENABLED", :health_check_runner_enabled, true) do
      {DynamicSupervisor,
       name: ServiceRadar.Infrastructure.HealthCheckRunnerSupervisor, strategy: :one_for_one}
    end
  end

  defp health_check_registrar_child do
    if enabled?("HEALTH_CHECK_REGISTRAR_ENABLED", :health_check_registrar_enabled, true) do
      ServiceRadar.Infrastructure.HealthCheckRegistrar
    end
  end

  defp template_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Observability.TemplateSeeder
    end
  end

  defp zen_rule_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Observability.ZenRuleSeeder
    end
  end

  defp zen_rule_sync_child do
    ServiceRadar.Observability.ZenRuleSync
  end

  defp gnmi_desired_state_sync_child do
    ServiceRadar.Gnmi.DesiredStateSync
  end

  defp rule_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Observability.RuleSeeder
    end
  end

  defp declarative_check_pack_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.DeclarativeChecks.PackSeeder
    end
  end

  # The first-party notification provider catalog. Without it the platform ships
  # with nothing to bind a NotificationChannel to and cannot page anyone.
  defp notification_provider_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Notifications.ProviderSeeder
    end
  end

  # The managed notification templates. `Notifications.Renderer` fails a dispatch
  # outright when no body template resolves for the negotiated payload format.
  defp notification_template_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Notifications.TemplateSeeder
    end
  end

  defp job_schedule_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Jobs.JobScheduleSeeder
    end
  end

  defp device_cleanup_settings_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Inventory.DeviceCleanupSettingsSeeder
    end
  end

  defp device_hostname_rdns_settings_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Inventory.DeviceHostnameRdnsSettingsSeeder
    end
  end

  defp role_profile_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Identity.RoleProfileSeeder
    end
  end

  # The built-in SNMP OID templates the default SNMP profile polls. Without
  # them that profile selects devices and polls nothing.
  defp snmp_template_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.SNMPProfiles.BuiltinTemplateSeeder
    end
  end

  defp snmp_mib_shipped_catalog_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.SNMP.ShippedCatalogSeeder
    end
  end

  defp mtr_settings_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Observability.MtrSettingsSeeder
    end
  end

  defp anomaly_config_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Observability.AnomalyConfigSeeder
    end
  end

  defp anomaly_config_runtime_child do
    if enabled?(:anomaly_config_runtime_enabled, true) do
      ServiceRadar.Observability.AnomalyConfigRuntime
    end
  end

  defp bumblebee_catalog_source_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Inventory.BumblebeeCatalogSourceSeeder
    end
  end

  defp bumblebee_addon_package_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Plugins.BumblebeeAddonPackageSeeder
    end
  end

  defp netprobe_addon_package_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Plugins.NetprobeAddonPackageSeeder
    end
  end

  defp otel_collector_addon_package_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Plugins.OtelCollectorAddonPackageSeeder
    end
  end

  defp workload_identity_addon_package_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Plugins.WorkloadIdentityAddonPackageSeeder
    end
  end

  defp endpoint_inventory_addon_package_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Plugins.EndpointInventoryAddonPackageSeeder
    end
  end

  defp anomaly_addon_profile_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Plugins.AnomalyAddonProfileSeeder
    end
  end

  defp retired_producer_schedule_cleaner_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Plugins.RetiredProducerScheduleCleaner
    end
  end

  defp contract_registry_transition_child do
    ServiceRadar.Edge.ContractRegistryTransition
  end

  defp sweep_schedule_reconciler_child do
    ServiceRadar.SweepJobs.SweepScheduleReconciler
  end

  defp ip_enrichment_scheduler_child do
    if enabled?("IP_ENRICHMENT_SCHEDULER_ENABLED", :ip_enrichment_scheduler_enabled, true) do
      ServiceRadar.Observability.IpEnrichmentScheduler
    end
  end

  defp geolite_mmdb_scheduler_child do
    if enabled?("GEOLITE_MMDB_SCHEDULER_ENABLED", :geolite_mmdb_scheduler_enabled, true) do
      ServiceRadar.Observability.GeoLiteMmdbScheduler
    end
  end

  defp ipinfo_mmdb_scheduler_child do
    if enabled?("IPINFO_MMDB_SCHEDULER_ENABLED", :ipinfo_mmdb_scheduler_enabled, true) do
      ServiceRadar.Observability.IpinfoMmdbScheduler
    end
  end

  defp netflow_enrichment_dataset_scheduler_child do
    if enabled?(
         "NETFLOW_ENRICHMENT_DATASET_SCHEDULER_ENABLED",
         :netflow_enrichment_dataset_scheduler_enabled,
         true
       ) do
      ServiceRadar.Observability.NetflowEnrichmentDatasetScheduler
    end
  end

  defp netflow_security_scheduler_child do
    if enabled?("NETFLOW_SECURITY_SCHEDULER_ENABLED", :netflow_security_scheduler_enabled, true) do
      ServiceRadar.Observability.NetflowSecurityScheduler
    end
  end

  defp netflow_cache_scheduler_child do
    if enabled?("NETFLOW_CACHE_SCHEDULER_ENABLED", :netflow_cache_scheduler_enabled, true) do
      ServiceRadar.Observability.NetflowCacheScheduler
    end
  end

  defp vulnerability_check_scheduler_child do
    if enabled?(
         "VULNERABILITY_CHECK_SCHEDULER_ENABLED",
         :vulnerability_check_scheduler_enabled,
         true
       ) do
      ServiceRadar.VulnerabilityService.CheckScheduler
    end
  end

  # The only consumer of the exposure transition outbox; disabling it lets the
  # outbox grow until it is enabled again (and raises the outbox age alert).
  defp exposure_transition_relay_child do
    if enabled?(
         "EXPOSURE_TRANSITION_RELAY_ENABLED",
         :exposure_transition_relay_enabled,
         true
       ) do
      ServiceRadar.Inventory.ExposureTransitionRelay
    end
  end

  defp exposure_dimension_relay_child do
    if enabled?("EXPOSURE_DIMENSION_RELAY_ENABLED", :exposure_dimension_relay_enabled, true) do
      ServiceRadar.Inventory.ExposureDimensionRelay
    end
  end

  defp device_risk_assessment_scheduler_child do
    if enabled?(
         "DEVICE_RISK_ASSESSMENT_SCHEDULER_ENABLED",
         :device_risk_assessment_scheduler_enabled,
         true
       ) do
      ServiceRadar.Inventory.DeviceRiskAssessmentScheduler
    end
  end

  defp armis_northbound_scheduler_child do
    if enabled?("ARMIS_NORTHBOUND_SCHEDULER_ENABLED", :armis_northbound_scheduler_enabled, true) do
      ServiceRadar.Integrations.ArmisNorthboundScheduler
    end
  end

  defp mtr_baseline_scheduler_child do
    if enabled?("MTR_AUTOMATION_BASELINE_ENABLED", :mtr_automation_baseline_enabled, false) do
      ServiceRadar.Observability.MtrBaselineScheduler
    end
  end

  defp mtr_state_trigger_worker_child do
    if enabled?("MTR_AUTOMATION_TRIGGER_ENABLED", :mtr_automation_trigger_enabled, false) do
      ServiceRadar.Observability.MtrStateTriggerWorker
    end
  end

  defp mtr_consensus_worker_child do
    if enabled?("MTR_AUTOMATION_CONSENSUS_ENABLED", :mtr_automation_consensus_enabled, false) do
      ServiceRadar.Observability.MtrConsensusWorker
    end
  end

  defp topology_state_scheduler_child do
    if enabled?("TOPOLOGY_STATE_SCHEDULER_ENABLED", :topology_state_scheduler_enabled, true) do
      ServiceRadar.NetworkDiscovery.TopologyStateScheduler
    end
  end

  defp identity_maintenance_scheduler_child do
    if enabled?(
         "IDENTITY_MAINTENANCE_SCHEDULER_ENABLED",
         :identity_maintenance_scheduler_enabled,
         true
       ) do
      ServiceRadar.Inventory.IdentityMaintenanceScheduler
    end
  end

  defp self_scheduled_job_keeper_child, do: ServiceRadar.Jobs.SelfScheduledJobKeeper

  defp ansible_lifecycle_scheduler_child do
    if enabled?("ANSIBLE_LIFECYCLE_SCHEDULER_ENABLED", :ansible_lifecycle_scheduler_enabled, true) do
      ServiceRadar.Automation.Ansible.LifecycleScheduler
    end
  end

  defp ansible_callback_command_recovery_scheduler_child do
    if enabled?(
         "ANSIBLE_CALLBACK_COMMAND_RECOVERY_ENABLED",
         :ansible_callback_command_recovery_enabled,
         true
       ) do
      ServiceRadar.Automation.Ansible.CallbackCommandRecoveryScheduler
    end
  end

  defp ansible_secure_execution_recovery_scheduler_child do
    if enabled?(
         "ANSIBLE_SECURE_EXECUTION_RECOVERY_ENABLED",
         :ansible_secure_execution_recovery_enabled,
         true
       ) do
      ServiceRadar.Automation.Ansible.SecureExecutionCommandRecoveryScheduler
    end
  end

  defp plugin_target_policy_scheduler_child do
    if enabled?(
         "PLUGIN_TARGET_POLICY_SCHEDULER_ENABLED",
         :plugin_target_policy_scheduler_enabled,
         true
       ) do
      ServiceRadar.Plugins.PluginTargetPolicyScheduler
    end
  end

  defp bumblebee_catalog_scheduler_child do
    if enabled?("BUMBLEBEE_CATALOG_REFRESH_ENABLED", :bumblebee_catalog_refresh_enabled, false) do
      ServiceRadar.Inventory.BumblebeeCatalogScheduler
    end
  end

  defp cli_auth_scheduler_child do
    if enabled?("CLI_AUTH_SCHEDULER_ENABLED", :cli_auth_scheduler_enabled, true) do
      ServiceRadar.Identity.CliAuthScheduler
    end
  end

  defp rum_policy_sync_child do
    if enabled?("RUM_POLICY_SYNC_ENABLED", :rum_policy_sync_enabled, true) do
      ServiceRadar.Inventory.RumPolicySync
    end
  end

  # On the coordinator, so each relay is collected once per interval however many
  # core replicas run.
  defp webrtc_relay_monitor_child do
    if ServiceRadar.WebRTC.RelayMonitor.Config.target() do
      ServiceRadar.WebRTC.RelayMonitor
    end
  end

  # Shared JetStream consumer reconciliation, lag reporting, flow correlation,
  # and add-on record stream duties run on the coordinator for either writer.
  defp writer_enabled? do
    ServiceRadar.EventWriter.Config.enabled?() or
      ServiceRadar.TelemetryWriter.Supervisor.enabled?()
  end

  defp event_writer_coordinator_children do
    if writer_enabled?() do
      owned = ConsumerReconciler.default_config()

      [
        {ConsumerReconciler, config: owned},
        ServiceRadar.Edge.PipelineStats,
        {ServiceRadar.EventWriter.ConsumerLagReporter, owned},
        ServiceRadar.FlowAttribution.Correlator,
        ServiceRadar.Edge.AddonRecordsStream,
        ServiceRadar.Webhooks.RecordConsumer,
        ServiceRadar.Edge.AddonReturns
      ]
    else
      []
    end
  end

  defp horizon_topology_consumer_child do
    if writer_enabled?() and
         enabled?("HORIZON_TOPOLOGY_CONSUMER_ENABLED", :horizon_topology_consumer_enabled, true) do
      ServiceRadar.EventWriter.HorizonTopologyConsumer
    end
  end

  defp enabled?(env_name, app_key, default) do
    case System.get_env(env_name) do
      nil -> Application.get_env(:serviceradar_core, app_key, default)
      value when is_binary(value) -> truthy_env_value?(value)
    end
  end

  defp enabled?(app_key, default) do
    Application.get_env(:serviceradar_core, app_key, default)
  end

  defp truthy_env_value?(value) when is_binary(value) do
    String.downcase(String.trim(value)) in ["1", "true", "yes", "on"]
  end
end
