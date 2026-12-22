//! The queries of the mobile apps, from the file both apps test against. An app cannot
//! run SRQL itself, so this is where a query that the server refuses shows up.

use super::*;
use crate::config::{CameraScope, TraceLayout, TraceSummaryRead};
use serde::Deserialize;

#[derive(Deserialize)]
struct MobileQuery {
    id: String,
    search: Option<String>,
    scope: Option<Scope>,
    text: String,
}

#[derive(Deserialize)]
struct Scope {
    key: String,
    values: Vec<String>,
}

fn mobile_queries() -> Vec<MobileQuery> {
    serde_json::from_str(include_str!(
        "../../../../../contracts/mobile/queries.json"
    ))
    .expect("queries.json")
}

/// The stores that serve the entity: `None` is PostgreSQL.
fn stores(entity: &Entity) -> &'static [Option<&'static str>] {
    match entity {
        Entity::Devices | Entity::Alerts | Entity::Interfaces | Entity::CameraSources => &[None],
        Entity::Flows => &[Some("starrocks")],
        _ => &[None, Some("starrocks")],
    }
}

#[test]
fn every_mobile_query_compiles_for_each_store_that_serves_it() {
    let config = AppConfig {
        trace_summary_read: Some(TraceSummaryRead {
            horizon_seconds: 4 * 3600,
            layout: TraceLayout::Partitioned,
        }),
        // Cameras are refused without the caller's scope, which the server adds.
        camera_scope: Some(CameraScope::All),
        ..test_config()
    };

    for MobileQuery { id, text, .. } in mobile_queries() {
        let ast = parser::parse(&text).unwrap_or_else(|err| panic!("{id}: {err}"));

        for store in stores(&ast.entity) {
            let request = QueryRequest {
                mode: store.map(str::to_string),
                ..request_for(&text)
            };
            let translated = translate_request(&config, request)
                .unwrap_or_else(|err| panic!("{id} on {store:?}: {err}"));
            assert!(!translated.sql.is_empty(), "{id} on {store:?}");
        }
    }
}

#[test]
fn text_that_a_mobile_app_quotes_reaches_the_filter_unchanged() {
    for query in mobile_queries() {
        let filters = parser::parse(&query.text).expect("parse").filters;
        let values = |filter: &crate::parser::Filter| match &filter.value {
            FilterValue::Scalar(value) => vec![value.clone()],
            FilterValue::List(values) => values.clone(),
        };

        if let Some(search) = &query.search {
            assert!(
                filters.iter().any(|filter| {
                    values(filter)
                        .iter()
                        .any(|value| value == search || value == &format!("%{search}%"))
                }),
                "{}: {filters:?}",
                query.id
            );
        }
        if let Some(scope) = &query.scope {
            assert!(
                filters
                    .iter()
                    .any(|filter| filter.field == scope.key && values(filter) == scope.values),
                "{}: {filters:?}",
                query.id
            );
        }
    }
}
