//! Viz metadata builders for OTel observability entities: logs, traces,
//! trace summaries, and OTel metrics/metric points.

use super::{ColumnSemantic, ColumnType, VizKind, VizMeta, VizSuggestion, col};

pub(super) fn logs() -> VizMeta {
    VizMeta {
        columns: vec![
            col("id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col(
                "timestamp",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col("trace_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("span_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("severity_text", ColumnType::Text, None),
            col("severity_number", ColumnType::Int, None),
            col("body", ColumnType::Text, None),
            col("service_name", ColumnType::Text, None),
            col(
                "created_at",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn traces() -> VizMeta {
    VizMeta {
        columns: vec![
            col(
                "timestamp",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col("trace_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("span_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("parent_span_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("name", ColumnType::Text, Some(ColumnSemantic::Label)),
            col("start_time_unix_nano", ColumnType::Int, None),
            col("end_time_unix_nano", ColumnType::Int, None),
            col("service_name", ColumnType::Text, None),
            col("status_code", ColumnType::Int, None),
            col(
                "created_at",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn mtr_hops() -> VizMeta {
    VizMeta {
        columns: vec![
            col("time", ColumnType::Timestamptz, Some(ColumnSemantic::Time)),
            col("id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("trace_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("hop_number", ColumnType::Int, Some(ColumnSemantic::Value)),
            col("addr", ColumnType::Text, Some(ColumnSemantic::Label)),
            col("hostname", ColumnType::Text, Some(ColumnSemantic::Label)),
            col("ecmp_addrs", ColumnType::TextArray, None),
            col("asn", ColumnType::Int, None),
            col("asn_org", ColumnType::Text, None),
            col("mpls_labels", ColumnType::Jsonb, None),
            col("sent", ColumnType::Int, Some(ColumnSemantic::Value)),
            col("received", ColumnType::Int, Some(ColumnSemantic::Value)),
            col("loss_pct", ColumnType::Float, Some(ColumnSemantic::Value)).with_unit("%"),
            col("last_us", ColumnType::Int, Some(ColumnSemantic::Value)).with_unit("µs"),
            col("avg_us", ColumnType::Int, Some(ColumnSemantic::Value)).with_unit("µs"),
            col("min_us", ColumnType::Int, Some(ColumnSemantic::Value)).with_unit("µs"),
            col("max_us", ColumnType::Int, Some(ColumnSemantic::Value)).with_unit("µs"),
            col("stddev_us", ColumnType::Int, Some(ColumnSemantic::Value)).with_unit("µs"),
            col("jitter_us", ColumnType::Int, Some(ColumnSemantic::Value)).with_unit("µs"),
            col(
                "jitter_worst_us",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            )
            .with_unit("µs"),
            col(
                "jitter_interarrival_us",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            )
            .with_unit("µs"),
            col(
                "created_at",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col(
                "reply_time_exceeded",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            ),
            col(
                "reply_unreachable",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            ),
            col("reply_synack", ColumnType::Int, Some(ColumnSemantic::Value)),
            col("reply_rst", ColumnType::Int, Some(ColumnSemantic::Value)),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn mtr_traces() -> VizMeta {
    VizMeta {
        columns: vec![
            col("time", ColumnType::Timestamptz, Some(ColumnSemantic::Time)),
            col("id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("agent_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("gateway_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("check_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("check_name", ColumnType::Text, Some(ColumnSemantic::Label)),
            col("device_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("target", ColumnType::Text, Some(ColumnSemantic::Label)),
            col("target_ip", ColumnType::Text, Some(ColumnSemantic::Label)),
            col("target_reached", ColumnType::Bool, None),
            col("total_hops", ColumnType::Int, Some(ColumnSemantic::Value)),
            col("protocol", ColumnType::Text, None),
            col("ip_version", ColumnType::Int, None),
            col("packet_size", ColumnType::Int, None),
            col("partition", ColumnType::Text, None),
            col("error", ColumnType::Text, None),
            col(
                "created_at",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col("tcp_handshake_ttl", ColumnType::Int, None),
            col(
                "tcp_handshake_attempts",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            ),
            col("tcp_syn_sent", ColumnType::Int, Some(ColumnSemantic::Value)),
            col(
                "tcp_synack_received",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            ),
            col(
                "tcp_rst_received",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            ),
            col(
                "tcp_syn_unanswered",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            ),
            col(
                "tcp_syn_drop_pct",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            )
            .with_unit("%"),
            col(
                "tcp_syn_retransmits",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            ),
            col(
                "tcp_answered_after_retx",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            ),
            col(
                "tcp_ack_mismatch",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            ),
            col(
                "tcp_synack_duplicates",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            ),
            col(
                "tcp_handshake_rtt_min_us",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            )
            .with_unit("µs"),
            col(
                "tcp_handshake_rtt_avg_us",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            )
            .with_unit("µs"),
            col(
                "tcp_handshake_rtt_max_us",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            )
            .with_unit("µs"),
            col(
                "tcp_server_response_us",
                ColumnType::Int,
                Some(ColumnSemantic::Value),
            )
            .with_unit("µs"),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn trace_summaries() -> VizMeta {
    VizMeta {
        columns: vec![
            col(
                "timestamp",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col("trace_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("root_span_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col(
                "root_span_name",
                ColumnType::Text,
                Some(ColumnSemantic::Label),
            ),
            col(
                "root_service_name",
                ColumnType::Text,
                Some(ColumnSemantic::Label),
            ),
            col("root_span_kind", ColumnType::Int, None),
            col(
                "duration_ms",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            )
            .with_unit("ms"),
            col("service_set", ColumnType::TextArray, None),
            col("span_count", ColumnType::Int, Some(ColumnSemantic::Value)),
            col("error_count", ColumnType::Int, Some(ColumnSemantic::Value)),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

/// The OTel `service.name` catalog. Per-signal fields outside the caller's
/// permitted signals are always null.
pub(super) fn otel_services() -> VizMeta {
    VizMeta {
        columns: vec![
            col(
                "service_name",
                ColumnType::Text,
                Some(ColumnSemantic::Label),
            ),
            col("signals", ColumnType::TextArray, None),
            col(
                "last_seen",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col("logs_last_seen", ColumnType::Timestamptz, None),
            col("traces_last_seen", ColumnType::Timestamptz, None),
            col("metrics_last_seen", ColumnType::Timestamptz, None),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn otel_metrics() -> VizMeta {
    VizMeta {
        columns: vec![
            col(
                "timestamp",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col("trace_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("span_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("service_name", ColumnType::Text, None),
            col("span_name", ColumnType::Text, Some(ColumnSemantic::Label)),
            col(
                "duration_ms",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            )
            .with_unit("ms"),
            col("metric_type", ColumnType::Text, None),
            col("http_method", ColumnType::Text, None),
            col("http_route", ColumnType::Text, None),
            col("http_status_code", ColumnType::Text, None),
            col("grpc_service", ColumnType::Text, None),
            col("grpc_method", ColumnType::Text, None),
            col("grpc_status_code", ColumnType::Text, None),
            col("is_slow", ColumnType::Bool, None),
            col("component", ColumnType::Text, None),
            col("level", ColumnType::Text, None),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn anomalies(transitions: bool) -> VizMeta {
    use ColumnType::{Float, Int, Text, Timestamptz};

    let mut columns = vec![
        col("episode_uid", Text, Some(ColumnSemantic::Id)),
        col("device_uid", Text, Some(ColumnSemantic::Id)),
        col("detector", Text, Some(ColumnSemantic::Series)),
        col("metric_name", Text, Some(ColumnSemantic::Label)),
        col("if_index", Int, None),
    ];
    if transitions {
        columns.extend([
            col("observed_at", Timestamptz, Some(ColumnSemantic::Time)),
            col("id", Int, Some(ColumnSemantic::Id)),
            col("transition", Text, None),
            col("reason", Text, None),
            col("sample_value", Float, Some(ColumnSemantic::Value)),
            col("score", Float, None),
            col("drift_target", Float, None),
            col("drift_scale", Float, None),
            col("drift_level", Float, None),
            col("drift_shift_sigma", Float, None),
            col("cusum_pos", Float, None),
            col("cusum_neg", Float, None),
            col("reopen_count", Int, None),
            col("update_reason", Text, None),
            col("clear_reason", Text, None),
        ]);
    } else {
        columns.extend([
            col("last_seen_at", Timestamptz, Some(ColumnSemantic::Time)),
            col("finding_uid", Text, Some(ColumnSemantic::Id)),
            col("metric_class", Text, None),
            col("status", Text, None),
            col("severity_id", Int, None),
            col("peak_severity_id", Int, None),
            col("effect_size", Float, None),
            col("peak_score", Float, Some(ColumnSemantic::Value)),
            col("opened_at", Timestamptz, None),
            col("cleared_at", Timestamptz, None),
            col("clear_reason", Text, None),
            col("occurrence_count", Int, None),
            col("reopen_count", Int, None),
            col("producer_version", Text, None),
            col("last_transition", Text, None),
        ]);
    }
    VizMeta {
        columns,
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn capacity_forecasts() -> VizMeta {
    VizMeta {
        columns: vec![
            col(
                "forecasted_at",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col("resource_key", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("resource_type", ColumnType::Text, None),
            col("resource_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col(
                "resource_label",
                ColumnType::Text,
                Some(ColumnSemantic::Label),
            ),
            col(
                "metric_class",
                ColumnType::Text,
                Some(ColumnSemantic::Series),
            ),
            col(
                "metric_name",
                ColumnType::Text,
                Some(ColumnSemantic::Series),
            ),
            col("horizon_seconds", ColumnType::Int, None),
            col(
                "horizon_ends_at",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col("sample_count", ColumnType::Int, Some(ColumnSemantic::Value)),
            col("model", ColumnType::Text, None),
            col("status", ColumnType::Text, None),
            col(
                "current_value",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            ),
            col(
                "projected_value",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            ),
            col(
                "projected_exhaustion_at",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col(
                "exhaustion_threshold",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            ),
            col("confidence", ColumnType::Float, Some(ColumnSemantic::Value)),
            col(
                "lower_bound",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            ),
            col(
                "upper_bound",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            ),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Timeseries,
            x: Some("forecasted_at".to_string()),
            y: Some("projected_value".to_string()),
            series: Some("metric_name".to_string()),
        }],
    }
}

pub(super) fn otel_metric_points() -> VizMeta {
    VizMeta {
        columns: vec![
            col(
                "timestamp",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col(
                "metric_name",
                ColumnType::Text,
                Some(ColumnSemantic::Series),
            ),
            col("metric_type", ColumnType::Text, None),
            col("unit", ColumnType::Text, None),
            col("temporality", ColumnType::Text, None),
            col("is_monotonic", ColumnType::Bool, None),
            col("service_name", ColumnType::Text, None),
            col("attributes", ColumnType::Text, None),
            col(
                "attributes_hash",
                ColumnType::Text,
                Some(ColumnSemantic::Id),
            ),
            col("value", ColumnType::Float, Some(ColumnSemantic::Value)),
            col("count", ColumnType::Int, Some(ColumnSemantic::Value)),
            col("sum", ColumnType::Float, Some(ColumnSemantic::Value)),
            col("bucket_counts", ColumnType::Text, None),
            col("explicit_bounds", ColumnType::Text, None),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Timeseries,
            x: Some("timestamp".to_string()),
            y: Some("value".to_string()),
            series: Some("metric_name".to_string()),
        }],
    }
}

pub(super) fn security_events() -> VizMeta {
    VizMeta {
        columns: vec![
            col("id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col(
                "occurred_at",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col("kind", ColumnType::Text, None),
            col("severity", ColumnType::Text, None),
            col("actor_id", ColumnType::Text, None),
            col("ip", ColumnType::Text, None),
            col("route", ColumnType::Text, None),
            col("correlation_id", ColumnType::Text, None),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}

pub(super) fn rum_beacons() -> VizMeta {
    VizMeta {
        columns: vec![
            col(
                "observed_at",
                ColumnType::Timestamptz,
                Some(ColumnSemantic::Time),
            ),
            col(
                "web_property_id",
                ColumnType::Text,
                Some(ColumnSemantic::Id),
            ),
            col("beacon_id", ColumnType::Text, Some(ColumnSemantic::Id)),
            col("metric_path", ColumnType::Text, Some(ColumnSemantic::Label)),
            col("lcp_ms", ColumnType::Float, Some(ColumnSemantic::Value)).with_unit("ms"),
            col("inp_ms", ColumnType::Float, Some(ColumnSemantic::Value)).with_unit("ms"),
            col("cls", ColumnType::Float, Some(ColumnSemantic::Value)),
            col("fcp_ms", ColumnType::Float, Some(ColumnSemantic::Value)).with_unit("ms"),
            col("ttfb_ms", ColumnType::Float, Some(ColumnSemantic::Value)).with_unit("ms"),
            col(
                "page_load_ms",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            )
            .with_unit("ms"),
            col(
                "cdn_edge_rtt_ms",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            )
            .with_unit("ms"),
            col(
                "cdn_origin_rtt_ms",
                ColumnType::Float,
                Some(ColumnSemantic::Value),
            )
            .with_unit("ms"),
            col("has_error", ColumnType::Bool, None),
            col("prefix_tag", ColumnType::Text, Some(ColumnSemantic::Label)),
            col("country", ColumnType::Text, None),
        ],
        suggestions: vec![VizSuggestion {
            kind: VizKind::Table,
            x: None,
            y: None,
            series: None,
        }],
    }
}
