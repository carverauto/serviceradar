import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/models/dashboard.dart';
import '../../core/network/api_auth.dart';
import '../../core/models/panel_data.dart';
import '../../core/network/http_transport.dart';
import '../../core/network/serviceradar_api.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'dashboard_web_actions.dart';
import 'map_layer_plan.dart';
import 'map_panel_widget.dart';
import 'panel_renderer.dart';

part 'dashboard_load.dart';
part 'dashboard_controls.dart';
part 'dashboard_inline.dart';

/// Detail screen for a single authored or SDK package dashboard.
///
/// Supports time range selection (`last_1h|last_6h|last_24h|last_7d|last_30d`),
/// variable selector chips (duplicate names keep first), pull-to-refresh,
/// pin-as-Home action, and strict per-panel loading/error isolation.
class DashboardDetailScreen extends StatefulWidget {
  const DashboardDetailScreen({
    super.key,
    required this.api,
    required this.baseUri,
    required this.auth,
    required this.dashboardId,
    required this.dashboardType,
    this.folder,
    this.initialTitle,
    this.isPinnedHome = false,
    this.onPinHome,
    this.onUnpinHome,
    this.onFeatureLink,
    this.headlessMap = false,
  });

  final ServiceRadarApi api;
  final Uri baseUri;
  final ApiAuth auth;
  final String dashboardId;
  final String dashboardType;
  final String? folder;
  final String? initialTitle;
  final bool isPinnedHome;
  final ValueChanged<DashboardDetail>? onPinHome;
  final VoidCallback? onUnpinHome;
  final MapFeatureLinkHandler? onFeatureLink;
  final bool headlessMap;

  @override
  State<DashboardDetailScreen> createState() => _DashboardDetailScreenState();
}

class _DashboardDetailScreenState extends State<DashboardDetailScreen> {
  DashboardDetail? _detail;
  bool _loadingDetail = true;
  String? _detailError;
  DashboardTimeRange _timeRange = DashboardTimeRange.last24h;
  String? _selectedSection;
  Map<String, String> _variables = const {};
  final Map<String, _PanelLoadState> _panelStates = {};
  late bool _isPinnedHome;
  late bool _isFavorite;
  bool _togglingFavorite = false;
  int _panelGeneration = 0;
  int _detailGeneration = 0;

  @override
  void initState() {
    super.initState();
    _isPinnedHome = widget.isPinnedHome;
    _isFavorite = false;
    unawaited(_loadDetail());
  }

