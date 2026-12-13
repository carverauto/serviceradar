use crate::{
    config::AppConfig,
    error::ServiceError,
    parser::parse,
    query::{QueryDirection, QueryRequest, translate_request},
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

#[test]
fn translates_horizon_outages_with_filters_and_time_bounds() {
    let resp = translate_starrocks(
        "in:horizon_outages status:active severity:major entity_type:asn entity_key:AS13335 region:us-east covering_prefix:1.1.1.0/24 origin_asn:13335 outage_id:out-1 time:last_24h limit:25",
    )
    .expect("should translate horizon_outages");

    assert!(resp.sql.contains("FROM serviceradar.horizon_outages"));
    assert!(resp.sql.contains("`status` = 'active'"));
    assert!(resp.sql.contains("`covering_prefix` = '1.1.1.0/24'"));
    assert!(resp.sql.contains("`origin_asn` = 13335"));
    assert!(resp.sql.contains("`time` >="));
    assert!(!resp.sql.contains("`day` >="));
    assert!(!resp.sql.contains("`day` <="));
    assert!(resp.sql.contains("LIMIT 25 OFFSET 0"));
    assert!(resp.viz.is_some());
}

#[test]
fn translates_horizon_bgp_zombies_and_paths() {
    let bgp = translate_starrocks(
        "in:horizon_bgp kind:(hijack,watchlist) level:critical prefix:198.51.100.0/24 origin_asn:64512 rpki_status:invalid watchlist_id:wl-1 client_label:core-edge pathsense_score:>=0.75 pathsense_band:(unusual,typical) pathsense_model_date:20261203 sort:pathsense_score:desc",
    )
    .expect("should translate horizon_bgp");
    assert!(bgp.sql.contains("FROM serviceradar.horizon_bgp_events"));
    assert!(bgp.sql.contains("`kind` IN ('hijack', 'watchlist')"));
    assert!(bgp.sql.contains("`origin_asn` = 64512"));
    assert!(bgp.sql.contains("`pathsense_score` >= 0.75"));
    assert!(
        bgp.sql
            .contains("`pathsense_band` IN ('unusual', 'typical')")
    );
    assert!(bgp.sql.contains("`pathsense_model_date` = '20261203'"));
    assert!(bgp.sql.contains("ORDER BY `pathsense_score` DESC"));

    let bgp_viz = bgp
        .viz
        .expect("should include viz metadata for horizon_bgp");
    let bgp_cols: Vec<&str> = bgp_viz.columns.iter().map(|c| c.name.as_str()).collect();
    assert!(bgp_cols.contains(&"pathsense_score"));
    assert!(bgp_cols.contains(&"pathsense_band"));
    assert!(bgp_cols.contains(&"pathsense_model_date"));

    let zombies = translate_starrocks(
        "in:horizon_zombies status:active prefix:203.0.113.0/24 origin_asn:64513 episode_id:ep-42 is_beacon:true divergence_pct:>=25.5",
    )
    .expect("should translate horizon_zombies");
    assert!(
        zombies
            .sql
            .contains("FROM serviceradar.horizon_bgp_zombies")
    );
    assert!(zombies.sql.contains("`is_beacon` = TRUE"));
    assert!(zombies.sql.contains("`divergence_pct` >= 25.5"));

    let paths = translate_starrocks(
        "in:horizon_paths target_id:tgt-1 pop_id:iad-1 hop_ip:198.51.100.1 router_alias_id:rtr-9 asn:15169 is_cloud:true cloud_provider:gcp mtu_blackhole_detected:false sort:hop_ttl:asc",
    )
    .expect("should translate horizon_paths");
    assert!(paths.sql.contains("FROM serviceradar.horizon_path_hops"));
    assert!(paths.sql.contains("`is_cloud` = TRUE"));
    assert!(paths.sql.contains("`mtu_blackhole_detected` = FALSE"));
    assert!(paths.sql.contains("`hop_ttl` ASC"));
}

#[test]
fn translates_horizon_isp_accountability_with_bucket_hour_filters_and_sorts() {
    let resp = translate_starrocks(
        "in:horizon_isp_accountability asn:13335 as_org:Cloudflare target_id:tgt-1 mtu_blackhole_count:>0 time:last_24h sort:forwarding_loss_pct:desc limit:20",
    )
    .expect("should translate horizon_isp_accountability");

    assert!(
        resp.sql
            .contains("FROM serviceradar.horizon_isp_accountability_mv")
    );
    for col in [
        "`day`",
        "`bucket_hour`",
        "`asn`",
        "`as_org`",
        "`target_id`",
        "`forwarding_loss_pct`",
        "`avg_rtt_ms`",
        "`max_rtt_ms`",
        "`mtu_blackhole_count`",
        "`min_effective_mtu`",
        "`active_outage_count`",
        "`bgp_anomaly_count`",
        "`bgp_zombie_count`",
        "`first_blame_tier`",
        "`sample_count`",
    ] {
        assert!(
            resp.sql.contains(col),
            "missing column {col} in {}",
            resp.sql
        );
    }
    assert!(resp.sql.contains("`asn` = 13335"));
    assert!(resp.sql.contains("`as_org` = 'Cloudflare'"));
    assert!(resp.sql.contains("`target_id` = 'tgt-1'"));
    assert!(resp.sql.contains("`mtu_blackhole_count` > 0"));
    assert!(resp.sql.contains("`bucket_hour` >="));
    assert!(resp.sql.contains("`bucket_hour` <="));
    assert!(resp.sql.contains("`day` >= date_trunc('day', '"));
    assert!(resp.sql.contains("`day` <= '"));
    assert!(!resp.sql.contains("`time` >="));
    assert!(!resp.sql.contains("`time` <="));
    assert!(resp.sql.contains("ORDER BY `forwarding_loss_pct` DESC"));
    assert!(resp.sql.contains("LIMIT 20 OFFSET 0"));
    assert_eq!(resp.params.len(), 2);

    let viz = resp.viz.expect("should include viz metadata");
    let col_names: Vec<&str> = viz.columns.iter().map(|c| c.name.as_str()).collect();
    assert!(col_names.contains(&"bucket_hour"));
    assert!(col_names.contains(&"mtu_blackhole_count"));
    assert!(col_names.contains(&"first_blame_tier"));
}

#[test]
fn horizon_isp_accountability_default_sort_time_alias_and_raw_mode_use_bucket_hour() {
    let default_resp = translate_starrocks("in:horizon_isp_accountability limit:10")
        .expect("default sort should translate");
    assert!(default_resp.sql.contains("ORDER BY `bucket_hour` DESC"));

    let time_asc = translate_starrocks("in:horizon_isp_accountability sort:time:asc limit:10")
        .expect("sort:time:asc should map to bucket_hour");
    assert!(time_asc.sql.contains("ORDER BY `bucket_hour` ASC"));

    let bucket_asc =
        translate_starrocks("in:horizon_isp_accountability sort:bucket_hour:asc limit:10")
            .expect("sort:bucket_hour:asc should translate");
    assert!(bucket_asc.sql.contains("ORDER BY `bucket_hour` ASC"));

    let raw_mode = translate_with_mode(
        "in:horizon_isp_accountability sort:time:asc limit:10",
        Some("starrocks_raw"),
    )
    .expect("starrocks_raw should safely compile MV query");
    assert_eq!(raw_mode.sql, time_asc.sql);
}

#[test]
fn horizon_isp_accountability_additional_filters_and_errors() {
    let resp = translate_starrocks(
        "in:horizon_isp_accountability first_blame_tier:isp_transit active_outage_count:>=1 bgp_anomaly_count:>0 bgp_zombie_count:0 min_effective_mtu:<1500 forwarding_loss_pct:>=5.5 as_org:(Cloudflare,Fastly) sort:max_rtt_ms:desc",
    )
    .expect("additional filters should translate");

    assert!(resp.sql.contains("`first_blame_tier` = 'isp_transit'"));
    assert!(resp.sql.contains("`active_outage_count` >= 1"));
    assert!(resp.sql.contains("`bgp_anomaly_count` > 0"));
    assert!(resp.sql.contains("`bgp_zombie_count` = 0"));
    assert!(resp.sql.contains("`min_effective_mtu` < 1500"));
    assert!(resp.sql.contains("`forwarding_loss_pct` >= 5.5"));
    assert!(resp.sql.contains("`as_org` IN ('Cloudflare', 'Fastly')"));
    assert!(resp.sql.contains("ORDER BY `max_rtt_ms` DESC"));

    for bad in [
        "in:horizon_isp_accountability hop_ttl:1",
        "in:horizon_isp_accountability stats:count() as n",
        "in:horizon_isp_accountability bucket:1h",
        "in:horizon_isp_accountability other:true",
    ] {
        assert!(
            matches!(
                translate_starrocks(bad),
                Err(ServiceError::InvalidRequest(_))
            ),
            "expected InvalidRequest for '{bad}'"
        );
    }
}

#[test]
fn rejects_non_starrocks_mode_and_removed_aliases() {
    for entity in [
        "horizon_outages",
        "horizon_bgp",
        "horizon_zombies",
        "horizon_paths",
        "horizon_isp_accountability",
    ] {
        for mode in [None, Some("cnpg"), Some("postgres")] {
            assert!(
                matches!(
                    translate_with_mode(&format!("in:{entity} limit:10"), mode),
                    Err(ServiceError::InvalidRequest(_))
                ),
                "expected InvalidRequest for entity '{entity}' with mode {mode:?}"
            );
        }
    }

    for removed_alias in [
        "horizon_outage",
        "horizon_bgp_events",
        "horizon_bgp_event",
        "horizon_bgp_zombies",
        "horizon_bgp_zombie",
        "horizon_path_hops",
        "horizon_path_hop",
        "horizon_isp_accountability_mv",
    ] {
        assert!(
            parse(&format!("in:{removed_alias}")).is_err(),
            "expected removed alias '{removed_alias}' to be rejected"
        );
    }
}

#[test]
fn rejects_unknown_filters_and_unsupported_clauses() {
    assert!(matches!(
        translate_starrocks("in:horizon_outages prefix:1.1.1.0/24"),
        Err(ServiceError::InvalidRequest(_))
    ));
    assert!(matches!(
        translate_starrocks("in:horizon_bgp unknown:val"),
        Err(ServiceError::InvalidRequest(_))
    ));
    assert!(matches!(
        translate_starrocks("in:horizon_zombies stats:count() as n"),
        Err(ServiceError::InvalidRequest(_))
    ));
    assert!(matches!(
        translate_starrocks("in:horizon_paths bucket:5m"),
        Err(ServiceError::InvalidRequest(_))
    ));
}

#[test]
fn rejects_non_finite_floats() {
    for query in [
        "in:horizon_isp_accountability forwarding_loss_pct:NaN",
        "in:horizon_isp_accountability forwarding_loss_pct:nan",
        "in:horizon_isp_accountability avg_rtt_ms:>inf",
        "in:horizon_isp_accountability max_rtt_ms:<-inf",
        "in:horizon_isp_accountability forwarding_loss_pct:Infinity",
        "in:horizon_isp_accountability forwarding_loss_pct:-Infinity",
        "in:horizon_outages avg_forwarding_loss_pct:NaN",
        "in:horizon_bgp pathsense_score:NaN",
        "in:horizon_bgp pathsense_score:>inf",
        "in:horizon_zombies divergence_pct:>inf",
        "in:horizon_paths avg_rtt_ms:<-inf",
    ] {
        assert!(
            matches!(
                translate_starrocks(query),
                Err(ServiceError::InvalidRequest(_))
            ),
            "expected InvalidRequest for non-finite float query '{query}'"
        );
    }
}

#[test]
fn supports_day_sort_and_rejects_unknown_sort_fields() {
    let day_asc = translate_starrocks("in:horizon_isp_accountability sort:day:asc limit:10")
        .expect("sort:day:asc should translate");
    assert!(day_asc.sql.contains("ORDER BY `day` ASC"));

    for bad_sort in [
        "in:horizon_isp_accountability sort:unknown_field:asc",
        "in:horizon_isp_accountability sort:bucket_hour:asc,unknown_field:desc",
        "in:horizon_outages sort:bucket_hour:asc",
        "in:horizon_bgp sort:unknown_field:desc",
    ] {
        assert!(
            matches!(
                translate_starrocks(bad_sort),
                Err(ServiceError::InvalidRequest(_))
            ),
            "expected InvalidRequest for '{bad_sort}'"
        );
    }
}

#[test]
fn supports_integer_in_lists_and_validates_numeric_and_bool_operators() {
    let asn_in = translate_starrocks("in:horizon_isp_accountability asn:(13335,15169)")
        .expect("integer IN-list should translate");
    assert!(asn_in.sql.contains("`asn` IN (13335, 15169)"));

    let asn_not_in = translate_starrocks("in:horizon_isp_accountability !asn:(13335,15169)")
        .expect("integer NOT IN-list should translate");
    assert!(asn_not_in.sql.contains("`asn` NOT IN (13335, 15169)"));

    let mtu_in = translate_starrocks("in:horizon_isp_accountability min_effective_mtu:(1400,1500)")
        .expect("i32 IN-list should translate");
    assert!(mtu_in.sql.contains("`min_effective_mtu` IN (1400, 1500)"));

    assert!(matches!(
        translate_starrocks("in:horizon_isp_accountability asn:(13335,not_an_int)"),
        Err(ServiceError::InvalidRequest(_))
    ));

    let float_list_err =
        translate_starrocks("in:horizon_isp_accountability forwarding_loss_pct:(1.0,2.0)")
            .expect_err("float list filter should fail operator check");
    assert!(matches!(
        float_list_err,
        ServiceError::InvalidRequest(ref msg) if msg.contains("equality and ordered comparisons")
    ));

    let bgp_float_list_err = translate_starrocks("in:horizon_bgp pathsense_score:(0.5,0.9)")
        .expect_err("horizon_bgp float list filter should fail operator check");
    assert!(matches!(
        bgp_float_list_err,
        ServiceError::InvalidRequest(ref msg) if msg.contains("equality and ordered comparisons")
    ));

    let bool_list_err = translate_starrocks("in:horizon_zombies is_beacon:(true,false)")
        .expect_err("bool list filter should fail operator check");
    assert!(matches!(
        bool_list_err,
        ServiceError::InvalidRequest(ref msg) if msg.contains("only supports equality comparisons")
    ));
}

#[test]
fn horizon_isp_accountability_emits_day_partition_bounds_matching_time_window() {
    let intra_day = translate_starrocks(
        "in:horizon_isp_accountability time:[2026-11-23T14:30:00Z,2026-11-23T15:30:00Z] limit:10",
    )
    .expect("intra-day window should translate");
    assert!(
        intra_day
            .sql
            .contains("`bucket_hour` >= '2026-11-23 14:30:00.000000' AND `bucket_hour` <= '2026-11-23 15:30:00.000000' AND `day` >= date_trunc('day', '2026-11-23 14:30:00.000000') AND `day` <= '2026-11-23 15:30:00.000000'"),
        "unexpected SQL: {}",
        intra_day.sql
    );

    let cross_day = translate_with_mode(
        "in:horizon_isp_accountability time:[2026-11-22T23:30:00Z,2026-11-23T00:30:00Z] limit:10",
        Some("starrocks_raw"),
    )
    .expect("cross-day raw-mode window should translate");
    assert!(
        cross_day
            .sql
            .contains("`day` >= date_trunc('day', '2026-11-22 23:30:00.000000') AND `day` <= '2026-11-23 00:30:00.000000'"),
        "unexpected SQL: {}",
        cross_day.sql
    );

    let unbounded = translate_starrocks("in:horizon_isp_accountability limit:10")
        .expect("unbounded query should translate");
    assert!(!unbounded.sql.contains(" WHERE "));
}

#[test]
fn horizon_bgp_promotes_text_wildcards_to_like() {
    let resp = translate_starrocks(
        "in:horizon_bgp pathsense_band:%usu% !pathsense_model_date:%2025% kind:%leak% rpki_status:%invalid%",
    )
    .expect("wildcard filters on horizon_bgp text fields should translate");

    assert!(resp.sql.contains("LOWER(`pathsense_band`) LIKE '%usu%'"));
    assert!(resp.sql.contains(
        "(`pathsense_model_date` IS NULL OR LOWER(`pathsense_model_date`) NOT LIKE '%2025%')"
    ));
    assert!(resp.sql.contains("LOWER(`kind`) LIKE '%leak%'"));
    assert!(resp.sql.contains("LOWER(`rpki_status`) LIKE '%invalid%'"));
}
