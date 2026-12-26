// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Validated exposure rows shared by the live and retained-snapshot paths.

use std::borrow::Cow;

use serde::Deserialize;
use serde_json::Value;

use crate::arena::{RowError, TableRowSink};
use crate::transforms::TransformOutcome;
use crate::transforms::events::{non_empty_trimmed, parse_timestamp_micros};

use super::{ExposureTransitionPayload, MAX_DEVICE_ORD, severity_rank, truncate_to_second_micros};

pub(super) type Invalid = (&'static str, String);

pub(super) fn dead_letter((reason, detail): Invalid) -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: reason.to_owned(),
        detail,
    }
}

fn invalid(reason: &'static str, detail: impl Into<String>) -> Invalid {
    (reason, detail.into())
}

fn second_micros(raw: Option<&str>) -> Option<i64> {
    raw.and_then(parse_timestamp_micros)
        .map(truncate_to_second_micros)
}

pub(super) struct LifecycleRow {
    pub(super) device_ord: u64,
    pub(super) transition_seq: i64,
    pub(super) transition_xid: i64,
    pub(super) state: i32,
    pub(super) updated_at_us: i64,
    pub(super) retired_seq: i64,
    pub(super) retired_xid: i64,
    pub(super) retired_at_us: i64,
}

pub(super) struct FactRow<'a> {
    pub(super) device_ord: u64,
    pub(super) cve_ord: i64,
    pub(super) pkg_ord: i64,
    pub(super) pkgver_ord: i64,
    pub(super) state: i32,
    pub(super) source_scope: Option<&'a str>,
    pub(super) severity_rank: Option<i32>,
    pub(super) cvss_score: Option<f64>,
    pub(super) kev: Option<bool>,
    pub(super) exploit_available: Option<bool>,
    pub(super) fix_available: Option<bool>,
    pub(super) first_exposed_us: Option<i64>,
    pub(super) resolved_us: Option<i64>,
    pub(super) updated_at_us: i64,
    pub(super) transition_seq: i64,
    pub(super) transition_xid: i64,
    pub(super) lifecycle_seq: i64,
}

pub(super) enum TransitionRow<'a> {
    Lifecycle(LifecycleRow),
    Fact(FactRow<'a>),
}

