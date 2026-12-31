use crate::{
    error::{Result, ServiceError},
    parser::Entity,
};

pub(super) fn parse_entity(raw: &str) -> Result<Entity> {
    let normalized = raw.trim_matches('"').trim_matches('\'').to_lowercase();
    match normalized.as_str() {
        "cases" => Ok(Entity::Cases),
        "recommendations" => Ok(Entity::Recommendations),
        "agents" | "agent" | "ocsf_agents" => Ok(Entity::Agents),
        "devices" | "device" | "device_inventory" => Ok(Entity::Devices),
        "device_graph" | "devicegraph" => Ok(Entity::DeviceGraph),
        "graph_cypher" | "graphcypher" | "cypher" => Err(ServiceError::InvalidRequest(
            "in:graph_cypher was retired with Apache AGE; query the topology graph with \
             in:graph dql:'...'"
                .into(),
        )),
        "graph" | "graph_dql" => Ok(Entity::GraphDql),
        "interfaces" | "interface" | "discovered_interfaces" => Ok(Entity::Interfaces),
        "security_events" => Ok(Entity::SecurityEvents),
        "events" | "activity" => Ok(Entity::Events),
        "security_findings" | "security_finding" | "findings" | "finding" => {
            Ok(Entity::SecurityFindings)
        }
        "scan_activity" | "scan_activities" | "security_scans" | "scanner_activity" => {
            Ok(Entity::ScanActivity)
        }
        "dns_activity" | "dns_activities" | "dns_security_activity" | "powerdns" | "pdns" => {
            Ok(Entity::DnsActivity)
        }
        "bmp_events" | "bmp_event" | "bmp_routing_events" => Ok(Entity::BmpEvents),
        "bmp_peer_sessions" | "bmp_peer_session" | "bgp_peer_sessions" | "bgp_peer_session"
        | "bmp_peers" => Ok(Entity::BmpPeerSessions),
        "bgp_peers" | "routing_bgp_peers" => Ok(Entity::BgpPeers),
        "igp_adjacencies" | "routing_igp_adjacencies" | "isis_adjacencies" | "ospf_neighbors" => {
            Ok(Entity::IgpAdjacencies)
        }
        "bfd_sessions" | "routing_bfd_sessions" => Ok(Entity::BfdSessions),
        "l2vpn_services" | "routing_l2vpn_services" | "l2vpn" | "vrfs" => Ok(Entity::L2vpnServices),
        "vlans" | "device_vlans" => Ok(Entity::Vlans),
        "stp_ports" | "device_stp_ports" | "stp" => Ok(Entity::StpPorts),
        "arp_entries" | "device_arp_entries" | "arp" | "ndp_entries" => Ok(Entity::ArpEntries),
        "fdb_entries" | "device_fdb_entries" | "fdb" | "mac_table" => Ok(Entity::FdbEntries),
        "subnets" | "observed_subnets" => Ok(Entity::Subnets),
        "horizon_outages" => Ok(Entity::HorizonOutages),
        "horizon_bgp" => Ok(Entity::HorizonBgp),
        "horizon_zombies" => Ok(Entity::HorizonZombies),
        "horizon_paths" => Ok(Entity::HorizonPaths),
        "horizon_isp_accountability" => Ok(Entity::HorizonIspAccountability),
        "mtr_hops" | "mtr_hop_stats" => Ok(Entity::MtrHops),
        "mtr_traces" => Ok(Entity::MtrTraces),
        "field_survey_sessions" | "fieldsurvey_sessions" | "survey_sessions" => {
            Ok(Entity::FieldSurveySessions)
        }
        "field_survey_rasters"
        | "fieldsurvey_rasters"
        | "survey_coverage_rasters"
        | "survey_rasters" => Ok(Entity::FieldSurveyRasters),
        "field_survey_artifacts"
        | "fieldsurvey_artifacts"
        | "survey_room_artifacts"
        | "survey_artifacts" => Ok(Entity::FieldSurveyArtifacts),
        "field_survey_rf_observations"
        | "fieldsurvey_rf_observations"
        | "survey_rf_observations" => Ok(Entity::FieldSurveyRfObservations),
        "field_survey_pose_samples" | "fieldsurvey_pose_samples" | "survey_pose_samples" => {
            Ok(Entity::FieldSurveyPoseSamples)
        }
        "field_survey_rf_pose_matches"
        | "fieldsurvey_rf_pose_matches"
        | "survey_rf_pose_matches" => Ok(Entity::FieldSurveyRfPoseMatches),
        "field_survey_spectrum_observations"
        | "fieldsurvey_spectrum_observations"
        | "survey_spectrum_observations" => Ok(Entity::FieldSurveySpectrumObservations),
        "wifi_sites" | "wifi_site_map" | "wifi_map_sites" => Ok(Entity::WifiSites),
        "wifi_site_snapshots" | "wifi_snapshots" => Ok(Entity::WifiSiteSnapshots),
        "wifi_aps" | "wifi_access_points" | "wifi_ap_observations" => Ok(Entity::WifiAccessPoints),
        "wifi_controllers" | "wifi_wlcs" | "wifi_controller_observations" => {
            Ok(Entity::WifiControllers)
        }
        "wifi_radius_groups" | "wifi_radius_group_observations" => Ok(Entity::WifiRadiusGroups),
        "wifi_fleet_history" | "wifi_history" => Ok(Entity::WifiFleetHistory),
        "wifi_site_references" | "wifi_airport_references" | "wifi_references" => {
            Ok(Entity::WifiSiteReferences)
        }
        "virtualization_clusters" | "virtualization_cluster" | "hypervisor_clusters" => {
            Ok(Entity::VirtualizationClusters)
        }
        "virtualization_hosts" | "virtualization_host" | "hypervisors" | "hypervisor_hosts" => {
            Ok(Entity::VirtualizationHosts)
        }
        "virtualization_guests" | "virtualization_guest" | "vms" | "vm" | "containers" => {
            Ok(Entity::VirtualizationGuests)
        }
        "virtualization_datastores" | "virtualization_datastore" | "datastores" => {
            Ok(Entity::VirtualizationDatastores)
        }
        "virtualization_host_disks" | "virtualization_disks" | "host_disks" => {
            Ok(Entity::VirtualizationHostDisks)
        }
        "virtualization_network_interfaces" | "virtualization_nics" | "hypervisor_nics" => {
            Ok(Entity::VirtualizationNetworkInterfaces)
        }
        "virtualization_storage_systems" | "storage_systems" | "ceph" => {
            Ok(Entity::VirtualizationStorageSystems)
        }
        "logs" => Ok(Entity::Logs),
        "services" | "service" => Ok(Entity::Services),
        "service_availability" | "service_availability_latest" | "availability_services" => {
            Ok(Entity::ServiceAvailability)
        }
        "monitored_services" | "monitored_service" | "service_inventory" => {
            Ok(Entity::MonitoredServices)
        }
        "slo_evaluations" | "slo_evaluation" | "service_slos" | "slo" => Ok(Entity::SloEvaluations),
        "dashboards" | "dashboard" | "authored_dashboards" | "authored_dashboard" => {
            Ok(Entity::Dashboards)
        }
        "gateways" | "gateway" => Ok(Entity::Gateways),
        "otel_metrics" | "metrics" => Ok(Entity::OtelMetrics),
        "otel_metric_points" | "metric_points" => Ok(Entity::OtelMetricPoints),
        "netperf_metrics" | "netperf" => Ok(Entity::NetperfMetrics),
        "cpu_metrics" | "cpu" => Ok(Entity::CpuMetrics),
        "memory_metrics" | "memory" => Ok(Entity::MemoryMetrics),
        "disk_metrics" | "disk" => Ok(Entity::DiskMetrics),
        "process_metrics" | "processes" => Ok(Entity::ProcessMetrics),
        "anomaly_episodes" => Ok(Entity::AnomalyEpisodes),
        "anomaly_transitions" => Ok(Entity::AnomalyTransitions),
        "capacity_forecasts" | "capacity_forecast" | "forecasts" | "forecast" => {
            Ok(Entity::CapacityForecasts)
        }
        "composite_results" | "composite_check_results" | "composite_verdicts" => {
            Ok(Entity::CompositeResults)
        }
        "declarative_check_results" | "declarative_results" | "declarative_verdicts" => {
            Ok(Entity::DeclarativeCheckResults)
        }
        "timeseries_metrics" | "timeseries" => Ok(Entity::TimeseriesMetrics),
        "timeseries_metric_interface_hourly"
        | "timeseries_metrics_interface_hourly"
        | "interface_timeseries_metrics_hourly"
        | "interface_metrics_hourly" => Ok(Entity::TimeseriesMetricInterfaceHourly),
        "timeseries_metric_disk_hourly" | "timeseries_metrics_disk_hourly" => {
            Ok(Entity::TimeseriesMetricDiskHourly)
        }
        "snmp_metrics" | "snmp" => Ok(Entity::SnmpMetrics),
        "gnmi_metrics" | "gnmi_metric" | "gnmi" => Ok(Entity::GnmiMetrics),
        "otel_trace_summaries" | "trace_summaries" | "traces_summaries" => {
            Ok(Entity::TraceSummaries)
        }
        "otel_traces" | "traces" | "trace_spans" => Ok(Entity::Traces),
        "otel_services" => Ok(Entity::OtelServices),
        "threat_intel_matches" | "threat_intel_match" | "ioc_matches" | "ioc_match" => {
            Ok(Entity::ThreatIntelMatches)
        }
        "flows" | "flow" | "network_activity" => Ok(Entity::Flows),
        "attributed_flows" | "attributed_flow" | "flow_attributions" | "flow_attribution" => {
            Ok(Entity::AttributedFlows)
        }
        "alerts" | "alert" => Ok(Entity::Alerts),
        "addon_fleet" | "addon_fleets" => Ok(Entity::AddonFleet),
        "plugin_fleet" | "plugin_fleets" => Ok(Entity::PluginFleet),
        "addon_statuses" | "addon_status" => Ok(Entity::AddonStatuses),
        "public_endpoints"
        | "public_endpoint"
        | "k8s_public_endpoints"
        | "k8s_endpoints"
        | "vip_inventory" => Ok(Entity::PublicEndpoints),
        "camera_sources" | "camera_source" | "cameras" | "camera" => Ok(Entity::CameraSources),
        "websites" | "website" | "web_properties" | "web_property" => Ok(Entity::Websites),
        "rum" | "rum_beacons" | "rum_beacon" => Ok(Entity::RumBeacons),
        "endpoint_inventory_scans"
        | "endpoint_inventory_scan"
        | "endpoint_inventory_status"
        | "endpoint_inventory_statuses"
        | "endpoint_inventory_freshness" => Ok(Entity::EndpointInventoryScans),
        "endpoint_packages"
        | "endpoint_package"
        | "endpoint_inventory_packages"
        | "endpoint_inventory"
        | "packages" => Ok(Entity::EndpointPackages),
        "endpoint_package_catalog"
        | "endpoint_package_catalogs"
        | "endpoint_software_packages"
        | "endpoint_software_package"
        | "package_catalog"
        | "package_catalogs" => Ok(Entity::EndpointPackageCatalog),
        "source_fact_disagreements" | "source_fact_disagreement" | "fact_disagreements" => {
            Ok(Entity::SourceFactDisagreements)
        }
        "merge_audit" | "device_merges" | "merges" => Ok(Entity::MergeAudit),
        "device_revival_audit" | "device_revivals" | "revivals" => Ok(Entity::DeviceRevivalAudit),
        "deleted_device_sightings" => Ok(Entity::DeletedDeviceSightings),
        "device_availability_history"
        | "device_availability_transitions"
        | "availability_history" => Ok(Entity::DeviceAvailabilityHistory),
        "transceivers" => Ok(Entity::Transceivers),
        "device_sensors" => Ok(Entity::DeviceSensors),
        "device_hardware_entities" => Ok(Entity::DeviceHardwareEntities),
        "device_hardware_resources" => Ok(Entity::DeviceHardwareResources),
        "device_identifiers" | "identifiers" | "device_identity" => Ok(Entity::DeviceIdentifiers),
        "identity_reconciliation_runs" | "reconciliation_runs" | "dire_runs" => {
            Ok(Entity::IdentityReconciliationRuns)
        }
        "identity_evidence_edges" | "identity_evidence" | "evidence_edges" => {
            Ok(Entity::IdentityEvidenceEdges)
        }
        "identity_decisions" | "identity_decision" | "dire_decisions" => {
            Ok(Entity::IdentityDecisions)
        }
        "deduplication_tasks"
        | "deduplication_task"
        | "dedup_tasks"
        | "identity_deduplication_tasks" => Ok(Entity::DeduplicationTasks),
        "endpoint_vulnerability_assessments"
        | "endpoint_vulnerability_assessment"
        | "package_vulnerabilities"
        | "vulnerability_matches"
        | "cve_matches"
        | "advisory_matches" => Ok(Entity::EndpointVulnerabilityAssessments),
        "sweep_groups" | "sweep_group" | "sweeps" => Ok(Entity::SweepGroups),
        "sweep_profiles" | "sweep_profile" | "scanner_profiles" | "scanner_profile" => {
            Ok(Entity::SweepProfiles)
        }
        "sweep_executions" | "sweep_execution" | "sweep_group_executions" => {
            Ok(Entity::SweepExecutions)
        }
        "sweep_results" | "sweep_result" | "sweep_host_results" => Ok(Entity::SweepResults),
        "sweep_coverage" | "sweep_coverage_daily" => Ok(Entity::SweepCoverage),
        "device_sweep_overlap" | "sweep_overlap" => Ok(Entity::DeviceSweepOverlap),
        "billing_accounts" => Ok(Entity::BillingAccounts),
        "billing_periods" => Ok(Entity::BillingPeriods),
        "power_topology" => Ok(Entity::PowerTopology),
        "power_billing_accounts" => Ok(Entity::PowerBillingAccounts),
        "power_metrics" => Ok(Entity::PowerMetrics),
        "network_config_revisions" => Ok(Entity::NetworkConfigRevisions),
        "network_config_stanzas" => Ok(Entity::NetworkConfigStanzas),
        "network_config_compliance" => Ok(Entity::NetworkConfigCompliance),
        "ncm_executions" => Ok(Entity::NcmExecutions),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported entity '{other}'"
        ))),
    }
}
