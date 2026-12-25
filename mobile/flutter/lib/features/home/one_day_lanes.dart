import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

import 'home_state_model.dart';

/// Optional top traffic area series displayed seamlessly above the 24h status
/// lanes so all bands share one aligned x-axis.
class TrafficLaneData {
  const TrafficLaneData({
    required this.headline,
    required this.value,
    required this.unit,
    required this.points,
    this.topSenderLabel,
    this.referenceLabel,
  });

  factory TrafficLaneData.fromSummary(HomeTrafficSummary summary) {
    return TrafficLaneData(
      headline: summary.headline,
      value: summary.value,
      unit: summary.unit,
      points: summary.points,
      topSenderLabel: summary.topSenderLabel,
      referenceLabel: summary.referenceLabel,
    );
  }

  final String headline;
  final String value;
  final String unit;
  final List<double> points;
  final String? topSenderLabel;
  final String? referenceLabel;
}

/// Full-bleed, hairline-separated 24-hour status lanes with optional aligned
/// traffic area chart and a shared x-axis ending at `"now"`.
///
/// Exposed as a single semantic element when non-interactive, or as individual
/// accessible buttons when tap callbacks are provided.
class OneDayLanes extends StatelessWidget {
  const OneDayLanes({
    super.key,
    required this.lanes,
    this.traffic,
    this.referenceTime,
    this.onTapTraffic,
    this.onTapLane,
  });

  static const double nowRightInset = 20.0;

  final List<OneDayLaneData> lanes;
  final TrafficLaneData? traffic;
  final DateTime? referenceTime;
  final VoidCallback? onTapTraffic;
  final ValueChanged<String>? onTapLane;

  String _buildSemanticSummary() {
    final parts = <String>[
      if (traffic != null)
        '${traffic!.headline}: ${traffic!.value} ${traffic!.unit}',
      for (final lane in lanes) '${lane.label}: ${lane.summary}',
    ];
    if (parts.isEmpty) return 'Last 24 hours timeline unavailable.';
    return 'Last 24 hours. ${parts.join('. ')}.';
  }

