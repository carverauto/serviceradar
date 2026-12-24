import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../theme/shift_theme.dart';

/// Sanitizes error copy so raw SQL, database, or stack-trace internals never
/// surface to operators.
String sanitizeShiftErrorMessage(String raw) {
  final lower = raw.toLowerCase();
  const blockedFragments = <String>[
    'select ',
    'insert ',
    'update ',
    'delete ',
    'postgres',
    'cnpg',
    'sqlstate',
    'starrocks',
    'clickhouse',
    'stack trace',
    'exception:',
    'socketexception',
    'relation "',
    'syntax error at',
  ];
  for (final fragment in blockedFragments) {
    if (lower.contains(fragment)) {
      return 'Could not load this right now. Try again in a moment.';
    }
  }
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return 'Could not load this right now. Try again in a moment.';
  }
  return trimmed;
}

/// Plain-language error view with a single "Try again" pill action.
class ShiftErrorView extends StatelessWidget {
  const ShiftErrorView({
    super.key,
    this.title = 'Could not load this',
    required this.message,
    this.onRetry,
    this.retryLabel = 'Try again',
  });

  final String title;
  final String message;
  final VoidCallback? onRetry;
  final String retryLabel;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final safeMessage = sanitizeShiftErrorMessage(message);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(ShiftSpacing.large),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.error_outline_rounded,
              size: 32,
              color: palette.status.critical.foreground,
            ),
            const SizedBox(height: ShiftSpacing.medium),
            Text(
              title,
              textAlign: TextAlign.center,
              style: ShiftTypography.title.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
            const SizedBox(height: ShiftSpacing.small),
            Text(
              safeMessage,
              textAlign: TextAlign.center,
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
            if (onRetry != null) ...<Widget>[
              const SizedBox(height: ShiftSpacing.large),
              FilledButton(onPressed: onRetry, child: Text(retryLabel)),
            ],
          ],
        ),
      ),
    );
  }
}

/// Centered empty state with plain copy and optional primary action.
class ShiftEmptyView extends StatelessWidget {
  const ShiftEmptyView({
    super.key,
    required this.title,
    this.message,
    this.icon = Icons.inbox_outlined,
    this.actionLabel,
    this.onAction,
  });

