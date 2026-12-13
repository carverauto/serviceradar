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

// ============================================================================
// Tier 1 (F6): Core PathSense SRQL Filter, Sort & Viz Metadata Tests
// ============================================================================

#[test]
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
fn horizon_bgp_accepts_zero_pathsense_score() {
    for (query, expected_predicate) in [
        (
            "in:horizon_bgp pathsense_score:0 limit:5",
            "WHERE `pathsense_score` = 0 ORDER BY",
        ),
        (
            "in:horizon_bgp pathsense_score:0.0 limit:5",
            "WHERE `pathsense_score` = 0 ORDER BY",
        ),
        (
            "in:horizon_bgp pathsense_score:>=0.0 limit:5",
            "WHERE `pathsense_score` >= 0 ORDER BY",
        ),
    ] {
        let resp = translate_starrocks(query).expect("zero pathsense_score should translate");
        assert!(
            resp.sql.contains(expected_predicate),
            "expected '{expected_predicate}' in {}",
            resp.sql
        );
    }
}

#[test]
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
fn horizon_bgp_real_world_scenarios_translate_cleanly() {
    let hijack = translate_starrocks(
        "in:horizon_bgp kind:hijack prefix:198.51.100.0/24 pathsense_band:unusual pathsense_score:>0.8 time:last_24h sort:pathsense_score:desc limit:25",
    )
    .expect("hijack scenario should translate");
    assert!(hijack.sql.contains("`kind` = 'hijack'"));
    assert!(hijack.sql.contains("`pathsense_band` = 'unusual'"));
    assert!(hijack.sql.contains("`pathsense_score` > 0.8"));

    let route_leak = translate_starrocks(
        "in:horizon_bgp kind:route_leak caida_leak_inference:valley_free_violation pathsense_band:unusual pathsense_score:>=0.5 time:last_24h sort:pathsense_score:desc limit:25",
    )
    .expect("route leak scenario should translate");
    assert!(route_leak.sql.contains("`kind` = 'route_leak'"));
    assert!(
        route_leak
            .sql
            .contains("`caida_leak_inference` = 'valley_free_violation'")
    );
    assert!(route_leak.sql.contains("`pathsense_band` = 'unusual'"));
    assert!(route_leak.sql.contains("`pathsense_score` >= 0.5"));
    assert!(route_leak.sql.contains("ORDER BY `pathsense_score` DESC"));
    assert!(route_leak.sql.contains("LIMIT 25 OFFSET 0"));

    let typical = translate_starrocks(
        "in:horizon_bgp pathsense_band:typical pathsense_score:<0.5 time:last_24h limit:25",
    )
    .expect("typical scenario should translate");
    assert!(typical.sql.contains("`pathsense_band` = 'typical'"));
    assert!(typical.sql.contains("`pathsense_score` < 0.5"));

    let uncalibrated =
        translate_starrocks("in:horizon_bgp pathsense_band:uncalibrated time:last_24h limit:25")
            .expect("uncalibrated scenario should translate");
    assert!(
        uncalibrated
            .sql
            .contains("`pathsense_band` = 'uncalibrated'")
    );
    assert!(uncalibrated.sql.contains("LIMIT 25 OFFSET 0"));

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

    let watchlist_multi = translate_starrocks(
        "in:horizon_bgp kind:(hijack,route_leak,watchlist) watchlist_id:wl-edge-1 pathsense_band:(unusual,typical) time:last_24h sort:pathsense_score:desc limit:25",
    )
    .expect("watchlist multi-event scenario should translate");
    assert!(
        watchlist_multi
            .sql
            .contains("`kind` IN ('hijack', 'route_leak', 'watchlist')")
    );
    assert!(watchlist_multi.sql.contains("`watchlist_id` = 'wl-edge-1'"));
    assert!(
        watchlist_multi
            .sql
            .contains("`pathsense_band` IN ('unusual', 'typical')")
    );
    assert!(
        watchlist_multi
            .sql
            .contains("ORDER BY `pathsense_score` DESC")
    );
    assert!(watchlist_multi.sql.contains("LIMIT 25 OFFSET 0"));
}

// ============================================================================
// Tier 3 (F6): Cross-Feature Pairwise Integration Tests
// ============================================================================

#[test]
fn t3_horizon_bgp_select_and_viz_columns_match_in_exact_order() {
    let resp = translate_starrocks("in:horizon_bgp limit:5").expect("should translate horizon_bgp");

    let select_body = resp
        .sql
        .strip_prefix("SELECT ")
        .and_then(|rest| rest.split(" FROM ").next())
        .expect("SQL should start with SELECT <cols> FROM");
    let select_cols: Vec<&str> = select_body
        .split(',')
        .map(|col| col.trim().trim_matches('`'))
        .collect();

    let viz = resp.viz.expect("should include viz metadata");
    let viz_cols: Vec<&str> = viz.columns.iter().map(|col| col.name.as_str()).collect();

    assert_eq!(select_cols, viz_cols);
    assert_eq!(select_cols.len(), 15);
    assert_eq!(select_cols[0], "time");
    assert_eq!(select_cols[1], "event_id");
    assert_eq!(select_cols[11], "pathsense_score");
    assert_eq!(select_cols[12], "pathsense_band");
    assert_eq!(select_cols[13], "pathsense_model_date");
    assert_eq!(select_cols[14], "raw_data");
}