  @override
  void didUpdateWidget(covariant DashboardDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isPinnedHome != widget.isPinnedHome) {
      _isPinnedHome = widget.isPinnedHome;
    }
    if (oldWidget.dashboardId != widget.dashboardId ||
        oldWidget.dashboardType != widget.dashboardType ||
        oldWidget.folder != widget.folder ||
        oldWidget.baseUri != widget.baseUri) {
      _detail = null;
      _selectedSection = null;
      _panelStates.clear();
      _panelGeneration++;
      unawaited(_loadDetail());
    }
  }

  Future<void> _loadDetail() async {
    final generation = ++_detailGeneration;
    setState(() {
      _loadingDetail = true;
      _detailError = null;
    });
    try {
      final detail = await _fetchDashboardDetail(
        api: widget.api,
        baseUri: widget.baseUri,
        auth: widget.auth,
        type: widget.dashboardType,
        id: widget.dashboardId,
        folder: widget.folder,
      );
      if (!mounted || generation != _detailGeneration) return;
      setState(() {
        final sections = _extractDashboardSections(detail.panels);
        _detail = detail;
        _isFavorite = detail.favorite;
        _variables = detail.defaultVariableValues();
        _selectedSection = sections.isEmpty
            ? null
            : (_selectedSection != null && sections.contains(_selectedSection)
                  ? _selectedSection
                  : sections.first);
        _loadingDetail = false;
      });
      await _loadAllPanels(detail);
    } catch (error) {
      if (!mounted || generation != _detailGeneration) return;
      setState(() {
        _loadingDetail = false;
        _detailError = _detailErrorMessage(error);
      });
    }
  }

  Future<void> _loadAllPanels(DashboardDetail detail) async {
    final generation = ++_panelGeneration;
    await Future.wait(<Future<void>>[
      for (final panel in detail.panels)
        _loadSinglePanel(detail, panel, generation: generation),
    ]);
  }

  Future<void> _loadSinglePanel(
    DashboardDetail detail,
    DashboardPanelDef panel, {
    int? generation,
  }) async {
    if (!mounted) return;
    final requestGeneration = generation ?? _panelGeneration;
    setState(() {
      _panelStates[panel.id] = const _PanelLoadState(loading: true);
    });
    final next = await _fetchPanelState(
      api: widget.api,
      baseUri: widget.baseUri,
      auth: widget.auth,
      type: widget.dashboardType,
      detail: detail,
      panel: panel,
      variables: _variables,
      timeRange: _timeRange,
      folder: widget.folder,
    );
    if (!mounted || requestGeneration != _panelGeneration) return;
    setState(() => _panelStates[panel.id] = next);
  }

  Future<void> _refresh() async {
    final detail = _detail;
    if (detail == null) {
      await _loadDetail();
    } else {
      await _loadAllPanels(detail);
    }
  }

  void _selectTimeRange(DashboardTimeRange range) {
    if (_timeRange == range) return;
    setState(() => _timeRange = range);
    final detail = _detail;
    if (detail != null) {
      unawaited(_loadAllPanels(detail));
    }
  }

  void _selectVariable(String name, String value) {
    if (_variables[name] == value) return;
    setState(() => _variables = {..._variables, name: value});
    final detail = _detail;
    if (detail != null) {
      unawaited(_loadAllPanels(detail));
    }
  }

  Future<void> _toggleFavorite() async {
    final detail = _detail;
    if (detail == null || _togglingFavorite) return;
    final target = !_isFavorite;
    setState(() {
      _togglingFavorite = true;
      _isFavorite = target;
    });
    try {
      await widget.auth.run(
        (token) => widget.api.setDashboardFavorite(
          baseUri: widget.baseUri,
          accessToken: token,
          type: widget.dashboardType,
          id: detail.id,
          favorite: target,
        ),
      );
    } catch (_) {
      if (mounted) setState(() => _isFavorite = !target);
    } finally {
      if (mounted) setState(() => _togglingFavorite = false);
    }
  }

  Future<void> _promptVariableEditor(DashboardVariable variable) async {
    final current = _variables[variable.name] ?? variable.defaultValue;
    final updated = await showDialog<String>(
      context: context,
      builder: (dialogContext) => variable.options.isNotEmpty
          ? AlertDialog(
              title: Text(variable.label),
              content: Wrap(
                spacing: ShiftSpacing.small,
                runSpacing: ShiftSpacing.small,
                children: <Widget>[
                  for (final option in variable.options)
                    ChoiceChip(
                      label: Text(option),
                      selected: current == option,
                      onSelected: (_) =>
                          Navigator.of(dialogContext).pop(option),
                    ),
                ],
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Cancel'),
                ),
              ],
            )
          : _VariableTextDialog(label: variable.label, initialValue: current),
    );
    if (updated != null && mounted) {
      _selectVariable(variable.name, updated);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final detail = _detail;
    final title = detail?.title ?? widget.initialTitle ?? 'Dashboard';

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
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                  ),
                  if (detail != null) ...<Widget>[
                    const SizedBox(width: ShiftSpacing.small),
                    _HeaderToggleCircleButton(
                      icon: _isFavorite
                          ? Icons.star_rounded
                          : Icons.star_outline_rounded,
                      tooltip: _isFavorite
                          ? 'Remove favorite'
                          : 'Favorite dashboard',
                      active: _isFavorite,
                      onPressed: _toggleFavorite,
                    ),
                    if (widget.onPinHome != null) ...<Widget>[
                      const SizedBox(width: ShiftSpacing.small),
                      _HeaderToggleCircleButton(
                        icon: _isPinnedHome
                            ? Icons.push_pin_rounded
                            : Icons.push_pin_outlined,
                        tooltip: _isPinnedHome
                            ? 'Pinned as Home'
                            : 'Pin as Home',
                        active: _isPinnedHome,
                        onPressed: () {
                          final unpin = _isPinnedHome;
                          setState(() => _isPinnedHome = !unpin);
                          if (unpin) {
                            widget.onUnpinHome?.call();
                          } else {
                            widget.onPinHome!(detail);
                          }
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                unpin
                                    ? 'Home opens with Overview'
                                    : 'Pinned "${detail.title}" as Home',
                              ),
                            ),
                          );
                        },
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
          Expanded(child: _buildBody(palette, detail)),
        ],
      ),
    );
  }

  Widget _buildBody(ShiftPalette palette, DashboardDetail? detail) {
    if (_loadingDetail && detail == null) {
      return ListView(
        padding: const EdgeInsets.all(ShiftSpacing.side),
        children: <Widget>[
          ShiftSkeleton.block(height: 36),
          const SizedBox(height: ShiftSpacing.medium),
          ShiftSkeleton.block(height: 140),
          const SizedBox(height: ShiftSpacing.medium),
          ShiftSkeleton.block(height: 200),
        ],
      );
    }

    if (_detailError != null && detail == null) {
      return ShiftErrorView(
        message: _detailError!,
        onRetry: () => unawaited(_loadDetail()),
      );
    }

    if (detail == null) {
      return const ShiftEmptyView(title: 'Dashboard not found');
    }

    final uniqueVars = detail.variables;
    final sections = _extractDashboardSections(detail.panels);
    final activeSection = sections.isEmpty
        ? null
        : (_selectedSection != null && sections.contains(_selectedSection)
              ? _selectedSection
              : sections.first);
    final visiblePanels = _panelsForSection(
      detail.panels,
      sections,
      activeSection,
    );

    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: ShiftSpacing.xlarge),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (detail.description != null &&
                    detail.description!.trim().isNotEmpty) ...<Widget>[
                  Text(
                    detail.description!,
                    style: ShiftTypography.detail.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                  const SizedBox(height: ShiftSpacing.small),
                ],
                if (detail.id == widget.dashboardId)
                  DashboardWebActions(
                    baseUri: widget.baseUri,
                    auth: widget.auth,
                    kind: widget.dashboardType,
                    id: detail.id,
                    path: detail.webPath,
                    folder:
                        detail.template && detail.folder?.id == widget.folder
                        ? detail.folder?.id
                        : null,
                  ),
                _TimeRangeStrip(
                  selected: _timeRange,
                  onSelected: _selectTimeRange,
                ),
                if (uniqueVars.isNotEmpty) ...<Widget>[
                  const SizedBox(height: ShiftSpacing.small),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: <Widget>[
                        for (var i = 0; i < uniqueVars.length; i++) ...<Widget>[
                          if (i > 0) const SizedBox(width: ShiftSpacing.small),
                          _ShiftPillButton(
                            label:
                                '${uniqueVars[i].label}: ${_variables[uniqueVars[i].name] ?? uniqueVars[i].defaultValue}',
                            selected: false,
                            onTap: () =>
                                unawaited(_promptVariableEditor(uniqueVars[i])),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                if (sections.length >= 2) ...<Widget>[
                  const SizedBox(height: ShiftSpacing.small),
                  _SectionTabStrip(
                    sections: sections,
                    selected: activeSection!,
                    onSelected: (section) {
                      if (_selectedSection == section) return;
                      setState(() => _selectedSection = section);
                    },
                  ),
                ],
                const SizedBox(height: ShiftSpacing.medium),
              ],
            ),
          ),
          const ShiftHairlineDivider(indent: 0),
          if (detail.panels.isEmpty)
            const Padding(
              padding: EdgeInsets.all(ShiftSpacing.side),
              child: ShiftEmptyView(
                title: 'No panels yet',
                message: 'Add panels to this dashboard on the web app.',
              ),
            )
          else
            for (var i = 0; i < visiblePanels.length; i++) ...<Widget>[
              if (i > 0) const ShiftHairlineDivider(indent: 0),
              _DashboardPanelSection(
                panel: visiblePanels[i],
                state:
                    _panelStates[visiblePanels[i].id] ??
                    const _PanelLoadState(),
                adminBasemap: detail.basemap,
                headlessMap: widget.headlessMap,
                onFeatureLink: widget.onFeatureLink,
                onRetry: () =>
                    unawaited(_loadSinglePanel(detail, visiblePanels[i])),
              ),
            ],
        ],
      ),
    );
  }
}
