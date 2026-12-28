use super::*;

pub(super) fn observe_host_cpu_aggregate(
    engine: &mut DetectorEngine,
    resource: &addon_sdk::metric_pb::MetricResource,
    metric_class: &str,
    metric: &Metric,
    point: &MetricPoint,
    value: f64,
    host_profile: SeriesProfile,
) -> Option<(Metric, MetricPoint, String, String)> {
    if !matches!(gauge_class(metric), Some(GaugeClass::Cpu)) {
        return None;
    }

    let core_id = entry_value(&point.attributes, &["core_id"])
        .or_else(|| entry_value(&metric.tags, &["core_id"]))?;
    let host_metric = host_cpu_aggregate_metric(metric);
    let identity_point = MetricPoint::default();
    let host_series_key = series_key_for(resource, &host_metric, &identity_point);
    let saturation_gate = host_profile
        .saturation_gate
        .map_or(85.0, |gate| gate.min_value);
    let sample = engine.observe_host_cpu_core_sample(
        &host_series_key,
        core_id,
        value,
        point.observed_at_unix_nano,
        CPU_EVALUATION_INTERVAL_NS,
        saturation_gate,
    )?;
    let host_point = host_cpu_aggregate_point(sample);
    let host_seasonal_key = seasonal_series_key(resource, metric_class, &host_metric, &host_point);

    Some((host_metric, host_point, host_series_key, host_seasonal_key))
}

fn host_cpu_aggregate_metric(metric: &Metric) -> Metric {
    let mut host_metric = metric.clone();
    host_metric
        .tags
        .retain(|entry| entry.key != "core_id" && entry.key != "label");
    host_metric
}

fn host_cpu_aggregate_point(sample: HostCpuAggregateSample) -> MetricPoint {
    MetricPoint {
        value: sample.mean_value,
        observed_at_unix_nano: sample.observed_at_unix_nano,
        metadata: vec![
            string_entry("aggregation", "host_cpu_mean"),
            string_entry(
                "slot_start_unix_nano",
                &sample.slot_start_unix_nano.to_string(),
            ),
            string_entry("core_count", &sample.core_count.to_string()),
            string_entry("cores_above_gate", &sample.cores_above_gate.to_string()),
            string_entry(
                "cores_above_gate_fraction",
                &format!("{:.6}", sample.fraction_above_gate),
            ),
            string_entry("peak_value", &format!("{:.6}", sample.peak_value)),
            string_entry("peak_at_unix_nano", &sample.peak_at_unix_nano.to_string()),
        ],
        ..Default::default()
    }
}

fn string_entry(key: &str, value: &str) -> StringMapEntry {
    StringMapEntry {
        key: key.to_string(),
        value: value.to_string(),
    }
}
