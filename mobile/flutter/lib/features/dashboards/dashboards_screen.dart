import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/models/dashboard.dart';
import '../../core/network/api_auth.dart';
import '../../core/network/serviceradar_api.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'dashboard_detail_screen.dart';
import 'map_panel_widget.dart';

/// Dashboards browser displaying folders, breadcrumbs, search, favorites star
/// toggle, pagination (`next_page`), and both authored and SDK package
/// dashboards using the active bearer session directly (zero second sign-in).
class DashboardsScreen extends StatefulWidget {
  const DashboardsScreen({
    super.key,
    required this.api,
    required this.baseUri,
    required this.auth,
    this.initialFolder,
    this.pinnedHomeDashboardId,
    this.onPinHome,
    this.onUnpinHome,
    this.onOpenDashboard,
    this.onFeatureLink,
    this.headlessMap = false,
  });

  final ServiceRadarApi api;
  final Uri baseUri;
  final ApiAuth auth;
  final String? initialFolder;
  final String? pinnedHomeDashboardId;
  final ValueChanged<DashboardDetail>? onPinHome;
  final VoidCallback? onUnpinHome;
  final ValueChanged<DashboardSummary>? onOpenDashboard;
  final MapFeatureLinkHandler? onFeatureLink;
  final bool headlessMap;

  @override
  State<DashboardsScreen> createState() => _DashboardsScreenState();
}

class _DashboardsScreenState extends State<DashboardsScreen> {
  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;
  int _fetchGeneration = 0;

  String? _currentFolder;
  String _query = '';
  bool _loading = true;
  bool _loadingMore = false;
  String? _error;

  List<FolderBreadcrumb> _breadcrumbs = const [];
  List<FolderRef> _folders = const [];
  List<DashboardSummary> _dashboards = const [];
  List<DashboardSummary> _templates = const [];
  List<DashboardSummary> _favorites = const [];
  int? _nextPage;
  final Set<String> _favoriteInFlight = {};

