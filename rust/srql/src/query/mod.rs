#[macro_use]
mod filters_common;

mod cagg;
mod counter_rate;
mod engine;
pub mod interface_rates;
mod plan;
mod sql;
pub(crate) mod sql_placeholders;
mod starrocks;
mod translate;
mod types;

mod accounting;
mod addon_statuses;
mod advisory;
mod agents;
mod alerts;
mod anomalies;
mod bmp_events;
mod bmp_peer_sessions;
mod camera_sources;
mod capacity_forecasts;
mod composite_results;
mod dashboard_service_views;
mod declarative_check_results;
mod device_availability_history;
mod device_graph;
mod device_hardware_entities;
mod device_hardware_resources;
mod device_sensors;
mod device_sweep_overlap;
mod devices;
mod downsample;
mod endpoint_inventory_scans;
mod endpoint_package_catalog;
mod endpoint_packages;
mod endpoint_vulnerability_assessments;
mod events;
mod field_survey;
mod fleet;
mod flows;
mod gateways;
mod graph_dql;
mod identity;
mod interfaces;
mod logs;
mod mtr_hops;
mod mtr_traces;
mod ncm;
mod otel_metric_points;
mod otel_metrics;
mod otel_services;
mod provider;
mod public_endpoints;
mod routing_l2;
mod rum_beacons;
mod security_events;
mod services;
mod snmp_history;
mod source_fact_disagreements;
mod stats_common;
mod sweep_coverage;
mod sweep_executions;
mod sweep_groups;
mod sweep_profiles;
mod sweep_results;
mod sysmon;
mod threat_intel_matches;
mod timeseries_metrics;
mod transceivers;
mod trace_summaries;
mod traces;
mod virtualization;
mod viz;
mod websites;
mod wifi_map;

#[cfg(test)]
mod tests;

#[cfg(test)]
pub(crate) use cagg::should_route_to_hourly_cagg;
pub(crate) use cagg::{
    bucket_overlap_clause, cagg_column_for_entity, cagg_table_for_entity,
    hourly_cagg_lower_bound_clause, hourly_cagg_upper_bound_clause, max_time_range_days_for_ast,
    should_route_plan_to_hourly_cagg,
};
pub use engine::QueryEngine;
pub(crate) use filters_common::{
    build_other_rollup_sql, is_negated_membership_op, normalize_mac_value,
};
pub(crate) use plan::build_query_plan;
pub(crate) use plan::is_exhaustive_profile_query;
#[cfg(any(test, debug_assertions))]
pub(crate) use sql::diesel_bind_count;
pub(crate) use sql::{
    bind_sql_param, diesel_sql, max_dollar_placeholder, reconcile_limit_offset_binds, reject_stats,
    shift_dollar_placeholders, validate_stats_alias,
};
pub(crate) use sql_placeholders::rewrite_placeholders;
pub use translate::translate_request;
pub use types::{
    BindParam, KeysetMeta, KeysetPlan, PaginationMeta, QueryDirection, QueryPlan, QueryRequest,
    QueryResponse, TranslateRequest, TranslateResponse,
};

#[cfg(test)]
use crate::{
    config::AppConfig, error::ServiceError, pagination::encode_cursor, parser::Entity,
    time::TimeRange,
};
#[cfg(test)]
use chrono::Duration as ChronoDuration;
