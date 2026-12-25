import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

/// Dismissible banner for [AlertsState.notice].
class AlertNoticeBanner extends ConsumerWidget {
  const AlertNoticeBanner({
    super.key,
    this.bannerKey = const ValueKey<String>('alerts_notice_banner'),
  });

  final Key bannerKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notice = ref.watch(alertsControllerProvider.select((s) => s.notice));
    if (notice == null) return const SizedBox.shrink();
    final palette = ShiftPalette.of(context);
    return Container(
      key: bannerKey,
      padding: const EdgeInsets.symmetric(
        horizontal: ShiftSpacing.medium,
        vertical: ShiftSpacing.small,
      ),
      decoration: BoxDecoration(
        color: palette.colors.subtle,
        borderRadius: BorderRadius.circular(ShiftRadii.control),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              notice,
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          IconButton(
            tooltip: 'Dismiss notice',
            icon: const Icon(Icons.close_rounded, size: 18),
            onPressed: () =>
                ref.read(alertsControllerProvider.notifier).dismissNotice(),
          ),
        ],
      ),
    );
  }
}

/// Undo, missing-route and notice feedback for alert actions started outside
/// the Home and Alerts screens.
class AlertActionFeedback extends ConsumerWidget {
  const AlertActionFeedback({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(alertsControllerProvider);
    final pending = state.pendingBatchAck;
    final children = <Widget>[
      if (pending != null)
        ShiftUndoBar(
          key: ObjectKey(pending),
          message: pending.alertIds.length == 1
              ? 'Alert acknowledged'
              : '${pending.alertIds.length} alerts acknowledged',
          onUndo: () =>
              ref.read(alertsControllerProvider.notifier).undoBatchAck(),
        ),
      if (state.routeMissingBannerVisible)
        ShiftAlert404Banner(name: state.serverName),
      if (state.notice != null)
        const AlertNoticeBanner(
          bannerKey: ValueKey<String>('shell_alerts_notice_banner'),
        ),
    ];
    if (children.isEmpty) return const SizedBox.shrink();
    return Padding(
      key: const ValueKey<String>('shell_alert_action_feedback'),
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.small,
        ShiftSpacing.side,
        ShiftSpacing.small,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (var i = 0; i < children.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(height: ShiftSpacing.small),
            children[i],
          ],
        ],
      ),
    );
  }
}
