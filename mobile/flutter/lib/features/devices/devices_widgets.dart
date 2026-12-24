import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/device.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/device_icon_widget.dart';
import '../../widgets/shift_rows.dart';
import 'device_models.dart';

/// Server-backed search bar for devices (`hostname`, `ip`, `name`).
class DeviceSearchBar extends StatelessWidget {
  const DeviceSearchBar({
    super.key,
    required this.controller,
    required this.onChanged,
    this.onSubmitted,
    this.onClear,
    this.hintText = 'Search hostname, IP, or name',
  });

  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onClear;
  final String hintText;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.small,
        ShiftSpacing.side,
        ShiftSpacing.small,
      ),
      child: TextField(
        key: const ValueKey<String>('devices_search_field'),
        controller: controller,
        onChanged: onChanged,
        onSubmitted: onSubmitted,
        textInputAction: TextInputAction.search,
        style: ShiftTypography.body.toTextStyle(
          color: palette.colors.ink,
          platform: palette.platform,
        ),
        decoration: InputDecoration(
          hintText: hintText,
          hintStyle: ShiftTypography.detail.toTextStyle(
            color: palette.colors.muted,
            platform: palette.platform,
          ),
          prefixIcon: Icon(
            Icons.search_rounded,
            size: 20,
            color: palette.colors.muted,
          ),
          suffixIcon: controller.text.isNotEmpty
              ? IconButton(
                  key: const ValueKey<String>('devices_search_clear'),
                  tooltip: 'Clear search',
                  onPressed: () {
                    controller.clear();
                    onChanged('');
                    onClear?.call();
                  },
                  icon: Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: palette.colors.muted,
                  ),
                )
              : null,
          filled: true,
          fillColor: palette.colors.surface,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: ShiftSpacing.medium,
            vertical: 12,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(ShiftRadii.control),
            borderSide: BorderSide(color: palette.colors.line),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(ShiftRadii.control),
            borderSide: BorderSide(color: palette.colors.line),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(ShiftRadii.control),
            borderSide: BorderSide(color: palette.colors.brand, width: 1.5),
          ),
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

/// Calm summary row linking to online devices (capped at <=100 on drill-in).
class OnlineSummaryRow extends StatelessWidget {
  const OnlineSummaryRow({super.key, required this.count, required this.onTap});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return ShiftRow(
      key: const ValueKey<String>('online_summary_row'),
      title: 'Online devices',
      value: '$count',
      leading: Icon(
        Icons.check_circle_outline_rounded,
        size: 20,
        color: palette.status.ok.foreground,
      ),
      trailing: ShiftTrailing.chevron,
      onTap: onTap,
    );
  }
}

/// Worst-first grouping switcher (`Type`, `Network`, `Vendor`, `Site`).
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
    final palette = ShiftPalette.of(context);
    final options = <DeviceGroupBy>[
      DeviceGroupBy.type,
      DeviceGroupBy.network,
      DeviceGroupBy.vendor,
      if (includeSite) DeviceGroupBy.site,
    ];

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      child: Row(
        children: <Widget>[
          for (var i = 0; i < options.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: ShiftSpacing.small),
            ChoiceChip(
              key: ValueKey<String>('group_by_${options[i].name}'),
              label: Text(options[i].label),
              selected: selected == options[i],
              onSelected: (_) => onSelected(options[i]),
              showCheckmark: false,
              backgroundColor: palette.colors.surface,
              selectedColor: palette.colors.ink,
              labelStyle: ShiftTypography.label.toTextStyle(
                color: selected == options[i]
                    ? palette.colors.surface
                    : palette.colors.ink,
                platform: palette.platform,
              ),
              side: BorderSide(
                color: selected == options[i]
                    ? palette.colors.ink
                    : palette.colors.line,
              ),
              shape: const StadiumBorder(),
            ),
          ],
        ],
      ),
    );
  }
}

/// 24-hour wave chart showing devices that went offline (`availability_changed_at`).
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
    final maxY = peak <= 1 ? 2.0 : (peak * 1.25);

    final lineColor = total > 0
        ? palette.status.critical.fill
        : palette.colors.muted;

    return Container(
      key: const ValueKey<String>('went_offline_wave_chart'),
      margin: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.medium,
        ShiftSpacing.medium,
        ShiftSpacing.medium,
        ShiftSpacing.small,
      ),
      decoration: BoxDecoration(
        color: palette.colors.surface,
        borderRadius: BorderRadius.circular(ShiftRadii.surface),
        border: Border.all(color: palette.colors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  'Went offline in 24 h',
                  style: ShiftTypography.heading.toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  ),
                ),
              ),
              Text(
                '$total',
                style: ShiftTypography.narrow.figure.toTextStyle(
                  color: total > 0
                      ? palette.status.critical.foreground
                      : palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ],
          ),
          const SizedBox(height: ShiftSpacing.small),
          Semantics(
            label: '$total devices went offline in the last 24 hours',
            child: SizedBox(
              height: 68,
              child: LineChart(
                LineChartData(
                  minX: 0,
                  maxX: 23,
                  minY: 0,
                  maxY: maxY,
                  gridData: const FlGridData(show: false),
                  titlesData: const FlTitlesData(show: false),
                  borderData: FlBorderData(show: false),
                  lineTouchData: const LineTouchData(enabled: false),
                  lineBarsData: <LineChartBarData>[
                    LineChartBarData(
                      spots: <FlSpot>[
                        for (var i = 0; i < normalized.length; i++)
                          FlSpot(i.toDouble(), normalized[i].toDouble()),
                      ],
                      isCurved: true,
                      preventCurveOverShooting: true,
                      color: lineColor,
                      barWidth: 2,
                      dotData: const FlDotData(show: false),
                      belowBarData: BarAreaData(
                        show: true,
                        color: lineColor.withValues(alpha: 0.14),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: ShiftSpacing.xsmall),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Text(
                '24h ago',
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
              Text(
                'Now',
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
