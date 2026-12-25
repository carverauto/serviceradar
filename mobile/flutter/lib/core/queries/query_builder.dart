/// Deterministic SRQL query builders enforcing mobile safety invariants:
/// - Alert severity sorting is always `sort:severity:desc` (never `asc`).
/// - Open alerts include `acknowledged`: `status:(pending,acknowledged,escalated)`.
/// - Every grouped count query carries an explicit `limit:`.
/// - Devices scale queries use `availability_changed_at`, `network`, a 30-day
///   cutoff, and at most 100 rows.
library;

/// Escapes a value for inclusion inside double quotes in an SRQL filter.
String srqlQuote(String value) {
  final escaped = value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
  return '"$escaped"';
}

/// Formats a UTC timestamp as an ISO-8601 `Z` string without fractional zeros.
String srqlIsoTime(DateTime value) {
  final utc = value.toUtc();
  final iso = utc.toIso8601String();
  if (iso.endsWith('.000Z')) {
    return '${iso.substring(0, iso.length - 5)}Z';
  }
  return iso;
}

String srqlTimeRange(DateTime start, DateTime end) =>
    'time:[${srqlIsoTime(start)},${srqlIsoTime(end)}]';

String srqlValueList(Iterable<String> values) {
  final list = values.toList();
  if (list.length == 1) return srqlQuote(list.first);
  return '(${list.map(srqlQuote).join(',')})';
}

final _ipv4Exact = RegExp(r'^(\d{1,3}\.){3}\d{1,3}$');
final _cidrRegex = RegExp(r'^[0-9a-fA-F:.]+/\d{1,3}$');
final _ipv6Regex = RegExp(r'^[0-9a-fA-F:]+$');
final _macRegex = RegExp(r'^([0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}$');
final _partialIpv4 = RegExp(r'^(\d{1,3}\.){1,3}$');
final _hexTraceId = RegExp(r'^[0-9a-fA-F]{32}$');

/// Open alert statuses in canonical contract order.
const String openAlertStatuses = 'status:(pending,acknowledged,escalated)';

/// Severity expression for log error lines.
const String logErrorSeverityFilter =
    'severity:(fatal,emergency,alert,severity_number_fatal,'
    'severity_number_fatal2,severity_number_fatal3,severity_number_fatal4,'
    'error,err,critical,severity_number_error,severity_number_error2,'
    'severity_number_error3,severity_number_error4) '
    'severity_number:(21,22,23,24,17,18,19,20) severity_match:any';

const String logWarningSeverityFilter =
    'severity:(warning,warn,severity_number_warn,severity_number_warn2,'
    'severity_number_warn3,severity_number_warn4) '
    'severity_number:(13,14,15,16) severity_match:any';

const String logInfoSeverityFilter =
    'severity:(info,information,informational,notice,severity_number_info,'
    'severity_number_info2,severity_number_info3,severity_number_info4) '
    'severity_number:(9,10,11,12) severity_match:any';

/// Max rows returned by Devices scale list queries.
const int maxDevicesScaleRows = 100;

final class SrqlQueryBuilder {
  const SrqlQueryBuilder._();

  // ---- Alerts (always sort:severity:desc, open includes acknowledged) ----

  static String openAlerts({int limit = 100, String? time}) => [
    'in:alerts',
    openAlertStatuses,
    if (time != null) 'time:$time',
    'sort:severity:desc,status:desc,triggered_at:desc',
    'limit:$limit',
  ].join(' ');

  static String openAlertsOfDevice(String deviceUid, {int limit = 100}) =>
      'in:alerts device_uid:${srqlQuote(deviceUid)} $openAlertStatuses '
      'sort:severity:desc,triggered_at:desc limit:$limit';

  static String openAlertsWithoutDevice({int limit = 100}) =>
      'in:alerts !device_uid:% $openAlertStatuses '
      'sort:severity:desc,triggered_at:desc limit:$limit';

  static String criticalOpenAlerts({int limit = 100}) =>
      'in:alerts severity:(emergency,critical) $openAlertStatuses '
      'sort:severity:desc,triggered_at:desc,id:desc limit:$limit';

  static String alertsBySeverity({int limit = 20}) =>
      'in:alerts $openAlertStatuses '
      'stats:"count() as alerts by severity,status" limit:$limit';

  static String alertsByDevice({int limit = 1000}) =>
      'in:alerts $openAlertStatuses '
      'stats:"count() as alerts by device_uid,severity" limit:$limit';

  static String alertById(String alertId) =>
      'in:alerts id:${srqlQuote(alertId)}';

