use super::*;
use std::sync::Arc;

const DASHBOARD_ENTITIES: [&str; 4] = [
    "dashboards",
    "dashboard",
    "authored_dashboards",
    "authored_dashboard",
];

#[test]
fn all_dashboards_entity_names_still_parse_without_viz_metadata() {
    for entity in DASHBOARD_ENTITIES {
        let query = format!("in:{entity} limit:5");
        let ast = parser::parse(&query).expect("dashboards entity names must still parse");
        assert_eq!(ast.entity, Entity::Dashboards, "{query}");

        let plan = build_query_plan(&test_config(), &request_for(&query), ast)
            .expect("plan should build for parsed dashboards AST");
        assert!(
            viz::meta_for_plan(&plan).is_none(),
            "dashboards must not expose SRQL viz metadata for {query}"
        );
    }
}

#[test]
fn no_dashboards_entity_name_is_translated() {
    for entity in DASHBOARD_ENTITIES {
        for query in [
            format!("in:{entity} limit:5"),
            format!("in:{entity} title:%synthetic% sort:title:asc"),
            format!("IN:\"{entity}\" limit:5"),
            format!("in:devices in:{entity} limit:5"),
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
    for entity in DASHBOARD_ENTITIES {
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
    for entity in DASHBOARD_ENTITIES {
        for mode in ["starrocks", "starrocks_raw"] {
            let mut request = request_for(&format!("in:{entity} limit:5"));
            request.mode = Some(mode.to_string());
            let result = translate_request(&test_config(), request);
            assert!(
                matches!(result, Err(ServiceError::Forbidden(_))),
                "{entity} ({mode}): {result:?}"
            );
        }
    }
}

#[test]
fn dashboards_refusal_precedes_planner_validation() {
    for entity in DASHBOARD_ENTITIES {
        let other_query = format!("in:{entity} stats:count() as total by title other:true");
        let other_result = translate_request(&test_config(), request_for(&other_query));
        assert!(
            matches!(other_result, Err(ServiceError::Forbidden(_))),
            "{other_query}: {other_result:?}"
        );

        let mut bad_cursor = request_for(&format!("in:{entity} limit:5"));
        bad_cursor.cursor = Some("not-a-valid-cursor".to_string());
        let cursor_result = translate_request(&test_config(), bad_cursor);
        assert!(
            matches!(cursor_result, Err(ServiceError::Forbidden(_))),
            "{entity} bad cursor: {cursor_result:?}"
        );
    }
}

#[tokio::test]
async fn query_engine_execute_query_refuses_dashboards_before_db_pool() {
    let url = "postgres://unused@127.0.0.1:1/db".to_string();
    let engine = QueryEngine::new(
        crate::db::lazy_test_pool(&url),
        Arc::new(AppConfig::embedded(url)),
    );

    for entity in DASHBOARD_ENTITIES {
        let cases = [
            request_for(&format!("in:{entity} limit:5")),
            request_for(&format!("in:{entity} bucket:5m agg:avg")),
            QueryRequest {
                query: format!("in:{entity} stats:count() as total by title other:true"),
                limit: None,
                cursor: Some("not-a-valid-cursor".to_string()),
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            },
        ];

        for request in cases {
            let query = request.query.clone();
            let result = engine.execute_query(request).await;
            assert!(
                matches!(result, Err(ServiceError::Forbidden(_))),
                "{query}: {result:?}"
            );
        }
    }
}
