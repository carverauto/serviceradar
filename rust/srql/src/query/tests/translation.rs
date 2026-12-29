use super::*;

#[test]
fn stats_aliases_are_bound_as_json_keys() {
    let aliases = [
        "x'||(SELECT/**/'synthetic_probe')||'x",
        "İtotal",
        "count?",
        "O'Brien",
        "1n",
        "TOTAL_BYTES",
    ];

    for (entity, group, filter, window) in [(
        "threat_intel_matches",
        "source",
        "source:synthetic_feed",
        "last_1h",
    )] {
        for alias in aliases {
            for grouped in [false, true] {
                let by = if grouped {
                    format!(" by {group}")
                } else {
                    String::new()
                };
                let query =
                    format!("in:{entity} time:{window} {filter} stats:\"count() as {alias}{by}\"");
                let response = translate_request(&test_config(), request_for(&query))
                    .expect("translate alias");
                assert!(
                    !response.sql.contains("synthetic_probe"),
                    "alias became SQL: {}",
                    response.sql
                );
                let expected = alias.to_ascii_lowercase();
                assert!(
                    matches!(&response.params[0], BindParam::Text(value) if value == &expected),
                    "alias must be first bound JSON key: {:?}",
                    response.params
                );
                assert!(response.sql.contains("$1::text"));
                assert!(matches!(response.params[1], BindParam::Timestamptz(_)));
                assert!(matches!(response.params[2], BindParam::Timestamptz(_)));
                assert_eq!(max_dollar_placeholder(&response.sql), response.params.len());
            }
        }
    }
}

#[test]
fn otel_stats_aliases_are_bound_as_json_keys() {
    for (entity, group, filter) in [
        ("otel_metrics", "service_name", "is_slow:true"),
        ("otel_metric_points", "metric_name", "metric_type:gauge"),
    ] {
        for grouped in [false, true] {
            let by = if grouped {
                format!(" by {group}")
            } else {
                String::new()
            };
            let query = format!(
                "in:{entity} time:last_1h {filter} stats:\"count() as synthetic_count{by}\""
            );
            let response =
                translate_request(&test_config(), request_for(&query)).expect("translate alias");

            assert!(
                !response.sql.contains("synthetic_count"),
                "alias became SQL: {}",
                response.sql
            );
            assert!(
                matches!(&response.params[0], BindParam::Text(value) if value == "synthetic_count"),
                "alias must be first bound JSON key: {:?}",
                response.params
            );
            assert!(response.sql.contains("$1::text"));
            assert_eq!(max_dollar_placeholder(&response.sql), response.params.len());
        }
    }
}

#[test]
fn translate_param_arity_matches_sql_placeholders() {
    let config = test_config();

    let cursor = encode_cursor(250, &config.cursor_secret).unwrap();

    let cases = [
            QueryRequest {
                query: "in:devices stats:count() as total".to_string(),
                limit: None,
                cursor: None,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            },
            QueryRequest {
                query: "in:services available:false time:last_24h stats:count() as failing"
                    .to_string(),
                limit: None,
                cursor: None,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            },
            QueryRequest {
                query: "in:gateways is_healthy:true status:ready sort:agent_count:desc".to_string(),
                limit: Some(10),
                cursor: None,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            },
            QueryRequest {
                query: "in:devices time:last_7d sort:last_seen:desc is_available:true discovery_sources:(sweep,armis)".to_string(),
                limit: Some(20),
                cursor: Some(cursor.clone()),
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            },
            QueryRequest {
                query: r#"in:logs device_id:"sr:device-1" time:last_24h sort:timestamp:desc"#.to_string(),
                limit: Some(50),
                cursor: None,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            },
            QueryRequest {
                query: "in:interfaces time:last_24h ip_addresses:(10.0.0.1,10.0.0.2) sort:timestamp:asc".to_string(),
                limit: Some(5),
                cursor: None,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            },
            QueryRequest {
                query: "in:traces time:last_24h status_code:(1,2) kind:(1,2,3) sort:timestamp:desc".to_string(),
                limit: Some(25),
                cursor: None,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            },
            QueryRequest {
                query: "in:devices switch_port_attachment.switch_hostname:switch01.example.com vlan_uid:200".to_string(),
                limit: Some(10),
                cursor: None,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            },
            QueryRequest {
                query: "in:source_fact_disagreements fact_key:switch_port_attachment status:open sort:last_detected_at:desc".to_string(),
                limit: Some(25),
                cursor: None,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            },
        ];

    for request in cases {
        let response = match translate_request(&config, request.clone()) {
            Ok(response) => response,
            Err(err) => {
                panic!("translation failed for query '{}': {err:?}", request.query)
            }
        };
        let max_placeholder = super::max_dollar_placeholder(&response.sql);
        assert_eq!(
            max_placeholder,
            response.params.len(),
            "sql placeholders must match params length\nsql: {}\nparams: {:?}",
            response.sql,
            response.params
        );
    }
}

#[test]
fn translate_timestamp_sorted_severity_list_uses_bounded_topn_branches() {
    let config = test_config();
    let cursor = encode_cursor(40, &config.cursor_secret).unwrap();
    let request = QueryRequest {
        query: "in:logs severity_text:(fatal,critical,emergency,alert) time:last_24h sort:timestamp:desc limit:20".to_string(),
        limit: None,
        cursor: Some(cursor),
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    assert_eq!(
        response.sql.matches(" UNION ALL ").count(),
        3,
        "{}",
        response.sql
    );
    assert!(response.sql.starts_with("SELECT severity_topn.* FROM ("));
    assert!(!response.sql.contains(" = ANY("), "{}", response.sql);
    assert!(
        response
            .sql
            .contains("ORDER BY severity_topn.\"timestamp\" DESC, severity_topn.id DESC"),
        "{}",
        response.sql
    );
    assert_eq!(
        response.sql.matches("\"logs\".\"id\" DESC").count(),
        4,
        "every scalar branch must use the unique tie-breaker\n{}",
        response.sql
    );
    assert_eq!(
        response
            .params
            .iter()
            .filter(|param| matches!(param, BindParam::Int(60)))
            .count(),
        4,
        "each branch must retain the first two pages"
    );
    assert!(matches!(
        response.params.get(response.params.len() - 2),
        Some(BindParam::Int(20))
    ));
    assert!(matches!(response.params.last(), Some(BindParam::Int(40))));
    assert_eq!(
        super::max_dollar_placeholder(&response.sql),
        response.params.len(),
        "sql placeholders must be contiguous with params\nsql: {}\nparams: {:?}",
        response.sql,
        response.params
    );
}

#[test]
fn translate_includes_visualization_metadata() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics time:last_7d limit:10".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let viz = response.viz.expect("viz metadata should be present");

    assert!(
        viz.columns.iter().any(|col| {
            col.name == "timestamp" && matches!(col.col_type, viz::ColumnType::Timestamptz)
        }),
        "expected timestamp column meta, got: {:?}",
        viz.columns
    );

    assert!(
        viz.suggestions
            .iter()
            .any(|s| matches!(s.kind, viz::VizKind::Timeseries)),
        "expected timeseries suggestion, got: {:?}",
        viz.suggestions
    );
}

#[test]
fn translate_logs_device_id_resolves_inventory_aliases() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: r#"in:logs device_id:"sr:device-1" time:last_24h sort:timestamp:desc"#.to_string(),
        limit: Some(50),
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");

    assert!(
        response.sql.contains("platform.ocsf_devices"),
        "device-scoped logs should resolve inventory aliases, got: {}",
        response.sql
    );
    assert!(
        response.sql.contains("logs.source_ip IN ("),
        "device-scoped logs should match inventory IPs on source_ip, got: {}",
        response.sql
    );
    assert!(
        !response.sql.contains("EXISTS ("),
        "device-scoped logs identity must stay uncorrelated"
    );
    assert!(
        !response.sql.contains("ILIKE"),
        "device-scoped logs must not scan attributes with ILIKE, got: {}",
        response.sql
    );
}

#[test]
fn translate_logs_without_time_gets_default_window() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:logs sort:timestamp:desc limit:25".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");

    assert!(
        response.sql.contains("timestamp >= $1"),
        "logs list query should be lower-bounded by default, got: {}",
        response.sql
    );
    assert!(
        response.sql.contains("timestamp < $2"),
        "logs list query should be upper-bounded by default, got: {}",
        response.sql
    );
    assert!(
        response.sql.contains("ORDER BY timestamp DESC"),
        "logs list query should order by event timestamp, got: {}",
        response.sql
    );
    assert!(
        !response.sql.contains("COALESCE(observed_timestamp"),
        "the observed timestamp must not decide window or order: {}",
        response.sql
    );
    assert_eq!(
        response.params.len(),
        4,
        "expected start/end plus limit/offset binds, got: {:?}",
        response.params
    );
}

#[test]
fn translate_logs_stats_without_time_gets_default_window() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: r#"in:logs stats:"count() as total""#.to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");

    assert!(
        response.sql.contains("timestamp >= $1") && response.sql.contains("timestamp < $2"),
        "logs stats query should be time-bounded by default, got: {}",
        response.sql
    );
    assert_eq!(
        response.params.len(),
        2,
        "expected start/end binds, got: {:?}",
        response.params
    );
}

#[test]
fn translate_downsample_emits_time_bucket_query() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics time:last_7d bucket:5m agg:avg series:metric_name limit:25"
            .to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");

    assert!(
        response.sql.to_lowercase().contains("to_timestamp(floor("),
        "expected floor-based time bucketing in SQL, got: {}",
        response.sql
    );
    assert!(
        response.sql.to_lowercase().contains("group by 1, 2"),
        "expected group by bucket+series, got: {}",
        response.sql
    );
    assert!(
        response
            .sql
            .to_lowercase()
            .contains("order by 1 asc, 2 asc nulls first"),
        "expected stable downsample ordering by bucket+series, got: {}",
        response.sql
    );

    let viz = response.viz.expect("viz metadata should be present");
    assert_eq!(viz.columns.len(), 3);
    assert!(
        viz.suggestions
            .iter()
            .any(|s| matches!(s.kind, viz::VizKind::Timeseries)),
        "expected timeseries suggestion, got: {:?}",
        viz.suggestions
    );

    assert!(
        response.params.len() >= 4,
        "expected time range + limit/offset params, got: {:?}",
        response.params
    );
}

#[test]
fn translate_timeseries_downsample_supports_sysmon_core_series_from_tags() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics metric_type:\"sysmon.cpu\" metric_name:\"cpu.usage_percent\" time:last_24h bucket:5m agg:max series:core_id limit:25".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");

    assert!(
        response
            .sql
            .contains("coalesce(tags->>'core_id', '') AS series"),
        "expected core_id series to be derived from metric tags, got: {}",
        response.sql
    );
}

#[test]
fn translate_timeseries_downsample_with_cagg_safe_filters_reads_hourly_cagg() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics metric_type:\"sysmon.cpu\" metric_name:\"cpu.usage_percent\" time:last_180d bucket:1h agg:avg series:uid limit:50000".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let sql = response.sql.to_lowercase();

    assert!(
        sql.contains("from timeseries_metrics_hourly"),
        "expected normalized sysmon capacity source to read hourly CAGG, got: {}",
        response.sql
    );
    assert!(
        response.sql.contains("coalesce(device_id, '') AS series"),
        "expected uid alias to normalize to device_id series, got: {}",
        response.sql
    );
    assert!(
        sql.contains("metric_type = $3") && sql.contains("metric_name = $4"),
        "expected metric filters to remain bound on the CAGG route, got: {}",
        response.sql
    );
}