  @override
  void initState() {
    super.initState();
    _currentFolder = widget.initialFolder;
    unawaited(_fetchPage(page: 0, replace: true));
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _fetchPage({required int page, required bool replace}) async {
    final generation = replace ? ++_fetchGeneration : _fetchGeneration;
    bool isCurrent() => mounted && generation == _fetchGeneration;
    setState(() {
      if (replace) {
        _loading = true;
        _loadingMore = false;
        _error = null;
      } else {
        _loadingMore = true;
      }
    });

    try {
      final result = _query.trim().isNotEmpty
          ? await widget.auth.run(
              (token) => widget.api.searchDashboards(
                baseUri: widget.baseUri,
                accessToken: token,
                query: _query.trim(),
                page: page,
              ),
            )
          : await widget.auth.run(
              (token) => widget.api.listDashboards(
                baseUri: widget.baseUri,
                accessToken: token,
                folder: _currentFolder,
                page: page,
              ),
            );

      if (!isCurrent()) return;
      setState(() {
        if (replace) {
          _breadcrumbs = result.breadcrumbs;
          _folders = result.folders;
          _dashboards = List<DashboardSummary>.from(result.dashboards);
          _templates = List<DashboardSummary>.from(result.templates);
          _favorites = List<DashboardSummary>.from(result.favorites);
        } else {
          final seenIds = {
            for (final item in _dashboards) '${item.type}:${item.id}',
          };
          _dashboards = <DashboardSummary>[
            ..._dashboards,
            for (final item in result.dashboards)
              if (seenIds.add('${item.type}:${item.id}')) item,
          ];
        }
        _nextPage = result.nextPage;
        _loading = false;
        _loadingMore = false;
      });
    } catch (_) {
      if (!isCurrent()) return;
      setState(() {
        _loading = false;
        _loadingMore = false;
        if (replace) {
          _error = 'Could not load dashboards right now.';
        }
      });
    }
  }

  void _onSearchChanged(String raw) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      setState(() => _query = raw);
      unawaited(_fetchPage(page: 0, replace: true));
    });
  }

  void _openFolder(String? folderId) {
    _searchController.clear();
    setState(() {
      _query = '';
      _currentFolder = folderId;
    });
    unawaited(_fetchPage(page: 0, replace: true));
  }

  Future<void> _toggleFavorite(DashboardSummary item) async {
    final key = '${item.type}:${item.id}';
    if (!_favoriteInFlight.add(key)) return;
    final nextFav = !item.favorite;

    DashboardSummary updateItem(DashboardSummary s) =>
        s.id == item.id && s.type == item.type
        ? DashboardSummary(
            id: s.id,
            type: s.type,
            title: s.title,
            description: s.description,
            favorite: nextFav,
            template: s.template,
            native: s.native,
            folderId: s.folderId,
            path: s.path,
            webPath: s.webPath,
          )
        : s;

    setState(() {
      _dashboards = _dashboards.map(updateItem).toList();
      _templates = _templates.map(updateItem).toList();
      if (nextFav) {
        if (!_favorites.any((f) => f.id == item.id && f.type == item.type)) {
          _favorites = <DashboardSummary>[..._favorites, updateItem(item)];
        }
      } else {
        _favorites = _favorites
            .where((f) => !(f.id == item.id && f.type == item.type))
            .toList();
      }
    });

    try {
      await widget.auth.run(
        (token) => widget.api.setDashboardFavorite(
          baseUri: widget.baseUri,
          accessToken: token,
          type: item.type,
          id: item.id,
          favorite: nextFav,
        ),
      );
    } catch (_) {
      if (mounted) {
        await _fetchPage(page: 0, replace: true);
      }
    } finally {
      _favoriteInFlight.remove(key);
    }
  }

  void _openDashboard(DashboardSummary item) {
    if (widget.onOpenDashboard != null) {
      widget.onOpenDashboard!(item);
      return;
    }
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => DashboardDetailScreen(
            api: widget.api,
            baseUri: widget.baseUri,
            auth: widget.auth,
            dashboardId: item.id,
            dashboardType: item.type,
            folder: item.folderId ?? _currentFolder,
            initialTitle: item.title,
            isPinnedHome: widget.pinnedHomeDashboardId == item.id,
            onPinHome: widget.onPinHome,
            onUnpinHome: widget.onUnpinHome,
            onFeatureLink: widget.onFeatureLink,
            headlessMap: widget.headlessMap,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Row(
                children: <Widget>[
                  ShiftCircleButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: ShiftSpacing.medium),
                  Expanded(
                    child: Text(
                      'Dashboards',
                      style: ShiftTypography.narrow.pageTitle.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              ShiftSpacing.xsmall,
              ShiftSpacing.side,
              ShiftSpacing.small,
            ),
            child: ShiftPillSearchField(
              controller: _searchController,
              hintText: 'Find a dashboard',
              onChanged: _onSearchChanged,
              onClear: () => _onSearchChanged(''),
            ),
          ),
          if (_query.trim().isEmpty &&
              (_currentFolder != null || _breadcrumbs.isNotEmpty)) ...<Widget>[
            _BreadcrumbBar(
              breadcrumbs: _breadcrumbs,
              onSelectFolder: _openFolder,
            ),
            const ShiftHairlineDivider(indent: 0),
          ],
          Expanded(child: _buildList(palette)),
        ],
      ),
    );
  }

  Widget _buildList(ShiftPalette palette) {
    if (_loading) {
      return ListView(
        padding: const EdgeInsets.all(ShiftSpacing.side),
        children: <Widget>[
          ShiftSkeleton.block(height: 56),
          const SizedBox(height: ShiftSpacing.small),
          ShiftSkeleton.block(height: 56),
          const SizedBox(height: ShiftSpacing.small),
          ShiftSkeleton.block(height: 56),
        ],
      );
    }

    if (_error != null) {
      return ShiftErrorView(
        message: _error!,
        onRetry: () => unawaited(_fetchPage(page: 0, replace: true)),
      );
    }

    final hasContent =
        _favorites.isNotEmpty ||
        _folders.isNotEmpty ||
        _dashboards.isNotEmpty ||
        _templates.isNotEmpty;

    if (!hasContent) {
      return ShiftEmptyView(
        title: _query.trim().isNotEmpty
            ? 'No matching dashboards'
            : 'No dashboards yet',
        message: _query.trim().isNotEmpty
            ? 'Try another search term.'
            : 'Create a dashboard on the web app to view it here.',
        icon: Icons.dashboard_outlined,
      );
    }

    return RefreshIndicator(
      onRefresh: () => _fetchPage(page: 0, replace: true),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: ShiftSpacing.xlarge),
        children: <Widget>[
          if (_query.trim().isEmpty && _favorites.isNotEmpty) ...<Widget>[
            const ShiftSectionHeader(title: 'Favorites'),
            for (var i = 0; i < _favorites.length; i++) ...<Widget>[
              if (i > 0) const ShiftHairlineDivider(),
              _DashboardRow(
                item: _favorites[i],
                onTap: () => _openDashboard(_favorites[i]),
                onToggleFavorite: () =>
                    unawaited(_toggleFavorite(_favorites[i])),
              ),
            ],
          ],
          if (_query.trim().isEmpty && _folders.isNotEmpty) ...<Widget>[
            const ShiftSectionHeader(title: 'Folders'),
            for (var i = 0; i < _folders.length; i++) ...<Widget>[
              if (i > 0) const ShiftHairlineDivider(),
              ShiftRow(
                title: _folders[i].title,
                leading: Icon(
                  Icons.folder_outlined,
                  color: palette.colors.muted,
                ),
                trailing: ShiftTrailing.chevron,
                onTap: () => _openFolder(_folders[i].id),
              ),
            ],
          ],
          if (_dashboards.isNotEmpty) ...<Widget>[
            ShiftSectionHeader(
              title: _query.trim().isNotEmpty ? 'Results' : 'Dashboards',
            ),
            for (var i = 0; i < _dashboards.length; i++) ...<Widget>[
              if (i > 0) const ShiftHairlineDivider(),
              _DashboardRow(
                item: _dashboards[i],
                onTap: () => _openDashboard(_dashboards[i]),
                onToggleFavorite: () =>
                    unawaited(_toggleFavorite(_dashboards[i])),
              ),
            ],
          ],
          if (_query.trim().isEmpty && _templates.isNotEmpty) ...<Widget>[
            const ShiftSectionHeader(title: 'Templates'),
            for (var i = 0; i < _templates.length; i++) ...<Widget>[
              if (i > 0) const ShiftHairlineDivider(),
              _DashboardRow(
                item: _templates[i],
                onTap: () => _openDashboard(_templates[i]),
                onToggleFavorite: () =>
                    unawaited(_toggleFavorite(_templates[i])),
              ),
            ],
          ],
          if (_nextPage != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.medium,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: palette.colors.ink,
                  side: BorderSide(color: palette.colors.line),
                  shape: const StadiumBorder(),
                  minimumSize: Size.fromHeight(palette.minTapTarget),
                ),
                onPressed: _loadingMore
                    ? null
                    : () => unawaited(
                        _fetchPage(page: _nextPage!, replace: false),
                      ),
                child: Text(_loadingMore ? 'Loading...' : 'Load more'),
              ),
            ),
        ],
      ),
    );
  }
}

