import 'package:material_ui/material_ui.dart';

import '../../core/models/alert.dart';
import '../../theme/shift_theme.dart';
import 'scale_shared.dart';

Color alertSeverityColor(ShiftPalette palette, AlertSeverity severity) {
  return switch (severity) {
    AlertSeverity.emergency => palette.status.critical.fill,
    AlertSeverity.critical => palette.status.critical.foreground,
    AlertSeverity.warning => palette.status.warning.fill,
    AlertSeverity.info => palette.colors.muted,
    AlertSeverity.unknown => palette.status.unknown.fill,
  };
}

class ScaleAlertRow extends StatelessWidget {
  const ScaleAlertRow({
    super.key,
    required this.alert,
    required this.deviceLabel,
    required this.now,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onToggleSelect,
  });

  final AlertRecord alert;
  final String deviceLabel;
  final DateTime now;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final ValueChanged<bool?> onToggleSelect;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final severityColor = alertSeverityColor(palette, alert.severity);
    final age = formatScaleAge(alert.triggeredAt, now);
    final subtitleParts = <String>[
      alert.severity.wireName,
      if (alert.status == AlertStatus.acknowledged) 'acknowledged',
      deviceLabel,
      if (age.isNotEmpty) age,
    ];

    return InkWell(
      key: ValueKey<String>('scale_alert_row_${alert.id}'),
      onTap: onTap,
      onLongPress: onLongPress,
      child: Container(
        color: selected ? palette.colors.selected : null,
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.side,
          vertical: 10,
        ),
        child: Row(
          children: <Widget>[
            Checkbox(
              value: selected,
              onChanged: onToggleSelect,
              visualDensity: VisualDensity.compact,
            ),
            Container(
              width: 4,
              height: 36,
              decoration: BoxDecoration(
                color: severityColor,
                borderRadius: BorderRadius.circular(ShiftRadii.bar),
              ),
            ),
            const SizedBox(width: ShiftSpacing.small),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    alert.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.body.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitleParts.join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.caption.toTextStyle(
                      color: alert.severity == AlertSeverity.emergency
                          ? palette.status.critical.foreground
                          : palette.colors.muted,
                      platform: palette.platform,
                      weightOverride: alert.severity == AlertSeverity.emergency
                          ? FontWeight.w700
                          : null,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class ScaleUrgentAlertBar extends StatelessWidget {
  const ScaleUrgentAlertBar({
    super.key,
    required this.count,
    required this.onShow,
  });

  final int count;
  final VoidCallback onShow;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      width: double.infinity,
      color: palette.field.critical,
      padding: const EdgeInsets.symmetric(
        horizontal: ShiftSpacing.side,
        vertical: ShiftSpacing.small,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              '${formatScaleCount(count)} unacknowledged urgent alerts',
              style: ShiftTypography.label.toTextStyle(
                color: palette.field.ink,
                platform: palette.platform,
              ),
            ),
          ),
          TextButton(
            onPressed: onShow,
            style: TextButton.styleFrom(
              foregroundColor: palette.field.onCriticalButton,
              backgroundColor: palette.field.ink,
              visualDensity: VisualDensity.compact,
            ),
            child: const Text('Show'),
          ),
        ],
      ),
    );
  }
}

class ScaleAlertBatchBar extends StatelessWidget {
  const ScaleAlertBatchBar({
    super.key,
    required this.count,
    required this.enabled,
    required this.onAcknowledge,
    required this.onSnooze,
    required this.onResolve,
  });

  final int count;
  final bool enabled;
  final VoidCallback onAcknowledge;
  final VoidCallback onSnooze;
  final VoidCallback onResolve;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Material(
      color: palette.colors.ink,
      borderRadius: BorderRadius.circular(ShiftRadii.control),
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.medium,
          vertical: ShiftSpacing.small,
        ),
        child: Row(
          children: <Widget>[
            Text(
              '${formatScaleCount(count)} selected',
              style: ShiftTypography.label.toTextStyle(
                color: palette.colors.surface,
                platform: palette.platform,
              ),
            ),
            const Spacer(),
            TextButton(
              onPressed: enabled ? onAcknowledge : null,
              style: TextButton.styleFrom(
                foregroundColor: palette.colors.brandFill,
                visualDensity: VisualDensity.compact,
              ),
              child: const Text('Ack'),
            ),
            TextButton(
              onPressed: enabled ? onSnooze : null,
              style: TextButton.styleFrom(
                foregroundColor: palette.colors.surface,
                visualDensity: VisualDensity.compact,
              ),
              child: const Text('Snooze'),
            ),
            TextButton(
              onPressed: enabled ? onResolve : null,
              style: TextButton.styleFrom(
                foregroundColor: palette.colors.surface,
                visualDensity: VisualDensity.compact,
              ),
              child: const Text('Resolve'),
            ),
          ],
        ),
      ),
    );
  }
}
