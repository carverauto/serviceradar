use crate::{
    config::AppConfig,
    error::ServiceError,
    query::{
        QueryDirection, QueryRequest, translate_request,
        viz::{ColumnSemantic, ColumnType},
    },
};

fn translate_with_mode(
    query: &str,
    mode: Option<&str>,
) -> crate::error::Result<crate::query::TranslateResponse> {
    let config = AppConfig::embedded("postgres://localhost/serviceradar".to_string());
    let request = QueryRequest {
        query: query.to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: mode.map(ToString::to_string),
        permitted_signals: None,
    };
    translate_request(&config, request)
}

fn translate_starrocks(query: &str) -> crate::error::Result<crate::query::TranslateResponse> {
    translate_with_mode(query, Some("starrocks"))
}

// ============================================================================
// Active Guardrail & Baseline Tests (run before and after M4)
// ============================================================================

#[test]
fn horizon_bgp_r5_guardrail_rejects_unknown_fields_and_non_starrocks_modes() {
    for mode in [None, Some("cnpg"), Some("postgres")] {
        assert!(
            matches!(
                translate_with_mode("in:horizon_bgp limit:10", mode),
                Err(ServiceError::InvalidRequest(_))
            ),
            "expected InvalidRequest for mode {mode:?}"
        );
    }

    for bad_query in [
        "in:horizon_bgp unknown_score:0.5",
        "in:horizon_bgp stats:count() as n",
        "in:horizon_bgp bucket:5m",
        "in:horizon_bgp other:true",
    ] {
        assert!(
            matches!(
                translate_starrocks(bad_query),
                Err(ServiceError::InvalidRequest(_))
            ),
            "expected InvalidRequest for '{bad_query}'"
        );
    }
}

#[test]
fn horizon_bgp_sources_contain_zero_legacy_internal_identifiers() {
    let specs_src = include_str!("specs.rs");
    let horizon_src = include_str!("../horizon.rs");
    let viz_src = include_str!("../../viz/horizon.rs");

    for (name, src) in [
        ("specs.rs", specs_src),
        ("horizon.rs", horizon_src),
        ("viz/horizon.rs", viz_src),
    ] {
        let lower = src.to_ascii_lowercase();
        assert!(
            !lower.contains("legacy_internal"),
            "{name} must not contain legacy internal identifiers"
        );
        // R5 clean-room check: no forbidden short internal project name token
        let forbidden = ["be", "am"].concat();
        assert!(
            !lower.contains(&forbidden),
            "{name} must not contain legacy internal naming"
        );
    }
}

// ============================================================================
// Tier 1 (F6): Core PathSense SRQL Filter, Sort & Viz Metadata Tests
// ============================================================================

#[test]
#[ignore = "requires M4 horizon_bgp PathSense fields (run in M5 with -- --include-ignored)"]
fn horizon_bgp_translates_pathsense_filters_and_sort() {
    let resp = translate_starrocks(
        "in:horizon_bgp pathsense_band:unusual pathsense_score:>0.5 pathsense_model_date:20261203 time:last_24h sort:pathsense_score:desc limit:25",
    )
    .expect("should translate horizon_bgp with PathSense filters and sort");

    assert!(resp.sql.contains("FROM serviceradar.horizon_bgp_events"));
    assert!(resp.sql.contains("`pathsense_score`"));
    assert!(resp.sql.contains("`pathsense_band`"));
    assert!(resp.sql.contains("`pathsense_model_date`"));
    assert!(resp.sql.contains("`pathsense_band` = 'unusual'"));
    assert!(resp.sql.contains("`pathsense_score` > 0.5"));
    assert!(resp.sql.contains("`pathsense_model_date` = '20261203'"));
    assert!(resp.sql.contains("ORDER BY `pathsense_score` DESC"));
    assert!(resp.sql.contains("LIMIT 25 OFFSET 0"));

    let list_resp = translate_starrocks(
        "in:horizon_bgp pathsense_band:(unusual,typical) !pathsense_band:(uncalibrated,unscored) pathsense_score:<=0.9 limit:10",
    )
    .expect("should translate PathSense band IN/NOT IN lists and score <=");

    assert!(
        list_resp
            .sql
            .contains("`pathsense_band` IN ('unusual', 'typical')")
    );
    assert!(
        list_resp
            .sql
            .contains("`pathsense_band` NOT IN ('uncalibrated', 'unscored')")
    );
    assert!(list_resp.sql.contains("`pathsense_score` <= 0.9"));
}

#[test]
#[ignore = "requires M4 horizon_bgp PathSense fields (run in M5 with -- --include-ignored)"]
fn horizon_bgp_viz_metadata_includes_pathsense_columns() {
    let resp = translate_starrocks("in:horizon_bgp limit:5").expect("should translate horizon_bgp");
    let viz = resp.viz.expect("should include viz metadata");

    let score = viz
        .columns
        .iter()
        .find(|col| col.name == "pathsense_score")
        .expect("viz columns should include pathsense_score");
    assert!(matches!(score.col_type, ColumnType::Float));
    assert!(matches!(score.semantic, Some(ColumnSemantic::Value)));

    let band = viz
        .columns
        .iter()
        .find(|col| col.name == "pathsense_band")
        .expect("viz columns should include pathsense_band");
    assert!(matches!(band.col_type, ColumnType::Text));
    assert!(matches!(band.semantic, Some(ColumnSemantic::Label)));

    let model_date = viz
        .columns
        .iter()
        .find(|col| col.name == "pathsense_model_date")
        .expect("viz columns should include pathsense_model_date");
    assert!(matches!(model_date.col_type, ColumnType::Text));
}

