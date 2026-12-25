import '../../core/models/json_helpers.dart';
import '../../core/models/scale_models.dart';
import '../../core/queries/query_builder.dart';

export 'anomaly_series_key.dart';

/// A single timestamped evidence sample for an anomaly chart.
class AnomalyEvidencePoint {
  const AnomalyEvidencePoint({required this.timestamp, required this.value});

  final DateTime timestamp;
  final double value;
}

/// Enriched view model for an anomaly episode with evidence series centered on
/// [anomalyAt].
class ScaleAnomalyItem {
  const ScaleAnomalyItem({
    required this.episode,
    this.metricClass,
    this.deviceName,
    this.currentValue,
    this.usualValue,
    this.unit = '',
    this.anomalyAt,
    this.series = const <AnomalyEvidencePoint>[],
    this.windowHalfSpan = const Duration(minutes: 30),
  });

  final AnomalyEpisode episode;
  final String? metricClass;
  final String? deviceName;
  final double? currentValue;
  final double? usualValue;
  final String unit;
  final DateTime? anomalyAt;
  final List<AnomalyEvidencePoint> series;
  final Duration windowHalfSpan;

  String get displayDevice => formatDisplayDeviceLabel(
    displayName: deviceName,
    deviceUid: episode.deviceUid,
  );

  /// Compact `sr·xxxxxxxx` identifier when a human [deviceName] is also known
  /// and differs from the short ID.
  String? get secondaryDeviceId {
    final uid = episode.deviceUid?.trim();
    if (uid == null || uid.isEmpty) return null;
    final resolved = deviceName?.trim();
    if (resolved == null || resolved.isEmpty || isRawSrDeviceId(resolved)) {
      return null;
    }
    final shortId = formatShortDeviceId(uid);
    if (shortId == resolved || shortId.isEmpty) return null;
    return shortId;
  }

  String get displayMetricClass {
    for (final candidate in <String?>[
      metricClass,
      episode.metricClass,
      episode.metricName,
    ]) {
      final trimmed = candidate?.trim();
      if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    }
    return 'Other metric';
  }

  String get displayTitle => formatAnomalyMetricLabel(
    episode.metricName,
    ifIndex: episode.ifIndex,
    fallback: displayMetricClass,
  );

  String get displaySeverity {
    final raw = episode.severity?.trim().toLowerCase() ?? '';
    return raw.isEmpty ? 'unknown' : raw;
  }

  int get severityRank => switch (displaySeverity) {
    'emergency' => 4,
    'critical' => 3,
    'high' => 3,
    'warning' || 'medium' => 2,
    'low' || 'info' => 1,
    _ => 0,
  };

  DateTime? get effectiveAnomalyAt =>
      anomalyAt ?? episode.openedAt ?? episode.lastSeenAt;

  ScaleAnomalyItem withTransitions(List<AnomalyTransition> transitions) {
    final samples =
        transitions
            .where((t) => t.observedAt != null && t.sampleValue != null)
            .toList()
          ..sort((a, b) => a.observedAt!.compareTo(b.observedAt!));
    double? latestTarget;
    for (final t in samples.reversed) {
      if (t.driftTarget != null) {
        latestTarget = t.driftTarget;
        break;
      }
    }
    return ScaleAnomalyItem(
      episode: episode,
      metricClass: metricClass,
      deviceName: deviceName,
      currentValue: samples.isEmpty ? currentValue : samples.last.sampleValue,
      usualValue: latestTarget ?? usualValue,
      unit: unit,
      anomalyAt: anomalyAt,
      series: samples
          .map(
            (t) => AnomalyEvidencePoint(
              timestamp: t.observedAt!,
              value: t.sampleValue!,
            ),
          )
          .toList(),
      windowHalfSpan: windowHalfSpan,
    );
  }

  ScaleAnomalyItem copyWith({
    String? deviceName,
    double? currentValue,
    double? usualValue,
    String? unit,
    List<AnomalyEvidencePoint>? series,
    Duration? windowHalfSpan,
  }) {
    return ScaleAnomalyItem(
      episode: episode,
      metricClass: metricClass,
      deviceName: deviceName ?? this.deviceName,
      currentValue: currentValue ?? this.currentValue,
      usualValue: usualValue ?? this.usualValue,
      unit: unit ?? this.unit,
      anomalyAt: anomalyAt,
      series: series ?? this.series,
      windowHalfSpan: windowHalfSpan ?? this.windowHalfSpan,
    );
  }
}

