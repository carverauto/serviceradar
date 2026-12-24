import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

import 'home_state_model.dart';

/// Aligned 24-hour status lanes with the `"now"` marker aligned 20pt from the
/// right edge.
///
/// Exposed as a single semantic element summarizing every lane.
class OneDayLanes extends StatelessWidget {
  const OneDayLanes({super.key, required this.lanes});

  static const double nowRightInset = 20.0;

  final List<OneDayLaneData> lanes;

  String _buildSemanticSummary() {
    if (lanes.isEmpty) return 'Last 24 hours timeline unavailable.';
    final parts = [for (final lane in lanes) '${lane.label}: ${lane.summary}'];
    return 'Last 24 hours. ${parts.join('. ')}.';
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    if (lanes.isEmpty) return const SizedBox.shrink();

    return Semantics(
      label: _buildSemanticSummary(),
      child: ExcludeSemantics(
        child: Container(
          key: const ValueKey<String>('one_day_lanes'),
          padding: const EdgeInsets.symmetric(
            vertical: ShiftSpacing.medium,
            horizontal: ShiftSpacing.side,
          ),
          decoration: BoxDecoration(
            color: palette.colors.surface,
            borderRadius: BorderRadius.circular(ShiftRadii.surface),
            border: Border.all(color: palette.colors.line, width: 1),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (var i = 0; i < lanes.length; i++) ...<Widget>[
                if (i > 0) const SizedBox(height: ShiftSpacing.medium),
                _LaneRow(lane: lanes[i]),
              ],
              const SizedBox(height: ShiftSpacing.small),
              // Align "now" label 20pt from the right edge of the lanes container.
              Row(
                children: <Widget>[
                  Text(
                    '24h ago',
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                  const Spacer(),
                  Padding(
                    padding: const EdgeInsets.only(right: nowRightInset),
                    child: Text(
                      'now',
                      key: const ValueKey<String>('one_day_lanes_now_label'),
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                        weightOverride: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LaneRow extends StatelessWidget {
  const _LaneRow({required this.lane});

  final OneDayLaneData lane;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                lane.label,
                style: ShiftTypography.label.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
            Text(
              lane.summary,
              style: ShiftTypography.caption.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: 12,
          width: double.infinity,
          child: CustomPaint(
            painter: _LanePainter(
              segments: lane.segments,
              okColor: palette.status.ok.fill,
              warningColor: palette.status.warning.fill,
              criticalColor: palette.status.critical.fill,
              unknownColor: palette.colors.subtle,
              nowLineColor: palette.colors.ink,
            ),
          ),
        ),
      ],
    );
  }
}

class _LanePainter extends CustomPainter {
  const _LanePainter({
    required this.segments,
    required this.okColor,
    required this.warningColor,
    required this.criticalColor,
    required this.unknownColor,
    required this.nowLineColor,
  });

  final List<LaneSegmentStatus> segments;
  final Color okColor;
  final Color warningColor;
  final Color criticalColor;
  final Color unknownColor;
  final Color nowLineColor;

  @override
  void paint(Canvas canvas, Size size) {
    final rightEdge = (size.width - OneDayLanes.nowRightInset).clamp(
      0.0,
      size.width,
    );
    if (segments.isEmpty) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(0, 0, rightEdge, size.height),
          const Radius.circular(ShiftRadii.bar),
        ),
        Paint()..color = unknownColor,
      );
      return;
    }

    const gap = 2.0;
    final count = segments.length;
    final totalGap = gap * (count - 1);
    final segWidth = ((rightEdge - totalGap) / count).clamp(1.0, rightEdge);

    for (var i = 0; i < count; i++) {
      final left = i * (segWidth + gap);
      final color = switch (segments[i]) {
        LaneSegmentStatus.ok => okColor,
        LaneSegmentStatus.warning => warningColor,
        LaneSegmentStatus.critical => criticalColor,
        LaneSegmentStatus.unknown => unknownColor,
      };
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, 0, segWidth, size.height),
          const Radius.circular(ShiftRadii.bar),
        ),
        Paint()..color = color,
      );
    }

    // Crisp vertical "now" marker aligned 20pt from right edge.
    canvas.drawLine(
      Offset(rightEdge + 2, -2),
      Offset(rightEdge + 2, size.height + 2),
      Paint()
        ..color = nowLineColor
        ..strokeWidth = 2.0,
    );
  }

  @override
  bool shouldRepaint(covariant _LanePainter oldDelegate) {
    return oldDelegate.segments != segments ||
        oldDelegate.okColor != okColor ||
        oldDelegate.warningColor != warningColor ||
        oldDelegate.criticalColor != criticalColor ||
        oldDelegate.unknownColor != unknownColor;
  }
}
