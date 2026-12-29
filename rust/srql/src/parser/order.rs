use crate::parser::{OrderClause, OrderDirection};

use super::filters::normalize_field_name;

pub(super) fn is_valid_timestamp_order(raw: &str) -> bool {
    let mut parts = raw.trim().split(':');
    let Some(field) = parts.next() else {
        return false;
    };
    if !field.trim().eq_ignore_ascii_case("timestamp") {
        return false;
    }
    match (parts.next(), parts.next()) {
        (None, None) => true,
        (Some(dir), None) => dir.eq_ignore_ascii_case("asc") || dir.eq_ignore_ascii_case("desc"),
        _ => false,
    }
}

pub(super) fn parse_order(raw: &str) -> Vec<OrderClause> {
    raw.split(',')
        .filter_map(|segment| {
            let trimmed = segment.trim();
            if trimmed.is_empty() {
                return None;
            }

            let mut parts = trimmed.splitn(3, ':');
            let field = normalize_field_name(parts.next()?.trim());
            let direction = parts
                .next()
                .map(|dir| match dir.to_lowercase().as_str() {
                    "asc" => OrderDirection::Asc,
                    "desc" => OrderDirection::Desc,
                    _ => OrderDirection::Desc,
                })
                .unwrap_or(OrderDirection::Desc);

            Some(OrderClause { field, direction })
        })
        .collect()
}