#[test]
fn t3_horizon_bgp_wildcard_band_score_sort_and_cursor_pagination() {
    let config = AppConfig::embedded("postgres://localhost/serviceradar".to_string());
    let query = "in:horizon_bgp pathsense_band:%usu% pathsense_score:>=0.5 sort:pathsense_score:desc limit:2";

    let page1 = translate_request(
        &config,
        QueryRequest {
            query: query.to_string(),
            limit: Some(2),
            cursor: None,
            direction: QueryDirection::Next,
            mode: Some("starrocks".to_string()),
            permitted_signals: None,
        },
    )
    .expect("page 1 should translate");

    assert!(page1.sql.contains("LOWER(`pathsense_band`) LIKE '%usu%'"));
    assert!(page1.sql.contains("`pathsense_score` >= 0.5"));
    assert!(
        page1.sql.contains(
            "ORDER BY `pathsense_score` DESC NULLS FIRST, `time` DESC NULLS FIRST, `event_id` DESC NULLS FIRST"
        ),
        "unexpected ORDER BY in page1 SQL: {}",
        page1.sql
    );
    assert!(page1.sql.contains("LIMIT 2 OFFSET 0"));
    assert!(page1.pagination.prev_cursor.is_none());
    let next_cursor = page1
        .pagination
        .next_cursor
        .clone()
        .expect("page 1 should emit next_cursor");

    let page2 = translate_request(
        &config,
        QueryRequest {
            query: query.to_string(),
            limit: Some(2),
            cursor: Some(next_cursor),
            direction: QueryDirection::Next,
            mode: Some("starrocks".to_string()),
            permitted_signals: None,
        },
    )
    .expect("page 2 should translate with cursor");

    assert!(page2.sql.contains("LOWER(`pathsense_band`) LIKE '%usu%'"));
    assert!(page2.sql.contains("`pathsense_score` >= 0.5"));
    assert!(
        page2.sql.contains(
            "ORDER BY `pathsense_score` DESC NULLS FIRST, `time` DESC NULLS FIRST, `event_id` DESC NULLS FIRST"
        ),
        "unexpected ORDER BY in page2 SQL: {}",
        page2.sql
    );
    assert!(page2.sql.contains("LIMIT 2 OFFSET 2"));
    let prev_cursor = page2
        .pagination
        .prev_cursor
        .clone()
        .expect("page 2 should emit prev_cursor");

    let back_to_page1 = translate_request(
        &config,
        QueryRequest {
            query: query.to_string(),
            limit: Some(2),
            cursor: Some(prev_cursor),
            direction: QueryDirection::Prev,
            mode: Some("starrocks".to_string()),
            permitted_signals: None,
        },
    )
    .expect("prev cursor should return to offset 0");

    assert_eq!(back_to_page1.sql, page1.sql);

    let default_sort = translate_starrocks("in:horizon_bgp limit:5").expect("default sort");
    assert!(
        default_sort
            .sql
            .contains("ORDER BY `time` DESC NULLS FIRST, `event_id` DESC NULLS FIRST"),
        "unexpected default ORDER BY: {}",
        default_sort.sql
    );

    let time_asc =
        translate_starrocks("in:horizon_bgp sort:time:asc limit:5").expect("time asc sort");
    assert!(
        time_asc
            .sql
            .contains("ORDER BY `time` ASC NULLS LAST, `event_id` DESC NULLS FIRST"),
        "unexpected asc ORDER BY: {}",
        time_asc.sql
    );
}

// ============================================================================
// Tier 5 (Adversarial Hardening): BUG-O1, BUG-O3, BUG-O4, BUG-O5
// ============================================================================

#[test]
fn horizon_bgp_escapes_nul_bytes_in_sql_literals() {
    let resp = translate_starrocks("in:horizon_bgp pathsense_band:\"unusual\0drop\" limit:5")
        .expect("NUL byte in text literal should be escaped safely");
    assert!(
        !resp.sql.as_bytes().contains(&0),
        "SQL must never contain raw NUL bytes: {:?}",
        resp.sql
    );
    assert!(
        resp.sql.contains(r"`pathsense_band` = 'unusual\0drop'"),
        "expected NUL byte to be escaped as \\0, got: {}",
        resp.sql
    );

    let model_query = format!(
        r#"in:horizon_bgp pathsense_model_date:"2026\\{}1203" limit:5"#,
        '\0'
    );
    let model_resp = translate_starrocks(&model_query)
        .expect("backslash + NUL byte should remain distinctly escaped");
    assert!(!model_resp.sql.as_bytes().contains(&0));
    assert!(
        model_resp
            .sql
            .contains(r"`pathsense_model_date` = '2026\\\01203'"),
        "unexpected escaping: {}",
        model_resp.sql
    );
}

