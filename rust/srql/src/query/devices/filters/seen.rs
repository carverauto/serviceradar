use super::super::{DeviceQuery, stats::DeviceSqlBindValue};
use crate::{
    error::{Result, ServiceError},
    parser::{Filter, FilterOp},
    query::{
        BindParam,
        filters_common::{parse_timestamp_bound, parse_timestamp_or_range},
    },
    schema::ocsf_devices::dsl::{
        first_seen_time as col_first_seen_time, last_seen_time as col_last_seen_time,
    },
    time::{TimeRange, parse_time_value},
};
use chrono::Utc;
use diesel::{
    dsl::sql,
    prelude::*,
    sql_types::{Bool, Timestamptz},
};

pub(in crate::query::devices) fn first_seen_range(filter: &Filter) -> Result<TimeRange> {
    filter
        .value
        .as_scalar()
        .and_then(parse_time_value)?
        .resolve(Utc::now())
}

pub(super) fn apply_first_seen_filter<'a>(
    query: DeviceQuery<'a>,
    filter: &Filter,
) -> Result<DeviceQuery<'a>> {
    let TimeRange { start, end } = first_seen_range(filter)?;

    match filter.op {
        FilterOp::Eq => Ok(query.filter(
            col_first_seen_time
                .ge(start)
                .and(col_first_seen_time.le(end)),
        )),
        FilterOp::NotEq => Ok(query.filter(
            col_first_seen_time
                .is_null()
                .or(col_first_seen_time.lt(start))
                .or(col_first_seen_time.gt(end)),
        )),
        _ => Err(ServiceError::InvalidRequest(
            "first_seen filter only supports equality (for example first_seen:last_7d)".into(),
        )),
    }
}

pub(super) fn apply_last_seen_filter<'a>(
    query: DeviceQuery<'a>,
    filter: &Filter,
) -> Result<DeviceQuery<'a>> {
    let now = Utc::now();
    match filter.op {
        FilterOp::Eq => {
            let range = parse_timestamp_or_range(filter.value.as_scalar()?, now)?;
            if range.start == range.end {
                Ok(query.filter(col_last_seen_time.eq(range.start)))
            } else {
                Ok(query.filter(
                    col_last_seen_time
                        .ge(range.start)
                        .and(col_last_seen_time.le(range.end)),
                ))
            }
        }
        FilterOp::NotEq => {
            let range = parse_timestamp_or_range(filter.value.as_scalar()?, now)?;
            if range.start == range.end {
                Ok(query.filter(
                    col_last_seen_time
                        .is_null()
                        .or(col_last_seen_time.ne(range.start)),
                ))
            } else {
                Ok(query.filter(
                    col_last_seen_time
                        .is_null()
                        .or(col_last_seen_time.lt(range.start))
                        .or(col_last_seen_time.gt(range.end)),
                ))
            }
        }
        FilterOp::Gt => Ok(query
            .filter(col_last_seen_time.gt(parse_timestamp_bound(filter.value.as_scalar()?, now)?))),
        FilterOp::Gte => Ok(query
            .filter(col_last_seen_time.ge(parse_timestamp_bound(filter.value.as_scalar()?, now)?))),
        FilterOp::Lt => Ok(query
            .filter(col_last_seen_time.lt(parse_timestamp_bound(filter.value.as_scalar()?, now)?))),
        FilterOp::Lte => Ok(query
            .filter(col_last_seen_time.le(parse_timestamp_bound(filter.value.as_scalar()?, now)?))),
        _ => Err(ServiceError::InvalidRequest(
            "last_seen filter only supports equality or range comparisons".into(),
        )),
    }
}

