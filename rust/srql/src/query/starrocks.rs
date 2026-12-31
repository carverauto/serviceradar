use super::flows::normalize_cidr_literal;
use super::{PaginationMeta, QueryPlan, TranslateResponse, types::BindParam};
use crate::{
    config::TraceSummaryRead,
    error::{Result, ServiceError},
    parser::{Entity, Filter, OrderDirection},
};
use chrono::{SecondsFormat, Timelike, Utc};
use flow_spread::FlowSpread;
use std::borrow::Cow;

mod bmp_events;
mod device_availability_history;
mod flow_filters;
mod flow_spread;
mod horizon;
mod hourly_metrics;
mod mtr;
mod otel_metrics;
mod rum_beacons;
mod traces;

/// Compile an authorized SRQL plan to StarRocks SQL.
///
/// Unsupported shapes return a capability error instead of silently falling
/// back to PostgreSQL. `trace_summaries` is core's horizon and trace layout;
/// trace summary queries are refused without it.
pub fn translate(
    plan: &QueryPlan,
    database: &str,
    trace_summaries: Option<TraceSummaryRead>,
) -> Result<TranslateResponse> {
    translate_inner(plan, database, true, trace_summaries)
}

/// Compile an authorized SRQL plan to StarRocks SQL without hourly rollups.
///
/// The Elixir rollup-freshness gate selects this entry point when an hourly
/// materialized view is stale: the query reads the StarRocks raw table
/// instead, never CNPG.
pub fn translate_raw(
    plan: &QueryPlan,
    database: &str,
    trace_summaries: Option<TraceSummaryRead>,
) -> Result<TranslateResponse> {
    translate_inner(plan, database, false, trace_summaries)
}

fn translate_inner(
    plan: &QueryPlan,
    database: &str,
    allow_rollup: bool,
    trace_summaries: Option<TraceSummaryRead>,
) -> Result<TranslateResponse> {
    if matches!(
        plan.entity,
        Entity::TimeseriesMetricInterfaceHourly | Entity::TimeseriesMetricDiskHourly
    ) {
        return hourly_metrics::translate(plan, database, allow_rollup);
    }
    if super::sysmon::is_entity(&plan.entity) {
        let (sql, params) = super::sysmon::to_sql_and_params(plan, Some(database), allow_rollup)?;
        return Ok(TranslateResponse {
            read_model: None,
            sql,
            params,
            pagination: PaginationMeta {
                next_cursor: None,
                prev_cursor: None,
                limit: Some(plan.limit),
                keyset: None,
            },
            viz: super::viz::meta_for_plan(plan),
        });
    }
    // MTR follows the CNPG MTR builders; `mtr_hops` stats whose whole shape
    // the hourly hop rollup can re-aggregate read it unless the freshness gate
    // asked for the raw table (`allow_rollup` false).
    if matches!(plan.entity, Entity::MtrHops | Entity::MtrTraces) {
        return mtr::translate(plan, database, allow_rollup);
    }
    // OTel metrics likewise have no rollup and answer the CNPG builders' own
    // count-only stats grammar.
    if matches!(plan.entity, Entity::OtelMetrics | Entity::OtelMetricPoints) {
        return otel_metrics::translate(plan, database);
    }
    // Spans and trace summaries likewise follow their CNPG builders; span
    // rollups read `traces_stats_5m`/`spans_red_1h` unless the freshness gate
    // asked for the raw table (`allow_rollup` false).
    if matches!(plan.entity, Entity::Traces | Entity::TraceSummaries) {
        return traces::translate(plan, database, allow_rollup, trace_summaries);
    }
    // BMP routing events are a row listing with no rollup and no stats; the
    // dialect answers the same queries the CNPG `bmp_events` builder answers.
    if matches!(plan.entity, Entity::BmpEvents) {
        return bmp_events::translate(plan, database);
    }
    // The merged device availability history is likewise a row listing; the
    // dialect answers the queries the CNPG builder answers.
    if matches!(plan.entity, Entity::DeviceAvailabilityHistory) {
        return device_availability_history::translate(plan, database);
    }
    if matches!(plan.entity, Entity::RumBeacons) {
        return rum_beacons::translate(plan, database);
    }
    if matches!(
        plan.entity,
        Entity::HorizonOutages
            | Entity::HorizonBgp
            | Entity::HorizonZombies
            | Entity::HorizonPaths
            | Entity::HorizonIspAccountability
    ) {
        return horizon::translate(plan, database);
    }
    match dataset_for(&plan.entity) {
        Some(dataset) => {
            refuse_unimplemented_features(plan)?;
            if let Some(kind) = rollup_stats_kind(plan) {
                return rollup_stats_sql(plan, dataset, database, kind);
            }
            dataset_sql(plan, dataset, database, allow_rollup)
        }
        None => Err(ServiceError::NotImplemented(format!(
            "starrocks_unsupported_entity: {:?}",
            plan.entity
        ))),
    }
}

#[derive(Clone, Copy)]
struct Dataset {
    raw_table: &'static str,
    time_column: &'static str,
    scope: Option<&'static str>,
    hourly: Option<HourlyRollup>,
}

/// An hourly materialized view (priv/starrocks/0017) a bucketed query may read
/// instead of the raw table. `dimensions` is every column the view groups by
/// besides `bucket` and its partition column `day`, so a filter or series
/// outside that list has no equivalent there.
#[derive(Clone, Copy)]
struct HourlyRollup {
    table: &'static str,
    dimensions: &'static [&'static str],
}

const HOURLY_ROLLUP_GRAIN_SECONDS: i64 = 3600;

const FLOW_HOURLY: HourlyRollup = HourlyRollup {
    table: "ocsf_network_activity_hourly",
    dimensions: &[],
};

const METRIC_HOURLY: HourlyRollup = HourlyRollup {
    table: "timeseries_metrics_hourly",
    dimensions: &["device_id", "metric_type", "metric_name"],
};

/// `timeseries_metrics` and `events` are each one physical table holding
/// several families, exactly as they are on CNPG, so an entity scoped to one
/// family carries that family's `scope` predicate.
fn dataset_for(entity: &Entity) -> Option<Dataset> {
    match entity {
        Entity::Flows => Some(Dataset {
            raw_table: "ocsf_network_activity",
            time_column: "time",
            scope: None,
            hourly: Some(FLOW_HOURLY),
        }),
        // The flow rollup groups by bucket alone, so it cannot carry the
        // attributed-flow discriminator and never serves this entity.
        Entity::AttributedFlows => Some(Dataset {
            raw_table: "ocsf_network_activity",
            time_column: "time",
            scope: Some(ATTRIBUTED_FLOW_SCOPE),
            hourly: None,
        }),
        Entity::TimeseriesMetrics => Some(Dataset {
            raw_table: "timeseries_metrics",
            time_column: "timestamp",
            scope: None,
            hourly: Some(METRIC_HOURLY),
        }),
        Entity::SnmpMetrics => Some(Dataset {
            raw_table: "timeseries_metrics",
            time_column: "timestamp",
            scope: Some(SNMP_METRIC_SCOPE),
            hourly: Some(METRIC_HOURLY),
        }),
        Entity::GnmiMetrics => Some(Dataset {
            raw_table: "timeseries_metrics",
            time_column: "timestamp",
            scope: Some(GNMI_METRIC_SCOPE),
            hourly: Some(METRIC_HOURLY),
        }),
        Entity::NetperfMetrics => Some(Dataset {
            raw_table: "timeseries_metrics",
            time_column: "timestamp",
            scope: Some(RPERF_METRIC_TYPE_SCOPE),
            hourly: Some(METRIC_HOURLY),
        }),
        Entity::PowerMetrics => Some(Dataset {
            raw_table: "timeseries_metrics",
            time_column: "timestamp",
            scope: Some(POWER_METRIC_SCOPE),
            hourly: None,
        }),
        Entity::Logs => Some(Dataset {
            raw_table: "logs",
            time_column: "timestamp",
            scope: None,
            hourly: None,
        }),
        Entity::Events => Some(Dataset {
            raw_table: "events",
            time_column: "time",
            scope: None,
            hourly: None,
        }),
        Entity::SecurityFindings => Some(Dataset {
            raw_table: "events",
            time_column: "time",
            scope: Some(SECURITY_FINDINGS_SCOPE),
            hourly: None,
        }),
        Entity::ScanActivity => Some(Dataset {
            raw_table: "events",
            time_column: "time",
            scope: Some(SCAN_ACTIVITY_SCOPE),
            hourly: None,
        }),
        Entity::DnsActivity => Some(Dataset {
            raw_table: "events",
            time_column: "time",
            scope: Some(DNS_ACTIVITY_SCOPE),
            hourly: None,
        }),
        _ => None,
    }
}

// Mirrors the CNPG ocsf_payload discriminator in query/flows/expressions.rs:
// attributed_flows is a strict SUBSET of flows, not a projection of it.
const ATTRIBUTED_FLOW_SCOPE: &str = "event_type = 'attributed_flow'";

const SNMP_METRIC_SCOPE: &str = "metric_type = 'snmp'";
const GNMI_METRIC_SCOPE: &str = "metric_type = 'gnmi'";
const RPERF_METRIC_TYPE_SCOPE: &str = "metric_type = 'rperf'";
const POWER_METRIC_SCOPE: &str = "metric_type = 'snmp' AND (metric_name LIKE 'ups%' OR metric_name LIKE 'rPDU%' OR metric_name LIKE 'xups%' OR metric_name LIKE 'lgpPwr%' OR metric_name LIKE 'raritan%' OR get_json_string(metadata, '$.telemetry_class') = 'power')";

// Mirrors the CNPG ocsf_events discriminators in query/events/query.rs.
const SECURITY_FINDINGS_SCOPE: &str = "category_uid = 2";
const SCAN_ACTIVITY_SCOPE: &str = "class_uid = 6007 AND category_uid = 6";
const DNS_ACTIVITY_SCOPE: &str = "class_uid = 4003 AND category_uid = 4";

const FLOW_PROTOCOL_GROUP_SQL: &str =
    "CASE WHEN protocol_num = 6 THEN 'tcp' WHEN protocol_num = 17 THEN 'udp' ELSE 'other' END";
const FLOW_BYTES_TOTAL_SQL: &str =
    "COALESCE(bytes_total, COALESCE(bytes_in, 0) + COALESCE(bytes_out, 0))";
const FLOW_PACKETS_TOTAL_SQL: &str =
    "COALESCE(packets_total, COALESCE(packets_in, 0) + COALESCE(packets_out, 0))";
const FLOW_ROW_FIELDS: &[&str] = &[
    "id",
    "time",
    "device_uid",
    "src_endpoint_ip",
    "dst_endpoint_ip",
    "src_endpoint_port",
    "dst_endpoint_port",
    "protocol_num",
    "protocol_name",
    "protocol_group",
    "bytes_total",
    "packets_total",
    "bytes_in",
    "bytes_out",
    "packets_in",
    "packets_out",
    "sampling_rate",
    "direction_label",
    "sampler_address",
    "flow_source",
    "dst_service_label",
    "app",
    "src_as_number",
    "dst_as_number",
    "tcp_flags",
    "input_snmp",
    "output_snmp",
    "start_time",
    "end_time",
    "partition",
    "agent_id",
    "pid",
    "uid",
    "comm",
    "cmdline",
    "container_id",
    "workload_identity",
    "public_endpoint",
    "attribution_status",
];

// `device_uid` and `sampler_address` also exist on netflow_interface_cache, so
// an unqualified row projection is ambiguous the moment that join is present.
fn flow_row_select(plan: &QueryPlan) -> Result<String> {
    let mut parts = Vec::with_capacity(FLOW_ROW_FIELDS.len());
    for field in FLOW_ROW_FIELDS {
        let expr = field_sql(plan, field)?;
        // `partition` is reserved in StarRocks and is only accepted quoted.
        let alias = if *field == "partition" {
            "`partition`"
        } else {
            field
        };
        if expr == alias {
            parts.push(expr);
        } else {
            parts.push(format!("{expr} AS {alias}"));
        }
    }
    Ok(parts.join(", "))
}

fn dataset_sql(
    plan: &QueryPlan,
    dataset: Dataset,
    database: &str,
    allow_rollup: bool,
) -> Result<TranslateResponse> {
    // A `profile_hour_of_week[_peak]` query carries a bucket clause but is a
    // profile aggregation, not a downsample, and it owns its own WHERE because
    // `timezone:` steers the profile rather than filtering a column.
    if is_profile_stats(plan) {
        return profile_sql(plan, dataset, database, allow_rollup);
    }

    let joins = catalog_joins(plan, dataset)?;
    let direction = plan_mentions(plan, &["direction"]);
    let cidr_groups = flow_cidr_groups(plan)?;
    let derived = direction || filters_on_flow_cidr(plan) || !cidr_groups.is_empty();
    let hour_grained = if joins.is_empty() && !derived {
        hourly_rollup(plan, dataset)
    } else {
        None
    };
    let rollup = if allow_rollup { hour_grained } else { None };
    let time_column = match rollup {
        Some(_) => "bucket",
        None => dataset.time_column,
    };
    let qualified = format!(
        "{database}.{}",
        rollup.map_or(dataset.raw_table, |rollup| rollup.table)
    );
    let from = if derived {
        let base = if direction {
            direction_source(&qualified)
        } else {
            ip_hex_source(&qualified)
        };
        let base = cidr_label_source(base, &cidr_groups);
        if joins.is_empty() {
            format!("{base} AS f")
        } else {
            from_with_catalog_joins(&base, &joins)
        }
    } else {
        from_with_catalog_joins(&qualified, &joins)
    };
    let qualify_flow = derived || !joins.is_empty();
    let window = window_bounds(plan, hour_grained.is_some());
    let (mut where_sql, params) = time_predicate(time_column, qualify_flow, window);
    let spread = match rollup {
        Some(_) => None,
        None => flow_spread(
            plan,
            dataset,
            hour_grained.is_some(),
            &time_column_sql(time_column, qualify_flow),
            window.0,
        )?,
    };
    let from = match spread.as_ref() {
        Some(spread) => format!("{from}{}", spread.lateral()),
        None => from,
    };
    if let Some(scope) = dataset.scope {
        where_sql.push_str(&format!(" AND ({scope})"));
    }
    for predicate in filter_predicates(plan, dataset)? {
        where_sql.push_str(" AND ");
        where_sql.push_str(&predicate);
    }
    if let Some(downsample) = plan.downsample.as_ref() {
        let sql = downsample_sql(
            plan,
            dataset,
            downsample,
            &from,
            &where_sql,
            time_column,
            match rollup {
                Some(rollup) => RowSource::Rollup(rollup),
                None => RowSource::Raw(spread.as_ref()),
            },
        )?;
        return Ok(TranslateResponse {
            read_model: None,
            sql,
            params,
            pagination: PaginationMeta {
                next_cursor: None,
                prev_cursor: None,
                limit: Some(plan.limit),
                keyset: None,
            },
            viz: None,
        });
    }
    let (select, group) = stats_select(plan, dataset, spread.as_ref())?;
    let order = order_sql(plan, time_column)?;
    let sql = if plan.other {
        other_rollup_sql(
            plan,
            &format!("SELECT {select} FROM {from}{where_sql}{group}"),
            &order,
        )?
    } else if plan.stats.is_none() && matches!(dataset.raw_table, "events" | "logs") {
        document_rows_sql(plan, &qualified, time_column, &where_sql, &order, window)
    } else {
        format!(
            "SELECT {select} FROM {from}{where_sql}{group}{order} LIMIT {limit} OFFSET {offset}",
            limit = plan.limit.max(1),
            offset = plan.offset.max(0)
        )
    };

    Ok(TranslateResponse {
        read_model: None,
        sql,
        params,
        pagination: PaginationMeta {
            next_cursor: None,
            prev_cursor: None,
            limit: Some(plan.limit),
            keyset: None,
        },
        viz: None,
    })
}

/// An `events` or `logs` row listing, late-materialized. Both tables carry JSON
/// document columns of up to 1 MiB each (an event's metadata, unmapped, device,
/// observables, actor, src_endpoint and dst_endpoint; a log's attributes,
/// resource_attributes and scope_attributes) and the producer's raw payload or
/// body, so a plain `SELECT * ... ORDER BY time DESC LIMIT n` makes the
/// TOP-N sort carry every full-width row in the window: on a busy window that is
/// gigabytes scanned and enough sort memory to exceed the compute node's query
/// limit. Ranking only the primary key, id and time, and then joining back for the
/// page's own rows reads the documents for `n` rows instead.
///
/// The key columns are renamed inside the subquery so the outer `ORDER BY`,
/// which repeats the plan's own order terms unqualified, can only resolve to
/// `e`, and the output is exactly `e.*` -- the same columns, in the same order,
/// that `SELECT *` returned. The outer window predicate restates the inner one
/// so the join's probe side is partition-pruned too.
fn document_rows_sql(
    plan: &QueryPlan,
    table: &str,
    time_column: &str,
    where_sql: &str,
    order: &str,
    window: (chrono::DateTime<Utc>, chrono::DateTime<Utc>),
) -> String {
    let outer_window = window_sql(&format!("e.`{time_column}`"), window);
    format!(
        "SELECT e.* FROM {table} AS e \
         JOIN (SELECT id AS page_id, `{time_column}` AS page_time FROM {table}{where_sql}{order} \
         LIMIT {limit} OFFSET {offset}) AS page \
         ON e.id = page.page_id AND e.`{time_column}` = page.page_time \
         WHERE {outer_window}{order}",
        limit = plan.limit.max(1),
        offset = plan.offset.max(0)
    )
}

/// A plan feature this dialect has no translation for is an error, never a
/// no-op. `rollup_stats:` used to be dropped here: the query compiled to
/// `SELECT *`, and the stat cards read their counters off a raw row as zeros
/// inside an `{:ok, ...}` response. Anything the compile below does not consume
/// is refused by name instead, so the caller sees a failure rather than a
/// wrong answer.
///
/// `include_deleted` is not refused: only the device inventory has tombstones
/// (`query/devices.rs`), no warehouse dataset does, and CNPG ignores it for
/// these entities too, so dropping it cannot change a result.
///
/// `other:true` is implemented, not refused, where CNPG implements it: grouped
/// flow and metric stats (`other_rollup_sql`). Flows are read from the
/// warehouse alone and the NetFlow Sankey always asks for the tail, so a
/// refusal there is a blank chart with no other backend to fall back to. It
/// stays refused for every other dataset and for the shapes that have no
/// top-N to take a tail of.
fn refuse_unimplemented_features(plan: &QueryPlan) -> Result<()> {
    if plan.other {
        let dataset = dataset_for(&plan.entity).map(|dataset| dataset.raw_table);
        if !matches!(
            dataset,
            Some("ocsf_network_activity" | "timeseries_metrics")
        ) {
            return Err(ServiceError::InvalidRequest(
                "other:true is currently supported only for flow or timeseries stats".into(),
            ));
        }
        if plan.downsample.is_some() || stats_group_by(plan.stats.as_ref()).is_none() {
            return Err(ServiceError::InvalidRequest(
                "other:true requires a grouped stats query".into(),
            ));
        }
    }
    let Some(kind) = rollup_stats_kind(plan) else {
        return Ok(());
    };
    if !matches!(
        (&plan.entity, kind),
        (Entity::Logs, "severity") | (Entity::Events, "anomaly_findings")
    ) {
        return Err(ServiceError::InvalidRequest(format!(
            "StarRocks does not implement rollup_stats:{kind} for {:?}",
            plan.entity
        )));
    }
    // A rollup is one fixed aggregate. CNPG answers it before it looks at
    // anything else in the plan; here a clause that cannot shape the answer is
    // refused rather than dropped.
    for (present, clause) in [
        (plan.stats.is_some(), "stats:"),
        (plan.downsample.is_some(), "bucket:"),
    ] {
        if present {
            return Err(ServiceError::InvalidRequest(format!(
                "StarRocks rollup_stats:{kind} cannot be combined with {clause}"
            )));
        }
    }
    Ok(())
}

/// `other:true`: the top `limit` groups, then one row folding the rest, as
/// `build_other_rollup_sql` writes it for CNPG. Groups are ranked by the
/// query's own sort with every group key as an ascending tie-break, so the cut
/// is deterministic; the tail row carries NULL group keys, the sum of each
/// aggregate over the groups it folds, and `__other__` set, and it is absent
/// when nothing is left over. Only sum and count re-aggregate by summing, so
/// those are the only aggregates either backend accepts here, and `offset` is
/// not part of the cut on either.
fn other_rollup_sql(plan: &QueryPlan, grouped: &str, order: &str) -> Result<String> {
    let stats = plan.stats.as_ref().ok_or_else(|| {
        ServiceError::InvalidRequest("other:true requires a grouped stats query".into())
    })?;
    let mut aggregates = Vec::new();
    for agg in parse_aggregations(stats)? {
        if !matches!(agg.function.to_ascii_lowercase().as_str(), "sum" | "count") {
            return Err(ServiceError::InvalidRequest(
                "other:true currently supports only sum(...) and count(...) aggregations".into(),
            ));
        }
        aggregates.push(agg.alias);
    }
    let groups = stats_group_aliases(plan);
    let mut rank = order
        .strip_prefix(" ORDER BY ")
        .map(|terms| vec![terms.to_string()])
        .ok_or_else(|| {
            ServiceError::InvalidRequest("other:true requires an explicit sort".into())
        })?;
    for group in &groups {
        if !plan
            .order
            .iter()
            .any(|order| stats_group_column(plan, &order.field) == *group)
        {
            rank.push(format!("{group} ASC"));
        }
    }
    let limit = plan.limit.max(1);
    let columns = aggregates
        .iter()
        .map(|alias| alias.to_string())
        .chain(groups.iter().cloned())
        .collect::<Vec<_>>()
        .join(", ");
    let tail = aggregates
        .iter()
        .map(|alias| format!("COALESCE(SUM({alias}), 0) AS {alias}"))
        .chain(groups.iter().map(|group| format!("NULL AS {group}")))
        .collect::<Vec<_>>()
        .join(", ");
    Ok(format!(
        "WITH grouped AS ({grouped}), ranked AS (SELECT grouped.*, ROW_NUMBER() OVER (ORDER BY {rank}) AS rn FROM grouped) SELECT {columns}, `__other__` FROM (SELECT rn AS sort_rn, {columns}, FALSE AS `__other__` FROM ranked WHERE rn <= {limit} UNION ALL SELECT {tail_rn} AS sort_rn, {tail}, TRUE AS `__other__` FROM ranked WHERE rn > {limit} HAVING COUNT(*) > 0) final ORDER BY sort_rn",
        rank = rank.join(", "),
        tail_rn = limit + 1,
    ))
}

fn rollup_stats_kind(plan: &QueryPlan) -> Option<&str> {
    plan.rollup_stats
        .as_deref()
        .map(str::trim)
        .filter(|kind| !kind.is_empty())
}

/// CNPG answers these from continuous aggregates and hands back one `payload`
/// jsonb, which the SRQL response unwraps into a single result map. A
/// warehouse result is already one map per row keyed by column name, so the
/// same counters are emitted as plain columns under the payload's key names;
/// `Stats.Extract` reads the identical `results` shape from either backend.
fn rollup_stats_sql(
    plan: &QueryPlan,
    dataset: Dataset,
    database: &str,
    kind: &str,
) -> Result<TranslateResponse> {
    let table = format!("{database}.{}", dataset.raw_table);
    let (where_sql, params) =
        time_predicate(dataset.time_column, false, window_bounds(plan, false));
    let sql = match (&plan.entity, kind) {
        (Entity::Logs, "severity") => logs_severity_rollup_sql(plan, &table, &where_sql)?,
        (Entity::Events, "anomaly_findings") => {
            events_anomaly_findings_rollup_sql(plan, &table, &where_sql)?
        }
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "StarRocks does not implement rollup_stats:{kind} for {:?}",
                plan.entity
            )));
        }
    };
    Ok(TranslateResponse {
        read_model: None,
        sql,
        params,
        pagination: PaginationMeta {
            next_cursor: None,
            prev_cursor: None,
            limit: Some(plan.limit),
            keyset: None,
        },
        viz: None,
    })
}

// platform.serviceradar_log_severity_bucket, the classifier behind the
// logs_severity_stats_5m aggregate: recognized severity text decides the
// bucket, and the OTEL severity number only speaks for a row whose text is
// absent or unrecognized. `critical` is an error, not a fatal.
const LOG_SEVERITY_BUCKETS: &[(&str, &[&str], (i32, i32))] = &[
    (
        "fatal",
        &[
            "fatal",
            "emergency",
            "alert",
            "severity_number_fatal",
            "severity_number_fatal2",
            "severity_number_fatal3",
            "severity_number_fatal4",
        ],
        (21, 24),
    ),
    (
        "error",
        &[
            "error",
            "err",
            "critical",
            "severity_number_error",
            "severity_number_error2",
            "severity_number_error3",
            "severity_number_error4",
        ],
        (17, 20),
    ),
    (
        "warning",
        &[
            "warning",
            "warn",
            "severity_number_warn",
            "severity_number_warn2",
            "severity_number_warn3",
            "severity_number_warn4",
        ],
        (13, 16),
    ),
    (
        "info",
        &[
            "info",
            "information",
            "informational",
            "notice",
            "severity_number_info",
            "severity_number_info2",
            "severity_number_info3",
            "severity_number_info4",
        ],
        (9, 12),
    ),
    (
        "debug",
        &[
            "debug",
            "trace",
            "severity_number_debug",
            "severity_number_debug2",
            "severity_number_debug3",
            "severity_number_debug4",
            "severity_number_trace",
            "severity_number_trace2",
            "severity_number_trace3",
            "severity_number_trace4",
        ],
        (1, 8),
    ),
];

fn log_severity_bucket_sql() -> String {
    let mut arms = String::new();
    for (bucket, texts, _) in LOG_SEVERITY_BUCKETS {
        arms.push_str(&format!(
            " WHEN LOWER(COALESCE(severity_text, '')) IN ({}) THEN '{bucket}'",
            literal_list(texts.iter().copied())
        ));
    }
    for (bucket, _, (low, high)) in LOG_SEVERITY_BUCKETS {
        arms.push_str(&format!(
            " WHEN severity_number BETWEEN {low} AND {high} THEN '{bucket}'"
        ));
    }
    format!("CASE{arms} ELSE NULL END")
}

fn literal_list<'a>(values: impl Iterator<Item = &'a str>) -> String {
    values.map(sql_literal).collect::<Vec<_>>().join(", ")
}

/// `rollup_stats:severity`, computed from the raw log rows. The aggregate it
/// mirrors groups by service_name alone, so that is the only filter either
/// backend accepts here.
fn logs_severity_rollup_sql(plan: &QueryPlan, table: &str, where_sql: &str) -> Result<String> {
    let mut where_sql = where_sql.to_string();
    for filter in &plan.filters {
        match filter.field.as_str() {
            "service_name" | "service" => {
                where_sql.push_str(" AND ");
                where_sql.push_str(&text_filter_sql("service_name", filter, false)?);
            }
            other => {
                return Err(ServiceError::InvalidRequest(format!(
                    "rollup_stats:severity only supports service_name filter, got: '{other}'"
                )));
            }
        }
    }
    let counters = LOG_SEVERITY_BUCKETS
        .iter()
        .map(|(bucket, _, _)| {
            format!("COUNT(CASE WHEN severity_bucket = '{bucket}' THEN 1 END) AS `{bucket}`")
        })
        .collect::<Vec<_>>()
        .join(", ");
    Ok(format!(
        "SELECT COUNT(*) AS `total`, {counters} FROM (SELECT {} AS severity_bucket FROM {table}{where_sql}) s",
        log_severity_bucket_sql()
    ))
}

/// A text comparison as CNPG writes one: equality and lists are exact, LIKE is
/// ILIKE. `keep_null` is the difference between its two callers. An ordinary
/// column filter (`apply_text_filter!`) keeps a NULL row under every negation,
/// `col IS NULL OR col <> v`; the severity rollup's own clause builder
/// (query/logs/rollup.rs) does not.
fn text_filter_sql(column: &str, filter: &Filter, keep_null: bool) -> Result<String> {
    use crate::parser::FilterOp;
    let negation = |predicate: String| {
        if keep_null {
            format!("({column} IS NULL OR {predicate})")
        } else {
            predicate
        }
    };
    Ok(match filter.op {
        FilterOp::Eq => format!("{column} = {}", sql_literal(filter.value.as_scalar()?)),
        FilterOp::NotEq => negation(format!(
            "{column} != {}",
            sql_literal(filter.value.as_scalar()?)
        )),
        FilterOp::Like => format!(
            "LOWER({column}) LIKE {}",
            sql_literal(&escape_like_pattern(
                &filter.value.as_scalar()?.to_lowercase()
            ))
        ),
        FilterOp::NotLike => negation(format!(
            "LOWER({column}) NOT LIKE {}",
            sql_literal(&escape_like_pattern(
                &filter.value.as_scalar()?.to_lowercase()
            ))
        )),
        FilterOp::In => format!(
            "{column} IN ({})",
            literal_list(list_values(filter)?.iter().map(String::as_str))
        ),
        FilterOp::NotIn => negation(format!(
            "{column} NOT IN ({})",
            literal_list(list_values(filter)?.iter().map(String::as_str))
        )),
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported operator for text filter: {:?}",
                filter.op
            )));
        }
    })
}

// CNPG caps a log list filter at 200 values (query/logs/mod.rs).
const MAX_LIST_FILTER_VALUES: usize = 200;

fn list_values(filter: &Filter) -> Result<&[String]> {
    let values = filter.value.as_list()?;
    if values.is_empty() {
        return Err(ServiceError::InvalidRequest("empty filter list".into()));
    }
    if values.len() > MAX_LIST_FILTER_VALUES {
        return Err(ServiceError::InvalidRequest(format!(
            "{} filters support at most {MAX_LIST_FILTER_VALUES} values",
            filter.field
        )));
    }
    Ok(values)
}

/// The values of an equality-or-list filter and whether it negates -- the only
/// operators CNPG's document filters accept.
fn exact_values<'a>(filter: &'a Filter, label: &str) -> Result<(Vec<&'a str>, bool)> {
    use crate::parser::FilterOp;
    let negate = matches!(filter.op, FilterOp::NotEq | FilterOp::NotIn);
    let values = match filter.op {
        FilterOp::Eq | FilterOp::NotEq => vec![filter.value.as_scalar()?],
        FilterOp::In | FilterOp::NotIn => list_values(filter)?.iter().map(String::as_str).collect(),
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "{label} filter only supports equality and IN/NOT IN comparisons"
            )));
        }
    };
    Ok((values, negate))
}

fn any_of(clauses: Vec<String>, negate: bool) -> String {
    let clause = clauses
        .into_iter()
        .map(|clause| format!("({clause})"))
        .collect::<Vec<_>>()
        .join(" OR ");
    if negate {
        format!("NOT ({clause})")
    } else {
        format!("({clause})")
    }
}

/// A text value inside one of the `events` JSON documents (`metadata`,
/// `unmapped`, `device`), which the warehouse keeps as VARCHAR. CNPG reads the
/// same path with `->>` / `#>>`; both return NULL for a missing key, a JSON
/// null or a NULL document. Every key is quoted into the path, so each one is
/// validated before it is interpolated.
fn event_json_text(document: &str, path: &[&str]) -> Result<String> {
    let mut json_path = String::from("$");
    for key in path {
        if !super::filters_common::is_valid_jsonb_key(key) {
            return Err(ServiceError::InvalidRequest(format!(
                "invalid JSON key '{key}'"
            )));
        }
        json_path.push_str(&format!(".\"{key}\""));
    }
    Ok(format!("get_json_string({document}, '{json_path}')"))
}

