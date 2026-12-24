import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

import 'home_state_model.dart';

/// Horizontal outage timeline showing which components failed first.
///
/// On a solid dark/crimson field (`onDarkField: true`), renders directly on
/// the header without card chrome: thin translucent lines while answering and
/// solid white bars once down, matching the approved Shift outage header.
class OrderOfFailureChart extends StatelessWidget {
  const OrderOfFailureChart({
    super.key,
    required this.steps,
    this.onDarkField = false,
  });

  final List<FailureStep> steps;
  final bool onDarkField;

  String _semanticSummary() {
    if (steps.isEmpty) return 'No failure sequence recorded.';
    final ordered = [
      for (final step in steps) '${step.offsetLabel} ${step.label}',
    ].join(', then ');
    return 'Order of failure: $ordered.';
  }

  double _startFractionFor(int index, List<FailureStep> visible) {
    if (visible.length == 1) return 0.28;
    final first = visible.first.timestamp.millisecondsSinceEpoch;
    final last = visible.last.timestamp.millisecondsSinceEpoch;
    final span = last - first;
    if (span <= 0) {
      return (0.28 + index * 0.08).clamp(0.28, 0.72);
    }
    final delta = visible[index].timestamp.millisecondsSinceEpoch - first;
    final normalized = (delta / span).clamp(0.0, 1.0);
    return (0.28 + normalized * 0.34).clamp(0.28, 0.72);
  }

  @override
  Widget build(BuildContext context) {
    if (steps.isEmpty) return const SizedBox.shrink();
    final palette = ShiftPalette.of(context);
    final primaryInk = onDarkField ? palette.field.ink : palette.colors.ink;
    final mutedInk = onDarkField ? palette.field.muted : palette.colors.muted;
    final barColor = onDarkField
        ? palette.field.ink
        : palette.status.critical.fill;
    final lineColor = onDarkField
        ? palette.field.ink.withValues(alpha: 0.48)
        : palette.colors.line;
    final markerColor = onDarkField
        ? palette.field.ink.withValues(alpha: 0.72)
        : palette.colors.outline;

    final visible = steps.take(5).toList(growable: false);
    final startLabel = formatShortTime(visible.first.timestamp);
    final startFrac = _startFractionFor(0, visible);

    final content = Column(
      key: const ValueKey<String>('order_of_failure_chart'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            const SizedBox(width: 118),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final startX = (constraints.maxWidth * startFrac - 20).clamp(
                    0.0,
                    (constraints.maxWidth - 72).clamp(0.0, double.infinity),
                  );
                  return SizedBox(
                    height: 18,
                    child: Stack(
                      children: <Widget>[
                        Positioned(
                          left: startX,
                          top: 0,
                          child: Text(
                            startLabel,
                            style: ShiftTypography.caption.toTextStyle(
                              color: primaryInk,
                              platform: palette.platform,
                              weightOverride: FontWeight.w700,
                            ),
                          ),
                        ),
                        Positioned(
                          right: 0,
                          top: 0,
                          child: Text(
                            'now',
                            style: ShiftTypography.caption.toTextStyle(
                              color: mutedInk,
                              platform: palette.platform,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        SizedBox(
          height: visible.length * 19.0 + 4,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              SizedBox(
                width: 118,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    for (var i = 0; i < visible.length; i++)
                      Text(
                        visible[i].label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.caption.toTextStyle(
                          color: i < 2 ? primaryInk : mutedInk,
                          platform: palette.platform,
                          weightOverride: i < 2
                              ? FontWeight.w700
                              : FontWeight.w400,
                        ),
                      ),
                  ],
                ),
              ),
              Expanded(
                child: CustomPaint(
                  painter: _OutageBarsPainter(
                    startFractions: <double>[
                      for (var i = 0; i < visible.length; i++)
                        _startFractionFor(i, visible),
                    ],
                    anchorFraction: startFrac,
                    barColor: barColor,
                    lineColor: lineColor,
                    markerColor: markerColor,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );

    return Semantics(
      label: _semanticSummary(),
      child: ExcludeSemantics(
        child: onDarkField
            ? content
            : Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: ShiftSpacing.medium,
                  vertical: ShiftSpacing.small,
                ),
                decoration: BoxDecoration(
                  color: palette.colors.surface,
                  borderRadius: BorderRadius.circular(ShiftRadii.control),
                  border: Border.all(color: palette.colors.line, width: 1),
                ),
                child: content,
              ),
      ),
    );
  }
}

class _OutageBarsPainter extends CustomPainter {
  const _OutageBarsPainter({
    required this.startFractions,
    required this.anchorFraction,
    required this.barColor,
    required this.lineColor,
    required this.markerColor,
  });

  final List<double> startFractions;
  final double anchorFraction;
  final Color barColor;
  final Color lineColor;
  final Color markerColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (startFractions.isEmpty) return;

    final anchorX = (size.width * anchorFraction).clamp(0.0, size.width);
    canvas.drawLine(
      Offset(anchorX, 0),
      Offset(anchorX, size.height),
      Paint()
        ..color = markerColor
        ..strokeWidth = 1.2,
    );

    final rowHeight = size.height / startFractions.length;
    final barHeight = (rowHeight * 0.40).clamp(5.0, 8.0);
    final linePaint = Paint()
      ..color = lineColor
      ..strokeWidth = 1.2;
    final barPaint = Paint()..color = barColor;

    for (var i = 0; i < startFractions.length; i++) {
      final centerY = rowHeight * (i + 0.5);
      final downX = (size.width * startFractions[i]).clamp(0.0, size.width);
      // Thin line while answering.
      canvas.drawLine(Offset(0, centerY), Offset(downX, centerY), linePaint);
      // Solid bar while down.
      canvas.drawRect(
        Rect.fromLTRB(
          downX,
          centerY - barHeight / 2,
          size.width,
          centerY + barHeight / 2,
        ),
        barPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _OutageBarsPainter oldDelegate) {
    return oldDelegate.startFractions != startFractions ||
        oldDelegate.anchorFraction != anchorFraction ||
        oldDelegate.barColor != barColor ||
        oldDelegate.lineColor != lineColor ||
        oldDelegate.markerColor != markerColor;
  }
}
