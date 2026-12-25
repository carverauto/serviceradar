import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import 'scale_anomaly_queries.dart';
import 'scale_shared.dart';

export 'scale_anomaly_queries.dart';

const double _yAxisReservedWidth = 54.0;

/// Loads evidence for [item] and renders [ScaleAnomalyDetailScreen], showing
/// the episode immediately while evidence samples are fetched.
class ScaleAnomalyDetailLoader extends StatefulWidget {
  const ScaleAnomalyDetailLoader({
    super.key,
    required this.item,
    required this.loadEvidence,
    this.now,
    this.onOpenDevice,
  });

  final ScaleAnomalyItem item;
  final Future<ScaleAnomalyItem> Function(ScaleAnomalyItem item) loadEvidence;
  final DateTime? now;
  final ValueChanged<String>? onOpenDevice;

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
        onOpenDevice: widget.onOpenDevice,
      ),
    );
  }
}

/// Anomaly detail page placing the anomaly timestamp in the exact center of
/// the evidence chart and comparing "Now" vs "Usual" on a shared scale.
class ScaleAnomalyDetailScreen extends StatelessWidget {
  const ScaleAnomalyDetailScreen({
    super.key,
    required this.item,
    this.now,
    this.evidenceLoading = false,
    this.evidenceFailed = false,
    this.onOpenDevice,
  });

  final ScaleAnomalyItem item;
  final DateTime? now;
  final bool evidenceLoading;
  final bool evidenceFailed;
  final ValueChanged<String>? onOpenDevice;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final centerTime =
        item.effectiveAnomalyAt ?? (now ?? DateTime.now()).toUtc();
    final title = item.displayTitle;
    final deviceUid = item.episode.deviceUid?.trim();
    final canOpenDevice =
        onOpenDevice != null && deviceUid != null && deviceUid.isNotEmpty;
    final rawMetric = item.episode.metricName?.trim();
    final showRawMetric =
        rawMetric != null && rawMetric.isNotEmpty && rawMetric != title;
    final ifIndex = item.episode.ifIndex;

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
                      bottom: ShiftSpacing.medium,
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
                    ShiftRow(
                      key: const ValueKey<String>('anomaly_detail_device_row'),
                      title: 'Device',
                      subtitle: item.secondaryDeviceId,
                      value: item.displayDevice,
                      trailing: canOpenDevice
                          ? ShiftTrailing.chevron
                          : ShiftTrailing.none,
                      onTap: canOpenDevice
                          ? () => onOpenDevice!(deviceUid)
                          : null,
                    ),
                    if (showRawMetric) ...<Widget>[
                      const ShiftHairlineDivider(),
                      ScaleSummaryRow(title: 'Metric', value: rawMetric),
                    ],
                    if (ifIndex != null && ifIndex > 0) ...<Widget>[
                      const ShiftHairlineDivider(),
                      ScaleSummaryRow(
                        title: 'Interface',
                        value: 'ifIndex $ifIndex',
                      ),
                    ],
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

