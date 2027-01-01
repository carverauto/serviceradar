use super::*;
use crate::parser::parse;
use crate::query::advisory::plan_for_query;

#[test]
fn rejects_downsample_and_rollup_on_ncm_entities() {
    for query in [
        "in:network_config_revisions bucket:1h",
        "in:network_config_stanzas rollup_stats:summary",
        "in:network_config_compliance bucket:1h",
        "in:ncm_executions rollup_stats:summary",
    ] {
        assert!(
            to_sql_and_params(&plan_for_query(query)).is_err(),
            "expected unsupported aggregation/downsample query {query} to be rejected"
        );
    }
}

#[test]
fn rejects_stats_and_unsupported_sort_on_ncm_entities() {
    for query in [
        "in:network_config_revisions stats:count()",
        "in:network_config_stanzas stats:count() by device_uid",
        "in:network_config_compliance stats:count()",
        "in:ncm_executions stats:count()",
        "in:network_config_revisions sort:bogus_col:asc",
        "in:network_config_stanzas sort:bogus_col:desc",
        "in:network_config_compliance sort:bogus_col:asc",
        "in:ncm_executions sort:bogus_col:desc",
    ] {
        assert!(
            to_sql_and_params(&plan_for_query(query)).is_err(),
            "expected unsupported stats/sort query {query} to be rejected"
        );
    }

    for supported in [
        "in:network_config_revisions sort:captured_at:asc limit:1",
        "in:network_config_stanzas sort:stanza_key:desc",
        "in:network_config_compliance sort:evaluated_at:asc",
        "in:ncm_executions sort:started_at:desc",
    ] {
        assert!(
            to_sql_and_params(&plan_for_query(supported)).is_ok(),
            "expected supported sort query {supported} to succeed"
        );
    }
}

#[test]
fn rejects_removed_entity_and_filter_aliases() {
    for removed_entity in [
        "in:config_revisions",
        "in:ncm_revisions",
        "in:config_stanzas",
        "in:ncm_stanzas",
        "in:config_compliance",
        "in:ncm_compliance",
        "in:ncm_execution",
        "in:config_executions",
    ] {
        assert!(
            parse(removed_entity).is_err(),
            "expected removed alias {removed_entity} to be rejected"
        );
    }

    for removed_filter in [
        "in:network_config_revisions device_id:sr:edge-1",
        "in:network_config_revisions body:hostname",
        "in:network_config_stanzas device_id:sr:edge-1",
        "in:network_config_stanzas body:bgp",
        "in:network_config_compliance device_id:sr:edge-1",
        "in:ncm_executions status:running",
    ] {
        assert!(
            to_sql_and_params(&plan_for_query(removed_filter)).is_err(),
            "expected removed filter {removed_filter} to be rejected"
        );
    }
}

#[test]
fn text_filter_targets_scrubbed_searchable_column_with_wildcard_like() {
    let (rev_sql, _) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions text:%edge.example.net%",
    ))
    .expect("revision text filter compiles");
    assert!(rev_sql.contains("r.body_searchable ILIKE"));
    assert!(!rev_sql.contains("r.body ILIKE"));

    let (stanza_sql, _) = to_sql_and_params(&plan_for_query(
        "in:network_config_stanzas text:%edge.example.net%",
    ))
    .expect("stanza text filter compiles");
    assert!(stanza_sql.contains("d.body_searchable ILIKE"));
    assert!(!stanza_sql.contains("d.body ILIKE"));
}