final _interfaceCounterPattern = RegExp(
  r'^if(?:HC)?(?:In|Out)(?:Octets|(?:Ucast|NUcast|Multicast|Broadcast)?Pkts|Errors|Discards|UnknownProtos)$',
  caseSensitive: false,
);

const _sysmonNetworkMetrics = <String>{
  'network.bytes_sent',
  'network.bytes_recv',
  'network.packets_sent',
  'network.packets_recv',
};

/// Returns `true` for SNMP interface counter names such as `ifOutOctets` or
/// `ifHCInOctets`.
bool isInterfaceCounterMetric(String? metricName) {
  final trimmed = metricName?.trim() ?? '';
  return trimmed.isNotEmpty && _interfaceCounterPattern.hasMatch(trimmed);
}

/// Returns `true` for cumulative `sysmon.network` counters.
bool isSysmonNetworkMetric(String? metricName) {
  final trimmed = metricName?.trim().toLowerCase() ?? '';
  return _sysmonNetworkMetrics.contains(trimmed);
}

/// Returns a human-friendly title for an anomaly metric, matching the web UI's
/// `AnomalyMetricQueries.metric_label/1`.
String formatAnomalyMetricLabel(
  String? metricName, {
  int? ifIndex,
  String fallback = 'Other metric',
}) {
  final trimmed = metricName?.trim() ?? '';
  if (trimmed.isEmpty) return fallback;

  final baseLabel = switch (trimmed.toLowerCase()) {
    'ifoutoctets' ||
    'ifhcoutoctets' ||
    'network.bytes_sent' => 'Outbound traffic',
    'ifinoctets' || 'ifhcinoctets' || 'network.bytes_recv' => 'Inbound traffic',
    'ifoutucastpkts' ||
    'ifhcoutucastpkts' ||
    'network.packets_sent' => 'Outbound packets',
    'ifinucastpkts' ||
    'ifhcinucastpkts' ||
    'network.packets_recv' => 'Inbound packets',
    'cpu.usage_percent' => 'CPU usage',
    'cpu.frequency_hz' => 'CPU frequency',
    'memory.used_percent' => 'Memory usage',
    'disk.used_percent' => 'Disk usage',
    'temperature' => 'Temperature',
    'humidity' => 'Humidity',
    'voltage' => 'Voltage',
    'fan_speed' => 'Fan speed',
    'power' => 'Power',
    _ => trimmed,
  };

  if (ifIndex != null && ifIndex > 0) {
    return '$baseLabel · Interface $ifIndex';
  }
  return baseLabel;
}

final _validTagKeyPattern = RegExp(r'^[a-zA-Z0-9_-]+$');
const _snmpIgnoredTags = <String>{'host', 'target', 'interface_uid'};

String _buildTagFilters(
  Map<String, String> tags, {
  required bool isSnmp,
  required bool isRate,
}) {
  if (tags.isEmpty || (isSnmp && isRate)) return '';
  final parts = <String>[];
  final sortedKeys = tags.keys.toList()..sort();
  for (final key in sortedKeys) {
    if (isSnmp && _snmpIgnoredTags.contains(key)) continue;
    if (!_validTagKeyPattern.hasMatch(key)) continue;
    final val = tags[key]?.trim() ?? '';
    if (val.isEmpty) continue;
    parts.add('tags.$key:${srqlQuote(val)}');
  }
  return parts.join(' ');
}

