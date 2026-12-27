import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'explore_models.dart';
import 'traffic_detail_screen.dart';

/// Formats a bit rate in bits/second as separate numeric value and unit parts.
({String value, String unit}) formatBitRateParts(double bitsPerSecond) {
  if (!bitsPerSecond.isFinite || bitsPerSecond <= 0) {
    return (value: '0', unit: 'bit/s');
  }
  if (bitsPerSecond >= 1e9) {
    final g = bitsPerSecond / 1e9;
    return (
      value: g >= 100 ? g.toStringAsFixed(0) : g.toStringAsFixed(2),
      unit: 'Gbit/s',
    );
  }
  if (bitsPerSecond >= 1e6) {
    final m = bitsPerSecond / 1e6;
    return (
      value: m >= 10 ? m.toStringAsFixed(0) : m.toStringAsFixed(1),
      unit: 'Mbit/s',
    );
  }
  if (bitsPerSecond >= 1e3) {
    final k = bitsPerSecond / 1e3;
    return (
      value: k >= 10 ? k.toStringAsFixed(0) : k.toStringAsFixed(1),
      unit: 'kbit/s',
    );
  }
  return (value: bitsPerSecond.toStringAsFixed(0), unit: 'bit/s');
}

/// Formats a bit rate in bits/second (e.g. `3.24 Gbit/s`).
String formatBitRate(double bitsPerSecond) {
  final parts = formatBitRateParts(bitsPerSecond);
  return '${parts.value} ${parts.unit}';
}

/// Formats a `DateTime` as `HH:mm` using local wall-clock presentation.
String formatClockLabel(DateTime time) {
  final local = time.toLocal();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}

String _longRangeLabel(TrafficTimeRange range) => switch (range) {
  TrafficTimeRange.last15m => '15 min',
  TrafficTimeRange.last1h => '1 hour',
  TrafficTimeRange.last6h => '6 hours',
  TrafficTimeRange.last24h => '24 hours',
};

String _headlineVerb(TrafficBreakdownDimension dimension) =>
    switch (dimension) {
      TrafficBreakdownDimension.receiver => 'receives',
      TrafficBreakdownDimension.sender => 'sends',
      TrafficBreakdownDimension.conversation => 'accounts for',
      TrafficBreakdownDimension.application => 'uses',
      TrafficBreakdownDimension.port => 'carries',
      TrafficBreakdownDimension.protocol => 'is',
      TrafficBreakdownDimension.site => 'reports',
    };

/// Full-bleed stacked multi-color area chart shared by Explore and Traffic.
///
/// Renders 4 stacked layers separated by thin crisp canvas strokes:
/// top item (`chart[0]`), 2nd (`chart[1]`), 3rd (`chart[2]`), and others
/// (muted slate grey), optional vertical Y-axis bit-rate ticks with hairline
/// horizontal gridlines, and 3 aligned time labels beneath the plot area.
class TrafficStackedAreaChart extends StatelessWidget {
  const TrafficStackedAreaChart({
    super.key,
    required this.shares,
    this.series = const <TrafficTimePoint>[],
    this.seriesBucket = const Duration(minutes: 1),
    this.peakBitsPerSecond,
    this.height = 128,
    this.leftLabel,
    this.centerLabel,
    this.rightLabel,
    this.yAxisLabel,
    this.muted = false,
  });

  /// Proportional shares `[top1, top2, top3, others]` (values normalized).
  final List<double> shares;
  final List<TrafficTimePoint> series;

  /// Duration each [series] point covers when deriving peak bit rate.
  final Duration seriesBucket;

  /// Optional explicit peak bit/s for the Y-axis top tick.
  final double? peakBitsPerSecond;
  final double height;
  final String? leftLabel;
  final String? centerLabel;
  final String? rightLabel;
  final String? yAxisLabel;
  final bool muted;

  double? _resolvePeakBitsPerSecond() {
    if (muted) return null;
    final explicit = peakBitsPerSecond;
    if (explicit != null && explicit.isFinite && explicit > 0) {
      return explicit;
    }
    if (series.isEmpty) return null;
    final bucketSeconds = math.max(1, seriesBucket.inSeconds);
    final peak = series.fold<double>(
      0.0,
      (acc, p) =>
          math.max(acc, (p.totalBytes.toDouble() * 8.0) / bucketSeconds),
    );
    return peak > 0 ? peak : null;
  }