#[test]
fn translate_timeseries_downsample_with_non_cagg_series_stays_raw() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics metric_type:\"sysmon.cpu\" metric_name:\"cpu.usage_percent\" time:last_24h bucket:5m agg:avg series:core_id limit:25".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let sql = response.sql.to_lowercase();

    assert!(
        sql.contains("from timeseries_metrics\n"),
        "core_id lives in tags and must stay on the raw table, got: {}",
        response.sql
    );
    assert!(
        response
            .sql
            .contains("coalesce(tags->>'core_id', '') AS series"),
        "expected core_id series to remain tag-derived, got: {}",
        response.sql
    );
}

#[test]
fn translate_downsample_allows_timeseries_series_key() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics metric_type:\"sysmon.cpu\" metric_name:\"cpu.usage_percent\" time:last_24h bucket:5m agg:max series:series_key limit:300".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");

    assert!(
        response.sql.contains("coalesce(series_key, '') AS series"),
        "expected series_key grouping, got: {}",
        response.sql
    );
    assert!(
        response.sql.contains("MAX(value) AS value"),
        "expected max aggregation, got: {}",
        response.sql
    );
}

#[test]
fn translate_timeseries_metric_interface_hourly_reads_interface_cagg() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metric_interface_hourly partition:edge-a time:last_180d sort:bucket:asc limit:5000".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");

    assert!(
        response
            .sql
            .contains("FROM timeseries_metrics_interface_hourly"),
        "expected interface hourly CAGG, got: {}",
        response.sql
    );
    assert!(
        response.sql.contains("ORDER BY bucket ASC"),
        "expected bucket ordering, got: {}",
        response.sql
    );
    assert!(
        response.sql.contains("partition"),
        "expected partition column/filter in interface hourly SQL, got: {}",
        response.sql
    );
    let sql = response.sql.to_lowercase();
    assert!(
        sql.contains("bucket >= time_bucket('1 hour', $1::timestamptz)")
            && sql.contains("bucket < time_bucket('1 hour', $2::timestamptz) + interval '1 hour'"),
        "expected interface CAGG bucket-overlap bounds for partial windows, got: {}",
        response.sql
    );

    let max_placeholder = super::max_dollar_placeholder(&response.sql);
    assert_eq!(
        max_placeholder,
        response.params.len(),
        "sql placeholders must match params length\nsql: {}\nparams: {:?}",
        response.sql,
        response.params
    );
}

#[test]
fn translate_timeseries_metric_disk_hourly_reads_disk_cagg() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metric_disk_hourly metric_name:\"disk.used_percent\" mount_point:\"/data\" time:last_180d sort:bucket:asc limit:5000".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");

    assert!(
        response.sql.contains("FROM timeseries_metrics_disk_hourly"),
        "expected disk hourly CAGG, got: {}",
        response.sql
    );
    assert!(
        response.sql.contains("ORDER BY bucket ASC"),
        "expected bucket ordering, got: {}",
        response.sql
    );
    let sql = response.sql.to_lowercase();
    assert!(
        sql.contains("bucket >= time_bucket('1 hour', $1::timestamptz)")
            && sql.contains("bucket < time_bucket('1 hour', $2::timestamptz) + interval '1 hour'"),
        "expected disk CAGG bucket-overlap bounds for partial windows, got: {}",
        response.sql
    );
    assert!(
        sql.contains("metric_name = $3") && sql.contains("mount_point = $4"),
        "expected metric_name and mount_point column filters, got: {}",
        response.sql
    );
    assert_eq!(response.params.len(), 6, "params: {:?}", response.params);

    let max_placeholder = super::max_dollar_placeholder(&response.sql);
    assert_eq!(
        max_placeholder,
        response.params.len(),
        "sql placeholders must match params length\nsql: {}\nparams: {:?}",
        response.sql,
        response.params
    );
}

#[test]
fn translate_timeseries_metric_disk_hourly_rejects_stats_and_unknown_fields() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());

    for query in [
        "in:timeseries_metric_disk_hourly time:last_180d stats:profile_hour_of_week(value) timezone:\"Etc/UTC\" limit:50",
        "in:timeseries_metric_disk_hourly time:last_180d if_index:7 limit:50",
    ] {
        let request = QueryRequest {
            query: query.to_string(),
            limit: None,
            cursor: None,
            direction: QueryDirection::Next,
            mode: None,
            permitted_signals: None,
        };

        assert!(
            translate_request(&config, request).is_err(),
            "expected translation to fail for {query}"
        );
    }
}

#[test]
fn translate_timeseries_metric_interface_hourly_profile_uses_rate_cagg() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metric_interface_hourly metric_name:\"ifInOctets\" time:last_180d stats:profile_hour_of_week(value) timezone:\"Etc/UTC\" sort:series:asc,if_index:asc,dow:asc,hod:asc limit:50000".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");

    assert!(
        response
            .sql
            .contains("FROM timeseries_metrics_interface_hourly"),
        "expected interface hourly CAGG, got: {}",
        response.sql
    );
    assert!(
        response
            .sql
            .contains("AVG(avg_rate_per_second)::float8 AS sample_value"),
        "expected profile to use interface rate samples, got: {}",
        response.sql
    );
    assert!(
        response.sql.contains("'if_index', l.if_index")
            && response
                .sql
                .contains("SELECT DISTINCT ON (series, if_index, metric_name, target_device_ip)"),
        "expected per-ifIndex profile identity, got: {}",
        response.sql
    );
    assert!(
        response
            .sql
            .contains("ORDER BY l.series ASC, l.if_index ASC, l.dow ASC, l.hod ASC"),
        "expected interface profile ordering, got: {}",
        response.sql
    );

    let max_placeholder = super::max_dollar_placeholder(&response.sql);
    assert_eq!(
        max_placeholder,
        response.params.len(),
        "sql placeholders must match params length\nsql: {}\nparams: {:?}",
        response.sql,
        response.params
    );
}

#[test]
fn translate_interface_full_profile_with_device_and_interface_lists_scope_to_any() {
    // The seasonal edge-baseline producer fetches the 168-bucket full profile
    // in per-device chunks (`device_id:(...)`), so each statement aggregates a
    // bounded device set instead of the whole fleet (issues #4391/#4393). The
    // chunk filter must survive translation as a bound `= ANY(...)` predicate.
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metric_interface_hourly metric_name:\"ifInOctets\" time:last_180d stats:profile_hour_of_week_full(value) timezone:\"Etc/UTC\" device_id:(\"sr:router-1\",\"sr:router-2\") if_index:(1,3,5) sort:series:asc,if_index:asc,dow:asc,hod:asc limit:50000".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");

    assert!(
        response
            .sql
            .contains("FROM timeseries_metrics_interface_hourly"),
        "expected interface hourly CAGG, got: {}",
        response.sql
    );
    assert!(
        response.sql.contains("device_id = ANY("),
        "expected chunk device filter as a bound ANY predicate, got: {}",
        response.sql
    );
    assert!(
        response.params.iter().any(|param| matches!(
            param,
            BindParam::TextArray(ids)
              if ids == &vec!["sr:router-1".to_string(), "sr:router-2".to_string()]
        )),
        "expected chunk device ids as one text-array bind, got: {:?}",
        response.params
    );

    assert!(response.sql.contains("if_index = ANY("));
    assert!(response.params.iter().any(|param| matches!(
        param,
        BindParam::IntArray(indexes) if indexes == &vec![1, 3, 5]
    )));

    let max_placeholder = super::max_dollar_placeholder(&response.sql);
    assert_eq!(
        max_placeholder,
        response.params.len(),
        "sql placeholders must match params length\nsql: {}\nparams: {:?}",
        response.sql,
        response.params
    );
}

#[test]
fn full_profiles_continue_past_the_generic_cursor_cap_in_translation() {
    let mut config = test_config();
    config.max_cursor_offset = 100;
    let cursor = encode_cursor(150, &config.cursor_secret).expect("cursor");
    let request = QueryRequest {
        query: "in:timeseries_metric_interface_hourly metric_name:\"ifInOctets\" time:last_180d stats:profile_hour_of_week_full(value) timezone:\"Etc/UTC\" sort:series:asc,if_index:asc,dow:asc,hod:asc limit:50".to_string(),
        limit: None,
        cursor: Some(cursor),
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("full-profile page above cap");
    let next = response
        .pagination
        .next_cursor
        .expect("next cursor remains available");
    assert_eq!(
        crate::pagination::decode_cursor(&next, &config.cursor_secret, i64::MAX).unwrap(),
        200
    );
}

#[test]
fn discovery_profiles_continue_past_the_generic_cursor_cap_in_translation() {
    let mut config = test_config();
    config.max_cursor_offset = 100;

    for entity in ["timeseries_metrics", "timeseries_metric_interface_hourly"] {
        let mut cursor = Some(encode_cursor(100, &config.cursor_secret).expect("cursor"));

        for expected_offset in [150, 200] {
            let request = QueryRequest {
                query: format!(
                    "in:{entity} time:last_180d stats:profile_hour_of_week(value) timezone:\"Etc/UTC\" limit:50"
                ),
                limit: None,
                cursor,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            };

            let response = translate_request(&config, request).expect("discovery page");
            let next = response
                .pagination
                .next_cursor
                .expect("discovery continuation");
            assert_eq!(
                crate::pagination::decode_cursor(&next, &config.cursor_secret, i64::MAX).unwrap(),
                expected_offset
            );
            cursor = Some(next);
        }
    }
}

#[test]
fn ordinary_translation_retains_the_generic_cursor_cap() {
    let mut config = test_config();
    config.max_cursor_offset = 100;
    let mut request = QueryRequest {
        query: "in:devices limit:50".to_string(),
        limit: None,
        cursor: Some(encode_cursor(100, &config.cursor_secret).expect("cursor")),
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request.clone()).expect("page at cap");
    assert!(response.pagination.next_cursor.is_none());
    request.cursor = Some(encode_cursor(150, &config.cursor_secret).expect("cursor"));
    assert!(translate_request(&config, request).is_err());
}

#[test]
fn translate_downsample_respects_value_field() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:memory_metrics time:last_7d bucket:5m agg:avg value_field:used_bytes limit:10"
            .to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let sql = response.sql.to_lowercase();

    assert!(
        sql.contains("avg(\"used_bytes\")"),
        "expected downsample to average used_bytes, got: {}",
        response.sql
    );
    assert!(
        sql.contains("timestamp >= $1 and timestamp < $2"),
        "expected raw downsample to preserve exact window bounds, got: {}",
        response.sql
    );
}

