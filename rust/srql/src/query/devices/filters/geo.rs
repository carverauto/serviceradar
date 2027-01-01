//! Geographic location and PostGIS proximity filters for `in:devices`.
//!
//! The row query, bind collector, and grouped-stats SQL builder all share these
//! helpers so predicates, validation, and bind order stay aligned.

use super::super::DeviceQuery;
use super::jsonb::parse_bool;
use crate::{
    error::{Result, ServiceError},
    parser::{Filter, FilterOp},
    query::{flows::literals::normalize_near_literal, BindParam},
};
use diesel::{
    dsl::{not, sql},
    prelude::*,
    sql_types::{Bool, Float8},
};

/// SQL predicate for PostGIS proximity filtering in raw/grouped-stats queries.
///
/// Placeholder order matches `collect_near_params` and `ST_MakePoint(lon, lat)`:
/// longitude, latitude, radius in meters. Including `location IS NOT NULL`
/// matches the partial GiST index and ensures `NOT (...)` includes rows with no
/// coordinates.
pub(in crate::query::devices) const NEAR_SQL_PREDICATE: &str = "location IS NOT NULL AND ST_DWithin(location, ST_SetSRID(ST_MakePoint(?, ?), 4326)::geography, ?)";

/// Parsed proximity term: latitude, longitude, and radius in meters.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(in crate::query::devices) struct NearPoint {
    pub lat: f64,
    pub lng: f64,
    pub radius_m: f64,
}

/// Parse a `near` filter (`<lat>,<lon>,<radius>`) and return `(point, negated)`.
///
/// Reuses the shared proximity literal parser (`m`, `km`, `mi`, defaulting to
/// `km`) and adds the device-specific rejection of Null Island `(0, 0)`. Valid
/// points on the equator `(0, lon)` or prime meridian `(lat, 0)` are accepted.
pub(in crate::query::devices) fn parse_near_filter(filter: &Filter) -> Result<(NearPoint, bool)> {
    let negated = match filter.op {
        FilterOp::Eq => false,
        FilterOp::NotEq => true,
        _ => {
            return Err(ServiceError::InvalidRequest(
                "near filter only supports equality and inequality".into(),
            ));
        }
    };

    let point = normalize_device_near_literal(filter.value.as_scalar()?)?;
    Ok((point, negated))
}

pub(in crate::query::devices) fn normalize_device_near_literal(raw: &str) -> Result<NearPoint> {
    let parsed = normalize_near_literal(raw)?;
    let lat = if parsed.lat == 0.0 { 0.0 } else { parsed.lat };
    let lng = if parsed.lng == 0.0 { 0.0 } else { parsed.lng };

    if lat == 0.0 && lng == 0.0 {
        return Err(ServiceError::InvalidRequest(
            "near coordinates cannot be Null Island (0, 0)".into(),
        ));
    }

    Ok(NearPoint {
        lat,
        lng,
        radius_m: parsed.radius_m,
    })
}

pub(in crate::query::devices) fn apply_near_filter<'a>(
    query: DeviceQuery<'a>,
    filter: &Filter,
) -> Result<DeviceQuery<'a>> {
    let (point, negated) = parse_near_filter(filter)?;
    let expr =
        sql::<Bool>("(location IS NOT NULL AND ST_DWithin(location, ST_SetSRID(ST_MakePoint(")
            .bind::<Float8, _>(point.lng)
            .sql(", ")
            .bind::<Float8, _>(point.lat)
            .sql("), 4326)::geography, ")
            .bind::<Float8, _>(point.radius_m)
            .sql("))");
    Ok(if negated {
        query.filter(not(expr))
    } else {
        query.filter(expr)
    })
}

pub(in crate::query::devices) fn collect_near_params(
    params: &mut Vec<BindParam>,
    filter: &Filter,
) -> Result<()> {
    let (point, _negated) = parse_near_filter(filter)?;
    params.push(BindParam::Float(point.lng));
    params.push(BindParam::Float(point.lat));
    params.push(BindParam::Float(point.radius_m));
    Ok(())
}

pub(in crate::query::devices) fn parse_geo_bool_filter(
    filter: &Filter,
    field: &str,
) -> Result<bool> {
    let value = parse_bool(filter.value.as_scalar()?)?;
    match filter.op {
        FilterOp::Eq => Ok(value),
        FilterOp::NotEq => Ok(!value),
        _ => Err(ServiceError::InvalidRequest(format!(
            "{field} filter only supports equality"
        ))),
    }
}

pub(in crate::query::devices) fn has_location_predicate(filter: &Filter) -> Result<&'static str> {
    if parse_geo_bool_filter(filter, "has_location")? {
        Ok("location IS NOT NULL")
    } else {
        Ok("location IS NULL")
    }
}

pub(in crate::query::devices) fn location_pinned_predicate(
    filter: &Filter,
) -> Result<&'static str> {
    if parse_geo_bool_filter(filter, "location_pinned")? {
        Ok("LOWER(BTRIM(COALESCE(metadata->>'location_pinned', 'false'))) = 'true'")
    } else {
        Ok("LOWER(BTRIM(COALESCE(metadata->>'location_pinned', 'false'))) <> 'true'")
    }
}
