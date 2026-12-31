use super::{
    PaginationMeta, QueryRequest, TranslateResponse, accounting, addon_statuses, agents, alerts, bmp_events,
    bmp_peer_sessions, build_query_plan, camera_sources, capacity_forecasts, composite_results,
    dashboard_service_views, declarative_check_results, device_availability_history, device_graph,
    device_hardware_entities, device_hardware_resources, device_sensors, device_sweep_overlap,
    devices, downsample, endpoint_inventory_scans, endpoint_package_catalog,
    endpoint_packages, endpoint_vulnerability_assessments, events, field_survey, gateways,
    graph_dql, identity, interfaces, is_exhaustive_profile_query, logs, mtr_hops, mtr_traces, ncm,
    otel_metric_points, otel_metrics, otel_services, public_endpoints, routing_l2, rum_beacons,
    security_events, services, source_fact_disagreements, starrocks, sweep_coverage,
    sweep_executions, sweep_groups, sweep_profiles, sweep_results, threat_intel_matches,
    timeseries_metrics, trace_summaries, traces, transceivers, virtualization, viz, websites,
    wifi_map,
};
use crate::{
    config::AppConfig,
    error::{Result, ServiceError},
    pagination::encode_cursor,
    parser::{self, Entity},
};

const RESOURCE_PAGE_LIMIT: i64 = 20;

