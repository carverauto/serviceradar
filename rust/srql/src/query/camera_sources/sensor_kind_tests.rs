//! `sensor_kind` on `in:cameras`: a source without a reported kind is a camera.

use crate::{
    config::{AppConfig, CameraScope},
    parser,
    query::{BindParam, QueryRequest, build_query_plan},
};

const KIND: &str = "COALESCE(cs.sensor_kind, 'camera')";

fn sql(query: &str) -> (String, Vec<BindParam>) {
    let request = QueryRequest {
        query: query.to_string(),
        limit: Some(25),
        cursor: None,
        direction: Default::default(),
        mode: None,
        permitted_signals: None,
    };
    let ast = parser::parse(query).expect("parse cameras query");
    let plan = build_query_plan(
        &AppConfig::embedded("postgres://srql-test".to_string()),
        &request,
        ast,
    )
    .expect("build cameras plan");
    super::to_sql_and_params(&plan, Some(&CameraScope::All)).expect("cameras sql")
}

#[test]
fn filters_on_the_kind_with_an_unreported_one_read_as_camera() {
    for (query, condition, value) in [
        ("in:cameras sensor_kind:radar", "= $1", "radar"),
        (
            "in:cameras !sensor_kind:radar",
            "IS DISTINCT FROM $1",
            "radar",
        ),
        ("in:cameras sensor_kind:camera", "= $1", "camera"),
    ] {
        let (sql, binds) = sql(query);
        assert!(
            sql.contains(&format!("{KIND} {condition}")),
            "{query}: {sql}"
        );
        assert!(
            matches!(&binds[0], BindParam::Text(bound) if bound == value),
            "{query}: {binds:?}"
        );
    }
}

#[test]
fn rows_report_the_kind() {
    let (sql, _) = sql("in:cameras");
    assert!(sql.contains(&format!("'sensor_kind', {KIND}")), "{sql}");
}
