import 'package:material_ui/material_ui.dart';

import '../../core/models/device.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/device_icon_widget.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import 'device_models.dart';

/// Maps a normalized device group label (e.g. `Access points`, `Desk phones`)
/// to one of the 29 bundled SVG icon kinds.
String deviceIconKindForGroupLabel(String label) {
  final lower = label.trim().toLowerCase();
  const overrides = <String, String>{
    'access points': 'access-point',
    'switches': 'switch',
    'cameras': 'camera',
    'desk phones': 'desk-phone',
    'phones': 'phone',
    'servers': 'server',
    'routers': 'router',
    'firewalls': 'firewall',
    'desktops': 'desktop',
    'laptops': 'laptop',
    'tablets': 'tablet',
    'printers': 'printer',
    'storage': 'storage',
    'hypervisors': 'hypervisor',
    'virtual machines': 'virtual-machine',
    'load balancers': 'load-balancer',
    'ups': 'ups',
    'ups and power': 'ups',
    'sensors': 'sensor',
    'iot devices': 'iot',
    'containers': 'container',
    'wi-fi controllers': 'wifi-controller',
    'wifi controllers': 'wifi-controller',
    'recorders': 'recorder',
    'hubs': 'router',
    'other devices': 'unknown',
  };
  final direct = overrides[lower];
  if (direct != null) return direct;

  final resolved = ShiftDeviceIcons.resolveDeviceKind(lower);
  if (resolved != ShiftDeviceIcons.fallbackKind) return resolved;

  if (lower.endsWith('es')) {
    final stem = ShiftDeviceIcons.resolveDeviceKind(
      lower.substring(0, lower.length - 2),
    );
    if (stem != ShiftDeviceIcons.fallbackKind) return stem;
  }
  if (lower.endsWith('s')) {
    final stem = ShiftDeviceIcons.resolveDeviceKind(
      lower.substring(0, lower.length - 1),
    );
    if (stem != ShiftDeviceIcons.fallbackKind) return stem;
  }
  return ShiftDeviceIcons.fallbackKind;
}

/// Server-backed pill search bar for devices (`hostname`, `ip`, `name`, type,
/// or vendor), reusing [ShiftPillSearchField].
class DeviceSearchBar extends StatelessWidget {
  const DeviceSearchBar({
    super.key,
    required this.controller,
    required this.onChanged,
    this.onSubmitted,
    this.onClear,
    this.hintText = 'Name, address, type or vendor',
  });

  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onClear;
  final String hintText;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        0,
        ShiftSpacing.side,
        ShiftSpacing.xsmall,
      ),
      child: KeyedSubtree(
        key: const ValueKey<String>('devices_search_field'),
        child: ShiftPillSearchField(
          controller: controller,
          hintText: hintText,
          onChanged: onChanged,
          onSubmitted: onSubmitted,
          onClear: onClear,
        ),
      ),
    );
  }
}

/// Device list row with 29-SVG [DeviceIconWidget], status badge, and
/// [MiddleEllipsisText] for long hostnames.
class DeviceRow extends StatelessWidget {
  const DeviceRow({
    super.key,
    required this.device,
    required this.now,
    this.onTap,
  });

  final DeviceRecord device;
  final DateTime now;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final presence = effectiveDevicePresence(device, now);
    final badge = switch (presence) {
      DevicePresence.offline => DeviceBadgeStatus.offline,
      DevicePresence.unknown ||
      DevicePresence.notSeenOver30Days => DeviceBadgeStatus.unknown,
      DevicePresence.online => DeviceBadgeStatus.none,
    };
    final isMuted =
        presence == DevicePresence.notSeenOver30Days ||
        presence == DevicePresence.unknown;

    final subtitleParts = <String>[
      if (device.ip != null && device.ip!.trim().isNotEmpty) device.ip!.trim(),
      if (presence == DevicePresence.offline)
        'Offline'
      else if (presence == DevicePresence.notSeenOver30Days)
        'Not seen >30d'
      else if (presence == DevicePresence.unknown)
        'Unknown',
    ];

    return ShiftRow(
      key: ValueKey<String>('device_row_${device.uid}'),
      title: device.displayName,
      subtitle: subtitleParts.join(' · '),
      leading: DeviceIconWidget(
        kind: device.deviceType,
        size: 24,
        muted: isMuted,
        badge: badge,
        semanticsLabel: device.kind.name,
      ),
      middleEllipsisTitle: true,
      trailing: ShiftTrailing.chevron,
      onTap: onTap,
    );
  }
}

/// Quiet grey folded row for devices not seen for over 30 days.
///
/// Never styled red so historical stale inventory does not alarm operators.
class QuietNotSeenRow extends StatelessWidget {
  const QuietNotSeenRow({
    super.key,
    required this.count,
    required this.onTap,
    this.expanded = false,
  });

