import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_state_field.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

import 'home_dashboard_switcher.dart';
import 'home_overview_grid.dart';
import 'home_state_model.dart';
import 'one_day_lanes.dart';
import 'order_of_failure_chart.dart';

/// Home Variant A screen featuring a `<50%` viewport [ShiftStateField] verdict
/// header, outage [OrderOfFailureChart], two 3-up overview count grids, aligned
/// 24h [OneDayLanes], and the last 12 hours of events.
class HomeScreen extends ConsumerWidget {
  const HomeScreen({
    super.key,
    this.onOpenAlert,
    this.onOpenAlertsTab,
    this.onOpenDevicesTab,
    this.onOpenCamerasTab,
    this.onOpenExploreTab,
    this.onOpenSettings,
    this.onOpenEventDevice,
    this.canViewDevices = true,
    this.canViewAlerts = true,
  });

  final ValueChanged<AlertRecord>? onOpenAlert;
  final VoidCallback? onOpenAlertsTab;
  final VoidCallback? onOpenDevicesTab;
  final VoidCallback? onOpenCamerasTab;
  final VoidCallback? onOpenExploreTab;
  final VoidCallback? onOpenSettings;
  final ValueChanged<String>? onOpenEventDevice;
  final bool canViewDevices;
  final bool canViewAlerts;