#[test]
fn translate_rate_downsample_orders_by_bucket_and_series() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:snmp time:last_1h bucket:5m agg:rate series:if_index limit:25".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let sql = response.sql.to_lowercase();

    assert!(
        sql.contains("lag(value) over"),
        "expected rate downsample window query, got: {}",
        response.sql
    );
    assert!(
        sql.contains(
            "partition by gateway_id, coalesce(agent_id, ''), metric_type, metric_name, series_key"
        ),
        "expected rate LAG to partition by raw polling series, got: {}",
        response.sql
    );
    assert!(
        !sql.contains("partition by if_index::text"),
        "rate LAG must not partition by the display series alone, got: {}",
        response.sql
    );
    assert!(
        sql.contains("order by 1 asc, 2 asc nulls first"),
        "expected stable rate downsample ordering by bucket+series, got: {}",
        response.sql
    );
}

#[test]
fn translate_rate_downsample_is_counter_wrap_aware() {
    // A busy 1 Gbps link stores 32-bit Counter32 octets that wrap inside the poll
    // interval. The rate CTE must recover the real delta by adding the counter modulus
    // on a decrease (instead of dropping the wrapped sample as NULL), branching on the
    // per-sample counter_width column.
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:snmp metric_name:\"ifOutOctets\" time:last_1h bucket:5m agg:rate series:if_index limit:25"
            .to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let sql = response.sql.to_lowercase();

    assert!(
        sql.contains("counter_width = 32"),
        "expected explicit 32-bit wrap branch, got: {}",
        response.sql
    );
    assert!(
        sql.contains("counter_width = 64"),
        "expected explicit 64-bit wrap branch, got: {}",
        response.sql
    );
    assert!(
        sql.contains("4294967296"),
        "expected 2^32 modulus added on wrap, got: {}",
        response.sql
    );
    assert!(
        sql.contains("18446744073709551616"),
        "expected 2^64 modulus added on HC wrap, got: {}",
        response.sql
    );
    assert!(
        sql.contains("metadata->>'max_counter_rate_per_second'"),
        "expected producer-supplied plausibility ceiling extraction, got: {}",
        response.sql
    );
    assert!(
        sql.contains("max_rate_per_second is not null"),
        "expected 64-bit wrap salvage to require a plausibility ceiling, got: {}",
        response.sql
    );
    assert!(
        sql.contains("coalesce(max_rate_per_second, 4294967296)"),
        "expected 32-bit wrap salvage to be plausibility-bounded, got: {}",
        response.sql
    );
    // The unknown-width legacy branch only assumes a 32-bit wrap when the previous value
    // still fit in 32 bits; a larger prev value is treated as a genuine reset.
    assert!(
        sql.contains("prev_value < 4294967296"),
        "expected unknown-width 32-bit heuristic guard, got: {}",
        response.sql
    );
    // The old unconditional drop-on-decrease must be gone for counter_width tables.
    assert!(
        !sql.contains("when value < prev_value then null"),
        "expected wrap-aware CTE to replace the drop-on-decrease rule, got: {}",
        response.sql
    );
}

#[test]
fn translate_graph_dql_rejects_mutations() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: r#"in:graph dql:"mutation { set { _:x <dgraph.type> \"Device\" } }""#.to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let err = translate_request(&config, request).expect_err("should reject write dql");
    assert!(
        err.to_string().to_lowercase().contains("read-only")
            || err.to_string().to_lowercase().contains("mutation"),
        "expected mutation refusal, got: {err}"
    );
}

#[test]
fn translate_graph_dql_requires_dql() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:graph_dql limit:10".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let err = translate_request(&config, request).expect_err("should require dql");
    assert!(
        err.to_string().to_lowercase().contains("dql"),
        "expected missing dql error, got: {err}"
    );
}

#[test]
fn translate_graph_dql_is_not_sql() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: r#"in:graph dql:'{ q(func: type(Device)) { device.id } }'"#.to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let err = translate_request(&config, request).expect_err("graph_dql is not SQL");
    assert!(
        err.to_string().to_lowercase().contains("not sql"),
        "expected not-SQL error, got: {err}"
    );
}

#[test]
fn translate_device_graph_is_not_sql() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:device_graph device_id:sr:host01.example.com include_topology:false".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let err = translate_request(&config, request).expect_err("device_graph reads Dgraph");
    assert!(
        err.to_string().to_lowercase().contains("not sql"),
        "expected not-SQL error, got: {err}"
    );
}
#[test]
fn translate_device_filtered_hourly_downsample_routes_to_timeseries_cagg() {
    // Regression: device-detail metric charts filter by metric_type/metric_name and group by
    // device_id over multi-hour windows. These only touch CAGG group keys, so an hourly bucket
    // must route to `timeseries_metrics_hourly` instead of re-aggregating the raw hypertable.
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics metric_type:\"snmp\" metric_name:\"ifHCInOctets\" time:last_24h bucket:1h agg:avg series:device_id limit:1000".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let sql = response.sql.to_lowercase();

    assert!(
        sql.contains("from timeseries_metrics_hourly"),
        "expected device-filtered hourly downsample to read the CAGG, got: {}",
        response.sql
    );
    // Each hour weighs by the samples it holds, so the bucket is the average of the raw
    // rows (as the StarRocks rollup computes it), not the mean of the hourly means.
    assert!(
        sql.contains(
            "sum(avg_value * sample_count)::double precision / nullif(sum(sample_count), 0)::double precision as value"
        ),
        "expected the sample-weighted average of the CAGG avg column, got: {}",
        response.sql
    );
    assert!(
        !sql.contains("avg(avg_value)"),
        "the mean of the hourly means must not come back, got: {}",
        response.sql
    );
    assert!(
        sql.contains("bucket >= time_bucket('1 hour'"),
        "expected CAGG bucket bounds, got: {}",
        response.sql
    );
}

#[test]
fn translate_agent_filtered_hourly_downsample_stays_on_raw_hypertable() {
    // agent_id is NOT a CAGG group key (it was collapsed during materialization), so an
    // agent-filtered query must stay on the raw hypertable to remain correct.
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics metric_type:\"snmp\" metric_name:\"ifHCInOctets\" agent_id:\"default-agent\" time:last_24h bucket:1h agg:avg series:device_id limit:1000".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let sql = response.sql.to_lowercase();

    assert!(
        !sql.contains("timeseries_metrics_hourly"),
        "agent_id-filtered query must not route to the CAGG, got: {}",
        response.sql
    );
    assert!(
        sql.contains("avg(value) as value"),
        "expected raw-column aggregation, got: {}",
        response.sql
    );
}

#[test]
fn translate_subhour_device_filtered_downsample_stays_on_raw_hypertable() {
    // A 5-minute bucket cannot be served by the hourly CAGG even with CAGG-safe filters.
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics metric_type:\"snmp\" metric_name:\"ifHCInOctets\" time:last_24h bucket:5m agg:avg series:device_id limit:1000".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    assert!(
        !response
            .sql
            .to_lowercase()
            .contains("timeseries_metrics_hourly"),
        "sub-hour bucket must not route to the hourly CAGG, got: {}",
        response.sql
    );
}

#[test]
fn translate_hourly_max_downsample_reads_cagg_max_value_column() {
    // MIN/MAX must read the matching pre-aggregated column so max-of-maxes / min-of-mins stays
    // exact when serving from the CAGG.
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics metric_type:\"snmp\" metric_name:\"ifHCInOctets\" device_id:\"abc\" time:last_24h bucket:1h agg:max limit:1000".to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let sql = response.sql.to_lowercase();
    assert!(
        sql.contains("from timeseries_metrics_hourly"),
        "expected CAGG source for device-filtered hourly max, got: {}",
        response.sql
    );
    assert!(
        sql.contains("max(max_value) as value"),
        "expected max-of-maxes over the CAGG max column, got: {}",
        response.sql
    );
}

// A `bucket:` chart always renders oldest-first, but `sort:time:desc limit:N` is asking
// which END of the window survives the LIMIT. The ordering used to be hardcoded ascending
// and `plan.order` was discarded, so a 30-day chart at `bucket:5m limit:100` silently
// returned the OLDEST 100 buckets and stopped two weeks short of now.
#[test]
fn translate_downsample_sort_desc_truncates_from_the_newest_bucket() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query:
            "in:timeseries_metrics metric_type:snmp metric_name:ifInOctets time:last_30d bucket:5m agg:sum value_field:value series:device_id sort:time:desc limit:100"
                .to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let sql = response.sql.to_lowercase();

    assert!(
        sql.contains("order by 1 desc, 2 asc nulls first"),
        "sort:time:desc must truncate from the newest bucket: {sql}"
    );
    assert!(
        sql.trim_end()
            .ends_with("order by 1 asc, 2 asc nulls first"),
        "rows must still come back oldest-first for charting: {sql}"
    );
}

// No `sort:` means no opinion about which end to keep, so the pre-existing ascending
// truncation is preserved -- this change only reacts to an explicit descending sort.
#[test]
fn translate_downsample_without_sort_keeps_ascending_truncation() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());
    let request = QueryRequest {
        query: "in:timeseries_metrics metric_type:snmp metric_name:ifInOctets time:last_30d bucket:5m agg:sum value_field:value series:device_id limit:100"
            .to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = translate_request(&config, request).expect("translation should succeed");
    let sql = response.sql.to_lowercase();

    assert!(
        !sql.contains("order by 1 desc"),
        "an unsorted downsample must not flip the truncation direction: {sql}"
    );
    assert!(
        !sql.contains(") windowed"),
        "an unsorted downsample must not grow the truncation wrapper: {sql}"
    );
    assert!(
        sql.contains("order by 1 asc, 2 asc nulls first"),
        "expected the plain ascending tail: {sql}"
    );
}

// The metric CAGG union path and the rate path build their SQL separately from the standard
// aggregation path, so each needs its own proof that `sort:` reaches the tail.
#[test]
fn translate_downsample_sort_desc_applies_on_cagg_and_rate_paths() {
    let config = crate::config::AppConfig::embedded("postgres://unused/db".to_string());

    for query in [
        // Routes to timeseries_metrics_hourly via build_cagg_union_sql.
        "in:timeseries_metrics metric_type:snmp metric_name:ifInOctets time:last_30d bucket:1h agg:avg value_field:value sort:time:desc limit:25",
        // Routes to the rate CTE path.
        "in:snmp time:last_1h bucket:5m agg:rate series:if_index sort:time:desc limit:25",
    ] {
        let request = QueryRequest {
            query: query.to_string(),
            limit: None,
            cursor: None,
            direction: QueryDirection::Next,
            mode: None,
            permitted_signals: None,
        };

        let response = translate_request(&config, request).expect("translation should succeed");
        let sql = response.sql.to_lowercase();

        assert!(
            sql.contains("order by 1 desc, 2 asc nulls first"),
            "{query} must truncate from the newest bucket: {sql}"
        );
        assert!(
            sql.trim_end()
                .ends_with("order by 1 asc, 2 asc nulls first"),
            "{query} must still return rows oldest-first: {sql}"
        );
    }
}

