//! `stats:"count() as <alias> [by <field>, ...]"` for `in:camera_sources`, over
//! exactly the cameras the row query would list.

use super::{
    AVAILABILITY_STATUS_SQL, LIFECYCLE_STATE_SQL,
    device::{MODEL_SQL, REGION_SQL},
};
use crate::{
    error::{Result, ServiceError},
    parser::{OrderClause, OrderDirection},
};

const FORM: &str = "camera_sources stats must be of the form 'count() as alias [by field, ...]'";

#[derive(Debug)]
pub(super) struct StatsSpec {
    alias: String,
    /// Response key and SQL expression of each group field.
    groups: Vec<(&'static str, &'static str)>,
}

impl StatsSpec {
    pub(super) fn parse(raw: &str) -> Result<Self> {
        let invalid = || ServiceError::InvalidRequest(FORM.into());
        let tokens: Vec<&str> = raw.split_whitespace().collect();
        let [count, as_kw, alias, rest @ ..] = tokens.as_slice() else {
            return Err(invalid());
        };
        if !count.eq_ignore_ascii_case("count()") || !as_kw.eq_ignore_ascii_case("as") {
            return Err(invalid());
        }

        let alias = alias.trim_matches(['"', '\'']).to_ascii_lowercase();
        if alias.is_empty()
            || alias
                .chars()
                .any(|ch| !ch.is_ascii_alphanumeric() && ch != '_')
        {
            return Err(ServiceError::InvalidRequest(
                "stats alias must be alphanumeric".into(),
            ));
        }

        let groups = match rest {
            [] => Vec::new(),
            [by, fields @ ..] if by.eq_ignore_ascii_case("by") && !fields.is_empty() => fields
                .join(" ")
                .split(',')
                .map(|field| group_field(field.trim()))
                .collect::<Result<_>>()?,
            _ => return Err(invalid()),
        };
        for (index, (key, _)) in groups.iter().enumerate() {
            if *key == alias {
                return Err(ServiceError::InvalidRequest(format!(
                    "stats alias '{alias}' is also a group field"
                )));
            }
            if groups[..index].iter().any(|(earlier, _)| earlier == key) {
                return Err(ServiceError::InvalidRequest(format!(
                    "stats group field '{key}' is listed twice"
                )));
            }
        }
        Ok(Self { alias, groups })
    }

    /// The aggregate over `where_sql`. Groups are paged, so this binds a limit
    /// and offset last, as the row query does. `order` may name the count
    /// alias or a group field; the group columns always break ties.
    pub(super) fn sql(&self, where_sql: &str, order: &[OrderClause]) -> Result<String> {
        let columns: String = self
            .groups
            .iter()
            .enumerate()
            .map(|(index, (_, expr))| format!("{expr} AS g{index}, "))
            .collect();
        let pairs: String = self
            .groups
            .iter()
            .enumerate()
            .map(|(index, (key, _))| format!("'{key}', g{index}, "))
            .collect();
        let positions: Vec<String> = (1..=self.groups.len()).map(|n| n.to_string()).collect();
        let group_by = if positions.is_empty() {
            String::new()
        } else {
            format!(" GROUP BY {}", positions.join(", "))
        };
        let mut sort = if order.is_empty() {
            vec!["n DESC".to_string()]
        } else {
            order
                .iter()
                .map(|clause| self.sort_term(clause))
                .collect::<Result<_>>()?
        };
        sort.extend((0..self.groups.len()).map(|index| format!("g{index}")));

        Ok(format!(
            "SELECT jsonb_build_object({pairs}'{alias}', n) AS payload FROM (\
             SELECT {columns}COUNT(*) AS n FROM platform.camera_sources AS cs\
             {where_sql}{group_by}) AS counted ORDER BY {sort} LIMIT ? OFFSET ?",
            alias = self.alias,
            sort = sort.join(", ")
        ))
    }

    fn sort_term(&self, clause: &OrderClause) -> Result<String> {
        let field = clause.field.as_str();
        let column = if field.eq_ignore_ascii_case(&self.alias) {
            Some("n".to_string())
        } else {
            group_field(field).ok().and_then(|(key, _)| {
                self.groups
                    .iter()
                    .position(|(group, _)| *group == key)
                    .map(|index| format!("g{index}"))
            })
        };
        let column = column.ok_or_else(|| {
            ServiceError::InvalidRequest(format!(
                "camera_sources stats can only sort by '{}' or a group field, not '{field}'",
                self.alias
            ))
        })?;
        let dir = match clause.direction {
            OrderDirection::Asc => "ASC",
            OrderDirection::Desc => "DESC",
        };
        Ok(format!("{column} {dir}"))
    }
}

fn group_field(field: &str) -> Result<(&'static str, &'static str)> {
    match field {
        "vendor" => Ok(("vendor", "cs.vendor")),
        "device_uid" => Ok(("device_uid", "cs.device_uid")),
        "availability_status" | "availability" | "status" => {
            Ok(("availability_status", AVAILABILITY_STATUS_SQL))
        }
        "lifecycle_state" | "lifecycle" => Ok(("lifecycle_state", LIFECYCLE_STATE_SQL)),
        "assigned_agent_id" | "agent_id" => Ok(("assigned_agent_id", "cs.assigned_agent_id")),
        "region" => Ok(("region", REGION_SQL)),
        "model" => Ok(("model", MODEL_SQL)),
        "tags.site" => Ok((
            "tags.site",
            "COALESCE((SELECT d.tags ->> 'site' FROM platform.ocsf_devices AS d WHERE d.uid = cs.device_uid), 'Unknown')",
        )),
        other => Err(ServiceError::InvalidRequest(format!(
            "unsupported stats group field for camera_sources: '{other}'"
        ))),
    }
}
