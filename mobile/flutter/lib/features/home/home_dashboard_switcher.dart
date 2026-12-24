import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

/// Opens the Home dashboard switcher bottom sheet to search dashboards, star
/// favorites (synced with web), and pin the Home dashboard.
Future<HomeDashboardChoice?> showHomeDashboardSwitcher(
  BuildContext context, {
  HomeDashboardChoice? currentPinned,
  Future<void> Function(HomeDashboardChoice? choice)? onPinChanged,
}) {
  return showModalBottomSheet<HomeDashboardChoice>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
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

    final installation = ref.read(activeInstallationProvider);
    final api = ref.read(serviceRadarApiProvider);
    final store = ref.read(installationStoreProvider);

    if (installation == null) {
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
      final tokens = await store.loadTokens(installation.id);
      if (baseUri == null || tokens == null) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _dashboards = const [];
        });
        return;
      }

      final trimmed = query?.trim() ?? '';
      final page = trimmed.isEmpty
          ? await api.listDashboards(
              baseUri: baseUri,
              accessToken: tokens.accessToken,
            )
          : await api.searchDashboards(
              baseUri: baseUri,
              accessToken: tokens.accessToken,
              query: trimmed,
            );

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
    final store = ref.read(installationStoreProvider);
    if (installation == null) return;

    try {
      final baseUri = ServiceRadarApi.normalizeServerAddress(
        installation.serverAddress,
      );
      final tokens = await store.loadTokens(installation.id);
      if (baseUri == null || tokens == null) return;
      await api.setDashboardFavorite(
        baseUri: baseUri,
        accessToken: tokens.accessToken,
        type: summary.type,
        id: summary.id,
        favorite: nextFavorite,
      );
    } on Object {
      if (!mounted) return;
      // Roll back optimistic toggle if sync fails.
      setState(() {
        if (wasFavorite) {
          _favoriteIds.add(summary.id);
        } else {
          _favoriteIds.remove(summary.id);
        }
      });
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
    await ref.read(installationsProvider.notifier).setHomeDashboard(null);
    await widget.onPinChanged?.call(null);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final favorites = _dashboards
        .where((d) => _favoriteIds.contains(d.id))
        .toList(growable: false);
    final others = _dashboards
        .where((d) => !_favoriteIds.contains(d.id))
        .toList(growable: false);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      minChildSize: 0.45,
      maxChildSize: 0.92,
      builder: (context, scrollController) => Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              ShiftSpacing.medium,
              ShiftSpacing.side,
              ShiftSpacing.small,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    'Home dashboard',
                    style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                ),
                if (_pinned != null)
                  TextButton(
                    onPressed: _clearPin,
                    child: const Text('Use default'),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
            child: TextField(
              controller: _searchController,
              onChanged: _load,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: 'Search dashboards',
                prefixIcon: const Icon(Icons.search_rounded),
                filled: true,
                fillColor: palette.colors.subtle,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(ShiftRadii.control),
                  borderSide: BorderSide.none,
                ),
              ),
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
                : _dashboards.isEmpty
                ? const ShiftEmptyView(
                    title: 'No dashboards found',
                    message: 'Try a different search term.',
                  )
                : ListView(
                    controller: scrollController,
                    children: <Widget>[
                      if (favorites.isNotEmpty) ...<Widget>[
                        const ShiftSectionHeader(title: 'Favorites'),
                        for (final item in favorites)
                          _DashboardSwitcherRow(
                            dashboard: item,
                            isFavorite: true,
                            isPinned: _pinned?.id == item.id,
                            onToggleFavorite: () => _toggleFavorite(item),
                            onTap: () => _pin(item),
                          ),
                      ],
                      if (others.isNotEmpty) ...<Widget>[
                        const ShiftSectionHeader(title: 'All dashboards'),
                        for (final item in others)
                          _DashboardSwitcherRow(
                            dashboard: item,
                            isFavorite: false,
                            isPinned: _pinned?.id == item.id,
                            onToggleFavorite: () => _toggleFavorite(item),
                            onTap: () => _pin(item),
                          ),
                      ],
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
    required this.dashboard,
    required this.isFavorite,
    required this.isPinned,
    required this.onToggleFavorite,
    required this.onTap,
  });

  final DashboardSummary dashboard;
  final bool isFavorite;
  final bool isPinned;
  final VoidCallback onToggleFavorite;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ShiftRow(
          title: dashboard.title,
          subtitle: isPinned ? 'Pinned to Home' : dashboard.description,
          leading: IconButton(
            tooltip: isFavorite ? 'Remove favorite' : 'Favorite dashboard',
            onPressed: onToggleFavorite,
            icon: Icon(
              isFavorite ? Icons.star_rounded : Icons.star_outline_rounded,
              color: isFavorite
                  ? palette.status.warning.fill
                  : palette.colors.muted,
            ),
          ),
          trailing: isPinned ? ShiftTrailing.none : ShiftTrailing.chevron,
          value: isPinned ? 'Pinned' : null,
          onTap: onTap,
        ),
        const ShiftHairlineDivider(),
      ],
    );
  }
}
