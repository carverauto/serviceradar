import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

import 'home_state_model.dart';

/// Data model for one cell inside [HomeCountTripletGrid].
class HomeCountCellData {
  const HomeCountCellData({
    required this.label,
    required this.value,
    this.valueSuffix,
    required this.caption,
    this.secondaryCaption,
    required this.isWarning,
    this.onTap,
  });

  final String label;
  final String value;
  final String? valueSuffix;
  final String caption;
  final String? secondaryCaption;
  final bool isWarning;
  final VoidCallback? onTap;
}

/// Top overview triplet (`Devices`, `Cameras`, `Services`) for [HomeCounts].
List<HomeCountCellData> homeTopMetrics(
  HomeCounts counts, {
  VoidCallback? onOpenDevices,
  VoidCallback? onOpenCameras,
  VoidCallback? onOpenServices,
  VoidCallback? onOpenExplore,
}) {
  return <HomeCountCellData>[
    HomeCountCellData(
      label: 'Devices',
      value: '${counts.devicesOnline}',
      valueSuffix: counts.devicesTotal > 0 ? 'of ${counts.devicesTotal}' : null,
      caption: counts.devicesOffline > 0
          ? '${counts.devicesOffline} offline'
          : 'online',
      isWarning: counts.devicesOffline > 0,
      onTap: onOpenDevices,
    ),
    HomeCountCellData(
      label: 'Cameras',
      value: '${counts.camerasOnline}',
      valueSuffix: counts.camerasTotal > 0 ? 'of ${counts.camerasTotal}' : null,
      caption: counts.camerasOffline > 0
          ? '${counts.camerasOffline} offline'
          : 'online',
      isWarning: counts.camerasOffline > 0,
      onTap: onOpenCameras,
    ),
    HomeCountCellData(
      label: 'Services',
      value: '${counts.servicesUp}',
      valueSuffix: counts.servicesTotal > 0
          ? 'of ${counts.servicesTotal}'
          : null,
      caption: counts.servicesDown > 0
          ? '${counts.servicesDown} not available'
          : 'available',
      isWarning: counts.servicesDown > 0,
      onTap: onOpenServices ?? onOpenExplore,
    ),
  ];
}

/// Bottom overview triplet (`Requests`, `Risk`, `Events`) for [HomeCounts].
List<HomeCountCellData> homeBottomMetrics(
  HomeCounts counts, {
  VoidCallback? onOpenRequests,
  VoidCallback? onOpenRisk,
  VoidCallback? onOpenEvents,
  VoidCallback? onOpenExplore,
  VoidCallback? onOpenDevices,
}) {
  final failRate = counts.requestsTotal > 0
      ? '${((counts.requestsFailed / counts.requestsTotal) * 100).toStringAsFixed(1)}%'
      : '0%';
  return <HomeCountCellData>[
    HomeCountCellData(
      label: 'Requests',
      value: failRate,
      caption: counts.requestsFailed > 0
          ? 'failed, ${counts.requestsFailed} errors'
          : 'failed, last hour',
      isWarning: counts.requestsFailed > 0,
      onTap: onOpenRequests ?? onOpenExplore,
    ),
    HomeCountCellData(
      label: 'Risk',
      value: '${counts.riskHighCount}',
      valueSuffix: counts.riskHighCount == 1 ? 'device' : 'devices',
      caption: counts.riskHighCount > 0 ? 'at high risk' : 'none flagged',
      isWarning: counts.riskHighCount > 0,
      onTap: onOpenRisk ?? onOpenDevices,
    ),
    HomeCountCellData(
      label: 'Events',
      value: '${counts.eventsLast12h}',
      caption: 'in 12 hours',
      isWarning: false,
      onTap: onOpenEvents ?? onOpenExplore,
    ),
  ];
}

/// Hairline-separated, borderless three-column summary grid matching the
/// approved Shift Home Overview layout (no boxed cards).
class HomeCountTripletGrid extends StatelessWidget {
  const HomeCountTripletGrid({
    super.key,
    required this.items,
    this.showBottomDivider = false,
  });

  final List<HomeCountCellData> items;
  final bool showBottomDivider;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            for (var i = 0; i < items.length; i++) ...<Widget>[
              if (i > 0) const SizedBox(width: ShiftSpacing.medium),
              Expanded(child: _CountCell(data: items[i])),
            ],
          ],
        ),
        if (showBottomDivider)
          Divider(height: 1, thickness: 1, color: palette.colors.line),
      ],
    );
  }
}

class _CountCell extends StatelessWidget {
  const _CountCell({required this.data});

  final HomeCountCellData data;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final labelStyle = ShiftTypography.label.toTextStyle(
      color: palette.colors.ink,
      platform: palette.platform,
      weightOverride: FontWeight.w600,
    );
    final captionColor = data.isWarning
        ? palette.status.critical.foreground
        : palette.colors.muted;
    final captionStyle = ShiftTypography.caption.toTextStyle(
      color: captionColor,
      platform: palette.platform,
      weightOverride: data.isWarning ? FontWeight.w600 : FontWeight.w400,
    );

    return InkWell(
      onTap: data.onTap,
      borderRadius: BorderRadius.circular(ShiftRadii.small),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              data.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: labelStyle,
            ),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text.rich(
                TextSpan(
                  children: <InlineSpan>[
                    TextSpan(
                      text: data.value,
                      style: ShiftTypography.narrow.dayFigure.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                    if (data.valueSuffix != null &&
                        data.valueSuffix!.isNotEmpty) ...<InlineSpan>[
                      const TextSpan(text: ' '),
                      TextSpan(text: data.valueSuffix!, style: labelStyle),
                    ],
                  ],
                ),
                maxLines: 1,
              ),
            ),
            const SizedBox(height: 1),
            Text(
              data.caption,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: captionStyle,
            ),
            if (data.secondaryCaption != null &&
                data.secondaryCaption!.isNotEmpty)
              Text(
                data.secondaryCaption!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
