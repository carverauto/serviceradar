part of 'dashboard_detail_screen.dart';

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
    return Column(
      key: const ValueKey<String>('home_pinned_dashboard_panels'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (detail.id == widget.dashboardId)
          DashboardWebActions(
            baseUri: widget.baseUri,
            auth: widget.auth,
            kind: widget.dashboardType,
            id: detail.id,
            path: detail.webPath,
            folder: detail.template ? detail.folder?.id : null,
          ),
        if (detail.panels.isEmpty)
          const Padding(
            padding: EdgeInsets.all(ShiftSpacing.side),
            child: ShiftEmptyView(
              title: 'No panels yet',
              message: 'Add panels to this dashboard on the web app.',
            ),
          ),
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
