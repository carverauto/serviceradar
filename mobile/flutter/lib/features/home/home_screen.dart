import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/alerts/alert_feedback.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_state_field.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

import 'home_dashboard_switcher.dart';
import 'home_overview_grid.dart';
import 'home_state_model.dart';
import 'one_day_lanes.dart';

/// Home Variant A screen matching the approved Shift mockups:
/// - Full-bleed colored verdict field (no AppBar) with inline outage chart
/// - Compact sticky status header fading in once scrolled past the hero
/// - Condensed `"Overview v"` switcher, hairline 2x3 metrics, 24h lanes
/// - Vertical-rail `"Last 12 hours"` timeline + `"Home opens with ..."` footer
class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({
    super.key,
    this.onOpenAlert,
    this.onOpenAlertsTab,
    this.onOpenDevicesTab,
    this.onOpenCamerasTab,
    this.onOpenExploreTab,
    this.onOpenTraffic,
    this.onOpenLogs,
    this.onOpenEvents,
    this.onOpenRequests,
    this.onOpenWeaknesses,
    this.onOpenServices,
    this.onOpenSettings,
    this.onOpenEventDevice,
    this.canViewDevices = true,
    this.canViewAlerts = true,
    this.pinnedDashboardBuilder,
  });

  final ValueChanged<AlertRecord>? onOpenAlert;
  final VoidCallback? onOpenAlertsTab;
  final VoidCallback? onOpenDevicesTab;
  final VoidCallback? onOpenCamerasTab;
  final VoidCallback? onOpenExploreTab;
  final VoidCallback? onOpenTraffic;
  final VoidCallback? onOpenLogs;
  final VoidCallback? onOpenEvents;
  final VoidCallback? onOpenRequests;
  final VoidCallback? onOpenWeaknesses;
  final VoidCallback? onOpenServices;
  final VoidCallback? onOpenSettings;
  final ValueChanged<String>? onOpenEventDevice;
  final bool canViewDevices;
  final bool canViewAlerts;

  /// Builds the panels of a dashboard pinned as Home, shown in place of the
  /// Overview metrics, lanes and timeline.
  final Widget Function(HomeDashboardChoice choice)? pinnedDashboardBuilder;

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _headerKey = GlobalKey();
  bool _compactHeaderVisible = false;
  int _pinnedRevision = 0;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scrollController
      ..removeListener(_onScroll)
      ..dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final box = _headerKey.currentContext?.findRenderObject() as RenderBox?;
    final headerHeight = box?.hasSize == true ? box!.size.height : 140.0;
    final threshold = (headerHeight - 56.0).clamp(64.0, 220.0);
    final nextVisible = _scrollController.offset >= threshold;
    if (nextVisible != _compactHeaderVisible) {
      setState(() => _compactHeaderVisible = nextVisible);
    }
  }

  Future<void> _showEventDetailSheet(HomeEventItem event) async {
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (sheetContext) => _HomeEventDetailSheet(
        event: event,
        onOpenDevice:
            event.deviceUid != null &&
                event.deviceUid!.trim().isNotEmpty &&
                widget.onOpenEventDevice != null
            ? () {
                Navigator.of(sheetContext).pop();
                widget.onOpenEventDevice!(event.deviceUid!.trim());
              }
            : null,
        onViewAllEvents: widget.onOpenEvents != null
            ? () {
                Navigator.of(sheetContext).pop();
                widget.onOpenEvents!();
              }
            : null,
      ),
    );
  }

  Future<void> _showSnoozeSheet(AlertRecord alert) async {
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
    if (choice == null || !mounted) return;
    await ref
        .read(alertsControllerProvider.notifier)
        .performAction(
          alertId: alert.id,
          action: AlertActionType.snooze,
          snoozeDuration: choice,
        );
  }

  String _compactStatusSummary(HomeVerdict verdict, HomeCounts counts) {
    return switch (verdict.kind) {
      HomeVerdictKind.calm =>
        counts.devicesTotal > 0
            ? 'all ${counts.devicesTotal} online'
            : 'all reachable',
      HomeVerdictKind.critical =>
        verdict.activeCriticalCount > 1
            ? '${verdict.activeCriticalCount} critical'
            : '1 critical',
      HomeVerdictKind.criticalAck =>
        verdict.acknowledgedCriticalCount > 1
            ? '${verdict.acknowledgedCriticalCount} acked critical'
            : 'acked critical',
      HomeVerdictKind.warning =>
        counts.devicesOffline > 0
            ? '${counts.devicesOffline} offline'
            : 'warning open',
      HomeVerdictKind.stale => 'saved view',
      HomeVerdictKind.guard => 'limited access',
    };
  }

  Widget _buildHeaderActions(HomeVerdict verdict, ShiftPalette palette) {
    final isSolid =
        verdict.fieldState == ShiftFieldState.critical ||
        verdict.fieldState == ShiftFieldState.calm;

    // Invariant: NEVER place a red or green button on a red field.
    final primaryBg = isSolid ? palette.field.ink : palette.colors.ink;
    final primaryFg = switch (verdict.fieldState) {
      ShiftFieldState.critical => palette.field.onCriticalButton,
      ShiftFieldState.calm => palette.field.onCalmButton,
      _ => palette.colors.surface,
    };
    final primaryStyle = FilledButton.styleFrom(
      backgroundColor: primaryBg,
      foregroundColor: primaryFg,
      shape: const StadiumBorder(),
      minimumSize: Size(palette.minTapTarget, 36),
      padding: const EdgeInsets.symmetric(horizontal: 16),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
      elevation: 0,
    );
    final secondaryStyle = isSolid
        ? FilledButton.styleFrom(
            backgroundColor: palette.field.selected,
            foregroundColor: palette.field.ink,
            shape: const StadiumBorder(),
            minimumSize: Size(palette.minTapTarget, 36),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
            elevation: 0,
          )
        : OutlinedButton.styleFrom(
            foregroundColor: palette.colors.ink,
            side: BorderSide(color: palette.colors.outline),
            shape: const StadiumBorder(),
            minimumSize: Size(palette.minTapTarget, 36),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
          );

    Widget pair({
      Key? pKey,
      required String pLabel,
      required VoidCallback onP,
      Key? sKey,
      String? sLabel,
      VoidCallback? onS,
    }) {
      return Wrap(
        spacing: ShiftSpacing.betweenButtons,
        runSpacing: 6,
        children: <Widget>[
          FilledButton(
            key: pKey,
            style: primaryStyle,
            onPressed: onP,
            child: Text(pLabel),
          ),
          if (sLabel != null && onS != null)
            if (isSolid)
              FilledButton(
                key: sKey,
                style: secondaryStyle,
                onPressed: onS,
                child: Text(sLabel),
              )
            else
              OutlinedButton(
                key: sKey,
                style: secondaryStyle,
                onPressed: onS,
                child: Text(sLabel),
              ),
        ],
      );
    }

    final primary = verdict.primaryAlert;
    void openPrimary() => primary != null && widget.onOpenAlert != null
        ? widget.onOpenAlert!(primary)
        : widget.onOpenAlertsTab?.call();

    if (verdict.isCritical && primary != null) {
      return pair(
        pKey: const ValueKey<String>('home_primary_ack_button'),
        pLabel: 'Acknowledge',
        onP: () => ref.read(alertsControllerProvider.notifier).stageBatchAck(
          <String>[primary.id],
        ),
        sKey: const ValueKey<String>('home_secondary_open_button'),
        sLabel: 'Open',
        onS: openPrimary,
      );
    }
    if (verdict.isCriticalAck && primary != null) {
      return pair(
        pKey: const ValueKey<String>('home_primary_open_button'),
        pLabel: 'Open',
        onP: openPrimary,
        sKey: const ValueKey<String>('home_secondary_snooze_button'),
        sLabel: 'Snooze',
        onS: () => _showSnoozeSheet(primary),
      );
    }
    if (verdict.isStale) {
      return pair(
        pLabel: verdict.primaryActionLabel ?? 'Try again',
        onP: _refreshAll,
        sLabel: verdict.secondaryActionLabel,
        onS: widget.onOpenAlertsTab,
      );
    }
    if (verdict.kind == HomeVerdictKind.calm ||
        verdict.primaryActionLabel == null) {
      return const SizedBox.shrink();
    }
    return pair(
      pLabel: verdict.primaryActionLabel!,
      onP: () => primary != null && widget.onOpenAlert != null
          ? widget.onOpenAlert!(primary)
          : (widget.canViewAlerts
                    ? widget.onOpenAlertsTab
                    : widget.onOpenDevicesTab)
                ?.call(),
      sLabel: verdict.secondaryActionLabel,
      onS: verdict.kind == HomeVerdictKind.warning
          ? _refreshAll
          : widget.onOpenExploreTab,
    );
  }

  Future<void> _refreshAll() async {
    setState(() => _pinnedRevision++);
    await Future.wait([
      ref.read(homeDataControllerProvider.notifier).refresh(),
      ref.read(alertsControllerProvider.notifier).refresh(),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final now = ref.watch(clockProvider).now();
    final homeData = ref.watch(homeDataControllerProvider);
    final alertsState = ref.watch(alertsControllerProvider);
    final pinnedHome = ref.watch(homeDashboardChoiceProvider);
    final activeInstall = ref.watch(activeInstallationProvider);
    final bootstrap = ref.watch(bootstrapProvider).value;

    final effectiveCanViewDevices =
        widget.canViewDevices &&
        (bootstrap?.features[MobileFeatureId.devices.wireName]?.reason !=
            FeatureUnavailableReason.permissionRequired);
    final effectiveCanViewAlerts =
        widget.canViewAlerts &&
        (bootstrap?.features[MobileFeatureId.observability.wireName]?.reason !=
            FeatureUnavailableReason.permissionRequired);

    final verdict = homeData.verdictFor(
      alerts: alertsState.alerts,
      now: now,
      canViewDevices: effectiveCanViewDevices,
      canViewAlerts: effectiveCanViewAlerts,
    );

    if (verdict.isGuard) {
      return Scaffold(
        backgroundColor: palette.colors.canvas,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: <Widget>[
              ShiftPageHeader(
                title: 'Overview',
                trailing: <Widget>[
                  if (widget.onOpenSettings != null)
                    ShiftCircleButton(
                      icon: Icons.person_outline_rounded,
                      tooltip: 'Settings',
                      onPressed: widget.onOpenSettings,
                    ),
                ],
              ),
              Expanded(
                child: ShiftEmptyView(
                  key: const ValueKey<String>('home_guard_view'),
                  icon: Icons.lock_person_outlined,
                  title: verdict.headline,
                  message: verdict.subtitle,
                  actionLabel: widget.onOpenSettings != null
                      ? 'Settings'
                      : null,
                  onAction: widget.onOpenSettings,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final installLabel = activeInstall?.displayName.isNotEmpty == true
        ? activeInstall!.displayName
        : 'ServiceRadar';
    final dashboardTitle = pinnedHome?.title.isNotEmpty == true
        ? pinnedHome!.title
        : 'Overview';
    final pinnedPanels = pinnedHome == null
        ? null
        : widget.pinnedDashboardBuilder?.call(pinnedHome);
    final fieldState = verdict.fieldState ?? ShiftFieldState.stale;
    final isSolid =
        fieldState == ShiftFieldState.critical ||
        fieldState == ShiftFieldState.calm;
    final topInset = MediaQuery.paddingOf(context).top;
    final headerMaxHeight =
        topInset +
        (MediaQuery.sizeOf(context).height * 0.24).clamp(150.0, 190.0);
    final counts = homeData.counts;
    final bottomClearance = 108.0 + MediaQuery.paddingOf(context).bottom;
    final displayHeadline =
        verdict.kind == HomeVerdictKind.calm && counts.devicesTotal > 0
        ? 'All ${counts.devicesTotal} devices are online'
        : verdict.headline;
    final combinedSubtitle = verdict.kind == HomeVerdictKind.calm
        ? (verdict.subtitle ?? '')
        : <String>[
            if (verdict.meta?.isNotEmpty == true) verdict.meta!,
            if (verdict.subtitle?.isNotEmpty == true) verdict.subtitle!,
          ].join(' · ');
    final affectedFirst =
        verdict.isOutage ||
        verdict.kind == HomeVerdictKind.warning ||
        counts.devicesOffline > 0;
    final showActions = verdict.kind != HomeVerdictKind.calm || verdict.isStale;
    final useLightOverlay =
        palette.brightness == Brightness.dark ||
        (!_compactHeaderVisible && isSolid);
    final overlayStyle = useLightOverlay
        ? SystemUiOverlayStyle.light
        : SystemUiOverlayStyle.dark;

    void openSwitcher() =>
        showHomeDashboardSwitcher(context, currentPinned: pinnedHome);

    final openTraffic = widget.onOpenTraffic ?? widget.onOpenExploreTab;
    final openLogs = widget.onOpenLogs ?? widget.onOpenExploreTab;
    final openEvents = widget.onOpenEvents ?? widget.onOpenExploreTab;
    final openRequests = widget.onOpenRequests ?? widget.onOpenExploreTab;
    final openWeaknesses = widget.onOpenWeaknesses ?? widget.onOpenExploreTab;
    final openServices = widget.onOpenServices ?? widget.onOpenExploreTab;

    final topMetrics = Padding(
      padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      child: HomeCountTripletGrid(
        showBottomDivider: true,
        items: homeTopMetrics(
          counts,
          onOpenDevices: widget.onOpenDevicesTab,
          onOpenCameras: widget.onOpenCamerasTab,
          onOpenServices: openServices,
          onOpenExplore: widget.onOpenExploreTab,
        ),
      ),
    );
    final bottomMetrics = Padding(
      padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      child: HomeCountTripletGrid(
        items: homeBottomMetrics(
          counts,
          onOpenRequests: openRequests,
          onOpenRisk: openWeaknesses,
          onOpenEvents: openEvents,
          onOpenExplore: widget.onOpenExploreTab,
          onOpenDevices: widget.onOpenDevicesTab,
        ),
      ),
    );
    final trafficData =
        homeData.traffic != null && homeData.traffic!.points.length >= 2
        ? TrafficLaneData.fromSummary(homeData.traffic!)
        : null;
    final lanes = (homeData.laneSeries.isEmpty && trafficData == null)
        ? null
        : OneDayLanes(
            lanes: homeData.laneSeries,
            traffic: trafficData,
            referenceTime: now,
            onTapTraffic: openTraffic,
            onTapLane: (label) {
              final lower = label.toLowerCase();
              if (lower.contains('outage')) {
                widget.onOpenDevicesTab?.call();
              } else if (lower.contains('alert')) {
                widget.onOpenAlertsTab?.call();
              } else if (lower.contains('log') || lower.contains('error')) {
                openLogs?.call();
              }
            },
          );

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: Scaffold(
        backgroundColor: palette.colors.canvas,
        body: Stack(
          children: <Widget>[
            RefreshIndicator(
              onRefresh: _refreshAll,
              child: ListView(
                controller: _scrollController,
                padding: EdgeInsets.only(bottom: bottomClearance),
                children: <Widget>[
                  ConstrainedBox(
                    key: const ValueKey<String>('home_header_constraints'),
                    constraints: BoxConstraints(maxHeight: headerMaxHeight),
                    child: SingleChildScrollView(
                      physics: const ClampingScrollPhysics(),
                      child: Container(
                        key: _headerKey,
                        child: _HomeStateHeader(
                          fieldState: fieldState,
                          installationLabel: installLabel,
                          verdict: displayHeadline,
                          subtitle: combinedSubtitle.isEmpty
                              ? null
                              : combinedSubtitle,
                          onOpenSwitcher: openSwitcher,
                          onOpenExplore: widget.onOpenExploreTab,
                          onOpenSettings: widget.onOpenSettings,
                          actions: showActions
                              ? _buildHeaderActions(verdict, palette)
                              : null,
                        ),
                      ),
                    ),
                  ),
                  if (alertsState.pendingBatchAck != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        ShiftSpacing.side,
                        ShiftSpacing.small,
                        ShiftSpacing.side,
                        0,
                      ),
                      child: ShiftUndoBar(
                        key: ObjectKey(alertsState.pendingBatchAck),
                        message:
                            alertsState.pendingBatchAck!.alertIds.length == 1
                            ? 'Alert acknowledged'
                            : '${alertsState.pendingBatchAck!.alertIds.length} alerts acknowledged',
                        onUndo: () => ref
                            .read(alertsControllerProvider.notifier)
                            .undoBatchAck(),
                      ),
                    ),
                  if (alertsState.routeMissingBannerVisible)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        ShiftSpacing.side,
                        ShiftSpacing.small,
                        ShiftSpacing.side,
                        0,
                      ),
                      child: ShiftAlert404Banner(name: alertsState.serverName),
                    ),
                  if (alertsState.notice != null)
                    const Padding(
                      padding: EdgeInsets.fromLTRB(
                        ShiftSpacing.side,
                        ShiftSpacing.small,
                        ShiftSpacing.side,
                        0,
                      ),
                      child: AlertNoticeBanner(
                        bannerKey: ValueKey<String>(
                          'home_alerts_notice_banner',
                        ),
                      ),
                    ),
                  _OverviewSwitcher(
                    dashboardTitle: dashboardTitle,
                    affectedFirst: affectedFirst,
                    onTap: openSwitcher,
                  ),
                  if (pinnedPanels != null)
                    KeyedSubtree(
                      key: ValueKey<String>(
                        'home_pinned_${pinnedHome?.type}_${pinnedHome?.id}'
                        '_$_pinnedRevision',
                      ),
                      child: pinnedPanels,
                    )
                  else ...<Widget>[
                    if (affectedFirst) ...<Widget>[
                      topMetrics,
                      ?lanes,
                      bottomMetrics,
                    ] else ...<Widget>[?lanes, topMetrics, bottomMetrics],
                    const ShiftSectionHeader(title: 'Last 12 hours'),
                    if (homeData.recentEvents.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: ShiftSpacing.side,
                          vertical: ShiftSpacing.small,
                        ),
                        child: Text(
                          'No events recorded in the last 12 hours.',
                          style: ShiftTypography.detail.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                      )
                    else
                      Column(
                        key: const ValueKey<String>('home_timeline_rail'),
                        children: <Widget>[
                          for (var i = 0; i < homeData.recentEvents.length; i++)
                            _HomeTimelineEventRow(
                              key: ValueKey<String>(
                                'home_event_row_${homeData.recentEvents[i].id}',
                              ),
                              event: homeData.recentEvents[i],
                              isFirst: i == 0,
                              isLast: i == homeData.recentEvents.length - 1,
                              onTap: () => _showEventDetailSheet(
                                homeData.recentEvents[i],
                              ),
                            ),
                        ],
                      ),
                  ],
                  const SizedBox(height: ShiftSpacing.medium),
                  const ShiftHairlineDivider(indent: 0),
                  ShiftRow(
                    key: const ValueKey<String>('home_dashboard_footer_row'),
                    leading: Icon(
                      Icons.home_rounded,
                      size: 24,
                      color: palette.colors.brand,
                    ),
                    title: 'Home opens with $dashboardTitle',
                    subtitle: 'Choose another dashboard',
                    trailing: ShiftTrailing.chevron,
                    onTap: openSwitcher,
                  ),
                ],
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: AnimatedSwitcher(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                switchInCurve: Curves.easeOut,
                switchOutCurve: Curves.easeIn,
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: SlideTransition(
                    position: Tween<Offset>(
                      begin: const Offset(0, -0.18),
                      end: Offset.zero,
                    ).animate(animation),
                    child: child,
                  ),
                ),
                child: _compactHeaderVisible
                    ? _CompactStickyHeader(
                        key: const ValueKey<String>(
                          'home_compact_sticky_header',
                        ),
                        fieldState: fieldState,
                        dashboardTitle: dashboardTitle,
                        subtitle:
                            '$installLabel, ${_compactStatusSummary(verdict, counts)}',
                        onOpenExplore: widget.onOpenExploreTab,
                      )
                    : const SizedBox.shrink(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CompactStickyHeader extends StatelessWidget {
  const _CompactStickyHeader({
    super.key,
    required this.fieldState,
    required this.dashboardTitle,
    required this.subtitle,
    this.onOpenExplore,
  });

  final ShiftFieldState fieldState;
  final String dashboardTitle;
  final String subtitle;
  final VoidCallback? onOpenExplore;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);

    final badge = switch (fieldState) {
      ShiftFieldState.calm => Container(
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          color: palette.status.ok.fill,
          shape: BoxShape.circle,
        ),
        child: const Icon(Icons.check_rounded, size: 15, color: Colors.white),
      ),
      ShiftFieldState.critical => Container(
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          color: palette.status.critical.fill,
          shape: BoxShape.circle,
        ),
        child: const Icon(
          Icons.priority_high_rounded,
          size: 15,
          color: Colors.white,
        ),
      ),
      ShiftFieldState.criticalAck => Container(
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          color: palette.status.critical.background,
          shape: BoxShape.circle,
          border: Border.all(color: palette.status.critical.fill, width: 1.5),
        ),
        child: Center(
          child: Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: palette.status.critical.fill,
              shape: BoxShape.circle,
            ),
          ),
        ),
      ),
      ShiftFieldState.warning => Icon(
        Icons.warning_rounded,
        size: 24,
        color: palette.status.warning.fill,
      ),
      ShiftFieldState.stale => Container(
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          color: palette.status.unknown.fill,
          shape: BoxShape.circle,
        ),
        child: const Icon(
          Icons.question_mark_rounded,
          size: 14,
          color: Colors.white,
        ),
      ),
    };

    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: Container(
          decoration: BoxDecoration(
            color: palette.colors.canvas.withValues(alpha: 0.92),
            border: Border(bottom: BorderSide(color: palette.colors.line)),
          ),
          padding: EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            MediaQuery.paddingOf(context).top + 6,
            ShiftSpacing.side,
            8,
          ),
          child: Row(
            children: <Widget>[
              badge,
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      dashboardTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.heading.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                        weightOverride: FontWeight.w700,
                      ),
                    ),
                    Text(
                      subtitle,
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
              if (onOpenExplore != null) ...<Widget>[
                const SizedBox(width: ShiftSpacing.small),
                ShiftCircleButton(
                  icon: Icons.search_rounded,
                  tooltip: 'Explore',
                  size: 40,
                  onPressed: onOpenExplore,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _HomeTimelineEventRow extends StatelessWidget {
  const _HomeTimelineEventRow({
    super.key,
    required this.event,
    required this.isFirst,
    required this.isLast,
    required this.onTap,
  });

  final HomeEventItem event;
  final bool isFirst;
  final bool isLast;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isHigh = event.severity.isHighPriority;
    final isWarning = event.severity == AlertSeverity.warning;
    final markerColor = isHigh
        ? palette.status.critical.fill
        : isWarning
        ? palette.status.warning.fill
        : palette.colors.ink.withValues(alpha: 0.78);
    final isPill = isHigh || isWarning || !isFirst;
    final markerWidth = isPill ? 5.0 : 6.0;
    final markerHeight = isHigh
        ? 26.0
        : isWarning
        ? 20.0
        : (isFirst ? 6.0 : 18.0);

    final rowContent = IntrinsicHeight(
      child: Padding(
        padding: const EdgeInsets.only(left: ShiftSpacing.side),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SizedBox(
              width: 52,
              child: Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text(
                  formatShortTime(event.timestamp),
                  textAlign: TextAlign.left,
                  style: ShiftTypography.label.toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                    weightOverride: FontWeight.w500,
                  ),
                ),
              ),
            ),
            SizedBox(
              width: 24,
              child: Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  Positioned(
                    top: isFirst ? 10 : 0,
                    bottom: isLast ? 10 : 0,
                    child: Container(width: 1.5, color: palette.colors.line),
                  ),
                  Align(
                    alignment: const Alignment(0, -0.35),
                    child: Container(
                      width: markerWidth,
                      height: markerHeight,
                      decoration: BoxDecoration(
                        color: markerColor,
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Container(
                padding: const EdgeInsets.fromLTRB(
                  8,
                  14,
                  ShiftSpacing.side,
                  14,
                ),
                decoration: BoxDecoration(
                  border: isLast
                      ? null
                      : Border(bottom: BorderSide(color: palette.colors.line)),
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: <Widget>[
                          Text(
                            event.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: ShiftTypography.body.toTextStyle(
                              color: palette.colors.ink,
                              platform: palette.platform,
                              weightOverride: FontWeight.w600,
                            ),
                          ),
                          if (event.source != null &&
                              event.source!.trim().isNotEmpty) ...<Widget>[
                            const SizedBox(height: 2),
                            Text(
                              event.source!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: ShiftTypography.detail.toTextStyle(
                                color: palette.colors.muted,
                                platform: palette.platform,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: ShiftSpacing.small),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 18,
                      color: palette.colors.muted,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );

    return InkWell(
      onTap: onTap,
      splashColor: palette.colors.selected,
      highlightColor: palette.colors.selected,
      child: rowContent,
    );
  }
}

class _HomeEventDetailSheet extends StatelessWidget {
  const _HomeEventDetailSheet({
    required this.event,
    this.onOpenDevice,
    this.onViewAllEvents,
  });

  final HomeEventItem event;
  final VoidCallback? onOpenDevice;
  final VoidCallback? onViewAllEvents;

  static String _severityLabel(AlertSeverity severity) {
    final name = severity.name;
    if (name.isEmpty) return 'Event';
    return '${name[0].toUpperCase()}${name.substring(1)}';
  }

  static String _formatLocalTimestamp(DateTime timestamp) {
    final local = timestamp.toLocal();
    const months = <String>[
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '${local.day} ${months[local.month - 1]} ${local.year}, $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isHigh = event.severity.isHighPriority;
    final isWarning = event.severity == AlertSeverity.warning;
    final dotColor = isHigh
        ? palette.status.critical.fill
        : isWarning
        ? palette.status.warning.fill
        : palette.colors.muted;
    final sourceText = event.source?.trim();
    final deviceUid = event.deviceUid?.trim();
    final hasDevice = deviceUid != null && deviceUid.isNotEmpty;
    final hasSource = sourceText != null && sourceText.isNotEmpty;
    final hasActions = onOpenDevice != null || onViewAllEvents != null;

    return SafeArea(
      child: Padding(
        key: const ValueKey<String>('home_event_detail_sheet'),
        padding: EdgeInsets.fromLTRB(
          ShiftSpacing.side,
          ShiftSpacing.medium,
          ShiftSpacing.side,
          ShiftSpacing.medium + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: dotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    _severityLabel(event.severity),
                    style: ShiftTypography.label.toTextStyle(
                      color: isHigh
                          ? palette.status.critical.foreground
                          : isWarning
                          ? palette.status.warning.foreground
                          : palette.colors.muted,
                      platform: palette.platform,
                      weightOverride: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '·',
                    style: ShiftTypography.detail.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _formatLocalTimestamp(event.timestamp),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.detail.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: ShiftSpacing.small),
              Text(
                event.title,
                style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
              if (hasSource || hasDevice) ...<Widget>[
                const SizedBox(height: ShiftSpacing.medium),
                const ShiftHairlineDivider(indent: 0),
                if (hasSource)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        SizedBox(
                          width: 72,
                          child: Text(
                            'Source',
                            style: ShiftTypography.detail.toTextStyle(
                              color: palette.colors.muted,
                              platform: palette.platform,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            sourceText,
                            style: ShiftTypography.detail.toTextStyle(
                              color: palette.colors.ink,
                              platform: palette.platform,
                              weightOverride: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (hasSource && hasDevice)
                  const ShiftHairlineDivider(indent: 0),
                if (hasDevice)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        SizedBox(
                          width: 72,
                          child: Text(
                            'Device',
                            style: ShiftTypography.detail.toTextStyle(
                              color: palette.colors.muted,
                              platform: palette.platform,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            deviceUid,
                            style: ShiftTypography.detail.toTextStyle(
                              color: palette.colors.ink,
                              platform: palette.platform,
                              weightOverride: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
              if (hasActions) ...<Widget>[
                const SizedBox(height: ShiftSpacing.medium),
                Wrap(
                  spacing: ShiftSpacing.betweenButtons,
                  runSpacing: ShiftSpacing.small,
                  children: <Widget>[
                    if (onOpenDevice != null)
                      FilledButton(
                        key: const ValueKey<String>(
                          'home_event_open_device_button',
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: palette.colors.ink,
                          foregroundColor: palette.colors.surface,
                          shape: const StadiumBorder(),
                          minimumSize: Size(palette.minTapTarget, 40),
                          padding: const EdgeInsets.symmetric(horizontal: 20),
                          elevation: 0,
                        ),
                        onPressed: onOpenDevice,
                        child: const Text('Open device'),
                      ),
                    if (onViewAllEvents != null)
                      OutlinedButton(
                        key: const ValueKey<String>(
                          'home_event_view_all_button',
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: palette.colors.ink,
                          side: BorderSide(color: palette.colors.outline),
                          shape: const StadiumBorder(),
                          minimumSize: Size(palette.minTapTarget, 40),
                          padding: const EdgeInsets.symmetric(horizontal: 20),
                        ),
                        onPressed: onViewAllEvents,
                        child: const Text('View all events'),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _OverviewSwitcher extends StatelessWidget {
  const _OverviewSwitcher({
    required this.dashboardTitle,
    required this.affectedFirst,
    required this.onTap,
  });

  final String dashboardTitle;
  final bool affectedFirst;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        10,
        ShiftSpacing.side,
        2,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: InkWell(
                key: const ValueKey<String>('home_dashboard_switcher_button'),
                borderRadius: BorderRadius.circular(ShiftRadii.small),
                onTap: onTap,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Flexible(
                        child: Text(
                          dashboardTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ShiftTypography.narrow.pageTitle.toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        Icons.expand_more_rounded,
                        size: 24,
                        color: palette.colors.brand,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (affectedFirst) ...<Widget>[
            const SizedBox(width: 8),
            Text(
              'affected first',
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _HomeStateHeader extends StatelessWidget {
  const _HomeStateHeader({
    required this.fieldState,
    required this.installationLabel,
    required this.verdict,
    this.subtitle,
    this.onOpenSwitcher,
    this.onOpenExplore,
    this.onOpenSettings,
    this.actions,
  });

  final ShiftFieldState fieldState;
  final String installationLabel;
  final String verdict;
  final String? subtitle;
  final VoidCallback? onOpenSwitcher;
  final VoidCallback? onOpenExplore;
  final VoidCallback? onOpenSettings;
  final Widget? actions;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final isSolid =
        fieldState == ShiftFieldState.critical ||
        fieldState == ShiftFieldState.calm;
    final bgColor = switch (fieldState) {
      ShiftFieldState.critical => palette.field.critical,
      ShiftFieldState.calm => palette.field.calm,
      ShiftFieldState.criticalAck => palette.redWash,
      ShiftFieldState.warning => palette.amberWash,
      ShiftFieldState.stale => palette.colors.surface,
    };
    final textColor = isSolid ? palette.field.ink : palette.colors.ink;
    final mutedColor = isSolid ? palette.field.muted : palette.colors.muted;
    final edgeColor = switch (fieldState) {
      ShiftFieldState.criticalAck => palette.status.critical.fill,
      ShiftFieldState.warning => palette.status.warning.fill,
      ShiftFieldState.stale => palette.status.unknown.fill,
      _ => Colors.transparent,
    };
    final verdictStyle = ShiftTypography.narrow.smallFault.toTextStyle(
      color: textColor,
      platform: palette.platform,
    );

    return Container(
      key: ValueKey<String>('shift_state_field_${fieldState.name}'),
      width: double.infinity,
      decoration: BoxDecoration(
        color: bgColor,
        border: isSolid
            ? null
            : Border(
                left: BorderSide(color: edgeColor, width: 6),
                bottom: BorderSide(color: palette.colors.line),
              ),
      ),
      padding: EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        MediaQuery.paddingOf(context).top + 6,
        ShiftSpacing.side,
        12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(ShiftRadii.small),
                  onTap: onOpenSwitcher,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        ClipOval(
                          child: SizedBox(
                            width: 26,
                            height: 26,
                            child: SvgPicture.asset(
                              fieldState == ShiftFieldState.critical
                                  ? 'assets/brand/choice-b-mono.svg'
                                  : (palette.brightness == Brightness.dark
                                        ? 'assets/brand/choice-b-dark.svg'
                                        : 'assets/brand/choice-b-light.svg'),
                              fit: BoxFit.cover,
                              excludeFromSemantics: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            installationLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ShiftTypography.heading.toTextStyle(
                              color: textColor,
                              platform: palette.platform,
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          Icons.expand_more_rounded,
                          size: 18,
                          color: mutedColor,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (onOpenExplore != null) ...<Widget>[
                const SizedBox(width: ShiftSpacing.small),
                ShiftCircleButton(
                  icon: Icons.search_rounded,
                  tooltip: 'Explore',
                  onPressed: onOpenExplore,
                  onField: isSolid,
                  size: 36,
                ),
              ],
              if (onOpenSettings != null) ...<Widget>[
                const SizedBox(width: ShiftSpacing.small),
                ShiftCircleButton(
                  icon: Icons.person_outline_rounded,
                  tooltip: 'Settings',
                  onPressed: onOpenSettings,
                  onField: isSolid,
                  size: 36,
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          Text(
            verdict,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: verdictStyle,
          ),
          if (subtitle != null) ...<Widget>[
            const SizedBox(height: 2),
            Text(
              subtitle!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ShiftTypography.detail.toTextStyle(
                color: mutedColor,
                platform: palette.platform,
              ),
            ),
          ],
          if (actions != null) ...<Widget>[
            const SizedBox(height: 10),
            actions!,
          ],
        ],
      ),
    );
  }
}
