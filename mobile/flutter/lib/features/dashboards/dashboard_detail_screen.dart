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
import 'map_layer_plan.dart';
import 'map_panel_widget.dart';
import 'panel_renderer.dart';

/// Supported dashboard time range selector values.
enum DashboardTimeRange {
  last1h('last_1h', '1h'),
  last6h('last_6h', '6h'),
  last24h('last_24h', '24h'),
  last7d('last_7d', '7d'),
  last30d('last_30d', '30d');

  const DashboardTimeRange(this.wireValue, this.label);
  final String wireValue;
  final String label;
}

class _PanelLoadState {
  const _PanelLoadState({
    this.loading = false,
    this.envelope,
    this.mapPayloads = const {},
    this.errorMessage,
  });

  final bool loading;
  final PanelEnvelope? envelope;
  final Map<String, RawMapLayerPayload> mapPayloads;
  final String? errorMessage;
}

Future<DashboardDetail> _fetchDashboardDetail({
  required ServiceRadarApi api,
  required Uri baseUri,
  required ApiAuth auth,
  required String type,
  required String id,
  String? folder,
}) => type == 'package'
    ? auth.run(
        (token) => api.getPackageDashboard(
          baseUri: baseUri,
          accessToken: token,
          slug: id,
          folder: folder,
        ),
      )
    : auth.run(
        (token) => api.getAuthoredDashboard(
          baseUri: baseUri,
          accessToken: token,
          id: id,
          folder: folder,
        ),
      );

String _detailErrorMessage(Object error) =>
    error is MobileHttpException && error.statusCode == 403
    ? 'You do not have permission to view this dashboard.'
    : 'Could not load this dashboard right now.';

Future<_PanelLoadState> _fetchPanelState({
  required ServiceRadarApi api,
  required Uri baseUri,
  required ApiAuth auth,
  required String type,
  required DashboardDetail detail,
  required DashboardPanelDef panel,
  required Map<String, String> variables,
  required DashboardTimeRange timeRange,
  String? folder,
}) async {
  try {
    final envelope = await auth.run(
      (token) => api.getPanelData(
        baseUri: baseUri,
        accessToken: token,
        type: type,
        dashboardId: detail.id,
        panelId: panel.id,
        folder: folder,
        variables: variables,
        time: timeRange.wireValue,
      ),
    );

    final data = envelope.data;
    if (data is! MapPanelData || envelope.error != null) {
      return _PanelLoadState(envelope: envelope);
    }
    Future<RawMapLayerPayload?> fetchLayer(String layerId) async {
      try {
        final layerRes = await auth.run(
          (token) => api.getLayerData(
            baseUri: baseUri,
            accessToken: token,
            type: type,
            dashboardId: detail.id,
            panelId: panel.id,
            layerId: layerId,
            folder: folder,
            variables: variables,
            time: timeRange.wireValue,
          ),
        );
        return RawMapLayerPayload(
          layerId: layerId,
          bytes: layerRes.bytes,
          truncated: layerRes.truncated,
          unplacedHeader: layerRes.unplaced,
        );
      } catch (_) {
        return null;
      }
    }

    final payloads = await Future.wait(<Future<RawMapLayerPayload?>>[
      for (final layer in data.displayedLayers) fetchLayer(layer.id),
    ]);
    if (payloads.isNotEmpty && payloads.every((p) => p == null)) {
      return const _PanelLoadState(
        errorMessage: 'Could not load this map right now.',
      );
    }
    return _PanelLoadState(
      envelope: envelope,
      mapPayloads: <String, RawMapLayerPayload>{
        for (final payload in payloads.nonNulls) payload.layerId: payload,
      },
    );
  } on MobileHttpException catch (error) {
    return _PanelLoadState(
      errorMessage: error.statusCode == 403
          ? 'You do not have permission to view this panel.'
          : 'Could not load this panel right now.',
    );
  } catch (_) {
    return const _PanelLoadState(
      errorMessage: 'Could not load this panel right now.',
    );
  }
}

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

const String _defaultUntaggedSection = 'General';

List<String> _extractDashboardSections(List<DashboardPanelDef> panels) {
  final nonNullDistinct = <String>{};
  for (final panel in panels) {
    final section = panel.section;
    if (section != null && section.isNotEmpty) {
      nonNullDistinct.add(section);
    }
  }
  if (nonNullDistinct.length < 2) return const [];
  final ordered = <String>[];
  final seen = <String>{};
  for (final panel in panels) {
    final label = (panel.section != null && panel.section!.isNotEmpty)
        ? panel.section!
        : _defaultUntaggedSection;
    if (seen.add(label)) ordered.add(label);
  }
  return List.unmodifiable(ordered);
}