/// Builds prioritized SRQL candidate queries for an anomaly's underlying
/// metric time-series over `[start, end]`.
///
/// For SNMP interface counters with a known [ifIndex], always scopes to
/// `if_index:<N>` and prefers `in:snmp_metrics` with `agg:rate` so interfaces
/// are never mixed and cumulative counters become per-second rates.
List<String> buildAnomalyMetricQueries({
  required String deviceUid,
  required String metricClass,
  String? metricName,
  int? ifIndex,
  Map<String, String> tags = const <String, String>{},
  required DateTime start,
  required DateTime end,
}) {
  final uid = deviceUid.trim();
  if (uid.isEmpty) return const <String>[];

  final range = srqlTimeRange(start, end);
  final quotedUid = srqlQuote(uid);
  final normalizedClass = metricClass.trim().toLowerCase();
  final trimmedMetric = metricName?.trim() ?? '';
  final validIfIndex = (ifIndex != null && ifIndex > 0) ? ifIndex : null;
  final queries = <String>[];
  final seen = <String>{};

  void addQuery(String query) {
    if (seen.add(query)) queries.add(query);
  }

  if (trimmedMetric.isNotEmpty &&
      isInterfaceCounterMetric(trimmedMetric) &&
      validIfIndex != null) {
    final quotedMetric = srqlQuote(trimmedMetric);
    final ifFilter = 'if_index:$validIfIndex';
    addQuery(
      'in:snmp_metrics device_id:$quotedUid metric_name:$quotedMetric '
      '$ifFilter $range bucket:1m agg:rate series:metric_name limit:500',
    );
    addQuery(
      'in:timeseries_metrics device_id:$quotedUid metric_name:$quotedMetric '
      '$ifFilter $range bucket:1m agg:rate series:metric_name limit:500',
    );
    addQuery(
      'in:snmp_metrics device_id:$quotedUid metric_name:$quotedMetric '
      '$ifFilter $range sort:timestamp:asc limit:500',
    );
    addQuery(
      'in:timeseries_metrics device_id:$quotedUid metric_name:$quotedMetric '
      '$ifFilter $range sort:timestamp:asc limit:500',
    );
    return queries;
  }

  if (trimmedMetric.isNotEmpty && isSysmonNetworkMetric(trimmedMetric)) {
    final quotedMetric = srqlQuote(trimmedMetric);
    addQuery(
      'in:timeseries_metrics device_id:$quotedUid metric_type:"sysmon.network" '
      'metric_name:$quotedMetric $range '
      'bucket:1m agg:rate series:metric_name limit:500',
    );
    addQuery(
      'in:timeseries_metrics device_id:$quotedUid metric_type:"sysmon.network" '
      'metric_name:$quotedMetric $range sort:timestamp:asc limit:500',
    );
    addQuery(
      'in:timeseries_metrics device_id:$quotedUid metric_name:$quotedMetric '
      '$range sort:timestamp:asc limit:500',
    );
    return queries;
  }

  final isSnmp =
      validIfIndex != null ||
      normalizedClass.contains('snmp') ||
      normalizedClass.contains('interface');
  final tagFilter = _buildTagFilters(tags, isSnmp: isSnmp, isRate: false);
  final tagSegment = tagFilter.isNotEmpty ? '$tagFilter ' : '';

  final sysmonSpec = switch (normalizedClass) {
    'cpu' ||
    'sysmon.cpu' ||
    'sysmon/cpu' => ('sysmon.cpu', 'cpu.usage_percent'),
    'memory' ||
    'sysmon.memory' ||
    'sysmon/memory' => ('sysmon.memory', 'memory.used_percent'),
    'disk' ||
    'sysmon.disk' ||
    'sysmon/disk' => ('sysmon.disk', 'disk.used_percent'),
    _ => switch (trimmedMetric.toLowerCase()) {
      'cpu.usage_percent' => ('sysmon.cpu', 'cpu.usage_percent'),
      'memory.used_percent' => ('sysmon.memory', 'memory.used_percent'),
      'disk.used_percent' => ('sysmon.disk', 'disk.used_percent'),
      _ => null,
    },
  };

  if (sysmonSpec != null) {
    final (metricType, sysmonMetricName) = sysmonSpec;
    final hasCoreId =
        tags['core_id'] != null && tags['core_id']!.trim().isNotEmpty;
    final base =
        'in:timeseries_metrics metric_type:${srqlQuote(metricType)} '
        'metric_name:${srqlQuote(sysmonMetricName)} '
        'device_id:$quotedUid $tagSegment$range';
    if (sysmonMetricName == 'cpu.usage_percent' && !hasCoreId) {
      addQuery('$base bucket:30s agg:avg series:metric_name limit:500');
    }
    addQuery('$base bucket:5m agg:avg series:uid sort:timestamp:asc limit:500');
    addQuery('$base sort:timestamp:asc limit:500');
    // For disk.used_percent, never drop mount_point filter to avoid mixing disks.
    if (tagFilter.isNotEmpty &&
        sysmonMetricName != 'disk.used_percent' &&
        !hasCoreId) {
      final untaggedBase =
          'in:timeseries_metrics metric_type:${srqlQuote(metricType)} '
          'metric_name:${srqlQuote(sysmonMetricName)} '
          'device_id:$quotedUid $range';
      addQuery(
        '$untaggedBase bucket:5m agg:avg series:uid sort:timestamp:asc limit:500',
      );
      addQuery('$untaggedBase sort:timestamp:asc limit:500');
    }
  }

  final ifSegment = validIfIndex != null ? 'if_index:$validIfIndex ' : '';
  if (trimmedMetric.isNotEmpty &&
      (sysmonSpec == null || trimmedMetric != sysmonSpec.$2)) {
    final quotedMetric = srqlQuote(trimmedMetric);
    addQuery(
      'in:timeseries_metrics device_id:$quotedUid metric_name:$quotedMetric '
      '$ifSegment$tagSegment$range sort:timestamp:asc limit:500',
    );
    addQuery(
      'in:timeseries_metrics device_uid:$quotedUid metric_name:$quotedMetric '
      '$ifSegment$tagSegment$range sort:timestamp:asc limit:500',
    );
    if (tagFilter.isNotEmpty) {
      addQuery(
        'in:timeseries_metrics device_id:$quotedUid metric_name:$quotedMetric '
        '$ifSegment$range sort:timestamp:asc limit:500',
      );
    }
  }

  if (validIfIndex != null) {
    addQuery(
      'in:snmp_metrics device_id:$quotedUid $ifSegment$range '
      'sort:timestamp:asc limit:500',
    );
  } else if (sysmonSpec == null) {
    addQuery(
      'in:timeseries_metrics device_id:$quotedUid $tagSegment$range '
      'sort:timestamp:asc limit:500',
    );
  }
  return queries;
}