  final int count;
  final VoidCallback onTap;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return InkWell(
      key: const ValueKey<String>('quiet_not_seen_30d_row'),
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
        padding: const EdgeInsets.symmetric(
          horizontal: ShiftSpacing.medium,
          vertical: 12,
        ),
        decoration: BoxDecoration(
          color: palette.colors.subtle,
          borderRadius: BorderRadius.circular(ShiftRadii.control),
        ),
        child: Row(
          children: <Widget>[
            Icon(
              Icons.schedule_rounded,
              size: 18,
              color: palette.status.unknown.foreground,
            ),
            const SizedBox(width: ShiftSpacing.small),
            Expanded(
              child: Text(
                '$count not seen for over 30 days',
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.status.unknown.foreground,
                  platform: palette.platform,
                ),
              ),
            ),
            Icon(
              expanded
                  ? Icons.expand_less_rounded
                  : Icons.chevron_right_rounded,
              size: 20,
              color: palette.status.unknown.foreground,
            ),
          ],
        ),
      ),
    );
  }
}

/// Calm summary row linking to online devices (capped at <=100 on drill-in),
/// matching the Shift mockup checkmark row (`300 online` /
/// `50,000 online, 50 unknown`).
class OnlineSummaryRow extends StatelessWidget {
  const OnlineSummaryRow({
    super.key,
    required this.count,
    required this.onTap,
    this.unknownCount = 0,
  });

  final int count;
  final int unknownCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final labelStyle = ShiftTypography.body
        .toTextStyle(color: palette.colors.ink, platform: palette.platform)
        .copyWith(fontSize: 16, fontWeight: FontWeight.w600);