  static String alertsResolvedCount({String time = 'last_7d', int limit = 1}) =>
      'in:alerts status:resolved time:$time '
      'stats:"count() as alerts by status" limit:$limit';

  static String newOpenAlerts({String time = 'last_24h', int limit = 100}) =>
      'in:alerts $openAlertStatuses time:$time '
      'sort:severity:desc,status:desc,triggered_at:desc limit:$limit';

  static String raisedAlerts({String time = 'last_24h', int limit = 20}) =>
      'in:alerts time:$time stats:"count() as alerts by severity,status" '
      'limit:$limit';

  static String deviceOpenAlertsCount(String deviceUid, {int limit = 10}) =>
      'in:alerts device_uid:${srqlQuote(deviceUid)} $openAlertStatuses '
      'stats:"count() as alerts by status" limit:$limit';

  // ---- Devices (scale-safe: availability_changed_at, network, 30d, <=100) ----

  static int _clampDevicesLimit(int limit) =>
      limit.clamp(1, maxDevicesScaleRows);

  static String devicesByAvailability({int limit = 20}) =>
      'in:devices stats:"count() as devices by availability" limit:$limit';

  static String devicesBySite({int limit = 500}) =>
      'in:devices stats:"count() as devices by tags.site,availability" '
      'sort:availability:desc,devices:desc limit:$limit';

  static String devicesByType({int limit = 20}) =>
      'in:devices stats:"count() as devices by type" limit:$limit';

  static String devicesByKind({int limit = 500}) =>
      'in:devices stats:"count() as devices by type,availability" '
      'sort:availability:desc,devices:desc,type:asc limit:$limit';

  static String devicesOfflineBySite({int limit = 100}) =>
      'in:devices availability:unavailable stats:"count() as devices by tags.site" '
      'limit:$limit';

  static String devicesByRisk({int limit = 20}) =>
      'in:devices stats:"count() as devices by risk_level" limit:$limit';

  static String devicesAtRisk({int limit = maxDevicesScaleRows}) =>
      'in:devices risk_level:(Critical,High) '
      'sort:hostname:asc,ip:asc,uid:asc limit:${_clampDevicesLimit(limit)}';

  /// Lists recently offline devices within the 30-day cutoff using
  /// `availability_changed_at`, optionally filtered by [site] or [network].
  static String devicesOfflineScale({
    required DateTime now,
    String? site,
    String? network,
    int limit = maxDevicesScaleRows,
  }) {
    final cutoff = now.toUtc().subtract(const Duration(days: 30));
    return [
      'in:devices',
      'availability:unavailable',
      'availability_changed_at:>=${srqlIsoTime(cutoff)}',
      if (site != null && site.isNotEmpty) 'tags.site:${srqlValueList([site])}',
      if (network != null && network.isNotEmpty) 'ip:${srqlQuote(network)}',
      'sort:availability_changed_at:desc',
      'limit:${_clampDevicesLimit(limit)}',
    ].join(' ');
  }

  /// Lists devices not seen for more than 30 days using `availability_changed_at`.
  static String devicesNotSeenOver30Days({
    required DateTime now,
    String? site,
    String? network,
    int limit = maxDevicesScaleRows,
  }) {
    final cutoff = now.toUtc().subtract(const Duration(days: 30));
    return [
      'in:devices',
      'availability:unavailable',
      'availability_changed_at:<${srqlIsoTime(cutoff)}',
      if (site != null && site.isNotEmpty) 'tags.site:${srqlValueList([site])}',
      if (network != null && network.isNotEmpty) 'ip:${srqlQuote(network)}',
      'sort:availability_changed_at:desc',
      'limit:${_clampDevicesLimit(limit)}',
    ].join(' ');
  }

  /// True fleet-wide count of devices not seen for more than 30 days.
  static String devicesNotSeenOver30DaysCount({required DateTime now}) {
    final cutoff = now.toUtc().subtract(const Duration(days: 30));
    return 'in:devices availability:unavailable '
        'availability_changed_at:<${srqlIsoTime(cutoff)} '
        'stats:"count() as devices" limit:1';
  }

  /// Counts devices not seen for more than 30 days, grouped by [field].
  static String devicesNotSeenOver30DaysBy(
    String field, {
    required DateTime now,
  }) {
    final cutoff = now.toUtc().subtract(const Duration(days: 30));
    return 'in:devices availability:unavailable '
        'availability_changed_at:<${srqlIsoTime(cutoff)} '
        'stats:"count() as devices by $field" limit:500';
  }