  double _measureTextWidth(
    BuildContext context,
    String text,
    TextStyle style,
    TextDirection direction,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: direction,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final resolvedPeak = _resolvePeakBitsPerSecond();
    final showYAxisTicks = resolvedPeak != null && resolvedPeak > 0;
    final hasLegacyAxis =
        !showYAxisTicks && yAxisLabel != null && yAxisLabel!.isNotEmpty;
    final hasTimeLabels =
        leftLabel != null || centerLabel != null || rightLabel != null;

    final tickStyle = ShiftTypography.caption
        .toTextStyle(color: palette.colors.muted, platform: palette.platform)
        .copyWith(height: 1.0);

    final topTickLabel = showYAxisTicks ? formatBitRate(resolvedPeak) : null;
    final midTickLabel = showYAxisTicks
        ? formatBitRate(resolvedPeak / 2.0)
        : null;

    const yAxisGap = 8.0;
    double yAxisWidth = 0.0;
    if (showYAxisTicks) {
      final direction = Directionality.of(context);
      final topW = _measureTextWidth(
        context,
        topTickLabel!,
        tickStyle,
        direction,
      );
      final midW = _measureTextWidth(
        context,
        midTickLabel!,
        tickStyle,
        direction,
      );
      final zeroW = _measureTextWidth(context, '0', tickStyle, direction);
      yAxisWidth = math
          .max(48.0, math.max(topW, math.max(midW, zeroW)))
          .ceilToDouble();
    }

    final layerColors = muted
        ? <Color>[
            palette.colors.outline.withValues(alpha: 0.25),
            palette.colors.outline.withValues(alpha: 0.18),
            palette.colors.outline.withValues(alpha: 0.12),
            palette.colors.outline.withValues(alpha: 0.08),
          ]
        : <Color>[
            palette.chart[0],
            palette.chart[1],
            palette.chart[2],
            Color.alphaBlend(
              palette.colors.outline.withValues(alpha: 0.52),
              palette.colors.canvas,
            ),
          ];

    final painter = _StackedAreaPainter(
      shares: shares,
      series: series,
      seriesBucket: seriesBucket,
      peakBitsPerSecond: resolvedPeak,
      showGridlines: showYAxisTicks,
      layerColors: layerColors,
      separatorColor: palette.colors.canvas,
      gridlineColor: palette.colors.outline.withValues(alpha: 0.22),
      baselineColor: palette.colors.outline.withValues(alpha: 0.45),
      muted: muted,
    );

    final timeLabelLeftPadding = showYAxisTicks
        ? ShiftSpacing.side + yAxisWidth + yAxisGap
        : ShiftSpacing.side;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (hasLegacyAxis)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              0,
              ShiftSpacing.side,
              4,
            ),
            child: Text(
              yAxisLabel!,
              style: ShiftTypography.caption.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ),
        if (showYAxisTicks)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
            child: SizedBox(
              height: height,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  SizedBox(
                    width: yAxisWidth,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: <Widget>[
                        Positioned(
                          top: 0,
                          right: 0,
                          child: Text(
                            topTickLabel!,
                            key: const ValueKey<String>(
                              'traffic_chart_y_axis_top',
                            ),
                            maxLines: 1,
                            softWrap: false,
                            style: tickStyle,
                          ),
                        ),
                        Center(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: Text(
                              midTickLabel!,
                              key: const ValueKey<String>(
                                'traffic_chart_y_axis_mid',
                              ),
                              maxLines: 1,
                              softWrap: false,
                              style: tickStyle,
                            ),
                          ),
                        ),
                        Positioned(
                          bottom: 0,
                          right: 0,
                          child: Text(
                            '0',
                            key: const ValueKey<String>(
                              'traffic_chart_y_axis_bottom',
                            ),
                            maxLines: 1,
                            softWrap: false,
                            style: tickStyle,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: yAxisGap),
                  Expanded(child: CustomPaint(painter: painter)),
                ],
              ),
            ),
          )
        else
          SizedBox(
            height: height,
            width: double.infinity,
            child: CustomPaint(painter: painter),
          ),
        if (hasTimeLabels)
          Padding(
            padding: EdgeInsets.fromLTRB(
              timeLabelLeftPadding,
              6,
              ShiftSpacing.side,
              0,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                Text(
                  leftLabel ?? '',
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
                Text(
                  centerLabel ?? '',
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
                Text(
                  rightLabel ?? '',
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _StackedAreaPainter extends CustomPainter {
  _StackedAreaPainter({
    required this.shares,
    required this.series,
    required this.seriesBucket,
    required this.peakBitsPerSecond,
    required this.showGridlines,
    required this.layerColors,
    required this.separatorColor,
    required this.gridlineColor,
    required this.baselineColor,
    required this.muted,
  });

  final List<double> shares;
  final List<TrafficTimePoint> series;
  final Duration seriesBucket;
  final double? peakBitsPerSecond;
  final bool showGridlines;
  final List<Color> layerColors;
  final Color separatorColor;
  final Color gridlineColor;
  final Color baselineColor;
  final bool muted;

  @override
  void paint(Canvas canvas, Size size) {
    final width = size.width;
    final height = size.height;
    if (width <= 0 || height <= 0) return;

    final plotTop = showGridlines ? 6.0 : 4.0;
    final plotBottom = showGridlines ? height - 6.0 : height - 0.5;
    final plotHeight = math.max(1.0, plotBottom - plotTop);

    // Draw subtle horizontal hairline gridlines behind the area fill.
    if (showGridlines) {
      final gridPaint = Paint()
        ..color = gridlineColor
        ..strokeWidth = 0.75;
      final plotMid = (plotTop + plotBottom) / 2.0;
      canvas.drawLine(Offset(0, plotTop), Offset(width, plotTop), gridPaint);
      canvas.drawLine(Offset(0, plotMid), Offset(width, plotMid), gridPaint);
    }

    // Normalize 4 layers: [top0, top1, top2, others].
    final raw = List<double>.generate(
      4,
      (i) => i < shares.length ? math.max(0.0, shares[i]) : 0.0,
    );
    final rawSum = raw.fold<double>(0.0, (a, b) => a + b);
    final normalized = rawSum > 0
        ? raw.map((v) => v / rawSum).toList(growable: false)
        : const <double>[0.30, 0.24, 0.14, 0.32];

    // Build total envelope samples normalized to [0..1].
    final List<double> envelope;
    if (series.length >= 2) {
      final bucketSeconds = math.max(1, seriesBucket.inSeconds);
      final peak = peakBitsPerSecond != null && peakBitsPerSecond! > 0
          ? peakBitsPerSecond!
          : series.fold<double>(
              1.0,
              (acc, p) => math.max(
                acc,
                (p.totalBytes.toDouble() * 8.0) / bucketSeconds,
              ),
            );
      envelope = series
          .map(
            (p) => (((p.totalBytes.toDouble() * 8.0) / bucketSeconds) / peak)
                .clamp(0.0, 1.0),
          )
          .toList(growable: false);
    } else if (muted) {
      envelope = List<double>.generate(28, (_) => 0.35);
    } else {
      // Smooth proportional band profile when aggregate series is unavailable.
      envelope = List<double>.generate(36, (i) {
        final t = i / 35.0;
        final wave =
            0.78 +
            0.05 * math.sin(t * math.pi * 3.1) +
            0.03 * math.cos(t * math.pi * 6.7);
        return wave.clamp(0.65, 0.92);
      });
    }

    final count = envelope.length;
    final stepX = count > 1 ? width / (count - 1) : width;

    // Compute cumulative heights from bottom (others = 3) up to top (top0 = 0).
    // Draw from bottom-most cumulative curve down so upper layers stack cleanly.
    final cumFractions = List<List<double>>.generate(
      4,
      (_) => List<double>.filled(count, 0.0),
    );
    for (var i = 0; i < count; i++) {
      final t = count > 1 ? i / (count - 1) : 0.0;
      final totalH = envelope[i] * plotHeight;
      final w0 = normalized[0] * (1.0 + 0.07 * math.sin(t * 7.2));
      final w1 = normalized[1] * (1.0 + 0.09 * math.cos(t * 5.8 + 0.6));
      final w2 = normalized[2] * (1.0 + 0.06 * math.sin(t * 9.1 + 1.4));
      final w3 = normalized[3] * (1.0 + 0.04 * math.cos(t * 4.5));
      final wSum = math.max(1e-6, w0 + w1 + w2 + w3);

      // Stack order from baseline: others (3), rank2 (2), rank1 (1), rank0 (0).
      final h3 = totalH * (w3 / wSum);
      final h2 = totalH * (w2 / wSum);
      final h1 = totalH * (w1 / wSum);
      final h0 = totalH * (w0 / wSum);

      cumFractions[3][i] = h3;
      cumFractions[2][i] = h3 + h2;
      cumFractions[1][i] = h3 + h2 + h1;
      cumFractions[0][i] = h3 + h2 + h1 + h0;
    }

    // Paint from highest total (index 0) down to baseline band (index 3).
    final separatorPaint = Paint()
      ..color = separatorColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeJoin = StrokeJoin.round;

    for (var layer = 0; layer < 4; layer++) {
      final yTop = cumFractions[layer];
      final yBottom = layer < 3 ? cumFractions[layer + 1] : null;
      final fillPath = Path();
      fillPath.moveTo(0, plotBottom - yTop[0]);
      for (var i = 1; i < count; i++) {
        fillPath.lineTo(i * stepX, plotBottom - yTop[i]);
      }
      if (yBottom != null) {
        for (var i = count - 1; i >= 0; i--) {
          fillPath.lineTo(i * stepX, plotBottom - yBottom[i]);
        }
      } else {
        fillPath.lineTo(width, plotBottom);
        fillPath.lineTo(0, plotBottom);
      }
      fillPath.close();

      canvas.drawPath(fillPath, Paint()..color = layerColors[layer]);

      if (layer > 0) {
        final linePath = Path()..moveTo(0, plotBottom - yTop[0]);
        for (var i = 1; i < count; i++) {
          linePath.lineTo(i * stepX, plotBottom - yTop[i]);
        }
        canvas.drawPath(linePath, separatorPaint);
      }
    }

    // Crisp bottom baseline.
    canvas.drawLine(
      Offset(0, plotBottom),
      Offset(width, plotBottom),
      Paint()
        ..color = baselineColor
        ..strokeWidth = 1,
    );
  }

  @override
  bool shouldRepaint(covariant _StackedAreaPainter oldDelegate) =>
      oldDelegate.shares != shares ||
      oldDelegate.series != series ||
      oldDelegate.seriesBucket != seriesBucket ||
      oldDelegate.peakBitsPerSecond != peakBitsPerSecond ||
      oldDelegate.showGridlines != showGridlines ||
      oldDelegate.muted != muted ||
      oldDelegate.separatorColor != separatorColor ||
      oldDelegate.gridlineColor != gridlineColor ||
      oldDelegate.baselineColor != baselineColor;
}

/// StarRocks flow breakdown screen (`in:flows`).
///
/// Rules:
/// - Shows [ShiftNoStarRocksView] immediately when StarRocks is absent.
/// - Time window always ends at the last whole minute.
/// - Split chips: Receiver, Sender, Conversation, Application, Port, Protocol, Site.
/// - Top-10 horizontal bars; top 3 openable bars get Shift chart colors `0..2`.
/// - `"All others"` row appears ONLY when `serverHitLimit == true`.
/// - Yesterday comparison shows `"Much like yesterday"` when `|delta| < 5%`.
/// - Timeout error offers BOTH `Try again` AND `Shorter time`.
class TrafficScreen extends StatefulWidget {
  const TrafficScreen({
    super.key,
    this.starRocksRequired = false,
    this.dataSource,
    this.initialBreakdown,
    this.clock,
    this.onShareGuide,
  });

  final bool starRocksRequired;
  final TrafficDataSource? dataSource;
  final TrafficBreakdown? initialBreakdown;
  final DateTime Function()? clock;
  final VoidCallback? onShareGuide;

  @override
  State<TrafficScreen> createState() => _TrafficScreenState();
}

class _TrafficScreenState extends State<TrafficScreen> {
  TrafficBreakdownDimension _dimension = TrafficBreakdownDimension.receiver;
  TrafficTimeRange _range = TrafficTimeRange.last1h;
  int _loadGeneration = 0;
  TrafficBreakdown? _breakdown;
  bool _loading = false;
  bool _timedOut = false;
  bool _starRocksMissing = false;
  bool _compareExpanded = false;
  String? _error;

  DateTime get _now => (widget.clock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    _starRocksMissing = widget.starRocksRequired;
    _breakdown = widget.initialBreakdown;
    if (_breakdown is ExtendedTrafficBreakdown) {
      final dim = (_breakdown as ExtendedTrafficBreakdown).dimension;
      if (dim != null) _dimension = dim;
    } else if (_breakdown != null) {
      _dimension = TrafficBreakdownDimension.fromSplit(_breakdown!.split);
    }
    if (!_starRocksMissing && _breakdown == null && widget.dataSource != null) {
      _loadBreakdown();
    }
  }

  Future<void> _loadBreakdown({bool forceRefresh = false}) async {
    final source = widget.dataSource;
    if (source == null || _starRocksMissing) return;
    final generation = ++_loadGeneration;
    setState(() {
      _loading = true;
      _timedOut = false;
      _error = null;
    });
    try {
      final TrafficBreakdown result;
      if (source is SrqlTrafficDataSource) {
        result = await source.loadDimensionBreakdown(
          dimension: _dimension,
          range: _range,
          now: _now,
          forceRefresh: forceRefresh,
          onRevalidated: (fresh) {
            if (!mounted || generation != _loadGeneration) return;
            setState(() => _breakdown = fresh);
          },
          onStarRocksRequired: () {
            if (!mounted || generation != _loadGeneration) return;
            setState(() {
              _breakdown = null;
              _starRocksMissing = true;
            });
          },
        );
      } else {
        result = await source.loadBreakdown(
          split: _dimension.coarseSplit,
          range: _range,
          now: _now,
        );
      }
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _breakdown = result;
        _loading = false;
      });
    } on TrafficStarRocksRequiredException {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _loading = false;
        _breakdown = null;
        _starRocksMissing = true;
      });
    } on TrafficTimeoutException {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _loading = false;
        _timedOut = true;
      });
    } catch (err) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _loading = false;
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  void _tryShorterTime() {
    final shorter = _range.shorter;
    if (shorter == null) {
      _loadBreakdown();
      return;
    }
    setState(() => _range = shorter);
    _loadBreakdown();
  }

  void _openDetail(TrafficBreakdown breakdown, TrafficBarItem item) {
    if (!item.openable || item.isAllOthers) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TrafficDetailScreen(
          title: item.label,
          windowStart: breakdown.windowStart,
          windowEnd: breakdown.windowEnd,
          range: _range,
          filterClause: item.filterClause,
          dataSource: widget.dataSource,
        ),
      ),
    );
  }

  void _showDoubleCountInfo() {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('How traffic is counted'),
        content: const Text(
          'Each flow exporter reports traffic it sees. When the same flow '
          'crosses two reporting routers, both report it.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  void _showMoreMenu() {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const SizedBox(height: ShiftSpacing.small),
            ListTile(
              leading: const Icon(Icons.refresh_rounded),
              title: const Text('Refresh traffic'),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _loadBreakdown(forceRefresh: true);
              },
            ),
            ListTile(
              leading: const Icon(Icons.info_outline_rounded),
              title: const Text('How traffic is counted'),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _showDoubleCountInfo();
              },
            ),
            if (widget.onShareGuide != null)
              ListTile(
                leading: const Icon(Icons.ios_share_rounded),
                title: const Text('Share setup guide'),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  widget.onShareGuide!();
                },
              ),
            const SizedBox(height: ShiftSpacing.small),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final canPop = Navigator.of(context).canPop();

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Row(
                children: <Widget>[
                  if (canPop) ...<Widget>[
                    ShiftCircleButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: 'Back',
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: ShiftSpacing.medium),
                  ],
                  Expanded(
                    child: Text(
                      'Traffic',
                      style: ShiftTypography.heading.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                  ),
                  ShiftCircleButton(
                    icon: Icons.more_horiz_rounded,
                    tooltip: 'More options',
                    onPressed: _showMoreMenu,
                  ),
                ],
              ),
            ),
            Expanded(
              child: _starRocksMissing
                  ? ShiftNoStarRocksView(onShareGuide: widget.onShareGuide)
                  : _buildBody(palette),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRangePicker(ShiftPalette palette) {
    return PopupMenuButton<TrafficTimeRange>(
      initialValue: _range,
      onSelected: (next) {
        setState(() => _range = next);
        _loadBreakdown();
      },
      itemBuilder: (_) => <PopupMenuEntry<TrafficTimeRange>>[
        for (final r in TrafficTimeRange.values)
          PopupMenuItem<TrafficTimeRange>(
            key: ValueKey<String>('traffic_range_${r.label}'),
            value: r,
            child: Text(_longRangeLabel(r)),
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              _longRangeLabel(_range),
              style: ShiftTypography.label
                  .toTextStyle(
                    color: palette.colors.brand,
                    platform: palette.platform,
                  )
                  .copyWith(fontWeight: FontWeight.w600),
            ),
            Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 18,
              color: palette.colors.brand,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(ShiftPalette palette) {
    if (_loading) {
      return ListView.separated(
        padding: const EdgeInsets.all(ShiftSpacing.side),
        itemCount: 6,
        separatorBuilder: (_, _) => const SizedBox(height: ShiftSpacing.medium),
        itemBuilder: (_, _) => ShiftSkeleton.block(height: 44),
      );
    }
    if (_timedOut) {
      return Center(
        key: const ValueKey<String>('traffic_timeout_view'),
        child: Padding(
          padding: const EdgeInsets.all(ShiftSpacing.large),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.hourglass_empty_rounded,
                size: 32,
                color: palette.colors.muted,
              ),
              const SizedBox(height: ShiftSpacing.medium),
              Text(
                'Traffic took too long to load',
                textAlign: TextAlign.center,
                style: ShiftTypography.title.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: ShiftSpacing.small),
              Text(
                'Try again or look at a shorter time window.',
                textAlign: TextAlign.center,
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: ShiftSpacing.large),
              Wrap(
                spacing: ShiftSpacing.betweenButtons,
                runSpacing: ShiftSpacing.small,
                alignment: WrapAlignment.center,
                children: <Widget>[
                  FilledButton(
                    key: const ValueKey<String>('traffic_try_again_button'),
                    onPressed: () => _loadBreakdown(forceRefresh: true),
                    child: const Text('Try again'),
                  ),
                  if (_range.shorter != null)
                    OutlinedButton(
                      key: const ValueKey<String>(
                        'traffic_shorter_time_button',
                      ),
                      onPressed: _tryShorterTime,
                      child: const Text('Shorter time'),
                    ),
                ],
              ),
            ],
          ),
        ),
      );
    }
    if (_error != null) {
      return ShiftErrorView(
        message: _error!,
        onRetry: () => _loadBreakdown(forceRefresh: true),
      );
    }

    final breakdown = _breakdown;
    if (breakdown == null || breakdown.visibleBars.isEmpty) {
      return Column(
        children: <Widget>[
          _SplitChipStrip(
            selected: _dimension,
            onSelected: (next) {
              setState(() => _dimension = next);
              _loadBreakdown();
            },
          ),
          Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: ShiftSpacing.side,
              ),
              child: _buildRangePicker(palette),
            ),
          ),
          const Expanded(
            child: ShiftEmptyView(
              icon: Icons.swap_horiz_rounded,
              title: 'No flow data for this window',
              message: 'Try a longer time range or switch splits.',
            ),
          ),
        ],
      );
    }

    final ext = breakdown is ExtendedTrafficBreakdown ? breakdown : null;
    final bars = breakdown.visibleBars;
    final total = breakdown.totalBytes;
    final windowSeconds = math.max(
      1,
      breakdown.windowEnd.difference(breakdown.windowStart).inSeconds,
    );
    final avgBps = (total.toDouble() * 8.0) / windowSeconds;
    final avgParts = formatBitRateParts(avgBps);
    final seriesBucket = ext?.seriesBucket ?? Duration(seconds: windowSeconds);
    final hasPositiveSeries =
        ext != null && ext.series.any((p) => p.totalBytes > BigInt.zero);
    final peakBps = hasPositiveSeries
        ? ext.series.fold<double>(
            0.0,
            (acc, p) => math.max(
              acc,
              (p.totalBytes.toDouble() * 8.0) /
                  math.max(1, seriesBucket.inSeconds),
            ),
          )
        : (total > BigInt.zero ? avgBps : 0.0);
    final yAxisLabel = peakBps > 0 ? formatBitRate(peakBps) : null;

    final topItem = bars.first;
    final topSharePct = total > BigInt.zero
        ? ((topItem.bytes.toDouble() / total.toDouble()) * 100.0).round()
        : 0;
    final maxBytes = bars.fold<BigInt>(
      BigInt.one,
      (acc, item) => item.bytes > acc ? item.bytes : acc,
    );
    final comparison = yesterdayComparisonLabel(
      breakdown.totalBytes,
      breakdown.yesterdayBytes,
    );
    final midpoint = breakdown.windowStart.add(
      Duration(seconds: windowSeconds ~/ 2),
    );
    final shares = _sharesForBars(bars, total);
    final routerNote = ext?.exporterCount != null && ext!.exporterCount! > 0
        ? '${ext.exporterCount} router${ext.exporterCount == 1 ? '' : 's'} report. What two see counts twice.'
        : 'What two routers see counts twice.';

    final mutedBarColor = Color.alphaBlend(
      palette.colors.outline.withValues(alpha: 0.55),
      palette.colors.canvas,
    );
    final barColors = <Color>[];
    var openableColoredCount = 0;
    for (final item in bars) {
      if (item.openable && !item.isAllOthers && openableColoredCount < 3) {
        barColors.add(palette.chart[openableColoredCount]);
        openableColoredCount++;
      } else {
        barColors.add(mutedBarColor);
      }
    }

    return RefreshIndicator(
      onRefresh: () => _loadBreakdown(forceRefresh: true),
      child: ListView(
        key: const ValueKey<String>('traffic_breakdown_list'),
        padding: EdgeInsets.only(
          bottom: 96 + MediaQuery.paddingOf(context).bottom,
        ),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              ShiftSpacing.xsmall,
              ShiftSpacing.side,
              0,
            ),
            child: Text(
              '${topItem.label} ${_headlineVerb(_dimension)} $topSharePct% of reported traffic',
              style: ShiftTypography.narrow.alertTitle.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              ShiftSpacing.small,
              ShiftSpacing.side,
              ShiftSpacing.medium,
            ),
            child: Row(
              children: <Widget>[
                Flexible(
                  child: Text(
                    routerNote,
                    style: ShiftTypography.detail.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: _showDoubleCountInfo,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      Icons.info_outline_rounded,
                      size: 16,
                      color: palette.colors.brand,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      RichText(
                        key: const ValueKey<String>('traffic_total_bytes'),
                        text: TextSpan(
                          children: <InlineSpan>[
                            TextSpan(
                              text: avgParts.value,
                              style: ShiftTypography.narrow.number.toTextStyle(
                                color: palette.colors.ink,
                                platform: palette.platform,
                              ),
                            ),
                            TextSpan(
                              text: ' ${avgParts.unit}',
                              style: ShiftTypography.label
                                  .toTextStyle(
                                    color: palette.colors.ink,
                                    platform: palette.platform,
                                  )
                                  .copyWith(fontWeight: FontWeight.w700),
                            ),
                            TextSpan(
                              text: '  average',
                              style: ShiftTypography.detail.toTextStyle(
                                color: palette.colors.muted,
                                platform: palette.platform,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (comparison != null) ...<Widget>[
                        const SizedBox(height: 2),
                        Text(
                          comparison,
                          key: const ValueKey<String>(
                            'traffic_yesterday_comparison',
                          ),
                          style: ShiftTypography.caption.toTextStyle(
                            color: _compareExpanded
                                ? palette.colors.brand
                                : palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (breakdown.yesterdayBytes != null)
                  TextButton(
                    onPressed: () {
                      setState(() => _compareExpanded = !_compareExpanded);
                    },
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 36),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    child: Text(
                      'Compare',
                      style: ShiftTypography.label
                          .toTextStyle(
                            color: palette.colors.brand,
                            platform: palette.platform,
                          )
                          .copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                _buildRangePicker(palette),
              ],
            ),
          ),
          if (_compareExpanded && breakdown.yesterdayBytes != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: ShiftSpacing.medium,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: palette.colors.surface,
                  borderRadius: BorderRadius.circular(ShiftRadii.control),
                  border: Border.all(color: palette.colors.line),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: <Widget>[
                    Text(
                      'Yesterday same window',
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                    Text(
                      formatBytes(breakdown.yesterdayBytes!),
                      style: ShiftTypography.narrow.rowFigure.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: ShiftSpacing.small),
          TrafficStackedAreaChart(
            shares: shares,
            series: ext?.series ?? const <TrafficTimePoint>[],
            seriesBucket: seriesBucket,
            peakBitsPerSecond: hasPositiveSeries
                ? null
                : (total > BigInt.zero ? avgBps : null),
            height: 128,
            yAxisLabel: yAxisLabel,
            leftLabel: formatClockLabel(breakdown.windowStart),
            centerLabel: formatClockLabel(midpoint),
            rightLabel: formatClockLabel(breakdown.windowEnd),
          ),
          const SizedBox(height: ShiftSpacing.medium),
          _SplitChipStrip(
            selected: _dimension,
            onSelected: (next) {
              setState(() => _dimension = next);
              _loadBreakdown();
            },
          ),
          const SizedBox(height: ShiftSpacing.small),
          for (var i = 0; i < bars.length; i++) ...<Widget>[
            Builder(
              builder: (context) {
                final item = bars[i];
                final barColor = barColors[i];
                final fraction = (item.bytes.toDouble() / maxBytes.toDouble())
                    .clamp(0.0, 1.0);
                final itemBps = (item.bytes.toDouble() * 8.0) / windowSeconds;
                final sharePct = total > BigInt.zero
                    ? ((item.bytes.toDouble() / total.toDouble()) * 100.0)
                          .round()
                    : 0;
                return _TrafficBarRow(
                  item: item,
                  fraction: fraction,
                  barColor: barColor,
                  rateParts: formatBitRateParts(itemBps),
                  sharePct: sharePct,
                  onTap: item.openable && !item.isAllOthers
                      ? () => _openDetail(breakdown, item)
                      : null,
                );
              },
            ),
            if (i < bars.length - 1) const ShiftHairlineDivider(),
          ],
        ],
      ),
    );
  }

  List<double> _sharesForBars(List<TrafficBarItem> bars, BigInt total) {
    if (total <= BigInt.zero || bars.isEmpty) {
      return const <double>[0.30, 0.24, 0.14, 0.32];
    }
    final t = total.toDouble();
    final s0 = bars.isNotEmpty ? (bars[0].bytes.toDouble() / t) : 0.0;
    final s1 = bars.length > 1 ? (bars[1].bytes.toDouble() / t) : 0.0;
    final s2 = bars.length > 2 ? (bars[2].bytes.toDouble() / t) : 0.0;
    final rest = math.max(0.0, 1.0 - s0 - s1 - s2);
    return <double>[s0, s1, s2, rest];
  }
}

class _TrafficBarRow extends StatelessWidget {
  const _TrafficBarRow({
    required this.item,
    required this.fraction,
    required this.barColor,
    required this.rateParts,
    required this.sharePct,
    this.onTap,
  });

  final TrafficBarItem item;
  final double fraction;
  final Color barColor;
  final ({String value, String unit}) rateParts;
  final int sharePct;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final content = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: ShiftSpacing.side,
        vertical: 14,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            flex: 5,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  item.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ShiftTypography.body
                      .toTextStyle(
                        color: item.isAllOthers
                            ? palette.colors.muted
                            : palette.colors.ink,
                        platform: palette.platform,
                      )
                      .copyWith(fontWeight: FontWeight.w600),
                ),
                if (item.subtitle != null &&
                    item.subtitle!.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  MiddleEllipsisText(
                    item.subtitle!,
                    style: ShiftTypography.detail.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: ShiftSpacing.small),
          Expanded(
            flex: 3,
            child: SizedBox(
              height: 14,
              child: Stack(
                alignment: Alignment.centerLeft,
                children: <Widget>[
                  Container(height: 1.5, color: palette.colors.line),
                  FractionallySizedBox(
                    widthFactor: math.max(0.06, fraction),
                    child: Container(
                      key: ValueKey<String>('traffic_bar_color_${item.id}'),
                      height: 13,
                      decoration: BoxDecoration(
                        color: barColor,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: ShiftSpacing.small),
          SizedBox(
            width: 82,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                RichText(
                  maxLines: 1,
                  text: TextSpan(
                    children: <InlineSpan>[
                      TextSpan(
                        text: rateParts.value,
                        style: ShiftTypography.narrow.rowFigure.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                      TextSpan(
                        text: ' ${rateParts.unit}',
                        style: ShiftTypography.caption
                            .toTextStyle(
                              color: palette.colors.ink,
                              platform: palette.platform,
                            )
                            .copyWith(fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '$sharePct%',
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );

    if (onTap == null) return content;
    return InkWell(
      key: ValueKey<String>('traffic_bar_${item.id}'),
      onTap: onTap,
      child: content,
    );
  }
}

class _SplitChipStrip extends StatelessWidget {
  const _SplitChipStrip({required this.selected, required this.onSelected});

  final TrafficBreakdownDimension selected;
  final ValueChanged<TrafficBreakdownDimension> onSelected;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      child: Row(
        children: <Widget>[
          for (
            var i = 0;
            i < TrafficBreakdownDimension.values.length;
            i++
          ) ...<Widget>[
            if (i > 0) const SizedBox(width: ShiftSpacing.small),
            _SplitPill(
              dimension: TrafficBreakdownDimension.values[i],
              active: TrafficBreakdownDimension.values[i] == selected,
              palette: palette,
              onTap: () => onSelected(TrafficBreakdownDimension.values[i]),
            ),
          ],
        ],
      ),
    );
  }
}

class _SplitPill extends StatelessWidget {
  const _SplitPill({
    required this.dimension,
    required this.active,
    required this.palette,
    required this.onTap,
  });

  final TrafficBreakdownDimension dimension;
  final bool active;
  final ShiftPalette palette;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: active ? palette.colors.surface : palette.colors.subtle,
      shape: StadiumBorder(
        side: active
            ? BorderSide(color: palette.colors.ink, width: 1.5)
            : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey<String>('traffic_split_${dimension.label}'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
          child: Text(
            dimension.label,
            style: ShiftTypography.label
                .toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                )
                .copyWith(
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                ),
          ),
        ),
      ),
    );
  }
}