  final String title;
  final String? message;
  final IconData icon;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(ShiftSpacing.large),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 32, color: palette.colors.muted),
            const SizedBox(height: ShiftSpacing.medium),
            Text(
              title,
              textAlign: TextAlign.center,
              style: ShiftTypography.title.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
            if (message != null && message!.trim().isNotEmpty) ...<Widget>[
              const SizedBox(height: ShiftSpacing.small),
              Text(
                message!,
                textAlign: TextAlign.center,
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ],
            if (actionLabel != null && onAction != null) ...<Widget>[
              const SizedBox(height: ShiftSpacing.large),
              OutlinedButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}

/// Banner indicating stale cached data or loss of connectivity.
/// Never styled green.
class ShiftStaleBanner extends StatelessWidget {
  const ShiftStaleBanner({
    super.key,
    this.since,
    this.timeLabel,
    this.offline = false,
  });

  final DateTime? since;
  final String? timeLabel;
  final bool offline;

  static String formatHourMinute(DateTime dt) {
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final stamp =
        timeLabel ?? (since != null ? formatHourMinute(since!) : null);
    final text = offline
        ? (stamp != null ? 'No connection since $stamp' : 'No connection')
        : (stamp != null ? 'as of $stamp' : 'Showing saved data');

    final bgColor = offline ? palette.amberWash : palette.colors.subtle;
    final fgColor = offline
        ? palette.status.warning.foreground
        : palette.colors.muted;

    return Semantics(
      liveRegion: true,
      child: Container(
        key: const ValueKey<String>('shift_stale_banner'),
        width: double.infinity,
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.side,
          vertical: ShiftSpacing.small,
        ),
        decoration: BoxDecoration(
          color: bgColor,
          border: Border(
            bottom: BorderSide(color: palette.colors.line, width: 1),
          ),
        ),
        child: Row(
          children: <Widget>[
            Icon(
              offline ? Icons.cloud_off_rounded : Icons.schedule_rounded,
              size: 16,
              color: fgColor,
            ),
            const SizedBox(width: ShiftSpacing.small),
            Expanded(
              child: Text(
                text,
                style: ShiftTypography.label.toTextStyle(
                  color: fgColor,
                  platform: palette.platform,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// View displayed when flow/traffic telemetry is not enabled on the server.
class ShiftNoStarRocksView extends StatelessWidget {
  const ShiftNoStarRocksView({
    super.key,
    this.onShareGuide,
    this.shareLabel = 'Share setup guide',
  });

  static const String headline = 'Traffic between hosts is not recorded here';

  final VoidCallback? onShareGuide;
  final String shareLabel;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(ShiftSpacing.large),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.swap_horiz_rounded,
              size: 36,
              color: palette.colors.muted,
            ),
            const SizedBox(height: ShiftSpacing.medium),
            Text(
              headline,
              textAlign: TextAlign.center,
              style: ShiftTypography.title.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
            const SizedBox(height: ShiftSpacing.small),
            Text(
              'Enable flow recording on this ServiceRadar server to see which hosts talk to each other.',
              textAlign: TextAlign.center,
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
            if (onShareGuide != null) ...<Widget>[
              const SizedBox(height: ShiftSpacing.large),
              OutlinedButton.icon(
                onPressed: onShareGuide,
                icon: const Icon(Icons.ios_share_rounded, size: 18),
                label: Text(shareLabel),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Banner shown when a server returns 404 for alert actions.
class ShiftAlert404Banner extends StatelessWidget {
  const ShiftAlert404Banner({super.key, required this.name});

  final String name;

  static String messageFor(String name) =>
      '$name runs an older version of ServiceRadar that cannot do this from the app. Ask an administrator to update it.';

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        key: const ValueKey<String>('shift_alert_404_banner'),
        width: double.infinity,
        padding: const EdgeInsets.all(ShiftSpacing.medium),
        decoration: BoxDecoration(
          color: palette.amberWash,
          borderRadius: BorderRadius.circular(ShiftRadii.control),
          border: Border.all(
            color: palette.status.warning.fill.withValues(alpha: 0.4),
            width: 1,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              Icons.info_outline_rounded,
              size: 20,
              color: palette.status.warning.foreground,
            ),
            const SizedBox(width: ShiftSpacing.small),
            Expanded(
              child: Text(
                messageFor(name),
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 5-second delayed batch-ack undo bar with an optional countdown bar that
/// respects [MediaQueryData.disableAnimations].
class ShiftUndoBar extends StatefulWidget {
  const ShiftUndoBar({
    super.key,
    required this.message,
    required this.onUndo,
    this.onCommit,
    this.duration = const Duration(seconds: 5),
    this.undoLabel = 'Undo',
  });

  final String message;
  final VoidCallback onUndo;
  final VoidCallback? onCommit;
  final Duration duration;
  final String undoLabel;

  @override
  State<ShiftUndoBar> createState() => _ShiftUndoBarState();
}

class _ShiftUndoBarState extends State<ShiftUndoBar>
    with SingleTickerProviderStateMixin {
  Timer? _commitTimer;
  AnimationController? _progressController;
  bool _resolved = false;

  @override
  void initState() {
    super.initState();
    _progressController = AnimationController(
      vsync: this,
      duration: widget.duration,
      value: 1.0,
    );
    _commitTimer = Timer(widget.duration, _handleCommit);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final controller = _progressController;
    if (controller == null || _resolved) return;
    if (disableAnimations) {
      controller.stop();
    } else if (!controller.isAnimating) {
      controller.reverse(from: controller.value);
    }
  }

  void _handleCommit() {
    if (_resolved) return;
    _resolved = true;
    widget.onCommit?.call();
  }

  void _handleUndo() {
    if (_resolved) return;
    _resolved = true;
    _commitTimer?.cancel();
    _progressController?.stop();
    widget.onUndo();
  }

  @override
  void dispose() {
    _commitTimer?.cancel();
    _progressController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final disableAnimations = MediaQuery.disableAnimationsOf(context);

    return Semantics(
      liveRegion: true,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(ShiftRadii.control),
        child: ColoredBox(
          key: const ValueKey<String>('shift_undo_bar'),
          color: palette.colors.ink,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  ShiftSpacing.medium,
                  ShiftSpacing.small,
                  ShiftSpacing.small,
                  ShiftSpacing.small,
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        widget.message,
                        style: ShiftTypography.detail.toTextStyle(
                          color: palette.colors.surface,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                    const SizedBox(width: ShiftSpacing.small),
                    TextButton(
                      onPressed: _handleUndo,
                      style: TextButton.styleFrom(
                        foregroundColor: palette.colors.brandFill,
                        minimumSize: Size(
                          palette.minTapTarget,
                          palette.minTapTarget,
                        ),
                      ),
                      child: Text(widget.undoLabel),
                    ),
                  ],
                ),
              ),
              if (!disableAnimations && _progressController != null)
                SizedBox(
                  height: 3,
                  width: double.infinity,
                  child: AnimatedBuilder(
                    animation: _progressController!,
                    builder: (context, _) => FractionallySizedBox(
                      alignment: Alignment.centerLeft,
                      widthFactor: _progressController!.value,
                      child: ColoredBox(color: palette.colors.brandFill),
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

/// Layout-matching skeleton placeholder that disables pulsing when reduced
/// motion is active.
class ShiftSkeleton extends StatefulWidget {
  const ShiftSkeleton({super.key, required this.child});

  final Widget child;

  /// Convenience block matching Shift radii and subtle tone.
  factory ShiftSkeleton.block({
    Key? key,
    double? width,
    required double height,
    double borderRadius = ShiftRadii.small,
  }) {
    return ShiftSkeleton(
      key: key,
      child: _SkeletonBox(
        width: width,
        height: height,
        borderRadius: borderRadius,
      ),
    );
  }

  @override
  State<ShiftSkeleton> createState() => _ShiftSkeletonState();
}

class _ShiftSkeletonState extends State<ShiftSkeleton>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
      value: 0.7,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = _controller;
    if (controller == null) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      controller.stop();
      controller.value = 0.75;
    } else if (!controller.isAnimating) {
      controller.repeat(reverse: true, min: 0.45, max: 0.95);
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (controller == null || MediaQuery.disableAnimationsOf(context)) {
      return ExcludeSemantics(child: widget.child);
    }
    return ExcludeSemantics(
      child: AnimatedBuilder(
        animation: controller,
        builder: (context, child) =>
            Opacity(opacity: controller.value, child: child),
        child: widget.child,
      ),
    );
  }
}

class _SkeletonBox extends StatelessWidget {
  const _SkeletonBox({
    this.width,
    required this.height,
    required this.borderRadius,
  });

  final double? width;
  final double height;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: palette.colors.subtle,
        borderRadius: BorderRadius.circular(borderRadius),
      ),
    );
  }
}
