import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/home/home_state_model.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

/// Snooze presets supported by the alert detail screen.
const List<(String, Duration)> alertSnoozePresets = <(String, Duration)>[
  ('15m', Duration(minutes: 15)),
  ('1h', Duration(hours: 1)),
  ('4h', Duration(hours: 4)),
  ('24h', Duration(hours: 24)),
];

/// Alert detail screen displaying the alert timeline, affected device link,
/// and Acknowledge / Snooze / Unsnooze / Resolve actions.
///
/// Explicitly excludes on-call plans, assignees, causes, runbooks, and alert
/// comments (even if present in [AlertRecord.metadata]).
class AlertDetailScreen extends ConsumerWidget {
  const AlertDetailScreen({
    super.key,
    required this.alertId,
    this.initialAlert,
    this.devicePresenceOverride,
    this.onOpenDevice,
  });

  final String alertId;
  final AlertRecord? initialAlert;
  final DevicePresence? devicePresenceOverride;
  final ValueChanged<String>? onOpenDevice;

  Future<void> _showSnoozePicker(
    BuildContext context,
    WidgetRef ref,
    AlertRecord alert,
  ) async {
    final palette = ShiftPalette.of(context);
    final selected = await showModalBottomSheet<Duration>(
      context: context,
      useSafeArea: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.medium,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Text(
                'Snooze alert',
                style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ),
            for (final (label, duration) in alertSnoozePresets) ...<Widget>[
              ShiftRow(
                key: ValueKey<String>('snooze_option_$label'),
                title: label,
                onTap: () => Navigator.of(context).pop(duration),
              ),
              const ShiftHairlineDivider(),
            ],
            const SizedBox(height: ShiftSpacing.small),
          ],
        ),
      ),
    );
    if (selected != null) {
      await ref
          .read(alertsControllerProvider.notifier)
          .performAction(
            alertId: alert.id,
            action: AlertActionType.snooze,
            snoozeDuration: selected,
          );
    }
  }

  Future<void> _handleResolve(
    BuildContext context,
    WidgetRef ref,
    AlertRecord alert,
    DevicePresence devicePresence,
  ) async {
    if (devicePresence == DevicePresence.offline) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          key: const ValueKey<String>('resolve_offline_device_dialog'),
          title: const Text('Resolve while device is offline?'),
          content: const Text(
            'The affected device is currently offline. Resolve this alert anyway?',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const ValueKey<String>('resolve_confirm_button'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Resolve'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }

    await ref
        .read(alertsControllerProvider.notifier)
        .performAction(alertId: alert.id, action: AlertActionType.resolve);
  }

  String _severityLabel(AlertSeverity severity) => switch (severity) {
    AlertSeverity.emergency => 'Emergency',
    AlertSeverity.critical => 'Critical',
    AlertSeverity.warning => 'Warning',
    AlertSeverity.info => 'Info',
    AlertSeverity.unknown => 'Unknown',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final palette = ShiftPalette.of(context);
    final now = ref.watch(clockProvider).now();
    final state = ref.watch(alertsControllerProvider);
    final alert = state.findById(alertId) ?? initialAlert;

    if (alert == null) {
      return Scaffold(
        backgroundColor: palette.colors.canvas,
        appBar: AppBar(title: const Text('Alert')),
        body: const ShiftEmptyView(
          title: 'Alert not found',
          message: 'It may have already been resolved or removed.',
        ),
      );
    }

    final isSnoozed = alert.isSnoozedAt(now);
    final devicePresence =
        devicePresenceOverride ?? state.devicePresenceFor(alert.deviceUid);

    final timeline = <(String, String)>[
      if (alert.triggeredAt != null)
        ('Triggered', formatShortTime(alert.triggeredAt!)),
      if (alert.escalatedAt != null)
        ('Escalated', formatShortTime(alert.escalatedAt!)),
      if (alert.acknowledgedAt != null)
        ('Acknowledged', formatShortTime(alert.acknowledgedAt!)),
      if (alert.snoozeUntil != null && isSnoozed)
        ('Snoozed until', formatShortTime(alert.snoozeUntil!)),
      if (alert.resolvedAt != null)
        ('Resolved', formatShortTime(alert.resolvedAt!)),
    ];

    final severityColor = alert.severity.isHighPriority
        ? palette.status.critical.foreground
        : alert.severity == AlertSeverity.warning
        ? palette.status.warning.foreground
        : palette.colors.muted;

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      appBar: AppBar(title: Text(_severityLabel(alert.severity))),
      body: ListView(
        padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
        children: <Widget>[
          if (state.routeMissingBannerVisible)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                0,
              ),
              child: ShiftAlert404Banner(name: state.serverName),
            ),
          Padding(
            padding: const EdgeInsets.all(ShiftSpacing.side),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  _severityLabel(alert.severity).toUpperCase(),
                  style: ShiftTypography.label.toTextStyle(
                    color: severityColor,
                    platform: palette.platform,
                    weightOverride: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: ShiftSpacing.xsmall),
                Text(
                  alert.title,
                  style: ShiftTypography.narrow.alertTitle.toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  ),
                ),
                if (alert.description != null &&
                    alert.description!.trim().isNotEmpty) ...<Widget>[
                  const SizedBox(height: ShiftSpacing.small),
                  Text(
                    alert.description!,
                    style: ShiftTypography.body.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                ],
                if (alert.metricName != null &&
                    alert.metricValue != null) ...<Widget>[
                  const SizedBox(height: ShiftSpacing.medium),
                  Text(
                    alert.thresholdValue != null
                        ? '${alert.metricName}: ${alert.metricValue} (threshold ${alert.thresholdValue})'
                        : '${alert.metricName}: ${alert.metricValue}',
                    style: ShiftTypography.label.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (alert.isOpen)
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: ShiftSpacing.side,
              ),
              child: Wrap(
                spacing: ShiftSpacing.betweenButtons,
                runSpacing: ShiftSpacing.small,
                children: <Widget>[
                  if (alert.status.isUnacknowledgedOpen)
                    FilledButton(
                      key: const ValueKey<String>('alert_detail_ack_button'),
                      onPressed: () => ref
                          .read(alertsControllerProvider.notifier)
                          .performAction(
                            alertId: alert.id,
                            action: AlertActionType.acknowledge,
                          ),
                      child: const Text('Acknowledge'),
                    ),
                  if (isSnoozed)
                    OutlinedButton(
                      key: const ValueKey<String>(
                        'alert_detail_unsnooze_button',
                      ),
                      onPressed: () => ref
                          .read(alertsControllerProvider.notifier)
                          .performAction(
                            alertId: alert.id,
                            action: AlertActionType.unsnooze,
                          ),
                      child: const Text('Unsnooze'),
                    )
                  else
                    OutlinedButton(
                      key: const ValueKey<String>('alert_detail_snooze_button'),
                      onPressed: () => _showSnoozePicker(context, ref, alert),
                      child: const Text('Snooze'),
                    ),
                  OutlinedButton(
                    key: const ValueKey<String>('alert_detail_resolve_button'),
                    onPressed: () =>
                        _handleResolve(context, ref, alert, devicePresence),
                    child: const Text('Resolve'),
                  ),
                ],
              ),
            ),
          if (alert.deviceUid != null &&
              alert.deviceUid!.isNotEmpty) ...<Widget>[
            const ShiftSectionHeader(title: 'Affected device'),
            ShiftRow(
              key: const ValueKey<String>('alert_detail_device_row'),
              title: alert.deviceUid!,
              subtitle: devicePresence == DevicePresence.offline
                  ? 'Offline'
                  : devicePresence == DevicePresence.online
                  ? 'Online'
                  : null,
              leading: Icon(
                Icons.devices_outlined,
                color: devicePresence == DevicePresence.offline
                    ? palette.status.critical.foreground
                    : palette.colors.muted,
              ),
              trailing: onOpenDevice != null
                  ? ShiftTrailing.chevron
                  : ShiftTrailing.none,
              onTap: onOpenDevice != null
                  ? () => onOpenDevice!(alert.deviceUid!)
                  : null,
            ),
            const ShiftHairlineDivider(),
          ],
          if (timeline.isNotEmpty) ...<Widget>[
            const ShiftSectionHeader(title: 'Timeline'),
            for (final (label, time) in timeline) ...<Widget>[
              ShiftRow(title: label, value: time),
              const ShiftHairlineDivider(),
            ],
          ],
        ],
      ),
    );
  }
}
