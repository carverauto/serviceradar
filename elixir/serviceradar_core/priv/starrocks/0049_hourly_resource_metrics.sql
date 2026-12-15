-- Preserve dimensions the general metrics rollup intentionally drops.
CREATE MATERIALIZED VIEW IF NOT EXISTS serviceradar.timeseries_metrics_disk_hourly
PARTITION BY day
DISTRIBUTED BY HASH(device_id) BUCKETS 1
REFRESH DEFERRED MANUAL
PROPERTIES (
  "replication_num" = "3",
  "partition_refresh_number" = "1"
)
AS
SELECT
  date_trunc('day', `timestamp`) AS day,
  date_trunc('hour', `timestamp`) AS bucket,
  device_id, metric_type, metric_name, series_key,
  get_json_string(tags, '$.mount_point') AS mount_point,
  AVG(value) AS avg_value, MIN(value) AS min_value, MAX(value) AS max_value,
  COUNT(*) AS sample_count
FROM serviceradar.timeseries_metrics
WHERE device_id IS NOT NULL AND metric_type = 'sysmon.disk'
  AND get_json_string(tags, '$.mount_point') IS NOT NULL
GROUP BY 1, 2, 3, 4, 5, 6, 7;

ALTER MATERIALIZED VIEW serviceradar.timeseries_metrics_disk_hourly REFRESH ASYNC EVERY(INTERVAL 5 MINUTE);

-- Hour-local derivatives keep a refresh independent of the previous day.
-- Skip resets and weight valid rates by elapsed time, as in the raw SRQL path.
CREATE MATERIALIZED VIEW IF NOT EXISTS serviceradar.timeseries_metrics_interface_hourly
PARTITION BY day
DISTRIBUTED BY HASH(device_id) BUCKETS 1
REFRESH DEFERRED MANUAL
PROPERTIES (
  "replication_num" = "3",
  "partition_refresh_number" = "1"
)
AS
SELECT
  day, bucket, device_id, metric_type, metric_name, series_key,
  `partition`, target_device_ip, if_index,
  AVG(v) AS avg_value, MIN(v) AS min_value, MAX(v) AS max_value,
  COUNT(*) AS sample_count,
  SUM(delta_v) AS delta_value,
  SUM(IF(delta_v IS NULL, 0, elapsed)) AS duration_seconds,
  SUM(delta_v) / NULLIF(SUM(IF(delta_v IS NULL, 0, elapsed)), 0) AS avg_rate_per_second
FROM (
  SELECT day, bucket, device_id, metric_type, metric_name, series_key,
    `partition`, target_device_ip, if_index, v, elapsed,
    CASE
      WHEN elapsed <= 0 THEN NULL
      WHEN counter_width = 32 AND (v >= 4294967296 OR prev_v >= 4294967296) THEN NULL
      WHEN v >= prev_v THEN v - prev_v
      WHEN (counter_width = 32 OR (counter_width IS NULL AND prev_v < 4294967296))
        AND (v + 4294967296 - prev_v) / elapsed <= 4294967296 THEN v + 4294967296 - prev_v
      ELSE NULL
    END AS delta_v
  FROM (
    SELECT
      date_trunc('day', `timestamp`) AS day,
      date_trunc('hour', `timestamp`) AS bucket,
      device_id, metric_type, metric_name, series_key,
      `partition`, target_device_ip, if_index, value AS v, counter_width,
      LAG(value) OVER (
        PARTITION BY date_trunc('day', `timestamp`), date_trunc('hour', `timestamp`),
          gateway_id, COALESCE(agent_id, ''), device_id, `partition`, target_device_ip,
          if_index, metric_type, metric_name, series_key
        ORDER BY `timestamp`
      ) AS prev_v,
      milliseconds_diff(`timestamp`, LAG(`timestamp`) OVER (
        PARTITION BY date_trunc('day', `timestamp`), date_trunc('hour', `timestamp`),
          gateway_id, COALESCE(agent_id, ''), device_id, `partition`, target_device_ip,
          if_index, metric_type, metric_name, series_key
        ORDER BY `timestamp`
      )) / 1000.0 AS elapsed
    FROM serviceradar.timeseries_metrics
    WHERE device_id IS NOT NULL AND metric_type = 'snmp' AND if_index IS NOT NULL
      AND COALESCE(is_delta, false) = false
  ) ordered_samples
) rated
GROUP BY 1, 2, 3, 4, 5, 6, 7, 8, 9;

ALTER MATERIALIZED VIEW serviceradar.timeseries_metrics_interface_hourly REFRESH ASYNC EVERY(INTERVAL 5 MINUTE);
