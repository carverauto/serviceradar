import 'dart:async';

import 'package:maplibre/maplibre.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/panel_data.dart';
import '../../theme/shift_theme.dart';
import 'map_layer_plan.dart';
import 'panel_tables.dart';

/// Navigation callback emitted when an operator taps a feature link inside the
/// map feature detail sheet (for example `device`, `alert`, or `dashboard`).
typedef MapFeatureLinkHandler = void Function(String linkType, String linkId);

/// Renders a ServiceRadar `map` panel using MapLibre with offline Natural Earth
/// GeoJSON style fallback, strict 6-layer capping, Arrow IPC feature rendering,
/// clustering, feature tap bottom sheets, and bounded tile-retry backoff.
class MapPanelWidget extends StatefulWidget {
  const MapPanelWidget({
    super.key,
    required this.data,
    this.payloads = const {},
    this.adminBasemap,
    this.onFeatureLink,
    this.headless = false,
    this.height = 280,
    this.retryPolicy,
  });

  final MapPanelData data;
  final Map<String, RawMapLayerPayload> payloads;
  final Map<String, Object?>? adminBasemap;
  final MapFeatureLinkHandler? onFeatureLink;

  /// When `true`, renders the structured map plan summary and notes without
  /// mounting a native GPU [MapLibreMap] texture (useful in `flutter test`).
  final bool headless;
  final double height;
  final MapTileRetryPolicy? retryPolicy;

  @override
  State<MapPanelWidget> createState() => _MapPanelWidgetState();
}

class _MapPanelWidgetState extends State<MapPanelWidget> {
  late MapTileRetryPolicy _retryPolicy;
  Timer? _retryTimer;
  int _styleReloadGeneration = 0;
  bool _forceOfflineFallback = false;
  MapController? _controller;
  StyleController? _styleController;
  Brightness? _styledBrightness;
  Future<void> _syncChain = Future<void>.value();

  @override
  void initState() {
    super.initState();
    _retryPolicy = widget.retryPolicy ?? MapTileRetryPolicy();
  }