    return InkWell(
      key: const ValueKey<String>('online_summary_row'),
      onTap: onTap,
      splashColor: palette.colors.selected,
      highlightColor: palette.colors.selected,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: palette.minTapTarget + 2),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: ShiftSpacing.side,
            vertical: 10,
          ),
          child: Row(
            children: <Widget>[
              Icon(
                Icons.check_circle_outline_rounded,
                size: 22,
                color: palette.colors.muted,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Row(
                  children: <Widget>[
                    if (count > 0 || unknownCount == 0)
                      Flexible(
                        child: Text(
                          '${formatDeviceCount(count)} online',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: labelStyle,
                        ),
                      ),
                    if (unknownCount > 0)
                      Flexible(
                        child: Text(
                          count > 0
                              ? ', ${formatDeviceCount(unknownCount)} unknown'
                              : '${formatDeviceCount(unknownCount)} unknown',
                          key: const ValueKey<String>('devices_unknown_note'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: labelStyle,
                        ),
                      ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: palette.colors.muted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Worst-first grouping switcher (`Type`, `Network`, `Vendor`, `Site`)
/// reusing [ShiftPillSegmentedControl].
class DeviceGroupBySwitcher extends StatelessWidget {
  const DeviceGroupBySwitcher({
    super.key,
    required this.selected,
    required this.includeSite,
    required this.onSelected,
  });

  final DeviceGroupBy selected;
  final bool includeSite;
  final ValueChanged<DeviceGroupBy> onSelected;

  @override
  Widget build(BuildContext context) {
    final options = <DeviceGroupBy>[
      DeviceGroupBy.type,
      DeviceGroupBy.network,
      DeviceGroupBy.vendor,
      if (includeSite) DeviceGroupBy.site,
    ];

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      child: Stack(
        fit: StackFit.passthrough,
        children: <Widget>[
          ShiftPillSegmentedControl<DeviceGroupBy>(
            options: <ShiftSegmentOption<DeviceGroupBy>>[
              for (final opt in options)
                ShiftSegmentOption<DeviceGroupBy>(value: opt, label: opt.label),
            ],
            selected: selected,
            onChanged: onSelected,
          ),
          // Transparent non-blocking key markers aligned over each segment pill
          // so existing ValueKey('group_by_*') selectors stay accurate.
          Positioned.fill(
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Row(
                    children: <Widget>[
                      for (final opt in options)
                        Expanded(
                          child: SizedBox.expand(
                            key: ValueKey<String>('group_by_${opt.name}'),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Hairline-separated device group breakdown row matching the Shift Devices
/// mockup (`Access points / 300 offline, 100 online / [====-] / 400 >`).
class DeviceGroupBreakdownRow extends StatelessWidget {
  const DeviceGroupBreakdownRow({
    super.key,
    required this.group,
    required this.maxGroupTotal,
    required this.showIcon,
    required this.onTap,
  });

  final DeviceGroupSummary group;
  final int maxGroupTotal;
  final bool showIcon;
  final VoidCallback onTap;

  String _subtitle() {
    final parts = <String>[
      if (group.offlineCount > 0)
        '${formatDeviceCount(group.offlineCount)} offline',
      if (group.onlineCount > 0 ||
          (group.offlineCount == 0 && group.unknownCount == 0))
        '${formatDeviceCount(group.onlineCount)} online',
      if (group.unknownCount > 0)
        '${formatDeviceCount(group.unknownCount)} unknown',
    ];
    return parts.join(', ');
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isDark = palette.brightness == Brightness.dark;
    const maxBarWidth = 64.0;
    const barHeight = 10.0;

    final safeMax = maxGroupTotal <= 0 ? 1 : maxGroupTotal;
    final totalRatio = (group.totalCount / safeMax).clamp(0.0, 1.0);
    final trackWidth = group.totalCount <= 0
        ? 0.0
        : (totalRatio * maxBarWidth).clamp(5.0, maxBarWidth);
    final offlineRatio = group.totalCount <= 0
        ? 0.0
        : (group.offlineCount / group.totalCount).clamp(0.0, 1.0);
    final offlineWidth = group.offlineCount <= 0
        ? 0.0
        : (offlineRatio * trackWidth).clamp(3.0, trackWidth);

    final trackColor = palette.colors.muted.withValues(
      alpha: isDark ? 0.34 : 0.28,
    );
    final offlineFillColor = palette.colors.ink.withValues(
      alpha: isDark ? 0.78 : 0.74,
    );

    return InkWell(
      onTap: onTap,
      splashColor: palette.colors.selected,
      highlightColor: palette.colors.selected,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 54),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: ShiftSpacing.side,
            vertical: 8,
          ),
          child: Row(
            children: <Widget>[
              if (showIcon) ...<Widget>[
                SizedBox(
                  width: 30,
                  height: 30,
                  child: Center(
                    child: DeviceIconWidget(
                      kind: deviceIconKindForGroupLabel(group.label),
                      size: 26,
                      color: palette.colors.ink,
                      semanticsLabel: group.label,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
              ],
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      group.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.heading
                          .toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          )
                          .copyWith(fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      _subtitle(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.detail
                          .toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          )
                          .copyWith(fontSize: 14),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: maxBarWidth,
                height: barHeight,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Stack(
                    alignment: Alignment.centerLeft,
                    children: <Widget>[
                      Container(
                        width: trackWidth,
                        height: 3.5,
                        decoration: BoxDecoration(
                          color: trackColor,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      if (offlineWidth > 0)
                        Container(
                          width: offlineWidth,
                          height: barHeight,
                          decoration: BoxDecoration(
                            color: offlineFillColor,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 52,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: Text(
                    formatDeviceCount(group.totalCount),
                    maxLines: 1,
                    style: ShiftTypography.narrow.rowFigure
                        .toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        )
                        .copyWith(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: palette.colors.muted,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 24-hour crimson vertical bar chart on a hairline baseline matching the Shift
/// Devices mockup (`24 h ago`, `12 h ago`, `now`).
class WentOfflineWaveChart extends StatelessWidget {
  const WentOfflineWaveChart({super.key, required this.buckets});

  final List<int> buckets;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final normalized = buckets.length == 24
        ? buckets
        : List<int>.generate(24, (i) => i < buckets.length ? buckets[i] : 0);
    final peak = normalized.fold<int>(0, (a, b) => a > b ? a : b);
    final total = normalized.fold<int>(0, (a, b) => a + b);
    final barColor = palette.status.critical.fill;
    final baselineColor = palette.colors.muted.withValues(alpha: 0.45);
    final labelStyle = ShiftTypography.caption
        .toTextStyle(color: palette.colors.muted, platform: palette.platform)
        .copyWith(fontSize: 12);

    const chartHeight = 40.0;

    return Padding(
      key: const ValueKey<String>('went_offline_wave_chart'),
      padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      child: Semantics(
        label: '$total devices went offline in the last 24 hours',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SizedBox(
              height: chartHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  for (var i = 0; i < normalized.length; i++)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2.5),
                        child: _WaveBar(
                          count: normalized[i],
                          peak: peak,
                          maxHeight: chartHeight - 2,
                          color: barColor,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Container(height: 1, color: baselineColor),
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                Text('24 h ago', style: labelStyle),
                Text('12 h ago', style: labelStyle),
                Text('now', style: labelStyle),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _WaveBar extends StatelessWidget {
  const _WaveBar({
    required this.count,
    required this.peak,
    required this.maxHeight,
    required this.color,
  });

  final int count;
  final int peak;
  final double maxHeight;
  final Color color;

  @override
  Widget build(BuildContext context) {
    if (count <= 0 || peak <= 0) {
      return const SizedBox.shrink();
    }
    final height = ((count / peak) * maxHeight).clamp(3.0, maxHeight);
    return Container(
      height: height,
      decoration: BoxDecoration(
        color: color,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(2)),
      ),
    );
  }
}
