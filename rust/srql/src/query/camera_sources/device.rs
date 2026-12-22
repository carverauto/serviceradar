//! Conditions on the camera's owning device: the caller's camera scope, and the
//! `group`, `tags.<key>`, `region` and `model` filters.
//!
//! Each is a subquery on `cs.device_uid`, answered by the primary key of
//! `ocsf_devices` or the `(device_uid, device_group_id)` and `device_group_id`
//! indexes of `device_group_memberships`, so none of them scans a table per camera.

use super::super::BindParam;
use crate::{
    config::CameraScope,
    error::{Result, ServiceError},
    parser::{Filter, FilterOp, FilterValue},
};

pub(super) const REGION_SQL: &str =
    "(SELECT d.region FROM platform.ocsf_devices AS d WHERE d.uid = cs.device_uid)";
pub(super) const MODEL_SQL: &str =
    "(SELECT d.model FROM platform.ocsf_devices AS d WHERE d.uid = cs.device_uid)";
pub(super) const TAG_SQL: &str =
    "(SELECT d.tags ->> ?::text FROM platform.ocsf_devices AS d WHERE d.uid = cs.device_uid)";

/// The caller's scope as a condition on `cs`, or `None` when every camera is
/// visible. A query that arrives without a scope is refused, never run unscoped.
pub(super) fn scope_condition(
    scope: Option<&CameraScope>,
    binds: &mut Vec<BindParam>,
) -> Result<Option<String>> {
    match scope {
        None => Err(ServiceError::Forbidden(
            "camera_sources requires the caller's camera scope".into(),
        )),
        Some(CameraScope::All) => Ok(None),
        Some(CameraScope::DeviceGroups(ids)) => {
            binds.push(BindParam::TextArray(ids.clone()));
            Ok(Some(
                "EXISTS (SELECT 1 FROM platform.device_group_memberships AS granted \
                 WHERE granted.device_uid = cs.device_uid \
                 AND granted.device_group_id = ANY(?::text[]::uuid[]))"
                    .into(),
            ))
        }
    }
}

/// `group:<name or id>`: cameras whose device is in the group or any descendant,
/// through any of its memberships. `UNION` ends the walk even on a cycle.
pub(super) fn group_condition(filter: &Filter, binds: &mut Vec<BindParam>) -> Result<String> {
    let (matches, negate) = match filter.op {
        FilterOp::Eq | FilterOp::In | FilterOp::NotEq | FilterOp::NotIn => {
            let values = match &filter.value {
                FilterValue::Scalar(value) => vec![value.clone()],
                FilterValue::List(values) => values.clone(),
            };
            binds.push(BindParam::TextArray(values));
            (
                "ARRAY[g.id::text, g.name::text] && ?::text[]",
                matches!(filter.op, FilterOp::NotEq | FilterOp::NotIn),
            )
        }
        FilterOp::Like | FilterOp::NotLike => {
            binds.push(BindParam::Text(filter.value.as_scalar()?.to_string()));
            ("g.name ILIKE ?", matches!(filter.op, FilterOp::NotLike))
        }
        _ => {
            return Err(ServiceError::InvalidRequest(format!(
                "unsupported operator for camera_sources group filter: {:?}",
                filter.op
            )));
        }
    };
    let not = if negate { "NOT " } else { "" };
    Ok(format!(
        "{not}(cs.device_uid IN (\
         WITH RECURSIVE subtree(id) AS (\
         SELECT g.id FROM platform.device_groups AS g WHERE {matches} \
         UNION \
         SELECT child.id FROM platform.device_groups AS child \
         JOIN subtree ON child.parent_id = subtree.id) \
         SELECT m.device_uid FROM platform.device_group_memberships AS m \
         JOIN subtree ON subtree.id = m.device_group_id))"
    ))
}

/// Binds the key of a `tags.<key>` filter ahead of its value.
pub(super) fn bind_tag_key(key: &str, binds: &mut Vec<BindParam>) -> Result<()> {
    if key.trim().is_empty() {
        return Err(ServiceError::InvalidRequest(
            "camera_sources tag key cannot be empty".into(),
        ));
    }
    binds.push(BindParam::Text(key.to_string()));
    Ok(())
}
