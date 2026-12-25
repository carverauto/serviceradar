import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/device_icons.dart';
import '../theme/shift_theme.dart';

export '../theme/device_icons.dart' show DeviceBadgeStatus, ShiftDeviceIcons;

/// Renders one of the bundled ServiceRadar device SVGs tinted to Shift ink
/// or muted tone, with an optional offline (red) or unknown (grey) badge.
class DeviceIconWidget extends StatelessWidget {
  const DeviceIconWidget({
    super.key,
    required this.kind,
    this.size = 24,
    this.muted = false,
    this.color,
    this.badge = DeviceBadgeStatus.none,
    this.semanticsLabel,
  });

  final String? kind;
  final double size;
  final bool muted;
  final Color? color;
  final DeviceBadgeStatus badge;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final resolvedKind = ShiftDeviceIcons.resolveDeviceKind(kind);
    final assetPath = ShiftDeviceIcons.assetPathForKind(resolvedKind);
    final iconColor =
        color ?? (muted ? palette.colors.muted : palette.colors.ink);

    final glyph = SvgPicture.asset(
      assetPath,
      width: size,
      height: size,
      colorFilter: ColorFilter.mode(iconColor, BlendMode.srcIn),
      semanticsLabel: semanticsLabel,
    );

    if (badge == DeviceBadgeStatus.none) {
      return SizedBox(width: size, height: size, child: glyph);
    }

    final badgeColor = switch (badge) {
      DeviceBadgeStatus.offline => palette.status.critical.fill,
      DeviceBadgeStatus.unknown => palette.status.unknown.fill,
      DeviceBadgeStatus.none => Colors.transparent,
    };
    final badgeSize = (size * 0.38).clamp(8.0, 12.0);
    final badgeRing = (badgeSize * 0.18).clamp(1.5, 2.5);
    final badgeLabel = badge == DeviceBadgeStatus.offline
        ? 'Offline'
        : 'Unknown';

    return Semantics(
      label: semanticsLabel == null
          ? badgeLabel
          : '$semanticsLabel, $badgeLabel',
      child: SizedBox(
        width: size,
        height: size,
        child: Stack(
          clipBehavior: Clip.none,
          children: <Widget>[
            glyph,
            Positioned(
              right: -badgeRing * 0.5,
              bottom: -badgeRing * 0.5,
              child: Container(
                key: ValueKey<String>('device_badge_${badge.name}'),
                width: badgeSize,
                height: badgeSize,
                decoration: BoxDecoration(
                  color: badgeColor,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: palette.colors.surface,
                    width: badgeRing,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