/// `src_cidr:<n>` groups by the subnet, not the host, and names the column with its
/// prefix length. Past 32 bits an IPv4 address is masked at its own width.
#[test]
fn translate_flows_cidr_grouping_names_one_subnet_column_on_starrocks() {
    let config = test_config();
    let sql_for = |query: &str, mode: Option<&str>| {
        translate_request(
            &config,
            QueryRequest {
                query: query.to_string(),
                limit: None,
                cursor: None,
                direction: QueryDirection::Next,
                mode: mode.map(str::to_string),
                permitted_signals: None,
            },
        )
        .unwrap_or_else(|err| panic!("{query} ({mode:?}): {err:?}"))
        .sql
    };
    let query = r#"in:flows time:last_1h stats:"sum(bytes_total) as total_bytes by src_cidr:24, dst_cidr:48" sort:total_bytes:desc"#;

    let starrocks = sql_for(query, Some("starrocks"));
    assert!(
        starrocks.contains("f.src_cidr_24 AS src_cidr_24, f.dst_cidr_48 AS dst_cidr_48"),
        "{starrocks}"
    );
    assert!(
        starrocks.contains("'/24') END, array_map(h -> ")
            && starrocks.contains("'/48') END, array_map(h -> "),
        "{starrocks}"
    );

    for mode in [Some("starrocks"), Some("starrocks_raw")] {
        let err = translate_request(
            &config,
            QueryRequest {
                query: r#"in:flows time:last_1h stats:"count(*) as flows by src_cidr:129""#
                    .to_string(),
                limit: None,
                cursor: None,
                direction: QueryDirection::Next,
                mode: mode.map(str::to_string),
                permitted_signals: None,
            },
        )
        .expect_err("a prefix longer than an IPv6 address");
        assert!(
            err.to_string()
                .contains("CIDR prefix length must be <= 128 (got 129)"),
            "{mode:?}: {err}"
        );
    }
}

#[test]
fn cnpg_rejects_flows_and_attributed_flows_across_all_shapes() {
    let config = test_config();
    for entity in ["flows", "attributed_flows"] {
        for shape in [
            "limit:5",
            "stats:sum(bytes_total) as bytes by app",
            "rollup_stats:traffic",
            "bucket:5m agg:sum value_field:bytes_total",
        ] {
            let query = format!("in:{entity} time:last_1h {shape}");
            let err = translate_request(
                &config,
                QueryRequest {
                    query: query.clone(),
                    limit: None,
                    cursor: None,
                    direction: QueryDirection::Next,
                    mode: None,
                    permitted_signals: None,
                },
            )
            .expect_err(&format!("CNPG mode must reject {query}"));
            assert!(
                err.to_string()
                    .contains("flows require the StarRocks telemetry warehouse"),
                "{query}: {err}"
            );
        }
    }
}

