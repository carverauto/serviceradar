use super::*;

#[test]
fn no_dashboards_entity_name_is_translated() {
    for entity in [
        "dashboards",
        "dashboard",
        "authored_dashboards",
        "authored_dashboard",
    ] {
        for query in [
            format!("in:{entity} limit:5"),
            format!("in:{entity} title:%synthetic% sort:title:asc"),
        ] {
            let result = translate_request(&test_config(), request_for(&query));
            assert!(
                matches!(result, Err(ServiceError::Forbidden(_))),
                "{query}: {result:?}"
            );
        }
    }
}

#[test]
fn bucketed_dashboards_queries_are_refused() {
    for entity in [
        "dashboards",
        "dashboard",
        "authored_dashboards",
        "authored_dashboard",
    ] {
        let query = format!("in:{entity} bucket:5m agg:avg");
        let result = translate_request(&test_config(), request_for(&query));
        assert!(
            matches!(result, Err(ServiceError::Forbidden(_))),
            "{query}: {result:?}"
        );
    }
}

#[test]
fn starrocks_mode_dashboards_queries_are_refused() {
    for mode in ["starrocks", "starrocks_raw"] {
        let mut request = request_for("in:dashboards limit:5");
        request.mode = Some(mode.to_string());
        let result = translate_request(&test_config(), request);
        assert!(
            matches!(result, Err(ServiceError::Forbidden(_))),
            "{mode}: {result:?}"
        );
    }
}
