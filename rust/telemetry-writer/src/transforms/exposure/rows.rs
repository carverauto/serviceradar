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

use crate::transforms::TransformOutcome;
use crate::transforms::events::{non_empty_trimmed, parse_timestamp_micros};

use super::{ExposureTransitionPayload, MAX_DEVICE_ORD};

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

pub(super) struct LifecycleRow {
    pub(super) device_ord: u64,
    pub(super) transition_seq: i64,
    pub(super) transition_xid: i64,
}

pub(super) struct FactRow {
    pub(super) device_ord: u64,
    pub(super) cve_ord: i64,
    pub(super) pkg_ord: i64,
    pub(super) transition_seq: i64,
}

pub(super) enum TransitionRow {
    Lifecycle(LifecycleRow),
    Fact(FactRow),
}

pub(super) fn parse_transition<'a>(
    p: &'a ExposureTransitionPayload<'a>,
) -> Result<TransitionRow, Invalid> {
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
    p.changed_at
        .as_deref()
        .and_then(parse_timestamp_micros)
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
        let (Some(retired_seq), Some(_)) = (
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
        p.retired_at
            .as_deref()
            .and_then(parse_timestamp_micros)
            .ok_or_else(|| invalid("invalid_retired_at", "retired_at timestamp required"))?;
        return Ok(TransitionRow::Lifecycle(LifecycleRow {
            device_ord,
            transition_seq,
            transition_xid,
        }));
    }

    let lifecycle_seq = p.device_lifecycle_seq.unwrap_or(0);
    if lifecycle_seq < 0 || lifecycle_seq >= transition_seq {
        return Err(invalid(
            "invalid_device_lifecycle_seq",
            format!("lifecycle_seq={lifecycle_seq} must be < transition_seq={transition_seq}"),
        ));
    }
    let (Some(cve_ord), Some(pkg_ord), Some(_)) = (
        p.cve_ord.filter(|&v| v > 0),
        p.pkg_ord.filter(|&v| v > 0),
        p.pkgver_ord.filter(|&v| v > 0),
    ) else {
        return Err(invalid(
            "invalid_fact_ordinals",
            "cve_ord, pkg_ord, pkgver_ord must be positive bigint",
        ));
    };
    match p.state.as_deref() {
        Some("active" | "resolved") => {}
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
    if !matches!(p.severity, None | Some(Value::Null | Value::String(_))) {
        return Err(invalid(
            "invalid_severity",
            "severity must be null or string",
        ));
    }
    Ok(TransitionRow::Fact(FactRow {
        device_ord,
        cve_ord,
        pkg_ord,
        transition_seq,
    }))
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

pub(super) enum DimensionRow {
    Cve { cve_ord: i64, seq: i64 },
    Package { pkgver_ord: i64, seq: i64 },
}

pub(super) fn parse_dimension<'a>(
    p: &'a ExposureDimensionPayload<'a>,
) -> Result<DimensionRow, Invalid> {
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
    p.updated_at
        .as_deref()
        .and_then(parse_timestamp_micros)
        .ok_or_else(|| invalid("invalid_updated_at", "updated_at timestamp required"))?;
    match p.dimension.as_deref() {
        Some("cve") => {
            let (Some(cve_ord), Some(_)) = (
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
            Ok(DimensionRow::Cve { cve_ord, seq })
        }
        Some("package") => {
            let (Some(pkgver_ord), Some(_), Some(_), Some(_), Some(_)) = (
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
            Ok(DimensionRow::Package { pkgver_ord, seq })
        }
        other => Err(invalid(
            "invalid_dimension_kind",
            format!("expected cve|package, got {other:?}"),
        )),
    }
}