// (document, path) pairs, mirroring the clause lists in query/events/filters.rs
// and query/events/rollup.rs one for one.
type EventPath = (&'static str, &'static [&'static str]);

const EVENT_FINDING_UID_PATHS: &[EventPath] = &[
    ("metadata", &["finding_info", "uid"]),
    ("metadata", &["security_signal", "finding_uid"]),
    ("metadata", &["uid"]),
    ("metadata", &["event_id"]),
];
const EVENT_CANONICAL_DEVICE_PATHS: &[EventPath] = &[
    ("metadata", &["service_radar", "device_uid"]),
    ("device", &["uid"]),
];
const EVENT_DEVICE_UID_EXACT_PATHS: &[EventPath] = &[
    ("metadata", &["service_radar", "device_uid"]),
    ("metadata", &["device_uid"]),
    ("metadata", &["source_device_uid"]),
    ("unmapped", &["device_uid"]),
    ("unmapped", &["source_device_uid"]),
    ("device", &["uid"]),
];
const EVENT_SOURCE_EVENT_ID_PATHS: &[EventPath] = &[
    ("unmapped", &["source_event_id"]),
    (
        "metadata",
        &["serviceradar", "diagnostics", "source", "source_event_id"],
    ),
];
const EVENT_SERVICE_RADAR_DEVICE_UID_PATHS: &[EventPath] =
    &[("metadata", &["service_radar", "device_uid"])];
const EVENT_AGENT_ID_PATHS: &[EventPath] = &[
    ("metadata", &["service_radar", "agent_id"]),
    ("metadata", &["service_radar", "device_uid"]),
    ("metadata", &["agent_id"]),
    ("unmapped", &["agent_id"]),
    ("device", &["uid"]),
];
const EVENT_HOST_PATHS: &[EventPath] = &[
    ("metadata", &["service_radar", "device_hostname"]),
    ("metadata", &["service_radar", "source_instance"]),
    ("metadata", &["service_radar", "device_uid"]),
    ("metadata", &["hostname"]),
    ("metadata", &["host_id"]),
    ("unmapped", &["hostname"]),
    ("unmapped", &["host_id"]),
    ("device", &["name"]),
    ("device", &["hostname"]),
];
const EVENT_DEVICE_ALIAS_PATHS: &[EventPath] = &[
    ("metadata", &["device_uid"]),
    ("metadata", &["source_device_uid"]),
    ("metadata", &["device_id"]),
    ("metadata", &["service_radar", "device_id"]),
    ("metadata", &["service_radar", "device_hostname"]),
    ("metadata", &["service_radar", "source_instance"]),
    ("metadata", &["service_radar", "device_ip"]),
    ("metadata", &["service_radar", "source_ip"]),
    ("metadata", &["hostname"]),
    ("metadata", &["host_id"]),
    ("unmapped", &["device_uid"]),
    ("unmapped", &["source_device_uid"]),
    ("unmapped", &["device_id"]),
    ("unmapped", &["hostname"]),
    ("unmapped", &["host_id"]),
    ("device", &["id"]),
    ("device", &["name"]),
    ("device", &["hostname"]),
    ("device", &["ip"]),
];
const EVENT_OBSERVER_AGENT_PATHS: &[EventPath] = &[
    ("metadata", &["service_radar", "agent_id"]),
    ("metadata", &["agent_id"]),
    ("unmapped", &["agent_id"]),
];
const EVENT_EXPLICIT_SUBJECT_PATHS: &[EventPath] = &[
    ("device", &["uid"]),
    ("device", &["id"]),
    ("device", &["name"]),
    ("device", &["hostname"]),
    ("device", &["ip"]),
    ("metadata", &["service_radar", "device_uid"]),
    ("metadata", &["service_radar", "device_id"]),
    ("metadata", &["device_uid"]),
    ("metadata", &["source_device_uid"]),
    ("metadata", &["device_id"]),
    ("unmapped", &["device_uid"]),
    ("unmapped", &["source_device_uid"]),
    ("unmapped", &["device_id"]),
];

fn event_expr_matches_values(expr: &str, values: &[&str]) -> String {
    if values.len() == 1 {
        format!("{expr} = {}", sql_literal(values[0]))
    } else {
        let list = values
            .iter()
            .map(|value| sql_literal(value))
            .collect::<Vec<_>>()
            .join(", ");
        format!("{expr} IN ({list})")
    }
}

fn event_paths_match_values(paths: &[EventPath], values: &[&str]) -> Result<String> {
    Ok(paths
        .iter()
        .map(|(document, path)| {
            Ok(event_expr_matches_values(
                &event_json_text(document, path)?,
                values,
            ))
        })
        .collect::<Result<Vec<_>>>()?
        .join(" OR "))
}

fn event_paths_equal(paths: &[EventPath], value: &str) -> Result<String> {
    event_paths_match_values(paths, &[value])
}

fn event_exact_filter_sql(filter: &Filter, paths: &[EventPath], label: &str) -> Result<String> {
    let (values, negate) = exact_values(filter, label)?;
    let clauses = values
        .into_iter()
        .map(|value| event_paths_equal(paths, value))
        .collect::<Result<Vec<_>>>()?;
    Ok(any_of(clauses, negate))
}

fn optional_event_exact_filter_sql(
    filter: &Filter,
    paths: &[EventPath],
    label: &str,
) -> Result<String> {
    let (values, negate) = exact_values(filter, label)?;
    let clauses = values
        .into_iter()
        .map(|value| event_paths_equal(paths, value))
        .collect::<Result<Vec<_>>>()?;
    let clause = any_of(clauses, false);
    Ok(if negate {
        format!("NOT COALESCE({clause}, FALSE)")
    } else {
        clause
    })
}

/// `source:` / `source_type:` / `addon_id:` name where an event came from.
/// StarRocks Stream Load flattens `metadata.service_radar.{source_type,addon_id}`,
/// `metadata.serviceradar.{source_type,addon_id}`, `metadata.source`, and
/// `unmapped.{source_type,addon_id}` into the top-level `source_type` and `source`
/// columns (`StarRocks.Rows`). Filtering only the flat scalar columns avoids
/// reading and JSON-parsing the 1 MiB `metadata`/`unmapped` document columns on
/// every row (cutting 7-day source-probe latency from ~1.2s to ~20-30ms).
///
/// Under negation, nullable columns are wrapped in `COALESCE(..., FALSE)` so a
/// row whose `source` or `source_type` is NULL still evaluates to `TRUE` under
/// `NOT (...)` rather than `NULL`.
fn event_source_filter_sql(filter: &Filter) -> Result<String> {
    let (values, negate) = exact_values(filter, &filter.field)?;
    let clauses = values
        .into_iter()
        .map(|value| {
            let literal = sql_literal(value);
            if negate {
                Ok(format!(
                    "COALESCE(log_provider = {literal}, FALSE) OR COALESCE(log_name = {literal}, FALSE) OR COALESCE(source_type = {literal}, FALSE) OR COALESCE(source = {literal}, FALSE)"
                ))
            } else {
                Ok(format!(
                    "log_provider = {literal} OR log_name = {literal} OR source_type = {literal} OR source = {literal}"
                ))
            }
        })
        .collect::<Result<Vec<_>>>()?;
    Ok(any_of(clauses, negate))
}

/// Filters events by their generic category (`event_type`). For the generic
/// `ip_camera` category, also matches historical vendor-tagged camera rows
/// (`*-camera` providers/sources) using only flat scalar columns so every IP
/// camera brand is included without scanning 1 MiB JSON documents.
fn event_type_filter_sql(filter: &Filter) -> Result<String> {
    use crate::parser::FilterOp;

    match filter.op {
        FilterOp::Eq | FilterOp::NotEq | FilterOp::In | FilterOp::NotIn => {
            let (values, negate) = exact_values(filter, &filter.field)?;
            if !values.iter().any(|v| v.eq_ignore_ascii_case("ip_camera")) {
                return text_filter_sql("event_type", filter, true);
            }
            let clauses = values
                .into_iter()
                .map(|value| {
                    let literal = sql_literal(value);
                    if value.eq_ignore_ascii_case("ip_camera") {
                        "COALESCE(event_type = 'ip_camera' OR log_provider = 'ip_camera' OR log_provider LIKE '%-camera' OR source_type = 'ip_camera' OR source_type LIKE '%-camera', FALSE)".to_string()
                    } else {
                        format!("COALESCE(event_type = {literal}, FALSE)")
                    }
                })
                .collect::<Vec<_>>();
            Ok(any_of(clauses, negate))
        }
        _ => text_filter_sql("event_type", filter, true),
    }
}

/// `device_id:` / `device_uid:` / `uid:` / `source_device_uid:` on events uses an
/// exact-key lookup over the passed-in identifier values (pre-resolved on CNPG
/// when the caller knows the device's inventory aliases), never a cross-catalog
/// JDBC join or a `LIKE` scan across the 1 MiB JSON document columns. The
/// canonical uid paths compare exactly; the alias keys compare case-insensitively,
/// as hostnames do.
///
/// Observer `agent_id` paths (`metadata.service_radar.agent_id`,
/// `metadata.agent_id`, `unmapped.agent_id`) are fallback-only: they match
/// solely when the event carries no non-empty explicit subject device identity,
/// so events emitted by an agent on behalf of another monitored device do not
/// appear on the agent host's Events tab.
///
/// Under negation the canonical equality arm stays three-valued (NULL when an
/// event carries neither canonical path) while the optional alias keys are
/// wrapped in `COALESCE(..., FALSE)` so missing optional paths never turn
/// `NOT (...)` into `NULL`.
fn event_subject_absent_sql() -> Result<String> {
    Ok(EVENT_EXPLICIT_SUBJECT_PATHS
        .iter()
        .map(|(document, path)| {
            Ok(format!(
                "NULLIF(TRIM({}), '') IS NULL",
                event_json_text(document, path)?
            ))
        })
        .collect::<Result<Vec<_>>>()?
        .join(" AND "))
}

fn event_device_identity_filter_sql(filter: &Filter) -> Result<String> {
    let (values, negate) = exact_values(filter, &filter.field)?;
    let canonical = event_paths_match_values(EVENT_CANONICAL_DEVICE_PATHS, &values)?;
    let lowered = values
        .iter()
        .map(|value| value.to_lowercase())
        .collect::<Vec<_>>();
    let lowered = lowered.iter().map(String::as_str).collect::<Vec<_>>();
    let mut alias_arms = vec![event_expr_matches_values(
        "LOWER(src_endpoint_ip)",
        &lowered,
    )];
    for (document, path) in EVENT_DEVICE_ALIAS_PATHS {
        alias_arms.push(event_expr_matches_values(
            &format!("LOWER({})", event_json_text(document, path)?),
            &lowered,
        ));
    }
    let observer_arms = EVENT_OBSERVER_AGENT_PATHS
        .iter()
        .map(|(document, path)| {
            Ok(event_expr_matches_values(
                &format!("LOWER({})", event_json_text(document, path)?),
                &lowered,
            ))
        })
        .collect::<Result<Vec<_>>>()?
        .join(" OR ");
    alias_arms.push(format!(
        "(({}) AND ({observer_arms}))",
        event_subject_absent_sql()?
    ));
    let alias_keys = format!("COALESCE({}, FALSE)", alias_arms.join(" OR "));
    Ok(any_of(vec![canonical, alias_keys], negate))
}

// The three predicates behind the anomaly finding cards, from
// query/events/rollup.rs, path for path. They are deliberately not widened to
// the flattened `source_type` column: the anomaly verdict is `source AND NOT
// capacity`, and the capacity test is NULL -- so the verdict is NULL -- for a
// row stored before the documents were kept, whatever its flattened columns
// say. Such a row is outside these counts until it ages out or is backfilled.
fn event_anomaly_source_sql() -> Result<String> {
    Ok(format!(
        "({} = 'anomaly_detection' OR {} = 'anomaly-detection' OR {} = 'anomaly' OR {} = 'anomaly_detection' OR log_provider = 'anomaly_detection' OR {} IN ('anomaly', 'anomaly_detection'))",
        event_json_text("metadata", &["service_radar", "source_type"])?,
        event_json_text("metadata", &["service_radar", "addon_id"])?,
        event_json_text("metadata", &["detection_finding", "type"])?,
        event_json_text("metadata", &["security_signal", "source"])?,
        event_json_text("unmapped", &["event_type"])?,
    ))
}

fn event_capacity_source_sql() -> Result<String> {
    Ok(format!(
        "({} = 'capacity_forecast' OR {} = 'capacity_forecast' OR log_provider = 'capacity_forecasting')",
        event_json_text("metadata", &["event_type"])?,
        event_json_text("unmapped", &["event_type"])?,
    ))
}

fn event_capacity_at_risk_sql() -> Result<String> {
    Ok(format!(
        "({} AND (COALESCE(severity_id, 0) >= 3 OR {} IN ('projected', 'at_risk', 'exhaustion_projected') OR NULLIF({}, '') IS NOT NULL))",
        event_capacity_source_sql()?,
        event_json_text("unmapped", &["capacity_forecast", "status"])?,
        event_json_text(
            "unmapped",
            &["capacity_forecast", "projected_exhaustion_at"]
        )?,
    ))
}

fn event_anomaly_count_sql() -> Result<String> {
    Ok(format!(
        "({} AND NOT {})",
        event_anomaly_source_sql()?,
        event_capacity_source_sql()?
    ))
}

const DETECTION_FINDING_GATE: &str = "class_uid = 2004 AND category_uid = 2";

fn event_finding_rollup_filter_sql(filter: &Filter) -> Result<String> {
    let (values, negate) = exact_values(filter, "finding_rollup")?;
    let clauses = values
        .into_iter()
        .map(|value| {
            let body = match value {
                "anomaly" | "anomaly_findings" => event_anomaly_count_sql()?,
                "capacity_at_risk" | "at_risk_capacity" => event_capacity_at_risk_sql()?,
                "health" | "health_findings" => format!(
                    "({} OR {})",
                    event_anomaly_count_sql()?,
                    event_capacity_at_risk_sql()?
                ),
                other => {
                    return Err(ServiceError::InvalidRequest(format!(
                        "unsupported finding_rollup value '{other}' (supported: anomaly, capacity_at_risk, health)"
                    )));
                }
            };
            Ok(format!("{DETECTION_FINDING_GATE} AND {body}"))
        })
        .collect::<Result<Vec<_>>>()?;
    Ok(any_of(clauses, negate))
}

/// `rollup_stats:anomaly_findings`, the same counters CNPG builds in
/// query/events/rollup.rs. The two verdicts are evaluated once per row in the
/// inner select; a NULL verdict counts as false in both the outer WHERE and
/// the CASE, exactly as it does under PostgreSQL's `FILTER (WHERE ...)`.
fn events_anomaly_findings_rollup_sql(
    plan: &QueryPlan,
    table: &str,
    where_sql: &str,
) -> Result<String> {
    if !plan.filters.is_empty() {
        let fields = plan
            .filters
            .iter()
            .map(|filter| filter.field.as_str())
            .collect::<Vec<_>>()
            .join(", ");
        return Err(ServiceError::InvalidRequest(format!(
            "rollup_stats:anomaly_findings does not support filters, got: '{fields}'"
        )));
    }
    Ok(format!(
        "SELECT COUNT(*) AS `total`, COUNT(CASE WHEN is_anomaly THEN 1 END) AS `anomalies`, COUNT(CASE WHEN is_at_risk THEN 1 END) AS `at_risk`, COUNT(CASE WHEN is_anomaly AND COALESCE(severity_id, 0) >= 5 THEN 1 END) AS `critical`, COUNT(CASE WHEN is_anomaly AND COALESCE(severity_id, 0) = 4 THEN 1 END) AS `high` FROM (SELECT severity_id, {} AS is_anomaly, {} AS is_at_risk FROM {table}{where_sql} AND {DETECTION_FINDING_GATE}) f WHERE is_anomaly OR is_at_risk",
        event_anomaly_count_sql()?,
        event_capacity_at_risk_sql()?
    ))
}

/// Every WHERE predicate the plan's filters compile to. Almost all are one
/// filter each; `severity_match:any` is the exception, a marker that joins the
/// log severity text and number filters into one predicate.
fn filter_predicates(plan: &QueryPlan, dataset: Dataset) -> Result<Vec<String>> {
    let severity_any = dataset.raw_table == "logs" && logs_severity_match_any(plan);
    let mut predicates = Vec::new();
    let mut severity_text = None;
    let mut severity_number = None;
    for filter in &plan.filters {
        match filter.field.as_str() {
            "severity_match" if severity_any => {}
            "severity_text" | "severity" | "level" if severity_any => severity_text = Some(filter),
            "severity_number" if severity_any => severity_number = Some(filter),
            _ => predicates.push(filter_sql(plan, filter)?),
        }
    }
    if severity_any {
        predicates.push(logs_severity_any_sql(severity_text, severity_number)?);
    }
    Ok(predicates)
}

fn logs_severity_match_any(plan: &QueryPlan) -> bool {
    plan.filters.iter().any(|filter| {
        filter.field == "severity_match"
            && matches!(filter.op, crate::parser::FilterOp::Eq)
            && matches!(filter.value.as_scalar(), Ok("any"))
    })
}

/// The log cards group rows by `serviceradar_log_severity_bucket`, where
/// recognized text is authoritative and the number only speaks for a row whose
/// text is absent or unrecognized. `severity_match:any` selects the same rows,
/// so it is not a plain OR of the two lists (query/logs/filters.rs).
fn logs_severity_any_sql(text: Option<&Filter>, number: Option<&Filter>) -> Result<String> {
    use crate::parser::FilterOp;
    let (Some(text), Some(number)) = (text, number) else {
        return Err(ServiceError::InvalidRequest(
            "severity_match:any requires severity and severity_number filters".into(),
        ));
    };
    if !matches!(text.op, FilterOp::In) || !matches!(number.op, FilterOp::In) {
        return Err(ServiceError::InvalidRequest(
            "severity_match:any requires IN-list filters".into(),
        ));
    }
    let texts = list_values(text)?
        .iter()
        .map(|value| value.to_lowercase())
        .collect::<Vec<_>>();
    let numbers = severity_numbers(list_values(number)?)?;
    Ok(format!(
        "(LOWER(severity_text) IN ({}) OR ((severity_text IS NULL OR LOWER(severity_text) NOT IN ({})) AND severity_number IN ({})))",
        literal_list(texts.iter().map(String::as_str)),
        literal_list(super::logs::RECOGNIZED_SEVERITY_TEXTS.iter().copied()),
        numbers
    ))
}

fn severity_numbers(values: &[String]) -> Result<String> {
    Ok(values
        .iter()
        .map(|value| value.parse::<i32>().map(|n| n.to_string()))
        .collect::<std::result::Result<Vec<_>, _>>()
        .map_err(|_| ServiceError::InvalidRequest("severity_number list must be integers".into()))?
        .join(", "))
}

/// `severity:` / `level:` are the log's severity text, compared without regard
/// to case as CNPG does (`lower(severity_text)`, ILIKE).
fn logs_severity_text_filter_sql(filter: &Filter) -> Result<String> {
    use crate::parser::FilterOp;
    let column = "LOWER(severity_text)";
    Ok(match filter.op {
        FilterOp::Eq | FilterOp::NotEq | FilterOp::Like | FilterOp::NotLike => {
            let op = match filter.op {
                FilterOp::Eq => "=",
                FilterOp::NotEq => "!=",
                FilterOp::Like => "LIKE",
                _ => "NOT LIKE",
            };
            format!(
                "{column} {op} {}",
                sql_literal(&filter.value.as_scalar()?.to_lowercase())
            )
        }
        FilterOp::In | FilterOp::NotIn => {
            let values = list_values(filter)?
                .iter()
                .map(|value| value.to_lowercase())
                .collect::<Vec<_>>();
            let op = if matches!(filter.op, FilterOp::In) {
                "IN"
            } else {
                "NOT IN"
            };
            format!(
                "{column} {op} ({})",
                literal_list(values.iter().map(String::as_str))
            )
        }
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported operator for text filter: {:?}",
                filter.op
            )));
        }
    })
}

/// `device_id:` on logs. A log row carries no device uid; CNPG resolves the
/// uid to the addresses and names the inventory knows and matches the log
/// `source_ip`, `source`, `service_name`, and `resource_attributes['host.name']`
/// fields against them, with uncorrelated subqueries so each is evaluated once
/// (query/logs/metadata.rs). The same lookups run here through the JDBC
/// catalog. An interface's addresses are a PostgreSQL array, which the catalog
/// cannot carry, so that one reads the view CNPG unnests them into.
fn logs_device_identity_filter_sql(filter: &Filter) -> Result<String> {
    let (values, negate) = exact_values(filter, &filter.field)?;
    let clauses = values
        .into_iter()
        .map(|value| {
            let uid = sql_literal(value);
            let device = |column: &str| {
                format!(
                    "SELECT d.{column} FROM {CNPG_CATALOG}.ocsf_devices d WHERE (d.uid = {uid} OR d.uid_alt = {uid}) AND d.{column} IS NOT NULL"
                )
            };
            let identifiers = format!(
                "SELECT di.identifier_value FROM {CNPG_CATALOG}.device_identifiers di WHERE di.device_id = {uid} AND di.identifier_type IN ('ip', 'hostname') AND di.identifier_value IS NOT NULL"
            );
            let hostname_identifiers = format!(
                "SELECT di.identifier_value FROM {CNPG_CATALOG}.device_identifiers di WHERE di.device_id = {uid} AND di.identifier_type = 'hostname' AND di.identifier_value IS NOT NULL"
            );
            let interface_addresses = format!(
                "SELECT ia.ip FROM {CNPG_CATALOG}.device_interface_addresses_catalog ia WHERE ia.device_id = {uid}"
            );
            let interface_device_ip = format!(
                "SELECT di_if.device_ip FROM {CNPG_CATALOG}.discovered_interfaces di_if WHERE di_if.device_id = {uid} AND di_if.device_ip IS NOT NULL"
            );
            let host_name = "get_json_string(resource_attributes, '$.\"host.name\"')";
            format!(
                "source_ip IN ({ip}) OR source IN ({ip}) OR source IN ({hostname}) OR service_name IN ({hostname}) OR {host_name} IN ({hostname}) OR source IN ({name}) OR source_ip IN ({identifiers}) OR source IN ({identifiers}) OR service_name IN ({hostname_identifiers}) OR {host_name} IN ({hostname_identifiers}) OR source_ip IN ({interface_addresses}) OR source_ip IN ({interface_device_ip})",
                ip = device("ip"),
                hostname = device("hostname"),
                name = device("name"),
            )
        })
        .collect();
    let clause = any_of(clauses, false);
    Ok(if negate {
        format!("NOT COALESCE({clause}, FALSE)")
    } else {
        clause
    })
}

/// `source_device_uid:`, `gateway_id:` and `agent_id:` on logs name an identity
/// the producer wrote into the record's or the resource's attributes. Both are
/// text holding either a JSON document or `key=value` pairs, so CNPG matches
/// the key next to the value without regard to case (query/logs/metadata.rs),
/// and so does this. A row without attributes matches nothing, and a negation
/// keeps it.
fn logs_attribute_identity_filter_sql(filter: &Filter, keys: &[&str]) -> Result<String> {
    let (values, negate) = exact_values(filter, &filter.field)?;
    let clauses = values
        .into_iter()
        .map(|value| {
            let value = super::logs::escape_like_fragment(&value.to_lowercase());
            keys.iter()
                .flat_map(|key| {
                    let key = super::logs::escape_like_fragment(key);
                    [
                        format!("%\"{key}\"%\"{value}\"%"),
                        format!("%{key}={value}%"),
                    ]
                })
                .flat_map(|pattern| {
                    let pattern = sql_literal(&pattern);
                    ["resource_attributes", "attributes"]
                        .map(|column| format!("LOWER(COALESCE({column}, '')) LIKE {pattern}"))
                })
                .collect::<Vec<_>>()
                .join(" OR ")
        })
        .collect();
    Ok(any_of(clauses, negate))
}

// The columns CNPG compares with `apply_text_filter!` (query/logs/filters.rs,
// query/events/filters.rs).
const LOG_TEXT_FILTER_FIELDS: &[&str] = &[
    "trace_id",
    "span_id",
    "service_name",
    "service_version",
    "service_instance",
    "source",
    "source_ip",
    "scope_name",
    "scope_version",
    "event_name",
    "body",
    "ingest_identity",
    "ingest_agent_id",
    "ingest_partition",
];
const EVENT_TEXT_FILTER_FIELDS: &[&str] = &[
    "activity_name",
    "event_type",
    "severity",
    "message",
    "log_name",
    "log_provider",
    "log_level",
    "status",
    "status_code",
    "status_detail",
    "trace_id",
    "span_id",
];

/// Filter fields whose meaning is more than one warehouse column. `None` means
/// the field is an ordinary column and the generic comparison applies.
fn dataset_filter_sql(dataset: Dataset, filter: &Filter) -> Result<Option<String>> {
    let field = match (dataset.raw_table, filter.field.as_str()) {
        ("logs", "message") => "body",
        ("logs", "service") => "service_name",
        (_, field) => field,
    };
    Ok(Some(match (dataset.raw_table, field) {
        ("logs", "severity_text" | "severity" | "level") => logs_severity_text_filter_sql(filter)?,
        ("logs", "device_id" | "uid") => logs_device_identity_filter_sql(filter)?,
        ("logs", "source_device_uid") => {
            logs_attribute_identity_filter_sql(filter, super::logs::LOG_DEVICE_IDENTITY_KEYS)?
        }
        ("logs", "gateway_id") => {
            logs_attribute_identity_filter_sql(filter, super::logs::LOG_GATEWAY_IDENTITY_KEYS)?
        }
        ("logs", "agent_id") => {
            logs_attribute_identity_filter_sql(filter, super::logs::LOG_AGENT_IDENTITY_KEYS)?
        }
        ("events", "finding_uid") => {
            event_exact_filter_sql(filter, EVENT_FINDING_UID_PATHS, field)?
        }
        ("events", "finding_rollup") => event_finding_rollup_filter_sql(filter)?,
        ("events", "source" | "source_type" | "addon_id") => event_source_filter_sql(filter)?,
        ("events", "event_type") => event_type_filter_sql(filter)?,
        ("events", "device_id" | "device_uid" | "uid" | "source_device_uid") => {
            event_device_identity_filter_sql(filter)?
        }
        ("events", "device_uid_exact") => {
            event_exact_filter_sql(filter, EVENT_DEVICE_UID_EXACT_PATHS, field)?
        }
        ("events", "repository") => optional_event_exact_filter_sql(
            filter,
            &[("unmapped", &["log_attributes", "repository"])],
            field,
        )?,
        ("events", "endpoint_id") => optional_event_exact_filter_sql(
            filter,
            &[("unmapped", &["log_attributes", "endpoint_id"])],
            field,
        )?,
        ("events", "outcome") => optional_event_exact_filter_sql(
            filter,
            &[("unmapped", &["log_attributes", "outcome"])],
            field,
        )?,
        ("events", "environment") => optional_event_exact_filter_sql(
            filter,
            &[("unmapped", &["log_attributes", "environment"])],
            field,
        )?,
        ("events", "workflow_id") => optional_event_exact_filter_sql(
            filter,
            &[("unmapped", &["log_attributes", "workflow_id"])],
            field,
        )?,
        ("events", "head_branch") => optional_event_exact_filter_sql(
            filter,
            &[("unmapped", &["log_attributes", "head_branch"])],
            field,
        )?,
        ("events", "episode_uid") => optional_event_exact_filter_sql(
            filter,
            &[("metadata", &["service_radar", "episode_uid"])],
            field,
        )?,
        ("events", "source_event_id") => {
            optional_event_exact_filter_sql(filter, EVENT_SOURCE_EVENT_ID_PATHS, field)?
        }
        ("events", "service_radar_device_uid") => {
            event_exact_filter_sql(filter, EVENT_SERVICE_RADAR_DEVICE_UID_PATHS, field)?
        }
        ("events", "agent_id") => event_exact_filter_sql(filter, EVENT_AGENT_ID_PATHS, field)?,
        ("events", "host_id" | "hostname") => {
            event_exact_filter_sql(filter, EVENT_HOST_PATHS, "host_id")?
        }
        ("logs", _) if LOG_TEXT_FILTER_FIELDS.contains(&field) => {
            text_filter_sql(field, filter, true)?
        }
        ("events", _) if EVENT_TEXT_FILTER_FIELDS.contains(&field) => {
            text_filter_sql(field, filter, true)?
        }
        _ => return Ok(None),
    }))
}

const CNPG_CATALOG: &str = "cnpg_platform.platform";

#[derive(Clone, Copy, PartialEq, Eq)]
enum CatalogJoin {
    Devices,
    InputInterface,
    OutputInterface,
    Exporter,
    SrcGeo,
    DstGeo,
}

impl CatalogJoin {
    fn sql(self) -> &'static str {
        match self {
            Self::Devices => {
                "LEFT JOIN cnpg_platform.platform.ocsf_devices AS dev ON dev.uid = f.device_uid"
            }
            Self::InputInterface => {
                "LEFT JOIN cnpg_platform.platform.netflow_interface_cache AS in_if ON in_if.sampler_address = f.sampler_address AND in_if.if_index = f.input_snmp"
            }
            Self::OutputInterface => {
                "LEFT JOIN cnpg_platform.platform.netflow_interface_cache AS out_if ON out_if.sampler_address = f.sampler_address AND out_if.if_index = f.output_snmp"
            }
            // `sampler_address` is the cache's primary key, so this join can
            // never count a flow twice.
            Self::Exporter => {
                "LEFT JOIN cnpg_platform.platform.netflow_exporter_cache AS exp ON exp.sampler_address = f.sampler_address"
            }
            // Country is never stored on the flow row, on either backend: GeoIP
            // answers change and expire, so it is resolved against the cache at
            // query time. An expired entry is ignored, as it is on CNPG.
            Self::SrcGeo => {
                "LEFT JOIN cnpg_platform.platform.ip_geo_enrichment_cache AS src_geo ON src_geo.ip = f.src_endpoint_ip AND (src_geo.expires_at IS NULL OR src_geo.expires_at > UTC_TIMESTAMP())"
            }
            Self::DstGeo => {
                "LEFT JOIN cnpg_platform.platform.ip_geo_enrichment_cache AS dst_geo ON dst_geo.ip = f.dst_endpoint_ip AND (dst_geo.expires_at IS NULL OR dst_geo.expires_at > UTC_TIMESTAMP())"
            }
        }
    }
}

fn catalog_joins(plan: &QueryPlan, dataset: Dataset) -> Result<Vec<CatalogJoin>> {
    // pid/comm and prefix tags are persisted warehouse columns, read off the
    // observation row. The JDBC catalog carries live device identity and the
    // exporter interface names/speeds the warehouse row does not store.
    // On the event tables `hostname` is a document filter, not a device join.
    let wants_device =
        dataset.raw_table != "events" && plan_mentions(plan, &["hostname", "device_name"]);
    let wants_input_interface = plan_mentions(plan, &["in_if_name", "in_if_speed_bps"]);
    let wants_output_interface = plan_mentions(plan, &["out_if_name", "out_if_speed_bps"]);
    let wants_exporter = plan_mentions(plan, &["exporter_name"]);
    let wants_src_geo = plan_mentions(plan, &["src_country_iso2", "src_country"]);
    let wants_dst_geo = plan_mentions(plan, &["dst_country_iso2", "dst_country"]);
    if !wants_device
        && !wants_input_interface
        && !wants_output_interface
        && !wants_exporter
        && !wants_src_geo
        && !wants_dst_geo
    {
        return Ok(Vec::new());
    }
    if dataset.raw_table != "ocsf_network_activity" {
        return Err(ServiceError::NotImplemented(
            "starrocks_catalog_unsupported_entity".to_string(),
        ));
    }
    let mut joins = Vec::new();
    if wants_device {
        joins.push(CatalogJoin::Devices);
    }
    if wants_input_interface {
        joins.push(CatalogJoin::InputInterface);
    }
    if wants_output_interface {
        joins.push(CatalogJoin::OutputInterface);
    }
    if wants_exporter {
        joins.push(CatalogJoin::Exporter);
    }
    if wants_src_geo {
        joins.push(CatalogJoin::SrcGeo);
    }
    if wants_dst_geo {
        joins.push(CatalogJoin::DstGeo);
    }
    Ok(joins)
}

fn plan_mentions(plan: &QueryPlan, fields: &[&str]) -> bool {
    let hit = |name: &str| {
        let name = name.to_ascii_lowercase();
        fields.iter().any(|field| name == *field)
    };
    if plan.order.iter().any(|order| hit(&order.field))
        || plan
            .downsample
            .as_ref()
            .is_some_and(|d| d.series.as_deref().is_some_and(hit))
    {
        return true;
    }
    if plan.filters.iter().any(|filter| hit(&filter.field)) {
        return true;
    }
    if let Some(stats) = plan.stats.as_ref() {
        let raw = stats.as_raw().to_ascii_lowercase();
        if fields.iter().any(|field| {
            raw.split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
                .any(|tok| tok == *field)
        }) {
            return true;
        }
    }
    false
}

fn from_with_catalog_joins(table: &str, joins: &[CatalogJoin]) -> String {
    if joins.is_empty() {
        return table.to_string();
    }
    let mut from = format!("{table} AS f");
    for join in joins {
        from.push(' ');
        from.push_str(join.sql());
    }
    from
}

fn stats_select(
    plan: &QueryPlan,
    dataset: Dataset,
    spread: Option<&FlowSpread>,
) -> Result<(String, String)> {
    let Some(stats) = plan.stats.as_ref() else {
        let select = if dataset.raw_table.contains("ocsf_network_activity") {
            flow_row_select(plan)?
        } else {
            "*".to_string()
        };
        return Ok((select, String::new()));
    };

    let mut select = Vec::new();
    for agg in parse_aggregations(stats)? {
        select.push(starrocks_agg(plan, &agg, spread)?);
    }
    if let Some(group_cols) = stats_group_by(Some(stats)) {
        let mut rewritten = Vec::new();
        let mut aliases = Vec::new();
        for col in group_cols.split(',') {
            let col = col.trim();
            if col.is_empty() {
                continue;
            }
            // `time:<duration>` is a time-bucket dimension, not a column.
            if let Some(duration) = time_group_duration(col) {
                let expr = match spread {
                    Some(spread) => spread.bucket(),
                    None => starrocks_time_bucket(dataset.time_column, duration)?,
                };
                select.push(format!("{expr} AS bucket"));
                rewritten.push(expr);
                continue;
            }
            let col = stats_group_column(plan, col);
            let col: &str = &col;
            let alias = group_alias(col);
            if aliases.contains(&alias) {
                continue;
            }
            let expr = if matches!(plan.entity, Entity::Events) && col == "device" {
                EVENTS_DEVICE_GROUP_SQL.to_string()
            } else {
                field_sql(plan, col)?
            };
            select.push(format!("{expr} AS {alias}"));
            aliases.push(alias);
            rewritten.push(expr);
        }
        Ok((
            select.join(", "),
            format!(" GROUP BY {}", rewritten.join(", ")),
        ))
    } else {
        Ok((select.join(", "), String::new()))
    }
}

const EVENTS_DEVICE_GROUP_SQL: &str = "COALESCE(NULLIF(get_json_string(device, '$.\"uid\"'), ''), NULLIF(get_json_string(metadata, '$.\"service_radar\".\"device_uid\"'), ''), 'Unknown')";

/// The duration of a `time:<duration>` stats group column, or `None` for a column group.
fn time_group_duration(col: &str) -> Option<&str> {
    col.split_once(':').and_then(|(key, value)| {
        key.trim()
            .eq_ignore_ascii_case("time")
            .then_some(value.trim())
    })
}

/// The spread a bucketed flow volume sum is compiled with (see `flow_spread`), or `None` when
/// the query books each row in its own bucket.
///
/// An hour-grained query -- one the hourly rollup can answer -- is not spread. The rollup
/// (priv/starrocks/0017) books a flow in the hour it ended, and it cannot spread at write
/// time: a flow that crosses midnight would add to the previous day's partition, which the
/// rollup's partition-aligned refresh never revisits. The raw compile of the same query, which
/// the rollup-freshness gate falls back to, books by row time as well, so the two sources
/// still return identical buckets. The documented cost is an edge effect: on whole-hour
/// buckets the part of a flow that ran before an hour boundary is counted in the hour it ended,
/// which shifts at most one exporter active timeout of each flow by one bucket. Every
/// sub-hour bucket is read from the raw table, where it is spread.
fn flow_spread(
    plan: &QueryPlan,
    dataset: Dataset,
    hour_grained: bool,
    time: &str,
    window_start: chrono::DateTime<Utc>,
) -> Result<Option<FlowSpread>> {
    use crate::parser::DownsampleAgg::{Rate, RateSum, Sum};

    if dataset.raw_table != "ocsf_network_activity" || hour_grained {
        return Ok(None);
    }
    let bucket_seconds = if let Some(downsample) = plan.downsample.as_ref() {
        let field = downsample
            .value_field
            .as_deref()
            .unwrap_or(default_value_field(dataset));
        if !matches!(downsample.agg, Sum | Rate | RateSum) || !flow_spread::is_volume_field(field) {
            return Ok(None);
        }
        downsample.bucket_seconds
    } else {
        let Some(stats) = plan.stats.as_ref() else {
            return Ok(None);
        };
        let groups = stats_group_by(Some(stats)).unwrap_or_default();
        let durations: Vec<&str> = groups.split(',').filter_map(time_group_duration).collect();
        let [duration] = durations.as_slice() else {
            return Ok(None);
        };
        let sums_volume = parse_aggregations(stats)?.iter().any(|agg| {
            agg.field2.is_none()
                && agg.function.eq_ignore_ascii_case("sum")
                && flow_spread::is_volume_field(agg.field)
        });
        if !sums_volume {
            return Ok(None);
        }
        crate::parser::parse_group_bucket_seconds(duration)?
    };
    Ok(Some(FlowSpread::new(
        bucket_seconds,
        time,
        &field_sql(plan, "start_time")?,
        &field_sql(plan, "end_time")?,
        &window_start.format("%Y-%m-%d %H:%M:%S").to_string(),
    )))
}

/// The column a stats group or sort names. For logs CNPG accepts `service`,
/// `severity`, `level` and the like, and answers under the column's own name.
/// For events CNPG reads a group field unquoted and case-insensitively, and
/// answers `device` and `device_uid` as the one `device` key. Any other
/// entity's field is returned as it was written.
fn stats_group_column<'a>(plan: &QueryPlan, field: &'a str) -> Cow<'a, str> {
    match plan.entity {
        Entity::Logs => Cow::Borrowed(super::logs::resolve_group_field(field).unwrap_or(field)),
        Entity::Events => {
            let bare = field.trim().trim_matches('"').trim_matches('\'');
            if bare.eq_ignore_ascii_case("device") || bare.eq_ignore_ascii_case("device_uid") {
                Cow::Borrowed("device")
            } else {
                Cow::Owned(bare.to_ascii_lowercase())
            }
        }
        _ => Cow::Borrowed(field),
    }
}

/// The distinct result columns of a stats query's group fields, in order.
fn stats_group_aliases(plan: &QueryPlan) -> Vec<String> {
    let mut aliases: Vec<String> = Vec::new();
    for col in stats_group_by(plan.stats.as_ref())
        .unwrap_or_default()
        .split(',')
        .map(str::trim)
        .filter(|col| !col.is_empty())
    {
        let alias = group_alias(&stats_group_column(plan, col));
        if !aliases.contains(&alias) {
            aliases.push(alias);
        }
    }
    aliases
}

fn group_alias(col: &str) -> String {
    let trimmed = col.trim();
    if let Some(Ok((endpoint, prefix))) = flow_cidr_group(trimmed) {
        return cidr_label_column(endpoint, prefix);
    }
    match trimmed {
        "dst_port" => "dst_endpoint_port".to_string(),
        "src_port" => "src_endpoint_port".to_string(),
        // The alias stays the bare column: select/order sites emit
        // "{expr} AS {alias}" with the COALESCE on the expression side
        // (field_sql), and an expression alias is invalid SQL here.
        "app" => "app".to_string(),
        "tcp_flag" => "tcp_flags_label".to_string(),
        "duration" => "duration_bucket".to_string(),
        // `partition` is reserved in StarRocks and cannot stand as a bare alias.
        "partition" => "flow_partition".to_string(),
        other if time_group_duration(other).is_some() => "bucket".to_string(),
        other => other.to_string(),
    }
}

/// The rollup a bucketed query may read instead of the raw table.
///
/// Only the downsample path qualifies: a bucket is already a coarsening, so an
/// hour-grained source is a difference of degree, while a scalar `stats` total
/// has no bucket to absorb it. The remaining conditions keep every stored
/// aggregate exactly re-aggregatable into the requested bucket.
///
/// The window bounds are not hour-aligned, so `time_predicate` widens them to
/// whole hours and each edge bucket therefore carries the whole hour it falls
/// in, including traffic just outside the request. That is the hour grain this
/// query is scored on, so the raw table is read the same way and the freshness
/// gate cannot change the answer; the edges are never backfilled from another
/// store.
fn hourly_rollup(plan: &QueryPlan, dataset: Dataset) -> Option<HourlyRollup> {
    let rollup = dataset.hourly?;
    let downsample = plan.downsample.as_ref()?;
    if plan.stats.is_some() {
        return None;
    }
    if downsample.bucket_seconds < HOURLY_ROLLUP_GRAIN_SECONDS
        || downsample.bucket_seconds % HOURLY_ROLLUP_GRAIN_SECONDS != 0
    {
        return None;
    }
    let dimension = |field: &str| {
        let field = field.to_ascii_lowercase();
        rollup.dimensions.iter().any(|name| *name == field)
    };
    if plan.filters.iter().any(|filter| !dimension(&filter.field)) {
        return None;
    }
    if downsample.series.as_deref().is_some_and(|s| !dimension(s)) {
        return None;
    }
    rollup_agg(rollup, downsample, default_value_field(dataset)).map(|_| rollup)
}

