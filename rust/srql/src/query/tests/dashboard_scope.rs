use super::*;

#[test]
fn every_dashboards_entity_name_is_refused_without_a_dashboard_scope() {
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
