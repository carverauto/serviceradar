//! Viz metadata builders for traffic accounting and datacenter power entities.

use super::{ColumnSemantic, ColumnType, VizKind, VizMeta, VizSuggestion, col};

pub(super) fn billing_accounts() -> VizMeta {
    VizMeta {
        columns: vec![
            col("id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("name", ColumnType::Text, Some(ColumnSemantic::Label)),
            col("customer_name", ColumnType::Text, None),
            col("calculation_method", ColumnType::Text, None),
            col(
                "commitment_bps",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            )
            .with_unit("bps"),
            col("status", ColumnType::Text, None),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn billing_periods() -> VizMeta {
    VizMeta {
        columns: vec![
            col("id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col(
                "account_name",
                ColumnType::Text,
                Some(ColumnSemantic::Label),
            ),
            col(
                "period_start",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col(
                "p95_billable_bps",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            )
            .with_unit("bps"),
            col(
                "commitment_bps",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            )
            .with_unit("bps"),
            col("overage_bps", ColumnType::Int, Some(ColumnSemantic::Value)).with_unit("bps"),
            col("status", ColumnType::Text, None),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn power_topology() -> VizMeta {
    VizMeta {
        columns: vec![
            col("id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("source_uid", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("source_kind", ColumnType::Text, None),
            col("target_uid", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("target_kind", ColumnType::Text, None),
            col("phase", ColumnType::Text, None),
            col("feed", ColumnType::Text, None),
            col("rated_kw", ColumnType::Float, Some(ColumnSemantic::Value)).with_unit("kW"),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn power_billing_accounts() -> VizMeta {
    VizMeta {
        columns: vec![
            col("id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("name", ColumnType::Text, Some(ColumnSemantic::Label)),
            col("customer_name", ColumnType::Text, None),
            col("scope_kind", ColumnType::Text, None),
            col("scope_ref", ColumnType::Text, None),
            col(
                "commitment_kw",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            )
            .with_unit("kW"),
            col("status", ColumnType::Text, None),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn power_metrics() -> VizMeta {
    VizMeta {
        columns: vec![
            col(
                "timestamp",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col("device_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col(
                "metric_name",
                ColumnType::Text,
                Some(ColumnSemantic::Series),
            ),
            col("value", ColumnType::Float, Some(ColumnSemantic::Value)),
            col("unit", ColumnType::Text, None),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Timeseries,
            x: Some("timestamp".to_string()),
            y: Some("value".to_string()),
            series: Some("metric_name".to_string()),
        }],
    }
}