  Future<void> _showSnoozeSheet(
    BuildContext context,
    WidgetRef ref,
    AlertRecord alert,
  ) async {
    const options = <(String, Duration)>[
      ('15 minutes', Duration(minutes: 15)),
      ('1 hour', Duration(hours: 1)),
      ('4 hours', Duration(hours: 4)),
      ('24 hours', Duration(hours: 24)),
    ];
    final choice = await showModalBottomSheet<Duration>(
      context: context,
      useSafeArea: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const ShiftSectionHeader(title: 'Snooze alert'),
            for (final (label, duration) in options) ...<Widget>[
              ShiftRow(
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
    if (choice != null) {
      await ref
          .read(alertsControllerProvider.notifier)
          .performAction(
            alertId: alert.id,
            action: AlertActionType.snooze,
            snoozeDuration: choice,
          );
    }
  }

  List<Widget> _buildHeaderActions(
    BuildContext context,
    WidgetRef ref,
    HomeVerdict verdict,
    ShiftPalette palette,
  ) {
    final isSolidField =
        verdict.fieldState == ShiftFieldState.critical ||
        verdict.fieldState == ShiftFieldState.calm;

    // Invariant: NEVER place a red or green button on a red field.
    ButtonStyle primaryStyle() {
      if (verdict.fieldState == ShiftFieldState.critical) {
        return FilledButton.styleFrom(
          backgroundColor: palette.field.ink,
          foregroundColor: palette.field.onCriticalButton,
          shape: const StadiumBorder(),
          minimumSize: Size(palette.minTapTarget, palette.minTapTarget),
        );
      }
      if (verdict.fieldState == ShiftFieldState.calm) {
        return FilledButton.styleFrom(
          backgroundColor: palette.field.ink,
          foregroundColor: palette.field.onCalmButton,
          shape: const StadiumBorder(),
          minimumSize: Size(palette.minTapTarget, palette.minTapTarget),
        );
      }
      return FilledButton.styleFrom(
        backgroundColor: palette.colors.ink,
        foregroundColor: palette.colors.surface,
        shape: const StadiumBorder(),
        minimumSize: Size(palette.minTapTarget, palette.minTapTarget),
      );
    }

    ButtonStyle secondaryStyle() {
      if (isSolidField) {
        return OutlinedButton.styleFrom(
          foregroundColor: palette.field.ink,
          side: BorderSide(color: palette.field.outline, width: 1),
          shape: const StadiumBorder(),
          minimumSize: Size(palette.minTapTarget, palette.minTapTarget),
        );
      }
      return OutlinedButton.styleFrom(
        foregroundColor: palette.colors.ink,
        side: BorderSide(color: palette.colors.outline, width: 1),
        shape: const StadiumBorder(),
        minimumSize: Size(palette.minTapTarget, palette.minTapTarget),
      );
    }

    final actions = <Widget>[];
    final primaryAlert = verdict.primaryAlert;

    if (verdict.isCritical && primaryAlert != null) {
      actions.add(
        FilledButton(
          key: const ValueKey<String>('home_primary_ack_button'),
          style: primaryStyle(),
          onPressed: () {
            ref.read(alertsControllerProvider.notifier).stageBatchAck(<String>[
              primaryAlert.id,
            ]);
          },
          child: const Text('Acknowledge'),
        ),
      );
      actions.add(
        OutlinedButton(
          key: const ValueKey<String>('home_secondary_open_button'),
          style: secondaryStyle(),
          onPressed: () => onOpenAlert != null
              ? onOpenAlert!(primaryAlert)
              : onOpenAlertsTab?.call(),
          child: const Text('Open'),
        ),
      );
    } else if (verdict.isCriticalAck && primaryAlert != null) {
      actions.add(
        FilledButton(
          key: const ValueKey<String>('home_primary_open_button'),
          style: primaryStyle(),
          onPressed: () => onOpenAlert != null
              ? onOpenAlert!(primaryAlert)
              : onOpenAlertsTab?.call(),
          child: const Text('Open'),
        ),
      );
      actions.add(
        OutlinedButton(
          key: const ValueKey<String>('home_secondary_snooze_button'),
          style: secondaryStyle(),
          onPressed: () => _showSnoozeSheet(context, ref, primaryAlert),
          child: const Text('Snooze'),
        ),
      );
    } else if (verdict.isStale) {
      actions.add(
        FilledButton(
          style: primaryStyle(),
          onPressed: () async {
            await Future.wait([
              ref.read(homeDataControllerProvider.notifier).refresh(),
              ref.read(alertsControllerProvider.notifier).refresh(),
            ]);
          },
          child: Text(verdict.primaryActionLabel ?? 'Try again'),
        ),
      );
      if (verdict.secondaryActionLabel != null && onOpenAlertsTab != null) {
        actions.add(
          OutlinedButton(
            style: secondaryStyle(),
            onPressed: onOpenAlertsTab,
            child: Text(verdict.secondaryActionLabel!),
          ),
        );
      }
    } else {
      if (verdict.primaryActionLabel != null) {
        actions.add(
          FilledButton(
            style: primaryStyle(),
            onPressed: () {
              if (primaryAlert != null && onOpenAlert != null) {
                onOpenAlert!(primaryAlert);
              } else if (canViewAlerts) {
                onOpenAlertsTab?.call();
              } else {
                onOpenDevicesTab?.call();
              }
            },
            child: Text(verdict.primaryActionLabel!),
          ),
        );
      }
      if (verdict.secondaryActionLabel != null) {
        actions.add(
          OutlinedButton(
            style: secondaryStyle(),
            onPressed: () {
              if (verdict.kind == HomeVerdictKind.warning) {
                ref.read(homeDataControllerProvider.notifier).refresh();
                ref.read(alertsControllerProvider.notifier).refresh();
              } else {
                onOpenExploreTab?.call();
              }
            },
            child: Text(verdict.secondaryActionLabel!),
          ),
        );
      }
    }

    return actions;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final palette = ShiftPalette.of(context);
    final now = ref.watch(clockProvider).now();
    final homeData = ref.watch(homeDataControllerProvider);
    final alertsState = ref.watch(alertsControllerProvider);
    final pinnedHome = ref.watch(homeDashboardChoiceProvider);
    final bootstrap = ref.watch(bootstrapProvider).value;

    final effectiveCanViewDevices =
        canViewDevices &&
        (bootstrap?.features[MobileFeatureId.devices.wireName]?.reason !=
            FeatureUnavailableReason.permissionRequired);
    final effectiveCanViewAlerts =
        canViewAlerts &&
        (bootstrap?.features['alerts']?.reason !=
            FeatureUnavailableReason.permissionRequired);

    final verdict = homeData.verdictFor(
      alerts: alertsState.alerts,
      now: now,
      canViewDevices: effectiveCanViewDevices,
      canViewAlerts: effectiveCanViewAlerts,
    );

    final titleText = pinnedHome != null && pinnedHome.title.isNotEmpty
        ? pinnedHome.title
        : 'Overview';

    final appBar = AppBar(
      title: InkWell(
        key: const ValueKey<String>('home_dashboard_switcher_button'),
        borderRadius: BorderRadius.circular(ShiftRadii.small),
        onTap: () =>
            showHomeDashboardSwitcher(context, currentPinned: pinnedHome),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: ShiftSpacing.small,
            vertical: ShiftSpacing.xsmall,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Flexible(
                child: Text(
                  titleText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 4),
              const Icon(Icons.expand_more_rounded, size: 20),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        if (onOpenSettings != null)
          IconButton(
            tooltip: 'Settings',
            onPressed: onOpenSettings,
            icon: const Icon(Icons.settings_outlined),
          ),
      ],
    );

    if (verdict.isGuard) {
      return Scaffold(
        backgroundColor: palette.colors.canvas,
        appBar: appBar,
        body: ShiftEmptyView(
          key: const ValueKey<String>('home_guard_view'),
          icon: Icons.lock_person_outlined,
          title: verdict.headline,
          message: verdict.subtitle,
          actionLabel: onOpenSettings != null ? 'Settings' : null,
          onAction: onOpenSettings,
        ),
      );
    }

    final viewportHeight = MediaQuery.sizeOf(context).height;
    final headerMaxHeight = (viewportHeight * 0.48).clamp(180.0, 420.0);
    final counts = homeData.counts;

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      appBar: appBar,
      body: Column(
        children: <Widget>[
          if (alertsState.pendingBatchAck != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.xsmall,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: ShiftUndoBar(
                message: alertsState.pendingBatchAck!.alertIds.length == 1
                    ? 'Alert acknowledged'
                    : '${alertsState.pendingBatchAck!.alertIds.length} alerts acknowledged',
                onUndo: () =>
                    ref.read(alertsControllerProvider.notifier).undoBatchAck(),
                onCommit: () => ref
                    .read(alertsControllerProvider.notifier)
                    .commitBatchAck(),
              ),
            ),
          if (alertsState.routeMissingBannerVisible)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                0,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: ShiftAlert404Banner(name: alertsState.serverName),
            ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () async {
                await Future.wait([
                  ref.read(homeDataControllerProvider.notifier).refresh(),
                  ref.read(alertsControllerProvider.notifier).refresh(),
                ]);
              },
              child: ListView(
                padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: ShiftSpacing.side,
                    ),
                    child: ConstrainedBox(
                      key: const ValueKey<String>('home_header_constraints'),
                      constraints: BoxConstraints(maxHeight: headerMaxHeight),
                      child: SingleChildScrollView(
                        physics: const ClampingScrollPhysics(),
                        child: ShiftStateField(
                          state: verdict.fieldState ?? ShiftFieldState.stale,
                          verdict: verdict.headline,
                          subtitle: verdict.subtitle,
                          meta: verdict.meta,
                          animateDrain: verdict.isCritical,
                          actions: _buildHeaderActions(
                            context,
                            ref,
                            verdict,
                            palette,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (verdict.showOrderOfFailure &&
                      homeData.failureSteps.isNotEmpty) ...<Widget>[
                    const SizedBox(height: ShiftSpacing.medium),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: ShiftSpacing.side,
                      ),
                      child: OrderOfFailureChart(steps: homeData.failureSteps),
                    ),
                  ],
                  const ShiftSectionHeader(title: 'Overview · affected first'),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: ShiftSpacing.side,
                    ),
                    child: HomeCountTripletGrid(
                      items: <HomeCountCellData>[
                        HomeCountCellData(
                          label: 'Devices',
                          value: '${counts.devicesTotal}',
                          caption: counts.devicesOffline > 0
                              ? '${counts.devicesOffline} offline'
                              : 'All online',
                          isWarning: counts.devicesOffline > 0,
                          onTap: onOpenDevicesTab,
                        ),
                        HomeCountCellData(
                          label: 'Cameras',
                          value: '${counts.camerasTotal}',
                          caption: counts.camerasOffline > 0
                              ? '${counts.camerasOffline} offline'
                              : 'All online',
                          isWarning: counts.camerasOffline > 0,
                          onTap: onOpenCamerasTab,
                        ),
                        HomeCountCellData(
                          label: 'Services',
                          value: '${counts.servicesTotal}',
                          caption: counts.servicesDown > 0
                              ? '${counts.servicesDown} down'
                              : 'All healthy',
                          isWarning: counts.servicesDown > 0,
                          onTap: onOpenExploreTab,
                        ),
                      ],
                    ),
                  ),
                  if (homeData.laneSeries.isNotEmpty) ...<Widget>[
                    const SizedBox(height: ShiftSpacing.medium),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: ShiftSpacing.side,
                      ),
                      child: OneDayLanes(lanes: homeData.laneSeries),
                    ),
                  ],
                  const SizedBox(height: ShiftSpacing.medium),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: ShiftSpacing.side,
                    ),
                    child: HomeCountTripletGrid(
                      items: <HomeCountCellData>[
                        HomeCountCellData(
                          label: 'Requests',
                          value: '${counts.requestsTotal}',
                          caption: counts.requestsFailed > 0
                              ? '${counts.requestsFailed} failed'
                              : 'No failures',
                          isWarning: counts.requestsFailed > 0,
                          onTap: onOpenExploreTab,
                        ),
                        HomeCountCellData(
                          label: 'Risk',
                          value: '${counts.riskHighCount}',
                          caption: counts.riskHighCount > 0
                              ? 'High or critical'
                              : 'None flagged',
                          isWarning: counts.riskHighCount > 0,
                          onTap: onOpenDevicesTab,
                        ),
                        HomeCountCellData(
                          label: 'Events',
                          value: '${counts.eventsLast12h}',
                          caption: 'Last 12 hours',
                          isWarning: false,
                          onTap: onOpenExploreTab,
                        ),
                      ],
                    ),
                  ),
                  const ShiftSectionHeader(title: 'Last 12 hours'),
                  if (homeData.recentEvents.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: ShiftSpacing.side,
                        vertical: ShiftSpacing.small,
                      ),
                      child: Text('No events recorded in the last 12 hours.'),
                    )
                  else
                    for (final event in homeData.recentEvents) ...<Widget>[
                      ShiftRow(
                        title: event.title,
                        subtitle: event.source,
                        value: formatShortTime(event.timestamp),
                        trailing: event.deviceUid != null
                            ? ShiftTrailing.chevron
                            : ShiftTrailing.none,
                        onTap:
                            event.deviceUid != null && onOpenEventDevice != null
                            ? () => onOpenEventDevice!(event.deviceUid!)
                            : null,
                      ),
                      const ShiftHairlineDivider(),
                    ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