pub(super) fn parse_transition<'a>(
    p: &'a ExposureTransitionPayload<'a>,
) -> Result<TransitionRow<'a>, Invalid> {
    if p.schema_version != Some(1) {
        return Err(invalid(
            "unsupported_schema_version",
            format!("expected schema_version=1, got {:?}", p.schema_version),
        ));
    }
    let device_ord = p
        .device_ord
        .ok_or_else(|| invalid("invalid_device_ord", "device_ord required"))?;
    if device_ord == 0 || device_ord > MAX_DEVICE_ORD {
        return Err(invalid(
            "invalid_device_ord",
            format!("device_ord out of range: {device_ord}"),
        ));
    }
    let changed_at_us = second_micros(p.changed_at.as_deref())
        .ok_or_else(|| invalid("invalid_changed_at", "changed_at timestamp required"))?;
    let (Some(transition_seq), Some(transition_xid)) = (
        p.transition_seq.filter(|&v| v > 0),
        p.transition_xid.filter(|&v| v > 0),
    ) else {
        return Err(invalid(
            "invalid_transition_sequence",
            "transition_seq and transition_xid must be positive bigint",
        ));
    };

    if let Some(kind @ ("device_retired" | "device_restored")) = p.event_type.as_deref() {
        let is_retired = kind == "device_retired";
        let (Some(retired_seq), Some(retired_xid)) = (
            p.retired_seq.filter(|&v| v > 0),
            p.retired_xid.filter(|&v| v > 0),
        ) else {
            return Err(invalid(
                "invalid_lifecycle_sequence",
                "retired_seq and retired_xid required",
            ));
        };
        let expected_state = if is_retired { "retired" } else { "live" };
        let seq_ok = if is_retired {
            retired_seq == transition_seq
        } else {
            retired_seq < transition_seq
        };
        if p.device_lifecycle_seq != Some(transition_seq)
            || !seq_ok
            || p.state.as_deref() != Some(expected_state)
        {
            return Err(invalid(
                "invalid_lifecycle_invariant",
                format!(
                    "event_type={kind} transition_seq={transition_seq} retired_seq={retired_seq} lifecycle_seq={:?} state={:?}",
                    p.device_lifecycle_seq, p.state
                ),
            ));
        }
        let retired_at_us = second_micros(p.retired_at.as_deref())
            .ok_or_else(|| invalid("invalid_retired_at", "retired_at timestamp required"))?;
        return Ok(TransitionRow::Lifecycle(LifecycleRow {
            device_ord,
            transition_seq,
            transition_xid,
            state: if is_retired { 2 } else { 1 },
            updated_at_us: changed_at_us,
            retired_seq,
            retired_xid,
            retired_at_us,
        }));
    }

    let lifecycle_seq = p.device_lifecycle_seq.unwrap_or(0);
    if lifecycle_seq < 0 || lifecycle_seq >= transition_seq {
        return Err(invalid(
            "invalid_device_lifecycle_seq",
            format!("lifecycle_seq={lifecycle_seq} must be < transition_seq={transition_seq}"),
        ));
    }
    let (Some(cve_ord), Some(pkg_ord), Some(pkgver_ord)) = (
        p.cve_ord.filter(|&v| v > 0),
        p.pkg_ord.filter(|&v| v > 0),
        p.pkgver_ord.filter(|&v| v > 0),
    ) else {
        return Err(invalid(
            "invalid_fact_ordinals",
            "cve_ord, pkg_ord, pkgver_ord must be positive bigint",
        ));
    };
    let state = match p.state.as_deref() {
        Some("active") => 1,
        Some("resolved") => 0,
        other => {
            return Err(invalid(
                "invalid_fact_state",
                format!("expected active|resolved, got {other:?}"),
            ));
        }
    };
    if p.source_scope.as_deref().is_some_and(|s| s.len() > 32) {
        return Err(invalid(
            "invalid_source_scope",
            "source_scope exceeds 32 bytes",
        ));
    }
    if let Some(score) = p.cvss_score
        && !(0.0..=10.0).contains(&score)
    {
        return Err(invalid(
            "invalid_cvss_score",
            format!("cvss_score out of [0, 10]: {score}"),
        ));
    }
    let severity_rank = match p.severity.as_ref() {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => severity_rank(Some(s.as_str())),
        Some(_) => {
            return Err(invalid(
                "invalid_severity",
                "severity must be null or string",
            ));
        }
    };
    Ok(TransitionRow::Fact(FactRow {
        device_ord,
        cve_ord,
        pkg_ord,
        pkgver_ord,
        state,
        source_scope: p.source_scope.as_deref(),
        severity_rank,
        cvss_score: p.cvss_score,
        kev: p.kev,
        exploit_available: p.exploit_available,
        fix_available: p.fix_available,
        first_exposed_us: second_micros(p.first_exposed_at.as_deref()),
        resolved_us: second_micros(p.resolved_at.as_deref()),
        updated_at_us: changed_at_us,
        transition_seq,
        transition_xid,
        lifecycle_seq,
    }))
}

pub(super) fn write_lifecycle(
    sink: &mut TableRowSink,
    msg_idx: u32,
    r: &LifecycleRow,
) -> Result<(), RowError> {
    sink.begin_row(msg_idx);
    sink.push_u64(r.device_ord);
    sink.push_i64(r.transition_seq);
    sink.push_i64(r.transition_xid);
    sink.push_i32(r.state);
    sink.push_timestamp_micros(r.updated_at_us);
    sink.push_i64(r.retired_seq);
    sink.push_i64(r.retired_xid);
    sink.push_timestamp_micros(r.retired_at_us);
    sink.end_row()
}

pub(super) fn write_fact(
    sink: &mut TableRowSink,
    msg_idx: u32,
    r: &FactRow<'_>,
    snapshot_generation: i64,
) -> Result<(), RowError> {
    sink.begin_row(msg_idx);
    sink.push_u64(r.device_ord);
    sink.push_i64(r.cve_ord);
    sink.push_i64(r.pkg_ord);
    sink.push_i64(r.pkgver_ord);
    sink.push_i32(r.state);
    sink.push_opt_str(r.source_scope);
    sink.push_opt_i32(r.severity_rank);
    sink.push_opt_f64(r.cvss_score);
    sink.push_opt_bool(r.kev);
    sink.push_opt_bool(r.exploit_available);
    sink.push_opt_bool(r.fix_available);
    sink.push_opt_timestamp_micros(r.first_exposed_us);
    sink.push_opt_timestamp_micros(r.resolved_us);
    sink.push_timestamp_micros(r.updated_at_us);
    sink.push_i64(r.transition_seq);
    sink.push_i64(r.transition_xid);
    sink.push_i64(snapshot_generation);
    sink.push_i64(r.lifecycle_seq);
    sink.push_bool(false);
    sink.end_row()
}

