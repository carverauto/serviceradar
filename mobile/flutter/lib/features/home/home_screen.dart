import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/scale/event_detail_screen.dart';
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
    this.onOpenEvent,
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
  final ValueChanged<HomeEventItem>? onOpenEvent;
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

  void _openEvent(HomeEventItem event) {
    if (widget.onOpenEvent != null) {
      widget.onOpenEvent!(event);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (routeContext) => EventDetailScreen(
          id: event.id,
          title: event.title,
          severity: event.severity.name,
          timestamp: event.timestamp,
          source: event.source,
          deviceUid: event.deviceUid,
          deviceHostname: event.deviceHostname,
          raw: event.raw,
          onOpenDevice: widget.onOpenEventDevice == null
              ? null
              : (uid) {
                  Navigator.of(routeContext).pop();
                  widget.onOpenEventDevice!(uid);
                },
          onViewAllEvents: widget.onOpenEvents == null
              ? null
              : () {
                  Navigator.of(routeContext).pop();
                  widget.onOpenEvents!();
                },
        ),
      ),
    );
  }

  String _compactStatusSummary(HomeCounts counts, bool isStale) {
    if (isStale) return 'saved view';
    if (counts.devicesOffline > 0) {
      return '${counts.devicesOffline} of ${counts.devicesTotal} offline';
    }
    if (counts.devicesTotal > 0) {
      return 'all ${counts.devicesTotal} online';
    }
    return 'overview';
  }

  Future<void> _refreshAll() async {
    setState(() => _pinnedRevision++);
    await ref.read(homeDataControllerProvider.notifier).refresh();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final now = ref.watch(clockProvider).now();
    final homeData = ref.watch(homeDataControllerProvider);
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

    // Home never renders alert hero banners; compute verdict strictly for
    // access-guard and stale/reachability status.
    final verdict = homeData.verdictFor(
      alerts: const <AlertRecord>[],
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
    final counts = homeData.counts;
    final fieldState = verdict.isStale
        ? ShiftFieldState.stale
        : (counts.devicesOffline > 0
              ? ShiftFieldState.warning
              : ShiftFieldState.calm);
    final bottomClearance = 108.0 + MediaQuery.paddingOf(context).bottom;
    final affectedFirst = counts.devicesOffline > 0;
    final overlayStyle = palette.brightness == Brightness.dark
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
    final visibleLanes = homeData.laneSeries
        .where((lane) => !lane.label.toLowerCase().contains('alert'))
        .toList(growable: false);
    final lanes = (visibleLanes.isEmpty && trafficData == null)
        ? null
        : OneDayLanes(
            lanes: visibleLanes,
            traffic: trafficData,
            referenceTime: now,
            onTapTraffic: openTraffic,
            onTapLane: (label) {
              final lower = label.toLowerCase();
              if (lower.contains('outage')) {
                widget.onOpenDevicesTab?.call();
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
                  Container(
                    key: _headerKey,
                    child: _HomeTopBar(
                      installationLabel: installLabel,
                      onOpenSwitcher: openSwitcher,
                      onOpenExplore: widget.onOpenExploreTab,
                      onOpenSettings: widget.onOpenSettings,
                    ),
                  ),
                  if (homeData.isOffline || verdict.isStale)
                    ShiftStaleBanner(
                      since: homeData.lastUpdatedAt,
                      offline: homeData.isOffline,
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
                              onTap: () => _openEvent(homeData.recentEvents[i]),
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
                            '$installLabel, ${_compactStatusSummary(counts, verdict.isStale)}',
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
                          if (event.displaySource != null) ...<Widget>[
                            const SizedBox(height: 2),
                            Text(
                              event.displaySource!,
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

class _HomeTopBar extends StatelessWidget {
  const _HomeTopBar({
    required this.installationLabel,
    this.onOpenSwitcher,
    this.onOpenExplore,
    this.onOpenSettings,
  });

  final String installationLabel;
  final VoidCallback? onOpenSwitcher;
  final VoidCallback? onOpenExplore;
  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      key: const ValueKey<String>('home_top_bar'),
      padding: EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        MediaQuery.paddingOf(context).top + 8,
        ShiftSpacing.side,
        4,
      ),
      child: Row(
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
                          palette.brightness == Brightness.dark
                              ? 'assets/brand/choice-b-dark.svg'
                              : 'assets/brand/choice-b-light.svg',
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
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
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
              size: 36,
            ),
          ],
          if (onOpenSettings != null) ...<Widget>[
            const SizedBox(width: ShiftSpacing.small),
            ShiftCircleButton(
              icon: Icons.person_outline_rounded,
              tooltip: 'Settings',
              onPressed: onOpenSettings,
              size: 36,
            ),
          ],
        ],
      ),
    );
  }
}
