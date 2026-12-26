use super::{
    KeysetPlan, PaginationMeta, QueryPlan, QueryRequest, QueryResponse, TranslateRequest,
    TranslateResponse, addon_statuses, agents, alerts, bmp_events, bmp_peer_sessions,
    build_query_plan, camera_sources, capacity_forecasts, composite_results,
    dashboard_service_views, declarative_check_results, device_availability_history, device_graph,
    device_sweep_overlap, devices, downsample, endpoint_inventory_scans, endpoint_package_catalog,
    endpoint_packages, endpoint_vulnerability_assessments, events, field_survey, gateways,
    graph_dql, identity, interfaces, is_exhaustive_profile_query, logs, mtr_hops, mtr_traces,
    otel_metric_points, otel_metrics, otel_services, public_endpoints, rum_beacons,
    security_events, services, source_fact_disagreements, sweep_coverage, sweep_executions,
    sweep_groups, sweep_profiles, sweep_results, threat_intel_matches, timeseries_metrics,
    trace_summaries, traces, translate_request, virtualization, websites, wifi_map,
};
use crate::{
    config::AppConfig,
    db::PgPool,
    error::{Result, ServiceError},
    pagination::{encode_cursor, encode_keyset_cursor},
    parser::{self, Entity},
};
use std::sync::Arc;
use tracing::error;

#[derive(Clone)]
pub struct QueryEngine {
    pool: PgPool,
    config: Arc<AppConfig>,
}

impl QueryEngine {
    pub fn new(pool: PgPool, config: Arc<AppConfig>) -> Self {
        Self { pool, config }
    }

    pub fn config(&self) -> &AppConfig {
        &self.config
    }