  List<String> _axisTicks() {
    final now = referenceTime;
    if (now == null) {
      return const <String>['18h', '12h', '6h'];
    }
    String hourTick(Duration back) {
      final t = now.toLocal().subtract(back);
      final hh = t.hour.toString().padLeft(2, '0');
      return '$hh:00';
    }

    return <String>[
      hourTick(const Duration(hours: 18)),
      hourTick(const Duration(hours: 12)),
      hourTick(const Duration(hours: 6)),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    if (lanes.isEmpty && traffic == null) return const SizedBox.shrink();
    final ticks = _axisTicks();

    final hasInteractiveBand = onTapTraffic != null || onTapLane != null;
    final content = Container(
      key: const ValueKey<String>('one_day_lanes'),
      decoration: BoxDecoration(
        color: palette.colors.canvas,
        border: Border(
          bottom: BorderSide(color: palette.colors.line, width: 1),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (traffic != null && traffic!.points.length >= 2)
            _TrafficBand(traffic: traffic!, onTap: onTapTraffic),
          for (var i = 0; i < lanes.length; i++) ...<Widget>[
            Divider(height: 1, thickness: 1, color: palette.colors.line),
            _LaneBand(
              lane: lanes[i],
              onTap: onTapLane == null
                  ? null
                  : () => onTapLane!(lanes[i].label),
            ),
          ],
          Divider(height: 1, thickness: 1, color: palette.colors.line),
          ExcludeSemantics(
            excluding: hasInteractiveBand,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                4,
                nowRightInset,
                6,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: <Widget>[
                  const SizedBox(width: 24),
                  for (final tick in ticks)
                    Text(
                      tick,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  Text(
                    'now',
                    key: const ValueKey<String>('one_day_lanes_now_label'),
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                      weightOverride: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );

    if (hasInteractiveBand) {
      return Semantics(container: true, label: 'Last 24 hours', child: content);
    }

    return Semantics(
      label: _buildSemanticSummary(),
      child: ExcludeSemantics(child: content),
    );
  }
}

class _TrafficBand extends StatelessWidget {
  const _TrafficBand({required this.traffic, this.onTap});

  final TrafficLaneData traffic;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final lineColor = palette.chart[0];

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            6,
            ShiftSpacing.side,
            2,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      traffic.headline,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text.rich(
                      TextSpan(
                        children: <InlineSpan>[
                          TextSpan(
                            text: traffic.value,
                            style: ShiftTypography.narrow.dayFigure.toTextStyle(
                              color: palette.colors.ink,
                              platform: palette.platform,
                            ),
                          ),
                          const TextSpan(text: ' '),
                          TextSpan(
                            text: traffic.unit,
                            style: ShiftTypography.label.toTextStyle(
                              color: palette.colors.ink,
                              platform: palette.platform,
                              weightOverride: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              if (traffic.topSenderLabel != null)
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: <Widget>[
                      Text(
                        'Top sender, last hour',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        traffic.topSenderLabel!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.label.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                          weightOverride: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        SizedBox(
          height: 68,
          width: double.infinity,
          child: Stack(
            children: <Widget>[
              Positioned.fill(
                child: CustomPaint(
                  painter: _TrafficAreaPainter(
                    points: traffic.points,
                    lineColor: lineColor,
                    fillColor: lineColor.withValues(alpha: 0.22),
                    gridColor: palette.colors.line.withValues(alpha: 0.45),
                  ),
                ),
              ),
              if (traffic.referenceLabel != null)
                Positioned(
                  left: ShiftSpacing.side,
                  top: 8,
                  child: Text(
                    traffic.referenceLabel!,
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );

    if (onTap == null) {
      return KeyedSubtree(
        key: const ValueKey<String>('one_day_lanes_traffic_band'),
        child: body,
      );
    }

    final semanticLabel = traffic.topSenderLabel != null
        ? '${traffic.headline}: ${traffic.value} ${traffic.unit}. Top sender, last hour: ${traffic.topSenderLabel}'
        : '${traffic.headline}: ${traffic.value} ${traffic.unit}';
    return Semantics(
      button: true,
      label: semanticLabel,
      child: ExcludeSemantics(
        child: InkWell(
          key: const ValueKey<String>('one_day_lanes_traffic_band'),
          onTap: onTap,
          splashColor: palette.colors.selected,
          highlightColor: palette.colors.selected,
          child: body,
        ),
      ),
    );
  }
}

class _TrafficAreaPainter extends CustomPainter {
  const _TrafficAreaPainter({
    required this.points,
    required this.lineColor,
    required this.fillColor,
    required this.gridColor,
  });

  final List<double> points;
  final Color lineColor;
  final Color fillColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2 || !size.width.isFinite || size.width < 1) return;
    final values = [for (final p in points) p.isFinite ? p : 0.0];
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.75;
    for (var i = 1; i <= 3; i++) {
      final gx = size.width * (i / 4);
      canvas.drawLine(Offset(gx, 0), Offset(gx, size.height), gridPaint);
    }

    final maxVal = values.reduce(math.max);
    final headroom = maxVal * 1.18;
    final safeMax = maxVal <= 0 ? 1.0 : (headroom.isFinite ? headroom : maxVal);
    final drawWidth = math.max(1.0, size.width - OneDayLanes.nowRightInset);
    final step = drawWidth / (values.length - 1);

    final linePath = Path();
    final fillPath = Path();
    var lastOffset = Offset.zero;

    for (var i = 0; i < values.length; i++) {
      final x = i * step;
      final normalized = (values[i] / safeMax).clamp(0.0, 1.0);
      final y = size.height - (normalized * (size.height - 10));
      final pt = Offset(x, y);
      if (i == 0) {
        linePath.moveTo(x, y);
        fillPath.moveTo(x, size.height);
        fillPath.lineTo(x, y);
      } else {
        linePath.lineTo(x, y);
        fillPath.lineTo(x, y);
      }
      lastOffset = pt;
    }

    fillPath
      ..lineTo(lastOffset.dx, size.height)
      ..close();

    canvas.drawPath(fillPath, Paint()..color = fillColor);
    canvas.drawPath(
      linePath,
      Paint()
        ..color = lineColor
        ..strokeWidth = 2.2
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.drawCircle(lastOffset, 3.5, Paint()..color = lineColor);
  }

  @override
  bool shouldRepaint(covariant _TrafficAreaPainter oldDelegate) {
    return oldDelegate.points != points ||
        oldDelegate.lineColor != lineColor ||
        oldDelegate.fillColor != fillColor;
  }
}

class _LaneBand extends StatelessWidget {
  const _LaneBand({required this.lane, this.onTap});

  final OneDayLaneData lane;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final lower = lane.label.toLowerCase();
    final isOutage = lower.contains('outage');
    final isError = lower.contains('error') || lower.contains('log');
    final parts = lane.summary.trim().split(' ');
    final leadingNum = parts.isNotEmpty && int.tryParse(parts.first) != null
        ? parts.first
        : null;
    final restSummary = leadingNum != null ? parts.skip(1).join(' ') : '';
    final bandKey = ValueKey<String>(
      'one_day_lane_${lower.replaceAll(' ', '_')}',
    );

    final body = SizedBox(
      height: 38,
      width: double.infinity,
      child: Stack(
        children: <Widget>[
          Positioned.fill(
            child: CustomPaint(
              painter: _LaneHistogramPainter(
                segments: lane.segments,
                isOutage: isOutage,
                isError: isError,
                warningColor: palette.status.warning.fill,
                criticalColor: palette.status.critical.fill,
                neutralBlockColor: palette.colors.muted.withValues(alpha: 0.85),
                gridColor: palette.colors.line.withValues(alpha: 0.45),
              ),
            ),
          ),
          Positioned(
            left: ShiftSpacing.side,
            right: ShiftSpacing.side,
            top: 4,
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    lane.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.label.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                      weightOverride: FontWeight.w700,
                    ),
                  ),
                ),
                if (leadingNum != null)
                  Flexible(
                    child: Text.rich(
                      TextSpan(
                        children: <InlineSpan>[
                          TextSpan(
                            text: leadingNum,
                            style: ShiftTypography.label.toTextStyle(
                              color: palette.colors.ink,
                              platform: palette.platform,
                              weightOverride: FontWeight.w700,
                            ),
                          ),
                          if (restSummary.isNotEmpty) ...<InlineSpan>[
                            const TextSpan(text: ' '),
                            TextSpan(
                              text: restSummary,
                              style: ShiftTypography.detail.toTextStyle(
                                color: palette.colors.muted,
                                platform: palette.platform,
                              ),
                            ),
                          ],
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  )
                else
                  Flexible(
                    child: Text(
                      lane.summary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );

    final bgColor = palette.colors.surface.withValues(alpha: 0.55);
    if (onTap == null) {
      return Container(key: bandKey, color: bgColor, child: body);
    }

    return Semantics(
      button: true,
      label: '${lane.label}: ${lane.summary}',
      child: ExcludeSemantics(
        child: Ink(
          color: bgColor,
          child: InkWell(
            key: bandKey,
            onTap: onTap,
            splashColor: palette.colors.selected,
            highlightColor: palette.colors.selected,
            child: body,
          ),
        ),
      ),
    );
  }
}

class _LaneHistogramPainter extends CustomPainter {
  const _LaneHistogramPainter({
    required this.segments,
    required this.isOutage,
    required this.isError,
    required this.warningColor,
    required this.criticalColor,
    required this.neutralBlockColor,
    required this.gridColor,
  });

  final List<LaneSegmentStatus> segments;
  final bool isOutage;
  final bool isError;
  final Color warningColor;
  final Color criticalColor;
  final Color neutralBlockColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.75;
    for (var i = 1; i <= 3; i++) {
      final gx = size.width * (i / 4);
      canvas.drawLine(Offset(gx, 0), Offset(gx, size.height), gridPaint);
    }

    if (segments.isEmpty || !size.width.isFinite || size.width < 1) return;

    final count = segments.length;
    final usable = math.max(1.0, size.width - OneDayLanes.nowRightInset);
    final step = usable / count;
    final gap = math.min(2.5, step / 4);
    final segW = step - gap;
    final isNeutral = isOutage || isError;

    for (var i = 0; i < count; i++) {
      final status = segments[i];
      if (status != LaneSegmentStatus.warning &&
          status != LaneSegmentStatus.critical) {
        continue;
      }

      final left = i * step;
      final paint = Paint()
        ..color = isNeutral
            ? neutralBlockColor
            : (status == LaneSegmentStatus.critical
                  ? criticalColor
                  : warningColor);

      if (!isNeutral) {
        // Sleek horizontal alert pills resting on the bottom baseline.
        if (status == LaneSegmentStatus.critical) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(left, size.height - 4.0, segW, 2.5),
              const Radius.circular(1.5),
            ),
            paint,
          );
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(left, size.height - 8.0, segW, 2.5),
              const Radius.circular(1.5),
            ),
            paint,
          );
        } else {
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(left, size.height - 4.5, segW, 3.0),
              const Radius.circular(1.5),
            ),
            paint,
          );
        }
      } else {
        // Crisp short horizontal ticks for outages and log errors.
        final h = status == LaneSegmentStatus.critical ? 8.5 : 3.5;
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(left, size.height - h - 1.0, segW, h),
            const Radius.circular(1.5),
          ),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _LaneHistogramPainter oldDelegate) {
    return oldDelegate.segments != segments ||
        oldDelegate.isOutage != isOutage ||
        oldDelegate.isError != isError ||
        oldDelegate.warningColor != warningColor ||
        oldDelegate.criticalColor != criticalColor;
  }
}