/// Re-aggregates a stored hourly aggregate into the requested bucket. `None`
/// means the stored aggregate cannot reproduce the requested one, so the caller
/// stays on the raw table.
fn rollup_agg(
    rollup: HourlyRollup,
    downsample: &crate::parser::DownsampleSpec,
    default_field: &str,
) -> Option<String> {
    use crate::parser::DownsampleAgg::{Avg, Count, Max, Min, Rate, RateSum, Sum};

    let field = downsample.value_field.as_deref().unwrap_or(default_field);
    match rollup.table {
        "ocsf_network_activity_hourly" => match (downsample.agg, field) {
            (
                Sum | Rate | RateSum,
                "bytes_total" | "packets_total" | "bytes_in" | "bytes_out" | "packets_in"
                | "packets_out",
            ) => Some(format!("SUM({field})")),
            (Count, _) => Some("SUM(flow_count)".to_string()),
            _ => None,
        },
        "timeseries_metrics_hourly" => match (downsample.agg, field) {
            // No Rate here: `value` holds cumulative counters, and an hourly
            // average of a counter cannot give back the delta between two
            // samples. Rate stays on the raw table (`counter_rate_sql`).
            (Sum, "value") => Some("SUM(avg_value * sample_count)".to_string()),
            (Avg, "value") => {
                Some("SUM(avg_value * sample_count) / NULLIF(SUM(sample_count), 0)".to_string())
            }
            (Min, "value") => Some("MIN(min_value)".to_string()),
            (Max, "value") => Some("MAX(max_value)".to_string()),
            (Count, _) => Some("SUM(sample_count)".to_string()),
            _ => None,
        },
        _ => None,
    }
}

/// Hour-of-week profiles, the StarRocks half of the CNPG `profile_hour_of_week`
/// and `profile_hour_of_week_peak` routes (`timeseries_metrics.rs`).
///
/// Two deliberate differences from the CNPG builder, both forced by the engine:
/// percentiles are `PERCENTILE_APPROX` rather than exact `percentile_cont`, and
/// the row is flat columns rather than a `jsonb` payload -- the MySQL protocol
/// would hand a JSON object back as an opaque string, and both consumers
/// already read a flat row (`Map.get(row, "payload", row)`).
///
/// A profile samples one value per `(hour, device, metric_type, metric_name)`
/// cell -- exactly the grain `timeseries_metrics_hourly` stores -- so a profile
/// whose filters are all on the view's dimensions reads the view instead of
/// rescanning months of raw samples (FE audit evidence, issue #5209: the
/// scheduled seasonal/anomaly profiles were the largest raw-table reader
/// class, ~415 SELECTs/hr reporting ~5B scanned rows). The view carries
/// `max_value` and `avg_value`, which reproduce the peak and mean samples
/// exactly; a filter on any raw-only column (`if_index`, `value`, tag paths)
/// keeps the raw branch, as does the freshness gate's raw entry point.
/// True when a profile filter constrains only columns the hourly metrics view
/// carries (`device_id`, `metric_type`, `metric_name`). The `timezone` filter
/// steers the profile's timezone rather than filtering a column and never
/// reaches this check (the caller skips it).
fn profile_filter_is_dimension(filter: &Filter) -> bool {
    filter.field.eq_ignore_ascii_case("timezone")
        || matches!(
            filter.field.to_ascii_lowercase().as_str(),
            "device_id" | "metric_type" | "metric_name"
        )
}

fn profile_sql(
    plan: &QueryPlan,
    dataset: Dataset,
    database: &str,
    allow_rollup: bool,
) -> Result<TranslateResponse> {
    let spec = ProfileSpec::parse(plan)?;

    if dataset.raw_table != "timeseries_metrics" {
        return Err(ServiceError::NotImplemented(format!(
            "starrocks_unsupported_stats: {} is not a metric dataset",
            dataset.raw_table
        )));
    }

    let Some(range) = plan.time_range.as_ref() else {
        return Err(ServiceError::InvalidRequest(
            "profile_hour_of_week requires an explicit time range".into(),
        ));
    };

    // The freshness gate's raw entry point and any filter the hourly view
    // cannot answer (a raw-only column) keep the raw branch; only a
    // dimensions-only profile over the metrics table may read the view.
    let rollup_source = allow_rollup
        && dataset.raw_table == "timeseries_metrics"
        && plan.filters.iter().all(profile_filter_is_dimension);

    // On the view the sample cell already exists as one row per (bucket,
    // device_id, metric_type, metric_name) with `max_value`/`avg_value`
    // stored, so the CTE is a plain selection; on raw it re-derives the
    // grain from the samples. Both answer identically: the view's stored
    // aggregate for a cell is the same MAX/AVG over the same samples.
    let (source, bucket, sample, group) = if rollup_source {
        (
            format!("{database}.timeseries_metrics_hourly"),
            "`bucket`".to_string(),
            if spec.peak {
                "`max_value`"
            } else {
                "`avg_value`"
            }
            .to_string(),
            String::new(),
        )
    } else {
        (
            format!("{database}.{}", dataset.raw_table),
            format!("date_trunc('hour', `{}`)", dataset.time_column),
            if spec.peak {
                "MAX(`value`)"
            } else {
                "AVG(`value`)"
            }
            .to_string(),
            "\n  GROUP BY 1, 2, 3, 4".to_string(),
        )
    };

    let mut clauses = vec!["device_id IS NOT NULL".to_string()];
    if let Some(scope) = dataset.scope {
        clauses.push(format!("({scope})"));
    }
    // The window bounds are `now`-relative and so never hour-aligned, but a
    // profile scores whole hours: read verbatim they drop the hour holding
    // `start` and the hour holding `end`, answering the same query differently
    // than CNPG, whose builder widens for the same reason
    // (`hourly_cagg_*_bound_clause`).
    let time_column = if rollup_source {
        "`bucket`".to_string()
    } else {
        format!("`{}`", dataset.time_column)
    };
    clauses.push(format!(
        "{time_column} >= '{start}'",
        start = floor_hour(range.start).to_rfc3339_opts(SecondsFormat::Secs, true)
    ));
    clauses.push(format!(
        "{time_column} < '{end}'",
        end = exclusive_hour_end(range.end).to_rfc3339_opts(SecondsFormat::Secs, true)
    ));
    for filter in &plan.filters {
        if filter.field.eq_ignore_ascii_case("timezone") {
            continue;
        }
        clauses.push(filter_sql(plan, filter)?);
    }
    let where_sql = format!("WHERE {}", clauses.join(" AND "));

    let tz = sql_literal(&spec.timezone);
    let local = format!(
        "CONVERT_TZ({bucket_expr}, 'UTC', {tz})",
        bucket_expr = "bucket"
    );
    let limit = plan.limit.max(1);
    let offset = plan.offset.max(0);

    // StarRocks DAYOFWEEK is 1=Sunday; the profile contract is Postgres EXTRACT(DOW), 0=Sunday.
    let head = format!(
        r#"WITH hourly AS (
  SELECT device_id AS series, metric_type, metric_name, {bucket} AS bucket, {sample} AS sample_value
  FROM {source}
  {where_sql}{group}
),
local_hourly AS (
  SELECT series, bucket, sample_value, DAYOFWEEK({local}) - 1 AS dow, HOUR({local}) AS hod
  FROM hourly
),
ranked AS (
  SELECT series, bucket, sample_value, dow, hod,
    ROW_NUMBER() OVER (PARTITION BY series ORDER BY bucket DESC) AS series_rank,
    ROW_NUMBER() OVER (PARTITION BY series, dow, hod ORDER BY bucket DESC) AS cell_rank
  FROM local_hourly
),
latest AS (
  SELECT series, bucket, sample_value, dow, hod FROM ranked WHERE series_rank = 1
)"#
    );

    let sql = if spec.peak {
        format!(
            r#"{head},
profile_values AS (
  SELECT h.series, h.hod, h.bucket, h.sample_value
  FROM local_hourly h
  JOIN latest l ON l.series = h.series AND l.hod = h.hod
  WHERE h.bucket <> l.bucket
),
prior_values AS (
  SELECT h.series, h.sample_value
  FROM local_hourly h
  JOIN latest l ON l.series = h.series
  WHERE h.bucket <> l.bucket
),
cell_profile AS (
  SELECT series, hod, COUNT(*) AS bucket_count,
    PERCENTILE_APPROX(sample_value, 0.5) AS center,
    PERCENTILE_APPROX(sample_value, 0.05) AS p05,
    PERCENTILE_APPROX(sample_value, 0.95) AS p95
  FROM profile_values GROUP BY 1, 2
),
series_prior AS (
  SELECT series,
    PERCENTILE_APPROX(sample_value, 0.05) AS prior_p05,
    PERCENTILE_APPROX(sample_value, 0.95) AS prior_p95
  FROM prior_values GROUP BY 1
)
SELECT l.series AS series, l.dow AS dow, l.hod AS hod, l.sample_value AS sample_value,
  l.bucket AS bucket, c.bucket_count AS bucket_count, c.center AS center,
  c.p05 AS p05, c.p95 AS p95, c.p95 AS q95,
  (c.p95 - c.p05) * 0.30398 AS scale,
  (p.prior_p95 - p.prior_p05) * 0.30398 AS prior_scale
FROM latest l
LEFT JOIN cell_profile c ON c.series = l.series AND c.hod = l.hod
LEFT JOIN series_prior p ON p.series = l.series
{order}
LIMIT {limit} OFFSET {offset}"#,
            order = profile_order_sql(plan, "c")
        )
    } else {
        let selected = if spec.full { "profile_rows" } else { "latest" };
        format!(
            r#"{head},
profile_rows AS (
  SELECT series, bucket, sample_value, dow, hod FROM ranked WHERE cell_rank = 1
),
profile_keys AS (
  SELECT DISTINCT series, dow, hod FROM {selected}
),
mean_profile AS (
  SELECT h.series, h.dow, h.hod, COUNT(*) AS bucket_count,
    SUM(h.sample_value) AS bucket_sum,
    SUM(h.sample_value * h.sample_value) AS bucket_sum_sq
  FROM local_hourly h
  JOIN profile_keys k ON k.series = h.series AND k.dow = h.dow AND k.hod = h.hod
  GROUP BY 1, 2, 3
),
robust_values AS (
  SELECT h.series, h.dow, h.hod, h.sample_value
  FROM local_hourly h
  JOIN profile_keys k ON k.series = h.series AND k.dow = h.dow AND k.hod = h.hod
  LEFT JOIN latest l ON l.series = h.series AND l.bucket = h.bucket
  WHERE l.bucket IS NULL
),
robust_base AS (
  SELECT series, dow, hod,
    PERCENTILE_APPROX(sample_value, 0.5) AS center,
    PERCENTILE_APPROX(sample_value, 0.05) AS p05,
    PERCENTILE_APPROX(sample_value, 0.95) AS p95
  FROM robust_values GROUP BY 1, 2, 3
),
robust_profile AS (
  SELECT b.series, b.dow, b.hod, b.center, COUNT(v.sample_value) AS robust_bucket_count,
    PERCENTILE_APPROX(ABS(v.sample_value - b.center), 0.5) AS mad, b.p05, b.p95
  FROM robust_base b
  JOIN robust_values v ON v.series = b.series AND v.dow = b.dow AND v.hod = b.hod
  GROUP BY b.series, b.dow, b.hod, b.center, b.p05, b.p95
)
SELECT l.series AS series, l.dow AS dow, l.hod AS hod, l.sample_value AS sample_value,
  l.bucket AS bucket, p.bucket_count AS bucket_count,
  COALESCE(r.robust_bucket_count, 0) AS robust_bucket_count,
  p.bucket_sum AS bucket_sum, p.bucket_sum_sq AS bucket_sum_sq,
  r.center AS center, r.mad AS mad, r.p05 AS p05, r.p95 AS p95
FROM {selected} l
JOIN mean_profile p ON p.series = l.series AND p.dow = l.dow AND p.hod = l.hod
LEFT JOIN robust_profile r ON r.series = l.series AND r.dow = l.dow AND r.hod = l.hod
{order}
LIMIT {limit} OFFSET {offset}"#,
            order = profile_order_sql(plan, "p")
        )
    };

    Ok(TranslateResponse {
        read_model: None,
        sql,
        params: vec![
            BindParam::timestamptz(range.start),
            BindParam::timestamptz(range.end),
        ],
        pagination: PaginationMeta {
            next_cursor: None,
            prev_cursor: None,
            limit: Some(plan.limit),
            keyset: None,
        },
        viz: None,
    })
}

/// Mirrors `timeseries_metrics::build_profile_order_clause`: a caller's sort
/// decides which cells survive `limit:`, not merely how a page is ordered, so
/// dropping it returns a different set of rows than CNPG for the same query.
/// The profile-row identity is appended last because OFFSET pagination without
/// it can overlap or skip rows.
fn profile_order_sql(plan: &QueryPlan, bucket_count_alias: &str) -> String {
    let mut parts = Vec::new();
    for clause in &plan.order {
        let column = match clause.field.as_str() {
            "series" | "series_key" => "l.series",
            "dow" => "l.dow",
            "hod" => "l.hod",
            "bucket" => "l.bucket",
            "sample_value" => "l.sample_value",
            "bucket_count" => {
                if bucket_count_alias == "c" {
                    "c.bucket_count"
                } else {
                    "p.bucket_count"
                }
            }
            _ => continue,
        };

        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        parts.push(format!("{column} {dir}"));
    }

    for (field, column) in [("series", "l.series"), ("dow", "l.dow"), ("hod", "l.hod")] {
        if !plan.order.iter().any(|clause| {
            (field == "series" && matches!(clause.field.as_str(), "series" | "series_key"))
                || clause.field == field
        }) {
            parts.push(format!("{column} ASC"));
        }
    }

    format!("\nORDER BY {}", parts.join(", "))
}

pub(super) fn floor_hour(value: chrono::DateTime<Utc>) -> chrono::DateTime<Utc> {
    value
        .with_minute(0)
        .and_then(|value| value.with_second(0))
        .and_then(|value| value.with_nanosecond(0))
        .unwrap_or(value)
}

/// Floor to the hour and add one, which is the exclusive upper bound CNPG's
/// `hourly_cagg_upper_bound_clause` emits: `time_bucket('1 hour', end) +
/// INTERVAL '1 hour'`, unconditionally. This is deliberately not a ceiling --
/// leaving an already-aligned end alone would exclude the bucket CNPG includes,
/// so the two backends would resolve `latest` to different hours for the same
/// query.
pub(super) fn exclusive_hour_end(value: chrono::DateTime<Utc>) -> chrono::DateTime<Utc> {
    floor_hour(value) + chrono::Duration::hours(1)
}

struct ProfileSpec {
    peak: bool,
    full: bool,
    timezone: String,
}

impl ProfileSpec {
    fn parse(plan: &QueryPlan) -> Result<Self> {
        let raw = plan
            .stats
            .as_ref()
            .map(|stats| stats.as_raw().trim().to_ascii_lowercase())
            .unwrap_or_default();

        let (verb, rest) = raw.split_once('(').ok_or_else(|| {
            ServiceError::InvalidRequest("profile_hour_of_week requires a field".into())
        })?;
        let field = rest.trim_end_matches(')').trim();
        if field != "value" {
            return Err(ServiceError::InvalidRequest(format!(
                "{} only supports value",
                verb.trim()
            )));
        }

        let verb = verb.trim();
        if !matches!(
            verb,
            "profile_hour_of_week" | "profile_hour_of_week_full" | "profile_hour_of_week_peak"
        ) {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported profile statistic: {verb}"
            )));
        }
        let timezone = plan
            .filters
            .iter()
            .find(|filter| filter.field.eq_ignore_ascii_case("timezone"))
            .and_then(|filter| filter.value.as_scalar().ok())
            .map(super::timeseries_metrics::normalize_profile_timezone)
            .unwrap_or_else(|| super::timeseries_metrics::normalize_profile_timezone(""));

        Ok(Self {
            peak: verb == "profile_hour_of_week_peak",
            full: verb == "profile_hour_of_week_full",
            timezone,
        })
    }
}

/// A `profile_hour_of_week[_peak]` query is a profile aggregation, not a
/// downsample, even though its `bucket:1h` clause sets `plan.downsample`.
/// Both dialects route on this one predicate: if they disagreed, one branch
/// would build a profile while the other answered a different question.
pub(crate) fn is_profile_stats(plan: &QueryPlan) -> bool {
    plan.stats.as_ref().is_some_and(|stats| {
        stats
            .as_raw()
            .trim_start()
            .to_ascii_lowercase()
            .starts_with("profile_hour_of_week")
    })
}

/// The column a bucketed query aggregates when it names none. Each dataset
/// stores its measurement under a different name, so a single default silently
/// asks the wrong table for a column it does not have.
fn default_value_field(dataset: Dataset) -> &'static str {
    match dataset.raw_table {
        "timeseries_metrics" => "value",
        _ => "bytes_total",
    }
}

/// What a downsample's FROM clause yields: an hourly rollup's stored aggregates, or raw rows,
/// spread over their intervals when `flow_spread` says so. The two never combine.
#[derive(Clone, Copy)]
enum RowSource<'a> {
    Rollup(HourlyRollup),
    Raw(Option<&'a FlowSpread>),
}

fn downsample_sql(
    plan: &QueryPlan,
    dataset: Dataset,
    downsample: &crate::parser::DownsampleSpec,
    from: &str,
    where_sql: &str,
    time: &str,
    source: RowSource<'_>,
) -> Result<String> {
    let (rollup, spread) = match source {
        RowSource::Rollup(rollup) => (Some(rollup), None),
        RowSource::Raw(spread) => (None, spread),
    };
    let bucket = downsample.bucket_seconds.max(1);
    let default_field = default_value_field(dataset);
    if is_counter_rate(dataset, downsample) {
        return counter_rate_sql(plan, downsample, from, where_sql, time, default_field);
    }
    let agg = match rollup.and_then(|rollup| rollup_agg(rollup, downsample, default_field)) {
        Some(agg) => agg,
        None => {
            let value = aggregate_field_sql(
                plan,
                downsample.value_field.as_deref().unwrap_or(default_field),
            )?;
            // `flow_spread` admits only the SUM arms below, so each sums the bucket's share.
            let value = match spread {
                Some(spread) => spread.share(&value),
                None => value,
            };
            match downsample.agg {
                crate::parser::DownsampleAgg::Sum => format!("SUM({value})"),
                crate::parser::DownsampleAgg::Avg => format!("AVG({value})"),
                crate::parser::DownsampleAgg::Min => format!("MIN({value})"),
                crate::parser::DownsampleAgg::Max => format!("MAX({value})"),
                crate::parser::DownsampleAgg::Count => "COUNT(*)".to_string(),
                crate::parser::DownsampleAgg::Last => format!("MAX_BY({value}, {time})"),
                // Only flows reach this arm (`is_counter_rate` takes the metric
                // tables). A flow row is already a delta, so its total is the sum.
                crate::parser::DownsampleAgg::Rate | crate::parser::DownsampleAgg::RateSum => {
                    format!("SUM({value})")
                }
            }
        }
    };
    let series = downsample_series_sql(plan, downsample)?;
    let timestamp = match spread {
        Some(spread) => spread.bucket(),
        None => format!("time_slice({time}, INTERVAL {bucket} SECOND)"),
    };
    let body = format!(
        "SELECT {timestamp} AS timestamp, {series} AS series, {agg} AS value FROM {from}{where_sql} GROUP BY 1, 2"
    );
    Ok(finalize_downsample(plan, "", &body))
}

/// A chart's `series` column, as CNPG's `downsample/fields.rs` `series_expr` writes it: the
/// field as text with NULL folded to `''`, or a NULL series when the chart is not split. The
/// parity harness (//integration_tests/srql_parity) found this dialect labelling the unsplit
/// series `'all'` and a NULL dimension (an SNMP scalar with no ifIndex, a CPU sample with no
/// core tag) NULL, where CNPG returns NULL and `''` -- so the same chart grew a differently
/// named series, or lost one, depending on the backend.
fn downsample_series_sql(
    plan: &QueryPlan,
    downsample: &crate::parser::DownsampleSpec,
) -> Result<String> {
    Ok(match downsample.series.as_deref() {
        Some(field) => format!("COALESCE(CAST({} AS STRING), '')", field_sql(plan, field)?),
        None => "CAST(NULL AS STRING)".to_string(),
    })
}

/// Orders and limits a downsample. `body` is the bucketing `SELECT`, ending
/// after its `GROUP BY 1, 2`; `with` is any CTE prefix it reads from, kept at
/// the top level so the wrapped form can still see it.
///
/// A chart is always returned oldest bucket first. When `limit:` is smaller
/// than the number of buckets in the window, `sort:<time>:desc` says which end
/// survives: the newest. That is CNPG's rule (`downsample_keeps_newest`), and
/// every sysmon chart sends it. Ignoring it kept the OLDEST buckets, so a
/// 30-day chart capped at 300 points showed its first 300 hours and stopped.
/// The newest are therefore cut descending inside a derived table and sorted
/// ascending on the way out.
fn finalize_downsample(plan: &QueryPlan, with: &str, body: &str) -> String {
    let limit = plan.limit.max(1);
    let offset = plan.offset.max(0);
    let newest = plan
        .order
        .first()
        .is_some_and(|clause| matches!(clause.direction, crate::parser::OrderDirection::Desc));
    if newest {
        format!(
            "{with}SELECT timestamp, series, value FROM ({body} ORDER BY 1 DESC, 2 ASC \
LIMIT {limit} OFFSET {offset}) windowed ORDER BY 1 ASC, 2 ASC"
        )
    } else {
        format!("{with}{body} ORDER BY 1 ASC, 2 ASC LIMIT {limit} OFFSET {offset}")
    }
}

/// `timeseries_metrics` stores SNMP-style cumulative counters, so a rate over
/// it is the change between consecutive samples, never an aggregate of the
/// stored values. Summing them draws the counter itself: a 1 Gbit/s port whose
/// counter has reached 450 GB reads as "450 GB/s".
fn is_counter_rate(dataset: Dataset, downsample: &crate::parser::DownsampleSpec) -> bool {
    use crate::parser::DownsampleAgg::{Rate, RateSum};
    dataset.raw_table == "timeseries_metrics" && matches!(downsample.agg, Rate | RateSum)
}

/// The StarRocks half of the CNPG rate query (`downsample/sql.rs`), and meant
/// to agree with it sample for sample:
///
/// * the previous sample is found per physical counter -- gateway, agent,
///   metric type, metric name, series key -- not per display series, so one
///   display series collapsing several counters never subtracts one device's
///   counter from another's;
/// * the rate is the delta over the real elapsed time between the two samples;
/// * a decrease is a wrap when adding 2^32 gives a rate a 32-bit counter could
///   produce, and otherwise a reset, which yields no rate rather than a huge
///   negative or positive one;
/// * a display bucket combines its per-sample rates with AVG (`rate`) or SUM
///   (`rate_sum`).
///
/// One CNPG rule has no equivalent: the producer-supplied
/// `max_counter_rate_per_second` ceiling lives in a `metadata` column the
/// warehouse table does not carry. Without it CNPG never adds the 2^64 modulus
/// either, so the two agree wherever that ceiling is absent.
fn counter_rate_sql(
    plan: &QueryPlan,
    downsample: &crate::parser::DownsampleSpec,
    from: &str,
    where_sql: &str,
    time: &str,
    default_field: &str,
) -> Result<String> {
    const COUNTER: &str =
        "gateway_id, COALESCE(agent_id, ''), metric_type, metric_name, series_key";

    let value = aggregate_field_sql(
        plan,
        downsample.value_field.as_deref().unwrap_or(default_field),
    )?;
    let series = downsample_series_sql(plan, downsample)?;
    let combine = match downsample.agg {
        crate::parser::DownsampleAgg::RateSum => "SUM",
        _ => "AVG",
    };
    let bucket = downsample.bucket_seconds.max(1);
    let elapsed = "NULLIF(milliseconds_diff(ts, prev_ts) / 1000.0, 0)";
    let (extra_cols, rate_case) = match plan.entity {
        Entity::GnmiMetrics => (
            format!(
                ", metric_name, unit, series_key, metadata, \
LAG(series_key) OVER (PARTITION BY {COUNTER} ORDER BY {time}) AS prev_series_key, \
LAG(metadata) OVER (PARTITION BY {COUNTER} ORDER BY {time}) AS prev_metadata"
            ),
            super::counter_rate::gnmi_warehouse(
                "v",
                "prev_v",
                elapsed,
                "series_key",
                "prev_series_key",
                "metadata",
                "prev_metadata",
                "unit",
                "metric_name",
            ),
        ),
        Entity::TimeseriesMetrics => {
            let gnmi_case = super::counter_rate::gnmi_warehouse(
                "v",
                "prev_v",
                elapsed,
                "series_key",
                "prev_series_key",
                "metadata",
                "prev_metadata",
                "unit",
                "metric_name",
            );
            let snmp_case = super::counter_rate::warehouse("v", "prev_v", elapsed);
            (
                format!(
                    ", metric_type, metric_name, unit, series_key, metadata, counter_width, \
LAG(series_key) OVER (PARTITION BY {COUNTER} ORDER BY {time}) AS prev_series_key, \
LAG(metadata) OVER (PARTITION BY {COUNTER} ORDER BY {time}) AS prev_metadata"
                ),
                format!("CASE WHEN metric_type = 'gnmi' THEN {gnmi_case} ELSE {snmp_case} END"),
            )
        }
        _ => (
            ", counter_width".to_string(),
            super::counter_rate::warehouse("v", "prev_v", elapsed),
        ),
    };

    let with = format!(
        "WITH ordered AS (\
SELECT {time} AS ts, {series} AS series, {value} AS v{extra_cols}, \
LAG({value}) OVER (PARTITION BY {COUNTER} ORDER BY {time}) AS prev_v, \
LAG({time}) OVER (PARTITION BY {COUNTER} ORDER BY {time}) AS prev_ts \
FROM {from}{where_sql}), \
rated AS (\
SELECT ts, series, {rate_case} AS rate_value \
FROM ordered WHERE prev_v IS NOT NULL) "
    );
    let body = format!(
        "SELECT time_slice(ts, INTERVAL {bucket} SECOND) AS timestamp, series, \
{combine}(rate_value) AS value FROM rated WHERE rate_value IS NOT NULL GROUP BY 1, 2"
    );
    Ok(finalize_downsample(plan, &with, &body))
}

fn stats_group_by(stats: Option<&crate::parser::StatsSpec>) -> Option<String> {
    let raw = stats?.as_raw();
    let lowered = raw.to_ascii_lowercase();
    let idx = lowered.rfind(" by ")?;
    let cols = raw[idx + 4..].trim();
    if cols.is_empty() {
        None
    } else {
        Some(cols.to_string())
    }
}

/// SQL for the `time:<duration>` stats group dimension in the StarRocks dialect.
///
/// `date_trunc` accepts only named units, and the profile builder hardcodes
/// `'hour'`, so an arbitrary duration needs `time_slice`, available in the
/// deployed StarRocks 3.5. Seconds are used directly rather than being reduced to
/// a coarser named unit: silently rounding a requested bucket is the failure this
/// dimension is specified to avoid.
fn starrocks_time_bucket(time_column: &str, duration: &str) -> Result<String> {
    let seconds = crate::parser::parse_group_bucket_seconds(duration)?;
    Ok(format!(
        "time_slice(`{time_column}`, INTERVAL {seconds} SECOND)"
    ))
}

/// One parsed aggregation. `field2` is set only for the two-argument functions.
struct ParsedAgg<'a> {
    function: &'a str,
    field: &'a str,
    field2: Option<&'a str>,
    alias: &'a str,
}

fn parse_aggregations(stats: &crate::parser::StatsSpec) -> Result<Vec<ParsedAgg<'_>>> {
    let raw = stats.as_raw();
    let lowered = raw.to_ascii_lowercase();
    let aggregates = &raw[..lowered.find(" by ").unwrap_or(raw.len())];
    // Paren-aware: `loss_ratio(sent, received)` carries a comma of its own, and
    // splitting on every comma would tear it into two unparseable halves.
    crate::parser::split_top_level_commas(aggregates)
        .into_iter()
        .map(|term| {
            let term = term.trim();
            let lowered = term.to_ascii_lowercase();
            let (call, alias) = lowered
                .find(" as ")
                .map(|idx| (term[..idx].trim(), term[idx + 4..].trim()))
                .ok_or_else(|| {
                    ServiceError::InvalidRequest("aggregation requires an alias".into())
                })?;
            validate_identifier(alias)?;
            let (function, argument) = call
                .split_once('(')
                .and_then(|(function, rest)| {
                    rest.strip_suffix(')')
                        .map(|arg| (function.trim(), arg.trim()))
                })
                .ok_or_else(|| ServiceError::InvalidRequest("invalid aggregation".into()))?;

            let function_lower = function.to_ascii_lowercase();
            if !matches!(
                function_lower.as_str(),
                "count" | "count_distinct" | "sum" | "avg" | "min" | "max" | "loss_ratio" | "wavg"
            ) {
                return Err(ServiceError::InvalidRequest(
                    "unsupported aggregation".into(),
                ));
            }

            if matches!(function_lower.as_str(), "loss_ratio" | "wavg") {
                let mut parts = argument.split(',');
                let first = parts.next().unwrap_or("").trim();
                let second = parts.next().unwrap_or("").trim();
                if parts.next().is_some() || first.is_empty() || second.is_empty() {
                    return Err(ServiceError::InvalidRequest(format!(
                        "{function_lower} requires exactly two arguments"
                    )));
                }
                return Ok(ParsedAgg {
                    function,
                    field: first,
                    field2: Some(second),
                    alias,
                });
            }

            let argument = if argument.is_empty() && function.eq_ignore_ascii_case("count") {
                "*"
            } else {
                argument
            };
            Ok(ParsedAgg {
                function,
                field: argument,
                field2: None,
                alias,
            })
        })
        .collect()
}

fn starrocks_agg(
    plan: &QueryPlan,
    agg: &ParsedAgg<'_>,
    spread: Option<&FlowSpread>,
) -> Result<String> {
    let ParsedAgg {
        function,
        field,
        field2,
        alias,
    } = *agg;
    // Under a spread every flow row appears once per bucket it overlaps. A volume sum adds
    // that bucket's share; anything else reads the row only where it is booked.
    let home = |value: String| match spread {
        Some(spread) => spread.home(&value),
        None => value,
    };

    // Two-argument aggregations. Both must produce the same number the relational
    // builder produces for the same query: a ratio of sums rather than a mean of
    // ratios, and a weighted mean rather than a plain average. A zero or absent
    // denominator yields NULL, never a fabricated zero and never a division
    // error, so "no samples" stays distinguishable from "no loss".
    if let Some(second) = field2 {
        let lhs = home(aggregate_field_sql(plan, field)?);
        let rhs = home(aggregate_field_sql(plan, second)?);
        let expr = match function.to_ascii_lowercase().as_str() {
            "loss_ratio" => loss_ratio_sql(&lhs, &rhs),
            "wavg" => wavg_sql(&lhs, &rhs),
            other => {
                return Err(ServiceError::InvalidRequest(format!(
                    "unsupported two-argument aggregation '{other}'"
                )));
            }
        };
        return Ok(format!("{expr} AS {alias}"));
    }

    let function = function.to_ascii_uppercase();
    let value = match (function.as_str(), field, spread) {
        ("COUNT", "*", None) => "*".to_string(),
        ("COUNT", "*", Some(spread)) => spread.home("1"),
        ("COUNT" | "COUNT_DISTINCT", _, _) => home(field_sql(plan, field)?),
        ("SUM", _, Some(spread)) if flow_spread::is_volume_field(field) => {
            spread.share(&aggregate_field_sql(plan, field)?)
        }
        _ => home(aggregate_field_sql(plan, field)?),
    };
    if function == "COUNT_DISTINCT" {
        Ok(format!("COUNT(DISTINCT {value}) AS {alias}"))
    } else {
        Ok(format!("{function}({value}) AS {alias}"))
    }
}

/// `loss_ratio(sent, received)`: `100 * (SUM(sent) - SUM(received)) / SUM(sent)`,
/// the CNPG formula (`mtr_hops::pg_loss_ratio_expr`). A group whose sent total
/// is zero or NULL is NULL, not 0.
fn loss_ratio_sql(sent: &str, received: &str) -> String {
    format!(
        "CASE WHEN COALESCE(SUM({sent}), 0) > 0 THEN \
         100.0 * (CAST(SUM({sent}) AS DOUBLE) - CAST(COALESCE(SUM({received}), 0) AS DOUBLE)) \
         / CAST(SUM({sent}) AS DOUBLE) ELSE NULL END"
    )
}

/// `wavg(value, weight)`: `SUM(value * weight) / SUM(weight)` with a NULL weight
/// counted as 0, the CNPG formula (`mtr_hops::pg_wavg_expr`). A zero total
/// weight is NULL.
fn wavg_sql(value: &str, weight: &str) -> String {
    format!(
        "CASE WHEN SUM(COALESCE({weight}, 0)) > 0 THEN \
         SUM(CAST({value} AS DOUBLE) * CAST(COALESCE({weight}, 0) AS DOUBLE)) \
         / CAST(SUM(COALESCE({weight}, 0)) AS DOUBLE) ELSE NULL END"
    )
}

fn aggregate_field_sql(plan: &QueryPlan, field: &str) -> Result<String> {
    let value = field_sql(plan, field)?;
    if matches!(plan.entity, Entity::Flows | Entity::AttributedFlows)
        && flow_spread::is_volume_field(field)
    {
        let rate = field_sql(plan, "sampling_rate")?;
        Ok(format!(
            "(CAST(COALESCE({value}, 0) AS DOUBLE) * GREATEST(COALESCE({rate}, 1), 1))"
        ))
    } else {
        Ok(value)
    }
}

pub(super) fn validate_identifier(value: &str) -> Result<()> {
    if value.is_empty()
        || !value
            .bytes()
            .enumerate()
            .all(|(i, c)| c == b'_' || c.is_ascii_alphabetic() || (i > 0 && c.is_ascii_digit()))
    {
        return Err(ServiceError::InvalidRequest(
            "invalid StarRocks identifier".into(),
        ));
    }
    Ok(())
}

fn field_sql(plan: &QueryPlan, field: &str) -> Result<String> {
    let dataset = dataset_for(&plan.entity).unwrap();
    let field = if matches!(plan.entity, Entity::Logs) && field == "message" {
        "body"
    } else {
        field
    };
    let flow = matches!(plan.entity, Entity::Flows | Entity::AttributedFlows);
    let qualified = flow
        && (plan_mentions(plan, &["direction"])
            || filters_on_flow_cidr(plan)
            || !flow_cidr_groups(plan)?.is_empty()
            || !catalog_joins(plan, dataset)?.is_empty());
    let column = |name: &str| {
        if qualified {
            format!("f.{name}")
        } else {
            name.to_string()
        }
    };
    if flow {
        if let Some(sql) = flow_filters::row_field(field, &column) {
            return Ok(sql);
        }
        match field {
            "direction" => return Ok(column("direction")),
            "protocol_group" | "proto_group" => {
                return Ok(FLOW_PROTOCOL_GROUP_SQL.replace("protocol_num", &column("protocol_num")));
            }
            "bytes_total" => {
                return Ok(FLOW_BYTES_TOTAL_SQL
                    .replace("bytes_total", &column("bytes_total"))
                    .replace("bytes_in", &column("bytes_in"))
                    .replace("bytes_out", &column("bytes_out")));
            }
            "packets_total" => {
                return Ok(FLOW_PACKETS_TOTAL_SQL
                    .replace("packets_total", &column("packets_total"))
                    .replace("packets_in", &column("packets_in"))
                    .replace("packets_out", &column("packets_out")));
            }
            "src_ip" => return Ok(column("src_endpoint_ip")),
            "dst_ip" => return Ok(column("dst_endpoint_ip")),
            "src_port" => return Ok(column("src_endpoint_port")),
            "dst_port" => return Ok(column("dst_endpoint_port")),
            // The ingest-time classifier stamp (issue #4851): the same label
            // CNPG computes at query time. Pre-migration rows are NULL and
            // read as 'unknown'.
            "app" => {
                return Ok(format!("COALESCE({}, 'unknown')", column("app")));
            }
            "hostname" | "device_name" => return Ok("dev.hostname".into()),
            "in_if_name" => return Ok("COALESCE(in_if.if_name, 'Unknown')".into()),
            "out_if_name" => return Ok("COALESCE(out_if.if_name, 'Unknown')".into()),
            "in_if_speed_bps" => {
                return Ok("COALESCE(CAST(in_if.if_speed_bps AS STRING), 'Unknown')".into());
            }
            "out_if_speed_bps" => {
                return Ok("COALESCE(CAST(out_if.if_speed_bps AS STRING), 'Unknown')".into());
            }
            "exporter_name" => return Ok("COALESCE(exp.exporter_name, 'Unknown')".into()),
            "tcp_flags_label" | "tcp_flag" => {
                return Ok(tcp_flags_label_sql(&column("tcp_flags")));
            }
            "duration_bucket" | "duration" => {
                return Ok(duration_bucket_sql(
                    &column("start_time"),
                    &column("end_time"),
                ));
            }
            "src_country_iso2" | "src_country" => {
                return Ok("COALESCE(src_geo.country_iso2, 'Unknown')".into());
            }
            "dst_country_iso2" | "dst_country" => {
                return Ok("COALESCE(dst_geo.country_iso2, 'Unknown')".into());
            }
            _ => {}
        }
        // Computed once per row by `cidr_label_source`, which every grouping on one is
        // compiled over.
        if let Some(group) = flow_cidr_group(field) {
            let (endpoint, prefix) = group?;
            return Ok(column(&cidr_label_column(endpoint, prefix)));
        }
    }
    if dataset.raw_table == "timeseries_metrics"
        && let Some(key) = metric_tag_key(field)?
    {
        // `tags` is a JSON document in a VARCHAR. The key is quoted in the path
        // so a hyphen in it is part of the name, not an operator.
        return Ok(format!(
            "get_json_string({}, '$.\"{key}\"')",
            column("tags")
        ));
    }
    let fields = match dataset.raw_table {
        "ocsf_network_activity" => {
            "id device_uid agent_id time event_type flow_source uid container_id public_endpoint src_endpoint_ip dst_endpoint_ip src_endpoint_port dst_endpoint_port protocol_num protocol_name direction_label dst_service_label app start_time end_time src_as_number dst_as_number tcp_flags partition input_snmp output_snmp src_mac dst_mac src_mac_vendor dst_mac_vendor src_hosting_provider dst_hosting_provider protocol_source direction_source dst_service_source src_prefix_tags dst_prefix_tags bytes_in bytes_out packets_in packets_out sampling_rate attribution_version sampler_address pid comm cmdline workload_identity"
        }
        "timeseries_metrics" => {
            "timestamp gateway_id series_key agent_id metric_name metric_type device_id value unit if_index partition scale is_delta counter_width target_device_ip tags usage_percent"
        }
        "logs" => {
            "id timestamp ingest_identity severity_text severity_number body service_name source ingest_agent_id ingest_partition trace_id span_id event_name source_ip service_version observed_timestamp trace_flags service_instance scope_name scope_version created_at"
        }
        "events" => {
            "id time class_uid category_uid type_uid activity_id severity_id severity source src_endpoint_ip firewall_rule_name source_type message activity_name status status_id status_code status_detail log_name log_provider log_level trace_id span_id"
        }
        _ => "",
    };
    if fields.split_whitespace().any(|name| name == field) {
        if field == "partition" {
            return Ok(column("`partition`"));
        }
        Ok(column(field))
    } else {
        Err(ServiceError::InvalidRequest(format!(
            "unsupported StarRocks field: {field}"
        )))
    }
}

