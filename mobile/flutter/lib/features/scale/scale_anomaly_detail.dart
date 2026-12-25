import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/json_helpers.dart';
import '../../core/models/scale_models.dart';
import '../../core/queries/query_builder.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import 'scale_shared.dart';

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

  String get displayDevice => (deviceName?.trim().isNotEmpty == true)
      ? deviceName!.trim()
      : (episode.deviceUid?.trim().isNotEmpty == true
            ? episode.deviceUid!.trim()
            : 'Unknown device');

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

  String get displayTitle {
    final name = episode.metricName?.trim();
    return name != null && name.isNotEmpty ? name : displayMetricClass;
  }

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
    double? currentValue,
    double? usualValue,
    String? unit,
    List<AnomalyEvidencePoint>? series,
    Duration? windowHalfSpan,
  }) {
    return ScaleAnomalyItem(
      episode: episode,
      metricClass: metricClass,
      deviceName: deviceName,
      currentValue: currentValue ?? this.currentValue,
      usualValue: usualValue ?? this.usualValue,
      unit: unit ?? this.unit,
      anomalyAt: anomalyAt,
      series: series ?? this.series,
      windowHalfSpan: windowHalfSpan ?? this.windowHalfSpan,
    );
  }
}

/// Builds prioritized SRQL candidate queries for an anomaly's underlying
/// metric time-series over `[start, end]`.
List<String> buildAnomalyMetricQueries({
  required String deviceUid,
  required String metricClass,
  String? metricName,
  required DateTime start,
  required DateTime end,
}) {
  final uid = deviceUid.trim();
  if (uid.isEmpty) return const <String>[];

  final range = srqlTimeRange(start, end);
  final quotedUid = srqlQuote(uid);
  final normalizedClass = metricClass.trim().toLowerCase();
  final trimmedMetric = metricName?.trim() ?? '';
  final queries = <String>[];
  final seen = <String>{};

  void addQuery(String query) {
    if (seen.add(query)) queries.add(query);
  }

  final sysmonSpec = switch (normalizedClass) {
    'cpu' => ('sysmon.cpu', 'cpu.usage_percent'),
    'memory' => ('sysmon.memory', 'memory.used_percent'),
    'disk' => ('sysmon.disk', 'disk.used_percent'),
    _ => null,
  };

  if (sysmonSpec != null) {
    final (metricType, sysmonMetricName) = sysmonSpec;
    final base =
        'in:timeseries_metrics metric_type:${srqlQuote(metricType)} '
        'metric_name:${srqlQuote(sysmonMetricName)} '
        'device_id:$quotedUid $range';
    addQuery('$base bucket:5m agg:avg series:uid sort:timestamp:asc limit:500');
    addQuery('$base sort:timestamp:asc limit:500');
  }

  if (trimmedMetric.isNotEmpty &&
      (sysmonSpec == null || trimmedMetric != sysmonSpec.$2)) {
    final quotedMetric = srqlQuote(trimmedMetric);
    addQuery(
      'in:timeseries_metrics device_id:$quotedUid metric_name:$quotedMetric '
      '$range sort:timestamp:asc limit:500',
    );
    addQuery(
      'in:timeseries_metrics device_uid:$quotedUid metric_name:$quotedMetric '
      '$range sort:timestamp:asc limit:500',
    );
  }

  addQuery(
    'in:timeseries_metrics device_id:$quotedUid $range '
    'sort:timestamp:asc limit:500',
  );
  return queries;
}

/// Parses metric time-series rows flexibly into ascending evidence points.
List<AnomalyEvidencePoint> parseAnomalyMetricSeries(
  List<Map<String, Object?>> rows,
) {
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
  return <AnomalyEvidencePoint>[
    for (final ts in timestamps)
      AnomalyEvidencePoint(timestamp: ts, value: byTimestamp[ts]!),
  ];
}

/// Infers a concise display unit from metric metadata when none is provided.
String inferAnomalyUnit({
  String? metricName,
  String? metricClass,
  String existingUnit = '',
}) {
  if (existingUnit.trim().isNotEmpty) return existingUnit.trim();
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
      start: center.subtract(halfSpan),
      end: center.add(halfSpan),
    );
    for (final query in queries) {
      try {
        final rows = await runQuery(query);
        final points = parseAnomalyMetricSeries(rows);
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

/// Loads evidence for [item] and renders [ScaleAnomalyDetailScreen], showing
/// the episode immediately while evidence samples are fetched.
class ScaleAnomalyDetailLoader extends StatefulWidget {
  const ScaleAnomalyDetailLoader({
    super.key,
    required this.item,
    required this.loadEvidence,
    this.now,
  });

  final ScaleAnomalyItem item;
  final Future<ScaleAnomalyItem> Function(ScaleAnomalyItem item) loadEvidence;
  final DateTime? now;

  @override
  State<ScaleAnomalyDetailLoader> createState() =>
      _ScaleAnomalyDetailLoaderState();
}

class _ScaleAnomalyDetailLoaderState extends State<ScaleAnomalyDetailLoader> {
  late final Future<ScaleAnomalyItem> _future = widget.loadEvidence(
    widget.item,
  );

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<ScaleAnomalyItem>(
      future: _future,
      builder: (context, snapshot) => ScaleAnomalyDetailScreen(
        item: snapshot.data ?? widget.item,
        now: widget.now,
        evidenceLoading: snapshot.connectionState != ConnectionState.done,
        evidenceFailed: snapshot.hasError,
      ),
    );
  }
}

String formatAnomalyValue(double v) =>
    v.abs() >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1);

