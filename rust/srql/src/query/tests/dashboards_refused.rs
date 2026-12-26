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
