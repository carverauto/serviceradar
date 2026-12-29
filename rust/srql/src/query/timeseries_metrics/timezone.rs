//! Validate profile timezones for both SQL dialects.

use crate::{error::Result, query::QueryPlan};
use std::path::Path;

pub(super) const DEFAULT_PROFILE_TIMEZONE: &str = "Etc/UTC";
const ZONEINFO_DIRS: &[&str] = &[
    "/usr/share/zoneinfo",
    "/usr/share/lib/zoneinfo",
    "/etc/zoneinfo",
];

pub(super) fn profile_timezone(plan: &QueryPlan) -> Result<String> {
    let timezone = plan
        .filters
        .iter()
        .find(|filter| filter.field.eq_ignore_ascii_case("timezone"))
        .map(|filter| filter.value.as_scalar())
        .transpose()?
        .map(normalize_profile_timezone)
        .unwrap_or_else(|| DEFAULT_PROFILE_TIMEZONE.to_string());

    Ok(timezone)
}

pub(crate) fn normalize_profile_timezone(timezone: &str) -> String {
    let timezone = timezone.trim();

    if timezone == "UTC" || timezone == DEFAULT_PROFILE_TIMEZONE {
        return DEFAULT_PROFILE_TIMEZONE.to_string();
    }

    if safe_profile_timezone(timezone) && zoneinfo_timezone(timezone) {
        timezone.to_string()
    } else {
        DEFAULT_PROFILE_TIMEZONE.to_string()
    }
}

fn safe_profile_timezone(timezone: &str) -> bool {
    if timezone.is_empty()
        || timezone.len() > 128
        || timezone.starts_with('/')
        || timezone.ends_with('/')
    {
        return false;
    }

    timezone.split('/').all(|part| {
        !part.is_empty()
            && part != "."
            && part != ".."
            && part
                .chars()
                .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '_' | '-' | '+' | '.'))
    })
}

fn zoneinfo_timezone(timezone: &str) -> bool {
    ZONEINFO_DIRS
        .iter()
        .any(|dir| Path::new(dir).join(timezone).is_file())
}
