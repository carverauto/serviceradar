//! The counter derivative used by both chart buckets and bounded latest-rate reads.
//! Keep backend differences here: the warehouse does not retain the producer ceiling.

/// Maximum elapsed seconds between consecutive gNMI counter samples before
/// rate derivation suppresses the segment as stale.
pub const GNMI_STALENESS_THRESHOLD_SECONDS: u64 = 300;

pub(super) fn postgres_ceiling(metadata: &str) -> String {
    format!(
        r"CASE
      WHEN {metadata}->>'max_counter_rate_per_second' ~ '^[0-9]+(\.[0-9]+){{0,1}}$'
        THEN ({metadata}->>'max_counter_rate_per_second')::double precision
      ELSE NULL
    END"
    )
}

pub(super) fn postgres(value: &str, previous: &str, elapsed: &str) -> String {
    format!(
        "CASE
      WHEN counter_width = 32 AND ({value} >= 4294967296 OR {previous} >= 4294967296) THEN NULL
      WHEN {value} >= {previous}
        AND (max_rate_per_second IS NULL
          OR ({value} - {previous}) / {elapsed} <= max_rate_per_second)
        THEN ({value} - {previous}) / {elapsed}
      WHEN counter_width = 64 AND max_rate_per_second IS NOT NULL
        AND ({value} + 18446744073709551616 - {previous}) / {elapsed} <= max_rate_per_second
        THEN ({value} + 18446744073709551616 - {previous}) / {elapsed}
      WHEN counter_width = 32
        AND ({value} + 4294967296 - {previous}) / {elapsed} <= COALESCE(max_rate_per_second, 4294967296)
        THEN ({value} + 4294967296 - {previous}) / {elapsed}
      WHEN counter_width IS NULL AND {previous} < 4294967296
        AND ({value} + 4294967296 - {previous}) / {elapsed} <= COALESCE(max_rate_per_second, 4294967296)
        THEN ({value} + 4294967296 - {previous}) / {elapsed}
      ELSE NULL
    END"
    )
}

pub(super) fn warehouse(value: &str, previous: &str, elapsed: &str) -> String {
    let wrapped = format!("({value} + 4294967296 - {previous}) / {elapsed}");
    format!(
        "CASE \
WHEN counter_width = 32 AND ({value} >= 4294967296 OR {previous} >= 4294967296) THEN NULL \
WHEN {value} >= {previous} THEN ({value} - {previous}) / {elapsed} \
WHEN counter_width = 32 AND {wrapped} <= 4294967296 THEN {wrapped} \
WHEN counter_width IS NULL AND {previous} < 4294967296 AND {wrapped} <= 4294967296 THEN {wrapped} \
ELSE NULL END"
    )
}

