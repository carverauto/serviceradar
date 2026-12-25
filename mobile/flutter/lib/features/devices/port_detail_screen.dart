import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'device_chart_format.dart';
import 'device_models.dart';

/// Detail screen for a single port with `"noticed at"` timestamps (never
/// `"since"`), In/Out direction switcher, and time-range chart via `fl_chart`.
class PortDetailScreen extends StatefulWidget {
  const PortDetailScreen({
    super.key,
    required this.deviceUid,
    required this.deviceName,
    required this.classifiedPort,
    this.isStarred = false,
    this.onToggleStar,
    this.dataSource,
    this.initialSeries,
    this.now,
  });

  final String deviceUid;
  final String deviceName;
  final ClassifiedPort classifiedPort;
  final bool isStarred;
  final ValueChanged<bool>? onToggleStar;
  final DevicesDataSource? dataSource;
  final List<PortSeriesPoint>? initialSeries;
  final DateTime? now;

  @override
  State<PortDetailScreen> createState() => _PortDetailScreenState();
}

class _PortDetailScreenState extends State<PortDetailScreen> {
  PortTimeRange _range = PortTimeRange.last1h;
  PortDirection _direction = PortDirection.both;
  late bool _starred;
  List<PortSeriesPoint> _series = const <PortSeriesPoint>[];
  bool _loading = false;
  String? _error;
  int _seriesGeneration = 0;

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _starred = widget.isStarred;
    _series = widget.initialSeries ?? const <PortSeriesPoint>[];
    if (widget.initialSeries == null && widget.dataSource != null) {
      _loadSeries();
    }
  }

  Future<void> _loadSeries() async {
    final source = widget.dataSource;
    if (source == null) return;
    final generation = ++_seriesGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = await source.loadPortSeries(
        widget.deviceUid,
        widget.classifiedPort.port,
        range: _range,
      );
      if (!mounted || generation != _seriesGeneration) return;
      setState(() {
        _series = data;
        _loading = false;
      });
    } catch (err) {
      if (!mounted || generation != _seriesGeneration) return;
      setState(() {
        _loading = false;
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final port = widget.classifiedPort;
    final noticed = port.effectiveNoticedAt;

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Row(
                children: <Widget>[
                  ShiftCircleButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: ShiftSpacing.medium),
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        port.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.narrow.pageTitle.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: ShiftSpacing.small),
                  Tooltip(
                    message: _starred ? 'Unstar port' : 'Star port',
                    child: Semantics(
                      button: true,
                      label: _starred ? 'Unstar port' : 'Star port',
                      child: Material(
                        color: palette.colors.subtle,
                        shape: const CircleBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          key: const ValueKey<String>('port_star_button'),
                          onTap: () {
                            final next = !_starred;
                            setState(() => _starred = next);
                            widget.onToggleStar?.call(next);
                          },
                          customBorder: const CircleBorder(),
                          child: SizedBox(
                            width: 44,
                            height: 44,
                            child: Icon(
                              _starred
                                  ? Icons.star_rounded
                                  : Icons.star_outline_rounded,
                              size: 20,
                              color: _starred
                                  ? palette.status.warning.foreground
                                  : palette.colors.ink,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    ShiftSpacing.small,
                    ShiftSpacing.side,
                    ShiftSpacing.medium,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        port.isUp ? 'Up' : 'Down',
                        style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                          color: port.isUp
                              ? palette.status.ok.foreground
                              : port.isImportant
                              ? palette.status.critical.foreground
                              : palette.status.unknown.foreground,
                          platform: palette.platform,
                        ),
                      ),
                      if (noticed != null)
                        Text(
                          'noticed at ${formatNoticedAt(noticed, now: _now)}',
                          key: const ValueKey<String>('port_noticed_at'),
                          style: ShiftTypography.detail.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                    ],
                  ),
                ),
                _SwitcherRow<PortDirection>(
                  options: PortDirection.values,
                  selected: _direction,
                  labelOf: (d) => d.label,
                  keyPrefix: 'port_dir_',
                  onSelected: (next) => setState(() => _direction = next),
                ),
                const SizedBox(height: ShiftSpacing.small),
                _SwitcherRow<PortTimeRange>(
                  options: PortTimeRange.values,
                  selected: _range,
                  labelOf: (r) => r.label,
                  keyPrefix: 'port_range_',
                  onSelected: (next) {
                    setState(() => _range = next);
                    _loadSeries();
                  },
                ),
                const SizedBox(height: ShiftSpacing.medium),
                Container(
                  margin: const EdgeInsets.symmetric(
                    horizontal: ShiftSpacing.side,
                  ),
                  padding: const EdgeInsets.all(ShiftSpacing.medium),
                  decoration: BoxDecoration(
                    color: palette.colors.surface,
                    borderRadius: BorderRadius.circular(ShiftRadii.surface),
                    border: Border.all(color: palette.colors.line),
                  ),
                  constraints: const BoxConstraints(minHeight: 180),
                  child: _loading
                      ? SizedBox(
                          height: 148,
                          child: Center(
                            child: ShiftSkeleton.block(height: 120),
                          ),
                        )
                      : _error != null
                      ? SizedBox(
                          height: 148,
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Text(
                                  _error!,
                                  key: const ValueKey<String>(
                                    'port_series_error',
                                  ),
                                  textAlign: TextAlign.center,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: ShiftTypography.detail.toTextStyle(
                                    color: palette.colors.muted,
                                    platform: palette.platform,
                                  ),
                                ),
                                TextButton(
                                  onPressed: _loadSeries,
                                  child: const Text('Try again'),
                                ),
                              ],
                            ),
                          ),
                        )
                      : _series.isEmpty
                      ? SizedBox(
                          height: 148,
                          child: Center(
                            child: Text(
                              'No traffic samples for this range',
                              style: ShiftTypography.detail.toTextStyle(
                                color: palette.colors.muted,
                                platform: palette.platform,
                              ),
                            ),
                          ),
                        )
                      : _PortChart(
                          series: _series,
                          direction: _direction,
                          range: _range,
                        ),
                ),
                const ShiftSectionHeader(title: 'Details'),
                if (formatLinkSpeed(port.port.speedBps) != null) ...<Widget>[
                  ShiftRow(
                    title: 'Speed',
                    value: formatLinkSpeed(port.port.speedBps),
                  ),
                  const ShiftHairlineDivider(),
                ],
                if (port.neighborName != null &&
                    port.neighborName!.isNotEmpty) ...<Widget>[
                  ShiftRow(title: 'Neighbor', value: port.neighborName),
                  const ShiftHairlineDivider(),
                ],
                if (port.port.mtu != null) ...<Widget>[
                  ShiftRow(title: 'MTU', value: '${port.port.mtu}'),
                  const ShiftHairlineDivider(),
                ],
                if (port.port.duplex != null &&
                    port.port.duplex!.isNotEmpty) ...<Widget>[
                  ShiftRow(title: 'Duplex', value: port.port.duplex),
                  const ShiftHairlineDivider(),
                ],
                if (port.port.inErrors != null || port.port.outErrors != null)
                  ShiftRow(
                    title: 'Errors (in / out)',
                    value:
                        '${(port.port.inErrors ?? 0).toInt()} / ${(port.port.outErrors ?? 0).toInt()}',
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SwitcherRow<T> extends StatelessWidget {
  const _SwitcherRow({
    required this.options,
    required this.selected,
    required this.labelOf,
    required this.keyPrefix,
    required this.onSelected,
  });

  final List<T> options;
  final T selected;
  final String Function(T value) labelOf;
  final String keyPrefix;
  final ValueChanged<T> onSelected;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      child: Row(
        children: <Widget>[
          for (var i = 0; i < options.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: ShiftSpacing.small),
            ChoiceChip(
              key: ValueKey<String>('$keyPrefix${labelOf(options[i])}'),
              label: Text(labelOf(options[i])),
              selected: options[i] == selected,
              showCheckmark: false,
              onSelected: (_) => onSelected(options[i]),
              backgroundColor: palette.colors.surface,
              selectedColor: palette.colors.ink,
              labelStyle: ShiftTypography.label.toTextStyle(
                color: options[i] == selected
                    ? palette.colors.surface
                    : palette.colors.ink,
                platform: palette.platform,
              ),
              side: BorderSide(
                color: options[i] == selected
                    ? palette.colors.ink
                    : palette.colors.line,
              ),
              shape: const StadiumBorder(),
            ),
          ],
        ],
      ),
    );
  }
}