    pub async fn execute_query(&self, request: QueryRequest) -> Result<QueryResponse> {
        let ast = parser::parse(&request.query)?;
        if matches!(ast.entity, Entity::Dashboards) {
            return Err(super::translate::dashboards_refused());
        }
        if matches!(ast.entity, Entity::Cases | Entity::Recommendations) {
            return Err(ServiceError::InvalidRequest(
                "provider reads require a scoped host".into(),
            ));
        }
        let plan = build_query_plan(&self.config, &request, ast)?;

        if super::fleet::is_entity(&plan.entity) {
            return Err(ServiceError::InvalidRequest(
                "fleet queries require the scoped web-ng Ash executor".into(),
            ));
        }

        if matches!(plan.entity, Entity::Flows | Entity::AttributedFlows) {
            return Err(ServiceError::InvalidRequest(
                "flows require the StarRocks telemetry warehouse".into(),
            ));
        }

        if matches!(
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
        }

        let mut conn = self.pool.get().await.map_err(|err| {
            error!(error = ?err, "failed to acquire database connection");
            ServiceError::Internal(anyhow::anyhow!("{err:?}"))
        })?;

        // A `profile_hour_of_week[_peak]` stats query is a profile aggregation, never a
        // downsample — even though its `bucket:1h` clause sets `plan.downsample`. Without
        // this guard it dispatches to `downsample::execute`, which rejects the `timezone`
        // filter the profile route requires, so the query never reaches `execute_stats`
        // where the profile/peak builders live. (Discovered via a real-DB check: the
        // seasonal-disposition `profile_hour_of_week` query failed this way.)
        let is_profile_stats = plan
            .stats
            .as_ref()
            .map(|stats| {
                stats
                    .as_raw()
                    .trim_start()
                    .to_ascii_lowercase()
                    .starts_with("profile_hour_of_week")
            })
            .unwrap_or(false);

        let results = if matches!(plan.entity, Entity::OtelServices) {
            // Ahead of the downsample branch: this entity's access check lives in
            // its own builder, so no other builder may ever run it.
            otel_services::execute(&mut conn, &plan, request.permitted_signals.as_deref()).await?
        } else if plan.downsample.is_some()
            && !is_profile_stats
            && !super::sysmon::is_entity(&plan.entity)
            && !matches!(plan.entity, Entity::CameraSources)
        {
            downsample::execute(&mut conn, &plan).await?
        } else {
            match plan.entity {
                Entity::Agents => agents::execute(&mut conn, &plan).await?,
                Entity::Cases | Entity::Recommendations => unreachable!("scoped provider plan"),
                Entity::AddonFleet | Entity::PluginFleet => {
                    unreachable!("fleet execution requires Ash")
                }
                Entity::AddonStatuses => addon_statuses::execute(&mut conn, &plan).await?,
                Entity::PublicEndpoints => public_endpoints::execute(&mut conn, &plan).await?,
                Entity::CameraSources => {
                    camera_sources::execute(&mut conn, &plan, self.config.camera_scope.as_ref())
                        .await?
                }
                Entity::Websites => websites::execute(&mut conn, &plan).await?,
                Entity::SecurityEvents => security_events::execute(&mut conn, &plan).await?,
                Entity::MergeAudit => identity::merge_audit::execute(&mut conn, &plan).await?,
                Entity::DeviceRevivalAudit => {
                    identity::device_revival_audit::execute(&mut conn, &plan).await?
                }
                Entity::DeviceAvailabilityHistory => {
                    device_availability_history::execute(&mut conn, &plan).await?
                }
                Entity::RumBeacons => rum_beacons::execute(&mut conn, &plan).await?,
                Entity::DeviceIdentifiers => {
                    identity::device_identifiers::execute(&mut conn, &plan).await?
                }
                Entity::IdentityReconciliationRuns => {
                    identity::reconciliation_runs::execute(&mut conn, &plan).await?
                }
                Entity::IdentityEvidenceEdges => {
                    identity::evidence_edges::execute(&mut conn, &plan).await?
                }
                Entity::IdentityDecisions => identity::decisions::execute(&mut conn, &plan).await?,
                Entity::DeduplicationTasks => {
                    identity::deduplication_tasks::execute(&mut conn, &plan).await?
                }
                Entity::EndpointInventoryScans => {
                    endpoint_inventory_scans::execute(&mut conn, &plan).await?
                }
                Entity::EndpointPackageCatalog => {
                    endpoint_package_catalog::execute(&mut conn, &plan).await?
                }
                Entity::EndpointPackages => endpoint_packages::execute(&mut conn, &plan).await?,
                Entity::Devices => devices::execute(&mut conn, &plan).await?,
                Entity::DeviceGraph => {
                    device_graph::execute(&plan, self.config.dgraph_url.as_deref()).await?
                }
                Entity::GraphDql => {
                    graph_dql::execute(&plan, self.config.dgraph_url.as_deref()).await?
                }
                Entity::Events
                | Entity::SecurityFindings
                | Entity::ScanActivity
                | Entity::DnsActivity => events::execute(&mut conn, &plan).await?,
                Entity::BmpEvents => bmp_events::execute(&mut conn, &plan).await?,
                Entity::BmpPeerSessions => bmp_peer_sessions::execute(&mut conn, &plan).await?,
                Entity::HorizonOutages
                | Entity::HorizonBgp
                | Entity::HorizonZombies
                | Entity::HorizonPaths
                | Entity::HorizonIspAccountability => {
                    unreachable!("horizon entities require the StarRocks telemetry warehouse")
                }
                Entity::MtrHops => mtr_hops::execute(&mut conn, &plan).await?,
                Entity::MtrTraces => mtr_traces::execute(&mut conn, &plan).await?,
                Entity::AnomalyEpisodes | Entity::AnomalyTransitions => {
                    super::anomalies::execute(&mut conn, &plan).await?
                }
                Entity::CapacityForecasts => capacity_forecasts::execute(&mut conn, &plan).await?,
                Entity::CompositeResults => composite_results::execute(&mut conn, &plan).await?,
                Entity::DeclarativeCheckResults => {
                    declarative_check_results::execute(&mut conn, &plan).await?
                }
                Entity::FieldSurveySessions
                | Entity::FieldSurveyRasters
                | Entity::FieldSurveyArtifacts
                | Entity::FieldSurveyRfObservations
                | Entity::FieldSurveyPoseSamples
                | Entity::FieldSurveyRfPoseMatches
                | Entity::FieldSurveySpectrumObservations => {
                    field_survey::execute(&mut conn, &plan).await?
                }
                Entity::WifiSites
                | Entity::WifiSiteSnapshots
                | Entity::WifiAccessPoints
                | Entity::WifiControllers
                | Entity::WifiRadiusGroups
                | Entity::WifiFleetHistory
                | Entity::WifiSiteReferences => wifi_map::execute(&mut conn, &plan).await?,
                Entity::Flows | Entity::AttributedFlows => {
                    unreachable!("flows require the StarRocks telemetry warehouse")
                }
                Entity::Interfaces => interfaces::execute(&mut conn, &plan).await?,
                Entity::Logs => logs::execute(&mut conn, &plan).await?,
                Entity::Gateways => gateways::execute(&mut conn, &plan).await?,
                Entity::OtelMetrics => otel_metrics::execute(&mut conn, &plan).await?,
                Entity::OtelMetricPoints => otel_metric_points::execute(&mut conn, &plan).await?,
                Entity::NetperfMetrics
                | Entity::TimeseriesMetrics
                | Entity::TimeseriesMetricInterfaceHourly
                | Entity::TimeseriesMetricDiskHourly
                | Entity::SnmpMetrics => timeseries_metrics::execute(&mut conn, &plan).await?,
                Entity::CpuMetrics
                | Entity::MemoryMetrics
                | Entity::DiskMetrics
                | Entity::ProcessMetrics => super::sysmon::execute(&mut conn, &plan).await?,
                Entity::Services => services::execute(&mut conn, &plan).await?,
                Entity::ServiceAvailability
                | Entity::MonitoredServices
                | Entity::SloEvaluations => {
                    dashboard_service_views::execute(&mut conn, &plan).await?
                }
                Entity::Dashboards => return Err(super::translate::dashboards_refused()),
                Entity::TraceSummaries => trace_summaries::execute(&mut conn, &plan).await?,
                Entity::Traces => traces::execute(&mut conn, &plan).await?,
                Entity::OtelServices => {
                    otel_services::execute(&mut conn, &plan, request.permitted_signals.as_deref())
                        .await?
                }
                Entity::Alerts => alerts::execute(&mut conn, &plan).await?,
                Entity::VirtualizationClusters
                | Entity::VirtualizationHosts
                | Entity::VirtualizationGuests
                | Entity::VirtualizationDatastores
                | Entity::VirtualizationHostDisks
                | Entity::VirtualizationNetworkInterfaces
                | Entity::VirtualizationStorageSystems => {
                    virtualization::execute(&mut conn, &plan).await?
                }
                Entity::ThreatIntelMatches => {
                    threat_intel_matches::execute(&mut conn, &plan).await?
                }
                Entity::SourceFactDisagreements => {
                    source_fact_disagreements::execute(&mut conn, &plan).await?
                }
                Entity::SweepGroups => sweep_groups::execute(&mut conn, &plan).await?,
                Entity::SweepProfiles => sweep_profiles::execute(&mut conn, &plan).await?,
                Entity::SweepExecutions => sweep_executions::execute(&mut conn, &plan).await?,
                Entity::SweepResults => sweep_results::execute(&mut conn, &plan).await?,
                Entity::SweepCoverage => sweep_coverage::execute(&mut conn, &plan).await?,
                Entity::DeviceSweepOverlap => {
                    device_sweep_overlap::execute(&mut conn, &plan).await?
                }
                Entity::EndpointVulnerabilityAssessments => {
                    endpoint_vulnerability_assessments::execute(&mut conn, &plan).await?
                }
            }
        };

        self.finish_response(&plan, results)
    }