// Bit order and names are `FlowEnrichment.@tcp_flag_bits`; the warehouse keeps
// only the integer, so the label is rebuilt from it, in CWR..FIN order joined
// by ','.
//
// A flow without TCP flags is labelled 'none': a NULL mask (ingest writes a zero
// mask as NULL, so this is every UDP and ICMP flow), a zero mask, a mask with
// none of the eight known bits, and a negative mask, which the enrichment
// decodes to no labels rather than reading its sign-extended bits. CNPG
// labelled these '', which charts as a blank slice that the UI's 'unknown'
// fallback does not catch. Flows have no CNPG read path any more, so 'none' is
// the product's behaviour and a deliberate improvement on that '', not a parity
// break. It is not 'Unknown' either: the flags are known, and there are none.
const TCP_FLAG_BITS: [(u16, &str); 8] = [
    (128, "CWR"),
    (64, "ECE"),
    (32, "URG"),
    (16, "ACK"),
    (8, "PSH"),
    (4, "RST"),
    (2, "SYN"),
    (1, "FIN"),
];

fn tcp_flags_label_sql(tcp_flags: &str) -> String {
    let labels = TCP_FLAG_BITS
        .iter()
        .map(|(bit, name)| format!("IF(BITAND({tcp_flags}, {bit}) = 0, NULL, '{name}')"))
        .collect::<Vec<_>>()
        .join(", ");
    format!(
        "CASE WHEN {tcp_flags} IS NULL OR {tcp_flags} < 0 OR BITAND({tcp_flags}, 255) = 0 THEN 'none' ELSE CONCAT_WS(',', {labels}) END"
    )
}

// Same edges as CNPG's FLOW_DURATION_BUCKET_EXPR, in whole milliseconds so the
// comparison stays integral.
fn duration_bucket_sql(start_time: &str, end_time: &str) -> String {
    let elapsed = format!("MILLISECONDS_DIFF({end_time}, {start_time})");
    format!(
        "CASE WHEN {start_time} IS NULL OR {end_time} IS NULL THEN 'unknown' WHEN {elapsed} < 1000 THEN '<1s' WHEN {elapsed} < 10000 THEN '1-10s' WHEN {elapsed} < 60000 THEN '10-60s' WHEN {elapsed} < 300000 THEN '1-5m' ELSE '>5m' END"
    )
}

/// The tag a metric field names, if it names one: `tags.<key>`, or `core_id`,
/// the shorter spelling the per-core CPU chart has always used for
/// `tags.core_id`. CNPG reads these with `tags->>'<key>'`
/// (`downsample/fields.rs`); without them here that chart, and any series split
/// by a tag, failed outright the moment metrics were read from the warehouse.
///
/// The key is interpolated into SQL, so it passes the same validator CNPG uses
/// before it gets anywhere near a string.
fn metric_tag_key(field: &str) -> Result<Option<&str>> {
    let key = match field {
        "core_id" => "core_id",
        "interface" => "interface",
        "collector_id" => "producer_id",
        other => match other.strip_prefix("tags.") {
            Some(key) => key,
            None => return Ok(None),
        },
    };
    if !super::filters_common::is_valid_jsonb_key(key) {
        return Err(ServiceError::InvalidRequest(format!(
            "invalid tag key '{key}'"
        )));
    }
    Ok(Some(key))
}

// Whether an endpoint falls inside a configured local CIDR, for the flow's
// partition. `lc` is the single row `direction_source` cross joins in, holding
// every enabled CIDR as three parallel arrays.
//
// CNPG asks this with a correlated EXISTS over a range test. StarRocks refuses
// that outright ("Not support Non-EQ correlated predicate in correlated
// subquery"), and a join against the CIDR rows would count a flow once per
// matching row, so nested CIDRs -- a /8 holding a /24 -- would double its bytes.
// A lambda over arrays on a one-row join can do neither: the row count is the
// flow count by construction. With no CIDRs configured the arrays are NULL,
// the match is NULL, and the CASE falls through to the persisted label.
fn direction_sql() -> String {
    let local = |endpoint: &str| {
        format!(
            "any_match((a, b, q) -> LENGTH(f.{endpoint}_ip_hex) = LENGTH(a) AND f.{endpoint}_ip_hex BETWEEN a AND b AND (q IS NULL OR q = f.`partition`), lc.firsts, lc.lasts, lc.parts)"
        )
    };
    let src = local("src");
    let dst = local("dst");
    format!(
        "CASE WHEN {src} AND {dst} THEN 'bidirectional' WHEN {dst} THEN 'ingress' WHEN {src} THEN 'egress' ELSE COALESCE(f.direction_label, 'unknown') END"
    )
}

// PARTITION is a reserved word in StarRocks; unquoted it is a syntax error.
fn local_cidrs_sql() -> String {
    format!(
        "(SELECT ARRAY_AGG(first_ip_hex) AS firsts, ARRAY_AGG(last_ip_hex) AS lasts, ARRAY_AGG(`partition`) AS parts FROM {CNPG_CATALOG}.netflow_local_cidrs_catalog WHERE enabled) lc"
    )
}

fn direction_source(table: &str) -> String {
    format!(
        "(SELECT f.*, {} AS direction FROM {} f CROSS JOIN {})",
        direction_sql(),
        ip_hex_source(table),
        local_cidrs_sql()
    )
}

// The flow table with each endpoint as fixed-width lowercase hex -- 8 digits
// for IPv4, 32 for IPv6 -- so that address order is string order. StarRocks has
// no inet type; this is the one representation every containment test here
// compares against.
fn ip_hex_source(table: &str) -> String {
    let normalized = |col: &str| {
        format!(
            "LOWER(CASE WHEN LOCATE(':', {col}) > 0 AND LOCATE('.', {col}) > 0 THEN CONCAT(REGEXP_REPLACE({col}, '[^:]+$', ''), SUBSTRING(LPAD(HEX(INET_ATON(SUBSTRING_INDEX({col}, ':', -1))), 8, '0'), 1, 4), ':', SUBSTRING(LPAD(HEX(INET_ATON(SUBSTRING_INDEX({col}, ':', -1))), 8, '0'), 5, 4)) ELSE {col} END)"
        )
    };
    format!(
        "(SELECT normalized.*, {} AS src_ip_hex, {} AS dst_ip_hex FROM (SELECT *, {} AS src_ip_normalized, {} AS dst_ip_normalized FROM {table}) normalized)",
        ip_hex_sql("src_ip_normalized"),
        ip_hex_sql("dst_ip_normalized"),
        normalized("src_endpoint_ip"),
        normalized("dst_endpoint_ip"),
    )
}

fn filters_on_flow_cidr(plan: &QueryPlan) -> bool {
    matches!(plan.entity, Entity::Flows | Entity::AttributedFlows)
        && plan
            .filters
            .iter()
            .any(|filter| matches!(filter.field.as_str(), "src_cidr" | "dst_cidr" | "cidr"))
}

/// A `src_cidr:<n>` / `dst_cidr:<n>` grouping field: the endpoint it groups and the
/// prefix length, validated as CNPG's `FlowGroupSpec::parse` validates it. `None` for any
/// other field.
fn flow_cidr_group(field: &str) -> Option<Result<(&'static str, u8)>> {
    let field = field.trim();
    let (endpoint, bits) = if let Some(bits) = field.strip_prefix("src_cidr:") {
        ("src", bits)
    } else {
        let bits = field.strip_prefix("dst_cidr:")?;
        ("dst", bits)
    };
    let prefix = match bits.trim().parse::<u8>() {
        Ok(prefix) if prefix <= 128 => Ok((endpoint, prefix)),
        Ok(prefix) => Err(ServiceError::InvalidRequest(format!(
            "CIDR prefix length must be <= 128 (got {prefix})"
        ))),
        Err(_) => Err(ServiceError::InvalidRequest(format!(
            "invalid CIDR prefix length in group-by: '{field}'"
        ))),
    };
    Some(prefix)
}

fn cidr_label_column(endpoint: &str, prefix: u8) -> String {
    format!("{endpoint}_cidr_{prefix}")
}

/// Every distinct CIDR grouping a flow query asks for, as a stats group or a chart series.
fn flow_cidr_groups(plan: &QueryPlan) -> Result<Vec<(&'static str, u8)>> {
    if !matches!(plan.entity, Entity::Flows | Entity::AttributedFlows) {
        return Ok(Vec::new());
    }
    let mut fields: Vec<String> = stats_group_by(plan.stats.as_ref())
        .map(|cols| cols.split(',').map(|col| col.trim().to_string()).collect())
        .unwrap_or_default();
    if let Some(series) = plan.downsample.as_ref().and_then(|d| d.series.clone()) {
        fields.push(series);
    }
    let mut groups = Vec::new();
    for field in &fields {
        if let Some(group) = flow_cidr_group(field) {
            let group = group?;
            if !groups.contains(&group) {
                groups.push(group);
            }
        }
    }
    Ok(groups)
}

// The flow source with each requested subnet label as a column, so that the grouping, the
// select list and the `other:true` tie-break all name one computed value.
fn cidr_label_source(base: String, groups: &[(&str, u8)]) -> String {
    if groups.is_empty() {
        return base;
    }
    let labels = groups
        .iter()
        .map(|(endpoint, prefix)| {
            format!(
                "{} AS {}",
                cidr_label_sql(&format!("labeled.{endpoint}_ip_hex"), *prefix),
                cidr_label_column(endpoint, *prefix)
            )
        })
        .collect::<Vec<_>>()
        .join(", ");
    format!("(SELECT labeled.*, {labels} FROM {base} labeled)")
}

// The subnet an endpoint falls in, byte for byte as CNPG prints
// `network(set_masklen(ip, n))::text`: the network address with its length, host bits
// cleared, `192.0.2.0/24` or `2001:db8::/48`. An IPv4 address is masked at no more than its
// 32 bits, so a `/48` groups IPv4 flows by host, as CNPG's `cidr_group_expr` does. An
// address with no `ip_hex_source` encoding is `Unknown`, CNPG's label for one `try_inet`
// cannot parse.
//
// It works on the fixed-width hex, one field at a time: an octet or a 16-bit word the prefix
// covers is kept, one it does not is '0', and the one it cuts is masked with `bitand`. IPv4
// is then four decimal octets. IPv6 is eight lowercase words without leading zeros,
// `:w0:w1:...:w7:`, handed to `ipv6_text_sql`.
//
// Each lambda names its input once. The hex is a large expression that StarRocks inlines at
// every reference, and a label built from it directly references it once per field, past
// the analyzer's expression limit (see `flow_cidr_filter_sql`).
fn cidr_label_sql(hex: &str, prefix: u8) -> String {
    let v4 = prefix.min(32);
    let octets = (0..4u8)
        .map(|i| hex_field_sql("h", i * 2 + 1, 8, v4.saturating_sub(i * 8).min(8), 10))
        .collect::<Vec<_>>()
        .join(", '.', ");
    let words = (0..8u8)
        .map(|j| {
            hex_field_sql(
                "h",
                j * 4 + 1,
                16,
                prefix.saturating_sub(j * 16).min(16),
                16,
            )
        })
        .collect::<Vec<_>>()
        .join(", ':', ");
    format!(
        "array_map(s -> CASE WHEN s IS NULL THEN 'Unknown' WHEN SUBSTRING(s, 1, 1) <> ':' THEN s ELSE CONCAT({}, '/{prefix}') END, array_map(h -> CASE LENGTH(h) WHEN 8 THEN CONCAT({octets}, '/{v4}') WHEN 32 THEN CONCAT(':', {words}, ':') END, [{hex}]))[1]",
        ipv6_text_sql("s")
    )
}

// One `bits`-wide field of the hex in `var`, starting at the 1-based digit `start`, with
// only its top `keep` bits, as text in `base` (10 for an octet, 16 for a word: lowercase, no
// leading zeros).
fn hex_field_sql(var: &str, start: u8, bits: u8, keep: u8, base: u8) -> String {
    let digits = format!("SUBSTRING({var}, {start}, {})", bits / 4);
    let text = |value: String| {
        if base == 16 {
            format!("LOWER({value})")
        } else {
            value
        }
    };
    match keep {
        0 => "'0'".to_string(),
        keep if keep == bits => text(format!("CONV({digits}, 16, {base})")),
        keep => {
            let field = (1u32 << bits) - 1;
            let mask = field & !((1u32 << (bits - keep)) - 1);
            text(format!(
                "CONV(bitand(CAST(CONV({digits}, 16, 10) AS BIGINT), {mask}), 10, {base})"
            ))
        }
    }
}

// An IPv6 network as Postgres prints it (`pg_inet_net_ntop`), from its eight words as
// `:w0:w1:...:w7:`: the first of the longest runs of two or more zero words becomes `::`
// (RFC 5952), and an address in `::/96` or `::ffff:0:0/96` whose run is exactly its leading
// zeros ends in dotted decimal (`::ffff:192.0.2.0`), as Postgres writes a compatible or
// mapped IPv4 address.
//
// The runs are tried longest first, so the first match is the run Postgres picks. It is
// replaced by a marker, the delimiting colons are dropped, and the marker becomes `::`, which
// covers a run at the start, in the middle and at the end alike.
fn ipv6_text_sql(s: &str) -> String {
    // `SUBSTRING` of the padded word: its high byte at 1, its low byte at 3.
    let byte = |part: u8, at: u8| {
        format!("CONV(SUBSTRING(LPAD(SPLIT_PART({s}, ':', {part}), 4, '0'), {at}, 2), 16, 10)")
    };
    let dotted = format!(
        "CONCAT({}, '.', {}, '.', {}, '.', {})",
        byte(8, 1),
        byte(8, 3),
        byte(9, 1),
        byte(9, 3)
    );
    let runs = (2..=8usize)
        .rev()
        .map(|zeros| {
            let run = format!(":{}", "0:".repeat(zeros));
            format!(
                "WHEN LOCATE('{run}', {s}) > 0 THEN CONCAT(SUBSTRING({s}, 1, LOCATE('{run}', {s}) - 1), '|', SUBSTRING({s}, LOCATE('{run}', {s}) + {}))",
                run.len()
            )
        })
        .collect::<Vec<_>>()
        .join(" ");
    format!(
        "CASE WHEN {s} LIKE ':0:0:0:0:0:ffff:%' THEN CONCAT('::ffff:', {dotted}) WHEN {s} LIKE ':0:0:0:0:0:0:%' AND {s} NOT LIKE ':0:0:0:0:0:0:0:%' THEN CONCAT('::', {dotted}) ELSE REPLACE(REGEXP_REPLACE(CASE {runs} ELSE {s} END, '^:|:$', ''), '|', '::') END"
    )
}

// CNPG asks `try_inet(ip) <<= cidr`, or `<<= ANY(cidr[])` for a list. Here each
// CIDR becomes its first and last address in the `ip_hex_source` encoding. The
// length test keeps the families apart, as inet containment does: an IPv4 flow
// is never inside an IPv6 prefix.
//
// An address that is NULL or does not parse has a NULL hex. It is inside no
// CIDR, so it fails the positive test and passes the negated one -- the
// `try_inet(...) IS NULL OR NOT (...)` of CNPG's stats path, which is the path
// these aggregate queries took.
//
// The lambda is there to name the hex once. StarRocks inlines the derived
// column into the predicate, and the three references a plain range test makes
// put the expression past its 10000-node analyzer limit ("Expression too
// complex"). A list ORs its ranges inside the same lambda for the same reason.
fn flow_cidr_filter_sql(filter: &Filter, endpoint: &str) -> Result<String> {
    use crate::parser::FilterOp;
    let (cidrs, negated): (Vec<&str>, bool) = match filter.op {
        FilterOp::Eq | FilterOp::NotEq => (
            vec![filter.value.as_scalar()?],
            matches!(filter.op, FilterOp::NotEq),
        ),
        FilterOp::In | FilterOp::NotIn => (
            filter.value.as_list()?.iter().map(String::as_str).collect(),
            matches!(filter.op, FilterOp::NotIn),
        ),
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "{endpoint}_cidr filter only supports equality or list matching"
            )));
        }
    };
    if cidrs.is_empty() {
        return Err(ServiceError::InvalidRequest("empty filter list".into()));
    }
    let ranges = cidrs
        .iter()
        .map(|cidr| {
            let (first, last) = cidr_hex_bounds(cidr)?;
            Ok(format!(
                "(LENGTH(h) = {} AND h BETWEEN '{first}' AND '{last}')",
                first.len()
            ))
        })
        .collect::<Result<Vec<_>>>()?
        .join(" OR ");
    let test = if negated {
        format!("h IS NULL OR NOT ({ranges})")
    } else {
        ranges
    };
    Ok(format!("any_match(h -> {test}, [f.{endpoint}_ip_hex])"))
}

fn cidr_hex_bounds(value: &str) -> Result<(String, String)> {
    let cidr = normalize_cidr_literal(value)?;
    let (ip, prefix) = cidr
        .split_once('/')
        .ok_or_else(|| ServiceError::InvalidRequest("CIDR must be like 10.0.0.0/24".into()))?;
    let prefix: u32 = prefix.parse().map_err(|_| {
        ServiceError::InvalidRequest("CIDR must contain a valid prefix length".into())
    })?;
    let ip: std::net::IpAddr = ip.parse().map_err(|_| {
        ServiceError::InvalidRequest("CIDR must contain a valid IPv4/IPv6 address".into())
    })?;
    let (address, bits, digits) = match ip {
        std::net::IpAddr::V4(v4) => (u128::from(u32::from(v4)), 32, 8),
        std::net::IpAddr::V6(v6) => (u128::from(v6), 128, 32),
    };
    let host_mask = match bits - prefix {
        0 => 0,
        host_bits => u128::MAX >> (128 - host_bits),
    };
    // Postgres refuses a `cidr` with bits set right of the mask, so CNPG never
    // answers such a filter; widening it to its network here would.
    if address & host_mask != 0 {
        return Err(ServiceError::InvalidRequest(
            "CIDR must not have bits set to the right of the prefix".into(),
        ));
    }
    Ok((
        format!("{address:0digits$x}"),
        format!("{:0digits$x}", address | host_mask),
    ))
}

fn ip_hex_sql(ip: &str) -> String {
    let left = format!("SPLIT_PART({ip}, '::', 1)");
    let right = format!("SPLIT_PART({ip}, '::', 2)");
    let left_count = format!("IF({left} = '', 0, ARRAY_LENGTH(SPLIT({left}, ':')))");
    let right_count = format!("IF({right} = '', 0, ARRAY_LENGTH(SPLIT({right}, ':')))");
    let mut groups = Vec::new();
    for i in 1..=8 {
        groups.push(format!("CASE WHEN LOCATE('::', {ip}) = 0 THEN LPAD(SPLIT_PART({ip}, ':', {i}), 4, '0') WHEN {i} <= {left_count} THEN LPAD(SPLIT_PART({left}, ':', {i}), 4, '0') WHEN {i} > 8 - {right_count} THEN LPAD(SPLIT_PART({right}, ':', {i} - 8 + {right_count}), 4, '0') ELSE '0000' END"));
    }
    let group_pattern = "^([0-9a-f]{1,4}(:[0-9a-f]{1,4})*)?$";
    format!(
        "CASE WHEN LOCATE(':', {ip}) = 0 THEN LOWER(LPAD(HEX(INET_ATON({ip})), 8, '0')) WHEN {ip} REGEXP '^[0-9a-f]{{1,4}}(:[0-9a-f]{{1,4}}){{7}}$' OR (LOCATE('::', {ip}) > 0 AND {left} REGEXP '{group_pattern}' AND {right} REGEXP '{group_pattern}' AND LOCATE('::', SUBSTRING({ip}, LOCATE('::', {ip}) + 2)) = 0 AND {left_count} + {right_count} < 8) THEN CONCAT({}) ELSE NULL END",
        groups.join(", ")
    )
}

fn quoted(column: &str) -> String {
    format!("`{column}`")
}

fn integer_filter_sql<T: std::fmt::Display>(
    field: &str,
    filter: &Filter,
    parse: fn(&str) -> Result<T>,
) -> Result<String> {
    use crate::parser::FilterOp;
    match filter.op {
        FilterOp::In | FilterOp::NotIn => {
            let literals = list_values(filter)?
                .iter()
                .map(|raw| parse(raw).map(|value| value.to_string()))
                .collect::<Result<Vec<_>>>()?;
            let op = if matches!(filter.op, FilterOp::In) {
                "IN"
            } else {
                "NOT IN"
            };
            Ok(format!("{} {op} ({})", quoted(field), literals.join(", ")))
        }
        _ => {
            let sql_op = numeric_op_sql(field, &filter.op, true)?;
            let value = parse(filter.value.as_scalar()?)?;
            Ok(format!("{} {sql_op} {value}", quoted(field)))
        }
    }
}

fn float_filter_sql(field: &str, filter: &Filter, keep_null: bool) -> Result<String> {
    use crate::parser::FilterOp;
    let sql_op = numeric_op_sql(field, &filter.op, false)?;
    let value = parse_f64(filter.value.as_scalar()?)?;
    let col = quoted(field);
    let predicate = format!("{col} {sql_op} {value}");
    if keep_null && matches!(filter.op, FilterOp::NotEq) {
        Ok(format!("({col} IS NULL OR {predicate})"))
    } else {
        Ok(predicate)
    }
}

fn numeric_op_sql(
    field: &str,
    op: &crate::parser::FilterOp,
    allow_lists: bool,
) -> Result<&'static str> {
    use crate::parser::FilterOp;
    match op {
        FilterOp::Eq => Ok("="),
        FilterOp::NotEq => Ok("<>"),
        FilterOp::Gt => Ok(">"),
        FilterOp::Gte => Ok(">="),
        FilterOp::Lt => Ok("<"),
        FilterOp::Lte => Ok("<="),
        _ => Err(ServiceError::InvalidRequest(if allow_lists {
            format!("{field} supports equality, ordered, and list comparisons")
        } else {
            format!("{field} supports equality and ordered comparisons")
        })),
    }
}

fn parse_i64(raw: &str) -> Result<i64> {
    raw.parse::<i64>()
        .map_err(|_| ServiceError::InvalidRequest(format!("invalid integer '{raw}'")))
}

fn parse_f64(raw: &str) -> Result<f64> {
    raw.parse::<f64>()
        .ok()
        .filter(|value| value.is_finite())
        .ok_or_else(|| ServiceError::InvalidRequest(format!("invalid float '{raw}'")))
}

fn filter_sql(plan: &QueryPlan, filter: &Filter) -> Result<String> {
    use crate::parser::FilterOp;
    if matches!(plan.entity, Entity::Flows | Entity::AttributedFlows)
        && let Some(sql) = flow_filters::predicate(plan, filter)?
    {
        return Ok(sql);
    }
    if let Some(dataset) = dataset_for(&plan.entity)
        && let Some(predicate) = dataset_filter_sql(dataset, filter)?
    {
        return Ok(predicate);
    }
    let field = field_sql(plan, &filter.field)?;
    let is_direction = matches!(plan.entity, Entity::Flows | Entity::AttributedFlows)
        && filter.field == "direction";
    let literal = |value: &str| {
        sql_literal(if is_direction {
            direction_value(value)
        } else {
            value
        })
    };
    let op = match filter.op {
        FilterOp::Eq => "=",
        FilterOp::NotEq => "!=",
        FilterOp::Gt => ">",
        FilterOp::Gte => ">=",
        FilterOp::Lt => "<",
        FilterOp::Lte => "<=",
        FilterOp::Like => "LIKE",
        FilterOp::NotLike => "NOT LIKE",
        FilterOp::In | FilterOp::NotIn => {
            let values = filter.value.as_list()?;
            if values.is_empty() {
                return Err(ServiceError::InvalidRequest("empty filter list".into()));
            }
            let op = if matches!(filter.op, FilterOp::In) {
                "IN"
            } else {
                "NOT IN"
            };
            return Ok(format!(
                "{field} {op} ({})",
                values
                    .iter()
                    .map(|v| literal(v))
                    .collect::<Vec<_>>()
                    .join(", ")
            ));
        }
    };
    Ok(format!(
        "{field} {op} {}",
        literal(filter.value.as_scalar()?)
    ))
}

// The classifier names a flow by which end is local: both, the destination,
// the source, or neither. The UI names the same four cases from the network's
// point of view, and those are the words its direction chips send. Without
// this the chips matched nothing, on either backend.
fn direction_value(value: &str) -> &str {
    match value.to_ascii_lowercase().as_str() {
        "internal" => "bidirectional",
        "inbound" => "ingress",
        "outbound" => "egress",
        "external" => "unknown",
        _ => value,
    }
}

/// A text filter as the CNPG row and stats builders write it (the OTel metric
/// and trace builders and `apply_text_filter!`). `ILIKE` is
/// `LOWER(column) LIKE LOWER(pattern)`. An empty list filters nothing on
/// either path. The row path (`apply_text_filter!`) keeps NULL rows under a
/// negation; the stats path (`build_text_clause`) drops them.
pub(super) fn text_predicate(
    column: &str,
    filter: &Filter,
    keep_null: bool,
) -> Result<Option<String>> {
    text_predicate_on(&format!("`{column}`"), filter, keep_null)
}

/// `text_predicate` over a SQL expression rather than a column name.
pub(super) fn text_predicate_on(
    column: &str,
    filter: &Filter,
    keep_null: bool,
) -> Result<Option<String>> {
    use crate::parser::FilterOp;
    let negation = |predicate: String| {
        if keep_null {
            format!("({column} IS NULL OR {predicate})")
        } else {
            predicate
        }
    };
    let like = |value: &str| {
        format!(
            "LOWER({column}) LIKE {}",
            sql_literal(&value.to_lowercase())
        )
    };
    Ok(Some(match filter.op {
        FilterOp::Eq => format!("{column} = {}", sql_literal(filter.value.as_scalar()?)),
        FilterOp::NotEq => negation(format!(
            "{column} <> {}",
            sql_literal(filter.value.as_scalar()?)
        )),
        FilterOp::Like => like(filter.value.as_scalar()?),
        FilterOp::NotLike => negation(format!("NOT {}", like(filter.value.as_scalar()?))),
        FilterOp::In | FilterOp::NotIn => {
            let values = filter.value.as_list()?;
            if values.is_empty() {
                return Ok(None);
            }
            let list = literal_list(values.iter().map(String::as_str));
            if matches!(filter.op, FilterOp::In) {
                format!("{column} IN ({list})")
            } else {
                negation(format!("{column} NOT IN ({list})"))
            }
        }
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported operator for text filter: {:?}",
                filter.op
            )));
        }
    }))
}

/// A sort direction with Postgres's NULL placement, which is the opposite of StarRocks's default.
pub(super) fn pg_order_sql(direction: OrderDirection) -> &'static str {
    match direction {
        OrderDirection::Asc => "ASC NULLS LAST",
        OrderDirection::Desc => "DESC NULLS FIRST",
    }
}

pub(super) fn sql_literal(value: &str) -> String {
    format!(
        "'{}'",
        value
            .replace('\\', "\\\\")
            .replace('\0', "\\0")
            .replace('\'', "''")
    )
}

fn escape_like_pattern(value: &str) -> String {
    let mut escaped = String::with_capacity(value.len());
    for ch in value.chars() {
        match ch {
            '\\' => escaped.push_str("\\\\"),
            '_' => escaped.push_str("\\_"),
            _ => escaped.push(ch),
        }
    }
    escaped
}

fn device_scope_sql(plan: &QueryPlan, filter: &Filter) -> Result<String> {
    use crate::parser::FilterOp;
    if !matches!(filter.op, FilterOp::Eq | FilterOp::NotEq) {
        return Err(ServiceError::InvalidRequest(
            "device_id only supports equality".into(),
        ));
    }
    let uid = sql_literal(filter.value.as_scalar()?);
    let addresses = format!(
        "SELECT d.ip FROM {CNPG_CATALOG}.ocsf_devices d WHERE d.uid = {uid} AND d.ip IS NOT NULL AND d.ip <> '' UNION SELECT das.alias_value FROM {CNPG_CATALOG}.device_alias_states das WHERE das.device_id = {uid} AND das.alias_type = 'ip' AND das.state IN ('detected', 'confirmed', 'updated')"
    );
    let samplers = format!(
        "SELECT ec.sampler_address FROM {CNPG_CATALOG}.netflow_exporter_cache ec WHERE ec.device_uid = {uid}"
    );
    let src = field_sql(plan, "src_endpoint_ip")?;
    let dst = field_sql(plan, "dst_endpoint_ip")?;
    let sampler = field_sql(plan, "sampler_address")?;
    let predicate =
        format!("({src} IN ({addresses}) OR {dst} IN ({addresses}) OR {sampler} IN ({samplers}))");
    Ok(if matches!(filter.op, FilterOp::NotEq) {
        format!("NOT {predicate}")
    } else {
        predicate
    })
}

