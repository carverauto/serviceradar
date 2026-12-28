use super::*;

pub(super) fn spike_severity_id(
    metric: &Metric,
    point: &MetricPoint,
    verdict: &ReasonVerdict,
    confirmed: bool,
    options: &VerdictRecordOptions,
) -> i64 {
    let severity_policy = options.severity_policy;
    let score = bounded_score(verdict.score);
    let base = severity_id_from_score_with_policy(score, confirmed, severity_policy);

    if !confirmed {
        return severity_policy.capped(base);
    }

    if !practical_significance_passes(metric, verdict, options.abs_effect_floor) {
        return severity_policy.capped(2);
    }

    if base < 4 {
        return severity_policy.capped(base);
    }

    if is_per_core_cpu(metric, point) {
        return severity_policy.capped(4);
    }

    let severity_id = if critical_impact_passes(metric, verdict, options.episode)
        && episode_duration_at_least(options.episode, options.critical_min_duration_secs)
    {
        5
    } else {
        4
    };
    severity_policy.capped(severity_id)
}

pub(super) fn drift_severity_id(
    drift: CusumDrift,
    magnitude: f64,
    ts_nano: u64,
    drift_escalate_after_secs: u64,
) -> i64 {
    if drift.transition == AnomalyTransition::Update
        && magnitude >= 8.0
        && drift.episode.is_some_and(|episode| {
            ts_nano.saturating_sub(episode.started_at_unix_nano)
                >= seconds_to_ns(drift_escalate_after_secs.max(1))
        })
    {
        4
    } else {
        3
    }
}

/// Confirmation-aware OCSF severity for bounded anomaly evidence.
///
/// This base band table deliberately stops at High. Critical is not a score
/// cutpoint: callers must additionally prove class impact and duration.
#[cfg(test)]
pub(crate) fn severity_id_from_score(score: f64, confirmed: bool) -> i64 {
    severity_id_from_score_with_policy(score, confirmed, SeverityPolicy::default())
}

fn severity_id_from_score_with_policy(
    score: f64,
    confirmed: bool,
    severity_policy: SeverityPolicy,
) -> i64 {
    if !confirmed {
        return 2;
    }

    let (medium_at, high_at) = severity_policy.bands();

    if score >= high_at {
        4
    } else if score >= medium_at {
        3
    } else {
        2
    }
}

fn practical_significance_passes(
    metric: &Metric,
    verdict: &ReasonVerdict,
    abs_effect_floor: f64,
) -> bool {
    if is_utilization_percent_gauge(metric) {
        return signal_center(verdict)
            .is_none_or(|center| (verdict.sample_value - center).abs() >= 5.0);
    }

    if is_cumulative_counter(metric) {
        return signal_center(verdict).is_none_or(|center| {
            let delta = (verdict.sample_value - center).abs();
            let relative_floor = 0.30 * center.abs();
            delta >= relative_floor.max(abs_effect_floor.max(0.0))
        });
    }

    true
}

fn critical_impact_passes(
    metric: &Metric,
    verdict: &ReasonVerdict,
    episode: Option<AnomalyEpisode>,
) -> bool {
    let Some(threshold) = critical_saturation_threshold(metric) else {
        return false;
    };
    let peak = episode.map_or(verdict.sample_value, |episode| episode.peak_value);
    peak >= threshold
}

fn critical_saturation_threshold(metric: &Metric) -> Option<f64> {
    match gauge_class(metric) {
        Some(GaugeClass::Cpu) => Some(85.0),
        Some(GaugeClass::Mem) => Some(80.0),
        Some(GaugeClass::Disk) | None => None,
    }
}

fn is_per_core_cpu(metric: &Metric, point: &MetricPoint) -> bool {
    matches!(gauge_class(metric), Some(GaugeClass::Cpu))
        && entry_value(&metric.tags, &["core_id"])
            .or_else(|| entry_value(&point.attributes, &["core_id"]))
            .is_some()
}

fn signal_center(verdict: &ReasonVerdict) -> Option<f64> {
    verdict
        .signals
        .iter()
        .find_map(|signal| signal.mean.filter(|mean| mean.is_finite()))
}

fn episode_duration_at_least(episode: Option<AnomalyEpisode>, seconds: u64) -> bool {
    episode.is_some_and(|episode| {
        episode
            .ended_at_unix_nano
            .saturating_sub(episode.started_at_unix_nano)
            >= seconds_to_ns(seconds.max(1))
    })
}

fn seconds_to_ns(seconds: u64) -> u64 {
    seconds.saturating_mul(1_000_000_000)
}

pub(super) fn bounded_score(score: f64) -> f64 {
    if !score.is_finite() || score < 0.0 {
        0.0
    } else {
        score.min(MAX_STORED_ANOMALY_SCORE)
    }
}

pub(super) fn episode_uid_for(finding_uid: &str, episode_started_at_unix_nano: u64) -> String {
    deterministic_uuid_like(&format!(
        "{EPISODE_UID_NAMESPACE}:{finding_uid}:{episode_started_at_unix_nano}"
    ))
}

pub(super) fn transition_event_id(episode_uid: &str, transition: &str, severity_id: i64) -> String {
    format!("anomaly:{episode_uid}:{transition}:severity-{severity_id}")
}

fn deterministic_uuid_like(name: &str) -> String {
    let digest = Sha256::digest(name.as_bytes());
    let mut bytes = [0_u8; 16];
    bytes.copy_from_slice(&digest[..16]);
    bytes[6] = (bytes[6] & 0x0f) | 0x50;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;

    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        bytes[0],
        bytes[1],
        bytes[2],
        bytes[3],
        bytes[4],
        bytes[5],
        bytes[6],
        bytes[7],
        bytes[8],
        bytes[9],
        bytes[10],
        bytes[11],
        bytes[12],
        bytes[13],
        bytes[14],
        bytes[15]
    )
}

pub(super) fn anomaly_signals(verdict: &ReasonVerdict) -> Vec<serde_json::Value> {
    verdict.signals.iter().map(signal_json).collect()
}

fn signal_json(signal: &SignalVerdict) -> serde_json::Value {
    serde_json::json!({
        "name": &signal.name,
        "enabled": signal.enabled,
        "ready": signal.ready,
        "breached": signal.breached,
        "score": signal.score,
        "threshold": signal.threshold,
        "sample_count": signal.sample_count,
        "mean": signal.mean,
        "stddev": signal.stddev,
        "reason": &signal.reason,
    })
}