#[derive(Deserialize)]
pub(super) struct ExposureDimensionPayload<'a> {
    #[serde(default)]
    schema_version: Option<u32>,
    #[serde(borrow, default)]
    dimension: Option<Cow<'a, str>>,
    #[serde(default)]
    transition_seq: Option<i64>,
    #[serde(borrow, default)]
    updated_at: Option<Cow<'a, str>>,
    #[serde(default)]
    cve_ord: Option<i64>,
    #[serde(borrow, default)]
    cve_id: Option<Cow<'a, str>>,
    #[serde(default)]
    epss_score: Option<f64>,
    #[serde(default)]
    pkgver_ord: Option<i64>,
    #[serde(default)]
    pkg_ord: Option<i64>,
    #[serde(borrow, default)]
    package_identity_key: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    package_name: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    installed_version: Option<Cow<'a, str>>,
}

pub(super) enum DimensionRow<'a> {
    Cve {
        cve_ord: i64,
        cve_id: &'a str,
        epss_score: Option<f64>,
        updated_at_us: i64,
        seq: i64,
    },
    Package {
        pkgver_ord: i64,
        pkg_ord: i64,
        identity_key: &'a str,
        name: &'a str,
        version: &'a str,
        updated_at_us: i64,
        seq: i64,
    },
}

pub(super) fn parse_dimension<'a>(
    p: &'a ExposureDimensionPayload<'a>,
) -> Result<DimensionRow<'a>, Invalid> {
    if p.schema_version != Some(1) {
        return Err(invalid(
            "unsupported_schema_version",
            format!("expected schema_version=1, got {:?}", p.schema_version),
        ));
    }
    let seq = p
        .transition_seq
        .filter(|&v| v > 0)
        .ok_or_else(|| invalid("invalid_transition_seq", "positive transition_seq required"))?;
    let updated_at_us = second_micros(p.updated_at.as_deref())
        .ok_or_else(|| invalid("invalid_updated_at", "updated_at timestamp required"))?;
    match p.dimension.as_deref() {
        Some("cve") => {
            let (Some(cve_ord), Some(cve_id)) = (
                p.cve_ord.filter(|&v| v > 0),
                p.cve_id
                    .as_deref()
                    .filter(|s| !s.is_empty() && s.len() <= 512),
            ) else {
                return Err(invalid(
                    "invalid_cve_dimension",
                    "cve_ord and cve_id (1..=512 bytes) required",
                ));
            };
            if let Some(score) = p.epss_score
                && !(0.0..=1.0).contains(&score)
            {
                return Err(invalid(
                    "invalid_epss_score",
                    format!("epss_score out of [0, 1]: {score}"),
                ));
            }
            Ok(DimensionRow::Cve {
                cve_ord,
                cve_id,
                epss_score: p.epss_score,
                updated_at_us,
                seq,
            })
        }
        Some("package") => {
            let (Some(pkgver_ord), Some(pkg_ord), Some(identity_key), Some(name), Some(version)) = (
                p.pkgver_ord.filter(|&v| v > 0),
                p.pkg_ord.filter(|&v| v > 0),
                non_empty_trimmed(p.package_identity_key.as_deref()),
                non_empty_trimmed(p.package_name.as_deref()),
                p.installed_version.as_deref(),
            ) else {
                return Err(invalid(
                    "invalid_package_dimension",
                    "pkgver_ord, pkg_ord, package_identity_key, package_name, installed_version required",
                ));
            };
            Ok(DimensionRow::Package {
                pkgver_ord,
                pkg_ord,
                identity_key,
                name,
                version,
                updated_at_us,
                seq,
            })
        }
        other => Err(invalid(
            "invalid_dimension_kind",
            format!("expected cve|package, got {other:?}"),
        )),
    }
}

pub(super) fn write_dimension(
    sink: &mut TableRowSink,
    msg_idx: u32,
    row: &DimensionRow<'_>,
) -> Result<(), RowError> {
    sink.begin_row(msg_idx);
    match *row {
        DimensionRow::Cve {
            cve_ord,
            cve_id,
            epss_score,
            updated_at_us,
            seq,
        } => {
            sink.push_i64(cve_ord);
            sink.push_str(cve_id);
            sink.push_opt_f64(epss_score);
            sink.push_timestamp_micros(updated_at_us);
            sink.push_i64(seq);
        }
        DimensionRow::Package {
            pkgver_ord,
            pkg_ord,
            identity_key,
            name,
            version,
            updated_at_us,
            seq,
        } => {
            sink.push_i64(pkgver_ord);
            sink.push_i64(pkg_ord);
            sink.push_str(identity_key);
            sink.push_str(name);
            sink.push_str(version);
            sink.push_timestamp_micros(updated_at_us);
            sink.push_i64(seq);
        }
    }
    sink.end_row()
}
