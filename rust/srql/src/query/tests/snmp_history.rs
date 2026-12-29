use super::{
    BindParam, ServiceError, TranslateResponse, request_for, test_config, translate_request,
};

const MODES: [Option<&str>; 3] = [None, Some("starrocks"), Some("starrocks_raw")];
const RANGE: &str = "time:[2025-02-01T00:00:00Z,2025-02-02T00:00:00Z]";

fn page(query: &str, mode: Option<&str>, cursor: Option<String>) -> TranslateResponse {
    let mut request = request_for(query);
    request.mode = mode.map(String::from);
    request.cursor = cursor;
    let mut config = test_config();
    config.starrocks_database = "example_warehouse".into();
    translate_request(&config, request).unwrap()
}

#[test]
fn exact_history_uses_a_stable_raw_sample_page_in_both_stores() {
    let query = format!(
        r#"in:snmp_metrics device_id:"sr:sample" base_oid:1.3.6.1.4.1.32473.1.7 oid_index:"4.2" {RANGE} sort:timestamp:asc limit:3"#
    );
    for mode in MODES {
        let first = page(&query, mode, None);
        let next = first.pagination.next_cursor.expect("more history");
        let second = page(&query, mode, Some(next));
        assert!(second.pagination.prev_cursor.is_some());
        for (response, offset) in [(&first.sql, 0), (&second.sql, 3)] {
            assert!(response.contains("metric_type = 'snmp'"));
            assert!(response.contains(" AS data_type"));
            assert!(response.contains(" AS snmp_profile_id"));
            assert!(response.contains(" AS base_oid"));
            assert!(response.contains(" AS oid_index"));
            assert!(response.ends_with(&format!(
                " ASC, gateway_id ASC, series_key ASC LIMIT 3 OFFSET {offset}"
            )));
            if mode.is_some() {
                assert!(response.contains("FROM example_warehouse.timeseries_metrics WHERE"));
                assert!(response.contains(">= '2025-02-01 00:00:00.000000'"));
                assert!(response.contains("< '2025-02-02 00:00:00.000000'"));
            } else {
                assert!(
                    response.contains(
                        "FROM timeseries_metrics WHERE timestamp >= $1 AND timestamp < $2"
                    )
                );
            }
        }
    }
}

#[hegel::test]
fn composite_indexes_are_matched_as_full_instances_and_exact_suffixes(tc: hegel::TestCase) {
    use hegel::generators as gs;
    let column = tc.draw(gs::integers::<u16>());
    let row = tc.draw(gs::integers::<u32>());
    let slot = tc.draw(gs::integers::<u32>());
    let base = format!("1.3.6.1.4.1.32473.1.{column}");
    let index = format!("{row}.{slot}");
    let full = format!("{base}.{index}");
    let query = format!("in:snmp uid:sr:sample base_oid:.{base} oid_index:{index} {RANGE}");
    let pg = page(&query, None, None);
    assert!(pg.sql.contains("device_id = $4::text"));
    assert!(
        pg.sql
            .contains("(metadata ->> 'oid') IN ($5::text, $6::text)")
    );
    assert!(
        pg.sql
            .contains("COALESCE((metadata ->> 'oid_index'), '') = $7::text")
    );
    assert!(matches!(&pg.params[..], [
        BindParam::Timestamptz(_), BindParam::Timestamptz(_),
        BindParam::Text(b), BindParam::Text(device),
        BindParam::Text(oid), BindParam::Text(dotted), BindParam::Text(i)
    ] if b == &base && device == "sr:sample" && oid == &full && dotted == &format!(".{full}") && i == &index));

    let sr = page(&query, Some("starrocks"), None);
    assert!(sr.sql.contains("device_id = 'sr:sample'"));
    assert!(sr.sql.contains(&format!(
        "get_json_string(metadata, '$.oid') IN ('{full}', '.{full}')"
    )));
    assert!(sr.sql.contains(&format!(
        "COALESCE(get_json_string(metadata, '$.oid_index'), '') = '{index}'"
    )));
}