List<DashboardPanelDef> _panelsForSection(
  List<DashboardPanelDef> panels,
  List<String> sections,
  String? selectedSection,
) {
  if (sections.length < 2) return panels;
  final active = (selectedSection != null && sections.contains(selectedSection))
      ? selectedSection
      : sections.first;
  return [
    for (final panel in panels)
      if (((panel.section != null && panel.section!.isNotEmpty)
              ? panel.section!
              : _defaultUntaggedSection) ==
          active)
        panel,
  ];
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

class _HeaderToggleCircleButton extends StatelessWidget {
  const _HeaderToggleCircleButton({
    required this.icon,
    required this.tooltip,
    required this.active,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final bool active;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    if (!active) {
      return ShiftCircleButton(
        icon: icon,
        tooltip: tooltip,
        onPressed: onPressed,
      );
    }
    final palette = ShiftPalette.of(context);
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        selected: true,
        label: tooltip,
        child: Material(
          color: palette.colors.selected,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            customBorder: const CircleBorder(),
            child: SizedBox(
              width: 44,
              height: 44,
              child: Icon(icon, size: 20, color: palette.colors.brand),
            ),
          ),
        ),
      ),
    );
  }
}

class _ShiftPillButton extends StatelessWidget {
  const _ShiftPillButton({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bg = selected ? palette.colors.brandFill : palette.colors.subtle;
    final fg = selected ? palette.colors.onBrand : palette.colors.ink;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: bg,
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          customBorder: const StadiumBorder(),
          child: Container(
            constraints: const BoxConstraints(minHeight: 36),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            alignment: Alignment.center,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ShiftTypography.label
                  .toTextStyle(color: fg, platform: palette.platform)
                  .copyWith(
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SectionTabStrip extends StatelessWidget {
  const _SectionTabStrip({
    required this.sections,
    required this.selected,
    required this.onSelected,
  });

  final List<String> sections;
  final String selected;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      key: const ValueKey<String>('dashboard_section_tabs'),
      scrollDirection: Axis.horizontal,
      child: Row(
        children: <Widget>[
          for (var i = 0; i < sections.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: ShiftSpacing.small),
            _ShiftPillButton(
              label: sections[i],
              selected: selected == sections[i],
              onTap: () => onSelected(sections[i]),
            ),
          ],
        ],
      ),
    );
  }
}

class _TimeRangeStrip extends StatelessWidget {
  const _TimeRangeStrip({required this.selected, required this.onSelected});

  final DashboardTimeRange selected;
  final ValueChanged<DashboardTimeRange> onSelected;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: <Widget>[
          for (
            var i = 0;
            i < DashboardTimeRange.values.length;
            i++
          ) ...<Widget>[
            if (i > 0) const SizedBox(width: ShiftSpacing.small),
            _ShiftPillButton(
              label: DashboardTimeRange.values[i].label,
              selected: selected == DashboardTimeRange.values[i],
              onTap: () => onSelected(DashboardTimeRange.values[i]),
            ),
          ],
        ],
      ),
    );
  }
}

class _DashboardPanelSection extends StatelessWidget {
  const _DashboardPanelSection({
    required this.panel,
    required this.state,
    required this.onRetry,
    this.adminBasemap,
    this.onFeatureLink,
    this.headlessMap = false,
  });

  final DashboardPanelDef panel;
  final _PanelLoadState state;
  final Map<String, Object?>? adminBasemap;
  final VoidCallback onRetry;
  final MapFeatureLinkHandler? onFeatureLink;
  final bool headlessMap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.medium,
        ShiftSpacing.side,
        ShiftSpacing.medium,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Semantics(
            header: true,
            child: Text(
              panel.title,
              style: ShiftTypography.narrow.section.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          const SizedBox(height: ShiftSpacing.small),
          if (state.loading && state.envelope == null)
            ShiftSkeleton.block(height: 88)
          else if (state.errorMessage != null)
            PanelErrorView(
              error: PanelError(
                code: 'query_failed',
                message: state.errorMessage!,
              ),
              onRetry: onRetry,
            )
          else if (state.envelope != null)
            PanelRenderer(
              envelope: state.envelope!,
              mapPayloads: state.mapPayloads,
              adminBasemap: adminBasemap,
              onRetry: onRetry,
              onFeatureLink: onFeatureLink,
              headlessMap: headlessMap,
            )
          else
            ShiftSkeleton.block(height: 64),
        ],
      ),
    );
  }
}

