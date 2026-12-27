import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/alerts/alert_feedback.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

import 'providers.dart';
import 'unack_alert_bar.dart';

/// Canonical identifiers for the 5 adaptive shell tabs.
enum ShellTab { home, alerts, devices, cameras, explore }

/// Breakpoint at which [AppShell] switches from bottom navigation to a
/// [NavigationRail] + optional split layout.
const double wideShellBreakpoint = 840.0;

/// Bottom clearance reserved for the floating Shift tab bar on phone widths.
const double floatingTabBarClearance = 96.0;

/// Formats the Alerts badge label, capping values above 99 as `"99+"`.
String formatAlertBadgeCount(int count) {
  if (count <= 0) return '';
  if (count > 99) return '99+';
  return '$count';
}

/// Graceful placeholder shown in the Cameras tab until the server exposes the
/// camera routes.
class CamerasPlaceholderScreen extends StatelessWidget {
  const CamerasPlaceholderScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: const SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            ShiftPageHeader(title: 'Cameras'),
            Expanded(
              child: ShiftEmptyView(
                icon: Icons.videocam_off_outlined,
                title: 'Cameras require server update',
                message: 'This ServiceRadar server does not include mobile camera views yet. Ask an administrator to update the server.',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Adaptive 5-tab application shell:
/// - Hides tabs where `bootstrap` reports `permission_required`.
/// - Displays the open unacknowledged alert badge on Alerts capped at `99+`.
/// - Uses [ShiftFloatingTabBar] on phone widths and [NavigationRail] on wide
///   screens (`>= 840dp`).
/// - Hosts [UnackAlertBar] floating above the navigation bar on non-Home,
///   non-Alerts tabs.
class AppShell extends ConsumerStatefulWidget {
  const AppShell({
    super.key,
    required this.homeBuilder,
    required this.alertsBuilder,
    required this.devicesBuilder,
    WidgetBuilder? camerasBuilder,
    required this.exploreBuilder,
    this.secondaryPaneBuilder,
    this.initialTab = ShellTab.home,
    this.onTabChanged,
    this.bootstrapOverride,
  }) : camerasBuilder = camerasBuilder ?? _defaultCamerasBuilder;

  final WidgetBuilder homeBuilder;
  final WidgetBuilder alertsBuilder;
  final WidgetBuilder devicesBuilder;
  final WidgetBuilder camerasBuilder;
  final WidgetBuilder exploreBuilder;

  /// Optional detail/secondary pane shown beside the primary tab on wide
  /// screens (`>= 840dp`).
  final Widget Function(BuildContext context, ShellTab activeTab)?
  secondaryPaneBuilder;

  final ShellTab initialTab;
  final ValueChanged<ShellTab>? onTabChanged;

  /// Optional override allowing tests/router shells to inject bootstrap info.
  final BootstrapInfo? bootstrapOverride;

  static Widget _defaultCamerasBuilder(BuildContext context) =>
      const CamerasPlaceholderScreen();

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  late ShellTab _selectedTab;
  final Set<String> _dismissedCriticalIds = <String>{};

  @override
  void initState() {
    super.initState();
    _selectedTab = widget.initialTab;
  }

  List<_TabSpec> _visibleTabs(BootstrapInfo? bootstrap) {
    bool isPermissionBlocked(MobileFeatureId id) {
      if (bootstrap == null) return false;
      final status = bootstrap.features[id.wireName];
      if (status == null) return false;
      return !status.available &&
          status.reason == FeatureUnavailableReason.permissionRequired;
    }

    final tabs = <_TabSpec>[
      const _TabSpec(
        tab: ShellTab.home,
        label: 'Home',
        icon: Icons.home_outlined,
        selectedIcon: Icons.home_rounded,
      ),
    ];

    if (!isPermissionBlocked(MobileFeatureId.observability)) {
      tabs.add(
        const _TabSpec(
          tab: ShellTab.alerts,
          label: 'Alerts',
          icon: Icons.notifications_none_rounded,
          selectedIcon: Icons.notifications_rounded,
        ),
      );
    }

    if (!isPermissionBlocked(MobileFeatureId.devices)) {
      tabs.add(
        const _TabSpec(
          tab: ShellTab.devices,
          label: 'Devices',
          icon: Icons.dns_outlined,
          selectedIcon: Icons.dns_rounded,
        ),
      );
    }

    if (!isPermissionBlocked(MobileFeatureId.cameras)) {
      tabs.add(
        const _TabSpec(
          tab: ShellTab.cameras,
          label: 'Cameras',
          icon: Icons.videocam_outlined,
          selectedIcon: Icons.videocam_rounded,
        ),
      );
    }

    final exploreBlocked =
        isPermissionBlocked(MobileFeatureId.observability) &&
        isPermissionBlocked(MobileFeatureId.flows);
    if (!exploreBlocked) {
      tabs.add(
        const _TabSpec(
          tab: ShellTab.explore,
          label: 'Explore',
          icon: Icons.explore_outlined,
          selectedIcon: Icons.explore_rounded,
        ),
      );
    }

    return tabs;
  }

  Widget _buildTabBody(BuildContext context, ShellTab tab) {
    return switch (tab) {
      ShellTab.home => widget.homeBuilder(context),
      ShellTab.alerts => widget.alertsBuilder(context),
      ShellTab.devices => widget.devicesBuilder(context),
      ShellTab.cameras => widget.camerasBuilder(context),
      ShellTab.explore => widget.exploreBuilder(context),
    };
  }

  void _selectTab(ShellTab tab) {
    if (_selectedTab == tab) return;
    setState(() => _selectedTab = tab);
    widget.onTabChanged?.call(tab);
  }

  Widget _buildRailIcon(
    _TabSpec spec, {
    required bool selected,
    required int unackCount,
  }) {
    final icon = Icon(selected ? spec.selectedIcon : spec.icon);
    if (spec.tab != ShellTab.alerts || unackCount <= 0) {
      return icon;
    }
    return Badge(
      key: const ValueKey<String>('alerts_tab_badge'),
      label: Text(formatAlertBadgeCount(unackCount)),
      child: icon,
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bootstrap =
        widget.bootstrapOverride ?? ref.watch(bootstrapProvider).value;
    final visibleTabs = _visibleTabs(bootstrap);
    final unackCount = ref.watch(unackAlertCountProvider);
    final criticalUnack = ref.watch(criticalUnackAlertsProvider);

    var selectedIndex = visibleTabs.indexWhere((t) => t.tab == _selectedTab);
    if (selectedIndex < 0) {
      selectedIndex = 0;
    }
    final activeTab = visibleTabs[selectedIndex].tab;
    final hasAlertsTab = visibleTabs.any((t) => t.tab == ShellTab.alerts);
    final hasUndismissedCritical = criticalUnack.any(
      (a) => !_dismissedCriticalIds.contains(a.id),
    );
    final showUnackBar =
        activeTab != ShellTab.alerts &&
        activeTab != ShellTab.home &&
        hasUndismissedCritical;

    final unackBar = showUnackBar
        ? UnackAlertBar(
            alerts: criticalUnack,
            onShow: () {
              if (hasAlertsTab) _selectTab(ShellTab.alerts);
            },
            onAcknowledge: () {
              final ids = [for (final a in criticalUnack) a.id];
              ref.read(alertsControllerProvider.notifier).stageBatchAck(ids);
            },
            onDismiss: () {
              setState(() {
                _dismissedCriticalIds.addAll(criticalUnack.map((a) => a.id));
              });
            },
          )
        : const SizedBox.shrink();

    final showActionFeedback =
        activeTab != ShellTab.alerts && activeTab != ShellTab.home;

    final isWide = MediaQuery.sizeOf(context).width >= wideShellBreakpoint;
    final body = _buildTabBody(context, activeTab);

    final rootTab = visibleTabs.first.tab;
    final Widget scaffold;
    if (isWide) {
      final secondary = widget.secondaryPaneBuilder?.call(context, activeTab);
      scaffold = Scaffold(
        backgroundColor: palette.colors.canvas,
        body: SafeArea(
          child: Row(
            children: <Widget>[
              NavigationRail(
                key: const ValueKey<String>('app_shell_navigation_rail'),
                backgroundColor: palette.colors.surface,
                selectedIndex: selectedIndex,
                labelType: NavigationRailLabelType.all,
                onDestinationSelected: (idx) =>
                    _selectTab(visibleTabs[idx].tab),
                destinations: <NavigationRailDestination>[
                  for (final spec in visibleTabs)
                    NavigationRailDestination(
                      icon: _buildRailIcon(
                        spec,
                        selected: false,
                        unackCount: unackCount,
                      ),
                      selectedIcon: _buildRailIcon(
                        spec,
                        selected: true,
                        unackCount: unackCount,
                      ),
                      label: Text(spec.label),
                    ),
                ],
              ),
              VerticalDivider(
                width: 1,
                thickness: 1,
                color: palette.colors.line,
              ),
              Expanded(
                child: Column(
                  children: <Widget>[
                    Expanded(
                      child: secondary == null
                          ? body
                          : Row(
                              key: const ValueKey<String>(
                                'app_shell_split_layout',
                              ),
                              children: <Widget>[
                                Expanded(flex: 5, child: body),
                                VerticalDivider(
                                  width: 1,
                                  thickness: 1,
                                  color: palette.colors.line,
                                ),
                                Expanded(flex: 6, child: secondary),
                              ],
                            ),
                    ),
                    if (showActionFeedback) const AlertActionFeedback(),
                    unackBar,
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      final mediaQuery = MediaQuery.of(context);
      final bottomInset =
          floatingTabBarClearance +
          mediaQuery.padding.bottom +
          (showUnackBar ? 68.0 : 0.0);

      scaffold = Scaffold(
        backgroundColor: palette.colors.canvas,
        body: Stack(
          children: <Widget>[
            Positioned.fill(
              child: MediaQuery(
                data: mediaQuery.copyWith(
                  padding: mediaQuery.padding.copyWith(bottom: bottomInset),
                ),
                child: body,
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (showActionFeedback) const AlertActionFeedback(),
                  if (showUnackBar)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: unackBar,
                    ),
                  ShiftFloatingTabBar(
                    key: const ValueKey<String>('app_shell_bottom_nav'),
                    items: <ShiftNavTabItem>[
                      for (final spec in visibleTabs)
                        ShiftNavTabItem(
                          label: spec.label,
                          icon: spec.icon,
                          selectedIcon: spec.selectedIcon,
                          badgeText:
                              spec.tab == ShellTab.alerts && unackCount > 0
                              ? formatAlertBadgeCount(unackCount)
                              : null,
                        ),
                    ],
                    selectedIndex: selectedIndex,
                    onSelected: (idx) => _selectTab(visibleTabs[idx].tab),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return PopScope(
      canPop: activeTab == rootTab,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && activeTab != rootTab) {
          _selectTab(rootTab);
        }
      },
      child: scaffold,
    );
  }
}

class _TabSpec {
  const _TabSpec({
    required this.tab,
    required this.label,
    required this.icon,
    required this.selectedIcon,
  });

  final ShellTab tab;
  final String label;
  final IconData icon;
  final IconData selectedIcon;
}