/// Anomaly detail page placing the anomaly timestamp in the exact center of
/// the evidence chart and comparing "Now" vs "Usual" on a shared scale.
class ScaleAnomalyDetailScreen extends StatelessWidget {
  const ScaleAnomalyDetailScreen({
    super.key,
    required this.item,
    this.now,
    this.evidenceLoading = false,
    this.evidenceFailed = false,
  });

  final ScaleAnomalyItem item;
  final DateTime? now;
  final bool evidenceLoading;
  final bool evidenceFailed;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final centerTime =
        item.effectiveAnomalyAt ?? (now ?? DateTime.now()).toUtc();
    final title = item.displayTitle;

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          ScaleTopBar(title: item.displayDevice),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
              children: <Widget>[
                ScaleHeadline(
                  headline: title,
                  detail:
                      '${item.displaySeverity} · ${item.displayMetricClass}',
                  unknownsNotes: <String>[
                    if (evidenceFailed)
                      'Could not load evidence samples'
                    else if (evidenceLoading)
                      'Loading evidence samples'
                    else if (item.series.isEmpty)
                      'No time-series evidence samples returned',
                  ],
                ),
                if (item.currentValue != null &&
                    item.usualValue != null) ...<Widget>[
                  const ShiftSectionHeader(title: 'Now vs usual'),
                  ScaleSectionSurface(
                    children: <Widget>[
                      _ComparisonBars(
                        currentValue: item.currentValue!,
                        usualValue: item.usualValue!,
                        unit: item.unit,
                      ),
                    ],
                  ),
                ],
                const ShiftSectionHeader(title: 'Evidence around anomaly'),
                ColoredBox(
                  color: palette.colors.surface,
                  child: Padding(
                    padding: const EdgeInsets.only(
                      top: ShiftSpacing.medium,
                      bottom: ShiftSpacing.small,
                    ),
                    child: ScaleAnomalyCenteredChart(
                      anomalyAt: centerTime,
                      windowHalfSpan: item.windowHalfSpan,
                      series: item.series,
                      usualValue: item.usualValue,
                      unit: item.unit,
                    ),
                  ),
                ),
                const ShiftSectionHeader(title: 'Details'),
                ScaleSectionSurface(
                  children: <Widget>[
                    ScaleSummaryRow(title: 'Device', value: item.displayDevice),
                    const ShiftHairlineDivider(),
                    ScaleSummaryRow(
                      title: 'Metric class',
                      value: item.displayMetricClass,
                    ),
                    const ShiftHairlineDivider(),
                    ScaleSummaryRow(
                      title: 'Detected at',
                      value: formatScaleHourMinute(centerTime.toLocal()),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ComparisonBars extends StatelessWidget {
  const _ComparisonBars({
    required this.currentValue,
    required this.usualValue,
    required this.unit,
  });

  final double currentValue;
  final double usualValue;
  final String unit;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final maxVal = math.max(
      math.max(currentValue.abs(), usualValue.abs()),
      1.0,
    );
    final suffix = unit.isEmpty ? '' : ' $unit';

    return Column(
      children: <Widget>[
        ScaleMetricBarRow(
          label: 'Now',
          value: currentValue.abs(),
          maxValue: maxVal,
          formattedValue: '${formatAnomalyValue(currentValue)}$suffix',
          barColor: palette.status.critical.fill,
        ),
        const ShiftHairlineDivider(),
        ScaleMetricBarRow(
          label: 'Usual',
          value: usualValue.abs(),
          maxValue: maxVal,
          formattedValue: '${formatAnomalyValue(usualValue)}$suffix',
          barColor: palette.status.unknown.fill,
        ),
      ],
    );
  }
}

/// Time-series chart built with `fl_chart` where [anomalyAt] sits strictly in
/// the exact horizontal center (`x = 0.0` in domain `[-1.0, +1.0]`).
class ScaleAnomalyCenteredChart extends StatelessWidget {
  const ScaleAnomalyCenteredChart({
    super.key,
    required this.anomalyAt,
    required this.windowHalfSpan,
    required this.series,
    this.usualValue,
    this.unit = '',
    this.height = 180,
  });

  final DateTime anomalyAt;
  final Duration windowHalfSpan;
  final List<AnomalyEvidencePoint> series;
  final double? usualValue;
  final String unit;
  final double height;

  /// Normalizes [timestamp] into `[-1.0, 1.0]` with [anomalyAt] at `0.0`.
  static double normalizedX({
    required DateTime timestamp,
    required DateTime anomalyAt,
    required Duration windowHalfSpan,
  }) {
    final halfMs = math.max(windowHalfSpan.inMilliseconds, 1);
    final deltaMs = timestamp
        .toUtc()
        .difference(anomalyAt.toUtc())
        .inMilliseconds;
    return deltaMs / halfMs;
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final centerUtc = anomalyAt.toUtc();
    final startUtc = centerUtc.subtract(windowHalfSpan);
    final endUtc = centerUtc.add(windowHalfSpan);

    final spots = <FlSpot>[];
    var minY = double.infinity;
    var maxY = double.negativeInfinity;
    for (final point in series) {
      final x = normalizedX(
        timestamp: point.timestamp,
        anomalyAt: centerUtc,
        windowHalfSpan: windowHalfSpan,
      );
      if (x < -1.0 || x > 1.0) continue;
      spots.add(FlSpot(x, point.value));
      minY = math.min(minY, point.value);
      maxY = math.max(maxY, point.value);
    }
    spots.sort((a, b) => a.x.compareTo(b.x));

    final baseline = (usualValue != null && usualValue!.isFinite)
        ? usualValue
        : null;
    if (baseline != null) {
      minY = math.min(minY, baseline);
      maxY = math.max(maxY, baseline);
    }

    if (spots.isEmpty && baseline == null) {
      minY = 0;
      maxY = 1;
    } else if ((maxY - minY).abs() < 1e-6) {
      minY = math.max(0, minY - 1);
      maxY += 1;
    } else {
      final pad = (maxY - minY) * 0.15;
      minY = math.max(0, minY - pad);
      maxY += pad;
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
          child: SizedBox(
            key: const ValueKey<String>('scale_anomaly_centered_chart'),
            height: height,
            width: double.infinity,
            child: LayoutBuilder(
              builder: (context, constraints) {
                return Stack(
                  clipBehavior: Clip.none,
                  children: <Widget>[
                    LineChart(
                      LineChartData(
                        minX: -1.0,
                        maxX: 1.0,
                        minY: minY,
                        maxY: maxY,
                        gridData: FlGridData(
                          show: true,
                          drawVerticalLine: false,
                          getDrawingHorizontalLine: (_) => FlLine(
                            color: palette.colors.line,
                            strokeWidth: 1,
                          ),
                        ),
                        titlesData: const FlTitlesData(show: false),
                        borderData: FlBorderData(show: false),
                        extraLinesData: ExtraLinesData(
                          horizontalLines: <HorizontalLine>[
                            if (baseline != null)
                              HorizontalLine(
                                y: baseline,
                                color: palette.colors.muted.withValues(
                                  alpha: 0.7,
                                ),
                                strokeWidth: 1.25,
                                dashArray: const <int>[5, 4],
                                label: HorizontalLineLabel(
                                  show: true,
                                  alignment: Alignment.topRight,
                                  padding: const EdgeInsets.only(
                                    right: 4,
                                    bottom: 2,
                                  ),
                                  style: ShiftTypography.caption.toTextStyle(
                                    color: palette.colors.muted,
                                    platform: palette.platform,
                                  ),
                                  labelResolver: (_) => 'Usual',
                                ),
                              ),
                          ],
                          verticalLines: <VerticalLine>[
                            VerticalLine(
                              x: 0.0,
                              color: palette.status.critical.fill,
                              strokeWidth: 2,
                              dashArray: const <int>[4, 4],
                            ),
                          ],
                        ),
                        lineBarsData: <LineChartBarData>[
                          if (spots.isNotEmpty)
                            LineChartBarData(
                              spots: spots,
                              color: palette.chart[0],
                              barWidth: 2.5,
                              isCurved: spots.length > 1,
                              preventCurveOverShooting: true,
                              dotData: FlDotData(
                                show: true,
                                checkToShowDot: (spot, _) =>
                                    spots.length == 1 || spot.x.abs() < 0.08,
                                getDotPainter: (spot, _, _, _) =>
                                    FlDotCirclePainter(
                                      radius: 4.5,
                                      color: spot.x.abs() < 0.08
                                          ? palette.status.critical.fill
                                          : palette.chart[0],
                                      strokeWidth: 1.5,
                                      strokeColor: palette.colors.surface,
                                    ),
                              ),
                              belowBarData: BarAreaData(
                                show: spots.length > 1,
                                color: palette.chart[0].withValues(alpha: 0.12),
                              ),
                            ),
                        ],
                      ),
                    ),
                    // Explicit center marker key anchored strictly at width/2.
                    Positioned(
                      left: (constraints.maxWidth / 2) - 1,
                      top: 0,
                      bottom: 0,
                      child: const IgnorePointer(
                        child: SizedBox(
                          key: ValueKey<String>('scale_anomaly_center_marker'),
                          width: 2,
                          child: SizedBox.expand(),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
        AlignedTimelineAxis(
          startLabel: formatScaleHourMinute(startUtc.toLocal()),
          middleLabel:
              'anomaly · ${formatScaleHourMinute(centerUtc.toLocal())}',
          endLabel: 'now',
          showTrack: true,
        ),
        const SizedBox(height: 2),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
          child: Align(
            alignment: Alignment.centerRight,
            child: Text(
              'window ends ${formatScaleHourMinute(endUtc.toLocal())}',
              style: ShiftTypography.caption.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