    return Column(
      children: <Widget>[
        ScaleMetricBarRow(
          label: 'Now',
          value: currentValue.abs(),
          maxValue: maxVal,
          formattedValue: formatAnomalyValue(currentValue, unit: unit),
          valueWidth: 92,
          barColor: palette.status.critical.fill,
        ),
        const ShiftHairlineDivider(),
        ScaleMetricBarRow(
          label: 'Usual',
          value: usualValue.abs(),
          maxValue: maxVal,
          formattedValue: formatAnomalyValue(usualValue, unit: unit),
          valueWidth: 92,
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
    this.height = 190,
  });

  final DateTime anomalyAt;
  final Duration windowHalfSpan;
  final List<AnomalyEvidencePoint> series;
  final double? usualValue;
  final String unit;
  final double height;

  /// Left gutter reserved for Y-axis tick labels.
  static const double yAxisReservedWidth = _yAxisReservedWidth;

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

  String _formatAxisTick(double value) {
    final formatted = formatAnomalyValue(value, unit: unit);
    // Keep axis ticks crisp so they fit comfortably inside reservedSize: 54.
    return formatted.replaceAll(' pkt/s', 'p/s').replaceAll(' ms', 'ms');
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final centerUtc = anomalyAt.toUtc();
    final startUtc = centerUtc.subtract(windowHalfSpan);
    final endUtc = centerUtc.add(windowHalfSpan);
    final halfMs = math.max(windowHalfSpan.inMilliseconds, 1);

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

    final yRange = math.max(maxY - minY, 1e-6);
    final yInterval = yRange / 3.0;

    // Identify the spot closest to x == 0.0 (within a small tolerance) for the
    // critical anomaly marker dot.
    double? anomalySpotX;
    var bestAbsX = double.infinity;
    for (final spot in spots) {
      final absX = spot.x.abs();
      if (absX < bestAbsX && absX <= 0.12) {
        bestAbsX = absX;
        anomalySpotX = spot.x;
      }
    }

    final tickStyle = ShiftTypography.caption
        .toTextStyle(color: palette.colors.muted, platform: palette.platform)
        .copyWith(fontSize: 10);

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
                final plotWidth = math.max(
                  0.0,
                  constraints.maxWidth - _yAxisReservedWidth,
                );
                return Stack(
                  clipBehavior: Clip.none,
                  children: <Widget>[
                    LineChart(
                      LineChartData(
                        minX: -1.0,
                        maxX: 1.0,
                        minY: minY,
                        maxY: maxY,
                        lineTouchData: LineTouchData(
                          enabled: true,
                          handleBuiltInTouches: true,
                          getTouchedSpotIndicator: (barData, spotIndexes) =>
                              spotIndexes
                                  .map(
                                    (_) => TouchedSpotIndicatorData(
                                      FlLine(
                                        color: palette.colors.ink.withValues(
                                          alpha: 0.35,
                                        ),
                                        strokeWidth: 1,
                                        dashArray: const <int>[3, 3],
                                      ),
                                      FlDotData(
                                        show: true,
                                        getDotPainter: (_, _, _, _) =>
                                            FlDotCirclePainter(
                                              radius: 4.5,
                                              color: palette.chart[0],
                                              strokeWidth: 2,
                                              strokeColor:
                                                  palette.colors.surface,
                                            ),
                                      ),
                                    ),
                                  )
                                  .toList(),
                          touchTooltipData: LineTouchTooltipData(
                            fitInsideHorizontally: true,
                            fitInsideVertically: true,
                            getTooltipColor: (_) => palette.colors.ink,
                            tooltipPadding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            getTooltipItems: (touchedSpots) => touchedSpots.map((
                              spot,
                            ) {
                              final deltaMs = (spot.x * halfMs).round();
                              final sampleTime = centerUtc
                                  .add(Duration(milliseconds: deltaMs))
                                  .toLocal();
                              final valText = formatAnomalyValue(
                                spot.y,
                                unit: unit,
                              );
                              return LineTooltipItem(
                                '$valText\n${formatScaleHourMinute(sampleTime)}',
                                ShiftTypography.caption.toTextStyle(
                                  color: palette.colors.surface,
                                  platform: palette.platform,
                                  weightOverride: FontWeight.w600,
                                ),
                              );
                            }).toList(),
                          ),
                        ),
                        gridData: FlGridData(
                          show: true,
                          drawVerticalLine: false,
                          horizontalInterval: yInterval,
                          getDrawingHorizontalLine: (_) => FlLine(
                            color: palette.colors.line,
                            strokeWidth: 1,
                          ),
                        ),
                        titlesData: FlTitlesData(
                          topTitles: const AxisTitles(
                            sideTitles: SideTitles(showTitles: false),
                          ),
                          rightTitles: const AxisTitles(
                            sideTitles: SideTitles(showTitles: false),
                          ),
                          bottomTitles: const AxisTitles(
                            sideTitles: SideTitles(showTitles: false),
                          ),
                          leftTitles: AxisTitles(
                            sideTitles: SideTitles(
                              showTitles: true,
                              reservedSize: _yAxisReservedWidth,
                              interval: yInterval,
                              getTitlesWidget: (value, meta) {
                                // Keep ticks cleanly spaced at min, thirds, max.
                                if (value < meta.min - 1e-6 ||
                                    value > meta.max + 1e-6) {
                                  return const SizedBox.shrink();
                                }
                                return SideTitleWidget(
                                  meta: meta,
                                  space: 6,
                                  child: Text(
                                    _formatAxisTick(value),
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.clip,
                                    style: tickStyle,
                                  ),
                                );
                              },
                            ),
                          ),
                        ),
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
                              barWidth: 2.25,
                              isCurved: spots.length > 2,
                              curveSmoothness: 0.2,
                              preventCurveOverShooting: true,
                              dotData: FlDotData(
                                show: true,
                                checkToShowDot: (spot, _) =>
                                    spots.length == 1 ||
                                    (anomalySpotX != null &&
                                        spot.x == anomalySpotX),
                                getDotPainter: (spot, _, _, _) {
                                  final isAnomaly =
                                      anomalySpotX != null &&
                                      spot.x == anomalySpotX;
                                  return FlDotCirclePainter(
                                    radius: isAnomaly ? 5.0 : 4.5,
                                    color: isAnomaly
                                        ? palette.status.critical.fill
                                        : palette.chart[0],
                                    strokeWidth: 1.75,
                                    strokeColor: palette.colors.surface,
                                  );
                                },
                              ),
                              belowBarData: BarAreaData(
                                show: spots.length > 1,
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: <Color>[
                                    palette.chart[0].withValues(alpha: 0.18),
                                    palette.chart[0].withValues(alpha: 0.02),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    // Explicit center marker key anchored strictly at the
                    // horizontal center of the plot area (past Y-axis gutter).
                    Positioned(
                      left: _yAxisReservedWidth + (plotWidth / 2) - 1,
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
        const SizedBox(height: 6),
        Padding(
          padding: const EdgeInsets.only(left: _yAxisReservedWidth),
          child: AlignedTimelineAxis(
            startLabel: formatScaleHourMinute(startUtc.toLocal()),
            middleLabel:
                'anomaly · ${formatScaleHourMinute(centerUtc.toLocal())}',
            endLabel: formatScaleHourMinute(endUtc.toLocal()),
            showTrack: true,
          ),
        ),
      ],
    );
  }
}