fn order_sql(plan: &QueryPlan, time_column: &str) -> Result<String> {
    let logs = matches!(plan.entity, Entity::Logs);
    let events = matches!(plan.entity, Entity::Events);
    let groups = stats_group_aliases(plan);
    // CNPG ranks grouped log and event stats by the group keys when the
    // query's own sort leaves a tie or there is none (query/logs/stats.rs,
    // query/stats_common.rs), so a limited page holds the same groups on both
    // stores.
    let tie_groups = |ordered: &[String]| {
        groups
            .iter()
            .filter(|group| logs || (events && !ordered.contains(*group)))
            .map(|group| format!("{group} {}", pg_order_sql(OrderDirection::Asc)))
            .collect::<Vec<_>>()
    };
    if plan.order.is_empty() {
        let ties = tie_groups(&[]);
        if let Some(stats) = plan.stats.as_ref().filter(|_| events && !ties.is_empty())
            && let Some(primary) = parse_aggregations(stats)?.first().map(|agg| agg.alias)
        {
            return Ok(format!(" ORDER BY {primary} DESC, {}", ties.join(", ")));
        }
        if !ties.is_empty() {
            return Ok(format!(" ORDER BY {}", ties.join(", ")));
        }
        return Ok(if plan.stats.is_none() {
            if matches!(plan.entity, Entity::Flows | Entity::AttributedFlows) {
                format!(
                    " ORDER BY {time_column} DESC, {} DESC",
                    field_sql(plan, "id")?
                )
            } else if logs {
                format!(
                    " ORDER BY {time_column} DESC, severity_number {}",
                    pg_order_sql(OrderDirection::Desc)
                )
            } else {
                format!(" ORDER BY {time_column} DESC")
            }
        } else {
            String::new()
        });
    }
    let mut terms = Vec::new();
    let mut ordered_groups = Vec::new();
    for order in &plan.order {
        let mut group_sort = false;
        let field = if let Some(stats) = &plan.stats {
            let aggregate = parse_aggregations(stats)?
                .into_iter()
                .find(|agg| agg.alias.eq_ignore_ascii_case(&order.field))
                .map(|agg| agg.alias);
            let name = match &aggregate {
                Some(alias) => alias.to_string(),
                None => stats_group_column(plan, &order.field).to_string(),
            };
            let aggregate = aggregate.is_some();
            if !aggregate {
                if !groups.contains(&name) {
                    return Err(ServiceError::InvalidRequest(
                        "stats ordering requires a selected field".into(),
                    ));
                }
                group_sort = true;
                ordered_groups.push(name.clone());
            }
            validate_identifier(&name)?;
            name
        } else {
            field_sql(plan, &order.field)?
        };
        // A log can lack every column but its time, and the page must place such
        // a row where CNPG does.
        let direction = match order.direction {
            direction if logs && field != time_column => pg_order_sql(direction),
            OrderDirection::Asc if events && group_sort => "ASC NULLS LAST",
            OrderDirection::Desc if events && group_sort => "DESC NULLS LAST",
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        terms.push(format!("{field} {direction}"));
    }
    terms.extend(tie_groups(&ordered_groups));
    if plan.stats.is_none()
        && matches!(plan.entity, Entity::Flows | Entity::AttributedFlows)
        && !plan.order.iter().any(|order| order.field == "id")
    {
        terms.push(format!("{} DESC", field_sql(plan, "id")?));
    }
    Ok(format!(" ORDER BY {}", terms.join(", ")))
}

fn time_column_sql(time_column: &str, qualify_flow: bool) -> String {
    if qualify_flow {
        format!("f.`{time_column}`")
    } else {
        format!("`{time_column}`")
    }
}

/// `hour_grained` says the answer is scored on whole hours -- an hourly
/// aggregate could serve this query, whether or not this compile is allowed to
/// read one. Both edge hours therefore belong in the answer in full, so the
/// window is widened to them: `floor_hour(start)` and `exclusive_hour_end(end)`,
/// the same pair the profile route uses. That is a property of the query, never
/// of the source: the rollup-freshness gate recompiles the same query against
/// the raw table, and a bound that moved with the source would change an edge
/// bucket's value with no error -- `bucket < end` admits the row covering the
/// whole hour holding `end`, while `time < end` truncates it.
fn window_bounds(
    plan: &QueryPlan,
    hour_grained: bool,
) -> (chrono::DateTime<Utc>, chrono::DateTime<Utc>) {
    let (start, end) = match &plan.time_range {
        Some(range) => (range.start, range.end),
        None => {
            let end = Utc::now();
            (end - chrono::Duration::hours(1), end)
        }
    };
    if hour_grained {
        (floor_hour(start), exclusive_hour_end(end))
    } else {
        (start, end)
    }
}

/// The window predicate over `bounds`, which `window_bounds` computes once per query so every
/// clause that names the window names the same instant.
fn time_predicate(
    time_column: &str,
    qualify_flow: bool,
    (lower, upper): (chrono::DateTime<Utc>, chrono::DateTime<Utc>),
) -> (String, Vec<BindParam>) {
    let column = time_column_sql(time_column, qualify_flow);
    (
        format!(" WHERE {}", window_sql(&column, (lower, upper))),
        vec![BindParam::timestamptz(lower), BindParam::timestamptz(upper)],
    )
}

/// `column` within the half-open window `[lower, upper)`.
fn window_sql(
    column: &str,
    (lower, upper): (chrono::DateTime<Utc>, chrono::DateTime<Utc>),
) -> String {
    format!(
        "{column} >= '{}' AND {column} < '{}'",
        lower.to_rfc3339_opts(SecondsFormat::Secs, true),
        upper.to_rfc3339_opts(SecondsFormat::Secs, true)
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::AppConfig;
    use crate::parser;
    use crate::query::{QueryDirection, QueryRequest, build_query_plan};
    use std::time::Duration as StdDuration;

    fn config() -> AppConfig {
        AppConfig {
            database_url: "postgres://example/db".to_string(),
            starrocks_database: "serviceradar".to_string(),
            dgraph_url: None,
            max_pool_size: 1,
            database_ca_pem: None,
            database_client_cert_pem: None,
            database_client_key_pem: None,
            database_tls_server_name: None,
            cursor_secret: "test-cursor-secret".to_string(),
            max_cursor_offset: 100_000,
            default_limit: 100,
            max_limit: 500,
            request_timeout: StdDuration::from_secs(30),
            db_statement_timeout: StdDuration::from_secs(30),
            trace_summary_read: None,
            camera_scope: None,
        }
    }

    // A bucketed metric query names no value column, and the capacity
    // forecaster ships several. Defaulting to the flow measurement asked
    // timeseries_metrics for a column it does not have, so every default
    // forecasting source failed the moment metrics were cut over.
    #[test]
    fn a_bucketed_metric_query_defaults_to_the_metric_value_column() {
        let compiled = translate(
            &plan(
                r#"in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_30d bucket:1h agg:avg series:uid sort:timestamp:desc limit:500"#,
            ),
            "serviceradar",
            None,
        )
        .expect("metric downsample compiles");

        assert!(
            compiled
                .sql
                .contains("serviceradar.timeseries_metrics_hourly"),
            "{}",
            compiled.sql
        );
        assert!(compiled.sql.contains("avg_value"), "{}", compiled.sql);
        assert!(!compiled.sql.contains("bytes_total"), "{}", compiled.sql);
        assert!(
            compiled
                .sql
                .contains("COALESCE(CAST(device_id AS STRING), '') AS series"),
            "{}",
            compiled.sql
        );
    }

    #[test]
    fn a_bucketed_flow_query_still_defaults_to_the_flow_measurement() {
        let compiled = translate(
            &plan("in:flows time:last_7d bucket:1h agg:sum"),
            "serviceradar",
            None,
        )
        .expect("flow downsample compiles");

        assert!(compiled.sql.contains("bytes_total"), "{}", compiled.sql);
    }

    // Compare both compiler paths to an independent integer-hour oracle, including
    // exactly aligned ends (which CNPG includes) and cross-day periods.
    #[hegel::test]
    fn hourly_warehouse_both_sources_cover_the_same_whole_hours(tc: hegel::TestCase) {
        use hegel::generators as gs;
        let entity = tc.draw(gs::sampled_from(&[
            "timeseries_metric_disk_hourly",
            "timeseries_metrics_disk_hourly",
            "timeseries_metric_interface_hourly",
            "timeseries_metrics_interface_hourly",
            "interface_metrics_hourly",
            "interface_timeseries_metrics_hourly",
        ]));
        let mut p = plan(&format!("in:{entity} time:last_1h"));
        let start = tc.draw(gs::integers::<i64>().min_value(0).max_value(2_000_000_000));
        let end = start + tc.draw(gs::integers::<i64>().min_value(1).max_value(5_000_000));
        let range = p.time_range.as_mut().unwrap();
        range.start = chrono::DateTime::from_timestamp_secs(start).unwrap();
        range.end = chrono::DateTime::from_timestamp_secs(end).unwrap();
        let hour = |n| {
            chrono::DateTime::from_timestamp_secs(n * 3600)
                .unwrap()
                .format("%Y-%m-%d %H:%M:%S")
                .to_string()
        };
        let lo = hour(start / 3600);
        let hi = hour(end / 3600 + 1);
        for t in [
            translate(&p, "serviceradar", None),
            translate_raw(&p, "serviceradar", None),
        ] {
            let sql = t.unwrap().sql;
            assert!(sql.contains(&format!(">= '{lo}'")), "{sql}");
            assert!(sql.contains(&format!("< '{hi}'")), "{sql}");
        }
    }

    #[test]
    fn hourly_warehouse_keeps_mount_and_interface_grain_on_both_read_paths() {
        for (query, view, grain) in [
            (
                "in:timeseries_metric_disk_hourly metric_type:sysmon.disk metric_name:disk.used_percent time:last_180d sort:bucket:desc window_scan:true limit:50000",
                "timeseries_metrics_disk_hourly",
                "mount_point",
            ),
            (
                "in:timeseries_metric_interface_hourly time:last_180d sort:bucket:desc window_scan:true limit:50000",
                "timeseries_metrics_interface_hourly",
                "avg_rate_per_second",
            ),
        ] {
            let p = plan(query);
            let view_sql = translate(&p, "serviceradar", None).unwrap().sql;
            let raw_sql = translate_raw(&p, "serviceradar", None).unwrap().sql;
            assert!(view_sql.contains(&format!("FROM serviceradar.{view}")));
            assert!(view_sql.contains("day BETWEEN"));
            assert!(!raw_sql.contains(view));
            assert!(raw_sql.contains("FROM serviceradar.timeseries_metrics "));
            for sql in [&view_sql, &raw_sql] {
                assert!(sql.contains(grain), "{sql}");
                assert!(sql.contains("ORDER BY"), "{sql}");
            }
        }
    }

    #[test]
    fn hourly_warehouse_interface_profile_preserves_identity_and_excludes_latest() {
        for verb in ["profile_hour_of_week", "profile_hour_of_week_full"] {
            let p = plan(&format!(
                "in:interface_metrics_hourly metric_name:ifHCInOctets time:last_60d stats:{verb}(value) timezone:UTC sort:series:asc,if_index:asc,dow:asc,hod:asc window_scan:true limit:500 device_id:(router-a,router-b) if_index:(2,4)"
            ));
            for compiled in [
                translate(&p, "serviceradar", None),
                translate_raw(&p, "serviceradar", None),
            ] {
                let sql = compiled.unwrap().sql;
                assert!(
                    sql.contains("PARTITION BY series, if_index, metric_name, target_device_ip"),
                    "{sql}"
                );
                assert!(sql.contains("series_rank > 1"), "{sql}");
                assert!(sql.contains("l.target_device_ip"), "{sql}");
                assert!(sql.contains("router-b"), "{sql}");
                assert!(sql.contains("`if_index` IN (2, 4)"), "{sql}");
                assert!(
                    sql.contains(if verb.ends_with("_full") {
                        "l.cell_rank = 1"
                    } else {
                        "l.series_rank = 1"
                    }),
                    "{sql}"
                );
            }
        }
    }

    // Anomaly peak profiling and seasonal baselines are metric consumers, so a
    // metrics cutover has to keep answering them. Compiling their bucket clause
    // as a downsample returned timestamp/series/value rows under a profile
    // query's name; refusing them disabled the baselines instead.
    #[test]
    fn the_seasonal_profile_route_compiles_against_the_hourly_metric_view() {
        let compiled = translate(
            &plan(
                r#"in:timeseries_metrics metric_type:"sysmon.memory" metric_name:"memory.used_percent" time:last_30d bucket:1h agg:avg series:uid stats:profile_hour_of_week(value) timezone:"America/Chicago" sort:dow:asc,hod:asc limit:500"#,
            ),
            "serviceradar",
            None,
        )
        .expect("profile compiles");

        let sql = compiled.sql;
        // Every filter is on a view dimension (the series selector is not a
        // filter; the profile always scores device_id, which the view carries),
        // so the rollup-eligible entry point reads the stored hourly cells
        // instead of rescanning the raw samples.
        assert!(
            sql.contains("FROM serviceradar.timeseries_metrics_hourly"),
            "{sql}"
        );
        assert!(sql.contains("`avg_value` AS sample_value"), "{sql}");
        assert!(!sql.contains("GROUP BY 1, 2, 3, 4"), "{sql}");
        // The consumers read a flat row; a jsonb payload would arrive as an
        // opaque string over the MySQL protocol.
        for column in [
            "AS series",
            "AS dow",
            "AS hod",
            "AS bucket_count",
            "AS bucket_sum",
            "AS bucket_sum_sq",
            "AS center",
            "AS mad",
            "AS p05",
            "AS p95",
        ] {
            assert!(sql.contains(column), "missing {column} in {sql}");
        }
        assert!(!sql.contains("jsonb_build_object"), "{sql}");
        assert!(!sql.contains("DISTINCT ON"), "{sql}");
        assert!(!sql.contains("WITHIN GROUP"), "{sql}");
        assert!(
            sql.contains("CONVERT_TZ(bucket, 'UTC', 'America/Chicago')"),
            "{sql}"
        );
        // StarRocks DAYOFWEEK is 1=Sunday; the profile contract is 0=Sunday.
        assert!(
            sql.contains("DAYOFWEEK(CONVERT_TZ") && sql.contains(") - 1 AS dow"),
            "{sql}"
        );
        assert!(sql.contains("metric_type = 'sysmon.memory'"), "{sql}");
        assert!(!sql.contains("timezone ="), "{sql}");
    }

    #[test]
    fn the_peak_profile_route_reads_the_maximum_and_carries_its_scale() {
        let compiled = translate(
            &plan(
                r#"in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_30d bucket:1h agg:avg series:uid stats:profile_hour_of_week_peak(value) timezone:"UTC" sort:dow:asc,hod:asc limit:400"#,
            ),
            "serviceradar",
            None,
        )
        .expect("peak profile compiles");

        let sql = compiled.sql;
        // Peak reads the stored per-cell maximum from the hourly view.
        assert!(sql.contains("`max_value` AS sample_value"), "{sql}");
        for column in ["AS center", "AS p95", "AS bucket_count", "AS prior_scale"] {
            assert!(sql.contains(column), "missing {column} in {sql}");
        }
        assert!(sql.contains("LIMIT 400"), "{sql}");
    }

    // The freshness gate recompiles a stale view's query through translate_raw,
    // so the profile route has to have a raw-table shape as well.
    #[test]
    fn a_stale_metric_view_recompiles_the_profile_from_the_raw_table() {
        let compiled = translate_raw(
            &plan(
                r#"in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_30d bucket:1h agg:avg series:uid stats:profile_hour_of_week_peak(value) timezone:"UTC" sort:dow:asc,hod:asc limit:400"#,
            ),
            "serviceradar",
            None,
        )
        .expect("raw profile compiles");

        let sql = compiled.sql;
        assert!(!sql.contains("timeseries_metrics_hourly"), "{sql}");
        assert!(
            sql.contains("FROM serviceradar.timeseries_metrics\n"),
            "{sql}"
        );
        assert!(
            sql.contains("date_trunc('hour', `timestamp`) AS bucket"),
            "{sql}"
        );
        assert!(sql.contains("MAX(`value`) AS sample_value"), "{sql}");
        assert!(sql.contains("GROUP BY 1, 2, 3, 4"), "{sql}");
    }

    #[test]
    fn a_profile_over_a_non_metric_dataset_is_still_refused() {
        let err = translate(
            &plan(
                r#"in:flows time:last_30d bucket:1h agg:avg stats:profile_hour_of_week(value) limit:10"#,
            ),
            "serviceradar",
            None,
        )
        .expect_err("flows have no hour-of-week profile");

        assert!(matches!(err, ServiceError::NotImplemented(_)), "{err:?}");
    }

    #[test]
    fn a_profile_over_a_field_other_than_value_is_rejected() {
        let err = translate(
            &plan(
                r#"in:timeseries_metrics time:last_30d bucket:1h agg:avg stats:profile_hour_of_week(usage_percent) limit:10"#,
            ),
            "serviceradar",
            None,
        )
        .expect_err("profile only supports value");

        assert!(matches!(err, ServiceError::InvalidRequest(_)), "{err:?}");
    }

    // The freshness gate exists to keep a rollup read and its raw fallback
    // answering the same question. For a dimensions-only profile the two entry
    // points differ in SQL but not in answer: the view stores one row per
    // (hour, device, metric_type, metric_name) cell with the very MAX/AVG the
    // raw branch re-derives, and both branches widen the window to whole hours
    // identically (profile_window_bounds_are_widened_to_whole_hours).
    #[test]
    fn both_entry_points_compile_the_same_profile_answer() {
        let query = r#"in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_30d bucket:1h agg:avg series:uid stats:profile_hour_of_week(value) timezone:"UTC" limit:500"#;

        let rollup_entry = translate(&plan(query), "serviceradar", None).expect("profile compiles");
        let raw_entry =
            translate_raw(&plan(query), "serviceradar", None).expect("raw profile compiles");

        assert!(
            rollup_entry
                .sql
                .contains("FROM serviceradar.timeseries_metrics_hourly"),
            "{}",
            rollup_entry.sql
        );
        assert!(
            raw_entry
                .sql
                .contains("FROM serviceradar.timeseries_metrics\n"),
            "{}",
            raw_entry.sql
        );
        assert!(
            raw_entry
                .sql
                .contains("device_id AS series, metric_type, metric_name"),
            "{}",
            raw_entry.sql
        );
        assert!(
            raw_entry.sql.contains("GROUP BY 1, 2, 3, 4"),
            "{}",
            raw_entry.sql
        );
    }

    // `if_index` is a raw column the hourly view does not carry. It has to
    // survive into the profile's WHERE rather than being dropped as a filter
    // the source cannot answer.
    #[test]
    fn a_profile_filter_on_a_raw_only_column_is_applied() {
        let compiled = translate(
            &plan(
                r#"in:timeseries_metrics if_index:3 time:last_30d bucket:1h agg:avg stats:profile_hour_of_week(value) timezone:"UTC" limit:500"#,
            ),
            "serviceradar",
            None,
        )
        .expect("profile compiles");

        assert!(
            !compiled.sql.contains("timeseries_metrics_hourly"),
            "{}",
            compiled.sql
        );
        assert!(compiled.sql.contains("if_index"), "{}", compiled.sql);
    }

    // The fleet-wide scheduled profiles (seasonal disposition, anomaly peak)
    // filter only on view dimensions and carry no `series:` selector -- FE
    // audit evidence in issue #5209 showed exactly this shape as the largest
    // raw-table reader class. The rollup-eligible entry point reads the view;
    // the raw entry point keeps the raw scan for the freshness gate.
    #[test]
    fn a_fleet_wide_profile_filtered_only_on_view_dimensions_reads_the_view() {
        let query = r#"in:timeseries_metrics metric_type:"snmp" metric_name:"ifOutOctets" time:last_180d bucket:1h agg:avg stats:profile_hour_of_week_peak(value) timezone:"UTC" limit:500"#;

        let rollup_entry = translate(&plan(query), "serviceradar", None).expect("profile compiles");
        let raw_entry =
            translate_raw(&plan(query), "serviceradar", None).expect("raw profile compiles");

        assert!(
            rollup_entry
                .sql
                .contains("FROM serviceradar.timeseries_metrics_hourly"),
            "{}",
            rollup_entry.sql
        );
        assert!(
            rollup_entry.sql.contains("`max_value` AS sample_value"),
            "{}",
            rollup_entry.sql
        );
        assert!(
            rollup_entry
                .sql
                .contains("metric_type = 'snmp' AND metric_name = 'ifOutOctets'"),
            "{}",
            rollup_entry.sql
        );
        assert!(
            raw_entry
                .sql
                .contains("FROM serviceradar.timeseries_metrics\n"),
            "{}",
            raw_entry.sql
        );
        assert!(
            raw_entry.sql.contains("MAX(`value`) AS sample_value"),
            "{}",
            raw_entry.sql
        );
    }

    // A profile query carries a LIMIT, so the sort decides which cells survive
    // it rather than merely how a page is ordered. Dropping the caller's sort
    // returned a different set of rows than CNPG for the same query.
    #[test]
    fn a_caller_sort_is_honoured_by_the_profile_route() {
        let compiled = translate(
            &plan(
                r#"in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_30d bucket:1h agg:avg stats:profile_hour_of_week_full(value) timezone:"UTC" sort:bucket_count:desc limit:50"#,
            ),
            "serviceradar",
            None,
        )
        .expect("profile compiles");

        assert!(
            compiled
                .sql
                .contains("ORDER BY p.bucket_count DESC, l.series ASC, l.dow ASC, l.hod ASC"),
            "{}",
            compiled.sql
        );

        let peak = translate(
            &plan(
                r#"in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_30d bucket:1h agg:avg stats:profile_hour_of_week_peak(value) timezone:"UTC" sort:sample_value:desc limit:50"#,
            ),
            "serviceradar",
            None,
        )
        .expect("peak profile compiles");

        assert!(
            peak.sql
                .contains("ORDER BY l.sample_value DESC, l.series ASC, l.dow ASC, l.hod ASC"),
            "{}",
            peak.sql
        );
    }

    #[test]
    fn the_internal_profile_sort_keeps_its_dow_hod_order() {
        let compiled = translate(
            &plan(
                r#"in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_30d bucket:1h agg:avg stats:profile_hour_of_week(value) timezone:"UTC" sort:dow:asc,hod:asc limit:500"#,
            ),
            "serviceradar",
            None,
        )
        .expect("profile compiles");

        assert!(
            compiled
                .sql
                .contains("ORDER BY l.dow ASC, l.hod ASC, l.series ASC"),
            "{}",
            compiled.sql
        );
    }

    // A profile scores whole hours, and the window bounds are `now`-relative so
    // they never land on an hour. Emitting them verbatim dropped the hour
    // holding `start` and the hour holding `end` from the view, while the raw
    // fallback's date_trunc kept the end hour -- so `latest` resolved to a
    // different cell depending only on whether the view happened to be fresh.
    #[test]
    fn profile_window_bounds_are_widened_to_whole_hours() {
        let query = r#"in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:[2026-09-11T00:37:00Z,2026-09-19T15:37:00Z] bucket:1h agg:avg series:uid stats:profile_hour_of_week_peak(value) timezone:"UTC" limit:400"#;

        let rollup_entry = translate(&plan(query), "serviceradar", None).expect("profile compiles");
        let raw_entry =
            translate_raw(&plan(query), "serviceradar", None).expect("raw profile compiles");

        // The hour holding `start` is included whole, and the hour holding
        // `end` is admitted by pushing the exclusive upper bound out to the
        // next hour.
        for sql in [&rollup_entry.sql, &raw_entry.sql] {
            assert!(sql.contains(">= '2026-09-11T00:00:00Z'"), "{sql}");
            assert!(sql.contains("< '2026-09-19T16:00:00Z'"), "{sql}");
            assert!(!sql.contains("00:37:00Z"), "{sql}");
            assert!(!sql.contains("15:37:00Z"), "{sql}");
        }
    }

    // CNPG adds the hour unconditionally, so an already-aligned end still
    // includes the bucket that starts at it. Excluding it would answer the same
    // query differently on the two backends.
    #[test]
    fn an_hour_aligned_profile_end_still_includes_its_own_bucket() {
        let compiled = translate(
            &plan(
                r#"in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:[2026-09-11T00:00:00Z,2026-09-19T15:00:00Z] bucket:1h agg:avg stats:profile_hour_of_week(value) timezone:"UTC" limit:400"#,
            ),
            "serviceradar",
            None,
        )
        .expect("profile compiles");

        assert!(
            compiled.sql.contains(">= '2026-09-11T00:00:00Z'"),
            "{}",
            compiled.sql
        );
        assert!(
            compiled.sql.contains("< '2026-09-19T16:00:00Z'"),
            "{}",
            compiled.sql
        );
    }

    fn plan(query: &str) -> QueryPlan {
        let ast = parser::parse(query).expect("parse");
        let request = QueryRequest {
            query: query.to_string(),
            limit: None,
            cursor: None,
            direction: QueryDirection::Next,
            mode: Some("starrocks".into()),
            permitted_signals: None,
        };
        build_query_plan(&config(), &request, ast).expect("plan")
    }

    #[test]
    fn downsample_last_uses_max_by_on_the_raw_rows() {
        let compiled = translate(
            &plan(
                "in:timeseries_metrics metric_name:drone.position.lat time:last_2m bucket:2m agg:last series:tags.asset_id",
            ),
            "serviceradar",
            None,
        )
        .unwrap();
        assert!(compiled.sql.contains("MAX_BY("), "{}", compiled.sql);
        assert!(!compiled.sql.contains("AVG("), "{}", compiled.sql);
    }

    #[test]
    fn direction_filters_accept_the_ui_vocabulary() {
        for (ui, stored) in [
            ("internal", "bidirectional"),
            ("inbound", "ingress"),
            ("outbound", "egress"),
            ("external", "unknown"),
            ("ingress", "ingress"),
        ] {
            let compiled = translate(
                &plan(&format!("in:flows time:last_1h direction:{ui}")),
                "serviceradar",
                None,
            )
            .unwrap();
            assert!(
                compiled.sql.contains(&format!("direction = '{stored}'")),
                "direction:{ui} -> {}",
                compiled.sql
            );
        }

        let listed = translate(
            &plan("in:flows time:last_1h direction:(internal,outbound)"),
            "serviceradar",
            None,
        )
        .unwrap();
        assert!(
            listed.sql.contains("IN ('bidirectional', 'egress')"),
            "{}",
            listed.sql
        );

        // Only the direction field is translated.
        let other = translate(
            &plan("in:flows time:last_1h protocol_name:internal"),
            "serviceradar",
            None,
        )
        .unwrap();
        assert!(other.sql.contains("'internal'"), "{}", other.sql);
    }

    #[test]
    fn direction_queries_use_partition_scoped_cidr_classification() {
        for query in [
            r#"in:flows time:last_1h stats:"sum(bytes_total) as total by direction""#,
            "in:flows time:last_1h direction:ingress",
            "in:flows time:last_1h sort:direction:asc",
        ] {
            let compiled = translate(&plan(query), "serviceradar", None).unwrap();
            let sql = &compiled.sql;
            assert!(sql.contains("cnpg_platform.platform.netflow_local_cidrs_catalog"));

            // The CIDRs arrive as one row of parallel arrays, so the join cannot
            // change the number of flows however the CIDRs nest or overlap.
            assert!(sql.contains("CROSS JOIN (SELECT ARRAY_AGG(first_ip_hex) AS firsts, ARRAY_AGG(last_ip_hex) AS lasts, ARRAY_AGG(`partition`) AS parts"), "{sql}");
            assert!(sql.contains("WHERE enabled) lc"), "{sql}");
            assert!(sql.contains("any_match((a, b, q) -> LENGTH(f.src_ip_hex) = LENGTH(a) AND f.src_ip_hex BETWEEN a AND b AND (q IS NULL OR q = f.`partition`), lc.firsts, lc.lasts, lc.parts)"), "{sql}");
            assert!(
                sql.contains("any_match((a, b, q) -> LENGTH(f.dst_ip_hex) = LENGTH(a)"),
                "{sql}"
            );

            // StarRocks rejects a range test inside a correlated subquery
            // ("Not support Non-EQ correlated predicate"), so this shape took out
            // every direction filter and chart.
            assert!(
                !sql.contains("EXISTS (SELECT 1 FROM cnpg_platform"),
                "{sql}"
            );
            // PARTITION is reserved: unquoted, the whole query is a syntax error.
            assert!(!sql.contains("c.partition"), "{sql}");
            assert!(!sql.contains("ARRAY_AGG(partition)"), "{sql}");

            assert!(sql.contains("THEN 'bidirectional'"));
            assert!(sql.contains("THEN 'ingress'"));
            assert!(sql.contains("THEN 'egress'"));
            assert!(sql.contains("COALESCE(f.direction_label, 'unknown')"));
            assert!(sql.contains("AS src_ip_hex"));
            assert!(sql.contains("AS dst_ip_hex"));
        }
    }

    #[test]
    fn stats_preserve_count_fields_distinct_and_reject_partial_expressions() {
        let compiled = translate(&plan(r#"in:flows time:last_1h stats:"count(src_endpoint_port) as ports, count_distinct(src_endpoint_ip) as talkers" sort:talkers:desc"#), "serviceradar", None).unwrap();
        assert!(compiled.sql.starts_with("SELECT COUNT(src_endpoint_port) AS ports, COUNT(DISTINCT src_endpoint_ip) AS talkers FROM "));
        assert!(compiled.sql.contains("ORDER BY talkers DESC"));
        for expression in [
            "count(*) as total, unsupported(bytes_in) as bad",
            "count(*) as total,",
            "count(src_endpoint_port) ignored as ports",
            "count_distinct(*) as bad",
            "sum() as bad",
            "count(body) as bad",
        ] {
            let query = format!("in:flows time:last_1h stats:\"{expression}\"");
            assert!(
                translate(&plan(&query), "serviceradar", None).is_err(),
                "{query}"
            );
        }
    }

    #[test]
    fn stats_time_bucket_dimension_accepts_sort_by_bucket() {
        let compiled = translate(
            &plan(r#"in:flows time:last_1h stats:"sum(bytes_in) as volume by time:5m" sort:bucket:asc limit:288"#),
            "serviceradar",
            None,
        )
        .expect("sort:bucket:asc on a by time: dimension must compile");
        assert!(
            compiled.sql.to_lowercase().contains("order by"),
            "{}",
            compiled.sql
        );
    }

    #[test]
    fn aggregate_totals_prefer_stored_counters_before_directional_fallback() {
        for (field, inbound, outbound) in [
            ("bytes_total", "bytes_in", "bytes_out"),
            ("packets_total", "packets_in", "packets_out"),
        ] {
            for (filter, prefix) in [("", ""), ("hostname:host01.example.com", "f.")] {
                let total = format!(
                    "COALESCE({prefix}{field}, COALESCE({prefix}{inbound}, 0) + COALESCE({prefix}{outbound}, 0))"
                );
                let stats = translate(
                    &plan(&format!(
                        "in:flows {filter} time:last_1h stats:\"sum({field}) as volume\""
                    )),
                    "serviceradar",
                    None,
                )
                .unwrap();
                assert!(stats.sql.starts_with(&format!("SELECT SUM((CAST(COALESCE({total}, 0) AS DOUBLE) * GREATEST(COALESCE({prefix}sampling_rate, 1), 1))) AS volume")));
                let chart = translate(
                    &plan(&format!(
                        "in:flows {filter} time:last_1h bucket:1m agg:sum value_field:{field}"
                    )),
                    "serviceradar",
                    None,
                )
                .unwrap();
                assert!(
                    chart
                        .sql
                        .contains(&format!("ELSE (CAST(COALESCE({total}, 0) AS DOUBLE)"))
                );
            }
        }
    }

    #[test]
    fn volume_aggregates_and_charts_apply_sampling_without_weighting_counts() {
        for field in [
            "bytes_in",
            "bytes_out",
            "packets_in",
            "packets_out",
            "bytes_total",
            "packets_total",
        ] {
            let query = format!("in:flows time:last_1h stats:\"sum({field}) as volume\"");
            let compiled = translate(&plan(&query), "serviceradar", None).unwrap();
            let value = field_sql(&plan(&query), field).unwrap();
            let sampled = format!(
                "(CAST(COALESCE({value}, 0) AS DOUBLE) * GREATEST(COALESCE(sampling_rate, 1), 1))"
            );
            assert!(
                compiled
                    .sql
                    .starts_with(&format!("SELECT SUM({sampled}) AS volume"))
            );
            let chart = translate(
                &plan(&format!(
                    "in:flows time:last_1h bucket:1m agg:sum value_field:{field}"
                )),
                "serviceradar",
                None,
            )
            .unwrap();
            // A one-minute chart spreads the sampled value; the share only scales it.
            assert!(chart.sql.contains(&format!("FLOOR({sampled} * (")));
            assert!(
                chart
                    .sql
                    .contains(&format!("ELSE {sampled} END)) AS value"))
            );
        }
        let count = translate(
            &plan(r#"in:flows time:last_1h stats:"count(bytes_in) as observations""#),
            "serviceradar",
            None,
        )
        .unwrap();
        assert!(
            count
                .sql
                .starts_with("SELECT COUNT(bytes_in) AS observations")
        );
    }

    #[test]
    fn device_scope_uses_endpoints_active_aliases_and_exporter_samplers() {
        let compiled = translate(
            &plan("in:flows time:last_1h device_id:device-example"),
            "serviceradar",
            None,
        )
        .unwrap();
        assert!(compiled.sql.contains("src_endpoint_ip IN (SELECT d.ip"));
        assert!(compiled.sql.contains("OR dst_endpoint_ip IN (SELECT d.ip"));
        assert!(compiled.sql.contains("das.device_id = 'device-example' AND das.alias_type = 'ip' AND das.state IN ('detected', 'confirmed', 'updated')"));
        assert!(compiled.sql.contains("OR sampler_address IN (SELECT ec.sampler_address FROM cnpg_platform.platform.netflow_exporter_cache ec WHERE ec.device_uid = 'device-example')"));
        let addresses = translate(&plan(
            r#"in:flows time:last_1h device_addr:[192.0.2.1,192.0.2.2] stats:"count(*) as total""#,
        ), "serviceradar", None)
        .unwrap();
        assert!(addresses.sql.contains("(src_endpoint_ip IN ('192.0.2.1', '192.0.2.2') OR dst_endpoint_ip IN ('192.0.2.1', '192.0.2.2') OR sampler_address IN ('192.0.2.1', '192.0.2.2'))"));
        let mut invalid = plan("in:flows time:last_1h");
        invalid.filters.push(Filter {
            field: "device_addr".into(),
            op: crate::parser::FilterOp::In,
            value: crate::parser::FilterValue::List(vec![]),
        });
        assert!(translate(&invalid, "serviceradar", None).is_err());
    }

    #[test]
    fn row_pagination_has_a_unique_tie_breaker() {
        for query in [
            "in:flows time:last_1h",
            "in:flows time:last_1h sort:time:desc",
            "in:attributed_flows time:last_1h sort:time:desc",
        ] {
            let compiled = translate(&plan(query), "serviceradar", None).unwrap();
            assert!(compiled.sql.contains("ORDER BY time DESC, id DESC LIMIT"));
        }
        let explicit = translate(
            &plan("in:flows time:last_1h sort:id:asc"),
            "serviceradar",
            None,
        )
        .unwrap();
        assert!(explicit.sql.contains("ORDER BY id ASC LIMIT"));
    }

    #[test]
    fn rejects_untrusted_sql_before_execution() {
        for query in [
            r#"in:flows time:last_1h stats:"(SELECT body FROM serviceradar.logs LIMIT 1) AS leaked" limit:1"#,
            r#"in:flows time:last_1h stats:"sum(body) as leaked""#,
            r#"in:flows time:last_1h stats:"sum(bytes_in) as total by body""#,
            r#"in:flows time:last_1h stats:"sum(bytes_in) as total;drop""#,
            "in:flows time:last_1h bucket:1m series:body",
            "in:flows time:last_1h unknown_field:value",
        ] {
            assert!(
                translate(&plan(query), "serviceradar", None).is_err(),
                "{query}"
            );
        }
    }

    #[test]
    fn filtered_stats_preserve_order_and_cursor_offset() {
        let mut request = QueryRequest {
            query: r#"in:flows time:last_1h device_uid:device-example protocol_num:6 stats:"sum(bytes_total) as volume by src_endpoint_ip" sort:volume:desc limit:2"#.into(),
            limit: None,
            cursor: Some(crate::pagination::encode_cursor(2, &config().cursor_secret).unwrap()),
            direction: QueryDirection::Next,
            mode: Some("starrocks".into()),
            permitted_signals: None,
        };
        let compiled = crate::query::translate_request(&config(), request.clone()).unwrap();
        assert!(
            compiled.sql.contains("AND device_uid = 'device-example'"),
            "{}",
            compiled.sql
        );
        assert!(compiled.sql.contains("AND protocol_num = '6'"));
        assert!(
            compiled
                .sql
                .ends_with("ORDER BY volume DESC LIMIT 2 OFFSET 2")
        );
        let next = compiled.pagination.next_cursor.unwrap();
        assert_eq!(
            crate::pagination::decode_cursor(&next, &config().cursor_secret, 100).unwrap(),
            4
        );
        request.cursor = Some(next);
        let next_page = crate::query::translate_request(&config(), request).unwrap();
        assert!(next_page.sql.ends_with("OFFSET 4"));
    }

    #[test]
    fn unmatched_attribution_and_long_downsample_use_raw_rows() {
        let compiled = translate(&plan(r#"in:attributed_flows time:last_7d attribution_status:unmatched stats:"count(*) as total by attribution_status""#), "serviceradar", None).unwrap();
        assert!(compiled.sql.contains("END = 'unmatched'"));
        assert!(compiled.sql.contains("GROUP BY CASE WHEN pid IS NULL"));
        assert!(!compiled.sql.contains("AND pid IS NOT NULL"));
        let chart = translate(
            &plan("in:attributed_flows time:last_7d bucket:1h agg:sum value_field:bytes_total"),
            "serviceradar",
            None,
        )
        .unwrap();
        assert!(
            chart
                .sql
                .contains("FROM serviceradar.ocsf_network_activity, generate_series("),
            "{}",
            chart.sql
        );
        assert!(!chart.sql.contains("_hourly"));
    }

    #[test]
    fn whole_hour_flow_charts_read_the_hourly_rollup() {
        let chart = translate(
            &plan("in:flows time:last_7d bucket:1h agg:sum value_field:bytes_total"),
            "serviceradar",
            None,
        )
        .expect("rollup chart");
        assert!(
            chart
                .sql
                .contains("FROM serviceradar.ocsf_network_activity_hourly"),
            "{}",
            chart.sql
        );
        assert!(
            chart
                .sql
                .contains("time_slice(bucket, INTERVAL 3600 SECOND)")
        );
        assert!(chart.sql.contains("SUM(bytes_total) AS value"));
        refute_postgres(&chart.sql);
    }

    #[test]
    fn stale_rollups_compile_from_the_raw_table() {
        // The freshness gate selects translate_raw when the hourly MV is
        // stale: a rollup-eligible query must read the raw table, never CNPG.
        let raw = translate_raw(
            &plan("in:flows time:last_7d bucket:1h agg:sum value_field:bytes_total"),
            "serviceradar",
            None,
        )
        .expect("raw fallback");
        assert!(
            raw.sql.contains("FROM serviceradar.ocsf_network_activity"),
            "{}",
            raw.sql
        );
        assert!(!raw.sql.contains("_hourly"), "{}", raw.sql);
        // The raw table carries per-observation sampling weights the MV
        // already folded in, so the fallback re-applies them explicitly.
        assert!(raw.sql.contains("sampling_rate"), "{}", raw.sql);
        assert!(raw.sql.contains("AS value"), "{}", raw.sql);
        refute_postgres(&raw.sql);
    }

    #[test]
    fn rollup_windows_keep_every_hour_that_overlaps_them() {
        // 15:37 falls inside the 15:00 rollup row, which covers 15:00-16:00 and
        // therefore overlaps the window; a `bucket >= 15:37` predicate would
        // drop it whole and the first chart point would lose 23 minutes.
        // Flooring the bound to 15:00 admits that row and nothing earlier, and
        // the upper bound is pushed to the hour after the one holding 18:30.
        let rollup = translate(
            &plan(
                "in:flows time:[2026-09-11T15:37:12Z,2026-09-11T18:30:00Z] bucket:1h agg:sum value_field:bytes_total",
            ),
            "serviceradar",
            None,
        )
        .expect("overlap window");
        assert!(rollup.sql.contains("ocsf_network_activity_hourly"));
        assert!(
            rollup.sql.contains("`bucket` >= '2026-09-11T15:00:00Z'"),
            "{}",
            rollup.sql
        );
        assert!(
            rollup.sql.contains("`bucket` < '2026-09-11T19:00:00Z'"),
            "{}",
            rollup.sql
        );

        // A sub-hour bucket is not scored on the hour, so the window is the
        // window and the bound stays where the caller put it.
        let raw = translate(
            &plan(
                "in:flows time:[2026-09-11T15:37:12Z,2026-09-11T18:30:00Z] bucket:15m agg:sum value_field:bytes_total",
            ),
            "serviceradar",
            None,
        )
        .expect("raw window");
        assert!(!raw.sql.contains("_hourly"), "{}", raw.sql);
        assert!(
            raw.sql.contains("`time` >= '2026-09-11T15:37:12Z'"),
            "{}",
            raw.sql
        );
    }

    // The freshness gate recompiles the SAME query against the raw table when the
    // view falls behind, so neither bound may move with the source. `bucket >=
    // start` dropped the leading hour the view returns whole, and `time < end`
    // truncated the trailing hour the view returns whole, so the first and last
    // bars of the chart each changed by up to an hour of traffic with nothing in
    // the response saying so.
    #[test]
    fn a_stale_view_scores_the_same_hours_as_a_fresh_one() {
        for (window, lower, upper) in [
            (
                "[2026-09-11T15:37:12Z,2026-09-18T18:30:00Z]",
                "2026-09-11T15:00:00Z",
                "2026-09-18T19:00:00Z",
            ),
            (
                "[2026-09-11T00:00:00Z,2026-09-11T12:00:00Z]",
                "2026-09-11T00:00:00Z",
                "2026-09-11T13:00:00Z",
            ),
        ] {
            let query = format!("in:flows time:{window} bucket:1h agg:sum value_field:bytes_total");
            let fresh = translate(&plan(&query), "serviceradar", None).expect("fresh chart");
            let stale = translate_raw(&plan(&query), "serviceradar", None).expect("stale fallback");

            assert!(
                fresh.sql.contains("ocsf_network_activity_hourly"),
                "{}",
                fresh.sql
            );
            assert!(!stale.sql.contains("_hourly"), "{}", stale.sql);

            for sql in [&fresh.sql, &stale.sql] {
                assert!(sql.contains(&format!(">= '{lower}'")), "{sql}");
                assert!(sql.contains(&format!("< '{upper}'")), "{sql}");
            }
        }
    }

    #[test]
    fn rollups_are_skipped_whenever_they_cannot_reproduce_the_raw_answer() {
        // Sub-hour bucket: the rollup has no finer grain than an hour.
        let fine = translate(
            &plan("in:flows time:last_7d bucket:15m agg:sum value_field:bytes_total"),
            "serviceradar",
            None,
        )
        .expect("fine chart");
        assert!(!fine.sql.contains("_hourly"), "{}", fine.sql);

        // Filter on a column the flow rollup does not group by.
        let filtered = translate(
            &plan("in:flows time:last_7d src_endpoint_ip:192.0.2.10 bucket:1h agg:sum value_field:bytes_total"),
            "serviceradar",
            None,
        )
        .expect("filtered chart");
        assert!(!filtered.sql.contains("_hourly"), "{}", filtered.sql);

        // Series on a column the flow rollup does not group by.
        let series = translate(
            &plan("in:flows time:last_7d bucket:1h agg:sum value_field:bytes_total series:protocol_group"),
            "serviceradar",
            None,
        )
        .expect("series chart");
        assert!(!series.sql.contains("_hourly"), "{}", series.sql);

        // Scalar totals would gain or lose the partial hours at the edges.
        let totals = translate(
            &plan(r#"in:flows time:last_7d stats:"sum(bytes_total) as bytes_total""#),
            "serviceradar",
            None,
        )
        .expect("totals");
        assert!(!totals.sql.contains("_hourly"), "{}", totals.sql);
    }

    /// `value` holds cumulative counters. Summing them draws the counter, not the
    /// rate: a 1 Gbit/s port charted "476 GB/s" because its counter had reached
    /// 454 GB. The rate is the change between consecutive samples of ONE counter.
    #[test]
    fn metric_rate_differentiates_each_counter_instead_of_summing_it() {
        let chart = translate(
            &plan(
                r#"in:snmp_metrics device_id:"dev-1" if_index:7 time:last_24h bucket:5m agg:rate series:metric_name"#,
            ),
            "serviceradar",
            None,
        )
        .expect("interface rate chart");
        let sql = &chart.sql;

        assert!(!sql.contains("SUM(value)"), "{sql}");
        assert!(
            sql.contains(
                "LAG(value) OVER (PARTITION BY gateway_id, COALESCE(agent_id, ''), metric_type, \
                 metric_name, series_key ORDER BY timestamp) AS prev_v"
            ),
            "the previous sample must come from the same physical counter: {sql}"
        );
        assert!(
            sql.contains("(v - prev_v) / NULLIF(milliseconds_diff(ts, prev_ts) / 1000.0, 0)"),
            "a rate is a delta over real elapsed time: {sql}"
        );
        assert!(sql.contains("AVG(rate_value) AS value"), "{sql}");
        assert!(sql.contains("time_slice(ts, INTERVAL 300 SECOND)"), "{sql}");
        assert!(
            sql.contains("WHERE rate_value IS NOT NULL"),
            "a reset yields no rate: {sql}"
        );
        // The request's own predicates still bound the scan inside the CTE.
        assert!(
            sql.contains("FROM serviceradar.timeseries_metrics"),
            "{sql}"
        );
        assert!(sql.contains("if_index"), "{sql}");
        refute_postgres(sql);
    }

    /// A decrease is a wrap only when adding 2^32 gives a rate a 32-bit counter
    /// could produce; anything else is a reset and must not become a spike.
    #[test]
    fn metric_rate_recovers_a_32_bit_wrap_and_drops_a_reset() {
        let chart = translate(
            &plan("in:snmp_metrics time:last_1h bucket:1m agg:rate series:metric_name"),
            "serviceradar",
            None,
        )
        .expect("rate chart");
        let sql = &chart.sql;
        let wrapped =
            "(v + 4294967296 - prev_v) / NULLIF(milliseconds_diff(ts, prev_ts) / 1000.0, 0)";

        assert!(
            sql.contains(&format!(
                "WHEN counter_width = 32 AND {wrapped} <= 4294967296 THEN {wrapped}"
            )),
            "{sql}"
        );
        assert!(
            sql.contains(&format!(
                "WHEN counter_width IS NULL AND prev_v < 4294967296 AND {wrapped} <= 4294967296 THEN {wrapped}"
            )),
            "{sql}"
        );
        assert!(sql.contains("ELSE NULL END AS rate_value"), "{sql}");
    }

    #[test]
    fn metric_rate_sum_adds_the_per_counter_rates() {
        let chart = translate(
            &plan("in:timeseries_metrics time:last_1h bucket:1m agg:rate_sum series:metric_name"),
            "serviceradar",
            None,
        )
        .expect("fleet rate chart");

        assert!(
            chart.sql.contains("SUM(rate_value) AS value"),
            "{}",
            chart.sql
        );
        assert!(chart.sql.contains("LAG(value) OVER"), "{}", chart.sql);
    }

    /// An hourly average of a counter cannot give back a delta, so a rate is
    /// never served from the rollup, however coarse the bucket.
    #[test]
    fn metric_rate_never_reads_the_hourly_rollup() {
        let chart = translate(
            &plan("in:snmp_metrics time:last_30d bucket:6h agg:rate series:device_id"),
            "serviceradar",
            None,
        )
        .expect("long rate chart");

        assert!(!chart.sql.contains("_hourly"), "{}", chart.sql);
        assert!(chart.sql.contains("LAG(value) OVER"), "{}", chart.sql);
    }

    /// A flow row is already a delta, so a flow "rate" stays the bucket total.
    #[test]
    fn flow_rate_is_still_the_bucket_total() {
        let chart = translate(
            &plan("in:flows time:last_1h bucket:5m agg:rate value_field:bytes_total"),
            "serviceradar",
            None,
        )
        .expect("flow rate chart");

        assert!(!chart.sql.contains("LAG("), "{}", chart.sql);
        assert!(chart.sql.contains("SUM("), "{}", chart.sql);
    }

    /// The per-core CPU chart splits by `core_id`, which lives in `tags`. With no
    /// way to name it the chart failed outright once metrics read the warehouse.
    #[test]
    fn metric_series_can_split_by_a_tag() {
        let chart = translate(
            &plan(
                r#"in:timeseries_metrics metric_type:"sysmon.cpu" time:last_24h bucket:5m agg:max series:core_id"#,
            ),
            "serviceradar",
            None,
        )
        .expect("per-core chart");
        assert!(
            chart.sql.contains(
                r#"COALESCE(CAST(get_json_string(tags, '$."core_id"') AS STRING), '') AS series"#
            ),
            "{}",
            chart.sql
        );

        let by_tag = translate(
            &plan("in:timeseries_metrics time:last_1h bucket:1m agg:rate_sum series:tags.radius-server"),
            "serviceradar",
            None,
        )
        .expect("split by an arbitrary tag");
        assert!(
            by_tag
                .sql
                .contains(r#"get_json_string(tags, '$."radius-server"')"#),
            "a hyphen is part of the key, not an operator: {}",
            by_tag.sql
        );
    }

    /// CNPG's `series_expr`: an unsplit chart has a NULL series, a split one folds a NULL
    /// dimension to `''`. Both the plain and the counter-rate downsample share the rule.
    #[test]
    fn chart_series_follow_the_cnpg_null_and_empty_conventions() {
        for query in [
            "in:flows time:last_1h bucket:5m agg:sum value_field:bytes_total",
            "in:snmp_metrics time:last_1h bucket:5m agg:rate",
        ] {
            let sql = translate(&plan(query), "serviceradar", None).unwrap().sql;
            assert!(sql.contains("CAST(NULL AS STRING) AS series"), "{sql}");
            assert!(!sql.contains("'all'"), "{sql}");
        }
        for query in [
            "in:snmp_metrics time:last_1h bucket:5m agg:max series:if_index",
            "in:snmp_metrics time:last_1h bucket:5m agg:rate series:if_index",
        ] {
            let sql = translate(&plan(query), "serviceradar", None).unwrap().sql;
            assert!(sql.contains("COALESCE(CAST("), "{sql}");
            assert!(sql.contains(" AS STRING), '') AS series"), "{sql}");
        }
    }

    /// The key reaches a SQL string, so it goes through CNPG's validator first.
    #[test]
    fn metric_tag_key_cannot_carry_sql() {
        let mut refused_by_the_dialect = 0;
        for series in ["tags.a'b", "tags.", r#"tags.a"b"#, "tags.a.b", "tags.a;b"] {
            let query =
                format!("in:timeseries_metrics time:last_1h bucket:1m agg:avg series:{series}");
            let Ok(parsed) = std::panic::catch_unwind(|| plan(&query)) else {
                continue; // refused by the parser, which is also a refusal
            };
            assert!(
                translate(&parsed, "serviceradar", None).is_err(),
                "{series} must be refused"
            );
            refused_by_the_dialect += 1;
        }
        assert!(
            refused_by_the_dialect > 0,
            "every case was stopped by the parser, so this proved nothing about the dialect"
        );
    }

    /// `sort:<time>:desc limit:N` keeps the NEWEST N buckets and still returns
    /// them oldest first. Ascending-only kept the oldest, so a long chart capped
    /// at 300 points stopped weeks before the present.
    #[test]
    fn downsample_limit_keeps_the_newest_buckets_in_chart_order() {
        let newest = translate(
            &plan("in:timeseries_metrics time:last_30d bucket:5m agg:avg sort:timestamp:desc limit:300"),
            "serviceradar",
            None,
        )
        .expect("newest buckets");
        assert!(
            newest
                .sql
                .starts_with("SELECT timestamp, series, value FROM (SELECT time_slice("),
            "{}",
            newest.sql
        );
        assert!(
            newest
                .sql
                .ends_with("GROUP BY 1, 2 ORDER BY 1 DESC, 2 ASC LIMIT 300 OFFSET 0) windowed ORDER BY 1 ASC, 2 ASC"),
            "{}",
            newest.sql
        );

        let oldest = translate(
            &plan("in:timeseries_metrics time:last_30d bucket:5m agg:avg limit:300"),
            "serviceradar",
            None,
        )
        .expect("default order");
        assert!(
            oldest
                .sql
                .ends_with("GROUP BY 1, 2 ORDER BY 1 ASC, 2 ASC LIMIT 300 OFFSET 0"),
            "{}",
            oldest.sql
        );
        assert!(!oldest.sql.contains("windowed"), "{}", oldest.sql);
    }

    /// The rate query reads CTEs, which must stay at the top level for the
    /// wrapped form to see them.
    #[test]
    fn rate_limit_keeps_the_newest_buckets_without_burying_its_ctes() {
        let chart = translate(
            &plan("in:snmp_metrics time:last_24h bucket:5m agg:rate series:metric_name sort:timestamp:desc limit:4"),
            "serviceradar",
            None,
        )
        .expect("newest rate buckets");
        assert!(chart.sql.starts_with("WITH ordered AS ("), "{}", chart.sql);
        assert!(
            chart.sql.contains(
                "SELECT timestamp, series, value FROM (SELECT time_slice(ts, INTERVAL 300 SECOND)"
            ),
            "{}",
            chart.sql
        );
        assert!(
            chart.sql.ends_with(
                "ORDER BY 1 DESC, 2 ASC LIMIT 4 OFFSET 0) windowed ORDER BY 1 ASC, 2 ASC"
            ),
            "{}",
            chart.sql
        );
    }

    #[test]
    fn metric_rollup_reaggregates_average_by_sample_count() {
        let chart = translate(
            &plan("in:snmp_metrics time:last_30d bucket:6h agg:avg value_field:value series:device_id"),
            "serviceradar",
            None,
        )
        .expect("metric rollup chart");
        assert!(
            chart
                .sql
                .contains("FROM serviceradar.timeseries_metrics_hourly"),
            "{}",
            chart.sql
        );
        assert!(
            chart
                .sql
                .contains("SUM(avg_value * sample_count) / NULLIF(SUM(sample_count), 0) AS value"),
            "{}",
            chart.sql
        );
        assert!(chart.sql.contains("metric_type = 'snmp'"), "{}", chart.sql);
        refute_postgres(&chart.sql);
    }

    #[test]
    fn flow_map_stats_group_by_endpoints_and_rewrite_bytes_total() {
        let compiled = translate(&plan(
            r#"in:flows time:last_1h stats:"sum(bytes_total) as bytes_total, sum(packets_total) as packets_total, count(*) as flow_count by src_endpoint_ip,dst_endpoint_ip" limit:120"#,
        ), "serviceradar", None)
        .expect("compile");
        assert!(
            compiled
                .sql
                .contains("FROM serviceradar.ocsf_network_activity")
        );
        assert!(
            compiled
                .sql
                .contains("COALESCE(bytes_in, 0) + COALESCE(bytes_out, 0)")
        );
        assert!(
            compiled.sql.contains("GROUP BY src_endpoint_ip"),
            "{}",
            compiled.sql
        );
        assert!(compiled.sql.contains("dst_endpoint_ip"), "{}", compiled.sql);
        assert!(!compiled.sql.contains("ocsf_network_activity_hourly"));
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn flow_row_select_projects_protocol_group_and_bytes_total() {
        let compiled = translate(&plan("in:flows time:last_1h limit:5"), "serviceradar", None)
            .expect("compile");
        assert!(
            compiled.sql.contains("AS protocol_group"),
            "{}",
            compiled.sql
        );
        assert!(compiled.sql.contains("AS bytes_total"), "{}", compiled.sql);
        assert!(
            compiled.sql.contains("ORDER BY time DESC"),
            "{}",
            compiled.sql
        );
        assert!(!compiled.sql.contains("SELECT *"), "{}", compiled.sql);
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn flow_rows_project_the_exporter_protocol() {
        // The warehouse row has no ocsf_payload, so this column is the only
        // place a flow table can learn whether the row was NetFlow, IPFIX or sFlow.
        for query in [
            "in:flows time:last_1h limit:5",
            "in:attributed_flows time:last_1h limit:5",
            "in:flows in_if_name:eth0 time:last_1h limit:5",
        ] {
            let compiled = translate(&plan(query), "serviceradar", None).expect("compile");
            let projection = compiled.sql.split(" FROM ").next().unwrap();
            assert!(
                projection.contains("COALESCE(flow_source, 'Unknown') AS flow_source")
                    || projection.contains("COALESCE(f.flow_source, 'Unknown') AS flow_source"),
                "{query}: {projection}"
            );
        }
    }

    #[test]
    fn flow_rows_project_the_stored_attribution_columns() {
        // The warehouse row has no ocsf_payload: the flow details read the
        // agent, partition, process, container, workload and public endpoint
        // from these columns or not at all.
        for query in [
            "in:flows time:last_1h limit:5",
            "in:attributed_flows time:last_1h limit:5",
        ] {
            let compiled = translate(&plan(query), "serviceradar", None).expect("compile");
            let projection = compiled.sql.split(" FROM ").next().unwrap();
            for column in [
                "`partition`",
                "agent_id",
                "uid",
                "container_id",
                "workload_identity",
                "public_endpoint",
            ] {
                assert!(
                    projection.split(", ").any(|field| field == column),
                    "{query}: {column} missing from {projection}"
                );
            }
        }
    }

    #[test]
    fn interface_filtered_flow_rows_qualify_the_columns_the_join_also_defines() {
        let compiled = translate(
            &plan("in:flows in_if_name:eth0 time:last_24h sort:time:desc limit:100"),
            "serviceradar",
            None,
        )
        .expect("interface filtered rows");

        assert!(compiled.sql.contains("netflow_interface_cache AS in_if"));

        let projection = compiled.sql.split(" FROM ").next().unwrap();
        for ambiguous in ["device_uid", "sampler_address"] {
            assert!(
                !projection.split(", ").any(|item| item == ambiguous),
                "{projection}"
            );
            assert!(
                projection.contains(&format!("f.{ambiguous} AS {ambiguous}")),
                "{projection}"
            );
        }
        refute_postgres(&compiled.sql);
    }

    // A flow row is stamped with its end time, so a one-minute chart booked a five-minute
    // transfer into one bucket at five times its real rate (#5970). The values each scenario
    // produces were checked against StarRocks; these pin the compiled contract that produces
    // them, for the NetFlow traffic panel's shape and the other bucketed volume sums.
    #[test]
    fn sub_hour_flow_volume_buckets_spread_each_flow_over_its_interval() {
        let window = "time:[2026-01-01T10:00:00Z,2026-01-01T12:00:00Z]";
        let home = "time_slice(`time`, INTERVAL 60 SECOND)";
        for query in [
            format!("in:flows {window} bucket:1m agg:sum value_field:bytes_total limit:120"),
            format!(
                r#"in:flows {window} stats:"sum(packets_total) as packets by time:1m" limit:120"#
            ),
            format!(
                "in:attributed_flows {window} bucket:1m agg:rate_sum value_field:bytes_in limit:120"
            ),
        ] {
            let sql = translate(&plan(&query), "serviceradar", None).unwrap().sql;
            // One row per overlapped bucket, named by its offset from the row's own bucket.
            assert!(
                sql.contains(&format!("seconds_add({home}, spread.k)")),
                "{sql}"
            );
            // The expansion starts no earlier than the window's first bucket, so a flow that
            // began before the window contributes only its in-window share...
            assert!(
                sql.contains(
                    "time_slice(CAST('2026-01-01 10:00:00' AS DATETIME), INTERVAL 60 SECOND)"
                ),
                "{sql}"
            );
            // ...and no more than MAX_BUCKETS - 1 buckets before the row's own.
            assert!(
                sql.contains(&format!(
                    "seconds_sub({home}, {})",
                    (flow_spread::MAX_BUCKETS - 1) * 60
                )),
                "{sql}"
            );
            // NULL starts, zero durations and flows inside one bucket keep today's booking.
            assert!(
                sql.contains(&format!(
                    "(start_time IS NOT NULL AND end_time IS NOT NULL AND start_time < end_time \
AND milliseconds_diff({home}, start_time) > 0)"
                )),
                "{sql}"
            );
        }
    }

    #[test]
    fn only_bucketed_flow_volume_sums_are_spread() {
        let window = "time:[2026-01-01T10:00:00Z,2026-01-01T12:00:00Z]";
        // Beside a spread sum, every other aggregate reads a flow once, in its own bucket.
        let mixed = translate(
            &plan(&format!(
                r#"in:flows {window} stats:"sum(bytes_total) as bytes, count(*) as flows, avg(bytes_total) as mean by time:1m""#
            )),
            "serviceradar",
            None,
        )
        .unwrap()
        .sql;
        assert!(
            mixed.contains("COUNT((CASE WHEN spread.k = 0 THEN 1 END)) AS flows"),
            "{mixed}"
        );
        assert!(
            mixed.contains("AVG((CASE WHEN spread.k = 0 THEN "),
            "{mixed}"
        );

        for (query, raw) in [
            (
                format!("in:flows {window} bucket:1m agg:avg value_field:bytes_total"),
                false,
            ),
            (format!("in:flows {window} bucket:1m agg:count"), false),
            (format!("in:flows {window} limit:50"), false),
            (
                format!(
                    r#"in:flows {window} stats:"sum(bytes_total) as bytes by src_endpoint_ip""#
                ),
                false,
            ),
            (
                format!(r#"in:flows {window} stats:"count(*) as flows by time:1m""#),
                false,
            ),
            (
                format!("in:timeseries_metrics {window} bucket:1m agg:sum"),
                false,
            ),
            // Hour-grained: the rollup books by row time, and so does its raw fallback.
            (
                "in:flows time:last_7d bucket:1h agg:sum value_field:bytes_total".to_string(),
                false,
            ),
            (
                "in:flows time:last_7d bucket:1h agg:sum value_field:bytes_total".to_string(),
                true,
            ),
        ] {
            let plan = plan(&query);
            let compiled = if raw {
                translate_raw(&plan, "serviceradar", None)
            } else {
                translate(&plan, "serviceradar", None)
            }
            .unwrap();
            assert!(
                !compiled.sql.contains("generate_series"),
                "{query}: {}",
                compiled.sql
            );
        }
    }

    #[test]
    fn flow_downsample_emits_timestamp_series_value() {
        let compiled = translate(&plan(
            "in:flows time:last_1h bucket:1m agg:sum value_field:bytes_total series:protocol_group limit:2000",
        ), "serviceradar", None)
        .expect("compile");
        assert!(
            compiled.sql.contains(
                "seconds_add(time_slice(`time`, INTERVAL 60 SECOND), spread.k) AS timestamp"
            ),
            "{}",
            compiled.sql
        );
        assert!(compiled.sql.contains("AS series"), "{}", compiled.sql);
        assert!(compiled.sql.contains("AS value"), "{}", compiled.sql);
        assert!(
            compiled.sql.contains("protocol_num = 6"),
            "{}",
            compiled.sql
        );
        assert!(compiled.sql.contains("GROUP BY 1, 2"), "{}", compiled.sql);
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn flow_stats_compile_to_starrocks_sql_without_postgres_functions() {
        let compiled = translate(
            &plan(r#"in:flows time:last_1h stats:"sum(bytes_in) as bytes_in" limit:10"#),
            "serviceradar",
            None,
        )
        .expect("compile");
        assert!(
            compiled
                .sql
                .contains("FROM serviceradar.ocsf_network_activity")
        );
        assert!(compiled.sql.contains("SUM((CAST(COALESCE(bytes_in, 0) AS DOUBLE) * GREATEST(COALESCE(sampling_rate, 1), 1))) AS bytes_in"));
        assert!(compiled.sql.contains("LIMIT 10"));
        refute_postgres(&compiled.sql);
    }

    // The aggregates below are exercised on a dataset StarRocks already serves,
    // because MTR is not a warehouse dataset yet. What is being verified is that
    // the dialect emits the correct SHAPE — a ratio of sums, a weighted mean, a
    // NULL guard — so the numbers match the relational builder when MTR does
    // arrive there.

    #[test]
    fn loss_ratio_compiles_to_a_ratio_of_sums_in_starrocks() {
        let compiled = translate(
            &plan(
                r#"in:flows time:last_1h stats:"loss_ratio(packets_in, packets_out) as loss by app" limit:10"#,
            ),
            "serviceradar",
            None,
        )
        .expect("compile");

        let sql = compiled.sql.to_uppercase();
        assert!(sql.contains("CASE WHEN"), "{}", compiled.sql);
        assert!(sql.contains("ELSE NULL END"), "{}", compiled.sql);
        assert!(sql.contains("SUM("), "{}", compiled.sql);
        assert!(
            !sql.contains("AVG("),
            "loss must not compile to an average: {}",
            compiled.sql
        );
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn wavg_compiles_to_a_weighted_mean_in_starrocks() {
        let compiled = translate(
            &plan(
                r#"in:flows time:last_1h stats:"wavg(bytes_in, packets_in) as avg_size by app" limit:10"#,
            ),
            "serviceradar",
            None,
        )
        .expect("compile");

        let sql = compiled.sql.to_uppercase();
        assert!(sql.contains("CASE WHEN"), "{}", compiled.sql);
        assert!(sql.contains("ELSE NULL END"), "{}", compiled.sql);
        assert!(
            !sql.contains("AVG("),
            "a weighted mean must not compile to AVG: {}",
            compiled.sql
        );
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn every_two_argument_aggregate_compiles_on_the_warehouse_backend() {
        // Parity guard, the warehouse half: adding a name to TWO_ARG_AGGREGATES
        // without implementing it in this dialect fails here, so an aggregate
        // cannot ship working on one backend and erroring on the other.
        for name in crate::parser::TWO_ARG_AGGREGATES {
            let args = match *name {
                "loss_ratio" => "packets_in, packets_out",
                "wavg" => "bytes_in, packets_in",
                other => panic!("no warehouse test arguments defined for '{other}'"),
            };
            let query =
                format!(r#"in:flows time:last_1h stats:"{name}({args}) as v by app" limit:10"#);
            translate(&plan(&query), "serviceradar", None)
                .unwrap_or_else(|err| panic!("{name} must compile for StarRocks: {err}"));
        }
    }

    #[test]
    fn two_argument_aggregations_reject_a_single_argument_in_starrocks() {
        for query in [
            r#"in:flows time:last_1h stats:"loss_ratio(packets_in) as loss by app" limit:10"#,
            r#"in:flows time:last_1h stats:"wavg(bytes_in) as avg_size by app" limit:10"#,
        ] {
            let result = translate(&plan(query), "serviceradar", None);
            assert!(result.is_err(), "{query} should be refused");
        }
    }

    #[test]
    fn two_argument_aggregation_survives_comma_splitting_in_starrocks() {
        // Splitting the projection on every comma would tear the two-argument
        // call in half, leaving an aggregation the dialect cannot parse.
        let compiled = translate(
            &plan(
                r#"in:flows time:last_1h stats:"loss_ratio(packets_in, packets_out) as loss, sum(bytes_in) as bytes_in by app" limit:10"#,
            ),
            "serviceradar",
            None,
        )
        .expect("compile");

        assert!(compiled.sql.contains("AS loss"), "{}", compiled.sql);
        assert!(compiled.sql.contains("AS bytes_in"), "{}", compiled.sql);
    }

    #[test]
    fn time_bucket_group_dimension_uses_the_requested_duration() {
        // date_trunc takes only named units and the profile builder hardcodes
        // 'hour', so a 5m bucket must not be silently widened to an hour.
        let compiled = translate(
            &plan(
                r#"in:flows time:last_1h stats:"sum(bytes_in) as bytes_in by time:5m" limit:100"#,
            ),
            "serviceradar",
            None,
        )
        .expect("compile");

        assert!(compiled.sql.contains("time_slice("), "{}", compiled.sql);
        assert!(
            compiled.sql.contains("INTERVAL 300 SECOND"),
            "the requested 5m bucket must survive: {}",
            compiled.sql
        );
        assert!(compiled.sql.contains("AS bucket"), "{}", compiled.sql);
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn long_window_flow_stats_preserve_raw_window() {
        let compiled = translate(
            &plan(r#"in:flows time:last_7d stats:"sum(bytes_in) as bytes_in" limit:10"#),
            "serviceradar",
            None,
        )
        .expect("compile");
        assert!(
            compiled
                .sql
                .contains("FROM serviceradar.ocsf_network_activity WHERE")
        );
        assert!(compiled.sql.contains("SUM((CAST(COALESCE(bytes_in, 0) AS DOUBLE) * GREATEST(COALESCE(sampling_rate, 1), 1))) AS bytes_in"));
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn unsupported_mv_filters_fall_back_to_raw_flows() {
        let compiled = translate(&plan(
            r#"in:flows time:last_7d src_endpoint_ip:192.0.2.10 stats:"sum(bytes_in) as bytes_in" limit:10"#,
        ), "serviceradar", None)
        .expect("compile");
        assert!(
            compiled
                .sql
                .contains("FROM serviceradar.ocsf_network_activity ")
                || compiled
                    .sql
                    .contains("FROM serviceradar.ocsf_network_activity WHERE")
        );
        assert!(!compiled.sql.contains("ocsf_network_activity_hourly"));
    }

    #[test]
    fn timeseries_metrics_compile_to_starrocks_sql() {
        let compiled = translate(
            &plan(r#"in:timeseries_metrics time:last_1h stats:"avg(value) as avg_value" limit:20"#),
            "serviceradar",
            None,
        )
        .expect("compile");
        assert!(
            compiled
                .sql
                .contains("FROM serviceradar.timeseries_metrics")
        );
        assert!(compiled.sql.contains("AVG(value) AS avg_value"));
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn long_window_metrics_preserve_raw_window() {
        let compiled = translate(
            &plan(r#"in:snmp_metrics time:last_7d stats:"avg(value) as avg_value" limit:20"#),
            "serviceradar",
            None,
        )
        .expect("compile");
        assert!(
            compiled
                .sql
                .contains("FROM serviceradar.timeseries_metrics WHERE")
        );
        assert!(compiled.sql.contains("metric_type = 'snmp'"));
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn logs_and_events_compile_to_starrocks_sql() {
        let logs =
            translate(&plan("in:logs time:last_1h limit:5"), "serviceradar", None).expect("logs");
        assert!(logs.sql.contains("FROM serviceradar.logs"));
        assert!(logs.sql.contains("`timestamp`"));

        let events = translate(
            &plan("in:events time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("events");
        assert!(events.sql.contains("FROM serviceradar.events"));
        assert!(events.sql.contains("`time`"));
        refute_postgres(&logs.sql);
        refute_postgres(&events.sql);
    }

    // The events and logs tables hold JSON documents of up to 1 MiB each. A
    // `SELECT * ... ORDER BY time DESC LIMIT n` made the TOP-N carry every
    // full-width row in the window and failed with MEM_LIMIT_EXCEEDED on a busy
    // window. The page is ranked on the primary key alone, and the documents
    // are read back only for the rows on it.
    #[test]
    fn event_and_log_row_listings_rank_keys_before_reading_documents() {
        let mut listing = plan(
            "in:security_findings time:[2026-09-19T10:00:00Z,2026-09-19T16:00:00Z] severity:High limit:20",
        );
        listing.offset = 40;
        let sql = translate(&listing, "serviceradar", None)
            .expect("events")
            .sql;

        assert_eq!(
            sql,
            "SELECT e.* FROM serviceradar.events AS e \
             JOIN (SELECT id AS page_id, `time` AS page_time FROM serviceradar.events \
             WHERE `time` >= '2026-09-19T10:00:00Z' AND `time` < '2026-09-19T16:00:00Z' \
             AND (category_uid = 2) AND severity = 'High' \
             ORDER BY time DESC LIMIT 20 OFFSET 40) AS page \
             ON e.id = page.page_id AND e.`time` = page.page_time \
             WHERE e.`time` >= '2026-09-19T10:00:00Z' AND e.`time` < '2026-09-19T16:00:00Z' \
             ORDER BY time DESC"
        );

        // A caller's own order is applied to the key ranking and to the page.
        let sorted = translate(
            &plan("in:events time:last_1h sort:severity_id:desc limit:5"),
            "serviceradar",
            None,
        )
        .expect("sorted")
        .sql;
        assert_eq!(
            sorted.matches("ORDER BY severity_id DESC").count(),
            2,
            "{sorted}"
        );

        // CNPG breaks a tie on the time by severity, with unclassified rows first.
        let logs = translate(
            &plan("in:logs time:[2026-09-19T10:00:00Z,2026-09-19T16:00:00Z] service_name:alpha limit:5"),
            "serviceradar",
            None,
        )
        .expect("logs")
        .sql;
        assert_eq!(
            logs,
            "SELECT e.* FROM serviceradar.logs AS e \
             JOIN (SELECT id AS page_id, `timestamp` AS page_time FROM serviceradar.logs \
             WHERE `timestamp` >= '2026-09-19T10:00:00Z' AND `timestamp` < '2026-09-19T16:00:00Z' \
             AND service_name = 'alpha' \
             ORDER BY timestamp DESC, severity_number DESC NULLS FIRST LIMIT 5 OFFSET 0) AS page \
             ON e.id = page.page_id AND e.`timestamp` = page.page_time \
             WHERE e.`timestamp` >= '2026-09-19T10:00:00Z' AND e.`timestamp` < '2026-09-19T16:00:00Z' \
             ORDER BY timestamp DESC, severity_number DESC NULLS FIRST"
        );

        // Aggregates read no document and keep their direct shape.
        let stats = translate(
            &plan("in:events time:last_1h stats:\"count() as total\""),
            "serviceradar",
            None,
        )
        .expect("stats")
        .sql;
        assert!(!stats.contains("page_id"), "{stats}");
    }

    #[test]
    fn logs_window_and_order_by_event_timestamp_not_observed() {
        let compiled = translate(
            &plan(
                "in:logs time:[2026-09-19T10:00:00Z,2026-09-19T16:00:00Z] sort:timestamp:desc limit:5",
            ),
            "serviceradar",
            None,
        )
        .expect("logs compile");
        let sql = &compiled.sql;
        assert!(sql.contains("`timestamp` >="), "{sql}");
        assert!(sql.contains("`timestamp` <"), "{sql}");
        assert!(sql.contains("ORDER BY timestamp DESC"), "{sql}");
        assert!(
            !sql.contains("COALESCE(observed_timestamp"),
            "the warehouse must window/order by event timestamp, not observed: {sql}"
        );
    }

    #[test]
    fn attributed_flows_filter_persisted_pid_not_live_catalog_join() {
        let compiled = translate(
            &plan("in:attributed_flows time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("compile");
        assert!(
            compiled
                .sql
                .contains("FROM serviceradar.ocsf_network_activity")
        );
        assert!(
            !compiled.sql.contains("AND pid IS NOT NULL"),
            "{}",
            compiled.sql
        );
        assert!(
            compiled.sql.contains("AS attribution_status"),
            "{}",
            compiled.sql
        );
        assert!(!compiled.sql.contains("flow_process_attribution_current"));
        assert!(!compiled.sql.contains("ocsf_network_activity_hourly"));
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn flow_hostname_join_cnpg_devices() {
        let compiled = translate(&plan(
            r#"in:flows hostname:host-alpha time:last_1h stats:"sum(bytes_in) as bytes_in" limit:10"#,
        ), "serviceradar", None)
        .expect("compile");
        assert!(
            compiled
                .sql
                .contains("cnpg_platform.platform.ocsf_devices AS dev")
        );
        assert!(compiled.sql.contains("dev.uid = f.device_uid"));
        refute_postgres(&compiled.sql);
    }

    #[test]
    fn country_breakdowns_resolve_against_the_cnpg_geoip_cache() {
        // Neither backend stores a country on the flow row; CNPG joins
        // ip_geo_enrichment_cache at query time and so must the warehouse, or
        // the geo heatmap is refused as an unsupported field.
        let base = "in:flows time:last_1h";
        let dst = translate(
            &plan(&format!(
                "{base} stats:\"sum(bytes_total) as total_bytes by dst_country_iso2\" sort:total_bytes:desc limit:64"
            )),
            "serviceradar",
            None,
        )
        .expect("destination country breakdown");
        assert!(
            dst.sql.contains(
                "LEFT JOIN cnpg_platform.platform.ip_geo_enrichment_cache AS dst_geo ON dst_geo.ip = f.dst_endpoint_ip AND (dst_geo.expires_at IS NULL OR dst_geo.expires_at > UTC_TIMESTAMP())"
            ),
            "{}",
            dst.sql
        );
        assert!(
            dst.sql
                .contains("COALESCE(dst_geo.country_iso2, 'Unknown')")
        );
        assert!(!dst.sql.contains("src_geo"), "{}", dst.sql);
        refute_postgres(&dst.sql);

        let src = translate(
            &plan(&format!(
                "{base} stats:\"sum(bytes_total) as total_bytes by src_country\" sort:total_bytes:desc limit:64"
            )),
            "serviceradar",
            None,
        )
        .expect("source country breakdown");
        assert!(
            src.sql
                .contains("ip_geo_enrichment_cache AS src_geo ON src_geo.ip = f.src_endpoint_ip")
        );
        assert!(
            src.sql
                .contains("COALESCE(src_geo.country_iso2, 'Unknown')")
        );
        assert!(!src.sql.contains("dst_geo"), "{}", src.sql);

        // A plain flow query must not pay for a join it does not read.
        let plain = translate(
            &plan(&format!(
                "{base} stats:\"sum(bytes_total) as total_bytes by dst_endpoint_port\" limit:5"
            )),
            "serviceradar",
            None,
        )
        .expect("plain breakdown");
        assert!(
            !plain.sql.contains("ip_geo_enrichment_cache"),
            "{}",
            plain.sql
        );
    }

    #[test]
    fn top_interfaces_resolve_names_and_speeds_from_the_cnpg_interface_cache() {
        // The warehouse row stores only the ifIndex; the name and speed live in
        // netflow_interface_cache, which CNPG reaches with a lateral subquery.
        let base = "in:flows time:last_1h";
        let ingress = translate(
            &plan(&format!(
                "{base} stats:sum(bytes_total) as bytes_total by sampler_address,input_snmp,in_if_name,in_if_speed_bps sort:bytes_total:desc limit:5"
            )),
            "serviceradar",
            None,
        )
        .expect("ingress top interfaces");
        assert!(
            ingress.sql.contains(
                "LEFT JOIN cnpg_platform.platform.netflow_interface_cache AS in_if ON in_if.sampler_address = f.sampler_address AND in_if.if_index = f.input_snmp"
            ),
            "{}",
            ingress.sql
        );
        assert!(ingress.sql.contains("COALESCE(in_if.if_name, 'Unknown')"));
        assert!(
            ingress
                .sql
                .contains("COALESCE(CAST(in_if.if_speed_bps AS STRING), 'Unknown')")
        );
        assert!(!ingress.sql.contains("out_if"));
        refute_postgres(&ingress.sql);

        let egress = translate(
            &plan(&format!(
                "{base} stats:sum(bytes_total) as bytes_total by sampler_address,output_snmp,out_if_name,out_if_speed_bps sort:bytes_total:desc limit:5"
            )),
            "serviceradar",
            None,
        )
        .expect("egress top interfaces");
        assert!(
            egress.sql.contains(
                "LEFT JOIN cnpg_platform.platform.netflow_interface_cache AS out_if ON out_if.sampler_address = f.sampler_address AND out_if.if_index = f.output_snmp"
            ),
            "{}",
            egress.sql
        );
        assert!(egress.sql.contains("COALESCE(out_if.if_name, 'Unknown')"));
        assert!(!egress.sql.contains("in_if"));
    }

    #[test]
    fn flows_without_interface_fields_do_not_join_the_interface_cache() {
        let compiled = translate(
            &plan("in:flows time:last_1h stats:sum(bytes_total) as bytes_total by sampler_address limit:5"),
            "serviceradar",
            None,
        )
        .expect("compile");
        assert!(!compiled.sql.contains("netflow_interface_cache"));
    }

    #[test]
    fn unsupported_prefix_tag_filter_returns_capability_error() {
        assert!(
            translate(
                &plan("in:flows prefix_tag:example time:last_1h limit:10"),
                "serviceradar",
                None
            )
            .is_err()
        );
    }

    #[test]
    fn plain_flows_do_not_join_the_cnpg_catalog() {
        let compiled = translate(&plan("in:flows time:last_1h limit:5"), "serviceradar", None)
            .expect("compile");
        assert!(!compiled.sql.contains("cnpg_platform"));
        assert!(
            compiled
                .sql
                .contains("FROM serviceradar.ocsf_network_activity")
        );
    }

    #[test]
    fn current_alert_state_stays_a_capability_error() {
        let err = translate(
            &plan("in:alerts time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect_err("alerts");
        assert!(err.to_string().contains("starrocks_unsupported_entity"));
    }

    #[test]
    fn flow_summary_stats_carry_observed_coverage_bounds() {
        // The dashboard divides bytes/packets by MAX(time) - MIN(time), the same
        // observed-coverage denominator CNPG uses, so those two bounds have to
        // survive compilation.
        let compiled = translate(
            &plan(
                r#"in:flows time:last_1h stats:"sum(bytes_total) as bytes_total, sum(packets_total) as packets_total, count(*) as flow_count, min(time) as first_seen, max(time) as last_seen" limit:1"#,
            ),
            "serviceradar",
            None,
        )
        .expect("flow summary");
        assert!(compiled.sql.contains("AS first_seen"));
        assert!(compiled.sql.contains("AS last_seen"));
    }

    #[test]
    fn attributed_flows_are_a_subset_of_flows_not_a_projection() {
        // CNPG filters ocsf_payload ->> 'event_type' = 'attributed_flow'; without
        // the same predicate the Attributed Flows page aggregates every NetFlow
        // record in the window and labels it all unmatched.
        let attributed = translate(
            &plan("in:attributed_flows time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("attributed");
        assert!(attributed.sql.contains("event_type = 'attributed_flow'"));

        let flows =
            translate(&plan("in:flows time:last_1h limit:5"), "serviceradar", None).expect("flows");
        assert!(!flows.sql.contains("event_type ="));
    }

    #[test]
    fn every_dataset_is_qualified_with_the_configured_database() {
        for query in [
            "in:flows time:last_1h limit:5",
            "in:attributed_flows time:last_1h limit:5",
            "in:timeseries_metrics time:last_1h limit:5",
            "in:logs time:last_1h limit:5",
            "in:events time:last_1h limit:5",
        ] {
            let compiled = translate(&plan(query), "warehouse", None).expect(query);
            assert!(
                compiled.sql.contains("warehouse."),
                "{query} did not use the configured database: {}",
                compiled.sql
            );
            assert!(
                !compiled.sql.contains("serviceradar."),
                "{query} still names the default database: {}",
                compiled.sql
            );
        }
    }

    #[test]
    fn prefix_tags_are_read_from_the_warehouse_row_not_the_catalog() {
        let compiled = translate(
            &plan("in:flows time:last_1h src_prefix_tags:example limit:5"),
            "serviceradar",
            None,
        )
        .expect("prefix tags");
        assert!(!compiled.sql.contains("cnpg_platform"));
        assert!(!compiled.sql.contains("prefix_tags_catalog"));
    }

    #[test]
    fn event_entities_carry_their_class_and_category_discriminators() {
        // The warehouse `events` table holds every shadowed family, so an
        // entity scoped to one of them must filter the same way CNPG does or
        // it returns firewall/Falco/Trivy rows labelled as that family.
        let findings = translate(
            &plan("in:security_findings time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("findings");
        assert!(findings.sql.contains("FROM serviceradar.events"));
        assert!(findings.sql.contains("category_uid = 2"));

        let scans = translate(
            &plan("in:scan_activity time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("scans");
        assert!(scans.sql.contains("class_uid = 6007 AND category_uid = 6"));

        let dns = translate(
            &plan("in:dns_activity time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("dns");
        assert!(dns.sql.contains("class_uid = 4003 AND category_uid = 4"));

        // The unscoped entity spans every family, exactly as it does on CNPG.
        let all = translate(
            &plan("in:events time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("events");
        assert!(!all.sql.contains("class_uid"));
        assert!(!all.sql.contains("category_uid"));
    }

    #[test]
    fn event_entity_aliases_resolve_to_the_same_scope() {
        for (query, expected) in [
            ("in:findings time:last_1h limit:5", "category_uid = 2"),
            (
                "in:security_finding time:last_1h limit:5",
                "category_uid = 2",
            ),
            (
                "in:security_scans time:last_1h limit:5",
                "class_uid = 6007 AND category_uid = 6",
            ),
            (
                "in:pdns time:last_1h limit:5",
                "class_uid = 4003 AND category_uid = 4",
            ),
        ] {
            let compiled = translate(&plan(query), "serviceradar", None).expect(query);
            assert!(compiled.sql.contains(expected), "{query}: {}", compiled.sql);
        }
    }

    #[test]
    fn metric_entities_carry_their_metric_type_discriminator() {
        let snmp = translate(
            &plan("in:snmp_metrics time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("snmp");
        assert!(snmp.sql.contains("FROM serviceradar.timeseries_metrics"));
        assert!(snmp.sql.contains("metric_type = 'snmp'"));

        let netperf = translate(
            &plan("in:netperf time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("netperf");
        assert!(netperf.sql.contains("metric_type = 'rperf'"));

        let netperf_metrics = translate(
            &plan("in:netperf_metrics time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("netperf_metrics");
        assert!(netperf_metrics.sql.contains("metric_type = 'rperf'"));

        // The unscoped entity spans every family, exactly as it does on CNPG.
        let all = translate(
            &plan("in:timeseries_metrics time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect("all");
        assert!(!all.sql.contains("metric_type ="));
    }

    #[test]
    fn flow_grouping_quotes_the_reserved_partition_column() {
        let compiled = translate(&plan(
            r#"in:flows time:last_1h stats:"sum(bytes_total) as bytes_total by src_endpoint_ip,dst_endpoint_ip,partition" limit:10"#,
        ), "serviceradar", None)
        .expect("partition grouping");
        assert!(compiled.sql.contains("`partition` AS flow_partition"));
        assert!(
            compiled
                .sql
                .contains("GROUP BY src_endpoint_ip, dst_endpoint_ip, `partition`")
        );
    }

    #[test]
    fn unsupported_entities_return_a_capability_error() {
        let err = translate(
            &plan("in:devices time:last_1h limit:5"),
            "serviceradar",
            None,
        )
        .expect_err("devices");
        assert!(err.to_string().contains("starrocks_unsupported_entity"));
    }

    #[test]
    fn tcp_flag_labels_are_rebuilt_from_the_bitmask() {
        for group in ["tcp_flags_label", "tcp_flag"] {
            let compiled = translate(
                &plan(&format!(
                    r#"in:flows time:last_1h stats:"count(*) as flows by {group}" limit:10"#
                )),
                "serviceradar",
                None,
            )
            .expect(group);
            let sql = &compiled.sql;
            let label = "CASE WHEN tcp_flags IS NULL OR tcp_flags < 0 OR BITAND(tcp_flags, 255) = 0 THEN 'none' ELSE CONCAT_WS(',', IF(BITAND(tcp_flags, 128) = 0, NULL, 'CWR'), IF(BITAND(tcp_flags, 64) = 0, NULL, 'ECE'), IF(BITAND(tcp_flags, 32) = 0, NULL, 'URG'), IF(BITAND(tcp_flags, 16) = 0, NULL, 'ACK'), IF(BITAND(tcp_flags, 8) = 0, NULL, 'PSH'), IF(BITAND(tcp_flags, 4) = 0, NULL, 'RST'), IF(BITAND(tcp_flags, 2) = 0, NULL, 'SYN'), IF(BITAND(tcp_flags, 1) = 0, NULL, 'FIN')) END";
            assert!(
                sql.contains(&format!("{label} AS tcp_flags_label")),
                "{sql}"
            );
            assert!(sql.contains(&format!(" GROUP BY {label}")), "{sql}");
            // The warehouse row has no label array, and needs no catalog.
            assert!(!sql.contains("tcp_flags_labels"), "{sql}");
            assert!(!sql.contains("array_to_string"), "{sql}");
            assert!(!sql.contains("cnpg_platform"), "{sql}");
        }
    }

    // Evaluates the emitted label expression the way the warehouse does:
    // BITAND on the integer, CONCAT_WS skipping NULL arguments, and a NULL
    // comparison never being true.
    fn eval_tcp_flags_label(sql: &str, mask: Option<i64>) -> String {
        let rest = sql
            .strip_prefix("CASE WHEN m IS NULL OR m < 0 OR BITAND(m, ")
            .expect("guard");
        let (known, rest) = rest.split_once(") = 0 THEN '").expect("known bits");
        let known: i64 = known.parse().expect("known bits literal");
        let (empty, rest) = rest.split_once("' ELSE CONCAT_WS('").expect("empty label");
        let (separator, rest) = rest.split_once("', ").expect("separator");
        let terms = rest.strip_suffix(") END").expect("end");
        let Some(mask) = mask.filter(|mask| *mask >= 0 && mask & known != 0) else {
            return empty.to_string();
        };
        terms
            .split("), ")
            .filter_map(|term| {
                let term = term.strip_prefix("IF(BITAND(m, ").expect("term");
                let (bit, name) = term.split_once(") = 0, NULL, '").expect("bit");
                let bit: i64 = bit.parse().expect("bit literal");
                let name = name.trim_end_matches(')').trim_end_matches('\'');
                (mask & bit != 0).then_some(name)
            })
            .collect::<Vec<_>>()
            .join(separator)
    }

    #[test]
    fn tcp_flag_labels_name_set_bits_in_order_and_none_otherwise() {
        let sql = tcp_flags_label_sql("m");
        for (mask, label) in [
            (None, "none"),
            (Some(0), "none"),
            (Some(256), "none"),
            (Some(-1), "none"),
            (Some(2), "SYN"),
            (Some(18), "ACK,SYN"),
            (Some(255), "CWR,ECE,URG,ACK,PSH,RST,SYN,FIN"),
        ] {
            assert_eq!(eval_tcp_flags_label(&sql, mask), label, "{mask:?}");
        }
    }

    #[test]
    fn duration_buckets_use_the_cnpg_edges() {
        for group in ["duration_bucket", "duration"] {
            let compiled = translate(
                &plan(&format!(
                    r#"in:flows time:last_1h stats:"count(*) as flows by {group}" limit:10"#
                )),
                "serviceradar",
                None,
            )
            .expect(group);
            let sql = &compiled.sql;
            let bucket = "CASE WHEN start_time IS NULL OR end_time IS NULL THEN 'unknown' WHEN MILLISECONDS_DIFF(end_time, start_time) < 1000 THEN '<1s' WHEN MILLISECONDS_DIFF(end_time, start_time) < 10000 THEN '1-10s' WHEN MILLISECONDS_DIFF(end_time, start_time) < 60000 THEN '10-60s' WHEN MILLISECONDS_DIFF(end_time, start_time) < 300000 THEN '1-5m' ELSE '>5m' END";
            assert!(
                sql.contains(&format!("{bucket} AS duration_bucket")),
                "{sql}"
            );
            assert!(sql.contains(&format!(" GROUP BY {bucket}")), "{sql}");
            assert!(!sql.contains("EXTRACT(EPOCH"), "{sql}");
            assert!(!sql.contains("cnpg_platform"), "{sql}");
        }
    }

    #[test]
    fn exporter_names_resolve_against_the_cnpg_exporter_cache() {
        let compiled = translate(
            &plan(
                r#"in:flows time:last_1h stats:"sum(bytes_total) as bytes by exporter_name" sort:bytes:desc limit:10"#,
            ),
            "serviceradar",
            None,
        )
        .expect("exporter_name grouping");
        let sql = &compiled.sql;
        assert!(
            sql.contains(
                "FROM serviceradar.ocsf_network_activity AS f LEFT JOIN cnpg_platform.platform.netflow_exporter_cache AS exp ON exp.sampler_address = f.sampler_address"
            ),
            "{sql}"
        );
        assert!(
            sql.contains("COALESCE(exp.exporter_name, 'Unknown') AS exporter_name"),
            "{sql}"
        );
        assert!(
            sql.contains(" GROUP BY COALESCE(exp.exporter_name, 'Unknown')"),
            "{sql}"
        );
        // Both tables carry `sampler_address`, so the flow side is qualified.
        assert!(sql.contains("f.bytes_total"), "{sql}");
        assert!(sql.contains("f.`time` >= "), "{sql}");
        assert!(!sql.contains("ocsf_network_activity_hourly"), "{sql}");
        assert!(!sql.contains("(SELECT ec.exporter_name"), "{sql}");

        let series = translate(
            &plan("in:flows time:last_24h bucket:1h agg:sum value_field:bytes_total series:exporter_name"),
            "serviceradar",
            None,
        )
        .expect("exporter_name series");
        assert!(
            series.sql.contains("netflow_exporter_cache AS exp"),
            "{}",
            series.sql
        );
        assert!(
            !series.sql.contains("ocsf_network_activity_hourly"),
            "{}",
            series.sql
        );

        let plain = translate(
            &plan(r#"in:flows time:last_1h stats:"count(*) as flows by sampler_address""#),
            "serviceradar",
            None,
        )
        .expect("plain grouping");
        assert!(
            !plain.sql.contains("netflow_exporter_cache"),
            "{}",
            plain.sql
        );
    }

    #[test]
    fn cidr_filters_become_a_hex_range_over_the_endpoint() {
        for (query, endpoint, other, width, first, last) in [
            (
                "src_cidr:192.0.2.0/24",
                "src",
                "dst",
                8,
                "c0000200",
                "c00002ff",
            ),
            (
                "dst_cidr:198.51.100.64/26",
                "dst",
                "src",
                8,
                "c6336440",
                "c633647f",
            ),
            (
                "dst_cidr:203.0.113.7/32",
                "dst",
                "src",
                8,
                "cb007107",
                "cb007107",
            ),
            (
                "src_cidr:0.0.0.0/0",
                "src",
                "dst",
                8,
                "00000000",
                "ffffffff",
            ),
            (
                "src_cidr:2001:db8:12::/48",
                "src",
                "dst",
                32,
                "20010db8001200000000000000000000",
                "20010db80012ffffffffffffffffffff",
            ),
            (
                "dst_cidr:2001:db8::1/128",
                "dst",
                "src",
                32,
                "20010db8000000000000000000000001",
                "20010db8000000000000000000000001",
            ),
        ] {
            let compiled = translate(
                &plan(&format!(
                    r#"in:flows time:last_1h {query} stats:"count(*) as flows" limit:10"#
                )),
                "serviceradar",
                None,
            )
            .expect(query);
            let sql = &compiled.sql;
            assert!(
                sql.contains(&format!(
                    " AND any_match(h -> (LENGTH(h) = {width} AND h BETWEEN '{first}' AND '{last}'), [f.{endpoint}_ip_hex])"
                )),
                "{query}: {sql}"
            );
            assert!(
                !sql.contains(&format!("[f.{other}_ip_hex]")),
                "{query}: {sql}"
            );
            assert!(
                sql.contains("AS src_ip_hex") && sql.contains("AS dst_ip_hex"),
                "{query}: {sql}"
            );
            assert!(sql.contains(") AS f WHERE f.`time` >= "), "{query}: {sql}");
            // Containment against a literal needs neither the catalog nor the
            // configured local CIDRs.
            assert!(!sql.contains("cnpg_platform"), "{query}: {sql}");
            assert!(!sql.contains("lc.firsts"), "{query}: {sql}");
            // More than one reference to the derived hex trips the analyzer's
            // expression-size limit on the warehouse.
            assert_eq!(
                sql.matches(&format!("f.{endpoint}_ip_hex")).count(),
                1,
                "{query}: {sql}"
            );
            assert!(!sql.contains("<<="), "{query}: {sql}");
            assert!(
                !sql.contains("ocsf_network_activity_hourly"),
                "{query}: {sql}"
            );
        }
    }

    #[test]
    fn negated_cidr_filters_keep_flows_without_a_parseable_address() {
        let compiled = translate(
            &plan(r#"in:flows time:last_1h !src_cidr:192.0.2.0/24 stats:"count(*) as flows""#),
            "serviceradar",
            None,
        )
        .expect("negated src_cidr");
        assert!(
            compiled.sql.contains(
                " AND any_match(h -> h IS NULL OR NOT ((LENGTH(h) = 8 AND h BETWEEN 'c0000200' AND 'c00002ff')), [f.src_ip_hex])"
            ),
            "{}",
            compiled.sql
        );
        assert_eq!(compiled.sql.matches("f.src_ip_hex").count(), 1);
    }

    #[test]
    fn cidr_lists_test_every_range_inside_one_lambda() {
        let ranges = "(LENGTH(h) = 8 AND h BETWEEN 'c0000200' AND 'c00002ff') OR (LENGTH(h) = 32 AND h BETWEEN '20010db8001200000000000000000000' AND '20010db80012ffffffffffffffffffff')";
        for (query, endpoint, test) in [
            (
                "src_cidr:(192.0.2.0/24,2001:db8:12::/48)",
                "src",
                ranges.to_string(),
            ),
            (
                "!dst_cidr:(192.0.2.0/24,2001:db8:12::/48)",
                "dst",
                format!("h IS NULL OR NOT ({ranges})"),
            ),
        ] {
            let compiled = translate(
                &plan(&format!(
                    r#"in:flows time:last_1h {query} stats:"count(*) as flows""#
                )),
                "serviceradar",
                None,
            )
            .expect(query);
            let sql = &compiled.sql;
            assert!(
                sql.contains(&format!(
                    " AND any_match(h -> {test}, [f.{endpoint}_ip_hex])"
                )),
                "{query}: {sql}"
            );
            assert_eq!(
                sql.matches(&format!("f.{endpoint}_ip_hex")).count(),
                1,
                "{query}: {sql}"
            );
        }
    }

    #[test]
    fn a_cidr_list_with_one_malformed_entry_is_rejected() {
        for (list, message) in [
            ("(192.0.2.0/24,198.51.100.0/33)", "CIDR prefix length"),
            ("(192.0.2.5/24,198.51.100.0/24)", "bits set to the right"),
        ] {
            for prefix in ["", "!"] {
                let err = translate(
                    &plan(&format!("in:flows time:last_1h {prefix}src_cidr:{list}")),
                    "serviceradar",
                    None,
                )
                .expect_err(list);
                assert!(matches!(err, ServiceError::InvalidRequest(_)), "{err}");
                assert!(err.to_string().contains(message), "{list}: {err}");
            }
        }
    }

    #[test]
    fn cidr_filters_compose_with_catalog_joins_and_direction() {
        let joined = translate(
            &plan(
                r#"in:flows time:last_1h src_cidr:192.0.2.0/24 stats:"count(*) as flows by exporter_name""#,
            ),
            "serviceradar",
            None,
        )
        .expect("cidr with exporter join");
        assert!(
            joined.sql.contains(
                "normalized) AS f LEFT JOIN cnpg_platform.platform.netflow_exporter_cache AS exp"
            ),
            "{}",
            joined.sql
        );
        assert!(
            joined
                .sql
                .contains("BETWEEN 'c0000200' AND 'c00002ff'), [f.src_ip_hex])"),
            "{}",
            joined.sql
        );

        let directed = translate(
            &plan(
                r#"in:flows time:last_1h dst_cidr:192.0.2.0/24 stats:"count(*) as flows by direction""#,
            ),
            "serviceradar",
            None,
        )
        .expect("cidr with direction");
        assert_eq!(directed.sql.matches("AS src_ip_hex").count(), 1);
        assert!(
            directed
                .sql
                .contains("BETWEEN 'c0000200' AND 'c00002ff'), [f.dst_ip_hex])"),
            "{}",
            directed.sql
        );
        assert!(directed.sql.contains("lc.firsts"), "{}", directed.sql);
    }

    #[test]
    fn cidr_grouping_labels_the_network_of_either_family_with_its_length() {
        let compiled = translate(
            &plan(r#"in:flows time:last_1h stats:"count(*) as flows by src_cidr:24""#),
            "serviceradar",
            None,
        )
        .expect("prefix grouping");
        let sql = &compiled.sql;
        // Both families come from the fixed-width hex the CIDR filters compare against. An
        // IPv4 address keeps three octets; an IPv6 address keeps its first word and the top
        // byte of its second, and every word past the prefix is zero.
        let v4 = "CONCAT(CONV(SUBSTRING(h, 1, 2), 16, 10), '.', CONV(SUBSTRING(h, 3, 2), 16, 10), '.', CONV(SUBSTRING(h, 5, 2), 16, 10), '.', '0', '/24')";
        let v6 = "CONCAT(':', LOWER(CONV(SUBSTRING(h, 1, 4), 16, 16)), ':', LOWER(CONV(bitand(CAST(CONV(SUBSTRING(h, 5, 4), 16, 10) AS BIGINT), 65280), 10, 16)), ':', '0', ':', '0', ':', '0', ':', '0', ':', '0', ':', '0', ':')";
        assert!(
            sql.contains(&format!(
                "array_map(h -> CASE LENGTH(h) WHEN 8 THEN {v4} WHEN 32 THEN {v6} END, [labeled.src_ip_hex]))[1] AS src_cidr_24 FROM (SELECT normalized.*"
            )),
            "{sql}"
        );
        assert!(
            sql.starts_with(
                "SELECT COUNT(*) AS flows, f.src_cidr_24 AS src_cidr_24 FROM (SELECT labeled.*, array_map(s -> CASE WHEN s IS NULL THEN 'Unknown' WHEN SUBSTRING(s, 1, 1) <> ':' THEN s ELSE CONCAT(CASE WHEN s LIKE ':0:0:0:0:0:ffff:%'"
            ),
            "{sql}"
        );
        assert!(
            sql.contains("'|', '::') END, '/24') END, array_map(h -> "),
            "{sql}"
        );
        assert!(sql.contains(" GROUP BY f.src_cidr_24"), "{sql}");
        // The longest run of zero words is tried first, so the first match is the run
        // Postgres compresses.
        let longest = sql
            .find("WHEN LOCATE(':0:0:0:0:0:0:0:0:', s) > 0")
            .expect("8 zeros");
        let shortest = sql.find("WHEN LOCATE(':0:0:', s) > 0").expect("2 zeros");
        assert!(longest < shortest, "{sql}");
        assert!(
            sql.contains(
                "WHEN LOCATE(':0:0:', s) > 0 THEN CONCAT(SUBSTRING(s, 1, LOCATE(':0:0:', s) - 1), '|', SUBSTRING(s, LOCATE(':0:0:', s) + 5)) ELSE s END, '^:|:$', '')"
            ),
            "{sql}"
        );
    }

    #[test]
    fn a_cidr_prefix_masks_mid_field_and_never_widens_ipv4_past_32_bits() {
        let compiled = translate(
            &plan(
                r#"in:flows time:last_1h stats:"sum(bytes_total) as bytes by src_cidr:20, dst_cidr:48" sort:bytes:desc"#,
            ),
            "serviceradar",
            None,
        )
        .expect("two prefixes");
        let sql = &compiled.sql;
        // /20 cuts the third octet: its top four bits survive.
        assert!(
            sql.contains(
                "CONV(bitand(CAST(CONV(SUBSTRING(h, 5, 2), 16, 10) AS BIGINT), 240), 10, 10), '.', '0', '/20')"
            ),
            "{sql}"
        );
        // /48 is three whole IPv6 words; an IPv4 destination keeps all 32 bits.
        assert!(
            sql.contains(
                "CONCAT(CONV(SUBSTRING(h, 1, 2), 16, 10), '.', CONV(SUBSTRING(h, 3, 2), 16, 10), '.', CONV(SUBSTRING(h, 5, 2), 16, 10), '.', CONV(SUBSTRING(h, 7, 2), 16, 10), '/32')"
            ),
            "{sql}"
        );
        assert!(
            sql.contains(
                "LOWER(CONV(SUBSTRING(h, 9, 4), 16, 16)), ':', '0', ':', '0', ':', '0', ':', '0', ':', '0', ':')"
            ),
            "{sql}"
        );
        assert!(sql.contains("'/48') END, array_map(h -> "), "{sql}");
        assert!(
            sql.contains("[labeled.dst_ip_hex]))[1] AS dst_cidr_48"),
            "{sql}"
        );
        assert!(
            sql.contains(" GROUP BY f.src_cidr_20, f.dst_cidr_48"),
            "{sql}"
        );
    }

    #[test]
    fn cidr_grouping_and_a_cidr_filter_share_one_hex_source() {
        let compiled = translate(
            &plan(
                r#"in:flows time:last_1h src_cidr:192.0.2.0/24 stats:"sum(bytes_total) as bytes by src_cidr:24, dst_endpoint_port" sort:bytes:desc limit:5 other:true"#,
            ),
            "serviceradar",
            None,
        )
        .expect("filtered grouping");
        let sql = &compiled.sql;
        assert_eq!(sql.matches("AS src_ip_hex").count(), 1, "{sql}");
        assert!(
            sql.contains("BETWEEN 'c0000200' AND 'c00002ff'), [f.src_ip_hex])"),
            "{sql}"
        );
        // The `other:true` tie-break orders by the label, as CNPG's does.
        assert!(
            sql.contains("ORDER BY bytes DESC, src_cidr_24 ASC, dst_endpoint_port ASC"),
            "{sql}"
        );
    }

    #[test]
    fn cidr_grouping_prefix_lengths_are_validated() {
        for (group, message) in [
            (
                "src_cidr:129",
                "CIDR prefix length must be <= 128 (got 129)",
            ),
            (
                "dst_cidr:abc",
                "invalid CIDR prefix length in group-by: 'dst_cidr:abc'",
            ),
        ] {
            let err = translate(
                &plan(&format!(
                    r#"in:flows time:last_1h stats:"count(*) as flows by {group}""#
                )),
                "serviceradar",
                None,
            )
            .expect_err(group);
            assert!(
                matches!(err, ServiceError::InvalidRequest(_)),
                "{group}: {err}"
            );
            assert!(err.to_string().contains(message), "{group}: {err}");
        }
    }

    #[test]
    fn malformed_cidr_filters_are_rejected() {
        for (value, message) in [
            ("192.0.2.0", "CIDR must be like"),
            ("192.0.2.0/33", "CIDR prefix length must be <= 32"),
            ("2001:db8::/129", "CIDR prefix length must be <= 128"),
            ("192.0.2.999/24", "valid IPv4/IPv6 address"),
            ("192.0.2.0/abc", "valid prefix length"),
            ("192.0.2.5/24", "bits set to the right of the prefix"),
            ("2001:db8::1/32", "bits set to the right of the prefix"),
        ] {
            for field in ["src_cidr", "dst_cidr"] {
                let err = translate(
                    &plan(&format!("in:flows time:last_1h {field}:{value}")),
                    "serviceradar",
                    None,
                )
                .expect_err(value);
                assert!(
                    matches!(err, ServiceError::InvalidRequest(_)),
                    "{field}:{value}: {err}"
                );
                assert!(err.to_string().contains(message), "{field}:{value}: {err}");
            }
        }
    }

    #[test]
    fn cidr_filters_support_only_equality() {
        for (field, query) in [
            ("src_cidr", "src_cidr:>192.0.2.0/24"),
            ("dst_cidr", "dst_cidr:>=2001:db8::/32"),
            ("src_cidr", "src_cidr:<192.0.2.0/24"),
        ] {
            let err = translate(
                &plan(&format!("in:flows time:last_1h {query}")),
                "serviceradar",
                None,
            )
            .expect_err(query);
            assert!(
                matches!(err, ServiceError::InvalidRequest(_)),
                "{query}: {err}"
            );
            assert!(
                err.to_string().contains(&format!(
                    "{field} filter only supports equality or list matching"
                )),
                "{query}: {err}"
            );
        }
    }

    fn refused(query: &str) -> String {
        match translate(&plan(query), "serviceradar", None) {
            Ok(compiled) => panic!("expected a refusal, compiled: {}", compiled.sql),
            Err(err) => {
                assert!(
                    matches!(err, ServiceError::InvalidRequest(_)),
                    "expected InvalidRequest, got {err:?}"
                );
                err.to_string()
            }
        }
    }

    #[test]
    fn the_log_severity_rollup_counts_raw_rows_under_the_payload_keys() {
        let compiled = translate(
            &plan("in:logs time:[2026-09-19T10:00:00Z,2026-09-19T16:00:00Z] rollup_stats:severity"),
            "serviceradar",
            None,
        )
        .expect("severity rollup");
        let sql = &compiled.sql;

        // The card extractor reads these six keys off the first result row.
        for alias in ["total", "fatal", "error", "warning", "info", "debug"] {
            assert!(sql.contains(&format!("AS `{alias}`")), "{alias}: {sql}");
        }
        assert!(sql.starts_with("SELECT COUNT(*) AS `total`"), "{sql}");
        assert!(!sql.contains("SELECT *"), "{sql}");
        assert!(sql.contains("FROM serviceradar.logs"), "{sql}");
        assert!(
            sql.contains(
                "`timestamp` >= '2026-09-19T10:00:00Z' AND `timestamp` < '2026-09-19T16:00:00Z'"
            ),
            "{sql}"
        );
        // Text decides before the number does, and critical is an error.
        let text_arm = sql
            .find("IN ('error', 'err', 'critical'")
            .expect("error texts");
        let number_arm = sql
            .find("severity_number BETWEEN 21 AND 24")
            .expect("fatal numbers");
        assert!(text_arm < number_arm, "{sql}");
        assert!(sql.contains("IN ('fatal', 'emergency', 'alert',"), "{sql}");
        assert!(
            sql.contains("severity_number BETWEEN 1 AND 8 THEN 'debug'"),
            "{sql}"
        );
        refute_postgres(sql);
        assert!(!sql.contains("jsonb_build_object"), "{sql}");
        assert!(!sql.contains("logs_severity_stats_5m"), "{sql}");
    }

    #[test]
    fn the_log_severity_rollup_accepts_only_the_service_name_filter() {
        let compiled = translate(
            &plan("in:logs time:last_1h rollup_stats:severity service_name:(alpha,beta)"),
            "serviceradar",
            None,
        )
        .expect("service filter");
        assert!(
            compiled.sql.contains("service_name IN ('alpha', 'beta')"),
            "{}",
            compiled.sql
        );

        let message = refused("in:logs time:last_1h rollup_stats:severity source:host01");
        assert!(
            message.contains("rollup_stats:severity only supports service_name"),
            "{message}"
        );
    }

    #[test]
    fn the_anomaly_findings_rollup_counts_raw_rows_under_the_payload_keys() {
        let compiled = translate(
            &plan(
                "in:events time:[2026-09-19T10:00:00Z,2026-09-19T16:00:00Z] rollup_stats:anomaly_findings limit:1",
            ),
            "serviceradar",
            None,
        )
        .expect("anomaly rollup");
        let sql = &compiled.sql;

        for alias in ["total", "anomalies", "at_risk", "critical", "high"] {
            assert!(sql.contains(&format!("AS `{alias}`")), "{alias}: {sql}");
        }
        assert!(!sql.contains("SELECT *"), "{sql}");
        assert!(sql.contains("FROM serviceradar.events"), "{sql}");
        assert!(
            sql.contains("`time` >= '2026-09-19T10:00:00Z' AND `time` < '2026-09-19T16:00:00Z'"),
            "{sql}"
        );
        assert!(
            sql.contains("class_uid = 2004 AND category_uid = 2"),
            "{sql}"
        );
        assert!(
            sql.contains(
                "get_json_string(metadata, '$.\"service_radar\".\"source_type\"') = 'anomaly_detection'"
            ),
            "{sql}"
        );
        assert!(
            sql.contains(
                "get_json_string(unmapped, '$.\"capacity_forecast\".\"status\"') IN ('projected', 'at_risk', 'exhaustion_projected')"
            ),
            "{sql}"
        );
        assert!(sql.contains("COALESCE(severity_id, 0) >= 5"), "{sql}");
        assert!(sql.contains("COALESCE(severity_id, 0) = 4"), "{sql}");
        assert!(sql.ends_with("WHERE is_anomaly OR is_at_risk"), "{sql}");
        refute_postgres(sql);
        assert!(!sql.contains("#>>"), "{sql}");
        assert!(!sql.contains("FILTER (WHERE"), "{sql}");

        let message = refused("in:events time:last_1h rollup_stats:anomaly_findings severity:High");
        assert!(message.contains("does not support filters"), "{message}");
    }

    #[test]
    fn a_rollup_this_dialect_does_not_implement_is_refused_by_name() {
        for (query, feature) in [
            (
                "in:flows time:last_1h rollup_stats:summary",
                "rollup_stats:summary",
            ),
            (
                "in:logs time:last_1h rollup_stats:summary",
                "rollup_stats:summary",
            ),
            (
                "in:events time:last_1h rollup_stats:severity",
                "rollup_stats:severity",
            ),
            // The scoped event entities share the table but not the rollup.
            (
                "in:security_findings time:last_1h rollup_stats:anomaly_findings",
                "rollup_stats:anomaly_findings",
            ),
            (
                "in:timeseries_metrics time:last_1h rollup_stats:availability",
                "rollup_stats:availability",
            ),
        ] {
            let message = refused(query);
            assert!(message.contains(feature), "{query}: {message}");
        }
    }

    #[test]
    fn a_rollup_combined_with_stats_is_refused() {
        let message = refused("in:logs time:last_1h rollup_stats:severity stats:count() as total");
        assert!(message.contains("rollup_stats:severity"), "{message}");
        assert!(message.contains("stats:"), "{message}");
    }

    #[test]
    fn a_flow_top_n_keeps_its_other_tail() {
        let query = "in:flows time:[1999-06-15T00:00:00Z,1999-06-16T00:00:00Z] stats:\"sum(bytes_total) as total_bytes by src_endpoint_ip\" sort:total_bytes:desc limit:3";
        let plain = translate(&plan(query), "serviceradar", None)
            .expect("plain")
            .sql;
        let grouped = plain
            .strip_suffix(" ORDER BY total_bytes DESC LIMIT 3 OFFSET 0")
            .expect(&plain);
        // The sampling-rate weighting is the grouped query's, untouched.
        assert!(grouped.contains("sampling_rate"), "{grouped}");

        let sql = translate(&plan(&format!("{query} other:true")), "serviceradar", None)
            .expect("other")
            .sql;
        assert_eq!(
            sql,
            format!(
                "WITH grouped AS ({grouped}), ranked AS (SELECT grouped.*, ROW_NUMBER() OVER (ORDER BY total_bytes DESC, src_endpoint_ip ASC) AS rn FROM grouped) SELECT total_bytes, src_endpoint_ip, `__other__` FROM (SELECT rn AS sort_rn, total_bytes, src_endpoint_ip, FALSE AS `__other__` FROM ranked WHERE rn <= 3 UNION ALL SELECT 4 AS sort_rn, COALESCE(SUM(total_bytes), 0) AS total_bytes, NULL AS src_endpoint_ip, TRUE AS `__other__` FROM ranked WHERE rn > 3 HAVING COUNT(*) > 0) final ORDER BY sort_rn"
            )
        );
    }

    #[test]
    fn the_sankey_shape_ranks_and_folds_every_dimension() {
        let sql = translate(
            &plan("in:flows time:last_1h stats:\"sum(bytes_total) as total_bytes by src_endpoint_ip, dst_endpoint_port, dst_endpoint_ip\" sort:total_bytes:desc limit:40 other:true"),
            "serviceradar",
            None,
        )
        .expect("sankey")
        .sql;
        assert!(
            sql.contains("ROW_NUMBER() OVER (ORDER BY total_bytes DESC, src_endpoint_ip ASC, dst_endpoint_port ASC, dst_endpoint_ip ASC) AS rn"),
            "{sql}"
        );
        assert!(sql.contains("FROM ranked WHERE rn <= 40 UNION ALL SELECT 41 AS sort_rn, COALESCE(SUM(total_bytes), 0) AS total_bytes, NULL AS src_endpoint_ip, NULL AS dst_endpoint_port, NULL AS dst_endpoint_ip, TRUE AS `__other__` FROM ranked WHERE rn > 40 HAVING COUNT(*) > 0"), "{sql}");
    }

    #[test]
    fn a_metric_top_n_keeps_its_other_tail() {
        let sql = translate(
            &plan("in:timeseries_metrics time:last_1h stats:\"count(*) as samples by device_id\" sort:samples:desc limit:5 other:true"),
            "serviceradar",
            None,
        )
        .expect("metrics")
        .sql;
        assert!(
            sql.contains("ROW_NUMBER() OVER (ORDER BY samples DESC, device_id ASC) AS rn"),
            "{sql}"
        );
        assert!(sql.contains("SELECT 6 AS sort_rn, COALESCE(SUM(samples), 0) AS samples, NULL AS device_id, TRUE AS `__other__`"), "{sql}");
    }

    #[test]
    fn an_other_tail_is_refused_where_nothing_can_be_folded_into_it() {
        // An average of averages is not the average of the tail.
        let message = refused(
            "in:flows time:last_1h stats:\"avg(bytes_total) as mean_bytes by src_endpoint_ip\" sort:mean_bytes:desc limit:10 other:true",
        );
        assert!(
            message.contains("only sum(...) and count(...)"),
            "{message}"
        );

        // The plan builder refuses it for logs; the dialect does too.
        let mut logs = plan(
            "in:logs time:last_1h stats:\"count(*) as total by service_name\" sort:total:desc limit:10",
        );
        logs.other = true;
        let err = translate(&logs, "serviceradar", None).expect_err("logs");
        assert!(matches!(err, ServiceError::InvalidRequest(_)), "{err:?}");
        assert!(err.to_string().contains("other:true"), "{err}");
    }

    #[test]
    fn log_severity_filters_ignore_case_like_cnpg() {
        for field in ["severity", "level", "severity_text"] {
            let compiled = translate(
                &plan(&format!("in:logs time:last_1h {field}:ERROR")),
                "serviceradar",
                None,
            )
            .expect(field);
            assert!(
                compiled.sql.contains("LOWER(severity_text) = 'error'"),
                "{field}: {}",
                compiled.sql
            );
        }

        let list = translate(
            &plan("in:logs time:last_1h severity:(Fatal,ERROR)"),
            "serviceradar",
            None,
        )
        .expect("list");
        assert!(
            list.sql
                .contains("LOWER(severity_text) IN ('fatal', 'error')"),
            "{}",
            list.sql
        );

        let negated = translate(
            &plan("in:logs time:last_1h !level:Debug"),
            "serviceradar",
            None,
        )
        .expect("negated");
        assert!(
            negated.sql.contains("LOWER(severity_text) != 'debug'"),
            "{}",
            negated.sql
        );
    }

    #[test]
    fn severity_match_any_joins_text_and_number_the_way_the_cards_bucket_them() {
        let compiled = translate(
            &plan(
                "in:logs time:last_1h severity:(ERROR,err) severity_number:(17,18,19,20) severity_match:any",
            ),
            "serviceradar",
            None,
        )
        .expect("severity any");
        let sql = &compiled.sql;

        assert!(
            sql.contains(
                "(LOWER(severity_text) IN ('error', 'err') OR ((severity_text IS NULL OR LOWER(severity_text) NOT IN ('fatal', 'critical',"
            ),
            "{sql}"
        );
        assert!(
            sql.contains("AND severity_number IN (17, 18, 19, 20)))"),
            "{sql}"
        );
        // The marker and the two lists become one predicate, not three ANDed.
        assert!(!sql.contains("severity_match"), "{sql}");
        assert!(!sql.contains("AND severity_number IN ('17'"), "{sql}");
        assert_eq!(sql.matches("LOWER(severity_text) IN (").count(), 1, "{sql}");

        let message = refused("in:logs time:last_1h severity:(ERROR) severity_match:any");
        assert!(
            message.contains("severity_match:any requires severity and severity_number"),
            "{message}"
        );
        let message =
            refused("in:logs time:last_1h severity:ERROR severity_number:17 severity_match:any");
        assert!(message.contains("requires IN-list filters"), "{message}");
        let message = refused(
            "in:logs time:last_1h severity:(ERROR) severity_number:(high) severity_match:any",
        );
        assert!(message.contains("must be integers"), "{message}");
    }

    #[test]
    fn a_log_device_filter_resolves_the_uid_through_the_inventory_catalog() {
        let compiled = translate(
            &plan("in:logs time:last_1h device_id:\"sr:device-0001\""),
            "serviceradar",
            None,
        )
        .expect("device_id");
        let sql = &compiled.sql;

        assert!(
            sql.contains(
                "source_ip IN (SELECT d.ip FROM cnpg_platform.platform.ocsf_devices d WHERE (d.uid = 'sr:device-0001' OR d.uid_alt = 'sr:device-0001') AND d.ip IS NOT NULL)"
            ),
            "{sql}"
        );
        let host_name = "get_json_string(resource_attributes, '$.\"host.name\"')";
        assert!(sql.contains("source IN (SELECT d.hostname FROM"), "{sql}");
        assert!(
            sql.contains("service_name IN (SELECT d.hostname FROM"),
            "{sql}"
        );
        assert!(
            sql.contains(&format!("{host_name} IN (SELECT d.hostname FROM")),
            "{sql}"
        );
        assert!(sql.contains("source IN (SELECT d.name FROM"), "{sql}");
        assert!(!sql.contains("service_name IN (SELECT d.name FROM"), "{sql}");
        assert!(
            !sql.contains(&format!("{host_name} IN (SELECT d.name FROM")),
            "{sql}"
        );
        for column in ["source_ip", "source"] {
            assert!(
                sql.contains(&format!(
                    "{column} IN (SELECT di.identifier_value FROM cnpg_platform.platform.device_identifiers di WHERE di.device_id = 'sr:device-0001' AND di.identifier_type IN ('ip', 'hostname') AND di.identifier_value IS NOT NULL)"
                )),
                "{column}: {sql}"
            );
        }
        for column in ["service_name", host_name] {
            assert!(
                sql.contains(&format!(
                    "{column} IN (SELECT di.identifier_value FROM cnpg_platform.platform.device_identifiers di WHERE di.device_id = 'sr:device-0001' AND di.identifier_type = 'hostname' AND di.identifier_value IS NOT NULL)"
                )),
                "{column}: {sql}"
            );
            assert!(
                !sql.contains(&format!(
                    "{column} IN (SELECT di.identifier_value FROM cnpg_platform.platform.device_identifiers di WHERE di.device_id = 'sr:device-0001' AND di.identifier_type IN ('ip', 'hostname')"
                )),
                "{column}: {sql}"
            );
        }
        assert!(
            sql.contains(
                "source_ip IN (SELECT ia.ip FROM cnpg_platform.platform.device_interface_addresses_catalog ia WHERE ia.device_id = 'sr:device-0001')"
            ),
            "{sql}"
        );
        assert!(
            sql.contains(
                "source_ip IN (SELECT di_if.device_ip FROM cnpg_platform.platform.discovered_interfaces di_if WHERE di_if.device_id = 'sr:device-0001' AND di_if.device_ip IS NOT NULL)"
            ),
            "{sql}"
        );
        // The alias table is the flow scope's lookup, not one CNPG makes here.
        assert!(!sql.contains("device_alias_states"), "{sql}");
        // Correlated lookups are what timed out on CNPG, and StarRocks refuses
        // the non-equality kind outright.
        assert!(!sql.contains("EXISTS"), "{sql}");

        let negated = translate(
            &plan("in:logs time:last_1h !device_id:\"sr:device-0001\""),
            "serviceradar",
            None,
        )
        .expect("negated");
        assert!(
            negated.sql.contains("AND NOT COALESCE(((source_ip IN ("),
            "{}",
            negated.sql
        );
        assert!(negated.sql.contains(")), FALSE)"), "{}", negated.sql);
    }

    // CNPG finds these identities in the attribute text (query/logs/metadata.rs);
    // a camera relay or device page that links to its logs filters on them.
    #[test]
    fn log_identity_filters_search_the_attribute_text_like_cnpg() {
        for (field, key) in [
            ("gateway_id", r"serviceradar.gateway\\_id"),
            ("agent_id", r"serviceradar.agent\\_id"),
            ("source_device_uid", r"device\\_uid"),
        ] {
            let sql = translate(
                &plan(&format!("in:logs time:last_1h {field}:Host_01")),
                "serviceradar",
                None,
            )
            .expect(field)
            .sql;
            for column in ["resource_attributes", "attributes"] {
                for pattern in [
                    format!(r#"%"{key}"%"host\\_01"%"#),
                    format!(r"%{key}=host\\_01%"),
                ] {
                    let clause = format!("LOWER(COALESCE({column}, '')) LIKE '{pattern}'");
                    assert!(sql.contains(&clause), "{field} {clause}: {sql}");
                }
            }
        }

        let negated = translate(
            &plan("in:logs time:last_1h !gateway_id:alpha"),
            "serviceradar",
            None,
        )
        .expect("negated")
        .sql;
        assert!(
            negated.contains("AND NOT ((LOWER(COALESCE(resource_attributes, '')) LIKE"),
            "{negated}"
        );
    }

    #[test]
    fn log_stats_resolve_group_spellings_and_rank_groups_like_cnpg() {
        let sql = translate(
            &plan("in:logs time:last_1h service:alpha stats:\"count(*) as total by severity,service\" sort:total:desc limit:10"),
            "serviceradar",
            None,
        )
        .expect("grouped stats")
        .sql;
        assert!(sql.contains("AND service_name = 'alpha'"), "{sql}");
        assert!(
            sql.contains("GROUP BY severity_text, service_name"),
            "{sql}"
        );
        assert!(
            sql.contains("ORDER BY total DESC NULLS FIRST, severity_text ASC NULLS LAST, service_name ASC NULLS LAST"),
            "{sql}"
        );

        for (group, sort, expected) in [
            (
                "service",
                "sort:service:asc",
                "ORDER BY service_name ASC NULLS LAST",
            ),
            (
                "TIME:1h",
                "sort:bucket:asc",
                "ORDER BY bucket ASC NULLS LAST",
            ),
        ] {
            let query =
                format!("in:logs time:last_1h stats:\"count(*) as total by {group}\" {sort}");
            let sql = translate(&plan(&query), "serviceradar", None)
                .expect(&query)
                .sql;
            assert!(sql.contains(expected), "{query}: {sql}");
        }
    }

    #[test]
    fn event_log_level_is_a_plain_column_filter() {
        let compiled = translate(
            &plan("in:events log_level:(ERROR,error) time:last_1h sort:time:desc limit:100"),
            "serviceradar",
            None,
        )
        .expect("log_level");
        assert!(
            compiled.sql.contains("log_level IN ('ERROR', 'error')"),
            "{}",
            compiled.sql
        );
    }

    #[test]
    fn event_type_queries_materialized_column_directly() {
        let exact = translate(
            &plan("in:events event_type:anomaly time:last_1h"),
            "serviceradar",
            None,
        )
        .expect("event_type exact");
        assert!(
            exact.sql.contains("AND event_type = 'anomaly'"),
            "{}",
            exact.sql
        );
        assert!(!exact.sql.contains("get_json_string("), "{}", exact.sql);

        let compiled = translate(
            &plan("in:events event_type:(anomaly,anomaly_detection) time:last_1h"),
            "serviceradar",
            None,
        )
        .expect("event_type list");
        let sql = &compiled.sql;

        assert!(
            sql.contains("AND event_type IN ('anomaly', 'anomaly_detection')"),
            "{sql}"
        );
        assert!(!sql.contains("get_json_string("), "{sql}");
        assert!(!sql.contains("->>"), "{sql}");

        let negated = translate(
            &plan("in:events !event_type:anomaly time:last_1h"),
            "serviceradar",
            None,
        )
        .expect("negated");
        assert!(
            negated
                .sql
                .contains("AND (event_type IS NULL OR event_type != 'anomaly')"),
            "{}",
            negated.sql
        );

        let negated_list = translate(
            &plan("in:events !event_type:(anomaly,anomaly_detection) time:last_1h"),
            "serviceradar",
            None,
        )
        .expect("negated list");
        assert!(
            negated_list.sql.contains(
                "AND (event_type IS NULL OR event_type NOT IN ('anomaly', 'anomaly_detection'))"
            ),
            "{}",
            negated_list.sql
        );

        let message = refused("in:events event_type:>anomaly time:last_1h");
        assert!(
            message.contains("unsupported operator for text filter"),
            "{message}"
        );
    }

    #[test]
    fn event_finding_uid_reads_the_finding_identity_paths() {
        let compiled = translate(
            &plan(
                "in:events source_type:capacity_forecasting finding_uid:finding-0001 time:last_1h",
            ),
            "serviceradar",
            None,
        )
        .expect("finding_uid");
        let sql = &compiled.sql;

        for path in [
            "'$.\"finding_info\".\"uid\"'",
            "'$.\"security_signal\".\"finding_uid\"'",
            "'$.\"uid\"'",
            "'$.\"event_id\"'",
        ] {
            assert!(
                sql.contains(&format!(
                    "get_json_string(metadata, {path}) = 'finding-0001'"
                )),
                "{path}: {sql}"
            );
        }
        // source_type filters on the flattened scalar columns without scanning
        // the 1 MiB JSON document columns.
        assert!(
            sql.contains("(log_provider = 'capacity_forecasting' OR log_name = 'capacity_forecasting' OR source_type = 'capacity_forecasting' OR source = 'capacity_forecasting')"),
            "{sql}"
        );
        assert!(
            !sql.contains("get_json_string(metadata, '$.\"service_radar\".\"source_type\"')"),
            "{sql}"
        );
    }

    #[test]
    fn negated_event_source_filter_coalesces_nullable_columns() {
        let compiled = translate(
            &plan("in:security_findings !source:trivy time:last_7d sort:time:desc limit:10"),
            "serviceradar",
            None,
        )
        .expect("negated source filter");
        let sql = &compiled.sql;

        assert!(
            sql.contains("NOT ((COALESCE(log_provider = 'trivy', FALSE) OR COALESCE(log_name = 'trivy', FALSE) OR COALESCE(source_type = 'trivy', FALSE) OR COALESCE(source = 'trivy', FALSE)))"),
            "{sql}"
        );
    }

    #[test]
    fn an_event_device_filter_matches_canonical_and_alias_keys_without_catalog_or_like() {
        for field in ["device_id", "device_uid", "uid", "source_device_uid"] {
            let compiled = translate(
                &plan(&format!(
                    "in:events {field}:sr:device-0001 sort:time:desc limit:50"
                )),
                "serviceradar",
                None,
            )
            .expect("scalar device filter");
            assert!(
                compiled.sql.contains(
                    "((get_json_string(metadata, '$.\"service_radar\".\"device_uid\"') = 'sr:device-0001' OR get_json_string(device, '$.\"uid\"') = 'sr:device-0001') OR (COALESCE(LOWER(src_endpoint_ip) = 'sr:device-0001' OR LOWER(get_json_string(metadata, '$.\"device_uid\"')) = 'sr:device-0001'"
                ),
                "{}",
                compiled.sql
            );
            assert!(
                compiled.sql.contains(
                    "OR LOWER(get_json_string(device, '$.\"hostname\"')) = 'sr:device-0001' OR LOWER(get_json_string(device, '$.\"ip\"')) = 'sr:device-0001' OR ((NULLIF(TRIM(get_json_string(device, '$.\"uid\"')), '') IS NULL"
                ),
                "{}",
                compiled.sql
            );
            assert!(
                compiled.sql.contains(
                    "AND (LOWER(get_json_string(metadata, '$.\"service_radar\".\"agent_id\"')) = 'sr:device-0001' OR LOWER(get_json_string(metadata, '$.\"agent_id\"')) = 'sr:device-0001' OR LOWER(get_json_string(unmapped, '$.\"agent_id\"')) = 'sr:device-0001')), FALSE)))"
                ),
                "{}",
                compiled.sql
            );
            assert!(!compiled.sql.contains("cnpg_platform"), "{}", compiled.sql);
            assert!(
                !compiled.sql.contains("device_inventory_aliases_catalog"),
                "{}",
                compiled.sql
            );
            assert!(!compiled.sql.contains("unnest"), "{}", compiled.sql);
            assert!(!compiled.sql.contains("LIKE"), "{}", compiled.sql);
        }
    }

    #[test]
    fn an_event_device_filter_accepts_pre_resolved_identifier_lists() {
        for (entity, scope) in [
            ("events", ""),
            ("security_findings", "AND (category_uid = 2) "),
        ] {
            let compiled = translate(
                &plan(&format!(
                    "in:{entity} device_uid:[\"sr:device-0001\",\"host01.example.com\",\"192.0.2.10\"] time:[1999-06-15T00:00:00Z,1999-06-16T00:00:00Z] sort:time:desc limit:50"
                )),
                "serviceradar",
                None,
            )
            .expect(entity);
            let sql = &compiled.sql;
            assert!(
                sql.contains(
                    "WHERE `time` >= '1999-06-15T00:00:00Z' AND `time` < '1999-06-16T00:00:00Z' "
                ),
                "{entity}: {sql}"
            );
            assert!(sql.contains(scope), "{entity}: {sql}");
            assert!(
                sql.contains(
                    "((get_json_string(metadata, '$.\"service_radar\".\"device_uid\"') IN ('sr:device-0001', 'host01.example.com', '192.0.2.10') OR get_json_string(device, '$.\"uid\"') IN ('sr:device-0001', 'host01.example.com', '192.0.2.10')) OR (COALESCE(LOWER(src_endpoint_ip) IN ('sr:device-0001', 'host01.example.com', '192.0.2.10') OR LOWER(get_json_string(metadata, '$.\"device_uid\"')) IN ('sr:device-0001', 'host01.example.com', '192.0.2.10')"
                ),
                "{entity}: {sql}"
            );
            assert!(
                sql.contains(
                    "OR LOWER(get_json_string(device, '$.\"ip\"')) IN ('sr:device-0001', 'host01.example.com', '192.0.2.10') OR ((NULLIF(TRIM(get_json_string(device, '$.\"uid\"')), '') IS NULL"
                ),
                "{entity}: {sql}"
            );
            assert!(
                sql.contains(
                    "AND (LOWER(get_json_string(metadata, '$.\"service_radar\".\"agent_id\"')) IN ('sr:device-0001', 'host01.example.com', '192.0.2.10') OR LOWER(get_json_string(metadata, '$.\"agent_id\"')) IN ('sr:device-0001', 'host01.example.com', '192.0.2.10') OR LOWER(get_json_string(unmapped, '$.\"agent_id\"')) IN ('sr:device-0001', 'host01.example.com', '192.0.2.10'))), FALSE))) ORDER BY time DESC LIMIT 50 OFFSET 0"
                ),
                "{entity}: {sql}"
            );
            assert!(!sql.contains("cnpg_platform"), "{entity}: {sql}");
            assert!(
                !sql.contains("device_inventory_aliases_catalog"),
                "{entity}: {sql}"
            );
            assert!(!sql.contains("unnest"), "{entity}: {sql}");
            assert!(!sql.contains("LIKE"), "{entity}: {sql}");
        }
    }

    #[test]
    fn webhook_fields_match_normalized_event_attributes() {
        for field in [
            "repository",
            "endpoint_id",
            "outcome",
            "environment",
            "workflow_id",
            "head_branch",
        ] {
            let compiled = translate(
                &plan(&format!("in:events {field}:example time:last_1h")),
                "serviceradar",
                None,
            )
            .unwrap();
            assert!(
                compiled.sql.contains(&format!(
                    "get_json_string(unmapped, '$.\"log_attributes\".\"{field}\"') = 'example'"
                )),
                "{}",
                compiled.sql
            );
        }
    }

    #[test]
    fn event_episode_uid_uses_only_the_service_radar_path() {
        let compiled = translate(
            &plan("in:events episode_uid:example-episode time:last_1h"),
            "serviceradar",
            None,
        )
        .unwrap();
        assert!(compiled.sql.contains("get_json_string(metadata, '$.\"service_radar\".\"episode_uid\"') = 'example-episode'"), "{}", compiled.sql);
    }

    #[test]
    fn event_source_event_id_matches_both_fired_event_source_paths() {
        let compiled = translate(
            &plan("in:events source_event_id:example-source time:last_1h"),
            "serviceradar",
            None,
        )
        .unwrap();
        for path in [
            "get_json_string(unmapped, '$.\"source_event_id\"') = 'example-source'",
            "get_json_string(metadata, '$.\"serviceradar\".\"diagnostics\".\"source\".\"source_event_id\"') = 'example-source'",
        ] {
            assert!(compiled.sql.contains(path), "{}", compiled.sql);
        }
    }

    #[test]
    fn negated_event_trigger_lookups_keep_events_without_the_key() {
        for field in ["episode_uid", "source_event_id"] {
            let compiled = translate(
                &plan(&format!("in:events !{field}:example-source time:last_1h")),
                "serviceradar",
                None,
            )
            .unwrap();
            assert!(
                compiled.sql.contains("NOT COALESCE(((get_json_string("),
                "{}",
                compiled.sql
            );
            assert!(compiled.sql.contains(")), FALSE)"), "{}", compiled.sql);
        }
    }

    #[test]
    fn negated_existing_event_exact_filters_keep_their_semantics() {
        for field in ["agent_id", "finding_uid", "device_uid_exact"] {
            let compiled = translate(
                &plan(&format!("in:events !{field}:example-agent time:last_1h")),
                "serviceradar",
                None,
            )
            .unwrap();
            assert!(
                compiled.sql.contains("NOT ((get_json_string("),
                "{}",
                compiled.sql
            );
            assert!(!compiled.sql.contains("NOT COALESCE"), "{}", compiled.sql);
        }
    }

    #[test]
    fn event_trigger_lookups_support_lists_and_counts_and_reject_range_operators() {
        let first = "00000000-0000-4000-8000-000000000001";
        let second = "00000000-0000-4000-8000-000000000002";

        for field in ["episode_uid", "source_event_id"] {
            let err = translate(
                &plan(&format!("in:events {field}:>example time:last_1h")),
                "serviceradar",
                None,
            )
            .unwrap_err();
            assert!(
                err.to_string()
                    .contains("only supports equality and IN/NOT IN comparisons"),
                "{err}"
            );

            let literal_pct = translate(
                &plan(&format!("in:events {field}:%example% time:last_1h")),
                "serviceradar",
                None,
            )
            .unwrap();
            assert!(
                literal_pct.sql.contains("= '%example%'"),
                "{}",
                literal_pct.sql
            );
            assert!(!literal_pct.sql.contains("LIKE"), "{}", literal_pct.sql);

            for suffix in ["", " stats:count() as total"] {
                let in_compiled = translate(
                    &plan(&format!(
                        "in:events {field}:({first},{second}) time:last_1h{suffix}"
                    )),
                    "serviceradar",
                    None,
                )
                .unwrap();
                assert!(in_compiled.sql.contains(first), "{}", in_compiled.sql);
                assert!(in_compiled.sql.contains(second), "{}", in_compiled.sql);

                let not_in_compiled = translate(
                    &plan(&format!(
                        "in:events !{field}:({first},{second}) time:last_1h{suffix}"
                    )),
                    "serviceradar",
                    None,
                )
                .unwrap();
                assert!(
                    not_in_compiled
                        .sql
                        .contains("NOT COALESCE(((get_json_string("),
                    "{}",
                    not_in_compiled.sql
                );
                assert!(
                    not_in_compiled.sql.contains(")), FALSE)"),
                    "{}",
                    not_in_compiled.sql
                );
                assert!(
                    not_in_compiled.sql.contains(first),
                    "{}",
                    not_in_compiled.sql
                );
                assert!(
                    not_in_compiled.sql.contains(second),
                    "{}",
                    not_in_compiled.sql
                );
            }
        }
    }

    #[test]
    fn an_event_device_filter_matches_alias_keys_case_insensitively_and_canonical_uids_exactly() {
        let compiled = translate(
            &plan("in:events device_uid:\"Host01.example.com\" time:last_1h"),
            "serviceradar",
            None,
        )
        .expect("mixed-case alias");
        let sql = &compiled.sql;
        assert!(
            sql.contains("get_json_string(device, '$.\"uid\"') = 'Host01.example.com'"),
            "{sql}"
        );
        assert!(
            sql.contains("LOWER(src_endpoint_ip) = 'host01.example.com'"),
            "{sql}"
        );
        assert!(
            sql.contains("LOWER(get_json_string(device, '$.\"hostname\"')) = 'host01.example.com'"),
            "{sql}"
        );
    }

    #[test]
    fn an_event_device_filter_guards_observer_agent_paths_on_absent_subject_identity() {
        let subject_guard = EVENT_EXPLICIT_SUBJECT_PATHS
            .iter()
            .map(|(doc, path)| {
                format!(
                    "NULLIF(TRIM({}), '') IS NULL",
                    event_json_text(doc, path).expect("valid path")
                )
            })
            .collect::<Vec<_>>()
            .join(" AND ");
        let observer_clause = "AND (LOWER(get_json_string(metadata, '$.\"service_radar\".\"agent_id\"')) = 'agent-edge-01' OR LOWER(get_json_string(metadata, '$.\"agent_id\"')) = 'agent-edge-01' OR LOWER(get_json_string(unmapped, '$.\"agent_id\"')) = 'agent-edge-01'))";

        for field in ["device_uid", "device_id", "uid", "source_device_uid"] {
            let compiled = translate(
                &plan(&format!("in:events {field}:\"agent-edge-01\" time:last_1h")),
                "serviceradar",
                None,
            )
            .expect(field);
            let sql = &compiled.sql;
            let expected_guarded = format!("(({subject_guard}) {observer_clause}");
            assert!(sql.contains(&expected_guarded), "{field}: {sql}");
            // Subject paths sit outside the guarded observer arm.
            let guard_pos = sql.find(&expected_guarded).expect("guarded observer arm");
            assert!(
                sql[..guard_pos]
                    .contains("LOWER(get_json_string(device, '$.\"name\"')) = 'agent-edge-01'"),
                "{field}: {sql}"
            );
            assert!(
                sql[..guard_pos].contains(
                    "get_json_string(metadata, '$.\"service_radar\".\"device_uid\"') = 'agent-edge-01'"
                ),
                "{field}: {sql}"
            );
        }

        // Negated device_uid wraps the full combined expression (including the guarded observer arm).
        let negated_sql = translate(
            &plan("in:events !device_uid:\"agent-edge-01\" time:last_1h"),
            "serviceradar",
            None,
        )
        .expect("negated device_uid")
        .sql;
        let expected_guarded = format!("(({subject_guard}) {observer_clause}");
        assert!(negated_sql.contains(" AND NOT (("), "{negated_sql}");
        assert!(negated_sql.contains(&expected_guarded), "{negated_sql}");

        // Explicit agent_id queries remain unguarded so observer lookups see every event.
        let agent_sql = translate(
            &plan("in:events agent_id:\"agent-edge-01\" time:last_1h"),
            "serviceradar",
            None,
        )
        .expect("agent_id")
        .sql;
        assert!(
            agent_sql.contains(
                "get_json_string(metadata, '$.\"service_radar\".\"agent_id\"') = 'agent-edge-01'"
            ),
            "{agent_sql}"
        );
        assert!(!agent_sql.contains("NULLIF(TRIM("), "{agent_sql}");
    }

    #[test]
    fn a_negated_event_device_filter_keeps_only_the_canonical_arm_three_valued() {
        let compiled = translate(
            &plan("in:events !device_id:\"host02.example.com\" time:last_1h"),
            "serviceradar",
            None,
        )
        .expect("negated");
        let sql = &compiled.sql;
        let start = sql.find(" AND NOT (").expect(sql) + " AND NOT (".len();
        let end = sql.find(" ORDER BY ").expect(sql);
        let arms = sql[start..end]
            .trim_end_matches(')')
            .split(") OR (")
            .map(|arm| arm.trim_start_matches('('))
            .collect::<Vec<_>>();
        assert_eq!(arms.len(), 2, "{sql}");
        // CNPG's canonical equality is NULL for an event with neither path.
        assert!(
            arms[0].starts_with("get_json_string(metadata, "),
            "{}",
            arms[0]
        );
        // The alias arm is wrapped in COALESCE(..., FALSE) so missing optional paths never
        // turn NOT (...) into NULL.
        assert!(arms[1].starts_with("COALESCE("), "{}", arms[1]);
    }

    #[test]
    fn log_and_event_text_filters_ignore_case_and_keep_null_rows_under_negation() {
        for (query, predicate) in [
            (
                "in:logs time:last_1h event_name:\"%Timeout%\"",
                "AND LOWER(event_name) LIKE '%timeout%'",
            ),
            (
                "in:logs time:last_1h !event_name:\"%Timeout%\"",
                "AND (event_name IS NULL OR LOWER(event_name) NOT LIKE '%timeout%')",
            ),
            (
                "in:logs time:last_1h !service_name:core",
                "AND (service_name IS NULL OR service_name != 'core')",
            ),
            (
                "in:logs time:last_1h !source_ip:(192.0.2.10,192.0.2.11)",
                "AND (source_ip IS NULL OR source_ip NOT IN ('192.0.2.10', '192.0.2.11'))",
            ),
            (
                "in:logs time:last_1h service_name:Core",
                "AND service_name = 'Core'",
            ),
            (
                "in:logs time:last_1h scope_name:alpha.http",
                "AND scope_name = 'alpha.http'",
            ),
            (
                "in:logs time:last_1h !service_instance:alpha-1",
                "AND (service_instance IS NULL OR service_instance != 'alpha-1')",
            ),
            (
                "in:logs time:last_1h scope_version:(1.0.0,1.1.0)",
                "AND scope_version IN ('1.0.0', '1.1.0')",
            ),
            (
                "in:events time:last_1h message:\"%Link Down%\"",
                "AND LOWER(message) LIKE '%link down%'",
            ),
            (
                "in:events time:last_1h !message:\"%Link Down%\"",
                "AND (message IS NULL OR LOWER(message) NOT LIKE '%link down%')",
            ),
            (
                "in:events time:last_1h !log_provider:falco",
                "AND (log_provider IS NULL OR log_provider != 'falco')",
            ),
            (
                "in:events time:last_1h !status:(open,new)",
                "AND (status IS NULL OR status NOT IN ('open', 'new'))",
            ),
            (
                "in:events time:last_1h status_code:E_TIMEOUT",
                "AND status_code = 'E_TIMEOUT'",
            ),
            (
                "in:events time:last_1h !status_detail:refused",
                "AND (status_detail IS NULL OR status_detail != 'refused')",
            ),
        ] {
            let compiled = translate(&plan(query), "serviceradar", None).expect(query);
            assert!(
                compiled.sql.contains(predicate),
                "{query}: {}",
                compiled.sql
            );
        }
    }

    #[test]
    fn flow_text_filters_follow_cnpg_case_and_null_semantics() {
        let compiled = translate(
            &plan("in:flows time:last_1h !app:\"%HTTP%\""),
            "serviceradar",
            None,
        )
        .expect("flows");
        assert!(
            compiled
                .sql
                .contains("AND (COALESCE(app, 'unknown') IS NULL OR NOT LOWER(COALESCE(app, 'unknown')) LIKE '%http%')"),
            "{}",
            compiled.sql
        );
    }

    #[test]
    fn event_host_filters_read_the_host_identity_paths() {
        for field in ["hostname", "host_id"] {
            let compiled = translate(
                &plan(&format!(
                    "in:events {field}:host01.example.com time:last_1h"
                )),
                "serviceradar",
                None,
            )
            .expect(field);
            let sql = &compiled.sql;
            assert!(
                sql.contains("get_json_string(metadata, '$.\"service_radar\".\"device_hostname\"') = 'host01.example.com'"),
                "{sql}"
            );
            assert!(
                sql.contains("get_json_string(device, '$.\"hostname\"') = 'host01.example.com'"),
                "{sql}"
            );
        }
        // CNPG has no `host` field on events either.
        let message = refused("in:events host:host01.example.com time:last_1h");
        assert!(
            message.contains("unsupported StarRocks field: host"),
            "{message}"
        );
    }

    #[test]
    fn the_finding_rollup_drill_down_selects_the_rows_the_rollup_counts() {
        let rollup = translate(
            &plan("in:events time:last_1h rollup_stats:anomaly_findings"),
            "serviceradar",
            None,
        )
        .expect("rollup");
        for (kind, verdict) in [
            ("anomaly", event_anomaly_count_sql().expect("anomaly")),
            (
                "capacity_at_risk",
                event_capacity_at_risk_sql().expect("capacity"),
            ),
        ] {
            let compiled = translate(
                &plan(&format!(
                    "in:events finding_rollup:{kind} time:last_1h sort:time:desc"
                )),
                "serviceradar",
                None,
            )
            .expect(kind);
            assert!(
                compiled.sql.contains(&format!(
                    "(class_uid = 2004 AND category_uid = 2 AND {verdict})"
                )),
                "{kind}: {}",
                compiled.sql
            );
            assert!(rollup.sql.contains(&verdict), "{kind}: {}", rollup.sql);
        }
        let message = refused("in:events finding_rollup:everything time:last_1h");
        assert!(
            message.contains("unsupported finding_rollup value"),
            "{message}"
        );
    }

    #[test]
    fn an_event_document_key_cannot_carry_sql() {
        assert!(event_json_text("metadata", &["service_radar", "x') OR 1=1 --"]).is_err());
        assert!(event_json_text("metadata", &["a\"b"]).is_err());
        assert_eq!(
            event_json_text("unmapped", &["capacity_forecast", "status"]).expect("path"),
            "get_json_string(unmapped, '$.\"capacity_forecast\".\"status\"')"
        );
        let compiled = translate(
            &plan("in:events event_type:\"x' OR '1'='1\" time:last_1h"),
            "serviceradar",
            None,
        )
        .expect("quoted value");
        assert!(
            compiled.sql.contains("= 'x'' OR ''1''=''1'"),
            "{}",
            compiled.sql
        );
    }

    #[test]
    fn gnmi_rate_derives_bps_and_suppresses_resets_gaps_reconnects_and_series_switches() {
        let chart = translate(
            &plan(
                "in:gnmi_metrics device_id:\"sr:gnmi-router-01\" interface:\"Ethernet1/1\" time:last_30d bucket:6h agg:rate series:interface",
            ),
            "serviceradar",
            None,
        )
        .expect("gnmi starrocks rate");
        let sql = &chart.sql;

        assert!(sql.contains("metric_type = 'gnmi'"), "{sql}");
        assert!(
            sql.contains(r#"get_json_string(tags, '$."interface"') = 'Ethernet1/1'"#),
            "{sql}"
        );
        assert!(!sql.contains("_hourly"), "rate must not use rollup: {sql}");
        assert!(!sql.contains("if_index"), "must not invent if_index: {sql}");
        assert!(
            sql.contains("NOT (series_key <=> prev_series_key) THEN NULL"),
            "{sql}"
        );
        assert!(
            sql.contains("OR prev_v < 0 OR v < prev_v THEN NULL"),
            "{sql}"
        );
        assert!(sql.contains("> 300.0 THEN NULL"), "{sql}");
        assert!(
            sql.contains("get_json_string(metadata, '$.reconnect')")
                && sql.contains("get_json_string(metadata, '$.gap')")
                && sql.contains("get_json_string(metadata, '$.discontinuity')")
                && sql.contains("get_json_string(metadata, '$.reset_anchor')")
                && sql.contains("get_json_string(metadata, '$.start_time_unix_nano')"),
            "{sql}"
        );
        assert!(sql.contains("THEN 8.0 ELSE 1.0 END"), "{sql}");
        assert!(
            !sql.contains("4294967296") && !sql.contains("18446744073709551616"),
            "gNMI rate must not apply 32/64-bit wrap salvage: {sql}"
        );

        let ts_chart = translate_raw(
            &plan(
                "in:timeseries_metrics metric_type:gnmi interface:\"port/1\" time:last_1h bucket:5m agg:rate series:interface",
            ),
            "serviceradar",
            None,
        )
        .expect("timeseries_metrics metric_type:gnmi starrocks rate");
        assert!(
            ts_chart.sql.contains("CASE WHEN metric_type = 'gnmi' THEN"),
            "{}",
            ts_chart.sql
        );
        assert!(
            ts_chart
                .sql
                .contains(r#"get_json_string(tags, '$."interface"') = 'port/1'"#),
            "{}",
            ts_chart.sql
        );
    }

    #[test]
    fn ip_camera_event_type_matches_generic_category_and_vendor_camera_providers() {
        let compiled = translate(
            &plan("in:events event_type:ip_camera time:last_24h sort:time:desc"),
            "serviceradar",
            None,
        )
        .expect("ip_camera query");
        assert!(
            compiled.sql.contains("event_type = 'ip_camera'"),
            "{}",
            compiled.sql
        );
        assert!(
            compiled.sql.contains("log_provider LIKE '%-camera'"),
            "{}",
            compiled.sql
        );
        assert!(
            compiled.sql.contains("source_type LIKE '%-camera'"),
            "{}",
            compiled.sql
        );
        assert!(
            !compiled.sql.contains("get_json_string"),
            "{}",
            compiled.sql
        );

        let negated = translate(
            &plan("in:events !event_type:ip_camera time:last_24h"),
            "serviceradar",
            None,
        )
        .expect("negated ip_camera query");
        assert!(
            negated
                .sql
                .contains("NOT ((COALESCE(event_type = 'ip_camera'"),
            "{}",
            negated.sql
        );
    }

    fn refute_postgres(sql: &str) {
        assert!(!sql.to_ascii_lowercase().contains("time_bucket"));
        assert!(!sql.to_ascii_lowercase().contains("::timestamptz"));
    }
}
