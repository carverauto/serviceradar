import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

/// Determines whether [alerts] represent a single underlying cause.
///
/// Per folder 7 convention:
/// - Single alert -> single cause (`"Acknowledge"`).
/// - Multiple alerts spanning multiple devices -> NOT single cause (`"Show"`).
/// - Multiple alerts on the same single device with the same title -> single
///   cause (`"Acknowledge"`).
/// - Multiple alerts on the same device with distinct titles or missing device
///   UIDs -> NOT single cause (`"Show"`).
bool isSingleCauseAlertSet(List<AlertRecord> alerts) {
  if (alerts.length <= 1) return alerts.length == 1;

  final deviceKeys = <String>{};
  final causeKeys = <String>{};
  for (final alert in alerts) {
    final uid = alert.deviceUid?.trim();
    if (uid == null || uid.isEmpty) {
      return false;
    }
    deviceKeys.add(uid);
    causeKeys.add(alert.title.trim().toLowerCase());
  }
  return deviceKeys.length == 1 && causeKeys.length == 1;
}

/// Returns a stable signature for a set of unacknowledged alert IDs.
String unackAlertSetSignature(List<AlertRecord> alerts) {
  final ids = alerts.map((a) => a.id).toSet().toList()..sort();
  return ids.join(',');
}

/// Formats the headline shown on [UnackAlertBar], capping counts above 99.
String formatUnackAlertBarTitle(List<AlertRecord> alerts) {
  if (alerts.length == 1) return alerts.first.title;
  if (alerts.length > 99) return '99+ critical alerts';
  return '${alerts.length} critical alerts';
}

/// Floating critical unacknowledged alert bar shown above the navigation bar
/// on non-Alerts tabs.
///
/// Renders as a floating pill on iOS/macOS and a full-width strip on Android.
/// Action label is `"Acknowledge"` ONLY when [alerts] share a single cause;
/// otherwise `"Show"`. Users can swipe left or right to dismiss the bar.
class UnackAlertBar extends StatefulWidget {
  const UnackAlertBar({
    super.key,
    required this.alerts,
    required this.onShow,
    required this.onAcknowledge,
    this.onDismiss,
  });

  final List<AlertRecord> alerts;
  final VoidCallback onShow;
  final VoidCallback onAcknowledge;
  final VoidCallback? onDismiss;

  @override
  State<UnackAlertBar> createState() => _UnackAlertBarState();
}

class _UnackAlertBarState extends State<UnackAlertBar> {
  String? _dismissedSignature;

  @override
  Widget build(BuildContext context) {
    final alerts = widget.alerts;
    if (alerts.isEmpty) return const SizedBox.shrink();

    final signature = unackAlertSetSignature(alerts);
    if (_dismissedSignature == signature) return const SizedBox.shrink();

    final palette = ShiftPalette.of(context);
    final isApple =
        palette.platform == TargetPlatform.iOS ||
        palette.platform == TargetPlatform.macOS;
    final singleCause = isSingleCauseAlertSet(alerts);
    final actionLabel = singleCause ? 'Acknowledge' : 'Show';
    final onAction = singleCause ? widget.onAcknowledge : widget.onShow;

    final title = formatUnackAlertBarTitle(alerts);
    final subtitle = singleCause
        ? 'Unacknowledged critical alert'
        : 'Across multiple devices or causes';

    final barContent = Material(
      color: palette.field.critical,
      borderRadius: isApple ? BorderRadius.circular(999) : BorderRadius.zero,
      elevation: isApple ? 4 : 0,
      shadowColor: Colors.black.withValues(alpha: 0.28),
      child: InkWell(
        onTap: widget.onShow,
        borderRadius: isApple ? BorderRadius.circular(999) : BorderRadius.zero,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: isApple ? ShiftSpacing.side : ShiftSpacing.medium,
            vertical: 10,
          ),
          child: Row(
            children: <Widget>[
              Icon(
                Icons.warning_amber_rounded,
                size: 20,
                color: palette.field.ink,
              ),
              const SizedBox(width: ShiftSpacing.small),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.label.toTextStyle(
                        color: palette.field.ink,
                        platform: palette.platform,
                        weightOverride: FontWeight.w600,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.field.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: ShiftSpacing.small),
              // Neutral high-contrast button — never red/green on a red field.
              OutlinedButton(
                key: ValueKey<String>(
                  singleCause
                      ? 'unack_bar_ack_button'
                      : 'unack_bar_show_button',
                ),
                onPressed: onAction,
                style: OutlinedButton.styleFrom(
                  foregroundColor: palette.field.ink,
                  backgroundColor: palette.field.selected,
                  side: BorderSide(color: palette.field.outline, width: 1),
                  shape: const StadiumBorder(),
                  minimumSize: Size(palette.minTapTarget, palette.minTapTarget),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  textStyle: ShiftTypography.label.toTextStyle(
                    platform: palette.platform,
                    weightOverride: FontWeight.w600,
                  ),
                ),
                child: Text(actionLabel),
              ),
            ],
          ),
        ),
      ),
    );

    return Semantics(
      liveRegion: true,
      container: true,
      label: '$title. $subtitle. Button: $actionLabel. Swipe to dismiss.',
      child: Dismissible(
        key: ValueKey<String>('unack_alert_bar_dismissible_$signature'),
        direction: DismissDirection.horizontal,
        onDismissed: (_) {
          setState(() => _dismissedSignature = signature);
          widget.onDismiss?.call();
        },
        child: Padding(
          key: ValueKey<String>(
            isApple
                ? 'unack_alert_bar_ios_pill'
                : 'unack_alert_bar_android_strip',
          ),
          padding: isApple
              ? const EdgeInsets.fromLTRB(
                  ShiftSpacing.medium,
                  0,
                  ShiftSpacing.medium,
                  ShiftSpacing.small,
                )
              : EdgeInsets.zero,
          child: barContent,
        ),
      ),
    );
  }
}
