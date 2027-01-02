defmodule ServiceRadar.Cluster.CoordinatorSeeders do
  @moduledoc false

  def children do
    [
      template_seeder_child(),
      zen_rule_seeder_child(),
      zen_rule_sync_child(),
      gnmi_desired_state_sync_child(),
      gnmi_sync_status_projector_child(),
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
      ncm_compliance_pack_seeder_child(),
      ncm_cue_pack_seeder_child(),
      retired_producer_schedule_cleaner_child()
    ]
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

  defp gnmi_sync_status_projector_child do
    ServiceRadar.Gnmi.SyncStatusProjector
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

  defp ncm_compliance_pack_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.NetworkConfig.CompliancePackSeeder
    end
  end

  defp ncm_cue_pack_seeder_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.NetworkConfig.CuePackSeeder
    end
  end

  defp retired_producer_schedule_cleaner_child do
    if enabled?(:seeders_enabled, true) do
      ServiceRadar.Plugins.RetiredProducerScheduleCleaner
    end
  end

  defp enabled?(key, default) do
    Application.get_env(:serviceradar_core, key, default)
  end
end