#[test]
fn get_matches_the_whole_instance_and_excludes_a_walk_at_the_same_oid() {
    for full in ["1.3.6.1.4.1.32473.1.0", "1.3.6.1.4.1.32473.1.4.2"] {
        let query = format!(r#"in:snmp_metrics device_id:sr:sample base_oid:.{full} oid_index:"""#);
        let pg = page(&query, None, None);
        assert!(
            matches!(&pg.params[4..], [BindParam::Text(oid), _, BindParam::Text(index)]
            if oid == full && index.is_empty())
        );
        let sr = page(&query, Some("starrocks"), None);
        assert!(sr.sql.contains(&format!("IN ('{full}', '.{full}')")));
        assert!(
            sr.sql
                .contains("COALESCE(get_json_string(metadata, '$.oid_index'), '') = ''")
        );
    }
}

#[test]
fn invalid_or_ambiguous_history_cannot_become_an_unscoped_read() {
    for selectors in [
        "base_oid:1.3.6 oid_index:4.2",
        "device_id:sample oid_index:4.2",
        "device_id:sample base_oid:1.3.6",
        "device_id:sample base_oid:1.3.6 oid_index:",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 time:last_1h time:last_24h",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 series:if_index",
        "device_id:sample base_oid:1.3.6 oid_index:.4.2",
        "device_id:sample base_oid:1.3.6 oid_index:4.2%",
        "device_id:sample base_oid:1.3.6 oid_index:4.4294967296",
        "device_id:sample base_oid:1.3..6 oid_index:4.2",
        "device_id:sample !base_oid:1.3.6 oid_index:4.2",
        "device_id:sample base_oid:1.3.6 oid_index:(4.2,4.20)",
        "device_id:sample base_oid:1.3.6 !oid_index:4.2",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 oid_index:4.20",
        "device_id:sample uid:sample base_oid:1.3.6 oid_index:4.2",
        "device_id:sample device_id:other base_oid:1.3.6 oid_index:4.2",
        "device_id:sample base_oid:1.3.6 base_oid:1.3.7 oid_index:4.2",
        "device_id:(a,b) base_oid:1.3.6 oid_index:4.2",
        "device_id:% base_oid:1.3.6 oid_index:4.2",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort:value",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 order:value",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort:",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 order:",
        r#"device_id:sample base_oid:1.3.6 oid_index:4.2 sort:"""#,
        r#"device_id:sample base_oid:1.3.6 oid_index:4.2 order:"""#,
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort:timestamp:",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 order:timestamp:",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort:timestamp:sideways",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 order:timestamp:sideways",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort:timestamp:asc:value",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 order:timestamp:asc:value",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort:timestamp:asc,",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort:,timestamp:asc",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort:timestamp:asc,timestamp:desc",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort:timestamp:asc sort:timestamp:desc",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort:timestamp:asc order:timestamp:asc",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 sort: sort:timestamp:asc",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 stats:count()",
        "device_id:sample base_oid:1.3.6 oid_index:4.2 bucket:1h",
    ] {
        for mode in MODES {
            let mut request = request_for(&format!("in:snmp_metrics {selectors}"));
            request.mode = mode.map(String::from);
            assert!(
                matches!(
                    translate_request(&test_config(), request),
                    Err(ServiceError::InvalidRequest(_))
                ),
                "{mode:?}: {selectors}"
            );
        }
    }
}

#[test]
fn valid_timestamp_order_aliases_and_ordinary_snmp_sorting_remain_supported() {
    for (clause, expected_dir) in [
        ("sort:timestamp", "DESC"),
        ("order:timestamp", "DESC"),
        ("sort:timestamp:desc", "DESC"),
        ("order:timestamp:desc", "DESC"),
        ("order:timestamp:asc", "ASC"),
    ] {
        let query = format!(
            "in:snmp_metrics device_id:sr:sample base_oid:1.3.6.1.4.1.32473.1.7 oid_index:4.2 {RANGE} {clause}"
        );
        for mode in MODES {
            let response = page(&query, mode, None);
            assert!(
                response.sql.contains(&format!(
                    " {expected_dir}, gateway_id ASC, series_key ASC LIMIT "
                )),
                "{mode:?} {clause}: {}",
                response.sql
            );
        }
    }

    let ordinary = page(
        &format!("in:snmp_metrics device_id:sr:sample if_index:7 {RANGE} sort:timestamp:sideways"),
        None,
        None,
    );
    assert!(ordinary.sql.contains("timeseries_metrics"));
}