class _VariableTextDialog extends StatefulWidget {
  const _VariableTextDialog({required this.label, required this.initialValue});

  final String label;
  final String initialValue;

  @override
  State<_VariableTextDialog> createState() => _VariableTextDialogState();
}

class _VariableTextDialogState extends State<_VariableTextDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialValue,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.label),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(labelText: widget.label),
        onSubmitted: (value) => Navigator.of(context).pop(value),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: const Text('Apply'),
        ),
      ],
    );
  }
}

/// Panels of one dashboard laid out inline (no scaffold or scroll view), used
/// when the dashboard is pinned as Home. Uses default variables and 24h range.
class DashboardPanelsInline extends StatefulWidget {
  const DashboardPanelsInline({
    super.key,
    required this.api,
    required this.baseUri,
    required this.auth,
    required this.dashboardId,
    required this.dashboardType,
    this.onFeatureLink,
    this.headlessMap = false,
  });

  final ServiceRadarApi api;
  final Uri baseUri;
  final ApiAuth auth;
  final String dashboardId;
  final String dashboardType;
  final MapFeatureLinkHandler? onFeatureLink;
  final bool headlessMap;

  @override
  State<DashboardPanelsInline> createState() => _DashboardPanelsInlineState();
}

class _DashboardPanelsInlineState extends State<DashboardPanelsInline> {
  DashboardDetail? _detail;
  String? _error;
  final Map<String, _PanelLoadState> _panelStates = {};
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant DashboardPanelsInline oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dashboardId != widget.dashboardId ||
        oldWidget.dashboardType != widget.dashboardType ||
        oldWidget.baseUri != widget.baseUri) {
      _detail = null;
      _panelStates.clear();
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() => _error = null);
    try {
      final detail = await _fetchDashboardDetail(
        api: widget.api,
        baseUri: widget.baseUri,
        auth: widget.auth,
        type: widget.dashboardType,
        id: widget.dashboardId,
      );
      if (!mounted || generation != _generation) return;
      setState(() => _detail = detail);
      await Future.wait(<Future<void>>[
        for (final panel in detail.panels) _loadPanel(detail, panel),
      ]);
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() => _error = _detailErrorMessage(error));
    }
  }

  Future<void> _loadPanel(
    DashboardDetail detail,
    DashboardPanelDef panel,
  ) async {
    if (!mounted) return;
    final generation = _generation;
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
      variables: detail.defaultVariableValues(),
      timeRange: DashboardTimeRange.last24h,
    );
    if (!mounted || generation != _generation) return;
    setState(() => _panelStates[panel.id] = next);
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    if (_error != null) {
      return Padding(
        key: const ValueKey<String>('home_pinned_dashboard_error'),
        padding: const EdgeInsets.all(ShiftSpacing.side),
        child: ShiftErrorView(
          message: _error!,
          onRetry: () => unawaited(_load()),
        ),
      );
    }
    if (detail == null) {
      return Padding(
        key: const ValueKey<String>('home_pinned_dashboard_loading'),
        padding: const EdgeInsets.all(ShiftSpacing.side),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            ShiftSkeleton.block(height: 140),
            const SizedBox(height: ShiftSpacing.medium),
            ShiftSkeleton.block(height: 200),
          ],
        ),
      );
    }
    if (detail.panels.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(ShiftSpacing.side),
        child: ShiftEmptyView(
          title: 'No panels yet',
          message: 'Add panels to this dashboard on the web app.',
        ),
      );
    }
    return Column(
      key: const ValueKey<String>('home_pinned_dashboard_panels'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (var i = 0; i < detail.panels.length; i++) ...<Widget>[
          if (i > 0) const ShiftHairlineDivider(indent: 0),
          _DashboardPanelSection(
            panel: detail.panels[i],
            state: _panelStates[detail.panels[i].id] ?? const _PanelLoadState(),
            adminBasemap: detail.basemap,
            headlessMap: widget.headlessMap,
            onFeatureLink: widget.onFeatureLink,
            onRetry: () => unawaited(_loadPanel(detail, detail.panels[i])),
          ),
        ],
      ],
    );
  }
}