    fn finish_response(
        &self,
        plan: &QueryPlan,
        mut results: Vec<serde_json::Value>,
    ) -> Result<QueryResponse> {
        let pagination = self.build_pagination(plan, &results)?;
        self.config
            .redaction_policy
            .redact_results_for_entity(&plan.entity, &mut results);
        Ok(QueryResponse {
            results,
            pagination,
            error: None,
        })
    }

    pub async fn translate(&self, request: TranslateRequest) -> Result<TranslateResponse> {
        translate_request(self.config(), QueryRequest::from(request))
    }

    fn build_pagination(
        &self,
        plan: &QueryPlan,
        results: &[serde_json::Value],
    ) -> Result<PaginationMeta> {
        if let Some(keyset) = &plan.keyset {
            return keyset_pagination(&self.config, plan, keyset, results);
        }

        let fetched = results.len() as i64;
        let next_offset = plan.offset.saturating_add(plan.limit);
        let next_cursor = if fetched >= plan.limit {
            // Share the profile classification with cursor decoding and translation;
            // see is_exhaustive_profile_query for the pagination contract.
            if next_offset > self.config.max_cursor_offset && !is_exhaustive_profile_query(plan) {
                return Err(ServiceError::InvalidRequest(format!(
                    "query pagination reached the configured cursor limit of {} rows; narrow the query or raise srql_max_cursor_offset",
                    self.config.max_cursor_offset
                )));
            }

            Some(encode_cursor(next_offset, &self.config.cursor_secret)?)
        } else {
            None
        };

        let prev_cursor = if plan.offset > 0 {
            let prev = plan.offset.saturating_sub(plan.limit);
            Some(encode_cursor(prev, &self.config.cursor_secret)?)
        } else {
            None
        };

        Ok(PaginationMeta {
            next_cursor,
            prev_cursor,
            limit: Some(plan.limit),
            keyset: None,
        })
    }
}