bool _isMonotonicOctetOrPacketMetric(String? metricName) {
  final lower = metricName?.trim().toLowerCase() ?? '';
  if (lower.isEmpty) return false;
  return lower.endsWith('octets') ||
      lower.endsWith('pkts') ||
      isSysmonNetworkMetric(lower);
}

bool _looksLikeRawCumulativeCounter(List<AnomalyEvidencePoint> points) {
  if (points.length < 2) return false;
  final firstVal = points.first.value;
  if (firstVal < 1e7) return false;
  var maxDelta = 0.0;
  for (var i = 1; i < points.length; i++) {
    final delta = points[i].value - points[i - 1].value;
    if (delta < 0) return false;
    if (delta > maxDelta) maxDelta = delta;
  }
  return maxDelta < firstVal * 0.25;
}

List<AnomalyEvidencePoint> _deriveCounterRates(
  List<AnomalyEvidencePoint> points,
) {
  final rates = <AnomalyEvidencePoint>[];
  for (var i = 1; i < points.length; i++) {
    final prev = points[i - 1];
    final curr = points[i];
    final dtSeconds =
        curr.timestamp.difference(prev.timestamp).inMilliseconds / 1000.0;
    if (curr.value < prev.value || dtSeconds <= 0) continue;
    rates.add(
      AnomalyEvidencePoint(
        timestamp: curr.timestamp,
        value: (curr.value - prev.value) / dtSeconds,
      ),
    );
  }
  return rates;
}

/// Parses metric time-series rows flexibly into ascending evidence points.
///
/// When [allowCounterRateFallback] is `true` and [metricName] is an octet or
/// packet counter whose rows are huge monotonically-increasing values, derives
/// per-second rates safely between consecutive samples.
List<AnomalyEvidencePoint> parseAnomalyMetricSeries(
  List<Map<String, Object?>> rows, {
  String? metricName,
  bool allowCounterRateFallback = true,
}) {
  final byTimestamp = <DateTime, double>{};
  for (final row in rows) {
    final timestamp =
        (asDateTime(row['timestamp']) ??
                asDateTime(row['bucket']) ??
                asDateTime(row['observed_at']))
            ?.toUtc();
    final value =
        asDouble(row['value']) ??
        asDouble(row['avg_value']) ??
        asDouble(row['sample_value']) ??
        asDouble(row['metric_value']);
    if (timestamp == null || value == null || !value.isFinite) continue;
    byTimestamp[timestamp] = value;
  }
  final timestamps = byTimestamp.keys.toList()..sort();
  final points = <AnomalyEvidencePoint>[
    for (final ts in timestamps)
      AnomalyEvidencePoint(timestamp: ts, value: byTimestamp[ts]!),
  ];
  if (allowCounterRateFallback &&
      _isMonotonicOctetOrPacketMetric(metricName) &&
      _looksLikeRawCumulativeCounter(points)) {
    final derived = _deriveCounterRates(points);
    if (derived.isNotEmpty) return derived;
  }
  return points;
}

