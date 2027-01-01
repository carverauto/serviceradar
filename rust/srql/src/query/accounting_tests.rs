use crate::{
    config::AppConfig,
    query::{QueryRequest, translate::translate_request},
};

fn test_config() -> AppConfig {
    AppConfig::embedded("postgres://srql-test".to_string())
}

#[test]
fn billing_periods_translates_filters_sort_and_binds_via_translate_request() {
    let cfg = test_config();
    let req = QueryRequest {
        query: "in:billing_periods overage_bps:>0 sort:overage_bps:desc limit:50".into(),
        limit: None,
        cursor: None,
        direction: crate::query::QueryDirection::Next,
        mode: None,
        permitted_signals: None,
    };

    let resp = translate_request(&cfg, req).expect("billing_periods translates");
    assert!(resp.sql.contains("JOIN platform.billing_accounts ba"));
    assert!(resp.sql.contains("bp.overage_bps > $1"));
    assert!(resp.sql.contains("ORDER BY bp.overage_bps DESC"));
    assert_eq!(resp.params.len(), 3);
}

#[test]
fn power_metrics_translates_timestamp_sort_and_downsample_on_both_cnpg_and_starrocks() {
    let cfg = test_config();

    for mode in [None, Some("starrocks".to_string())] {
        let list_req = QueryRequest {
            query: "in:power_metrics time:last_24h sort:timestamp:desc limit:20".into(),
            limit: None,
            cursor: None,
            direction: crate::query::QueryDirection::Next,
            mode: mode.clone(),
            permitted_signals: None,
        };

        let list_resp = translate_request(&cfg, list_req)
            .unwrap_or_else(|e| panic!("power_metrics list failed for mode {mode:?}: {e}"));
        assert!(list_resp.sql.contains("timeseries_metrics"));
        assert!(list_resp.sql.contains("telemetry_class"));
        assert!(!list_resp.sql.contains("LIKE 'ups%'"));
        assert!(list_resp.sql.to_uppercase().contains("ORDER BY"));
        if mode.is_none() {
            assert!(
                list_resp
                    .sql
                    .contains("tm.timestamp >= $1 AND tm.timestamp < $2")
            );
        } else {
            assert!(!list_resp.sql.contains("<= '"));
        }

        let ds_req = QueryRequest {
            query: "in:power_metrics time:last_1h bucket:5m agg:avg sort:timestamp:desc limit:20"
                .into(),
            limit: None,
            cursor: None,
            direction: crate::query::QueryDirection::Next,
            mode: mode.clone(),
            permitted_signals: None,
        };

        let ds_resp = translate_request(&cfg, ds_req)
            .unwrap_or_else(|e| panic!("power_metrics downsample failed for mode {mode:?}: {e}"));
        assert!(ds_resp.sql.contains("timeseries_metrics"));
        assert!(ds_resp.sql.contains("telemetry_class"));
        assert!(!ds_resp.sql.contains("LIKE 'ups%'"));
    }
}

#[test]
fn removed_accounting_and_power_aliases_are_rejected() {
    let cfg = test_config();

    for alias in [
        "billing_account",
        "billing_period",
        "power_topology_edges",
        "power_billing_account",
        "power_metric",
        "ups_metrics",
        "pdu_metrics",
    ] {
        let req = QueryRequest {
            query: format!("in:{alias} limit:5"),
            limit: None,
            cursor: None,
            direction: crate::query::QueryDirection::Next,
            mode: None,
            permitted_signals: None,
        };
        assert!(
            translate_request(&cfg, req).is_err(),
            "expected removed alias {alias} to fail parsing"
        );
    }
}