/// Helper: translate a query string end-to-end, as a client would.
fn translate_query(query: &str) -> std::result::Result<String, crate::error::ServiceError> {
    let config = test_config();
    let request = QueryRequest {
        query: query.to_string(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    crate::query::translate::translate_request(&config, request).map(|response| response.sql)
}

#[test]
fn translate_devices_hostname_order_preserves_direction_and_uid_tiebreaker() {
    for (sort, expected) in [
        (
            "hostname:asc",
            "\"ocsf_devices\".\"hostname\" ASC, \"ocsf_devices\".\"uid\" ASC",
        ),
        (
            "hostname:desc",
            "\"ocsf_devices\".\"hostname\" DESC, \"ocsf_devices\".\"uid\" ASC",
        ),
        (
            "type_id:asc,hostname:desc",
            "\"ocsf_devices\".\"type_id\" ASC, \"ocsf_devices\".\"hostname\" DESC, \"ocsf_devices\".\"uid\" ASC",
        ),
    ] {
        let query = format!("in:devices type:\"IP Cameras\" is_active:true sort:{sort}");
        let sql = translate_query(&query).expect("hostname query should translate");
        let order = sql.split(" ORDER BY ").nth(1).expect("ORDER BY clause");
        assert!(order.starts_with(expected), "{query}: {sql}");
        println!("{query}\n{sql}");
    }
}

/// Before this was fixed, this exact query succeeded and returned a fleet-wide
/// average: the stats path discarded the tag predicate and emitted SQL carrying
/// only the two time-bound binds. Nothing surfaced the difference, so the number
/// looked plausible and scoped when it was neither.
#[test]
fn translate_timeseries_tag_filter_reaches_the_sql() {
    let sql = translate_query(
        "in:timeseries_metrics tags.site_code:ORD stats:avg(value) as v by device_id time:last_1h",
    )
    .expect("tag filter should translate");

    assert!(
        sql.contains("tags->>'site_code'"),
        "the site predicate must reach the SQL: {sql}"
    );
}

#[test]
fn translate_timeseries_tag_grouping_reaches_the_sql() {
    let sql = translate_query(
        "in:timeseries_metrics stats:sum(value) as clients by tags.site_code time:last_1h",
    )
    .expect("tag grouping should translate");

    assert!(
        sql.contains("tags->>'site_code' AS group_value_0"),
        "the tag group expression must reach the SQL: {sql}"
    );
}

/// The stats and non-stats paths must agree. Adding `stats:` used to turn a
/// hard error into a silently unfiltered result.
#[test]
fn translate_timeseries_unknown_filter_errors_with_and_without_stats() {
    let with_stats = translate_query(
        "in:timeseries_metrics nonsense_field:x stats:avg(value) as v by device_id time:last_1h",
    );
    let without_stats = translate_query("in:timeseries_metrics nonsense_field:x time:last_1h");

    assert!(
        with_stats.is_err(),
        "adding stats: must not turn an error into a silently unfiltered result"
    );
    assert!(without_stats.is_err());
}

/// The fleet-aggregate shape that `stats:` cannot express, because `stats:` has
/// no bucketing: a 20-minute window over a 10-minute poll sums two polls and
/// reports roughly double. Bucketing at the poll cadence and splitting by tag
/// gives one poll per series per bucket.
#[test]
fn translate_timeseries_series_split_by_tag() {
    let sql = translate_query(
        "in:timeseries_metrics metric_name:aruba.ssid.client_count time:last_1h bucket:10m agg:sum series:tags.ssid",
    )
    .expect("tag series split should translate");

    assert!(
        sql.contains("tags->>'ssid'"),
        "the tag must reach the series expression: {sql}"
    );
}

#[test]
fn translate_timeseries_series_rejects_unsafe_tag_key() {
    assert!(
        translate_query("in:timeseries_metrics time:last_1h bucket:10m agg:avg series:tags.a'b")
            .is_err(),
        "an unsafe series tag key must be rejected"
    );
}

/// Filters accepted `tags.<key>` on the raw and stats paths, and `series:` could
/// split a bucketed aggregate by a tag — but a bucketed query could not be
/// SCOPED to one. "Clients per site over time" worked while "clients at ORD over
/// time" did not.
#[test]
fn translate_downsample_tag_filter_reaches_the_sql() {
    let sql = translate_query(
        "in:timeseries_metrics metric_name:aruba.ssid.client_count tags.site_code:ORD time:last_1h bucket:10m agg:sum series:tags.ssid",
    )
    .expect("downsample tag filter should translate");

    assert!(
        sql.contains("tags->>'site_code'"),
        "the site predicate must reach the SQL: {sql}"
    );
    assert!(
        sql.contains("tags->>'ssid'"),
        "the series split must survive alongside it: {sql}"
    );
}

#[test]
fn translate_downsample_tag_filter_rejects_unsafe_keys() {
    for bad in ["tags.a'b", "tags.a\"b", "tags.", "tags.a b"] {
        let query = format!(
            "in:timeseries_metrics {bad}:x time:last_1h bucket:10m agg:sum series:metric_name"
        );
        assert!(
            translate_query(&query).is_err(),
            "{bad} must be rejected as a downsample filter key"
        );
    }
}

/// An unknown field must still error rather than being dropped — the failure
/// mode that made the stats path report fleet-wide numbers as though scoped.
#[test]
fn translate_downsample_unknown_filter_still_errors() {
    assert!(
        translate_query(
            "in:timeseries_metrics nonsense_field:x time:last_1h bucket:10m agg:sum series:metric_name"
        )
        .is_err(),
        "an inapplicable downsample filter must not be silently dropped"
    );
}

/// Before this, `stats:` on the alerts entity was **ignored entirely** — the
/// generated SQL was byte-identical to a plain row query, so a caller asking
/// for counts got a page of raw alert rows with a 200 and no indication that
/// the aggregation had been dropped.
#[test]
fn translate_alerts_stats_actually_aggregates() {
    let sql = translate_query("in:alerts stats:count() as n by severity")
        .expect("alerts stats should translate");

    assert!(sql.contains("COUNT(*)"), "no aggregate in: {sql}");
    assert!(
        sql.contains("GROUP BY src.severity"),
        "no grouping in: {sql}"
    );
    assert!(
        sql.contains("jsonb_build_object('severity'"),
        "the group value must be projected: {sql}"
    );
}

/// The stats SQL wraps the row query rather than rebuilding its WHERE clause,
/// so a filter cannot be honoured when listing and ignored when counting.
#[test]
fn translate_alerts_stats_keeps_the_row_filters() {
    let sql = translate_query("in:alerts severity:critical stats:count() as n by status")
        .expect("filtered alerts stats should translate");

    assert!(
        sql.contains("\"alerts\".\"severity\""),
        "filter dropped: {sql}"
    );
    assert!(sql.contains("GROUP BY src.status"));
}

#[test]
fn translate_alerts_stats_groups_by_device_identity() {
    let sql = translate_query("in:alerts stats:count() as n by device_uid")
        .expect("device grouping should translate");

    assert!(sql.contains("GROUP BY src.device_uid"), "{sql}");
}

#[test]
fn translate_alerts_stats_supports_multiple_group_fields() {
    let sql = translate_query("in:alerts stats:count() as n by severity,status")
        .expect("multi-field grouping should translate");

    assert!(sql.contains("GROUP BY src.severity, src.status"), "{sql}");
}

/// Grouping by a free-text column yields one group per alert — a row listing
/// wearing an aggregate's clothes — so it is rejected rather than answered.
#[test]
fn translate_alerts_stats_rejects_ungroupable_fields() {
    for field in ["title", "description", "metadata", "nonsense"] {
        let query = format!("in:alerts stats:count() as n by {field}");
        assert!(
            translate_query(&query).is_err(),
            "{field} must not be groupable"
        );
    }
}

/// metric_value is whatever tripped a threshold; its mean across unrelated
/// rules is a number nobody should act on.
#[test]
fn translate_alerts_stats_rejects_non_count_aggregations() {
    for agg in [
        "avg(metric_value)",
        "sum(metric_value)",
        "max(metric_value)",
    ] {
        let query = format!("in:alerts stats:{agg} as n by severity");
        assert!(translate_query(&query).is_err(), "{agg} must be rejected");
    }
}

#[test]
fn translate_alerts_stats_supports_ungrouped_distinct_and_tags_site() {
    let ungrouped =
        translate_query("in:alerts stats:count() as n").expect("ungrouped alerts stats");
    assert!(ungrouped.contains("COUNT(*)::bigint"), "{ungrouped}");
    assert!(!ungrouped.contains("GROUP BY"), "{ungrouped}");

    let distinct = translate_query(
        r#"in:alerts stats:"count() as total, count(distinct device_uid) as devices""#,
    )
    .expect("distinct alerts stats");
    assert!(
        distinct.contains("COUNT(DISTINCT src.device_uid)::bigint"),
        "{distinct}"
    );

    let by_site = translate_query("in:alerts stats:count() as n by tags.site")
        .expect("alerts tags.site stats");
    assert!(
        by_site.contains("LEFT JOIN platform.ocsf_devices d ON d.uid = src.device_uid"),
        "{by_site}"
    );
    assert!(
        by_site.contains("GROUP BY COALESCE(d.tags->>'site', 'Unknown')"),
        "{by_site}"
    );
}

/// The alias is interpolated into SQL as a JSON key.
#[test]
fn translate_alerts_stats_rejects_unsafe_aliases() {
    for alias in ["n'; DROP TABLE alerts--", "a b", "a-b", ""] {
        let query = format!("in:alerts stats:count() as {alias} by severity");
        assert!(
            translate_query(&query).is_err(),
            "alias {alias:?} must be rejected"
        );
    }
}

#[test]
fn translate_alerts_rows_are_unchanged_without_stats() {
    let sql = translate_query("in:alerts severity:critical").expect("row query still translates");

    assert!(
        !sql.contains("COUNT(*)"),
        "a row query must not aggregate: {sql}"
    );
    assert!(!sql.contains("jsonb_build_object"), "{sql}");
}

/// The fleet-total shape for cumulative counters kept per (controller, server)
/// pair. `agg:rate` averages them, which understates the total by the number of
/// controllers reporting each server.
#[test]
fn translate_rate_sum_end_to_end() {
    let sql = translate_query(
        "in:timeseries_metrics metric_name:aruba.radius.requests_total time:last_6h bucket:30m agg:rate_sum series:tags.radius_server",
    )
    .expect("rate_sum should translate");

    assert!(sql.contains("SUM(rate_value)"), "{sql}");
    assert!(sql.contains("tags->>'radius_server'"), "{sql}");
}

#[test]
fn translate_rejects_unknown_agg_and_names_rate_sum() {
    let err = translate_query(
        "in:timeseries_metrics time:last_6h bucket:30m agg:nonsense series:metric_name",
    )
    .expect_err("an unknown agg must be rejected");

    assert!(
        err.to_string().contains("rate_sum"),
        "the error should advertise the new agg: {err}"
    );
}

/// The CNPG metric and event builders close the window half-open, like the StarRocks
/// dialect and the CNPG flow and MTR builders: a sample stamped exactly on `end` belongs
/// to the next window, so two adjacent chart windows never count it twice. Each case is a
/// different builder: the raw metric list, raw metric stats, the raw bucketed read, the
/// events list and count, and the logs list and stats.
#[test]
fn translate_metric_and_event_windows_are_half_open() {
    let window = "time:[2026-06-01T00:00:00Z,2026-06-01T01:00:00Z]";
    let end = "2026-06-01T01:00:00+00:00";
    let cases = [
        (
            format!("in:timeseries_metrics {window} limit:10"),
            "\"timeseries_metrics\".\"timestamp\" < $",
        ),
        (
            format!("in:timeseries_metrics {window} stats:sum(value) as total by device_id"),
            "timestamp >= $1 AND timestamp < $2",
        ),
        (
            format!("in:timeseries_metrics {window} bucket:5m agg:sum limit:20"),
            "timestamp >= $1 AND timestamp < $2",
        ),
        (
            format!("in:events {window} limit:10"),
            "\"ocsf_events\".\"time\" < $",
        ),
        (
            format!("in:security_findings {window} stats:count() as total"),
            "\"ocsf_events\".\"time\" < $",
        ),
        (format!("in:logs {window} limit:10"), "timestamp < $2"),
        (
            format!("in:logs {window} stats:count() as total"),
            "timestamp < $2",
        ),
    ];

    for (query, upper_bound) in cases {
        let config = test_config();
        let request = QueryRequest {
            query: query.clone(),
            limit: None,
            cursor: None,
            direction: QueryDirection::Next,
            mode: None,
            permitted_signals: None,
        };
        let response = crate::query::translate::translate_request(&config, request)
            .unwrap_or_else(|err| panic!("{query}: should translate: {err}"));

        assert!(
            response.sql.contains(upper_bound),
            "{query}: expected the half-open bound `{upper_bound}`, got: {}",
            response.sql
        );
        assert!(
            !response.sql.contains("<= $"),
            "{query}: the window must not be closed at its end, got: {}",
            response.sql
        );
        assert!(
            response
                .params
                .iter()
                .any(|param| matches!(param, BindParam::Timestamptz(value) if value == end)),
            "{query}: the window end must be bound, got: {:?}",
            response.params
        );
    }
}

/// A whole-hour-multiple bucket is scored on the hourly rollup on both dialects, even when
/// the aggregate (here SUM) is one CNPG's own hourly CAGG cannot serve and the raw table
/// answers instead. The StarRocks dialect widens such a query's window to the full hour
/// holding `end` regardless of which table it reads (`hourly_rollup`/`time_predicate` in
/// `starrocks.rs`), so a sample stamped exactly on `end` lands in the hour bucket starting at
/// `end`. A plain half-open bound on CNPG's raw read would drop that sample instead, so the
/// raw downsample builder must widen the same way whenever the shape qualifies.
#[test]
fn translate_hourly_bucket_sum_widens_like_the_starrocks_rollup() {
    let config = test_config();
    let query = "in:timeseries_metrics time:[2026-06-01T07:00:00Z,2026-06-01T08:00:00Z] metric_type:\"parity.edge\" bucket:1h agg:sum limit:10".to_string();
    let request = QueryRequest {
        query: query.clone(),
        limit: None,
        cursor: None,
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let response = crate::query::translate::translate_request(&config, request)
        .unwrap_or_else(|err| panic!("{query}: should translate: {err}"));
    let sql = response.sql.to_lowercase();

    assert!(
        sql.contains("timestamp >= time_bucket('1 hour', $1::timestamptz)"),
        "expected the widened hourly lower bound, got: {}",
        response.sql
    );
    assert!(
        sql.contains("timestamp < time_bucket('1 hour', $2::timestamptz) + interval '1 hour'"),
        "expected the widened hourly upper bound, got: {}",
        response.sql
    );
}

/// `agg:last` returns the newest sample per series and bucket, so a map can
/// place each asset where it is now rather than at the average of its track.
/// It has no pre-aggregated column, so it must never be routed to a rollup.
#[test]
fn downsample_last_takes_the_newest_sample_per_series() {
    let config = test_config();
    for query in [
        "in:timeseries_metrics metric_name:drone.position.lat time:last_2m bucket:2m agg:last series:tags.asset_id",
        "in:timeseries_metrics metric_name:drone.position.lat time:last_30d bucket:1h agg:latest series:tags.asset_id",
    ] {
        let request = QueryRequest {
            query: query.to_string(),
            limit: None,
            cursor: None,
            direction: QueryDirection::Next,
            mode: None,
            permitted_signals: None,
        };
        let response = translate_request(&config, request).expect("translation should succeed");
        assert!(
            response
                .sql
                .contains("(array_agg(value ORDER BY timestamp DESC))[1] AS value"),
            "{}",
            response.sql
        );
        assert!(
            !response.sql.contains("timeseries_metrics_hourly"),
            "agg:last must stay on the raw table: {}",
            response.sql
        );
    }
}

#[test]
fn downsample_rejects_unknown_aggregates_with_the_full_list() {
    let err = parser::parse("in:timeseries_metrics bucket:5m agg:median").unwrap_err();
    assert!(err.to_string().contains("rate_sum|last"), "{err}");
}

#[test]
fn security_events_translation_is_bound_and_stably_paginated() {
    let config = test_config();
    let request = QueryRequest {
        query: "in:security_events kind:login_failed severity:critical actor_id:invented-actor ip:192.0.2.8 route:/login correlation_id:invented-correlation search:denied sort:occurred_at:desc limit:25".into(),
        limit: None,
        cursor: Some(encode_cursor(25, &config.cursor_secret).unwrap()),
        direction: QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };
    let result = translate_request(&config, request).unwrap();
    assert!(result.sql.contains("FROM platform.security_events"));
    assert!(result.sql.contains("ORDER BY occurred_at DESC, id DESC"));
    assert!(
        result
            .sql
            .contains("occurred_at >= $1 AND occurred_at <= $2")
    );
    assert!(
        result.sql.contains("LIMIT $13 OFFSET $14"),
        "{}",
        result.sql
    );
    assert_eq!(result.params.len(), 14);
    for value in [
        "login_failed",
        "critical",
        "invented-actor",
        "192.0.2.8",
        "/login",
        "invented-correlation",
        "%denied%",
    ] {
        assert!(!result.sql.contains(value));
        assert!(
            result
                .params
                .iter()
                .any(|param| matches!(param, BindParam::Text(text) if text == value))
        );
    }
    assert!(matches!(result.params[12], BindParam::Int(25)));
    assert!(matches!(result.params[13], BindParam::Int(25)));
}

#[test]
fn security_events_text_operators_preserve_polarity_and_values() {
    let config = test_config();
    for field in [
        "kind",
        "severity",
        "actor_id",
        "ip",
        "route",
        "correlation_id",
        "id",
    ] {
        let column = if field == "id" { "id::text" } else { field };
        for (value, positive, negative) in [
            (
                "invented",
                format!("{column} = $3"),
                format!("({column} IS NULL OR {column} <> $3)"),
            ),
            (
                "%invented%",
                format!("{column} ILIKE $3"),
                format!("({column} IS NULL OR {column} NOT ILIKE $3)"),
            ),
            (
                "(first,second)",
                format!("{column} = ANY($3)"),
                format!("({column} IS NULL OR NOT ({column} = ANY($3)))"),
            ),
        ] {
            for (prefix, predicate) in [("", &positive), ("!", &negative)] {
                let request = QueryRequest {
                    query: format!("in:security_events {prefix}{field}:{value}"),
                    limit: None,
                    cursor: None,
                    direction: QueryDirection::Next,
                    mode: None,
                    permitted_signals: None,
                };
                let result = translate_request(&config, request).unwrap();
                assert!(result.sql.contains(predicate), "{}", result.sql);
                if value.starts_with('(') {
                    assert!(
                        matches!(&result.params[2], BindParam::TextArray(values) if values == &["first", "second"])
                    );
                } else {
                    assert!(matches!(&result.params[2], BindParam::Text(text) if text == value));
                }
            }
        }
    }
}

#[test]
fn security_events_search_lists_and_negation_keep_patterns_literal() {
    let config = test_config();
    for (value, patterns) in [
        ("%literal_", vec![r"%\%literal\_%"]),
        (
            r"(login,%literal_,path\part)",
            vec!["%login%", r"%\%literal\_%", r"%path\\part%"],
        ),
    ] {
        for prefix in ["", "!"] {
            let request = QueryRequest {
                query: format!("in:security_events {prefix}search:{value}"),
                limit: None,
                cursor: None,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            };
            let result = translate_request(&config, request).unwrap();
            assert_eq!(result.sql.contains("NOT (COALESCE"), prefix == "!");
            assert_eq!(result.sql.matches(" ILIKE $").count(), patterns.len() * 4);
            for (index, pattern) in patterns.iter().enumerate() {
                for param in &result.params[2 + index * 4..6 + index * 4] {
                    assert!(matches!(param, BindParam::Text(text) if text == pattern));
                }
            }
        }
    }
}

#[test]
fn security_events_refuses_unsupported_queries() {
    let config = test_config();
    for query in [
        "in:audit_events limit:1",
        "in:security_events details:secret",
        "in:security_events sort:details:desc",
        "in:security_events stats:count() as n",
        "in:security_events severity>warning",
    ] {
        let request = QueryRequest {
            query: query.into(),
            limit: None,
            cursor: None,
            direction: QueryDirection::Next,
            mode: None,
            permitted_signals: None,
        };
        assert!(translate_request(&config, request).is_err(), "{query}");
    }
}

#[test]
fn log_cookbook_grouped_stats_translate_on_both_backends() {
    for mode in [None, Some("starrocks".to_string())] {
        for (groups, group_sql) in [
            ("severity_text", "GROUP BY severity_text"),
            ("service_name", "GROUP BY service_name"),
            (
                "service_name,severity_text",
                "GROUP BY service_name, severity_text",
            ),
        ] {
            let query = format!("in:logs time:last_24h stats:count() as total by {groups}");
            let ast = parser::parse(&query).unwrap();
            assert_eq!(ast.stats.as_ref().unwrap().aggregations[0].alias, "total");
            let mut request = request_for(&query);
            request.mode = mode.clone();
            let response = translate_request(&test_config(), request).expect("grouped logs stats");
            assert!(response.sql.contains(group_sql), "{}", response.sql);
            assert!(
                response.sql.to_lowercase().contains("count(*)"),
                "{}",
                response.sql
            );
            for field in groups.split(',') {
                assert!(response.sql.contains(field), "{}", response.sql);
            }
            if mode.is_none() {
                assert_eq!(max_dollar_placeholder(&response.sql), response.params.len());
            } else {
                assert!(!response.sql.contains('$'), "{}", response.sql);
            }
        }
    }
}

#[test]
fn log_cookbook_body_wildcards_translate_on_both_backends() {
    for mode in [None, Some("starrocks".to_string())] {
        for field in ["body", "message"] {
            for (prefix, negated) in [("", false), ("!", true)] {
                for suffix in ["", " stats:count() as total"] {
                    let mut request = request_for(&format!(
                        "in:logs {prefix}{field}:%GATEWAY% time:last_24h{suffix}"
                    ));
                    request.mode = mode.clone();
                    let response =
                        translate_request(&test_config(), request).expect("body wildcard");
                    if mode.is_none() {
                        if negated {
                            assert!(response.sql.contains("NOT ILIKE"), "{}", response.sql);
                        } else {
                            assert!(response.sql.contains("ILIKE"), "{}", response.sql);
                            assert!(!response.sql.contains("NOT ILIKE"), "{}", response.sql);
                        }
                        assert!(
                            response.sql.to_lowercase().contains("body"),
                            "{}",
                            response.sql
                        );
                        assert!(
                            response
                                .params
                                .iter()
                                .any(|p| matches!(p, BindParam::Text(v) if v == "%GATEWAY%"))
                        );
                    } else {
                        assert!(
                            response.sql.contains(if negated {
                                "LOWER(body) NOT LIKE '%gateway%'"
                            } else {
                                "LOWER(body) LIKE '%gateway%'"
                            }),
                            "{}",
                            response.sql
                        );
                        assert!(!response.sql.contains('$'), "{}", response.sql);
                    }
                }
            }
        }
    }
}

#[test]
fn grouped_log_stats_sort_and_bound_groups() {
    let response = translate_request(
        &test_config(),
        request_for(
            "in:logs time:last_24h stats:count() as total by severity_text sort:total:desc limit:7",
        ),
    )
    .unwrap();
    assert!(
        response
            .sql
            .contains("ORDER BY coalesce(COUNT(*), 0) DESC, severity_text ASC"),
        "{}",
        response.sql
    );
    assert!(
        response.sql.contains("LIMIT 7 OFFSET 0"),
        "{}",
        response.sql
    );
    for query in [
        "in:logs stats:count() as total by unsupported",
        "in:logs stats:count() as total by severity_text,",
        "in:logs stats:count() as severity_text by severity_text",
        "in:logs stats:count() as total by severity_text sort:service_name:desc",
    ] {
        assert!(
            translate_request(&test_config(), request_for(query)).is_err(),
            "{query}"
        );
    }
}

#[test]
fn datastores_filter_and_sort_by_used_percent() {
    // Byte counts cannot say how full a datastore is. A capacity check asks for
    // the fullest one, or for those at or above a percentage.
    let query = "in:virtualization_datastores used_percent:>=90 sort:used_percent:desc limit:1";
    let response =
        translate_request(&test_config(), request_for(query)).expect("used_percent translates");

    assert!(
        response
            .params
            .iter()
            .any(|param| matches!(param, BindParam::Int(90))),
        "the threshold must be a bound integer, not SQL text: {:?}",
        response.params
    );
    assert!(
        response.sql.contains("'device_uid', h.device_uid"),
        "datastores payload must project host device_uid so alerts can resolve the host: {}",
        response.sql
    );
}

#[test]
fn datastores_filter_by_host_device_uid() {
    let uid = "sr:5f1fc86e-e32c-4e49-981d-5881c013942c";
    for query in [
        format!("in:virtualization_datastores device_uid:\"{uid}\" limit:1"),
        format!("in:virtualization_datastores host_device_uid:\"{uid}\" limit:1"),
    ] {
        let response =
            translate_request(&test_config(), request_for(&query)).expect("datastore uid filter");
        assert!(
            response.sql.contains("h.device_uid"),
            "datastore device_uid filter must target joined host h.device_uid: {}",
            response.sql
        );
        assert!(
            response
                .params
                .iter()
                .any(|param| matches!(param, BindParam::Text(value) if value == uid)),
            "device_uid must be bound as text param: {:?}",
            response.params
        );
    }

    let refused = translate_request(
        &test_config(),
        request_for("in:virtualization_clusters device_uid:\"sr:1\""),
    );
    assert!(
        matches!(refused, Err(crate::error::ServiceError::InvalidRequest(_))),
        "clusters have no single device_uid"
    );
}

#[test]
fn used_percent_is_refused_where_it_has_no_meaning() {
    for query in [
        // Only datastores have a used and a total size to compare.
        "in:virtualization_guests used_percent:>=90",
        "in:virtualization_hosts sort:used_percent:desc",
        // A percentage is a whole number.
        "in:virtualization_datastores used_percent:>=ninety",
    ] {
        let result = translate_request(&test_config(), request_for(query));
        assert!(
            matches!(result, Err(crate::error::ServiceError::InvalidRequest(_))),
            "{query} must be refused"
        );
    }
}

#[test]
fn guests_filter_by_runtime_state() {
    // Proxmox lists a paused guest as running. The runtime state is what tells
    // them apart, and "unknown" marks a guest whose state could not be read.
    let query = "in:virtualization_guests status:running runtime_state:unknown";
    let response =
        translate_request(&test_config(), request_for(query)).expect("runtime_state translates");

    assert!(
        response
            .params
            .iter()
            .any(|param| matches!(param, BindParam::Text(value) if value == "unknown")),
        "the state must be a bound value, not SQL text: {:?}",
        response.params
    );

    let refused = translate_request(
        &test_config(),
        request_for("in:virtualization_datastores runtime_state:unknown"),
    );
    assert!(
        matches!(refused, Err(crate::error::ServiceError::InvalidRequest(_))),
        "only guests have a runtime state"
    );
}

/// Core's horizon and trace layout reach the StarRocks summary compiler through
/// the embedding caller's config; without them a summary query is refused
/// rather than compiled against a guessed layout, while span queries
/// (partitioned on `timestamp` on both layouts) need neither.
#[test]
fn starrocks_summary_queries_need_the_layout_and_horizon_from_core() {
    use crate::config::{TraceLayout, TraceSummaryRead};

    let summary = "in:otel_trace_summaries time:last_24h sort:timestamp:desc limit:20";
    let starrocks = |query: &str| QueryRequest {
        mode: Some("starrocks".into()),
        ..request_for(query)
    };

    let err = translate_request(&test_config(), starrocks(summary))
        .expect_err("a StarRocks summary query without core's options must be refused");
    assert!(
        matches!(err, crate::error::ServiceError::InvalidRequest(_)),
        "unexpected error: {err:?}"
    );

    let with_layout = |layout| AppConfig {
        trace_summary_read: Some(TraceSummaryRead {
            horizon_seconds: 4 * 3600,
            layout,
        }),
        ..test_config()
    };
    let partitioned = translate_request(&with_layout(TraceLayout::Partitioned), starrocks(summary))
        .expect("partitioned summary compiles");
    assert!(
        partitioned.sql.contains("`day` >= '"),
        "{}",
        partitioned.sql
    );
    let legacy = translate_request(&with_layout(TraceLayout::Legacy), starrocks(summary))
        .expect("legacy summary compiles");
    assert!(!legacy.sql.contains("`day`"), "{}", legacy.sql);

    translate_request(
        &test_config(),
        starrocks("in:otel_traces time:last_1h sort:timestamp:desc limit:20"),
    )
    .expect("span listings need no summary options");

    // The CNPG builder has no `day` column and needs no options.
    translate_request(&test_config(), request_for(summary)).expect("CNPG summaries compile");
}

#[hegel::test]
fn anomaly_search_keeps_filters_and_page_bounds_in_bind_order(tc: hegel::TestCase) {
    use hegel::generators as gs;

    let entity = tc.draw(gs::sampled_from(&[
        "anomaly_episodes",
        "anomaly_transitions",
    ]));
    let detector = tc.draw(gs::sampled_from(&["spike", "drift", "central_seasonal"]));
    let uid = format!("episode-{}", tc.draw(gs::integers::<u32>()));
    let index = tc.draw(gs::integers::<i64>().min_value(1).max_value(65535));
    let limit = tc.draw(gs::integers::<i64>().min_value(1).max_value(50));
    let offset = tc.draw(gs::integers::<i64>().min_value(0).max_value(100));
    let config = test_config();
    let mut request = request_for(&format!(
        "in:{entity} time:last_7d episode_uid:{uid} detector:{detector} if_index:{index} limit:{limit}"
    ));
    request.cursor = Some(encode_cursor(offset, &config.cursor_secret).unwrap());
    let result = translate_request(&config, request).unwrap();
    assert_eq!(max_dollar_placeholder(&result.sql), result.params.len());
    assert!(!result.sql.contains(&uid));
    assert!(matches!(result.params.as_slice(), [
        BindParam::Timestamptz(_), BindParam::Timestamptz(_), BindParam::Text(key),
        BindParam::Text(kind), BindParam::Int(port), BindParam::Int(size), BindParam::Int(start)
    ] if *key == uid && kind == detector && *port == index && *size == limit && *start == offset));
}

#[test]
fn anomaly_search_refuses_unavailable_fields_and_unimplemented_aggregations() {
    for query in [
        "in:anomaly_episodes transition:clear",
        "in:anomaly_transitions status:open",
        "in:anomaly_transitions sort:last_payload:asc",
        "in:anomaly_episodes stats:count() as n by detector",
    ] {
        assert!(
            matches!(
                translate_request(&test_config(), request_for(query)),
                Err(ServiceError::InvalidRequest(_))
            ),
            "{query}"
        );
    }
}

#[test]
fn embedded_provider_limits_are_bounded_even_without_a_global_limit() {
    let mut config = AppConfig::embedded(String::new());
    for (query, expected) in [("in:cases", 20), ("in:recommendations limit:100", 100)] {
        let response = translate_request(&config, request_for(query)).unwrap();
        assert_eq!(response.pagination.limit, Some(expected));
    }
    assert!(translate_request(&config, request_for("in:cases limit:101")).is_err());

    config.max_limit = 5;
    let response = translate_request(&config, request_for("in:cases")).unwrap();
    assert_eq!(response.pagination.limit, Some(5));
    assert!(translate_request(&config, request_for("in:cases limit:6")).is_err());
}

#[test]
fn provider_reads_keep_host_cursors_and_history_out_of_sql() {
    let mut req = request_for(
        "in:recommendations history:true case_id:0001 revision:3 confidence:>=0.75 time:last_7d",
    );
    req.cursor = Some("opaque-host-cursor".into());
    req.mode = Some("starrocks".into());
    let response = translate_request(&test_config(), req).unwrap();
    assert!(response.sql.is_empty() && response.params.is_empty());
    assert!(response.viz.is_none());
    assert!(response.pagination.next_cursor.is_none() && response.pagination.prev_cursor.is_none());
    assert_eq!(response.pagination.limit, Some(20));
    let p = response.read_model.unwrap();
    assert_eq!(p["kind"], "provider");
    assert_eq!(p["version"], 1);
    assert_eq!(p["entity"], "recommendations");
    assert_eq!(p["cursor"], "opaque-host-cursor");
    assert_eq!(p["history"], true);
    assert_eq!(p["filters"][0]["value"], "0001");
    assert_eq!(p["filters"][1]["value"], 3);
    assert_eq!(p["filters"][2]["value"], 0.75);
    assert_eq!(p["filters"][2]["op"], "gte");
    assert_eq!(
        p["order"],
        serde_json::json!(["updated_at:desc", "id:desc", "revision:desc"])
    );
    assert!(p["time_range"]["start"].is_string());
    assert_eq!(p["limit"], 20);

    // Existing entities still decode/mint Rust cursors and keep legacy `history` filter handling.
    let existing = translate_request(&test_config(), request_for("in:devices limit:5")).unwrap();
    assert!(existing.pagination.next_cursor.is_some());
    let mut bad_existing_cursor = request_for("in:devices limit:5");
    bad_existing_cursor.cursor = Some("opaque-host-cursor".into());
    assert!(translate_request(&test_config(), bad_existing_cursor).is_err());
    let non_provider_history = crate::parser::parse("in:logs history:true").unwrap();
    assert_eq!(non_provider_history.filters[0].field, "history");
    assert!(matches!(non_provider_history.filters[0].op, FilterOp::Eq));
}

#[test]
fn provider_latest_and_count_windows() {
    let plan = |q| {
        translate_request(&test_config(), request_for(q))
            .unwrap()
            .read_model
            .unwrap()
    };
    let exact = plan("in:cases case_id:0001");
    assert_eq!(exact["history"], false);
    assert!(exact["time_range"].is_null());
    let exact_id = plan("in:cases id:case-0001");
    assert_eq!(exact_id["history"], false);
    assert!(exact_id["time_range"].is_null());
    let history_default = plan("in:cases history:true case_id:0001");
    assert_eq!(history_default["history"], true);
    assert_eq!(history_default["time_spec"]["value"], 24);
    assert!(history_default["time_range"]["start"].is_string());
    let list = plan("in:cases source_kind:events source_id:evt-1");
    assert_eq!(list["time_spec"]["value"], 24);
    assert_eq!(list["filters"].as_array().unwrap().len(), 2);
    let case_counts = plan(r#"in:cases stats:"count() as total by status""#);
    assert_eq!(case_counts["aggregate"]["group_by"], "status");
    assert_eq!(case_counts["aggregate"]["alias"], "total");
    let counts = plan(r#"in:recommendations stats:"count() as total by action""#);
    assert_eq!(counts["aggregate"]["group_by"], "action");
    assert_eq!(counts["aggregate"]["alias"], "total");
}

#[test]
fn provider_rejects_ambiguous_or_unbounded_queries() {
    for q in [
        "in:cases history:true",
        "in:cases history:true case_id:x case_id:y",
        "in:cases history:true case_id:(x,y)",
        "in:cases history:true case_id:0001 revision:0",
        "in:cases revision:2",
        "in:cases history:false",
        "in:cases action:review",
        "in:cases !status:open",
        "in:cases status:open%",
        r#"in:cases case_id:"bad id""#,
        "in:cases time:last_31d",
        "in:cases time:last_24h time:last_7d",
        "in:cases limit:101",
        "in:cases limit:10 limit:20",
        "in:cases sort:updated_at:desc",
        "in:cases order:id:asc",
        "in:cases mode:raw",
        "in:cases bucket:1h",
        "in:cases source_revision:2",
        "in:cases sources:x",
        "in:cases in:logs",
        "in:logs in:recommendations",
        "in:recommendations confidence:NaN",
        "in:recommendations confidence:>1.1",
        "in:cases stats:count() as n by action",
        "in:cases stats:count() by status",
        r#"in:cases stats:"count() as status by status""#,
        "in:recommendations history:true case_id:x stats:count() as n by action",
    ] {
        assert!(
            translate_request(&test_config(), request_for(q)).is_err(),
            "{q}"
        );
    }
    let mut req = request_for("in:cases");
    req.direction = QueryDirection::Prev;
    assert!(translate_request(&test_config(), req).is_err());

    let mut over_limit = request_for("in:cases");
    over_limit.limit = Some(101);
    assert!(translate_request(&test_config(), over_limit).is_err());

    let mut zero_limit = request_for("in:cases");
    zero_limit.limit = Some(0);
    assert!(translate_request(&test_config(), zero_limit).is_err());

    let mut ast_over_limit = request_for("in:cases limit:101");
    ast_over_limit.limit = Some(10);
    assert!(translate_request(&test_config(), ast_over_limit).is_err());
}

#[test]
fn resource_context_preserves_source_pages_and_binds() {
    let config = test_config();
    for (source, canonical, mode) in [
        ("activity", "events", None),
        ("alert", "alerts", None),
        ("logs", "logs", None),
        ("events", "events", Some("starrocks")),
        ("logs", "logs", Some("starrocks_raw")),
    ] {
        let base = format!("in:{source} time:[2025-02-10T04:00:00Z,2025-02-10T04:30:00Z]");
        let mut cursor = None;
        for page in 0..2 {
            let translate = |suffix: &str| {
                let mut req = request_for(&format!("{base} {suffix}"));
                req.mode = mode.map(str::to_owned);
                req.cursor = cursor.clone();
                translate_request(&config, req).unwrap()
            };
            let plain = translate("limit:20");
            let projected = translate("limit:120 CONTEXT:\"Resource\"");
            assert!(plain.read_model.is_none() && !plain.sql.is_empty());
            assert!(projected.sql.is_empty() && projected.params.is_empty());
            assert_eq!(
                projected.read_model.unwrap(),
                serde_json::json!({
                    "kind":"resource_context", "version":1, "entity":canonical,
                    "source":{"sql":plain.sql, "params":plain.params}
                })
            );
            assert_eq!(projected.pagination.limit, Some(20));
            assert_eq!(
                projected.pagination.next_cursor,
                plain.pagination.next_cursor
            );
            assert_eq!(
                projected.pagination.prev_cursor,
                plain.pagination.prev_cursor
            );
            assert_eq!(projected.pagination.prev_cursor.is_some(), page == 1);
            cursor = Some(projected.pagination.next_cursor.unwrap());
        }
    }
}

#[test]
fn resource_context_respects_smaller_limits_and_requires_scoped_execution() {
    let mut config = test_config();
    config.default_limit = 8;
    let mut req = request_for("context:resource in:events");
    let ast = parser::parse(&req.query).unwrap();
    assert!(build_query_plan(&config, &req, ast).is_err());
    for (limit, expected) in [(None, 8), (Some(3), 3), (Some(100), 20)] {
        req.limit = limit;
        assert_eq!(
            translate_request(&config, req.clone())
                .unwrap()
                .pagination
                .limit,
            Some(expected)
        );
    }
    config.max_limit = 4;
    assert_eq!(
        translate_request(&config, req).unwrap().pagination.limit,
        Some(4)
    );
}

#[test]
fn resource_context_rejects_ambiguous_and_non_row_requests() {
    let literal = parser::parse(r#"in:logs body:"context:resource""#).unwrap();
    assert!(literal.context.is_none());
    assert_eq!(
        literal.filters[0].value.as_scalar().unwrap(),
        "context:resource"
    );
    for query in [
        "in:logs context:resource context:resource",
        "in:events context:unknown",
        "in:alerts context:(resource)",
        "in:devices context:resource",
        "in:logs in:events context:resource",
        "in:events context:resource stats:count()",
        "in:logs bucket:1m context:resource",
        "in:alerts context:resource rollup_stats:severity",
        "in:logs context:resource fields:id",
        "in:events mode:stream context:resource",
    ] {
        assert!(parser::parse(query).is_err(), "{query}");
    }
}

#[test]
fn resource_context_originating_alerts_use_bounded_uuid_binds() {
    let config = test_config();
    let ids: Vec<_> = (1..=21)
        .map(uuid::Uuid::from_u128)
        .map(|id| id.to_string())
        .collect();
    let translate = |values: &str, suffix: &str| {
        translate_request(
            &config,
            request_for(&format!(
                "in:alerts status:open event_id:({values}){suffix}"
            )),
        )
    };
    let event_comparison = r#""alerts"."event_id" = $"#;
    for suffix in ["", " stats:count() as n by severity"] {
        for n in [1, 2, 20] {
            let response = translate(&ids[..n].join(","), suffix).unwrap();
            let bound: Vec<_> = response
                .params
                .iter()
                .filter_map(|param| match param {
                    BindParam::Uuid(value) => Some(value.to_string()),
                    _ => None,
                })
                .collect();
            assert_eq!(bound, ids[..n]);
            assert!(!response.sql.contains(&ids[0]));

            let (_, after_where) = response.sql.split_once(" WHERE ").unwrap();
            let (predicate, _) = after_where.split_once(" ORDER BY ").unwrap();
            let conjuncts = top_level_operands(strip_outer_parens(predicate), " AND ");
            assert!(
                conjuncts
                    .iter()
                    .all(|conjunct| top_level_operands(conjunct, " OR ").len() == 1),
                "{predicate}"
            );
            assert!(
                conjuncts.contains(&r#"("alerts"."status" = $1)"#),
                "{predicate}"
            );
            let event_conjuncts: Vec<_> = conjuncts
                .iter()
                .filter(|conjunct| conjunct.contains(event_comparison))
                .collect();
            assert_eq!(event_conjuncts.len(), 1, "{predicate}");
            assert_eq!(
                event_conjuncts[0].matches(event_comparison).count(),
                n,
                "{predicate}"
            );
            assert!(!event_conjuncts[0].contains(" AND "), "{predicate}");
        }
    }
    assert!(translate(&ids.join(","), "").is_err());
    assert!(translate(&format!("{},invalid", ids[0]), "").is_err());
    assert!(translate("", "").is_err());
}

fn strip_outer_parens(expr: &str) -> &str {
    let Some(inner) = expr.strip_prefix('(').and_then(|e| e.strip_suffix(')')) else {
        return expr;
    };
    let mut depth = 0i32;
    for ch in inner.chars() {
        match ch {
            '(' => depth += 1,
            ')' => depth -= 1,
            _ => {}
        }
        if depth < 0 {
            return expr;
        }
    }
    inner
}

fn top_level_operands<'a>(expr: &'a str, separator: &str) -> Vec<&'a str> {
    let mut depth = 0i32;
    let mut start = 0;
    let mut operands = Vec::new();
    for (index, ch) in expr.char_indices() {
        if depth == 0 && index >= start && expr[index..].starts_with(separator) {
            operands.push(&expr[start..index]);
            start = index + separator.len();
        }
        match ch {
            '(' => depth += 1,
            ')' => depth -= 1,
            _ => {}
        }
    }
    operands.push(&expr[start..]);
    operands
}

#[test]
fn linked_events_use_one_bounded_identity_set_on_both_backends() {
    let config = test_config();
    let ids = [uuid::Uuid::from_u128(17), uuid::Uuid::from_u128(29)];
    let mut req = request_for(&format!(
        "in:events id:({},{}) time:[2026-06-01T12:00:00Z,2026-06-02T12:00:00Z] limit:200",
        ids[0], ids[1]
    ));
    let plain = translate_request(&config, req.clone()).unwrap();
    let bound: Vec<_> = plain
        .params
        .iter()
        .filter_map(|v| match v {
            BindParam::Uuid(id) => Some(*id),
            _ => None,
        })
        .collect();
    assert_eq!(bound, ids);
    assert!(plain.sql.contains(" OR "));
    for bound in ["2026-06-01T12:00:00+00:00", "2026-06-02T12:00:00+00:00"] {
        assert!(
            plain
                .params
                .iter()
                .any(|param| matches!(param, BindParam::Timestamptz(value) if value == bound)),
            "{bound}: {:?}",
            plain.params
        );
    }
    req.mode = Some("starrocks".to_string());
    let warehouse = translate_request(&config, req).unwrap();
    for id in ids {
        assert!(warehouse.sql.contains(&id.to_string()), "{}", warehouse.sql);
    }
    for bound in ["'2026-06-01T12:00:00Z'", "'2026-06-02T12:00:00Z'"] {
        assert!(warehouse.sql.contains(bound), "{}", warehouse.sql);
    }
    for entity in ["security_findings", "scan_activity", "dns_activity"] {
        let list = request_for(&format!("in:{entity} id:({},{})", ids[0], ids[1]));
        assert!(translate_request(&config, list).is_err(), "{entity}");
        let scalar = request_for(&format!("in:{entity} id:{}", ids[0]));
        assert!(translate_request(&config, scalar).is_ok(), "{entity}");
    }
    let too_many = vec![ids[0].to_string(); 21].join(",");
    for values in ["invalid", &too_many] {
        assert!(
            translate_request(&config, request_for(&format!("in:events id:({values})"))).is_err()
        );
    }
}

#[test]
fn bucketed_camera_queries_never_reach_the_generic_downsample_builder() {
    let mut config = test_config();
    config.camera_scope = Some(crate::config::CameraScope::All);
    let query = "in:cameras bucket:5m agg:count";

    let err = translate_request(&config, request_for(query))
        .expect_err("cameras do not support downsampling");
    assert!(
        err.to_string()
            .contains("camera_sources does not support downsampling"),
        "unexpected error: {err}"
    );
}

#[test]
fn translate_gnmi_metrics_and_aliases_force_gnmi_scope_on_both_backends() {
    let config = test_config();
    for entity in ["gnmi_metrics", "gnmi_metric", "gnmi"] {
        let pg = translate_request(
            &config,
            request_for(&format!(
                "in:{entity} device_id:\"sr:gnmi-router-01\" time:last_1h sort:timestamp:desc limit:25"
            )),
        )
        .unwrap_or_else(|err| panic!("postgres {entity}: {err}"));
        assert!(
            pg.sql.contains(r#""timeseries_metrics"."metric_type" = $"#),
            "{}",
            pg.sql
        );
        assert!(
            pg.params
                .iter()
                .any(|p| matches!(p, BindParam::Text(v) if v == "gnmi")),
            "{:?}",
            pg.params
        );
        assert_eq!(max_dollar_placeholder(&pg.sql), pg.params.len());
        assert!(pg.viz.is_some());

        for mode in ["starrocks", "starrocks_raw"] {
            let sr = translate_request(
                &config,
                QueryRequest {
                    mode: Some(mode.to_string()),
                    ..request_for(&format!(
                        "in:{entity} device_id:\"sr:gnmi-router-01\" time:last_1h sort:timestamp:desc limit:25"
                    ))
                },
            )
            .unwrap_or_else(|err| panic!("{mode} {entity}: {err}"));
            assert!(sr.sql.contains("metric_type = 'gnmi'"), "{}", sr.sql);
            assert!(
                sr.sql.contains("device_id = 'sr:gnmi-router-01'"),
                "{}",
                sr.sql
            );
        }
    }

    assert!(crate::redaction::is_telemetry_entity(&Entity::GnmiMetrics));

    let ts_gnmi = translate_request(
        &config,
        request_for(
            "in:timeseries_metrics metric_type:gnmi device_id:\"sr:gnmi-router-01\" time:last_1h limit:10",
        ),
    )
    .expect("timeseries_metrics metric_type:gnmi");
    assert!(
        ts_gnmi
            .params
            .iter()
            .any(|p| matches!(p, BindParam::Text(v) if v == "gnmi")),
        "{:?}",
        ts_gnmi.params
    );
    assert_eq!(max_dollar_placeholder(&ts_gnmi.sql), ts_gnmi.params.len());
}

#[test]
fn translate_gnmi_preserves_slash_containing_interface_keys_verbatim() {
    let config = test_config();
    for iface in ["Ethernet1/1", "port/1"] {
        let pg_rows = translate_request(
            &config,
            request_for(&format!(
                "in:gnmi_metrics device_id:\"sr:gnmi-router-01\" interface:\"{iface}\" collector_id:\"collector-gnmi-01\" time:last_1h limit:10"
            )),
        )
        .expect("pg row query");
        assert!(
            pg_rows.sql.contains("tags->>'interface' ="),
            "{}",
            pg_rows.sql
        );
        assert!(
            pg_rows.sql.contains("tags->>'producer_id' ="),
            "{}",
            pg_rows.sql
        );
        assert!(
            pg_rows
                .params
                .iter()
                .any(|p| matches!(p, BindParam::Text(v) if v == iface)),
            "{:?}",
            pg_rows.params
        );
        let (_, pg_where) = pg_rows.sql.split_once(" WHERE ").unwrap();
        assert!(
            !pg_where.to_lowercase().contains("if_index"),
            "must not filter or invent if_index: {pg_where}"
        );
        assert_eq!(max_dollar_placeholder(&pg_rows.sql), pg_rows.params.len());

        let pg_stats = translate_request(
            &config,
            request_for(&format!(
                "in:gnmi_metrics tags.interface:\"{iface}\" time:last_1h stats:\"avg(value) as avg_val by interface\""
            )),
        )
        .expect("pg stats query");
        assert!(
            pg_stats.sql.contains("tags->>'interface' AS group_value_0"),
            "{}",
            pg_stats.sql
        );
        assert!(!pg_stats.sql.contains("timeseries_metrics_hourly"));
        assert_eq!(max_dollar_placeholder(&pg_stats.sql), pg_stats.params.len());

        let sr_ds = translate_request(
            &config,
            QueryRequest {
                mode: Some("starrocks".to_string()),
                ..request_for(&format!(
                    "in:gnmi_metrics device_id:\"sr:gnmi-router-01\" interface:\"{iface}\" time:last_1h bucket:5m agg:rate series:interface"
                ))
            },
        )
        .expect("starrocks downsample");
        assert!(
            sr_ds.sql.contains(&format!(
                r#"get_json_string(tags, '$."interface"') = '{iface}'"#
            )),
            "{}",
            sr_ds.sql
        );
        assert!(
            sr_ds.sql.contains(
                r#"COALESCE(CAST(get_json_string(tags, '$."interface"') AS STRING), '') AS series"#
            ),
            "{}",
            sr_ds.sql
        );
        assert!(!sr_ds.sql.contains("_hourly"));
    }
}

#[test]
fn translate_gnmi_rate_derives_bps_and_suppresses_discontinuities_on_postgres() {
    let config = test_config();
    let gnmi_rate = translate_request(
        &config,
        request_for(
            "in:gnmi_metrics device_id:\"sr:gnmi-router-01\" interface:\"Ethernet1/1\" time:last_30d bucket:6h agg:rate series:interface",
        ),
    )
    .expect("gnmi rate");
    let sql = &gnmi_rate.sql;

    assert!(
        sql.contains("FROM timeseries_metrics\n"),
        "rate must stay on raw table: {sql}"
    );
    assert!(
        !sql.contains("_hourly"),
        "rate must not read hourly CAGG: {sql}"
    );
    assert!(
        sql.contains("LAG(series_key) OVER (PARTITION BY gateway_id, COALESCE(agent_id, ''), metric_type, metric_name, series_key ORDER BY timestamp) AS prev_series_key"),
        "{sql}"
    );
    assert!(
        sql.contains("LAG(metadata) OVER (PARTITION BY gateway_id, COALESCE(agent_id, ''), metric_type, metric_name, series_key ORDER BY timestamp) AS prev_metadata"),
        "{sql}"
    );
    assert!(
        sql.contains("series_key IS DISTINCT FROM prev_series_key THEN NULL"),
        "{sql}"
    );
    assert!(
        sql.contains("OR prev_value < 0 OR value < prev_value THEN NULL"),
        "{sql}"
    );
    assert!(sql.contains("> 300.0 THEN NULL"), "{sql}");
    assert!(
        sql.contains("metadata->>'reconnect'")
            && sql.contains("metadata->>'gap'")
            && sql.contains("metadata->>'discontinuity'")
            && sql.contains("metadata->>'reset_anchor'")
            && sql.contains("metadata->>'start_time_unix_nano'"),
        "{sql}"
    );
    assert!(
        sql.contains("THEN 8.0 ELSE 1.0 END"),
        "expected bps derivation: {sql}"
    );
    assert!(
        !sql.contains("4294967296") && !sql.contains("18446744073709551616"),
        "gNMI rate must never apply 32/64-bit wrap salvage: {sql}"
    );
    assert_eq!(
        max_dollar_placeholder(&gnmi_rate.sql),
        gnmi_rate.params.len()
    );

    let ts_rate = translate_request(
        &config,
        request_for(
            "in:timeseries_metrics metric_type:gnmi interface:\"port/1\" time:last_1h bucket:5m agg:rate series:interface",
        ),
    )
    .expect("timeseries_metrics metric_type:gnmi rate");
    assert!(
        ts_rate.sql.contains("WHEN metric_type = 'gnmi' THEN"),
        "{}",
        ts_rate.sql
    );
    assert!(
        ts_rate.sql.contains("THEN 8.0 ELSE 1.0 END"),
        "{}",
        ts_rate.sql
    );
    assert_eq!(max_dollar_placeholder(&ts_rate.sql), ts_rate.params.len());
}