#[test]
fn horizon_bgp_rejects_negated_range_comparisons() {
    for query in [
        "in:horizon_bgp !pathsense_score:>0.5 limit:5",
        "in:horizon_bgp !pathsense_score:>=0.5 limit:5",
        "in:horizon_bgp !pathsense_score:<0.5 limit:5",
        "in:horizon_bgp !pathsense_score:<=0.5 limit:5",
    ] {
        assert!(
            matches!(
                translate_starrocks(query),
                Err(ServiceError::InvalidRequest(_))
            ),
            "expected InvalidRequest for negated range query '{query}'"
        );
    }
}

#[test]
fn horizon_bgp_negated_pathsense_score_preserves_null_rows() {
    let score_neq = translate_starrocks("in:horizon_bgp !pathsense_score:0.5 limit:5")
        .expect("!pathsense_score:0.5 should translate");
    assert!(
        score_neq
            .sql
            .contains("(`pathsense_score` IS NULL OR `pathsense_score` <> 0.5)"),
        "expected NULL-preserving negation for pathsense_score, got: {}",
        score_neq.sql
    );

    let band_neq = translate_starrocks("in:horizon_bgp !pathsense_band:unusual limit:5")
        .expect("!pathsense_band:unusual should translate");
    assert!(
        band_neq
            .sql
            .contains("(`pathsense_band` IS NULL OR `pathsense_band` != 'unusual')"),
        "expected NULL-preserving negation for pathsense_band, got: {}",
        band_neq.sql
    );

    for (query, expected_predicate) in [
        (
            "in:horizon_zombies !divergence_pct:0 limit:5",
            "WHERE `divergence_pct` <> 0 ORDER BY",
        ),
        (
            "in:horizon_outages !avg_forwarding_loss_pct:0 limit:5",
            "WHERE `avg_forwarding_loss_pct` <> 0 ORDER BY",
        ),
        (
            "in:horizon_paths !avg_rtt_ms:0 limit:5",
            "WHERE `avg_rtt_ms` <> 0 ORDER BY",
        ),
        (
            "in:horizon_isp_accountability !avg_rtt_ms:0 limit:5",
            "WHERE `avg_rtt_ms` <> 0 ORDER BY",
        ),
    ] {
        let resp = translate_starrocks(query).expect("non-BGP float inequality should translate");
        assert!(
            resp.sql.contains(expected_predicate),
            "expected standard inequality '{expected_predicate}' for '{query}', got: {}",
            resp.sql
        );
        assert!(
            !resp.sql.contains("IS NULL OR"),
            "non-BGP float inequality must not wrap in IS NULL OR: {}",
            resp.sql
        );
    }
}

#[test]
fn horizon_bgp_like_escapes_underscore_and_backslash_while_preserving_percent() {
    let pos = translate_starrocks(
        r#"in:horizon_bgp client_label:%core_edge% caida_leak_inference:%valley_free% pathsense_band:%foo_bar% limit:5"#,
    )
    .expect("positive LIKE with underscores should translate");
    assert!(
        pos.sql
            .contains(r"LOWER(`client_label`) LIKE '%core\\_edge%'"),
        "expected escaped underscore in LIKE, got: {}",
        pos.sql
    );
    assert!(
        pos.sql
            .contains(r"LOWER(`caida_leak_inference`) LIKE '%valley\\_free%'"),
        "expected escaped underscore in LIKE, got: {}",
        pos.sql
    );
    assert!(
        pos.sql
            .contains(r"LOWER(`pathsense_band`) LIKE '%foo\\_bar%'"),
        "expected escaped underscore in LIKE, got: {}",
        pos.sql
    );

    let neg = translate_starrocks("in:horizon_bgp !client_label:%core_edge% limit:5")
        .expect("negated LIKE with underscore should translate");
    assert!(
        neg.sql.contains(
            r"(`client_label` IS NULL OR LOWER(`client_label`) NOT LIKE '%core\\_edge%')"
        ),
        "expected escaped underscore in NOT LIKE, got: {}",
        neg.sql
    );

    let backslash = translate_starrocks(r#"in:horizon_bgp client_label:"%a\\b%" limit:5"#)
        .expect("LIKE with literal backslash should translate");
    assert!(
        backslash
            .sql
            .contains(r"LOWER(`client_label`) LIKE '%a\\\\b%'"),
        "expected double-escaped backslash in LIKE, got: {}",
        backslash.sql
    );

    let exact = translate_starrocks("in:horizon_bgp client_label:core_edge limit:5")
        .expect("exact match with underscore should not escape underscore");
    assert!(
        exact.sql.contains("`client_label` = 'core_edge'"),
        "exact equality must not escape underscore, got: {}",
        exact.sql
    );
}
