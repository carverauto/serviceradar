import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/scale_models.dart';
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
    this.unit = '',
    this.height = 180,
  });

  final DateTime anomalyAt;
  final Duration windowHalfSpan;
  final List<AnomalyEvidencePoint> series;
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

    if (spots.isEmpty) {
      minY = 0;
      maxY = 1;
    } else if ((maxY - minY).abs() < 1e-6) {
      minY -= 1;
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
                              isCurved: false,
                              dotData: FlDotData(
                                show: true,
                                checkToShowDot: (spot, _) =>
                                    spot.x.abs() < 0.08,
                                getDotPainter: (spot, _, _, _) =>
                                    FlDotCirclePainter(
                                      radius: 4.5,
                                      color: palette.status.critical.fill,
                                      strokeWidth: 1.5,
                                      strokeColor: palette.colors.surface,
                                    ),
                              ),
                              belowBarData: BarAreaData(
                                show: true,
                                color: palette.chart[0].withValues(alpha: 0.10),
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
