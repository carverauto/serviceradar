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

#[test]
fn revisions_project_filter_and_sort_yang_fields() {
    let (sql, binds) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions config_format:yang_json_ietf transport_used:gnmi yang_models:openconfig-interfaces sort:transport_used:asc",
    ))
    .expect("revision yang query compiles");
    assert!(sql.contains("'config_format', r.config_format"));
    assert!(sql.contains("'transport_used', COALESCE(c.transport_used, r.transport_used)"));
    assert!(sql.contains("'capture_transport_used', c.transport_used"));
    assert!(sql.contains("'revision_transport_used', r.transport_used"));
    assert!(sql.contains("'yang_models', r.yang_models"));
    assert!(sql.contains("'scope_paths', r.scope_paths"));
    assert!(sql.contains("r.config_format = $1"));
    assert!(sql.contains("COALESCE(c.transport_used, r.transport_used) = $2"));
    assert!(sql.contains("jsonb_array_elements(r.yang_models) AS m WHERE m->>'name' = $3"));
    assert!(sql.contains("ORDER BY COALESCE(c.transport_used, r.transport_used) ASC NULLS LAST"));
    assert_eq!(binds.len(), 5);

    let (unknown_sql, _) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions transport_used:unknown",
    ))
    .expect("unknown transport query compiles");
    assert!(unknown_sql.contains("COALESCE(c.transport_used, r.transport_used) IS NULL"));

    let (known_sql, _) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions !transport_used:unknown",
    ))
    .expect("not-unknown transport query compiles");
    assert!(known_sql.contains("COALESCE(c.transport_used, r.transport_used) IS NOT NULL"));

    let (sort_models_sql, _) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions sort:yang_models:asc",
    ))
    .expect("revision yang_models sort compiles");
    assert!(sort_models_sql.contains("COALESCE(r.yang_models->0->>'name', '') ASC"));

    let (sort_fmt_sql, _) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions sort:config_format:desc",
    ))
    .expect("revision config_format sort compiles");
    assert!(sort_fmt_sql.contains("ORDER BY r.config_format DESC NULLS LAST"));
}

#[test]
fn stanzas_project_filter_and_sort_yang_fields() {
    let (sql, binds) = to_sql_and_params(&plan_for_query(
        "in:network_config_stanzas config_format:yang_json_ietf yang_path:/interfaces/interface[name=Ethernet1] sort:yang_path:asc",
    ))
    .expect("stanza yang query compiles");
    assert!(sql.contains("COALESCE(curr.config_format, prev.config_format) AS config_format"));
    assert!(sql.contains("COALESCE(curr.yang_path, prev.yang_path) AS yang_path"));
    assert!(sql.contains("'config_format', d.config_format"));
    assert!(sql.contains("'yang_path', d.yang_path"));
    assert!(sql.contains("d.config_format = $1"));
    assert!(sql.contains("d.yang_path = $2"));
    assert!(sql.contains("ORDER BY d.yang_path ASC NULLS LAST"));
    assert_eq!(binds.len(), 4);

    let (sort_fmt_sql, _) = to_sql_and_params(&plan_for_query(
        "in:network_config_stanzas sort:config_format:desc",
    ))
    .expect("stanza config_format sort compiles");
    assert!(sort_fmt_sql.contains("ORDER BY d.config_format DESC NULLS LAST"));
}

#[test]
fn revisions_filter_and_sort_scope_paths() {
    let (sql, binds) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions scope_paths:/interfaces/interface[name=Ethernet1]/config sort:scope_paths:asc",
    ))
    .expect("revision scope_paths query compiles");
    assert!(sql.contains(
        "jsonb_array_elements(r.scope_paths) AS s WHERE COALESCE(s->>'path', s #>> '{}') = $1"
    ));
    assert!(sql.contains("ORDER BY COALESCE(r.scope_paths->0->>'path', '') ASC NULLS LAST"));
    assert_eq!(binds.len(), 3);

    let (like_sql, _) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions !scope_paths:%/system%",
    ))
    .expect("negated wildcard scope_paths query compiles");
    assert!(like_sql.contains("NOT EXISTS (SELECT 1 FROM jsonb_array_elements(r.scope_paths) AS s WHERE COALESCE(s->>'path', s #>> '{}') ILIKE $1)"));

    let (origin_sql, _) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions scope_paths:openconfig:/interfaces",
    ))
    .expect("origin-qualified scope_paths query compiles");
    assert!(origin_sql.contains("s->>'origin' || ':' || COALESCE(s->>'path', '')"));

    let (in_sql, in_binds) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions scope_paths:(/interfaces,/system)",
    ))
    .expect("list scope_paths query compiles");
    assert!(in_sql.contains("= ANY($1)"));
    assert_eq!(in_binds.len(), 4);
}

#[test]
fn revisions_project_filter_and_sort_external_ncm_fields() {
    let (sql, binds) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions transport_used:external_ncm secrets_masked:true external_revision_id:998123 sort:external_revision_id:desc",
    ))
    .expect("revision external_ncm query compiles");
    assert!(sql.contains("'secrets_masked', c.secrets_masked"));
    assert!(sql.contains("'revision_secrets_masked', r.secrets_masked"));
    assert!(sql.contains("'external_revision_id', c.external_revision_id"));
    assert!(sql.contains("COALESCE(c.transport_used, r.transport_used) = $1"));
    assert!(sql.contains("c.secrets_masked = $2"));
    assert!(sql.contains("c.external_revision_id = $3"));
    assert!(sql.contains("ORDER BY c.external_revision_id DESC NULLS LAST"));
    assert_eq!(binds.len(), 5);

    let (sort_masked_sql, _) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions sort:secrets_masked:asc",
    ))
    .expect("revision secrets_masked sort compiles");
    assert!(sort_masked_sql.contains("ORDER BY c.secrets_masked ASC NULLS LAST"));
}

#[test]
fn revisions_source_filter_preserves_legacy_opentext_nom_alias() {
    let (eq_sql, eq_binds) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions source:opentext-nom",
    ))
    .expect("legacy source query compiles");
    assert!(eq_sql.contains("c.source = ANY($1)"));
    assert!(matches!(
        eq_binds.first(),
        Some(BindParam::TextArray(values))
            if values == &["opentext-nom".to_string(), "wasm:opentext-nom".to_string()]
    ));

    let (neq_sql, neq_binds) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions !source:opentext-nom",
    ))
    .expect("negated legacy source query compiles");
    assert!(neq_sql.contains("NOT (c.source = ANY($1))"));
    assert!(matches!(
        neq_binds.first(),
        Some(BindParam::TextArray(values))
            if values == &["opentext-nom".to_string(), "wasm:opentext-nom".to_string()]
    ));

    let (in_sql, in_binds) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions source:(opentext-nom,ncm-chasm)",
    ))
    .expect("list legacy source query compiles");
    assert!(in_sql.contains("c.source = ANY($1)"));
    assert!(matches!(
        in_binds.first(),
        Some(BindParam::TextArray(values))
            if values
                == &[
                    "opentext-nom".to_string(),
                    "ncm-chasm".to_string(),
                    "wasm:opentext-nom".to_string(),
                ]
    ));

    let (exact_sql, exact_binds) = to_sql_and_params(&plan_for_query(
        "in:network_config_revisions source:wasm:opentext-nom",
    ))
    .expect("attested wasm source query compiles");
    assert!(exact_sql.contains("c.source = $1"));
    assert!(matches!(
        exact_binds.first(),
        Some(BindParam::Text(value)) if value == "wasm:opentext-nom"
    ));
}
