import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/models/dashboard.dart';
import '../../core/models/panel_data.dart';
import '../../core/network/http_transport.dart';
import '../../core/network/serviceradar_api.dart';
import '../../theme/shift_theme.dart';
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
    required this.accessToken,
    required this.dashboardId,
    required this.dashboardType,
    this.folder,
    this.initialTitle,
    this.isPinnedHome = false,
    this.onPinHome,
    this.onFeatureLink,
    this.headlessMap = false,
  });

  final ServiceRadarApi api;
  final Uri baseUri;
  final String accessToken;
  final String dashboardId;
  final String dashboardType;
  final String? folder;
  final String? initialTitle;
  final bool isPinnedHome;
  final ValueChanged<DashboardDetail>? onPinHome;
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
  Map<String, String> _variables = const {};
  final Map<String, _PanelLoadState> _panelStates = {};
  late bool _isPinnedHome;
  late bool _isFavorite;
  bool _togglingFavorite = false;

  @override
  void initState() {
    super.initState();
    _isPinnedHome = widget.isPinnedHome;
    _isFavorite = false;
    unawaited(_loadDetail());
  }

  /// Deduplicates variables by name, keeping the first occurrence.
  static List<DashboardVariable> deduplicateVariables(
    List<DashboardVariable> raw,
  ) {
    final seen = <String>{};
    return <DashboardVariable>[
      for (final variable in raw)
        if (variable.name.isNotEmpty && seen.add(variable.name)) variable,
    ];
  }

  Future<void> _loadDetail() async {
    setState(() {
      _loadingDetail = true;
      _detailError = null;
    });
    try {
      final detail = widget.dashboardType == 'package'
          ? await widget.api.getPackageDashboard(
              baseUri: widget.baseUri,
              accessToken: widget.accessToken,
              slug: widget.dashboardId,
              folder: widget.folder,
            )
          : await widget.api.getAuthoredDashboard(
              baseUri: widget.baseUri,
              accessToken: widget.accessToken,
              id: widget.dashboardId,
              folder: widget.folder,
            );
      if (!mounted) return;
      final uniqueVars = deduplicateVariables(detail.variables);
      final defaults = <String, String>{
        for (final v in uniqueVars) v.name: v.defaultValue,
      };
      setState(() {
        _detail = detail;
        _isFavorite = detail.favorite;
        _variables = defaults;
        _loadingDetail = false;
      });
      await _loadAllPanels(detail);
    } on MobileHttpException catch (error) {
      if (!mounted) return;
      setState(() {
        _loadingDetail = false;
        _detailError = error.statusCode == 403
            ? 'You do not have permission to view this dashboard.'
            : 'Could not load this dashboard right now.';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingDetail = false;
        _detailError = 'Could not load this dashboard right now.';
      });
    }
  }

  Future<void> _loadAllPanels(DashboardDetail detail) async {
    await Future.wait(<Future<void>>[
      for (final panel in detail.panels) _loadSinglePanel(detail, panel),
    ]);
  }

  Future<void> _loadSinglePanel(
    DashboardDetail detail,
    DashboardPanelDef panel,
  ) async {
    if (!mounted) return;
    setState(() {
      _panelStates[panel.id] = const _PanelLoadState(loading: true);
    });
    try {
      final envelope = await widget.api.getPanelData(
        baseUri: widget.baseUri,
        accessToken: widget.accessToken,
        type: widget.dashboardType,
        dashboardId: detail.id,
        panelId: panel.id,
        folder: widget.folder,
        variables: _variables,
        time: _timeRange.wireValue,
      );

      final mapPayloads = <String, RawMapLayerPayload>{};
      final data = envelope.data;
      if (data is MapPanelData && envelope.error == null) {
        for (final layer in data.displayedLayers) {
          final layerRes = await widget.api.getLayerData(
            baseUri: widget.baseUri,
            accessToken: widget.accessToken,
            type: widget.dashboardType,
            dashboardId: detail.id,
            panelId: panel.id,
            layerId: layer.id,
            folder: widget.folder,
            variables: _variables,
            time: _timeRange.wireValue,
          );
          mapPayloads[layer.id] = RawMapLayerPayload(
            layerId: layer.id,
            bytes: layerRes.bytes,
            truncated: layerRes.truncated,
            unplacedHeader: layerRes.unplaced,
          );
        }
      }

      if (!mounted) return;
      setState(() {
        _panelStates[panel.id] = _PanelLoadState(
          envelope: envelope,
          mapPayloads: mapPayloads,
        );
      });
    } on MobileHttpException catch (error) {
      if (!mounted) return;
      setState(() {
        _panelStates[panel.id] = _PanelLoadState(
          errorMessage: error.statusCode == 403
              ? 'You do not have permission to view this panel.'
              : 'Could not load this panel right now.',
        );
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _panelStates[panel.id] = const _PanelLoadState(
          errorMessage: 'Could not load this panel right now.',
        );
      });
    }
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
      await widget.api.setDashboardFavorite(
        baseUri: widget.baseUri,
        accessToken: widget.accessToken,
        type: widget.dashboardType,
        id: detail.id,
        favorite: target,
      );
    } catch (_) {
      if (mounted) setState(() => _isFavorite = !target);
    } finally {
      if (mounted) setState(() => _togglingFavorite = false);
    }
  }

  Future<void> _promptVariableEditor(DashboardVariable variable) async {
    final controller = TextEditingController(
      text: _variables[variable.name] ?? variable.defaultValue,
    );
    final updated = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(variable.label),
        content: variable.options.isNotEmpty
            ? Wrap(
                spacing: ShiftSpacing.small,
                runSpacing: ShiftSpacing.small,
                children: <Widget>[
                  for (final option in variable.options)
                    ChoiceChip(
                      label: Text(option),
                      selected: _variables[variable.name] == option,
                      onSelected: (_) =>
                          Navigator.of(dialogContext).pop(option),
                    ),
                ],
              )
            : TextField(
                controller: controller,
                autofocus: true,
                decoration: InputDecoration(labelText: variable.label),
                onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
              ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          if (variable.options.isEmpty)
            FilledButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(controller.text.trim()),
              child: const Text('Apply'),
            ),
        ],
      ),
    );
    controller.dispose();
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
      appBar: AppBar(
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: <Widget>[
          if (detail != null) ...<Widget>[
            IconButton(
              tooltip: _isFavorite ? 'Remove favorite' : 'Favorite dashboard',
              onPressed: _toggleFavorite,
              icon: Icon(
                _isFavorite ? Icons.star_rounded : Icons.star_outline_rounded,
                color: _isFavorite ? palette.status.warning.fill : null,
              ),
            ),
            if (widget.onPinHome != null)
              IconButton(
                tooltip: _isPinnedHome ? 'Pinned as Home' : 'Pin as Home',
                onPressed: () {
                  setState(() => _isPinnedHome = true);
                  widget.onPinHome!(detail);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Pinned "${detail.title}" as Home')),
                  );
                },
                icon: Icon(
                  _isPinnedHome
                      ? Icons.push_pin_rounded
                      : Icons.push_pin_outlined,
                ),
              ),
          ],
        ],
      ),
      body: _buildBody(palette, detail),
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

    final uniqueVars = deduplicateVariables(detail.variables);

    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          ShiftSpacing.side,
          ShiftSpacing.small,
          ShiftSpacing.side,
          ShiftSpacing.xlarge,
        ),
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
          _TimeRangeStrip(selected: _timeRange, onSelected: _selectTimeRange),
          if (uniqueVars.isNotEmpty) ...<Widget>[
            const SizedBox(height: ShiftSpacing.small),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: <Widget>[
                  for (final variable in uniqueVars) ...<Widget>[
                    ActionChip(
                      label: Text(
                        '${variable.label}: ${_variables[variable.name] ?? variable.defaultValue}',
                      ),
                      onPressed: () =>
                          unawaited(_promptVariableEditor(variable)),
                    ),
                    const SizedBox(width: ShiftSpacing.small),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: ShiftSpacing.medium),
          if (detail.panels.isEmpty)
            const ShiftEmptyView(
              title: 'No panels yet',
              message: 'Add panels to this dashboard on the web app.',
            )
          else
            for (final panel in detail.panels) ...<Widget>[
              _DashboardPanelCard(
                panel: panel,
                state: _panelStates[panel.id] ?? const _PanelLoadState(),
                adminBasemap: detail.basemap,
                headlessMap: widget.headlessMap,
                onFeatureLink: widget.onFeatureLink,
                onRetry: () => unawaited(_loadSinglePanel(detail, panel)),
              ),
              const SizedBox(height: ShiftSpacing.medium),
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
          for (final range in DashboardTimeRange.values) ...<Widget>[
            ChoiceChip(
              label: Text(range.label),
              selected: selected == range,
              onSelected: (_) => onSelected(range),
            ),
            const SizedBox(width: ShiftSpacing.small),
          ],
        ],
      ),
    );
  }
}

class _DashboardPanelCard extends StatelessWidget {
  const _DashboardPanelCard({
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
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(ShiftSpacing.medium),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Semantics(
              header: true,
              child: Text(
                panel.title,
                style: ShiftTypography.heading.toTextStyle(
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
      ),
    );
  }
}