/// Infers a concise display unit from metric metadata when none is provided.
String inferAnomalyUnit({
  String? metricName,
  String? metricClass,
  String existingUnit = '',
}) {
  if (existingUnit.trim().isNotEmpty) return existingUnit.trim();
  final nameLower = (metricName ?? '').trim().toLowerCase();
  if (nameLower.endsWith('octets') || nameLower.startsWith('network.bytes_')) {
    return 'B/s';
  }
  if (nameLower.endsWith('pkts') || nameLower.startsWith('network.packets_')) {
    return 'pkt/s';
  }
  final combined = '${metricName ?? ''} ${metricClass ?? ''}'.toLowerCase();
  if (combined.contains('percent') ||
      combined.contains('pct') ||
      combined.contains('cpu') ||
      combined.contains('memory') ||
      combined.contains('disk') ||
      combined.contains('usage')) {
    return '%';
  }
  if (combined.contains('latency') ||
      combined.contains('rtt') ||
      combined.contains('duration') ||
      combined.contains('_ms')) {
    return 'ms';
  }
  if (combined.contains('bps') || combined.contains('throughput')) {
    return 'bps';
  }
  if (combined.contains('bytes')) {
    return 'B';
  }
  return '';
}

String _formatScaled(double value) {
  final abs = value.abs();
  if (abs >= 100) return value.toStringAsFixed(0);
  if (abs >= 10) return value.toStringAsFixed(1);
  final fixed = value.toStringAsFixed(1);
  return fixed.endsWith('.0') ? fixed.substring(0, fixed.length - 2) : fixed;
}

/// Formats an anomaly metric value with SI scaling for rates and large counts.
String formatAnomalyValue(double v, {String unit = ''}) {
  if (!v.isFinite) return '—';
  final abs = v.abs();
  final u = unit.trim();
  if (u == 'B/s' || u == 'B') {
    final suffix = u == 'B/s' ? '/s' : '';
    if (abs >= 1e9) return '${_formatScaled(v / 1e9)} GB$suffix';
    if (abs >= 1e6) return '${_formatScaled(v / 1e6)} MB$suffix';
    if (abs >= 1e3) return '${_formatScaled(v / 1e3)} KB$suffix';
    return '${v.toStringAsFixed(0)} B$suffix';
  }
  if (u == 'bps') {
    if (abs >= 1e9) return '${_formatScaled(v / 1e9)} Gbps';
    if (abs >= 1e6) return '${_formatScaled(v / 1e6)} Mbps';
    if (abs >= 1e3) return '${_formatScaled(v / 1e3)} Kbps';
    return '${v.toStringAsFixed(0)} bps';
  }
  if (u == 'pkt/s') {
    if (abs >= 1e6) return '${_formatScaled(v / 1e6)}M pkt/s';
    if (abs >= 1e3) return '${_formatScaled(v / 1e3)}k pkt/s';
    return '${v.toStringAsFixed(0)} pkt/s';
  }
  if (u == '%') {
    final numText = abs >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
    return '$numText%';
  }
  if (u == 'ms') {
    final numText = abs >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
    return '$numText ms';
  }
  final scaled = abs >= 1e9
      ? '${_formatScaled(v / 1e9)}B'
      : abs >= 1e6
      ? '${_formatScaled(v / 1e6)}M'
      : abs >= 1e3
      ? '${_formatScaled(v / 1e3)}k'
      : (abs >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1));
  return u.isEmpty ? scaled : '$scaled $u';
}

double? _medianValue(List<double> values) {
  if (values.isEmpty) return null;
  final sorted = List<double>.of(values)..sort();
  final mid = sorted.length ~/ 2;
  if (sorted.length.isOdd) return sorted[mid];
  return (sorted[mid - 1] + sorted[mid]) / 2.0;
}

double? _pointClosestTo(List<AnomalyEvidencePoint> points, DateTime center) {
  if (points.isEmpty) return null;
  final centerMs = center.toUtc().millisecondsSinceEpoch;
  AnomalyEvidencePoint best = points.first;
  var bestDiff = (best.timestamp.toUtc().millisecondsSinceEpoch - centerMs)
      .abs();
  for (var i = 1; i < points.length; i++) {
    final point = points[i];
    final diff = (point.timestamp.toUtc().millisecondsSinceEpoch - centerMs)
        .abs();
    if (diff <= bestDiff) {
      best = point;
      bestDiff = diff;
    }
  }
  return best.value;
}

