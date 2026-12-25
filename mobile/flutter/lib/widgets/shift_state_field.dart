import 'package:material_ui/material_ui.dart';

import '../theme/shift_theme.dart';

/// Visual state variants for [ShiftStateField].
///
/// Invariant: [stale] never uses a green/calm fill.
enum ShiftFieldState {
  /// Solid critical red field for unacknowledged critical alerts.
  critical,

  /// Canvas surface with a red accent edge for acknowledged critical alerts.
  criticalAck,

  /// Canvas surface with an amber accent edge for warnings / small faults.
  warning,

  /// Solid calm green field when everything reachable is healthy.
  calm,

  /// Canvas surface with a hatched edge when data is stale or offline.
  stale,
}

/// Primary Shift verdict/state header with optional animated drain progress
/// that respects [MediaQueryData.disableAnimations].
class ShiftStateField extends StatefulWidget {
  const ShiftStateField({
    super.key,
    required this.state,
    required this.verdict,
    this.subtitle,
    this.meta,
    this.trailing,
    this.actions = const <Widget>[],
    this.animateDrain = false,
    this.drainDuration = const Duration(milliseconds: 1200),
    this.drainFraction = 1.0,
    this.padding = const EdgeInsets.all(ShiftSpacing.side),
  });

  final ShiftFieldState state;
  final String verdict;
  final String? subtitle;
  final String? meta;
  final Widget? trailing;
  final List<Widget> actions;

  /// When true on [ShiftFieldState.critical], runs a subtle draining sweep
  /// across the bottom edge of the field unless reduced motion is enabled.
  final bool animateDrain;
  final Duration drainDuration;
  final double drainFraction;
  final EdgeInsetsGeometry padding;

  @override
  State<ShiftStateField> createState() => _ShiftStateFieldState();
}

