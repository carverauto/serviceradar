import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/panel_data.dart';
import '../../theme/shift_theme.dart';
import 'panel_tables.dart';

const double _chartValueLimit = double.maxFinite / 4;

/// Clamps a plotted value into the range [paddedChartRange] can pad safely.
double clampChartValue(double value) =>
    value.clamp(-_chartValueLimit, _chartValueLimit);

/// Returns a finite y-axis range around [minY]..[maxY] with 10% headroom.
({double minY, double maxY}) paddedChartRange(double minY, double maxY) {
  final lo = clampChartValue(minY);
  final hi = clampChartValue(maxY);
  final span = hi - lo;
  final pad = span == 0 ? math.max(1.0, lo.abs() * 0.1) : span * 0.1;
  return (minY: lo - pad, maxY: hi + pad);
}

/// Renders a `kpi_grid` panel with 2 columns on phone and 3 columns on wide
/// screens using Shift elevated subtle tiles and semantic status indicators.
class KpiGridPanelView extends StatelessWidget {
  const KpiGridPanelView({super.key, required this.data});

  final KpiGridPanelData data;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    if (data.items.isEmpty) {
      return Text(
        'No metrics to display.',
        style: ShiftTypography.detail.toTextStyle(
          color: palette.colors.muted,
          platform: palette.platform,
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = constraints.maxWidth >= 600 ? 3 : 2;
        const gap = ShiftSpacing.small;
        final rowCount = (data.items.length / columns).ceil();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (var r = 0; r < rowCount; r++) ...<Widget>[
              if (r > 0) const SizedBox(height: gap),
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (var c = 0; c < columns; c++) ...<Widget>[
                      if (c > 0) const SizedBox(width: gap),
                      Expanded(
                        child: (r * columns + c) < data.items.length
                            ? _KpiGridTile(item: data.items[r * columns + c])
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _KpiGridTile extends StatelessWidget {
  const _KpiGridTile({required this.item});

  final KpiGridItem item;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final figure =
        cleanDisplayCell(item.text) ??
        (item.value != null ? formatTableNumber(item.value!) : '');
    final unit = cleanDisplayCell(item.unit);
    final caption = cleanDisplayCell(item.caption);
    final severity = cleanDisplayCell(item.severity);
    final token = severity != null
        ? statusTokenForSeverity(palette, severity)
        : null;
    final emphasizeFigure =
        token != null &&
        (token == palette.status.warning || token == palette.status.critical);
    final figureColor = emphasizeFigure ? token.foreground : palette.colors.ink;

    final summaryParts = <String>[
      if (item.label.trim().isNotEmpty) item.label.trim(),
      if (figure.isNotEmpty)
        unit != null ? '$figure $unit' : figure
      else
        'No data',
      if (token != null) token.word,
      ?caption,
    ];

    return Semantics(
      label: summaryParts.join(', '),
      child: ExcludeSemantics(
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: palette.colors.subtle,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: palette.colors.line, width: 1),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  Expanded(
                    child: Text(
                      item.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                        weightOverride: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (token != null) ...<Widget>[
                    const SizedBox(width: ShiftSpacing.xsmall),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: token.background,
                        borderRadius: BorderRadius.circular(ShiftRadii.control),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              color: token.fill,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            token.word,
                            style: ShiftTypography.caption
                                .toTextStyle(
                                  color: token.foreground,
                                  platform: palette.platform,
                                  weightOverride: FontWeight.w600,
                                )
                                .copyWith(fontSize: 10, height: 1.2),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: ShiftSpacing.small),
              if (figure.isNotEmpty)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        figure,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.narrow.figure.toTextStyle(
                          color: figureColor,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                    if (unit != null) ...<Widget>[
                      const SizedBox(width: ShiftSpacing.xsmall),
                      Text(
                        unit,
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                    ],
                  ],
                )
              else
                Text(
                  'No data',
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              if (caption != null) ...<Widget>[
                const SizedBox(height: ShiftSpacing.xsmall),
                Text(
                  caption,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Renders a `value` panel with tabular headline figure and optional sparkline.
class ValuePanelChart extends StatelessWidget {
  const ValuePanelChart({super.key, required this.data});

  final ValuePanelData data;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final figure =
        cleanDisplayCell(data.text) ??
        (data.value != null ? formatPanelNumber(data.value!) : '');
    final unit = cleanDisplayCell(data.unit);
    final label = cleanDisplayCell(data.label);
    final accent = data.severity != null
        ? statusTokenForSeverity(palette, data.severity).foreground
        : palette.colors.ink;

    final summaryParts = <String>[
      ?label,
      if (figure.isNotEmpty) unit != null ? '$figure $unit' : figure,
      if (data.trend.isNotEmpty) '${data.trend.length} trend points',
    ];

    return Semantics(
      label: summaryParts.isEmpty ? 'Value panel' : summaryParts.join(', '),
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (figure.isNotEmpty)
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: <Widget>[
                  Flexible(
                    child: Text(
                      figure,
                      style: ShiftTypography.narrow.panelFigure.toTextStyle(
                        color: accent,
                        platform: palette.platform,
                      ),
                    ),
                  ),
                  if (unit != null) ...<Widget>[
                    const SizedBox(width: ShiftSpacing.xsmall),
                    Text(
                      unit,
                      style: ShiftTypography.label.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                ],
              ),
            if (label != null) ...<Widget>[
              const SizedBox(height: 2),
              Text(
                label,
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ],
            if (_hasUsableTrend(data.trend)) ...<Widget>[
              const SizedBox(height: ShiftSpacing.medium),
              SizedBox(
                height: 44,
                child: _SparklineChart(
                  points: data.trend,
                  color: data.severity != null
                      ? statusTokenForSeverity(palette, data.severity).fill
                      : palette.chart[0],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Renders a `gauge` panel using `fl_chart` `GaugeChart`.
class GaugePanelChart extends StatelessWidget {
  const GaugePanelChart({super.key, required this.data});

  final GaugePanelData data;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final minVal = _finiteOr(data.min, 0);
    final rawMax = _finiteOr(data.max, minVal + 100);
    final maxVal = rawMax > minVal ? rawMax : minVal + 100;
    final current = _finiteOr(data.value, minVal).clamp(minVal, maxVal);
    final token = data.severity != null
        ? statusTokenForSeverity(palette, data.severity)
        : null;
    final fillColor = token?.fill ?? palette.colors.brandFill;
    final figure =
        cleanDisplayCell(data.text) ??
        (data.value != null ? formatPanelNumber(data.value!) : '');
    final unit = cleanDisplayCell(data.unit);
    final label = cleanDisplayCell(data.label);

    final summary = <String>[
      label ?? 'Gauge',
      if (figure.isNotEmpty) unit != null ? '$figure $unit' : figure,
      if (token != null) token.word,
      'range ${formatPanelNumber(minVal)} to ${formatPanelNumber(maxVal)}',
    ].join(', ');

    return Semantics(
      label: summary,
      child: ExcludeSemantics(
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 112,
              height: 112,
              child: Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  GaugeChart(
                    GaugeChartData.progress(
                      min: minVal,
                      max: maxVal,
                      value: current,
                      width: 10,
                      color: fillColor,
                      backgroundColor: palette.colors.subtle,
                      strokeCap: StrokeCap.round,
                      touchData: GaugeTouchData(enabled: false),
                    ),
                  ),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (figure.isNotEmpty)
                        Text(
                          unit != null ? '$figure$unit' : figure,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ShiftTypography.narrow.figure.toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          ),
                        ),
                      if (token != null)
                        Text(
                          token.word,
                          style: ShiftTypography.caption.toTextStyle(
                            color: token.foreground,
                            platform: palette.platform,
                            weightOverride: FontWeight.w600,
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: ShiftSpacing.medium),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (label != null)
                    Text(
                      label,
                      style: ShiftTypography.heading.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                  const SizedBox(height: ShiftSpacing.xsmall),
                  Text(
                    '${formatPanelNumber(minVal)} to ${formatPanelNumber(maxVal)}${unit ?? ''}',
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                  if (_hasUsableTrend(data.trend)) ...<Widget>[
                    const SizedBox(height: ShiftSpacing.small),
                    SizedBox(
                      height: 36,
                      child: _SparklineChart(
                        points: data.trend,
                        color: fillColor,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Renders an `availability` panel with ratio bar, counts, and percentage.
class AvailabilityPanelChart extends StatelessWidget {
  const AvailabilityPanelChart({super.key, required this.data});

  final AvailabilityPanelData data;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final computedRatio = data.total > 0
        ? _finiteOr(data.ratio, data.available / data.total).clamp(0.0, 1.0)
        : 0.0;
    final token = data.severity != null
        ? statusTokenForSeverity(palette, data.severity)
        : (computedRatio >= 0.99
              ? palette.status.ok
              : computedRatio >= 0.9
              ? palette.status.warning
              : palette.status.critical);
    final text =
        cleanDisplayCell(data.text) ??
        '${(computedRatio * 100).toStringAsFixed(1)}%';
    final label = cleanDisplayCell(data.label);

    final summary = <String>[
      label ?? 'Availability',
      text,
      '${data.available} of ${data.total} available',
    ].join(', ');

    return Semantics(
      label: summary,
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: <Widget>[
                Flexible(
                  child: Text(
                    text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.narrow.panelFigure.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                ),
                const SizedBox(width: ShiftSpacing.small),
                Flexible(
                  child: Text(
                    '${data.available} of ${data.total}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.detail.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                      tabularFigures: true,
                    ),
                  ),
                ),
              ],
            ),
            if (label != null) ...<Widget>[
              const SizedBox(height: 2),
              Text(
                label,
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ],
            const SizedBox(height: ShiftSpacing.medium),
            SizedBox(
              height: 10,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(ShiftRadii.bar),
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    ColoredBox(color: palette.colors.subtle),
                    FractionallySizedBox(
                      alignment: Alignment.centerLeft,
                      widthFactor: computedRatio,
                      child: ColoredBox(color: token.fill),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Renders a `series` (`line` or `area`) panel using the 6 Shift chart colors,
/// optional dashed threshold lines, x-axis time labels, and interactive touch
/// scrub tooltips.
class SeriesPanelChart extends StatelessWidget {
  const SeriesPanelChart({super.key, required this.data});

  final SeriesPanelData data;

  static String _formatAxisTime(DateTime timestamp, {required bool multiDay}) {
    final local = timestamp.toLocal();
    if (multiDay) {
      final mo = local.month.toString().padLeft(2, '0');
      final da = local.day.toString().padLeft(2, '0');
      return '$mo/$da';
    }
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  static String _formatTooltipTime(
    DateTime timestamp, {
    required bool multiDay,
  }) {
    final local = timestamp.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    if (!multiDay) return '$hh:$mm';
    final mo = local.month.toString().padLeft(2, '0');
    final da = local.day.toString().padLeft(2, '0');
    return '$mo/$da $hh:$mm';
  }

  ({double minY, double maxY}) _computeRange(double dataMinY, double dataMaxY) {
    var chartMinY = dataMinY;
    var chartMaxY = dataMaxY;
    final dataSpan = (dataMaxY - dataMinY).abs();
    for (final threshold in data.thresholds) {
      final tv = threshold.value;
      if (!tv.isFinite) continue;
      final inPositiveScale =
          dataMaxY > 0 && tv >= math.min(0.0, dataMinY) && tv <= dataMaxY * 2.5;
      final inNonPositiveScale =
          dataMaxY <= 0 &&
          tv >= dataMinY &&
          tv <= dataMaxY + math.max(dataSpan * 1.5, 1.0);
      if (inPositiveScale || inNonPositiveScale) {
        chartMinY = math.min(chartMinY, tv);
        chartMaxY = math.max(chartMaxY, tv);
      }
    }
    return paddedChartRange(chartMinY, chartMaxY);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isArea = data.style == 'area';
    final bars = <LineChartBarData>[];
    double? minY;
    double? maxY;
    var maxLen = 0;

    for (var s = 0; s < data.series.length; s++) {
      final series = data.series[s];
      final color = palette.chart[s];
      final spots = <FlSpot>[];
      for (var i = 0; i < series.points.length; i++) {
        final v = series.points[i].value;
        if (v == null || !v.isFinite) {
          spots.add(FlSpot.nullSpot);
          continue;
        }
        spots.add(FlSpot(i.toDouble(), clampChartValue(v)));
        minY = minY == null ? v : math.min(minY, v);
        maxY = maxY == null ? v : math.max(maxY, v);
      }
      if (series.points.length > maxLen) {
        maxLen = series.points.length;
      }
      bars.add(
        LineChartBarData(
          spots: spots,
          isCurved: true,
          curveSmoothness: 0.25,
          preventCurveOverShooting: true,
          color: color,
          barWidth: 2,
          dotData: _isolatedDotData(spots, color, palette.colors.surface),
          belowBarData: BarAreaData(
            show: isArea,
            color: color.withValues(alpha: 0.16),
          ),
        ),
      );
    }

    if (bars.isEmpty || minY == null || maxY == null) {
      return Text(
        'No data points in this range.',
        style: ShiftTypography.detail.toTextStyle(
          color: palette.colors.muted,
          platform: palette.platform,
        ),
      );
    }

    final range = _computeRange(minY, maxY);
    final unit = cleanDisplayCell(data.unit);

    final primaryPoints = data.series.first.points;
    DateTime? firstTs;
    DateTime? lastTs;
    for (final pt in primaryPoints) {
      if (pt.timestamp != null) {
        firstTs ??= pt.timestamp;
        lastTs = pt.timestamp;
      }
    }
    final hasTimestamps = firstTs != null && lastTs != null && maxLen >= 2;
    final isMultiDay =
        hasTimestamps && lastTs.difference(firstTs).inHours >= 24;
    final lastIndex = math.max(1, maxLen - 1);
    final midIndex = maxLen >= 3 ? lastIndex ~/ 2 : -1;

    final horizontalLines = <HorizontalLine>[
      for (final threshold in data.thresholds)
        if (threshold.value.isFinite &&
            threshold.value >= range.minY &&
            threshold.value <= range.maxY)
          () {
            final token = statusTokenForSeverity(palette, threshold.severity);
            final labelText = cleanDisplayCell(threshold.label);
            return HorizontalLine(
              y: clampChartValue(threshold.value),
              color: token.fill,
              strokeWidth: 1.2,
              dashArray: const <int>[4, 4],
              label: labelText != null
                  ? HorizontalLineLabel(
                      show: true,
                      alignment: Alignment.topRight,
                      padding: const EdgeInsets.only(right: 4, bottom: 2),
                      style: ShiftTypography.caption
                          .toTextStyle(
                            color: token.foreground,
                            platform: palette.platform,
                            weightOverride: FontWeight.w600,
                          )
                          .copyWith(fontSize: 10),
                      labelResolver: (_) => labelText,
                    )
                  : HorizontalLineLabel(show: false),
            );
          }(),
    ];

    final summary =
        '${isArea ? "Area" : "Line"} chart with ${data.series.length} '
        '${data.series.length == 1 ? "series" : "series"}, '
        '${data.series.map((s) => s.name).where((n) => n.isNotEmpty).join(", ")}'
        '${unit != null ? " in $unit" : ""}'
        '${data.thresholds.isNotEmpty ? ", ${data.thresholds.length} threshold lines" : ""}';

    final legendThresholds = <PanelThreshold>[
      for (final t in data.thresholds)
        if (t.value.isFinite) t,
    ];

    return Semantics(
      label: summary,
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              height: hasTimestamps ? 184 : 168,
              child: LineChart(
                LineChartData(
                  minX: 0,
                  maxX: lastIndex.toDouble(),
                  minY: range.minY,
                  maxY: range.maxY,
                  lineBarsData: bars,
                  extraLinesData: ExtraLinesData(
                    horizontalLines: horizontalLines,
                  ),
                  lineTouchData: LineTouchData(
                    enabled: true,
                    handleBuiltInTouches: true,
                    touchTooltipData: LineTouchTooltipData(
                      fitInsideHorizontally: true,
                      fitInsideVertically: true,
                      maxContentWidth: 220,
                      tooltipMargin: 10,
                      tooltipPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      tooltipBorderRadius: BorderRadius.circular(
                        ShiftRadii.small,
                      ),
                      getTooltipColor: (_) => palette.colors.ink,
                      getTooltipItems: (touchedSpots) {
                        var headerAdded = false;
                        return <LineTooltipItem?>[
                          for (final spot in touchedSpots)
                            () {
                              if (spot.barIndex < 0 ||
                                  spot.barIndex >= data.series.length) {
                                return null;
                              }
                              final series = data.series[spot.barIndex];
                              final idx = spot.x.round();
                              final ts =
                                  (idx >= 0 && idx < series.points.length)
                                  ? series.points[idx].timestamp
                                  : null;
                              final valText = formatTableNumber(spot.y);
                              final lineText = unit != null
                                  ? '${series.name}: $valText $unit'
                                  : '${series.name}: $valText';
                              final children = <TextSpan>[];
                              if (!headerAdded && ts != null) {
                                headerAdded = true;
                                children.add(
                                  TextSpan(
                                    text:
                                        '${_formatTooltipTime(ts, multiDay: isMultiDay)}\n',
                                    style: ShiftTypography.caption
                                        .toTextStyle(
                                          color: palette.colors.surface
                                              .withValues(alpha: 0.72),
                                          platform: palette.platform,
                                          weightOverride: FontWeight.w600,
                                        )
                                        .copyWith(fontSize: 10),
                                  ),
                                );
                              }
                              children.add(
                                TextSpan(
                                  text: lineText,
                                  style: ShiftTypography.caption.toTextStyle(
                                    color: palette.colors.surface,
                                    platform: palette.platform,
                                    tabularFigures: true,
                                    weightOverride: FontWeight.w600,
                                  ),
                                ),
                              );
                              return LineTooltipItem(
                                '',
                                const TextStyle(),
                                textAlign: TextAlign.left,
                                children: children,
                              );
                            }(),
                        ];
                      },
                    ),
                  ),
                  gridData: FlGridData(
                    show: true,
                    drawVerticalLine: false,
                    getDrawingHorizontalLine: (_) =>
                        FlLine(color: palette.colors.line, strokeWidth: 1),
                  ),
                  borderData: FlBorderData(show: false),
                  titlesData: FlTitlesData(
                    topTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                    rightTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                    bottomTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: hasTimestamps,
                        reservedSize: 22,
                        interval: 1,
                        getTitlesWidget: (value, meta) {
                          final idx = value.round();
                          if (idx != 0 && idx != midIndex && idx != lastIndex) {
                            return const SizedBox.shrink();
                          }
                          if (idx < 0 || idx >= primaryPoints.length) {
                            return const SizedBox.shrink();
                          }
                          final ts = primaryPoints[idx].timestamp;
                          if (ts == null) return const SizedBox.shrink();
                          return SideTitleWidget(
                            meta: meta,
                            space: 6,
                            fitInside: SideTitleFitInsideData.fromTitleMeta(
                              meta,
                            ),
                            child: Text(
                              _formatAxisTime(ts, multiDay: isMultiDay),
                              maxLines: 1,
                              style: ShiftTypography.caption.toTextStyle(
                                color: palette.colors.muted,
                                platform: palette.platform,
                                tabularFigures: true,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    leftTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 44,
                        getTitlesWidget: (value, _) => Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Text(
                            formatPanelNumber(value),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.right,
                            style: ShiftTypography.caption.toTextStyle(
                              color: palette.colors.muted,
                              platform: palette.platform,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: ShiftSpacing.small),
            Wrap(
              spacing: ShiftSpacing.medium,
              runSpacing: ShiftSpacing.xsmall,
              children: <Widget>[
                for (var i = 0; i < data.series.length; i++)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Container(
                        width: 10,
                        height: 3,
                        decoration: BoxDecoration(
                          color: palette.chart[i],
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          unit != null
                              ? '${data.series[i].name} ($unit)'
                              : data.series[i].name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ShiftTypography.caption.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                      ),
                    ],
                  ),
                for (final t in legendThresholds)
                  () {
                    final token = statusTokenForSeverity(palette, t.severity);
                    final label = cleanDisplayCell(t.label);
                    final valText = formatTableNumber(t.value);
                    final badgeText = label != null
                        ? '$label ($valText${unit != null ? " $unit" : ""})'
                        : '$valText${unit != null ? " $unit" : ""}';
                    return Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: token.background,
                        borderRadius: BorderRadius.circular(ShiftRadii.control),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Container(width: 8, height: 2, color: token.fill),
                          const SizedBox(width: 4),
                          Text(
                            badgeText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ShiftTypography.caption
                                .toTextStyle(
                                  color: token.foreground,
                                  platform: palette.platform,
                                  weightOverride: FontWeight.w600,
                                )
                                .copyWith(fontSize: 10),
                          ),
                        ],
                      ),
                    );
                  }(),
              ],
            ),
            if (data.truncated)
              const PanelTruncationNotice(
                message: 'Series was truncated to fit mobile limits.',
              ),
          ],
        ),
      ),
    );
  }
}

/// Renders a `categories` panel as horizontal bars with severity tinting.
class CategoriesPanelChart extends StatelessWidget {
  const CategoriesPanelChart({super.key, required this.data});

  final CategoriesPanelData data;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    if (data.items.isEmpty) {
      return Text(
        'No categories to display.',
        style: ShiftTypography.detail.toTextStyle(
          color: palette.colors.muted,
          platform: palette.platform,
        ),
      );
    }

    final maxValue = data.items.fold<double>(0, (prev, item) {
      final v = item.value ?? 0;
      return v.isFinite ? math.max(prev, v.abs()) : prev;
    });
    final unit = cleanDisplayCell(data.unit);
    final summary = data.items
        .map((item) {
          final valueText =
              cleanDisplayCell(item.text) ??
              (item.value != null ? formatPanelNumber(item.value!) : '');
          return '${item.label} $valueText${unit != null ? " $unit" : ""}';
        })
        .join(', ');

    return Semantics(
      label: 'Categories chart: $summary',
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (var i = 0; i < data.items.length; i++) ...<Widget>[
              if (i > 0) const SizedBox(height: ShiftSpacing.small),
              _CategoryBarRow(
                item: data.items[i],
                maxValue: maxValue,
                unit: unit,
                defaultColor: palette.chart[i],
              ),
            ],
            if (data.truncated)
              const PanelTruncationNotice(
                message: 'Showing top categories only.',
              ),
          ],
        ),
      ),
    );
  }
}

class _CategoryBarRow extends StatelessWidget {
  const _CategoryBarRow({
    required this.item,
    required this.maxValue,
    required this.unit,
    required this.defaultColor,
  });

  final CategoryItem item;
  final double maxValue;
  final String? unit;
  final Color defaultColor;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final value = _finiteOr(item.value, 0);
    final fraction = maxValue > 0 && maxValue.isFinite
        ? (value.abs() / maxValue).clamp(0.0, 1.0)
        : 0.0;
    final color = item.severity != null
        ? statusTokenForSeverity(palette, item.severity).fill
        : defaultColor;
    final displayValue =
        cleanDisplayCell(item.text) ??
        (item.value != null ? formatPanelNumber(item.value!) : '');

    return Row(
      children: <Widget>[
        Expanded(
          flex: 4,
          child: Text(
            item.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: ShiftTypography.detail.toTextStyle(
              color: palette.colors.ink,
              platform: palette.platform,
            ),
          ),
        ),
        const SizedBox(width: ShiftSpacing.small),
        Expanded(
          flex: 5,
          child: SizedBox(
            height: 8,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(ShiftRadii.bar),
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  ColoredBox(color: palette.colors.subtle),
                  FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: fraction,
                    child: ColoredBox(color: color),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(width: ShiftSpacing.small),
        SizedBox(
          width: 56,
          child: Text(
            unit != null && displayValue.isNotEmpty
                ? '$displayValue $unit'
                : displayValue,
            textAlign: TextAlign.right,
            style: ShiftTypography.narrow.rowFigure.toTextStyle(
              color: palette.colors.ink,
              platform: palette.platform,
            ),
          ),
        ),
      ],
    );
  }
}

double _finiteOr(double? value, double fallback) =>
    value != null && value.isFinite ? value : fallback;

bool _hasUsableTrend(List<PanelTrendPoint> points) {
  var count = 0;
  for (final p in points) {
    if (p.value != null && p.value!.isFinite) count++;
    if (count >= 2) return true;
  }
  return false;
}

bool _isIsolatedSpot(List<FlSpot> spots, int index) {
  if (index < 0 || index >= spots.length || spots[index].isNull()) {
    return false;
  }
  final hasPrev = index > 0 && spots[index - 1].isNotNull();
  final hasNext = index + 1 < spots.length && spots[index + 1].isNotNull();
  return !hasPrev && !hasNext;
}

FlDotData _isolatedDotData(
  List<FlSpot> spots,
  Color color,
  Color strokeColor, {
  double radius = 3.5,
}) {
  final isolatedIndices = <int>{
    for (var i = 0; i < spots.length; i++)
      if (_isIsolatedSpot(spots, i)) i,
  };
  if (isolatedIndices.isEmpty) {
    return const FlDotData(show: false);
  }
  return FlDotData(
    show: true,
    checkToShowDot: (spot, _) {
      if (!spot.x.isFinite) return false;
      final index = spot.x.round();
      return spot.x == index.toDouble() && isolatedIndices.contains(index);
    },
    getDotPainter: (_, _, _, _) => FlDotCirclePainter(
      radius: radius,
      color: color,
      strokeWidth: 1.5,
      strokeColor: strokeColor,
    ),
  );
}

class _SparklineChart extends StatelessWidget {
  const _SparklineChart({required this.points, required this.color});

  final List<PanelTrendPoint> points;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final spots = <FlSpot>[];
    double? minY;
    double? maxY;
    for (var i = 0; i < points.length; i++) {
      final v = points[i].value;
      if (v == null || !v.isFinite) {
        spots.add(FlSpot.nullSpot);
        continue;
      }
      spots.add(FlSpot(i.toDouble(), clampChartValue(v)));
      minY = minY == null ? v : math.min(minY, v);
      maxY = maxY == null ? v : math.max(maxY, v);
    }
    if (minY == null || maxY == null) return const SizedBox.shrink();
    final range = paddedChartRange(minY, maxY);
    return LineChart(
      LineChartData(
        minX: 0,
        maxX: math.max(1, points.length - 1).toDouble(),
        minY: range.minY,
        maxY: range.maxY,
        gridData: const FlGridData(show: false),
        borderData: FlBorderData(show: false),
        titlesData: const FlTitlesData(show: false),
        lineTouchData: const LineTouchData(enabled: false),
        lineBarsData: <LineChartBarData>[
          LineChartBarData(
            spots: spots,
            isCurved: false,
            color: color,
            barWidth: 2,
            dotData: _isolatedDotData(
              spots,
              color,
              ShiftPalette.of(context).colors.surface,
              radius: 2.5,
            ),
            belowBarData: BarAreaData(
              show: true,
              color: color.withValues(alpha: 0.12),
            ),
          ),
        ],
      ),
    );
  }
}
