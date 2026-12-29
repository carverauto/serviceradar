//! One bounded, exact-pair read of current interface rates. This is a typed internal
//! compiler API, not an alternate telemetry store or a public SQL entry point.
use std::collections::BTreeSet;

use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};

use super::{BindParam, PaginationMeta, TranslateResponse, counter_rate, starrocks};
use crate::{
    config::AppConfig,
    error::{Result, ServiceError},
};

pub const MAX_PAIRS: usize = 512;
pub const MAX_REQUEST_BYTES: usize = 1_048_576;
pub const FAMILY_COUNT: usize = 10;
pub const GNMI_FAMILY_COUNT: usize = 2;

#[derive(Clone, Debug, Deserialize, Serialize, Eq, PartialEq, Ord, PartialOrd)]
#[serde(deny_unknown_fields)]
pub struct InterfacePair {
    pub device_id: String,
    pub if_index: i32,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct InterfaceRateRequest {
    pub pairs: Vec<InterfacePair>,
    pub since: DateTime<Utc>,
    pub until: DateTime<Utc>,
    pub fresh_after: DateTime<Utc>,
}

impl InterfaceRateRequest {
    fn validate(&self) -> Result<()> {
        let invalid =
            || ServiceError::InvalidRequest("invalid bounded interface-rate request".into());
        if self.pairs.is_empty()
            || self.pairs.len() > MAX_PAIRS
            || self.since >= self.until
            || self.until - self.since > Duration::hours(1)
            || self.fresh_after < self.since
            || self.fresh_after > self.until
        {
            return Err(invalid());
        }
        let mut seen = BTreeSet::new();
        let mut bytes = 0usize;
        for pair in &self.pairs {
            bytes = bytes
                .checked_add(pair.device_id.len())
                .ok_or_else(invalid)?;
            if bytes > MAX_REQUEST_BYTES
                || pair.device_id.is_empty()
                || pair.device_id.contains('\0')
                || pair.if_index <= 0
                || !seen.insert(pair)
            {
                return Err(invalid());
            }
        }
        // The NIF checks before JSON decoding too. This public Rust entry point
        // enforces the same complete request budget, including escaped identities.
        if serde_json::to_vec(self).map_err(|_| invalid())?.len() > MAX_REQUEST_BYTES {
            return Err(invalid());
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, Eq, PartialEq, Ord, PartialOrd)]
#[serde(deny_unknown_fields)]
pub struct GnmiInterfacePair {
    pub device_id: String,
    pub interface: String,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct GnmiInterfaceRateRequest {
    pub pairs: Vec<GnmiInterfacePair>,
    pub since: DateTime<Utc>,
    pub until: DateTime<Utc>,
    pub fresh_after: DateTime<Utc>,
}

impl GnmiInterfaceRateRequest {
    fn validate(&self) -> Result<()> {
        let invalid =
            || ServiceError::InvalidRequest("invalid bounded gNMI interface-rate request".into());
        if self.pairs.is_empty()
            || self.pairs.len() > MAX_PAIRS
            || self.since >= self.until
            || self.until - self.since > Duration::hours(1)
            || self.fresh_after < self.since
            || self.fresh_after > self.until
        {
            return Err(invalid());
        }
        let mut seen = BTreeSet::new();
        let mut bytes = 0usize;
        for pair in &self.pairs {
            bytes = bytes
                .checked_add(pair.device_id.len())
                .and_then(|b| b.checked_add(pair.interface.len()))
                .ok_or_else(invalid)?;
            if bytes > MAX_REQUEST_BYTES
                || pair.device_id.is_empty()
                || pair.device_id.contains('\0')
                || pair.interface.is_empty()
                || pair.interface.trim() != pair.interface
                || pair.interface.contains('\0')
                || !seen.insert(pair)
            {
                return Err(invalid());
            }
        }
        if serde_json::to_vec(self).map_err(|_| invalid())?.len() > MAX_REQUEST_BYTES {
            return Err(invalid());
        }
        Ok(())
    }
}

/// Compile ten directional rows per requested interface. Packet totals and
/// individual classes are alternatives, never additive. Rank octets only
/// after computing a valid interval within each physical producer series.
/// A NULL rate is unknown or ambiguous; a measured zero remains zero.
pub fn translate_interface_rates(
    config: &AppConfig,
    request: InterfaceRateRequest,
    mode: Option<&str>,
) -> Result<TranslateResponse> {
    request.validate()?;
    let warehouse = match mode {
        None => false,
        Some("starrocks" | "starrocks_raw") => true,
        _ => {
            return Err(ServiceError::InvalidRequest(
                "invalid interface-rate backend".into(),
            ));
        }
    };
    let (requested, table, since, until, fresh, ts, ceiling, rate, params) = if warehouse {
        starrocks::validate_identifier(&config.starrocks_database)?;
        let requested = request
            .pairs
            .iter()
            .map(|p| {
                format!(
                    "SELECT {} AS device_id, {} AS if_index",
                    starrocks::sql_literal(&p.device_id),
                    p.if_index
                )
            })
            .collect::<Vec<_>>()
            .join(" UNION ALL ");
        let literal = |t: DateTime<Utc>| {
            starrocks::sql_literal(&t.format("%Y-%m-%d %H:%M:%S%.6f").to_string())
        };
        let elapsed = "NULLIF(milliseconds_diff(observed_at, previous_observed_at) / 1000.0, 0)";
        (
            requested,
            format!("{}.timeseries_metrics", config.starrocks_database),
            literal(request.since),
            literal(request.until),
            literal(request.fresh_after),
            "t.`timestamp`",
            "NULL".to_string(),
            counter_rate::warehouse("value", "previous_value", elapsed),
            vec![],
        )
    } else {
        let elapsed = "NULLIF(EXTRACT(EPOCH FROM (observed_at - previous_observed_at)), 0)";
        (
            "SELECT * FROM unnest($1::text[], $2::integer[]) AS p(device_id, if_index)".into(),
            "platform.timeseries_metrics".into(),
            "$3".into(),
            "$4".into(),
            "$5".into(),
            "t.timestamp",
            counter_rate::postgres_ceiling("t.metadata"),
            counter_rate::postgres("value", "previous_value", elapsed),
            vec![
                BindParam::TextArray(request.pairs.iter().map(|p| p.device_id.clone()).collect()),
                BindParam::IntArray(
                    request
                        .pairs
                        .iter()
                        .map(|p| i64::from(p.if_index))
                        .collect(),
                ),
                BindParam::timestamptz(request.since),
                BindParam::timestamptz(request.until),
                BindParam::timestamptz(request.fresh_after),
            ],
        )
    };
    // Keep type and name together. In particular, a similarly named gauge
    // cannot enter the set of cumulative counters. Only IF-MIB names can
    // carry a collector suffix. Lower preference values win.
    let counters = [
        ("in", "octets", "snmp", "ifHCInOctets", 0),
        ("out", "octets", "snmp", "ifHCOutOctets", 0),
        ("in", "octets", "sysmon.network", "network.bytes_recv", 1),
        ("out", "octets", "sysmon.network", "network.bytes_sent", 1),
        ("in", "octets", "snmp", "ifInOctets", 2),
        ("out", "octets", "snmp", "ifOutOctets", 2),
        ("in", "packets", "sysmon.network", "network.packets_recv", 0),
        ("out", "packets", "sysmon.network", "network.packets_sent", 0),
        ("in", "unicast_packets", "snmp", "ifHCInUcastPkts", 0),
        ("out", "unicast_packets", "snmp", "ifHCOutUcastPkts", 0),
        ("in", "unicast_packets", "snmp", "ifInUcastPkts", 2),
        ("out", "unicast_packets", "snmp", "ifOutUcastPkts", 2),
        ("in", "multicast_packets", "snmp", "ifHCInMulticastPkts", 0),
        ("out", "multicast_packets", "snmp", "ifHCOutMulticastPkts", 0),
        ("in", "multicast_packets", "snmp", "ifInMulticastPkts", 2),
        ("out", "multicast_packets", "snmp", "ifOutMulticastPkts", 2),
        ("in", "broadcast_packets", "snmp", "ifHCInBroadcastPkts", 0),
        ("out", "broadcast_packets", "snmp", "ifHCOutBroadcastPkts", 0),
        ("in", "broadcast_packets", "snmp", "ifInBroadcastPkts", 2),
        ("out", "broadcast_packets", "snmp", "ifOutBroadcastPkts", 2),
    ]
    .iter()
    .map(|(direction, family, kind, name, priority)| format!(
        "SELECT '{direction}' AS direction, '{family}' AS family, '{kind}' AS metric_type, '{name}' AS metric_name, {priority} AS preference"
    ))
    .collect::<Vec<_>>()
    .join(" UNION ALL ");
    let physical = "t.device_id, t.if_index, t.gateway_id, COALESCE(t.agent_id, ''), t.metric_type, t.metric_name, t.series_key";
    let group = "device_id, if_index, direction, family";
    let sql = format!(
        r#"WITH requested AS ({requested}),
counters AS ({counters}),
families AS (SELECT DISTINCT direction, family FROM counters),
samples AS (
  SELECT t.device_id, t.if_index, f.direction, f.family, t.metric_name,
    t.gateway_id, t.agent_id, t.series_key,
    f.preference,
    {ts} AS observed_at, t.value, t.counter_width, {ceiling} AS max_rate_per_second,
    LEAD(t.value) OVER (PARTITION BY {physical} ORDER BY {ts} DESC) AS previous_value,
    LEAD({ts}) OVER (PARTITION BY {physical} ORDER BY {ts} DESC) AS previous_observed_at,
    ROW_NUMBER() OVER (PARTITION BY {physical} ORDER BY {ts} DESC) AS sample_rank
  FROM {table} t
  JOIN requested p ON p.device_id = t.device_id AND p.if_index = t.if_index
  JOIN counters f ON t.metric_type = f.metric_type
    AND CASE WHEN t.metric_type = 'snmp' THEN split_part(t.metric_name, '::', 1) ELSE t.metric_name END = f.metric_name
  WHERE t.metric_type IN ('snmp', 'sysmon.network') AND {ts} >= {since} AND {ts} <= {until}
    AND (t.metric_type = 'snmp' OR (t.counter_width = 64 AND NOT COALESCE(t.is_delta, FALSE)))
), rated AS (
  SELECT *, CASE WHEN observed_at >= {fresh} AND observed_at > previous_observed_at
    AND value >= 0 AND previous_value >= 0
    AND value <= 18446744073709551616 AND previous_value <= 18446744073709551616 THEN {rate} ELSE NULL END AS rate_value
  FROM samples WHERE sample_rank = 1
), preferred AS (
  SELECT *, MIN(CASE WHEN rate_value IS NOT NULL THEN preference ELSE 3 END)
    OVER (PARTITION BY {group}) AS best_preference
  FROM rated
), candidates AS (
  SELECT *, SUM(CASE WHEN rate_value IS NOT NULL AND preference = best_preference THEN 1 ELSE 0 END)
    OVER (PARTITION BY {group}) AS eligible_producers,
    ROW_NUMBER() OVER (PARTITION BY {group} ORDER BY
      CASE WHEN rate_value IS NOT NULL THEN preference ELSE 3 END,
      observed_at DESC, COALESCE(gateway_id, ''), COALESCE(agent_id, ''), series_key, metric_name) AS candidate_rank
  FROM preferred
)
SELECT p.device_id, p.if_index, f.direction, f.family,
  c.metric_name, c.gateway_id, c.agent_id, c.series_key,
  c.observed_at, c.previous_observed_at,
  CASE WHEN c.eligible_producers = 1 THEN c.rate_value ELSE NULL END AS rate,
  CASE WHEN c.eligible_producers = 1 THEN 'measured'
    WHEN c.eligible_producers > 1 THEN 'ambiguous' ELSE 'unknown' END AS status,
  COALESCE(c.eligible_producers, 0) AS eligible_producers
FROM requested p CROSS JOIN families f
LEFT JOIN candidates c ON c.device_id = p.device_id AND c.if_index = p.if_index
  AND c.direction = f.direction AND c.family = f.family AND c.candidate_rank = 1
ORDER BY p.device_id, p.if_index, f.direction, f.family"#
    );
    Ok(TranslateResponse {
        read_model: None,
        sql,
        params,
        pagination: PaginationMeta {
            limit: Some((request.pairs.len() * FAMILY_COUNT) as i64),
            ..Default::default()
        },
        viz: None,
    })
}

/// Compile inbound and outbound gNMI interface bps (`delta_bytes * 8 / delta_seconds`)
/// keyed strictly by `(device_id, interface)` (`tags->>'interface'` / `$.interface`),
/// preserving slash-containing interface keys verbatim without inventing an `if_index`
/// and enforcing strict gNMI discontinuity suppression.
pub fn translate_gnmi_interface_rates(
    config: &AppConfig,
    request: GnmiInterfaceRateRequest,
    mode: Option<&str>,
) -> Result<TranslateResponse> {
    request.validate()?;
    let warehouse = match mode {
        None => false,
        Some("starrocks" | "starrocks_raw") => true,
        _ => {
            return Err(ServiceError::InvalidRequest(
                "invalid interface-rate backend".into(),
            ));
        }
    };
    let (requested, table, iface_expr, since, until, fresh, ts, rate, params) = if warehouse {
        starrocks::validate_identifier(&config.starrocks_database)?;
        let requested = request
            .pairs
            .iter()
            .map(|p| {
                format!(
                    "SELECT {} AS device_id, {} AS interface",
                    starrocks::sql_literal(&p.device_id),
                    starrocks::sql_literal(&p.interface)
                )
            })
            .collect::<Vec<_>>()
            .join(" UNION ALL ");
        let literal = |t: DateTime<Utc>| {
            starrocks::sql_literal(&t.format("%Y-%m-%d %H:%M:%S%.6f").to_string())
        };
        let elapsed = "NULLIF(milliseconds_diff(observed_at, previous_observed_at) / 1000.0, 0)";
        (
            requested,
            format!("{}.timeseries_metrics", config.starrocks_database),
            r#"get_json_string(t.tags, '$."interface"')"#,
            literal(request.since),
            literal(request.until),
            literal(request.fresh_after),
            "t.`timestamp`",
            counter_rate::gnmi_warehouse(
                "value",
                "previous_value",
                elapsed,
                "series_key",
                "previous_series_key",
                "metadata",
                "previous_metadata",
                "unit",
                "metric_name",
            ),
            vec![],
        )
    } else {
        let elapsed = "NULLIF(EXTRACT(EPOCH FROM (observed_at - previous_observed_at)), 0)";
        (
            "SELECT * FROM unnest($1::text[], $2::text[]) AS p(device_id, interface)".into(),
            "platform.timeseries_metrics".into(),
            "t.tags->>'interface'",
            "$3".into(),
            "$4".into(),
            "$5".into(),
            "t.timestamp",
            counter_rate::gnmi_postgres(
                "value",
                "previous_value",
                elapsed,
                "series_key",
                "previous_series_key",
                "metadata",
                "previous_metadata",
                "unit",
                "metric_name",
            ),
            vec![
                BindParam::TextArray(request.pairs.iter().map(|p| p.device_id.clone()).collect()),
                BindParam::TextArray(request.pairs.iter().map(|p| p.interface.clone()).collect()),
                BindParam::timestamptz(request.since),
                BindParam::timestamptz(request.until),
                BindParam::timestamptz(request.fresh_after),
            ],
        )
    };
    let counters = [
        ("in", "octets", "gnmi", "gnmi.interface.in_octets"),
        ("out", "octets", "gnmi", "gnmi.interface.out_octets"),
    ]
    .iter()
    .map(|(direction, family, kind, name)| {
        format!(
            "SELECT '{direction}' AS direction, '{family}' AS family, '{kind}' AS metric_type, '{name}' AS metric_name"
        )
    })
    .collect::<Vec<_>>()
    .join(" UNION ALL ");
    let physical = format!(
        "t.device_id, {iface_expr}, t.gateway_id, COALESCE(t.agent_id, ''), t.metric_type, t.metric_name, t.series_key"
    );
    let group = "device_id, interface, direction, family";
    let sql = format!(
        r#"WITH requested AS ({requested}),
counters AS ({counters}),
families AS (SELECT DISTINCT direction, family FROM counters),
samples AS (
  SELECT t.device_id, p.interface, f.direction, f.family, t.metric_name,
    t.gateway_id, t.agent_id, t.series_key, t.unit, t.metadata,
    {ts} AS observed_at, t.value,
    LEAD(t.value) OVER (PARTITION BY {physical} ORDER BY {ts} DESC) AS previous_value,
    LEAD({ts}) OVER (PARTITION BY {physical} ORDER BY {ts} DESC) AS previous_observed_at,
    LEAD(t.series_key) OVER (PARTITION BY {physical} ORDER BY {ts} DESC) AS previous_series_key,
    LEAD(t.metadata) OVER (PARTITION BY {physical} ORDER BY {ts} DESC) AS previous_metadata,
    ROW_NUMBER() OVER (PARTITION BY {physical} ORDER BY {ts} DESC) AS sample_rank
  FROM {table} t
  JOIN requested p ON p.device_id = t.device_id AND {iface_expr} = p.interface
  JOIN counters f ON t.metric_type = f.metric_type AND t.metric_name = f.metric_name
  WHERE t.metric_type = 'gnmi' AND {ts} >= {since} AND {ts} <= {until}
    AND NOT COALESCE(t.is_delta, FALSE)
), rated AS (
  SELECT *, CASE WHEN observed_at >= {fresh} AND observed_at > previous_observed_at
    AND value >= 0 AND previous_value >= 0
    AND value <= 18446744073709551616 AND previous_value <= 18446744073709551616 THEN {rate} ELSE NULL END AS rate_value
  FROM samples WHERE sample_rank = 1
), candidates AS (
  SELECT *, SUM(CASE WHEN rate_value IS NOT NULL THEN 1 ELSE 0 END)
    OVER (PARTITION BY {group}) AS eligible_producers,
    ROW_NUMBER() OVER (PARTITION BY {group} ORDER BY
      CASE WHEN rate_value IS NOT NULL THEN 0 ELSE 1 END,
      observed_at DESC, COALESCE(gateway_id, ''), COALESCE(agent_id, ''), series_key, metric_name) AS candidate_rank
  FROM rated
)
SELECT p.device_id, p.interface, f.direction, f.family,
  c.metric_name, c.gateway_id, c.agent_id, c.series_key,
  c.observed_at, c.previous_observed_at,
  CASE WHEN c.eligible_producers = 1 THEN c.rate_value ELSE NULL END AS rate,
  CASE WHEN c.eligible_producers = 1 THEN 'measured'
    WHEN c.eligible_producers > 1 THEN 'ambiguous' ELSE 'unknown' END AS status,
  COALESCE(c.eligible_producers, 0) AS eligible_producers
FROM requested p CROSS JOIN families f
LEFT JOIN candidates c ON c.device_id = p.device_id AND c.interface = p.interface
  AND c.direction = f.direction AND c.family = f.family AND c.candidate_rank = 1
ORDER BY p.device_id, p.interface, f.direction, f.family"#
    );
    Ok(TranslateResponse {
        read_model: None,
        sql,
        params,
        pagination: PaginationMeta {
            limit: Some((request.pairs.len() * GNMI_FAMILY_COUNT) as i64),
            ..Default::default()
        },
        viz: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    fn request() -> InterfaceRateRequest {
        let since = Utc.with_ymd_and_hms(2001, 2, 3, 4, 5, 0).unwrap();
        InterfaceRateRequest {
            pairs: vec![InterfacePair {
                device_id: "sr:rate-alpha".into(),
                if_index: 7,
            }],
            since,
            until: since + Duration::minutes(1),
            fresh_after: since + Duration::seconds(30),
        }
    }

    // Request limits protect a native entry point before it compiles SQL. Rate
    // semantics are owned by InterfaceRatesDbTest, which executes this compiler.
    #[test]
    fn public_compiler_rejects_unbounded_and_incoherent_requests() {
        let config = AppConfig::embedded("postgres://unused/db".into());
        let valid = request();
        let mut invalid = vec![];
        let mut empty = valid.clone();
        empty.pairs.clear();
        invalid.push(empty);
        let mut duplicate = valid.clone();
        duplicate.pairs.push(valid.pairs[0].clone());
        invalid.push(duplicate);
        let mut count = valid.clone();
        count.pairs = (0..=MAX_PAIRS)
            .map(|i| InterfacePair {
                device_id: format!("sr:rate-{i}"),
                if_index: 1,
            })
            .collect();
        invalid.push(count);
        let mut bytes = valid.clone();
        bytes.pairs[0].device_id = "x".repeat(MAX_REQUEST_BYTES);
        invalid.push(bytes);
        let mut index = valid.clone();
        index.pairs[0].if_index = 0;
        invalid.push(index);
        let mut range = valid.clone();
        range.until = range.since + Duration::hours(2);
        invalid.push(range);
        let mut freshness = valid;
        freshness.fresh_after = freshness.until + Duration::seconds(1);
        invalid.push(freshness);
        for request in invalid {
            assert!(translate_interface_rates(&config, request, None).is_err());
        }
    }

    #[test]
    fn total_budget_preserves_long_exact_identities_and_backend_binding() {
        let config = AppConfig::embedded("postgres://unused/db".into());
        let mut request = request();
        request.pairs[0].device_id = format!("sr:{}'\\tail", "x".repeat(8_192));
        let compiled = translate_interface_rates(&config, request.clone(), None).unwrap();
        let BindParam::TextArray(ids) = &compiled.params[0] else {
            panic!("expected identity binds")
        };
        assert_eq!(ids, &[request.pairs[0].device_id.clone()]);
        assert_eq!(compiled.pagination.limit, Some(10));
        for mode in ["starrocks", "starrocks_raw"] {
            let compiled = translate_interface_rates(&config, request.clone(), Some(mode)).unwrap();
            assert!(compiled.params.is_empty());
            assert_eq!(compiled.pagination.limit, Some(10));
        }
        assert!(translate_interface_rates(&config, request, Some("unrecognized")).is_err());
    }

    #[test]
    fn gnmi_interface_rates_preserve_slash_keys_and_suppress_discontinuities() {
        let config = AppConfig::embedded("postgres://unused/db".into());
        let since = Utc.with_ymd_and_hms(2026, 2, 3, 4, 5, 0).unwrap();
        let req = GnmiInterfaceRateRequest {
            pairs: vec![
                GnmiInterfacePair {
                    device_id: "sr:gnmi-router-01".into(),
                    interface: "Ethernet1/1".into(),
                },
                GnmiInterfacePair {
                    device_id: "sr:gnmi-router-01".into(),
                    interface: "port/1".into(),
                },
            ],
            since,
            until: since + Duration::minutes(1),
            fresh_after: since + Duration::seconds(30),
        };

        let pg = translate_gnmi_interface_rates(&config, req.clone(), None).expect("pg gnmi rates");
        assert_eq!(pg.pagination.limit, Some(4));
        assert!(pg.sql.contains("t.tags->>'interface' = p.interface"));
        assert!(!pg.sql.contains("if_index"), "must not invent if_index");
        assert!(pg.sql.contains("THEN 8.0 ELSE 1.0 END"));
        assert!(pg.sql.contains("value < previous_value THEN NULL"));
        assert!(
            pg.sql
                .contains("series_key IS DISTINCT FROM previous_series_key THEN NULL")
        );
        assert!(!pg.sql.contains("4294967296"));
        let BindParam::TextArray(ifaces) = &pg.params[1] else {
            panic!("expected interface text array bind");
        };
        assert_eq!(ifaces, &["Ethernet1/1", "port/1"]);

        for mode in ["starrocks", "starrocks_raw"] {
            let sr =
                translate_gnmi_interface_rates(&config, req.clone(), Some(mode)).expect("sr rates");
            assert!(sr.params.is_empty());
            assert_eq!(sr.pagination.limit, Some(4));
            assert!(
                sr.sql
                    .contains(r#"get_json_string(t.tags, '$."interface"')"#)
            );
            assert!(sr.sql.contains("'Ethernet1/1' AS interface"));
            assert!(sr.sql.contains("'port/1' AS interface"));
            assert!(!sr.sql.contains("if_index"), "must not invent if_index");
            assert!(
                sr.sql
                    .contains("NOT (series_key <=> previous_series_key) THEN NULL")
            );
            assert!(sr.sql.contains("value < previous_value THEN NULL"));
            assert!(!sr.sql.contains("4294967296"));
        }

        for bad_iface in ["", " Ethernet1/1", "port/1 ", "bad\0iface"] {
            let mut bad = req.clone();
            bad.pairs[0].interface = bad_iface.into();
            assert!(
                translate_gnmi_interface_rates(&config, bad, None).is_err(),
                "expected rejection for invalid interface {bad_iface:?}"
            );
        }
    }
}