/// Loads anomaly transition context (best-effort) plus full metric
/// time-series evidence centered on [ScaleAnomalyItem.effectiveAnomalyAt].
///
/// Widens once from the initial window (default ±30m) to ±3h if fewer than 3
/// metric samples are returned.
Future<ScaleAnomalyItem> loadAnomalyEvidenceWithRunner(
  ScaleAnomalyItem item, {
  required Future<List<Map<String, Object?>>> Function(String query) runQuery,
  Map<String, String> tags = const <String, String>{},
}) async {
  final center = item.effectiveAnomalyAt?.toUtc();
  if (center == null) return item;

  final unit = inferAnomalyUnit(
    metricName: item.episode.metricName,
    metricClass: item.displayMetricClass,
    existingUnit: item.unit,
  );

  // 1. Best-effort transition query for driftTarget ("Usual") and fallback.
  var transitions = const <AnomalyTransition>[];
  double? driftTarget;
  if (item.episode.episodeUid.trim().isNotEmpty) {
    try {
      final rows = await runQuery(
        SrqlQueryBuilder.anomalyEvidence(
          item.episode.episodeUid,
          start: center.subtract(item.windowHalfSpan),
          end: center.add(item.windowHalfSpan),
        ),
      );
      transitions = rows.map(AnomalyTransition.fromJson).toList()
        ..sort((a, b) {
          final ta = a.observedAt;
          final tb = b.observedAt;
          if (ta == null && tb == null) return 0;
          if (ta == null) return -1;
          if (tb == null) return 1;
          return ta.compareTo(tb);
        });
      for (final t in transitions.reversed) {
        if (t.driftTarget != null && t.driftTarget!.isFinite) {
          driftTarget = t.driftTarget;
          break;
        }
      }
    } catch (_) {
      // Transition query failure must not block the metric chart.
    }
  }

  // 2. Query underlying metric time-series with prioritized fallbacks.
  Future<List<AnomalyEvidencePoint>> queryWindow(Duration halfSpan) async {
    final uid = item.episode.deviceUid?.trim() ?? '';
    if (uid.isEmpty) return const <AnomalyEvidencePoint>[];
    final queries = buildAnomalyMetricQueries(
      deviceUid: uid,
      metricClass: item.displayMetricClass,
      metricName: item.episode.metricName,
      ifIndex: item.episode.ifIndex,
      tags: tags,
      start: center.subtract(halfSpan),
      end: center.add(halfSpan),
    );
    for (final query in queries) {
      try {
        final rows = await runQuery(query);
        final usedRateQuery = query.contains('agg:rate');
        final points = parseAnomalyMetricSeries(
          rows,
          metricName: item.episode.metricName,
          allowCounterRateFallback: !usedRateQuery,
        );
        if (points.isNotEmpty) return points;
      } catch (_) {
        // Try next candidate query on empty or unsupported filter/400.
      }
    }
    return const <AnomalyEvidencePoint>[];
  }

  var effectiveHalfSpan = item.windowHalfSpan;
  var series = await queryWindow(effectiveHalfSpan);
  const widenedSpan = Duration(hours: 3);
  if (series.length < 3 && effectiveHalfSpan < widenedSpan) {
    final widenedSeries = await queryWindow(widenedSpan);
    if (widenedSeries.length > series.length || widenedSeries.length >= 3) {
      series = widenedSeries;
      effectiveHalfSpan = widenedSpan;
    }
  }

  if (series.isEmpty) {
    if (transitions.isNotEmpty) {
      return item.withTransitions(transitions).copyWith(unit: unit);
    }
    return item.copyWith(unit: unit);
  }

  final preSamples = <double>[
    for (final point in series)
      if (point.timestamp.toUtc().isBefore(center)) point.value,
  ];
  final usualValue = driftTarget ?? _medianValue(preSamples) ?? item.usualValue;
  final currentValue = _pointClosestTo(series, center) ?? series.last.value;

  return item.copyWith(
    series: series,
    windowHalfSpan: effectiveHalfSpan,
    unit: unit,
    currentValue: currentValue,
    usualValue: usualValue,
  );
}