class _BreadcrumbBar extends StatelessWidget {
  const _BreadcrumbBar({
    required this.breadcrumbs,
    required this.onSelectFolder,
  });

  final List<FolderBreadcrumb> breadcrumbs;
  final ValueChanged<String?> onSelectFolder;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return SizedBox(
      height: 40,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
        children: <Widget>[
          TextButton(
            onPressed: () => onSelectFolder(null),
            child: const Text('All'),
          ),
          for (final crumb in breadcrumbs) ...<Widget>[
            Icon(
              Icons.chevron_right_rounded,
              size: 16,
              color: palette.colors.muted,
            ),
            TextButton(
              onPressed: () => onSelectFolder(crumb.id),
              child: Text(crumb.title),
            ),
          ],
        ],
      ),
    );
  }
}

class _DashboardRow extends StatelessWidget {
  const _DashboardRow({
    required this.item,
    required this.onTap,
    required this.onToggleFavorite,
  });

  final DashboardSummary item;
  final VoidCallback onTap;
  final VoidCallback onToggleFavorite;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final subtitleParts = <String>[
      if (item.type == 'package') 'Package',
      if (item.description != null && item.description!.trim().isNotEmpty)
        item.description!.trim(),
    ];

    return Row(
      children: <Widget>[
        Expanded(
          child: ShiftRow(
            title: item.title,
            subtitle: subtitleParts.isEmpty ? null : subtitleParts.join(' · '),
            leading: Icon(
              item.type == 'package'
                  ? Icons.extension_outlined
                  : Icons.dashboard_outlined,
              color: palette.colors.muted,
            ),
            trailing: ShiftTrailing.chevron,
            onTap: onTap,
          ),
        ),
        IconButton(
          tooltip: item.favorite ? 'Remove favorite' : 'Add favorite',
          onPressed: onToggleFavorite,
          icon: Icon(
            item.favorite ? Icons.star_rounded : Icons.star_outline_rounded,
            color: item.favorite ? palette.colors.brand : palette.colors.muted,
          ),
        ),
      ],
    );
  }
}