  /// Lists online devices filtered by optional [site] or CIDR [network].
  static String devicesOnlineScale({
    String? site,
    String? network,
    int limit = maxDevicesScaleRows,
  }) => [
    'in:devices',
    'availability:available',
    if (site != null && site.isNotEmpty) 'tags.site:${srqlValueList([site])}',
    if (network != null && network.isNotEmpty) 'ip:${srqlQuote(network)}',
    'sort:hostname:asc,ip:asc,uid:asc',
    'limit:${_clampDevicesLimit(limit)}',
  ].join(' ');

  static String devicesSearch(
    String search, {
    int limit = maxDevicesScaleRows,
  }) {
    final trimmed = search.trim();
    final filter = _deviceSearchClause(trimmed);
    return [
      'in:devices',
      ?filter,
      'sort:hostname:asc',
      'limit:${_clampDevicesLimit(limit)}',
    ].join(' ');
  }

  static String? _deviceSearchClause(String value) {
    if (value.isEmpty) return null;
    if (_ipv4Exact.hasMatch(value) ||
        _cidrRegex.hasMatch(value) ||
        (value.contains(':') && _ipv6Regex.hasMatch(value))) {
      return 'ip:${srqlQuote(value)}';
    }
    if (_partialIpv4.hasMatch(value)) {
      return 'ip:${srqlQuote('%$value%')}';
    }
    if (_macRegex.hasMatch(value)) {
      return 'mac:${srqlQuote(value)}';
    }
    return 'hostname:${srqlQuote('%$value%')}';
  }

  static String deviceDetail(String uid) =>
      'in:devices uid:${srqlQuote(uid)} include_deleted:true '
      'include_inactive:true include_retired:true';

  static String deviceAvailabilityHistory(
    String uid, {
    String time = 'last_7d',
    int limit = 100,
  }) =>
      'in:device_availability_history device_uid:${srqlQuote(uid)} '
      'time:$time sort:changed_at:desc limit:$limit';

  /// Per-interface octet-rate series split by counter name, matching the
  /// `interface_traffic_last_24h` mobile query contract.
  static String interfaceTrafficSeries(
    String uid, {
    required int ifIndex,
    required String time,
  }) {
    final bucket = _bucketForTime(time);
    return 'in:timeseries_metrics device_id:${srqlQuote(uid)} '
        'if_index:$ifIndex '
        'metric_name:("ifHCInOctets","ifHCOutOctets","ifInOctets",'
        '"ifOutOctets","network.bytes_recv","network.bytes_sent") '
        'time:$time bucket:$bucket agg:rate series:metric_name '
        'sort:timestamp:desc';
  }

  /// Bucketed sysmon series for one device, matching the `device_cpu_*`,
  /// `device_memory_last_24h` and `device_disk_last_24h` query contracts.
  static String deviceSysmonSeries(
    String uid, {
    required String metricType,
    required String metricName,
    required String time,
  }) {
    final bucket = _bucketForTime(time);
    return 'in:timeseries_metrics device_id:${srqlQuote(uid)} '
        'metric_type:${srqlQuote(metricType)} '
        'metric_name:${srqlQuote(metricName)} '
        'time:$time bucket:$bucket agg:avg sort:timestamp:desc';
  }

  static String deviceInterfaces(String uid, {int limit = 200}) =>
      'in:interfaces device_id:${srqlQuote(uid)} latest:true '
      'sort:if_index:asc limit:$limit';

  static String deviceCameras(String uid) =>
      'in:camera_sources device_uid:${srqlQuote(uid)} sort:display_name:asc';

  static String deviceNames(Iterable<String> uids, {int limit = 200}) =>
      'in:devices uid:${srqlValueList(uids)} include_deleted:true '
      'include_inactive:true include_retired:true limit:$limit';

  // ---- Traffic / flows ----