pub fn translate_request(
    config: &AppConfig,
    mut request: QueryRequest,
) -> Result<TranslateResponse> {
    let mut ast = parser::parse(&request.query)?;
    if matches!(ast.entity, Entity::Dashboards) {
        return Err(dashboards_refused());
    }
    if matches!(ast.entity, Entity::Cases | Entity::Recommendations) {
        return super::provider::translate(config, &request, ast);
    }
    let context = ast.context.take();
    if context.is_some() {
        request.limit = Some(
            request
                .limit
                .or(ast.limit)
                .unwrap_or(config.default_limit)
                .min(RESOURCE_PAGE_LIMIT),
        );
    }
    let plan = build_query_plan(config, &request, ast)?;
    let viz = viz::meta_for_plan(&plan);
    let read_model = super::fleet::is_entity(&plan.entity)
        .then(|| super::fleet::read_plan(&plan))
        .transpose()?;

    // Without this guard a profile query dispatches to the downsample builder
    // (which rejects the `timezone` filter the profile route needs), so it never
    // reaches the profile/peak SQL builders. (Discovered via a real-DB check: the
    // seasonal-disposition profile query failed here.)
    let is_profile_stats = starrocks::is_profile_stats(&plan);

    let warehouse = matches!(request.mode.as_deref(), Some("starrocks" | "starrocks_raw"))
        .then_some(config.starrocks_database.as_str());
    let (sql, params) = if let Some(history) = super::snmp_history::compile(&plan, warehouse)? {
        (history.sql, history.params)
    } else if read_model.is_some() {
        (String::new(), Vec::new())
    } else if request.mode.as_deref() == Some("starrocks") {
        let compiled =
            starrocks::translate(&plan, &config.starrocks_database, config.trace_summary_read)?;
        (compiled.sql, compiled.params)
    } else if request.mode.as_deref() == Some("starrocks_raw") {
        // Rollup-freshness fallback: same StarRocks dialect, but hourly
        // materialized views are stale, so compile from the raw tables.
        // This arm must stay ahead of the downsample branch below, or a
        // bucketed query would fall through to the CNPG downsample builder.
        let compiled =
            starrocks::translate_raw(&plan, &config.starrocks_database, config.trace_summary_read)?;
        (compiled.sql, compiled.params)
    } else if matches!(plan.entity, Entity::Flows | Entity::AttributedFlows) {
        return Err(ServiceError::InvalidRequest(
            "flows require the StarRocks telemetry warehouse".into(),
        ));
    } else if matches!(
        plan.entity,
        Entity::HorizonOutages
            | Entity::HorizonBgp
            | Entity::HorizonZombies
            | Entity::HorizonPaths
            | Entity::HorizonIspAccountability
    ) {
        return Err(ServiceError::InvalidRequest(
            "horizon entities require the StarRocks telemetry warehouse".into(),
        ));
    } else if matches!(plan.entity, Entity::OtelServices) {
        // Ahead of the downsample branch: this entity's access check lives in its
        // own builder, so no other builder may ever compile it.
        otel_services::to_sql_and_params(&plan, request.permitted_signals.as_deref())?
    } else if plan.downsample.is_some()
        && !is_profile_stats
        && !super::sysmon::is_entity(&plan.entity)
        && !matches!(plan.entity, Entity::CameraSources)
    {
        downsample::to_sql_and_params(&plan)?
    } else {
        match plan.entity {
            Entity::Agents => agents::to_sql_and_params(&plan)?,
            Entity::Cases | Entity::Recommendations => unreachable!("scoped provider plan"),
            Entity::AddonFleet | Entity::PluginFleet => {
                unreachable!("fleet plans dispatch before SQL")
            }
            Entity::AddonStatuses => addon_statuses::to_sql_and_params(&plan)?,
            Entity::PublicEndpoints => public_endpoints::to_sql_and_params(&plan)?,
            Entity::CameraSources => {
                camera_sources::to_sql_and_params(&plan, config.camera_scope.as_ref())?
            }
            Entity::Websites => websites::to_sql_and_params(&plan)?,
            Entity::SecurityEvents => security_events::to_sql_and_params(&plan)?,
            Entity::MergeAudit => identity::merge_audit::to_sql_and_params(&plan)?,
            Entity::DeviceRevivalAudit => identity::device_revival_audit::to_sql_and_params(&plan)?,
            Entity::DeletedDeviceSightings => {
                identity::deleted_device_sightings::to_sql_and_params(&plan)?
            }
            Entity::DeviceAvailabilityHistory => {
                device_availability_history::to_sql_and_params(&plan)?
            }
            Entity::Transceivers => transceivers::to_sql_and_params(&plan)?,
            Entity::DeviceSensors => device_sensors::to_sql_and_params(&plan)?,
            Entity::DeviceHardwareEntities => device_hardware_entities::to_sql_and_params(&plan)?,
            Entity::DeviceHardwareResources => device_hardware_resources::to_sql_and_params(&plan)?,
            Entity::DeviceIdentifiers => identity::device_identifiers::to_sql_and_params(&plan)?,
            Entity::IdentityReconciliationRuns => {
                identity::reconciliation_runs::to_sql_and_params(&plan)?
            }
            Entity::IdentityEvidenceEdges => identity::evidence_edges::to_sql_and_params(&plan)?,
            Entity::IdentityDecisions => identity::decisions::to_sql_and_params(&plan)?,
            Entity::DeduplicationTasks => identity::deduplication_tasks::to_sql_and_params(&plan)?,
            Entity::EndpointInventoryScans => endpoint_inventory_scans::to_sql_and_params(&plan)?,
            Entity::EndpointPackageCatalog => endpoint_package_catalog::to_sql_and_params(&plan)?,
            Entity::EndpointPackages => endpoint_packages::to_sql_and_params(&plan)?,
            Entity::Devices => devices::to_sql_and_params(&plan)?,
            Entity::DeviceGraph => device_graph::to_sql_and_params(&plan)?,
            Entity::GraphDql => graph_dql::to_sql_and_params(&plan)?,
            Entity::Events
            | Entity::SecurityFindings
            | Entity::ScanActivity
            | Entity::DnsActivity => events::to_sql_and_params(&plan)?,
            Entity::BmpEvents => bmp_events::to_sql_and_params(&plan)?,
            Entity::BmpPeerSessions => bmp_peer_sessions::to_sql_and_params(&plan)?,
            Entity::BgpPeers
            | Entity::IgpAdjacencies
            | Entity::BfdSessions
            | Entity::L2vpnServices
            | Entity::Vlans
            | Entity::StpPorts
            | Entity::ArpEntries
            | Entity::FdbEntries
            | Entity::Subnets => routing_l2::to_sql_and_params(&plan)?,
            Entity::HorizonOutages
            | Entity::HorizonBgp
            | Entity::HorizonZombies
            | Entity::HorizonPaths
            | Entity::HorizonIspAccountability => {
                unreachable!("horizon entities require the StarRocks telemetry warehouse")
            }
            Entity::MtrHops => mtr_hops::to_sql_and_params(&plan)?,
            Entity::MtrTraces => mtr_traces::to_sql_and_params(&plan)?,
            Entity::RumBeacons => rum_beacons::to_sql_and_params(&plan)?,
            Entity::AnomalyEpisodes | Entity::AnomalyTransitions => {
                super::anomalies::to_sql_and_params(&plan)?
            }
            Entity::CapacityForecasts => capacity_forecasts::to_sql_and_params(&plan)?,
            Entity::CompositeResults => composite_results::to_sql_and_params(&plan)?,
            Entity::DeclarativeCheckResults => declarative_check_results::to_sql_and_params(&plan)?,
            Entity::FieldSurveySessions
            | Entity::FieldSurveyRasters
            | Entity::FieldSurveyArtifacts
            | Entity::FieldSurveyRfObservations
            | Entity::FieldSurveyPoseSamples
            | Entity::FieldSurveyRfPoseMatches
            | Entity::FieldSurveySpectrumObservations => field_survey::to_sql_and_params(&plan)?,
            Entity::WifiSites
            | Entity::WifiSiteSnapshots
            | Entity::WifiAccessPoints
            | Entity::WifiControllers
            | Entity::WifiRadiusGroups
            | Entity::WifiFleetHistory
            | Entity::WifiSiteReferences => wifi_map::to_sql_and_params(&plan)?,
            Entity::Flows | Entity::AttributedFlows => {
                unreachable!("flows require the StarRocks telemetry warehouse")
            }
            Entity::Interfaces => interfaces::to_sql_and_params(&plan)?,
            Entity::Logs => logs::to_sql_and_params(&plan)?,
            Entity::Gateways => gateways::to_sql_and_params(&plan)?,
            Entity::OtelMetrics => otel_metrics::to_sql_and_params(&plan)?,
            Entity::OtelMetricPoints => otel_metric_points::to_sql_and_params(&plan)?,
            Entity::NetperfMetrics
            | Entity::TimeseriesMetrics
            | Entity::TimeseriesMetricInterfaceHourly
            | Entity::TimeseriesMetricDiskHourly
            | Entity::SnmpMetrics
            | Entity::GnmiMetrics => timeseries_metrics::to_sql_and_params(&plan)?,
            Entity::CpuMetrics
            | Entity::MemoryMetrics
            | Entity::DiskMetrics
            | Entity::ProcessMetrics => super::sysmon::to_sql_and_params(&plan, None, true)?,
            Entity::Services => services::to_sql_and_params(&plan)?,
            Entity::ServiceAvailability | Entity::MonitoredServices | Entity::SloEvaluations => {
                dashboard_service_views::to_sql_and_params(&plan)?
            }
            Entity::Dashboards => return Err(dashboards_refused()),
            Entity::TraceSummaries => trace_summaries::to_sql_and_params(&plan)?,
            Entity::Traces => traces::to_sql_and_params(&plan)?,
            Entity::OtelServices => {
                otel_services::to_sql_and_params(&plan, request.permitted_signals.as_deref())?
            }
            Entity::Alerts => alerts::to_sql_and_params(&plan)?,
            Entity::VirtualizationClusters
            | Entity::VirtualizationHosts
            | Entity::VirtualizationGuests
            | Entity::VirtualizationDatastores
            | Entity::VirtualizationHostDisks
            | Entity::VirtualizationNetworkInterfaces
            | Entity::VirtualizationStorageSystems => virtualization::to_sql_and_params(&plan)?,
            Entity::ThreatIntelMatches => threat_intel_matches::to_sql_and_params(&plan)?,
            Entity::SourceFactDisagreements => source_fact_disagreements::to_sql_and_params(&plan)?,
            Entity::SweepGroups => sweep_groups::to_sql_and_params(&plan)?,
            Entity::SweepProfiles => sweep_profiles::to_sql_and_params(&plan)?,
            Entity::SweepExecutions => sweep_executions::to_sql_and_params(&plan)?,
            Entity::SweepResults => sweep_results::to_sql_and_params(&plan)?,
            Entity::SweepCoverage => sweep_coverage::to_sql_and_params(&plan)?,
            Entity::DeviceSweepOverlap => device_sweep_overlap::to_sql_and_params(&plan)?,
            Entity::BillingAccounts
            | Entity::BillingPeriods
            | Entity::PowerTopology
            | Entity::PowerBillingAccounts
            | Entity::PowerMetrics => accounting::to_sql_and_params(&plan)?,
            Entity::EndpointVulnerabilityAssessments => {
                endpoint_vulnerability_assessments::to_sql_and_params(&plan)?
            }
            Entity::NetworkConfigRevisions
            | Entity::NetworkConfigStanzas
            | Entity::NetworkConfigCompliance
            | Entity::NcmExecutions => ncm::to_sql_and_params(&plan)?,
        }
    };

    // A keyset page's cursor needs the page's last key, which only the
    // executor sees: it reads `pagination.keyset.column` from the last row of a
    // full page and has SRQL sign the next cursor. Keyset paging is
    // forward-only, so there is no previous cursor either.
    let (next_cursor, prev_cursor) = if plan.keyset.is_some() {
        (None, None)
    } else {
        offset_cursors(config, &plan)?
    };

    // Keep executable SQL inside the read model so consumers cannot
    // accidentally run a projection as a plain SQL request.
    let (read_model, sql, params) = match context {
        Some(parser::QueryContext::Resource) => (
            Some(serde_json::json!({
                "kind": "resource_context",
                "version": 1,
                "entity": plan.entity,
                "source": {"sql": sql, "params": params}
            })),
            String::new(),
            Vec::new(),
        ),
        None => (read_model, sql, params),
    };
    Ok(TranslateResponse {
        read_model,
        sql,
        params,
        pagination: PaginationMeta {
            next_cursor,
            prev_cursor,
            limit: Some(plan.limit),
            keyset: plan.keyset.as_ref().map(|keyset| keyset.meta()),
        },
        viz,
    })
}

/// Dashboards carry a per-user visibility policy that this crate cannot apply,
/// so it answers no dashboards query under any entity name. A caller reads them
/// through its own policy-checked search.
pub(super) fn dashboards_refused() -> ServiceError {
    ServiceError::Forbidden("dashboards are not available through SRQL translation".into())
}

fn offset_cursors(
    config: &AppConfig,
    plan: &super::QueryPlan,
) -> Result<(Option<String>, Option<String>)> {
    let next_offset = plan.offset.saturating_add(plan.limit);
    let next_cursor =
        if next_offset <= config.max_cursor_offset || is_exhaustive_profile_query(plan) {
            Some(encode_cursor(next_offset, &config.cursor_secret)?)
        } else {
            None
        };
    let prev_cursor = if plan.offset > 0 {
        Some(encode_cursor(
            plan.offset.saturating_sub(plan.limit),
            &config.cursor_secret,
        )?)
    } else {
        None
    };
    Ok((next_cursor, prev_cursor))
}