/// gNMI query-time counter rate derivation for PostgreSQL (`delta_bytes * 8 / delta_seconds`
/// for byte-unit counters, `delta / delta_seconds` for count-unit counters).
///
/// Enforces strict discontinuity suppression (returning `NULL`, never `0`, a negative spike,
/// or a 32/64-bit wrap salvage) on:
/// - non-positive elapsed time or elapsed gap exceeding `GNMI_STALENESS_THRESHOLD_SECONDS`
/// - `series_key` switches
/// - counter resets (`value < previous` or negative values)
/// - reconnect / gap / discontinuity markers or `reset_anchor` / `start_time_unix_nano` shifts
#[allow(clippy::too_many_arguments)]
pub(super) fn gnmi_postgres(
    value: &str,
    previous: &str,
    elapsed: &str,
    series_key: &str,
    prev_series_key: &str,
    metadata: &str,
    prev_metadata: &str,
    unit: &str,
    metric_name: &str,
) -> String {
    format!(
        "CASE
      WHEN {elapsed} IS NULL OR {elapsed} <= 0 OR {elapsed} > {GNMI_STALENESS_THRESHOLD_SECONDS}.0 THEN NULL
      WHEN {series_key} IS DISTINCT FROM {prev_series_key} THEN NULL
      WHEN {value} < 0 OR {previous} < 0 OR {value} < {previous} THEN NULL
      WHEN COALESCE({metadata}->>'discontinuity', '') IN ('true', '1')
        OR COALESCE({metadata}->>'reconnect', '') IN ('true', '1')
        OR COALESCE({metadata}->>'gap', '') IN ('true', '1') THEN NULL
      WHEN NULLIF({metadata}->>'reset_anchor', '') IS NOT NULL
        AND (LOWER({metadata}->>'reset_anchor') IN ('reconnect', 'gap', 'reset', 'true', '1')
          OR ({metadata}->>'reset_anchor') IS DISTINCT FROM ({prev_metadata}->>'reset_anchor')) THEN NULL
      WHEN NULLIF({metadata}->>'start_time_unix_nano', '') IS NOT NULL
        AND NULLIF({prev_metadata}->>'start_time_unix_nano', '') IS NOT NULL
        AND ({metadata}->>'start_time_unix_nano') <> ({prev_metadata}->>'start_time_unix_nano') THEN NULL
      ELSE (({value} - {previous}) * CASE WHEN {unit} IN ('By', 'bytes', 'B') OR ({unit} IS NULL AND {metric_name} IN ('gnmi.interface.in_octets', 'gnmi.interface.out_octets')) THEN 8.0 ELSE 1.0 END) / {elapsed}
    END"
    )
}

/// gNMI query-time counter rate derivation for StarRocks (`delta_bytes * 8 / delta_seconds`
/// for byte-unit counters, `delta / delta_seconds` for count-unit counters), with identical
/// discontinuity suppression to `gnmi_postgres`.
#[allow(clippy::too_many_arguments)]
pub(super) fn gnmi_warehouse(
    value: &str,
    previous: &str,
    elapsed: &str,
    series_key: &str,
    prev_series_key: &str,
    metadata: &str,
    prev_metadata: &str,
    unit: &str,
    metric_name: &str,
) -> String {
    format!(
        "CASE \
WHEN {elapsed} IS NULL OR {elapsed} <= 0 OR {elapsed} > {GNMI_STALENESS_THRESHOLD_SECONDS}.0 THEN NULL \
WHEN NOT ({series_key} <=> {prev_series_key}) THEN NULL \
WHEN {value} < 0 OR {previous} < 0 OR {value} < {previous} THEN NULL \
WHEN COALESCE(get_json_string({metadata}, '$.discontinuity'), '') IN ('true', '1') \
OR COALESCE(get_json_string({metadata}, '$.reconnect'), '') IN ('true', '1') \
OR COALESCE(get_json_string({metadata}, '$.gap'), '') IN ('true', '1') THEN NULL \
WHEN NULLIF(get_json_string({metadata}, '$.reset_anchor'), '') IS NOT NULL \
AND (LOWER(get_json_string({metadata}, '$.reset_anchor')) IN ('reconnect', 'gap', 'reset', 'true', '1') \
OR NOT (get_json_string({metadata}, '$.reset_anchor') <=> get_json_string({prev_metadata}, '$.reset_anchor'))) THEN NULL \
WHEN NULLIF(get_json_string({metadata}, '$.start_time_unix_nano'), '') IS NOT NULL \
AND NULLIF(get_json_string({prev_metadata}, '$.start_time_unix_nano'), '') IS NOT NULL \
AND get_json_string({metadata}, '$.start_time_unix_nano') <> get_json_string({prev_metadata}, '$.start_time_unix_nano') THEN NULL \
ELSE (({value} - {previous}) * CASE WHEN {unit} IN ('By', 'bytes', 'B') OR ({unit} IS NULL AND {metric_name} IN ('gnmi.interface.in_octets', 'gnmi.interface.out_octets')) THEN 8.0 ELSE 1.0 END) / {elapsed} \
END"
    )
}