/// `ocsf_devices.availability_changed_at` is naive UTC (`timestamp without time zone`),
/// so convert bound timestamptz parameters with `AT TIME ZONE 'UTC'`.
pub(super) fn apply_availability_changed_at_filter<'a>(
    query: DeviceQuery<'a>,
    filter: &Filter,
) -> Result<DeviceQuery<'a>> {
    let now = Utc::now();
    match filter.op {
        FilterOp::Eq => {
            let range = parse_timestamp_or_range(filter.value.as_scalar()?, now)?;
            if range.start == range.end {
                Ok(query.filter(
                    sql::<Bool>("availability_changed_at = (")
                        .bind::<Timestamptz, _>(range.start)
                        .sql("::timestamptz AT TIME ZONE 'UTC')"),
                ))
            } else {
                Ok(query.filter(
                    sql::<Bool>("availability_changed_at >= (")
                        .bind::<Timestamptz, _>(range.start)
                        .sql("::timestamptz AT TIME ZONE 'UTC') AND availability_changed_at <= (")
                        .bind::<Timestamptz, _>(range.end)
                        .sql("::timestamptz AT TIME ZONE 'UTC')"),
                ))
            }
        }
        FilterOp::NotEq => {
            let range = parse_timestamp_or_range(filter.value.as_scalar()?, now)?;
            if range.start == range.end {
                Ok(query.filter(
                    sql::<Bool>("(availability_changed_at IS NULL OR availability_changed_at <> (")
                        .bind::<Timestamptz, _>(range.start)
                        .sql("::timestamptz AT TIME ZONE 'UTC'))"),
                ))
            } else {
                Ok(query.filter(
                    sql::<Bool>("(availability_changed_at IS NULL OR availability_changed_at < (")
                        .bind::<Timestamptz, _>(range.start)
                        .sql("::timestamptz AT TIME ZONE 'UTC') OR availability_changed_at > (")
                        .bind::<Timestamptz, _>(range.end)
                        .sql("::timestamptz AT TIME ZONE 'UTC'))"),
                ))
            }
        }
        FilterOp::Gt | FilterOp::Gte | FilterOp::Lt | FilterOp::Lte => {
            let ts = parse_timestamp_bound(filter.value.as_scalar()?, now)?;
            let op = match filter.op {
                FilterOp::Gt => ">",
                FilterOp::Gte => ">=",
                FilterOp::Lt => "<",
                FilterOp::Lte => "<=",
                _ => unreachable!("matched above"),
            };
            Ok(query.filter(
                sql::<Bool>(&format!("availability_changed_at {op} ("))
                    .bind::<Timestamptz, _>(ts)
                    .sql("::timestamptz AT TIME ZONE 'UTC')"),
            ))
        }
        _ => Err(ServiceError::InvalidRequest(
            "availability_changed_at filter only supports equality or range comparisons".into(),
        )),
    }
}

pub(in crate::query::devices) fn collect_timestamp_filter_params(
    params: &mut Vec<BindParam>,
    filter: &Filter,
    label: &str,
) -> Result<()> {
    let now = Utc::now();
    match filter.op {
        FilterOp::Eq | FilterOp::NotEq => {
            let range = parse_timestamp_or_range(filter.value.as_scalar()?, now)?;
            params.push(BindParam::timestamptz(range.start));
            if range.start != range.end {
                params.push(BindParam::timestamptz(range.end));
            }
            Ok(())
        }
        FilterOp::Gt | FilterOp::Gte | FilterOp::Lt | FilterOp::Lte => {
            let ts = parse_timestamp_bound(filter.value.as_scalar()?, now)?;
            params.push(BindParam::timestamptz(ts));
            Ok(())
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "{label} filter only supports equality or range comparisons"
        ))),
    }
}

pub(in crate::query::devices) fn build_grouped_timestamp_clause(
    column: &str,
    filter: &Filter,
    naive_utc: bool,
    binds: &mut Vec<DeviceSqlBindValue>,
) -> Result<String> {
    let now = Utc::now();
    let param = if naive_utc {
        "(?::timestamptz AT TIME ZONE 'UTC')"
    } else {
        "?"
    };
    match filter.op {
        FilterOp::Eq => {
            let range = parse_timestamp_or_range(filter.value.as_scalar()?, now)?;
            binds.push(DeviceSqlBindValue::Timestamp(range.start));
            if range.start == range.end {
                Ok(format!("{column} = {param}"))
            } else {
                binds.push(DeviceSqlBindValue::Timestamp(range.end));
                Ok(format!("{column} >= {param} AND {column} <= {param}"))
            }
        }
        FilterOp::NotEq => {
            let range = parse_timestamp_or_range(filter.value.as_scalar()?, now)?;
            binds.push(DeviceSqlBindValue::Timestamp(range.start));
            if range.start == range.end {
                Ok(format!("({column} IS NULL OR {column} <> {param})"))
            } else {
                binds.push(DeviceSqlBindValue::Timestamp(range.end));
                Ok(format!(
                    "({column} IS NULL OR {column} < {param} OR {column} > {param})"
                ))
            }
        }
        FilterOp::Gt | FilterOp::Gte | FilterOp::Lt | FilterOp::Lte => {
            let ts = parse_timestamp_bound(filter.value.as_scalar()?, now)?;
            let op = match filter.op {
                FilterOp::Gt => ">",
                FilterOp::Gte => ">=",
                FilterOp::Lt => "<",
                FilterOp::Lte => "<=",
                _ => unreachable!("matched above"),
            };
            binds.push(DeviceSqlBindValue::Timestamp(ts));
            Ok(format!("{column} {op} {param}"))
        }
        _ => Err(ServiceError::InvalidRequest(format!(
            "{column} filter only supports equality or range comparisons"
        ))),
    }
}