class _PortChart extends StatelessWidget {
  const _PortChart({
    required this.series,
    required this.direction,
    required this.range,
  });

  final List<PortSeriesPoint> series;
  final PortDirection direction;
  final PortTimeRange range;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final showIn =
        direction == PortDirection.both || direction == PortDirection.inbound;
    final showOut =
        direction == PortDirection.both || direction == PortDirection.outbound;
    final multiDay = range == PortTimeRange.last7d;

    final latestIn = series.last.inBps;
    final latestOut = series.last.outBps;
    final peakIn = series.fold<double>(
      0,
      (acc, p) => p.inBps > acc ? p.inBps : acc,
    );
    final peakOut = series.fold<double>(
      0,
      (acc, p) => p.outBps > acc ? p.outBps : acc,
    );

    var visiblePeak = 0.0;
    if (showIn && peakIn > visiblePeak) visiblePeak = peakIn;
    if (showOut && peakOut > visiblePeak) visiblePeak = peakOut;
    final maxY = math.max(visiblePeak * 1.15, 1.0);
    final interval = maxY / 3;

    final lastIndex = series.length - 1;
    final midIndex = lastIndex ~/ 2;
    final showDots = series.length == 1;

    final activeBars = <({String label, Color color, List<FlSpot> spots})>[
      if (showIn)
        (
          label: 'In',
          color: palette.chart[0],
          spots: <FlSpot>[
            for (var i = 0; i < series.length; i++)
              FlSpot(i.toDouble(), series[i].inBps),
          ],
        ),
      if (showOut)
        (
          label: 'Out',
          color: palette.chart[1],
          spots: <FlSpot>[
            for (var i = 0; i < series.length; i++)
              FlSpot(i.toDouble(), series[i].outBps),
          ],
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Wrap(
          key: const ValueKey<String>('port_chart_legend'),
          spacing: ShiftSpacing.medium,
          runSpacing: ShiftSpacing.xsmall,
          children: <Widget>[
            if (showIn)
              _PortLegendStat(
                key: const ValueKey<String>('port_legend_in'),
                color: palette.chart[0],
                label: 'In',
                currentText: formatBitrate(latestIn),
                peakText: formatBitrate(peakIn),
              ),
            if (showOut)
              _PortLegendStat(
                key: const ValueKey<String>('port_legend_out'),
                color: palette.chart[1],
                label: 'Out',
                currentText: formatBitrate(latestOut),
                peakText: formatBitrate(peakOut),
              ),
          ],
        ),
        const SizedBox(height: ShiftSpacing.small),
        SizedBox(
          height: 180,
          child: LineChart(
            LineChartData(
              minX: 0,
              maxX: math.max(0, lastIndex).toDouble(),
              minY: 0,
              maxY: maxY,
              gridData: FlGridData(
                show: true,
                drawVerticalLine: false,
                horizontalInterval: interval,
                getDrawingHorizontalLine: (_) =>
                    FlLine(color: palette.colors.line, strokeWidth: 1),
              ),
              titlesData: FlTitlesData(
                topTitles: const AxisTitles(
                  sideTitles: SideTitles(showTitles: false),
                ),
                rightTitles: const AxisTitles(
                  sideTitles: SideTitles(showTitles: false),
                ),
                leftTitles: AxisTitles(
                  sideTitles: SideTitles(
                    showTitles: true,
                    reservedSize: 58,
                    interval: interval,
                    getTitlesWidget: (value, meta) {
                      if (value < 0 || value > meta.max) {
                        return const SizedBox.shrink();
                      }
                      if (value != meta.max &&
                          (meta.max - value) < interval * 0.15) {
                        return const SizedBox.shrink();
                      }
                      return Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: Text(
                          formatBitrate(value),
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.right,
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
                bottomTitles: AxisTitles(
                  sideTitles: SideTitles(
                    showTitles: true,
                    reservedSize: 22,
                    interval: 1,
                    getTitlesWidget: (value, meta) {
                      if (value != value.roundToDouble()) {
                        return const SizedBox.shrink();
                      }
                      final idx = value.round();
                      if (idx < 0 || idx > lastIndex) {
                        return const SizedBox.shrink();
                      }
                      final isEdge = idx == 0 || idx == lastIndex;
                      final isMid = series.length >= 3 && idx == midIndex;
                      if (!isEdge && !isMid) {
                        return const SizedBox.shrink();
                      }
                      return SideTitleWidget(
                        meta: meta,
                        space: 6,
                        fitInside: SideTitleFitInsideData.fromTitleMeta(meta),
                        child: Text(
                          formatChartTimestamp(
                            series[idx].timestamp,
                            multiDay: multiDay,
                          ),
                          maxLines: 1,
                          softWrap: false,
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
              ),
              borderData: FlBorderData(show: false),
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
                  tooltipBorderRadius: BorderRadius.circular(ShiftRadii.small),
                  getTooltipColor: (_) => palette.colors.ink,
                  getTooltipItems: (touchedSpots) {
                    var headerAdded = false;
                    return <LineTooltipItem?>[
                      for (final spot in touchedSpots)
                        () {
                          if (spot.barIndex < 0 ||
                              spot.barIndex >= activeBars.length) {
                            return null;
                          }
                          final bar = activeBars[spot.barIndex];
                          final idx = spot.x.round();
                          final ts = (idx >= 0 && idx < series.length)
                              ? series[idx].timestamp
                              : null;
                          final children = <TextSpan>[];
                          if (!headerAdded && ts != null) {
                            headerAdded = true;
                            children.add(
                              TextSpan(
                                text:
                                    '${formatChartTooltipTimestamp(ts, multiDay: multiDay)}\n',
                                style: ShiftTypography.caption
                                    .toTextStyle(
                                      color: palette.colors.surface.withValues(
                                        alpha: 0.72,
                                      ),
                                      platform: palette.platform,
                                      weightOverride: FontWeight.w600,
                                    )
                                    .copyWith(fontSize: 10),
                              ),
                            );
                          }
                          children.add(
                            TextSpan(
                              text: '${bar.label}: ${formatBitrate(spot.y)}',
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
              lineBarsData: <LineChartBarData>[
                for (final bar in activeBars)
                  LineChartBarData(
                    spots: bar.spots,
                    isCurved: true,
                    preventCurveOverShooting: true,
                    color: bar.color,
                    barWidth: 2,
                    dotData: FlDotData(show: showDots),
                    belowBarData: BarAreaData(
                      show: true,
                      color: bar.color.withValues(alpha: 0.14),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _PortLegendStat extends StatelessWidget {
  const _PortLegendStat({
    super.key,
    required this.color,
    required this.label,
    required this.currentText,
    required this.peakText,
  });

  final Color color;
  final String label;
  final String currentText;
  final String peakText;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Text.rich(
            TextSpan(
              children: <InlineSpan>[
                TextSpan(
                  text: '$label  ',
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                    weightOverride: FontWeight.w600,
                  ),
                ),
                TextSpan(
                  text: currentText,
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                    tabularFigures: true,
                    weightOverride: FontWeight.w600,
                  ),
                ),
                TextSpan(
                  text: ' · peak $peakText',
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                    tabularFigures: true,
                  ),
                ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}