/// Mints the next keyset cursor from the last row of a full page. A short page
/// ends the walk. There is no offset ceiling and no previous cursor.
pub(super) fn keyset_pagination(
    config: &AppConfig,
    plan: &QueryPlan,
    keyset: &KeysetPlan,
    results: &[serde_json::Value],
) -> Result<PaginationMeta> {
    let next_cursor = match results.last() {
        Some(last) if results.len() as i64 >= plan.limit => {
            let key = last
                .get(keyset.column)
                .and_then(serde_json::Value::as_str)
                .ok_or_else(|| {
                    ServiceError::Internal(anyhow::anyhow!(
                        "keyset page row has no {} value",
                        keyset.column
                    ))
                })?;
            Some(encode_keyset_cursor(
                keyset.entity,
                keyset.column,
                keyset.direction,
                key,
                &config.cursor_secret,
            )?)
        }
        _ => None,
    };

    Ok(PaginationMeta {
        next_cursor,
        prev_cursor: None,
        limit: Some(plan.limit),
        keyset: Some(keyset.meta()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        parser::{Entity, StatsSpec},
        query::QueryPlan,
    };

    fn plan(stats: &str) -> QueryPlan {
        QueryPlan {
            entity: Entity::TimeseriesMetrics,
            filters: Vec::new(),
            order: Vec::new(),
            limit: 50_000,
            offset: 100_000,
            time_range: None,
            stats: Some(StatsSpec::from_raw(stats)),
            downsample: None,
            rollup_stats: None,
            other: false,
            include_deleted: false,
            exhaustive_window: false,
            keyset: None,
        }
    }

    #[test]
    fn full_hour_of_week_profiles_are_exempt_from_the_generic_cursor_cap() {
        assert!(is_exhaustive_profile_query(&plan(
            "profile_hour_of_week_full(value)"
        )));
    }

    #[test]
    fn ordinary_queries_remain_cursor_capped() {
        assert!(!is_exhaustive_profile_query(&plan("avg(value)")));
    }

    #[tokio::test]
    async fn keyset_cursor_is_minted_from_unredacted_rows() {
        let url = "postgres://unused@127.0.0.1:1/db".to_string();
        let config = AppConfig {
            redaction_policy: crate::redaction::RedactionPolicy::with_extra_keys(["uid"]),
            ..AppConfig::embedded(url.clone())
        };
        let engine = QueryEngine::new(crate::db::lazy_test_pool(&url), Arc::new(config));
        let request = QueryRequest {
            query: "in:agents sort:uid:desc".to_string(),
            limit: Some(2),
            cursor: None,
            direction: crate::query::QueryDirection::Next,
            mode: None,
            permitted_signals: None,
        };
        let ast = parser::parse(&request.query).unwrap();
        let mut plan = build_query_plan(engine.config(), &request, ast).unwrap();
        plan.entity = Entity::Logs;

        let rows = vec![
            serde_json::json!({ "uid": "agent-b" }),
            serde_json::json!({ "uid": "agent-a" }),
        ];
        let response = engine.finish_response(&plan, rows).unwrap();

        assert_eq!(response.results[1]["uid"], "[REDACTED]");
        let cursor = response.pagination.next_cursor.expect("full page cursor");
        let decoded =
            crate::pagination::decode_position(&cursor, &engine.config().cursor_secret, 0).unwrap();
        match decoded {
            crate::pagination::CursorPosition::Keyset(position) => {
                assert_eq!(position.key, "agent-a");
            }
            other => panic!("expected keyset position, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn provider_reads_reject_standalone_execution() {
        let url = "postgres://unused@127.0.0.1:1/db".to_string();
        let engine = QueryEngine::new(
            crate::db::lazy_test_pool(&url),
            Arc::new(AppConfig::embedded(url)),
        );
        for query in [
            "in:cases case_id:0001",
            "in:cases history:true case_id:0001",
            "in:recommendations status:open time:last_24h",
        ] {
            let request = QueryRequest {
                query: query.to_string(),
                limit: None,
                cursor: Some("opaque-host-cursor".to_string()),
                direction: crate::query::QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            };
            let err = engine
                .execute_query(request)
                .await
                .expect_err("standalone provider execution must be rejected");
            assert!(
                matches!(
                    err,
                    ServiceError::InvalidRequest(ref msg)
                        if msg.contains("provider reads require a scoped host")
                ),
                "unexpected error for {query}: {err:?}"
            );
        }
    }
}