  static String trafficTotal({
    required DateTime start,
    required DateTime end,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'stats:"sum(bytes_total) as total_bytes, count_distinct(sampler_address) as exporters"';

  static String trafficByReceiver({
    required DateTime start,
    required DateTime end,
    int limit = 500,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'stats:"sum(bytes_total) as total_bytes, max(dst_as_number) as asn by dst_endpoint_ip,dst_country_iso2" '
      'sort:total_bytes:desc limit:$limit';

  static String trafficBySender({
    required DateTime start,
    required DateTime end,
    int limit = 500,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'stats:"sum(bytes_total) as total_bytes, max(src_as_number) as asn by src_endpoint_ip,src_country_iso2" '
      'sort:total_bytes:desc limit:$limit';

  static String trafficByConversation({
    required DateTime start,
    required DateTime end,
    int limit = 500,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'stats:"sum(bytes_total) as total_bytes by src_endpoint_ip,dst_endpoint_ip" '
      'sort:total_bytes:desc limit:$limit';

  static String trafficByApplication({
    required DateTime start,
    required DateTime end,
    int limit = 500,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'stats:"sum(bytes_total) as total_bytes by app" '
      'sort:total_bytes:desc limit:$limit';

  static String trafficByPort({
    required DateTime start,
    required DateTime end,
    int limit = 500,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'stats:"sum(bytes_total) as total_bytes by protocol_name,dst_endpoint_port" '
      'sort:total_bytes:desc limit:$limit';

  static String trafficByCountry({
    required DateTime start,
    required DateTime end,
    int limit = 500,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'stats:"sum(bytes_total) as total_bytes by dst_country_iso2" '
      'sort:total_bytes:desc limit:$limit';

  static String trafficByExporter({
    required DateTime start,
    required DateTime end,
    int limit = 500,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'stats:"sum(bytes_total) as total_bytes by sampler_address,exporter_name" '
      'sort:total_bytes:desc limit:$limit';

  static String trafficByTransport({
    required DateTime start,
    required DateTime end,
    int limit = 500,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'stats:"sum(bytes_total) as total_bytes by protocol_name" '
      'sort:total_bytes:desc limit:$limit';

  static String trafficByDirection({
    required DateTime start,
    required DateTime end,
    int limit = 500,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'stats:"sum(bytes_total) as total_bytes by direction" '
      'sort:total_bytes:desc limit:$limit';

  static String trafficOverTime({
    required DateTime start,
    required DateTime end,
    String bucket = '1m',
    int limit = 500,
  }) =>
      'in:flows ${srqlTimeRange(start, end)} '
      'bucket:$bucket agg:sum value_field:bytes_total limit:$limit';

  static String trafficFlows({
    required DateTime start,
    required DateTime end,
    String? filterClause,
    int limit = 100,
  }) => [
    'in:flows',
    srqlTimeRange(start, end),
    if (filterClause != null && filterClause.isNotEmpty) filterClause,
    'sort:time:desc',
    'limit:$limit',
  ].join(' ');

  // ---- The 7 large-installation page queries ----

  /// 1. Large-installation Devices summary grouped by site & availability.
  static String largeInstallDevicesSummary({int limit = 500}) =>
      devicesBySite(limit: limit);

  /// 2. Large-installation Alerts summary grouped by severity & status.
  static String largeInstallAlertsSummary({int limit = 20}) =>
      alertsBySeverity(limit: limit);

  /// 3. Large-installation Anomalies open episodes.
  static String largeInstallAnomaliesOpen({
    String time = 'last_7d',
    int limit = 100,
  }) =>
      'in:anomaly_episodes status:open time:$time sort:last_seen_at:desc '
      'limit:$limit';

  /// Evidence samples (`sample_value`, `drift_target`) for one anomaly
  /// episode inside the chart window.
  static String anomalyEvidence(
    String episodeUid, {
    required DateTime start,
    required DateTime end,
    int limit = 200,
  }) =>
      'in:anomaly_transitions episode_uid:${srqlQuote(episodeUid)} '
      '${srqlTimeRange(start, end)} sort:observed_at:asc limit:$limit';

  /// 4. Large-installation BGP peer sessions (current state + confidence).
  static String largeInstallBgpPeers({int limit = 500}) =>
      'in:bmp_peer_sessions sort:last_transition_at:desc limit:$limit';

  /// 4b. BGP flap counts per peer from `peer_down` events.
  static String largeInstallBgpFlaps({
    String time = 'last_24h',
    int limit = 500,
  }) =>
      'in:bmp_events event_type:peer_down time:$time '
      'stats:"count() as flaps by router_ip,peer_ip" limit:$limit';

  /// 4c. Raw BGP peer events for servers without `bmp_peer_sessions`.
  static String largeInstallBgpEventsFallback({
    String time = 'last_7d',
    int limit = 500,
  }) =>
      'in:bmp_events event_type:(peer_up,peer_down) time:$time '
      'sort:time:desc limit:$limit';

  /// 5. Large-installation Events recent list.
  static String largeInstallEvents({
    String time = 'last_24h',
    int limit = 100,
  }) => 'in:events time:$time sort:time:desc limit:$limit';

  /// 5b. Large-installation Events grouped counts.
  static String largeInstallEventsGrouped({
    String time = 'last_24h',
    int limit = 500,
  }) =>
      'in:events time:$time '
      'stats:"count() as events by severity_id,log_name,device" '
      'limit:$limit';

  /// 6. Large-installation Ports that matter (admin up, oper down).
  static String largeInstallPortsDown({int limit = 100}) =>
      'in:interfaces latest:true if_admin_status:1 if_oper_status:2 '
      'sort:if_name:asc limit:$limit';

  /// 7. Large-installation Active confirmed vulnerability assessments.
  static String largeInstallWeaknesses({int limit = 100}) =>
      '$_activeWeaknesses sort:last_seen_at:desc limit:$limit';

  static const String _activeWeaknesses =
      'in:endpoint_vulnerability_assessments status:active '
      'assessment:confirmed disposition:affected';

  static const String _weaknessTotalsStats =
      'stats:"count() as rows, count(distinct cve_id) as cves, '
      'count(distinct device_uid) as devices"';

  /// 7a. Distinct CVE / device totals for active weaknesses.
  static String largeInstallWeaknessTotals() =>
      '$_activeWeaknesses $_weaknessTotalsStats';

  /// 7b. Distinct CVE / device totals for known-exploited weaknesses.
  static String largeInstallWeaknessKevTotals() =>
      '$_activeWeaknesses kev:true $_weaknessTotalsStats';

  /// 7c. Active weaknesses grouped by CVE with distinct device counts.
  static String largeInstallWeaknessesByCve({int limit = 500}) =>
      '$_activeWeaknesses '
      'stats:"count(distinct device_uid) as devices, count() as rows '
      'by cve_id,severity,kev,exploit_available" '
      'sort:devices:desc limit:$limit';

  /// 7d. Active weaknesses grouped by package and fixed version.
  static String largeInstallWeaknessesByPackageFix({int limit = 500}) =>
      '$_activeWeaknesses '
      'stats:"count(distinct device_uid) as devices, '
      'count(distinct cve_id) as cves, count() as rows '
      'by package_name,fixed_version" '
      'sort:devices:desc limit:$limit';

  /// Requests: per-service grouped trace stats above [minCount] samples.
  static String largeInstallRequestServices({
    String time = 'last_1h',
    int minCount = 1000,
    int limit = 200,
  }) =>
      'in:otel_trace_summaries time:$time min_count:$minCount '
      'stats:"$_requestStats by root_service_name" '
      'sort:total:desc limit:$limit';

  /// Requests: per-operation grouped trace stats (no sample threshold).
  static String largeInstallRequestOperations({
    String time = 'last_1h',
    int limit = 500,
  }) =>
      'in:otel_trace_summaries time:$time '
      'stats:"$_requestStats by root_service_name,root_span_name" '
      'sort:total:desc limit:$limit';

  static const String _requestStats =
      'count() as total, sum(if(status_code=2,1,0)) as errors, '
      'p95(duration_ms) as p95_ms, p99(duration_ms) as p99_ms';

  // ---- Additional explore queries ----

  static String camerasByState({int limit = 20}) =>
      'in:camera_sources stats:"count() as cameras by availability_status" '
      'limit:$limit';

  static String camerasByVendor({int limit = 500}) =>
      'in:camera_sources stats:"count() as cameras by vendor" '
      'sort:cameras:desc limit:$limit';

  static String tracesSearch(String search, {String time = 'last_24h'}) {
    final trimmed = search.trim();
    if (_hexTraceId.hasMatch(trimmed)) {
      return 'in:otel_trace_summaries trace_id:${srqlQuote(trimmed)} '
          'time:$time sort:timestamp:desc';
    }
    return 'in:otel_trace_summaries service_name:${srqlQuote(trimmed)} '
        'time:$time sort:timestamp:desc';
  }

  static String requestsTotals({String time = 'last_1h'}) =>
      'in:otel_trace_summaries time:$time '
      'stats:"count() as requests, sum(if(status_code = 2,1,0)) as failed" '
      'limit:1';

  static String traceSpans(
    String traceId, {
    DateTime? start,
    DateTime? end,
    String fallbackTime = 'last_7d',
  }) {
    final timeClause = (start != null && end != null)
        ? srqlTimeRange(start, end)
        : 'time:$fallbackTime';
    return 'in:otel_traces trace_id:${srqlQuote(traceId)} $timeClause '
        'sort:start_time_unix_nano:asc';
  }

  static String servicesTotals({String time = 'last_24h'}) =>
      'in:service_availability time:$time rollup_stats:availability';

  static String logsByLevel({String time = 'last_1h', int limit = 100}) =>
      'in:logs time:$time stats:"count() as lines by severity_text" '
      'limit:$limit';

  static String _bucketForTime(String time) => switch (time) {
    'last_1h' => '1m',
    'last_6h' => '5m',
    'last_24h' => '15m',
    'last_7d' => '1h',
    'last_30d' => '6h',
    _ => '15m',
  };
}