// ============================================================================
// Tier 2 (F6): Boundary & Error Cases
// ============================================================================

#[test]
#[ignore = "requires M4 horizon_bgp PathSense fields (run in M5 with -- --include-ignored)"]
fn horizon_bgp_accepts_zero_pathsense_score() {
    for query in [
        "in:horizon_bgp pathsense_score:0 limit:5",
        "in:horizon_bgp pathsense_score:0.0 limit:5",
        "in:horizon_bgp pathsense_score:>=0.0 limit:5",
    ] {
        let resp = translate_starrocks(query).expect("zero pathsense_score should translate");
        assert!(
            resp.sql.contains("`pathsense_score`"),
            "missing pathsense_score predicate in {}",
            resp.sql
        );
    }
}

#[test]
#[ignore = "requires M4 horizon_bgp PathSense fields (run in M5 with -- --include-ignored)"]
fn horizon_bgp_rejects_non_finite_and_malformed_pathsense_score() {
    for query in [
        "in:horizon_bgp pathsense_score:NaN",
        "in:horizon_bgp pathsense_score:nan",
        "in:horizon_bgp pathsense_score:>inf",
        "in:horizon_bgp pathsense_score:<-inf",
        "in:horizon_bgp pathsense_score:Infinity",
        "in:horizon_bgp pathsense_score:-Infinity",
        "in:horizon_bgp pathsense_score:not_a_float",
    ] {
        assert!(
            matches!(
                translate_starrocks(query),
                Err(ServiceError::InvalidRequest(_))
            ),
            "expected InvalidRequest for '{query}'"
        );
    }
}

#[test]
#[ignore = "requires M4 horizon_bgp PathSense fields (run in M5 with -- --include-ignored)"]
fn horizon_bgp_rejects_invalid_operators_and_escapes_sql_injection() {
    let float_list_err = translate_starrocks("in:horizon_bgp pathsense_score:(0.1,0.5)")
        .expect_err("pathsense_score list filter should fail operator check");
    assert!(matches!(
        float_list_err,
        ServiceError::InvalidRequest(ref msg) if msg.contains("equality and ordered comparisons")
    ));

    assert!(matches!(
        translate_starrocks("in:horizon_bgp pathsense_band:>unusual"),
        Err(ServiceError::InvalidRequest(_))
    ));

    let sqli = translate_starrocks(r#"in:horizon_bgp pathsense_band:"unusual' OR '1'='1""#)
        .expect("SQL-like text literal should be escaped safely");
    assert!(
        sqli.sql
            .contains("`pathsense_band` = 'unusual'' OR ''1''=''1'"),
        "expected escaped SQL literal, got: {}",
        sqli.sql
    );

    assert!(matches!(
        translate_starrocks("in:horizon_bgp sort:unknown_field:desc"),
        Err(ServiceError::InvalidRequest(_))
    ));
}

// ============================================================================
// Tier 4 (F6): Real-World BGP Scenario Queries
// ============================================================================

#[test]
#[ignore = "requires M4 horizon_bgp PathSense fields (run in M5 with -- --include-ignored)"]
fn horizon_bgp_real_world_scenarios_translate_cleanly() {
    let hijack = translate_starrocks(
        "in:horizon_bgp kind:hijack prefix:198.51.100.0/24 pathsense_band:unusual pathsense_score:>0.8 time:last_24h sort:pathsense_score:desc limit:25",
    )
    .expect("hijack scenario should translate");
    assert!(hijack.sql.contains("`kind` = 'hijack'"));
    assert!(hijack.sql.contains("`pathsense_band` = 'unusual'"));
    assert!(hijack.sql.contains("`pathsense_score` > 0.8"));

    let typical = translate_starrocks(
        "in:horizon_bgp pathsense_band:typical pathsense_score:<0.5 time:last_24h limit:25",
    )
    .expect("typical scenario should translate");
    assert!(typical.sql.contains("`pathsense_band` = 'typical'"));
    assert!(typical.sql.contains("`pathsense_score` < 0.5"));

    let reference = translate_starrocks(
        "in:horizon_bgp pathsense_band:reference pathsense_score:0 time:last_24h limit:25",
    )
    .expect("reference scenario should translate");
    assert!(reference.sql.contains("`pathsense_band` = 'reference'"));
    assert!(reference.sql.contains("`pathsense_score` = 0"));

    let unscored = translate_starrocks(
        "in:horizon_bgp pathsense_band:unscored time:last_24h sort:time:desc limit:25",
    )
    .expect("unscored scenario should translate");
    assert!(unscored.sql.contains("`pathsense_band` = 'unscored'"));
}
