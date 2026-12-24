import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

import 'home_state_model.dart';

/// Compact outage timeline showing the order in which components failed.
///
/// Exposed as a single semantic element for screen readers.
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

  @override
  Widget build(BuildContext context) {
    if (steps.isEmpty) return const SizedBox.shrink();
    final palette = ShiftPalette.of(context);
    final ink = onDarkField ? palette.field.ink : palette.colors.ink;
    final muted = onDarkField ? palette.field.muted : palette.colors.muted;
    final line = onDarkField ? palette.field.line : palette.colors.line;
    final dotFill = onDarkField
        ? palette.field.ink
        : palette.status.critical.fill;

    final visible = steps.take(4).toList(growable: false);

    return Semantics(
      label: _semanticSummary(),
      child: ExcludeSemantics(
        child: Container(
          key: const ValueKey<String>('order_of_failure_chart'),
          padding: const EdgeInsets.symmetric(
            horizontal: ShiftSpacing.medium,
            vertical: ShiftSpacing.small,
          ),
          decoration: BoxDecoration(
            color: onDarkField
                ? palette.field.selected
                : palette.colors.surface,
            borderRadius: BorderRadius.circular(ShiftRadii.control),
            border: Border.all(color: line, width: 1),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                'Order of failure',
                style: ShiftTypography.caption.toTextStyle(
                  color: muted,
                  platform: palette.platform,
                  weightOverride: FontWeight.w600,
                ),
              ),
              const SizedBox(height: ShiftSpacing.small),
              SizedBox(
                height: 52,
                width: double.infinity,
                child: CustomPaint(
                  painter: _OrderOfFailurePainter(
                    steps: visible,
                    lineColor: line,
                    dotFill: dotFill,
                    labelColor: ink,
                    offsetColor: muted,
                    criticalColor: onDarkField
                        ? palette.field.ink
                        : palette.status.critical.fill,
                    warningColor: onDarkField
                        ? palette.field.muted
                        : palette.status.warning.fill,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _OrderOfFailurePainter extends CustomPainter {
  const _OrderOfFailurePainter({
    required this.steps,
    required this.lineColor,
    required this.dotFill,
    required this.labelColor,
    required this.offsetColor,
    required this.criticalColor,
    required this.warningColor,
  });

  final List<FailureStep> steps;
  final Color lineColor;
  final Color dotFill;
  final Color labelColor;
  final Color offsetColor;
  final Color criticalColor;
  final Color warningColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (steps.isEmpty) return;
    final count = steps.length;
    const horizontalInset = 18.0;
    const lineY = 18.0;
    final usableWidth = (size.width - horizontalInset * 2).clamp(
      0.0,
      size.width,
    );

    final trackPaint = Paint()
      ..color = lineColor
      ..strokeWidth = 2.0
      ..style = PaintingStyle.stroke;

    if (count > 1) {
      canvas.drawLine(
        Offset(horizontalInset, lineY),
        Offset(horizontalInset + usableWidth, lineY),
        trackPaint,
      );
    }

    final slotWidth = count == 1 ? usableWidth : usableWidth / (count - 1);

    for (var i = 0; i < count; i++) {
      final step = steps[i];
      final x = count == 1 ? size.width / 2 : horizontalInset + i * slotWidth;
      final isHigh = step.severity.isHighPriority;
      final nodeColor = isHigh ? criticalColor : warningColor;

      canvas.drawCircle(Offset(x, lineY), 5.0, Paint()..color = nodeColor);
      if (i == 0) {
        canvas.drawCircle(
          Offset(x, lineY),
          8.0,
          Paint()
            ..color = nodeColor.withValues(alpha: 0.35)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.0,
        );
      }

      final offsetPainter = TextPainter(
        text: TextSpan(
          text: step.offsetLabel,
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w600,
            color: offsetColor,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        maxLines: 1,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: 64);
      final offsetX = (x - offsetPainter.width / 2).clamp(
        0.0,
        (size.width - offsetPainter.width).clamp(0.0, size.width),
      );
      offsetPainter.paint(canvas, Offset(offsetX, 0));
      offsetPainter.dispose();

      final maxLabelW = count == 1
          ? size.width
          : (usableWidth / count).clamp(48.0, 120.0);
      final labelPainter = TextPainter(
        text: TextSpan(
          text: step.label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w500,
            color: labelColor,
          ),
        ),
        maxLines: 1,
        ellipsis: '\u2026',
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: maxLabelW);
      final labelX = (x - labelPainter.width / 2).clamp(
        0.0,
        (size.width - labelPainter.width).clamp(0.0, size.width),
      );
      labelPainter.paint(canvas, Offset(labelX, lineY + 12));
      labelPainter.dispose();
    }
  }

  @override
  bool shouldRepaint(covariant _OrderOfFailurePainter oldDelegate) {
    return oldDelegate.steps != steps ||
        oldDelegate.lineColor != lineColor ||
        oldDelegate.dotFill != dotFill ||
        oldDelegate.labelColor != labelColor;
  }
}