  @override
  void didUpdateWidget(covariant MapPanelWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.retryPolicy != widget.retryPolicy) {
      _retryTimer?.cancel();
      _retryPolicy = widget.retryPolicy ?? MapTileRetryPolicy();
    }
    if (mapLayerStyleSignature(oldWidget.data) !=
            mapLayerStyleSignature(widget.data) ||
        '${oldWidget.adminBasemap}' != '${widget.adminBasemap}') {
      _forceOfflineFallback = false;
      _reloadStyle();
      return;
    }
    if (oldWidget.payloads != widget.payloads ||
        oldWidget.data != widget.data) {
      unawaited(_syncStyleLayers());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = ShiftPalette.of(context).brightness;
    if (_styledBrightness != null && _styledBrightness != brightness) {
      _reloadStyle();
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  MapLayerPlan _buildPlan(Brightness brightness) {
    final effectiveAdminBasemap = _forceOfflineFallback
        ? null
        : widget.adminBasemap;
    return MapLayerPlan.build(
      data: widget.data,
      payloads: widget.payloads,
      brightness: brightness,
      adminBasemap: effectiveAdminBasemap,
    );
  }

  void _handleMapError(MapEventError event) {
    if (event.kind != MapErrorKind.source &&
        event.kind != MapErrorKind.style &&
        event.kind != MapErrorKind.styleParse) {
      return;
    }
    if (_forceOfflineFallback || !mounted) return;
    final brightness = ShiftPalette.of(context).brightness;
    if (_buildPlan(brightness).basemap is OfflineMapBasemap) return;
    if (_retryTimer?.isActive ?? false) return;
    final delay = _retryPolicy.nextRetryDelay();
    if (delay == null) {
      setState(() {
        _forceOfflineFallback = true;
        _reloadStyle();
      });
      return;
    }
    _retryTimer = Timer(delay, () {
      if (!mounted) return;
      setState(_reloadStyle);
    });
  }

  void _reloadStyle() {
    _retryTimer?.cancel();
    _controller = null;
    _styleController = null;
    _styledBrightness = null;
    _styleReloadGeneration++;
  }

  Future<void> _onStyleLoaded(StyleController style) async {
    _styleController = style;
    await _syncStyleLayers();
  }

  Future<void> _syncStyleLayers() {
    final next = _syncChain.then((_) => _syncStyleLayersNow());
    _syncChain = next.catchError((Object _) {});
    return next;
  }

  bool _styleIsCurrent(StyleController style) =>
      mounted && identical(_styleController, style);

  Future<void> _syncStyleLayersNow() async {
    final style = _styleController;
    if (style == null || !mounted) return;
    final palette = ShiftPalette.of(context);
    final plan = _buildPlan(palette.brightness);
    _styledBrightness = palette.brightness;

    for (final planned in plan.layers) {
      if (!_styleIsCurrent(style)) return;
      final spec = planned.spec;
      final sourceId = 'sr-src-${spec.id}';
      final geoJsonData = GeoJsonData.text(planned.toFeatureCollectionJson());
      final existing = style.sources.where((s) => s.id == sourceId).firstOrNull;
      if (existing != null) {
        await style.sources.updateGeoJsonData(sourceId, geoJsonData);
        continue;
      }
      if (!_styleIsCurrent(style)) return;

      final cluster = spec.cluster != null && spec.type == 'scatterplot'
          ? GeoJsonCluster(
              radius: spec.cluster!.radiusPixels.round(),
              maxZoom: spec.cluster!.disableAtZoom,
            )
          : null;

      await style.sources.add(
        GeoJsonSource.data(id: sourceId, data: geoJsonData, cluster: cluster),
      );
      if (!_styleIsCurrent(style)) return;

      switch (spec.type) {
        case 'scatterplot':
          await _addScatterLayers(style, sourceId, spec, palette);
        case 'text':
          await _addTextLayer(style, sourceId, spec, palette);
        case 'line':
        case 'arc':
          await _addLineLayer(style, sourceId, spec, palette);
      }
    }
  }

  Future<void> _addScatterLayers(
    StyleController style,
    String sourceId,
    MapLayerSpec spec,
    ShiftPalette palette,
  ) async {
    final defaultColor = resolveMapTokenColor(spec.defaultFillColor, palette);
    final circleColor = _buildFillColorExpression(spec, palette, defaultColor);
    final baseRadius = (spec.radiusMin ?? 6).clamp(3.0, 24.0);

    await style.layers.add(
      CircleStyleLayer(
        id: 'sr-layer-${spec.id}',
        sourceId: sourceId,
        minZoom: spec.minZoom ?? 0,
        filter: spec.cluster != null
            ? Expression.raw(const [
                '!',
                ['has', 'point_count'],
              ])
            : null,
        color: circleColor,
        radius: Expression.literal(baseRadius),
        strokeWidth: const Expression.literal(1.5),
        strokeColor: Expression.literal(palette.colors.surface),
        onClick: (event) {
          event.stopPropagation();
          _openFeatureSheet(spec.id, event.feature.properties);
        },
      ),
    );

    if (spec.cluster != null) {
      final clusterColor = resolveMapTokenColor(
        spec.cluster!.fillColor,
        palette,
      );
      await style.layers.add(
        CircleStyleLayer(
          id: 'sr-cluster-${spec.id}',
          sourceId: sourceId,
          filter: Expression.raw(const ['has', 'point_count']),
          color: Expression.literal(clusterColor),
          radius: const Expression.literal(16),
          strokeWidth: const Expression.literal(2),
          strokeColor: Expression.literal(palette.colors.surface),
          onClick: (event) {
            event.stopPropagation();
            unawaited(_zoomIntoCluster(sourceId, event.feature, event.point));
          },
        ),
      );
      await style.layers.add(
        SymbolStyleLayer(
          id: 'sr-cluster-count-${spec.id}',
          sourceId: sourceId,
          filter: Expression.raw(const ['has', 'point_count']),
          textField: Expression.raw(const ['get', 'point_count_abbreviated']),
          textSize: const Expression.literal(12),
          textColor: Expression.literal(palette.colors.onBrand),
        ),
      );
    }
  }

  Future<void> _zoomIntoCluster(
    String sourceId,
    RenderedFeature feature,
    Geographic point,
  ) async {
    final controller = _controller;
    final clusterId = feature.properties['cluster_id'];
    if (controller == null || clusterId is! num) return;
    final nextZoom = await controller.getClusterExpansionZoom(
      sourceId,
      clusterId.toInt(),
    );
    if (!mounted || !identical(_controller, controller)) return;
    await controller.animateCamera(
      CameraUpdate.position(center: point, zoom: nextZoom),
    );
  }

  Future<void> _addTextLayer(
    StyleController style,
    String sourceId,
    MapLayerSpec spec,
    ShiftPalette palette,
  ) async {
    final field = spec.textField;
    if (field == null || field.isEmpty) return;
    final textColor = resolveMapTokenColor(
      spec.color,
      palette,
      fallback: palette.colors.ink,
    );
    await style.layers.add(
      SymbolStyleLayer(
        id: 'sr-layer-${spec.id}',
        sourceId: sourceId,
        minZoom: spec.minZoom ?? 0,
        textField: Expression.raw(<Object?>['get', field]),
        textSize: Expression.literal(spec.size ?? 12),
        textColor: Expression.literal(textColor),
        textHaloColor: Expression.literal(palette.colors.surface),
        textHaloWidth: const Expression.literal(1.2),
      ),
    );
  }

  Future<void> _addLineLayer(
    StyleController style,
    String sourceId,
    MapLayerSpec spec,
    ShiftPalette palette,
  ) async {
    final lineColor = resolveMapTokenColor(spec.color, palette);
    await style.layers.add(
      LineStyleLayer(
        id: 'sr-layer-${spec.id}',
        sourceId: sourceId,
        minZoom: spec.minZoom ?? 0,
        color: Expression.literal(lineColor),
        width: Expression.literal(spec.width ?? 2),
        opacity: const Expression.literal(0.85),
      ),
    );
  }

  Expression<Color> _buildFillColorExpression(
    MapLayerSpec spec,
    ShiftPalette palette,
    Color fallback,
  ) {
    final field = spec.fillColorField;
    if (field == null || field.isEmpty || spec.fillColorMap.isEmpty) {
      return Expression.literal(fallback);
    }
    final expr = <Object?>[
      'match',
      <Object?>['get', field],
      for (final entry in spec.fillColorMap.entries) ...<Object?>[
        entry.key,
        mapCssHex(resolveMapColorToken(entry.value, palette)),
      ],
      mapCssHex(fallback),
    ];
    return Expression.raw(expr);
  }

  void _openFeatureSheet(String layerId, Map<String, Object?> properties) {
    if (!mounted) return;
    final spec = widget.data.displayedLayers
        .where((layer) => layer.id == layerId)
        .firstOrNull;
    final sheet = spec?.sheet;
    if (spec == null || sheet == null) return;
    final titleField = sheet.titleField;
    final title = titleField != null
        ? cleanDisplayCell('${properties[titleField] ?? ''}')
        : null;
    final linkSpec = sheet.link;
    final linkValue = linkSpec != null
        ? cleanDisplayCell('${properties[linkSpec.field] ?? ''}')
        : null;

    unawaited(
      showModalBottomSheet<void>(
        context: context,
        builder: (sheetContext) {
          final palette = ShiftPalette.of(sheetContext);
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(ShiftSpacing.side),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    title ?? spec.id,
                    style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    ),
                  ),
                  const SizedBox(height: ShiftSpacing.medium),
                  for (final field in sheet.fields)
                    if (cleanDisplayCell('${properties[field] ?? ''}')
                        case final value?)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: <Widget>[
                            Flexible(
                              child: Text(
                                field.replaceAll('_', ' '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: ShiftTypography.detail.toTextStyle(
                                  color: palette.colors.muted,
                                  platform: palette.platform,
                                ),
                              ),
                            ),
                            const SizedBox(width: ShiftSpacing.small),
                            Flexible(
                              flex: 2,
                              child: Text(
                                value,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.end,
                                style: ShiftTypography.label.toTextStyle(
                                  color: palette.colors.ink,
                                  platform: palette.platform,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  if (linkSpec != null &&
                      linkValue != null &&
                      widget.onFeatureLink != null) ...<Widget>[
                    const SizedBox(height: ShiftSpacing.medium),
                    FilledButton(
                      onPressed: () {
                        Navigator.of(sheetContext).pop();
                        widget.onFeatureLink!(linkSpec.type, linkValue);
                      },
                      child: Text('Open ${linkSpec.type}'),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final plan = _buildPlan(palette.brightness);
    final view = widget.data.view;
    final initialCenter = view != null
        ? Geographic(lon: view.longitude, lat: view.latitude)
        : const Geographic(lon: 0, lat: 20);
    final initialZoom = view?.zoom ?? 2.0;

    final mapStyle = switch (plan.basemap) {
      RemoteMapBasemap(:final url) => MapStyle.url(url),
      OfflineMapBasemap(:final styleJson) => MapStyle.json(styleJson),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ClipRRect(
          borderRadius: BorderRadius.circular(ShiftRadii.control),
          child: SizedBox(
            height: widget.height,
            child: widget.headless
                ? _HeadlessMapPreview(plan: plan)
                : MapLibreMap(
                    key: ValueKey<int>(_styleReloadGeneration),
                    options: MapOptions(
                      style: mapStyle,
                      initCamera: CameraUpdate.position(
                        center: initialCenter,
                        zoom: initialZoom,
                      ),
                    ),
                    onMapCreated: (controller) => _controller = controller,
                    onStyleLoaded: _onStyleLoaded,
                    onError: _handleMapError,
                  ),
          ),
        ),
        for (final note in plan.notes) PanelTruncationNotice(message: note),
      ],
    );
  }
}

/// Identity of everything that shapes a map's style layers. Two panels with
/// the same signature differ only in feature data, which can be updated in
/// place; any other difference requires a fresh style.
String mapLayerStyleSignature(MapPanelData data) => <String>[
  for (final spec in data.displayedLayers)
    <Object?>[
      spec.id,
      spec.type,
      spec.fillColorField,
      for (final entry in spec.fillColorMap.entries) ...<Object?>[
        entry.key,
        entry.value.token,
        entry.value.light,
        entry.value.dark,
      ],
      spec.defaultFillColor,
      spec.color,
      spec.radiusMin,
      spec.minZoom,
      spec.size,
      spec.textField,
      spec.width,
      spec.cluster?.radiusPixels,
      spec.cluster?.disableAtZoom,
      spec.cluster?.fillColor,
    ].join(','),
].join('|');

class _HeadlessMapPreview extends StatelessWidget {
  const _HeadlessMapPreview({required this.plan});

  final MapLayerPlan plan;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Semantics(
      label:
          'Map with ${plan.layers.length} layers and ${plan.totalFeatures} features',
      child: ColoredBox(
        color: palette.map.sea,
        child: Padding(
          padding: const EdgeInsets.all(ShiftSpacing.medium),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Text(
                '${plan.layers.length} layers · ${plan.totalFeatures} features',
                style: ShiftTypography.label.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: ShiftSpacing.xsmall),
              Wrap(
                spacing: ShiftSpacing.small,
                runSpacing: ShiftSpacing.xsmall,
                children: <Widget>[
                  for (final layer in plan.layers)
                    Chip(
                      label: Text(
                        '${layer.spec.id} (${layer.features.length})',
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
