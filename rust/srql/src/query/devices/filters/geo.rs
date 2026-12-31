//! Geographic location and PostGIS proximity filters for `in:devices`.
//!
//! The row query, bind collector, and grouped-stats SQL builder all share these
//! helpers so predicates, validation, and bind order stay aligned.

use super::super::DeviceQuery;
use super::jsonb::parse_bool;
use crate::{
    error::{Result, ServiceError},
    parser::{Filter, FilterOp},
    query::BindParam,
};
use diesel::{
    dsl::{not, sql},
    prelude::*,
    sql_types::{Bool, Float8},
};

const MAX_NEAR_RADIUS_METERS: f64 = 20_000_000.0;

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
/// Supported radius units: `m`, `km`, `mi`, `nm` (defaulting to `km` when
/// omitted, matching flow proximity queries). Validates WGS84 bounds, rejects
/// Null Island `(0, 0)`, and rejects non-positive or oversized radii. Valid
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
    let trimmed = raw.trim().trim_matches('"').trim_matches('\'').trim();
    if trimmed.is_empty() {
        return Err(ServiceError::InvalidRequest(
            "near filter requires lat,lon,radius (e.g. 37.77,-122.42,50km)".into(),
        ));
    }

    let parts: Vec<&str> = trimmed.split(',').map(str::trim).collect();
    if parts.len() != 3 {
        return Err(ServiceError::InvalidRequest(
            "near filter must be lat,lon,radius (exactly three comma-separated fields)".into(),
        ));
    }

    let lat: f64 = parts[0].parse().map_err(|_| {
        ServiceError::InvalidRequest(format!("near latitude is not a number: {}", parts[0]))
    })?;
    let lng: f64 = parts[1].parse().map_err(|_| {
        ServiceError::InvalidRequest(format!("near longitude is not a number: {}", parts[1]))
    })?;

    if !(lat.is_finite() && (-90.0..=90.0).contains(&lat)) {
        return Err(ServiceError::InvalidRequest(
            "near latitude must be between -90 and 90".into(),
        ));
    }
    if !(lng.is_finite() && (-180.0..=180.0).contains(&lng)) {
        return Err(ServiceError::InvalidRequest(
            "near longitude must be between -180 and 180".into(),
        ));
    }
    if lat == 0.0 && lng == 0.0 {
        return Err(ServiceError::InvalidRequest(
            "near coordinates cannot be Null Island (0, 0)".into(),
        ));
    }

    let radius_m = parse_radius_meters(parts[2])?;
    if !(radius_m.is_finite() && radius_m > 0.0 && radius_m <= MAX_NEAR_RADIUS_METERS) {
        return Err(ServiceError::InvalidRequest(
            "near radius must be a positive distance (max 20000 km)".into(),
        ));
    }

    Ok(NearPoint {
        lat: if lat == 0.0 { 0.0 } else { lat },
        lng: if lng == 0.0 { 0.0 } else { lng },
        radius_m,
    })
}

fn parse_radius_meters(raw: &str) -> Result<f64> {
    let s = raw.trim().to_ascii_lowercase();
    let (num_str, factor) = if let Some(rest) = s.strip_suffix("km") {
        (rest.trim(), 1_000.0)
    } else if let Some(rest) = s.strip_suffix("mi") {
        (rest.trim(), 1_609.344)
    } else if let Some(rest) = s.strip_suffix("nm") {
        (rest.trim(), 1_852.0)
    } else if let Some(rest) = s.strip_suffix('m') {
        (rest.trim(), 1.0)
    } else {
        (s.as_str(), 1_000.0)
    };

    let value: f64 = num_str
        .parse()
        .map_err(|_| ServiceError::InvalidRequest(format!("near radius is not a number: {raw}")))?;
    if !value.is_finite() {
        return Err(ServiceError::InvalidRequest(format!(
            "near radius must be finite: {raw}"
        )));
    }
    Ok(value * factor)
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
        Ok("LOWER(COALESCE(metadata->>'location_pinned', 'false')) = 'true'")
    } else {
        Ok("LOWER(COALESCE(metadata->>'location_pinned', 'false')) <> 'true'")
    }
}