class _ShiftStateFieldState extends State<ShiftStateField>
    with SingleTickerProviderStateMixin {
  AnimationController? _drainController;

  bool get _shouldAnimate =>
      widget.animateDrain && widget.state == ShiftFieldState.critical;

  @override
  void initState() {
    super.initState();
    _drainController = AnimationController(
      vsync: this,
      duration: widget.drainDuration,
      value: widget.drainFraction.clamp(0.0, 1.0),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant ShiftStateField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.drainDuration != widget.drainDuration) {
      _drainController?.duration = widget.drainDuration;
    }
    if (oldWidget.state != widget.state ||
        oldWidget.animateDrain != widget.animateDrain ||
        oldWidget.drainFraction != widget.drainFraction) {
      _syncAnimation();
    }
  }

  void _syncAnimation() {
    final controller = _drainController;
    if (controller == null) return;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final target = widget.drainFraction.clamp(0.0, 1.0);
    if (!_shouldAnimate || disableAnimations) {
      controller.stop();
      controller.value = target;
      return;
    }
    if (!controller.isAnimating) {
      controller
        ..value = target
        ..reverse(from: target);
    }
  }

  @override
  void dispose() {
    _drainController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isSolidField =
        widget.state == ShiftFieldState.critical ||
        widget.state == ShiftFieldState.calm;

    final backgroundColor = switch (widget.state) {
      ShiftFieldState.critical => palette.field.critical,
      ShiftFieldState.calm => palette.field.calm,
      ShiftFieldState.criticalAck => palette.redWash,
      ShiftFieldState.warning => palette.amberWash,
      ShiftFieldState.stale => palette.colors.surface,
    };

    final textColor = isSolidField ? palette.field.ink : palette.colors.ink;
    final mutedColor = isSolidField
        ? palette.field.muted
        : palette.colors.muted;
    final verdictSpec = switch (widget.state) {
      ShiftFieldState.critical ||
      ShiftFieldState.calm => ShiftTypography.narrow.verdict,
      ShiftFieldState.criticalAck ||
      ShiftFieldState.warning ||
      ShiftFieldState.stale => ShiftTypography.narrow.smallFault,
    };

    final edgeWidth = isSolidField ? 0.0 : 6.0;
    final edgeColor = switch (widget.state) {
      ShiftFieldState.criticalAck => palette.status.critical.fill,
      ShiftFieldState.warning => palette.status.warning.fill,
      ShiftFieldState.stale => palette.status.unknown.fill,
      ShiftFieldState.critical || ShiftFieldState.calm => Colors.transparent,
    };

    final radius = BorderRadius.circular(ShiftRadii.surface);

    return Semantics(
      container: true,
      label: _buildSemanticLabel(),
      child: ClipRRect(
        borderRadius: radius,
        child: Container(
          key: ValueKey<String>('shift_state_field_${widget.state.name}'),
          decoration: BoxDecoration(
            color: backgroundColor,
            borderRadius: radius,
            border: isSolidField
                ? null
                : Border.all(color: palette.colors.line, width: 1),
          ),
          child: Stack(
            children: <Widget>[
              if (!isSolidField)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: edgeWidth,
                  child: widget.state == ShiftFieldState.stale
                      ? CustomPaint(
                          key: const ValueKey<String>('shift_stale_hatch_edge'),
                          painter: _HatchedEdgePainter(
                            stripeColor: edgeColor,
                            backgroundColor: palette.colors.subtle,
                          ),
                        )
                      : ColoredBox(
                          key: ValueKey<String>(
                            'shift_accent_edge_${widget.state.name}',
                          ),
                          color: edgeColor,
                        ),
                ),
              Padding(
                padding: EdgeInsets.only(left: edgeWidth).add(widget.padding),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                widget.verdict,
                                style: verdictSpec.toTextStyle(
                                  color: textColor,
                                  platform: palette.platform,
                                ),
                              ),
                              if (widget.subtitle != null &&
                                  widget.subtitle!.isNotEmpty) ...<Widget>[
                                const SizedBox(height: ShiftSpacing.small),
                                Text(
                                  widget.subtitle!,
                                  style: ShiftTypography.detail.toTextStyle(
                                    color: mutedColor,
                                    platform: palette.platform,
                                  ),
                                ),
                              ],
                              if (widget.meta != null &&
                                  widget.meta!.isNotEmpty) ...<Widget>[
                                const SizedBox(height: ShiftSpacing.xsmall),
                                Text(
                                  widget.meta!,
                                  style: ShiftTypography.caption.toTextStyle(
                                    color: mutedColor,
                                    platform: palette.platform,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (widget.trailing != null) ...<Widget>[
                          const SizedBox(width: ShiftSpacing.medium),
                          widget.trailing!,
                        ],
                      ],
                    ),
                    if (widget.actions.isNotEmpty) ...<Widget>[
                      const SizedBox(height: ShiftSpacing.medium),
                      Wrap(
                        spacing: ShiftSpacing.betweenButtons,
                        runSpacing: ShiftSpacing.small,
                        children: widget.actions,
                      ),
                    ],
                  ],
                ),
              ),
              if (_shouldAnimate && _drainController != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: 4,
                  child: AnimatedBuilder(
                    animation: _drainController!,
                    builder: (context, _) {
                      return FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: _drainController!.value,
                        child: ColoredBox(
                          key: const ValueKey<String>('shift_drain_bar'),
                          color: palette.field.line,
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  String _buildSemanticLabel() {
    final parts = <String>[widget.verdict];
    if (widget.subtitle != null && widget.subtitle!.isNotEmpty) {
      parts.add(widget.subtitle!);
    }
    if (widget.meta != null && widget.meta!.isNotEmpty) {
      parts.add(widget.meta!);
    }
    return parts.join('. ');
  }
}

class _HatchedEdgePainter extends CustomPainter {
  const _HatchedEdgePainter({
    required this.stripeColor,
    required this.backgroundColor,
  });

  final Color stripeColor;
  final Color backgroundColor;

  @override
  void paint(Canvas canvas, Size size) {
    final bgPaint = Paint()..color = backgroundColor;
    canvas.drawRect(Offset.zero & size, bgPaint);

    final stripePaint = Paint()
      ..color = stripeColor
      ..strokeWidth = 2.0
      ..style = PaintingStyle.stroke;

    const spacing = 8.0;
    for (var y = -size.width; y < size.height + size.width; y += spacing) {
      canvas.drawLine(
        Offset(0, y),
        Offset(size.width, y + size.width),
        stripePaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HatchedEdgePainter oldDelegate) {
    return oldDelegate.stripeColor != stripeColor ||
        oldDelegate.backgroundColor != backgroundColor;
  }
}
