import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

/// Opens the Shift Dashboards bottom sheet to search dashboards, star
/// favorites (synced with web), and pin which dashboard opens with Home.
Future<HomeDashboardChoice?> showHomeDashboardSwitcher(
  BuildContext context, {
  HomeDashboardChoice? currentPinned,
  Future<void> Function(HomeDashboardChoice? choice)? onPinChanged,
}) {
  final palette = ShiftPalette.of(context);
  return showModalBottomSheet<HomeDashboardChoice>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: false,
    backgroundColor: palette.colors.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(ShiftRadii.sheet),
      ),
    ),
    builder: (context) => _HomeDashboardSwitcherSheet(
      currentPinned: currentPinned,
      onPinChanged: onPinChanged,
    ),
  );
}

class _HomeDashboardSwitcherSheet extends ConsumerStatefulWidget {
  const _HomeDashboardSwitcherSheet({this.currentPinned, this.onPinChanged});

  final HomeDashboardChoice? currentPinned;
  final Future<void> Function(HomeDashboardChoice? choice)? onPinChanged;

  @override
  ConsumerState<_HomeDashboardSwitcherSheet> createState() =>
      _HomeDashboardSwitcherSheetState();
}

class _HomeDashboardSwitcherSheetState
    extends ConsumerState<_HomeDashboardSwitcherSheet> {
  final TextEditingController _searchController = TextEditingController();
  bool _loading = true;
  String? _error;
  List<DashboardSummary> _dashboards = const [];
  final Set<String> _favoriteIds = <String>{};
  HomeDashboardChoice? _pinned;

  @override
  void initState() {
    super.initState();
    _pinned = widget.currentPinned;
    _load();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load([String? query]) async {
    setState(() {
      _loading = true;
      _error = null;
    });

    var installation = ref.read(activeInstallationProvider);
    if (installation == null && ref.read(installationsProvider).isLoading) {
      try {
        final resolved = await ref.read(installationsProvider.future);
        if (!mounted) return;
        installation = resolved.active;
      } on Object {
        installation = null;
      }
    }
    final api = ref.read(serviceRadarApiProvider);

    if (installation == null) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _dashboards = const [];
      });
      return;
    }

    try {
      final baseUri = ServiceRadarApi.normalizeServerAddress(
        installation.serverAddress,
      );
      if (baseUri == null) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _dashboards = const [];
        });
        return;
      }

      final trimmed = query?.trim() ?? '';
      final page = await _withAuth(
        installation,
        baseUri,
        (token) => trimmed.isEmpty
            ? api.listDashboards(baseUri: baseUri, accessToken: token)
            : api.searchDashboards(
                baseUri: baseUri,
                accessToken: token,
                query: trimmed,
              ),
      );
      if (page == null) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _dashboards = const [];
        });
        return;
      }

      final combined = <String, DashboardSummary>{
        for (final item in page.favorites) item.id: item,
        for (final item in page.dashboards) item.id: item,
      };
      if (!mounted) return;
      setState(() {
        _loading = false;
        _dashboards = combined.values.toList(growable: false);
        _favoriteIds
          ..clear()
          ..addAll(combined.values.where((d) => d.favorite).map((d) => d.id));
      });
    } on MobileHttpException catch (err) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = err.userMessage;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Could not load dashboards right now.';
      });
    }
  }

  Future<void> _toggleFavorite(DashboardSummary summary) async {
    final wasFavorite = _favoriteIds.contains(summary.id);
    final nextFavorite = !wasFavorite;
    setState(() {
      if (nextFavorite) {
        _favoriteIds.add(summary.id);
      } else {
        _favoriteIds.remove(summary.id);
      }
    });

    final installation = ref.read(activeInstallationProvider);
    final api = ref.read(serviceRadarApiProvider);
    if (installation == null) return;

    try {
      final baseUri = ServiceRadarApi.normalizeServerAddress(
        installation.serverAddress,
      );
      if (baseUri == null) return;
      final done = await _withAuth(installation, baseUri, (token) async {
        await api.setDashboardFavorite(
          baseUri: baseUri,
          accessToken: token,
          type: summary.type,
          id: summary.id,
          favorite: nextFavorite,
        );
        return true;
      });
      if (done == null) throw StateError('not signed in');
    } on Object {
      if (!mounted) return;
      setState(() {
        if (wasFavorite) {
          _favoriteIds.add(summary.id);
        } else {
          _favoriteIds.remove(summary.id);
        }
      });
    }
  }

  Future<T?> _withAuth<T>(
    InstallationRecord installation,
    Uri baseUri,
    Future<T> Function(String accessToken) action,
  ) async {
    final resolver = ref.read(authTokenResolverProvider);
    final token = await resolver.resolve(
      installation: installation,
      baseUri: baseUri,
    );
    if (token == null) return null;
    try {
      return await action(token);
    } on MobileHttpException catch (err) {
      if (err.statusCode != 401) rethrow;
      final refreshed = await resolver.resolve(
        installation: installation,
        baseUri: baseUri,
        forceRefresh: true,
      );
      if (refreshed == null || refreshed == token) rethrow;
      return action(refreshed);
    }
  }

  Future<void> _pin(DashboardSummary summary) async {
    final choice = HomeDashboardChoice(
      id: summary.id,
      type: summary.type,
      title: summary.title,
    );
    setState(() => _pinned = choice);
    await ref.read(installationsProvider.notifier).setHomeDashboard(choice);
    await widget.onPinChanged?.call(choice);
    if (mounted) Navigator.of(context).pop(choice);
  }

  Future<void> _clearPin() async {
    setState(() => _pinned = null);
    await ref
        .read(installationsProvider.notifier)
        .setHomeDashboard(overviewHomeDashboard);
    await widget.onPinChanged?.call(null);
    if (mounted) Navigator.of(context).pop();
  }

  String _subtitleFor(DashboardSummary dashboard) {
    final desc = dashboard.description?.trim();
    if (desc != null && desc.isNotEmpty) return desc;
    if (dashboard.path.isNotEmpty) return 'In ${dashboard.path.last.title}';
    return dashboard.native ? 'Built in' : 'Dashboard';
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final query = _searchController.text.trim().toLowerCase();
    final showOverview =
        query.isEmpty ||
        'overview'.contains(query) ||
        'built in'.contains(query);

    final orderedDashboards = <DashboardSummary>[
      ..._dashboards.where((d) => _favoriteIds.contains(d.id)),
      ..._dashboards.where((d) => !_favoriteIds.contains(d.id)),
    ];
    final activeHomeTitle = _pinned?.title.isNotEmpty == true
        ? _pinned!.title
        : 'Overview';
    final totalCount = orderedDashboards.length + (showOverview ? 1 : 0);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.74,
      minChildSize: 0.48,
      maxChildSize: 0.92,
      builder: (context, scrollController) => Column(
        children: <Widget>[
          Center(
            child: Container(
              margin: const EdgeInsets.only(top: 10, bottom: 4),
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: palette.colors.outline.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              ShiftSpacing.small,
              ShiftSpacing.side,
              ShiftSpacing.medium,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    'Dashboards',
                    style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                ),
                ShiftCircleButton(
                  icon: Icons.close_rounded,
                  tooltip: 'Close',
                  size: 40,
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
            child: ShiftPillSearchField(
              controller: _searchController,
              hintText: 'Find a dashboard',
              onChanged: _load,
              onClear: () => _load(''),
            ),
          ),
          const SizedBox(height: ShiftSpacing.small),
          Expanded(
            child: _loading
                ? ListView(
                    padding: const EdgeInsets.all(ShiftSpacing.side),
                    children: <Widget>[
                      ShiftSkeleton.block(height: 56),
                      const SizedBox(height: ShiftSpacing.small),
                      ShiftSkeleton.block(height: 56),
                      const SizedBox(height: ShiftSpacing.small),
                      ShiftSkeleton.block(height: 56),
                    ],
                  )
                : _error != null
                ? ShiftErrorView(
                    message: _error!,
                    onRetry: () => _load(_searchController.text),
                  )
                : !showOverview && orderedDashboards.isEmpty
                ? const ShiftEmptyView(
                    title: 'No dashboards found',
                    message: 'Try a different search term.',
                  )
                : ListView(
                    controller: scrollController,
                    padding: EdgeInsets.only(
                      bottom:
                          ShiftSpacing.large +
                          MediaQuery.paddingOf(context).bottom,
                    ),
                    children: <Widget>[
                      if (showOverview)
                        _DashboardSwitcherRow(
                          key: const ValueKey<String>('dashboard_row_overview'),
                          pinButtonKey: const ValueKey<String>(
                            'dashboard_pin_home_overview',
                          ),
                          title: 'Overview',
                          subtitle: 'Built in',
                          isActiveHome: _pinned == null,
                          showFavoriteToggle: false,
                          isFavorite: false,
                          onPinTap: _clearPin,
                          onTap: _clearPin,
                        ),
                      for (final item in orderedDashboards)
                        _DashboardSwitcherRow(
                          key: ValueKey<String>('dashboard_row_${item.id}'),
                          pinButtonKey: ValueKey<String>(
                            'dashboard_pin_home_${item.id}',
                          ),
                          title: item.title,
                          subtitle: _subtitleFor(item),
                          isActiveHome: _pinned?.id == item.id,
                          showFavoriteToggle: true,
                          isFavorite: _favoriteIds.contains(item.id),
                          onToggleFavorite: () => _toggleFavorite(item),
                          onPinTap: () => _pin(item),
                          onTap: () => _pin(item),
                        ),
                      if (query.isEmpty || totalCount > 0) ...<Widget>[
                        ShiftRow(
                          key: const ValueKey<String>(
                            'dashboard_all_count_row',
                          ),
                          title: 'All $totalCount dashboards',
                          trailing: ShiftTrailing.chevron,
                          onTap: () {
                            if (_searchController.text.isNotEmpty) {
                              _searchController.clear();
                              _load('');
                            }
                          },
                        ),
                        const ShiftHairlineDivider(indent: ShiftSpacing.side),
                      ],
                      Padding(
                        padding: const EdgeInsets.fromLTRB(
                          ShiftSpacing.side,
                          ShiftSpacing.medium,
                          ShiftSpacing.side,
                          ShiftSpacing.small,
                        ),
                        child: Container(
                          key: const ValueKey<String>('dashboard_home_callout'),
                          padding: const EdgeInsets.all(ShiftSpacing.medium),
                          decoration: BoxDecoration(
                            color: palette.colors.subtle.withValues(
                              alpha: 0.65,
                            ),
                            borderRadius: BorderRadius.circular(
                              ShiftRadii.surface,
                            ),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Padding(
                                padding: const EdgeInsets.only(top: 1),
                                child: Icon(
                                  Icons.home_rounded,
                                  size: 22,
                                  color: palette.colors.brand,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text.rich(
                                  TextSpan(
                                    style: ShiftTypography.detail.toTextStyle(
                                      color: palette.colors.muted,
                                      platform: palette.platform,
                                    ),
                                    children: <InlineSpan>[
                                      const TextSpan(text: 'Home opens with '),
                                      TextSpan(
                                        text: activeHomeTitle,
                                        style: TextStyle(
                                          color: palette.colors.ink,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const TextSpan(
                                        text: ' on this phone. Tap another house to change it.',
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _DashboardSwitcherRow extends StatelessWidget {
  const _DashboardSwitcherRow({
    super.key,
    required this.pinButtonKey,
    required this.title,
    required this.subtitle,
    required this.isActiveHome,
    required this.showFavoriteToggle,
    required this.isFavorite,
    required this.onPinTap,
    required this.onTap,
    this.onToggleFavorite,
  });

  final Key pinButtonKey;
  final String title;
  final String subtitle;
  final bool isActiveHome;
  final bool showFavoriteToggle;
  final bool isFavorite;
  final VoidCallback onPinTap;
  final VoidCallback onTap;
  final VoidCallback? onToggleFavorite;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        InkWell(
          onTap: onTap,
          splashColor: palette.colors.selected,
          highlightColor: palette.colors.selected,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              12,
              ShiftSpacing.small + 4,
              12,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.body.toTextStyle(
                          color: isActiveHome
                              ? palette.colors.brand
                              : palette.colors.ink,
                          platform: palette.platform,
                          weightOverride: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.detail.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                    ],
                  ),
                ),
                if (isActiveHome)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Icon(
                      Icons.check_rounded,
                      size: 20,
                      color: palette.colors.brand,
                    ),
                  ),
                if (showFavoriteToggle)
                  IconButton(
                    tooltip: isFavorite
                        ? 'Remove favorite'
                        : 'Favorite dashboard',
                    constraints: const BoxConstraints(
                      minWidth: 40,
                      minHeight: 40,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: onToggleFavorite,
                    icon: Icon(
                      isFavorite
                          ? Icons.star_rounded
                          : Icons.star_outline_rounded,
                      size: 22,
                      color: isFavorite
                          ? palette.colors.brand
                          : palette.colors.muted,
                    ),
                  ),
                IconButton(
                  key: pinButtonKey,
                  tooltip: isActiveHome
                      ? 'Pinned to Home'
                      : 'Set as Home dashboard',
                  constraints: const BoxConstraints(
                    minWidth: 40,
                    minHeight: 40,
                  ),
                  padding: EdgeInsets.zero,
                  onPressed: onPinTap,
                  icon: Icon(
                    isActiveHome ? Icons.home_rounded : Icons.home_outlined,
                    size: 22,
                    color: isActiveHome
                        ? palette.colors.brand
                        : palette.colors.muted,
                  ),
                ),
              ],
            ),
          ),
        ),
        const ShiftHairlineDivider(indent: ShiftSpacing.side),
      ],
    );
  }
}
