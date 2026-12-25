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

/// Renders a `series` (`line` or `area`) panel using the 6 Shift chart colors.
class SeriesPanelChart extends StatelessWidget {
  const SeriesPanelChart({super.key, required this.data});

  final SeriesPanelData data;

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
          isCurved: false,
          color: color,
          barWidth: 2,
          dotData: const FlDotData(show: false),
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

    final range = paddedChartRange(minY, maxY);
    final unit = cleanDisplayCell(data.unit);
    final summary =
        '${isArea ? "Area" : "Line"} chart with ${data.series.length} '
        '${data.series.length == 1 ? "series" : "series"}, '
        '${data.series.map((s) => s.name).where((n) => n.isNotEmpty).join(", ")}'
        '${unit != null ? " in $unit" : ""}';

    return Semantics(
      label: summary,
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              height: 168,
              child: LineChart(
                LineChartData(
                  minX: 0,
                  maxX: math.max(1, maxLen - 1).toDouble(),
                  minY: range.minY,
                  maxY: range.maxY,
                  lineBarsData: bars,
                  lineTouchData: const LineTouchData(enabled: false),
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
                    bottomTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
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
            dotData: const FlDotData(show: false),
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
