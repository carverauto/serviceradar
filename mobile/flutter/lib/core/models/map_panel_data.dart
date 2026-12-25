part of 'panel_data.dart';

class MapViewSpec {
  const MapViewSpec({
    required this.latitude,
    required this.longitude,
    required this.zoom,
  });

  final double latitude;
  final double longitude;
  final double zoom;

  static MapViewSpec? tryFromJson(Map<String, Object?>? json) {
    if (json == null) return null;
    final lat = asDouble(json['latitude']);
    final lon = asDouble(json['longitude']);
    final zoom = asDouble(json['zoom']);
    if (lat == null || lon == null || zoom == null) return null;
    return MapViewSpec(latitude: lat, longitude: lon, zoom: zoom);
  }
}

class MapClusterSpec {
  const MapClusterSpec({
    this.disableAtZoom,
    this.radiusPixels = 50,
    this.fillColor,
    this.aggregateFields = const [],
  });

  final double? disableAtZoom;
  final double radiusPixels;
  final String? fillColor;
  final List<String> aggregateFields;

  static MapClusterSpec? tryFromJson(Map<String, Object?>? json) {
    if (json == null) return null;
    return MapClusterSpec(
      disableAtZoom: asDouble(json['disable_at_zoom']),
      radiusPixels: asDouble(json['radius_pixels']) ?? 50,
      fillColor: asString(json['fill_color']),
      aggregateFields: asStringList(json['aggregate_fields']),
    );
  }
}

class MapColorToken {
  const MapColorToken({this.token, this.light, this.dark});

  final String? token;
  final String? light;
  final String? dark;

  static MapColorToken? fromJson(Object? raw) {
    if (raw is String) return MapColorToken(token: raw);
    final map = asJsonMap(raw);
    if (map == null) return null;
    return MapColorToken(
      light: asString(map['light']),
      dark: asString(map['dark']),
    );
  }
}

class MapSheetLink {
  const MapSheetLink({required this.field, required this.type});

  final String field;
  final String type;

  static MapSheetLink? tryFromJson(Map<String, Object?>? json) {
    if (json == null) return null;
    final field = asString(json['field']);
    final type = asString(json['type']);
    if (field == null || type == null) return null;
    return MapSheetLink(field: field, type: type);
  }
}

class MapSheetSpec {
  const MapSheetSpec({this.titleField, this.fields = const [], this.link});

  final String? titleField;
  final List<String> fields;
  final MapSheetLink? link;

  static MapSheetSpec? tryFromJson(Map<String, Object?>? json) {
    if (json == null) return null;
    return MapSheetSpec(
      titleField: asString(json['title_field']),
      fields: asStringList(json['fields']),
      link: MapSheetLink.tryFromJson(asJsonMap(json['link'])),
    );
  }
}

class MapLayerSpec {
  const MapLayerSpec({
    required this.id,
    required this.type,
    this.position = const [],
    this.sourcePosition = const [],
    this.targetPosition = const [],
    this.fillColorField,
    this.fillColorMap = const {},
    this.defaultFillColor,
    this.color,
    this.radiusField,
    this.radiusMin,
    this.radiusMax,
    this.radiusScale,
    this.radiusSqrt = false,
    this.minZoom,
    this.size,
    this.textField,
    this.width,
    this.cluster,
    this.sheet,
  });

  final String id;
  final String type;
  final List<String> position;
  final List<String> sourcePosition;
  final List<String> targetPosition;
  final String? fillColorField;
  final Map<String, MapColorToken> fillColorMap;
  final String? defaultFillColor;
  final String? color;
  final String? radiusField;
  final double? radiusMin;
  final double? radiusMax;
  final double? radiusScale;
  final bool radiusSqrt;
  final double? minZoom;
  final double? size;
  final String? textField;
  final double? width;
  final MapClusterSpec? cluster;
  final MapSheetSpec? sheet;

  factory MapLayerSpec.fromJson(Map<String, Object?> json) {
    final rawColorMap = asJsonMap(json['fill_color_map']);
    final colorMap = <String, MapColorToken>{};
    if (rawColorMap != null) {
      for (final entry in rawColorMap.entries) {
        final token = MapColorToken.fromJson(entry.value);
        if (token != null) colorMap[entry.key] = token;
      }
    }
    return MapLayerSpec(
      id: asStringOrEmpty(json['id']),
      type: asStringOrEmpty(json['type']),
      position: asStringList(json['position']),
      sourcePosition: asStringList(json['source_position']),
      targetPosition: asStringList(json['target_position']),
      fillColorField: asString(json['fill_color_field']),
      fillColorMap: Map.unmodifiable(colorMap),
      defaultFillColor: asString(json['default_fill_color']),
      color: asString(json['color']),
      radiusField: asString(json['radius_field']),
      radiusMin: asDouble(json['radius_min']),
      radiusMax: asDouble(json['radius_max']),
      radiusScale: asDouble(json['radius_scale']),
      radiusSqrt: asBool(json['radius_sqrt']) ?? false,
      minZoom: asDouble(json['min_zoom']),
      size: asDouble(json['size']),
      textField: asString(json['text_field']),
      width: asDouble(json['width']),
      cluster: MapClusterSpec.tryFromJson(asJsonMap(json['cluster'])),
      sheet: MapSheetSpec.tryFromJson(asJsonMap(json['sheet'])),
    );
  }
}

/// Maximum number of layers rendered and requested for a map panel.
const int maxMapLayers = 6;

final class MapPanelData extends PanelData {
  const MapPanelData({required this.layers, this.fit = false, this.view})
    : super('map');

  final bool fit;
  final MapViewSpec? view;
  final List<MapLayerSpec> layers;

  bool get exceedsLayerLimit => layers.length > maxMapLayers;
  List<MapLayerSpec> get displayedLayers => layers.length <= maxMapLayers
      ? layers
      : List.unmodifiable(layers.take(maxMapLayers));

  factory MapPanelData.fromJson(Map<String, Object?> json) {
    return MapPanelData(
      fit: asBool(json['fit']) ?? false,
      view: MapViewSpec.tryFromJson(asJsonMap(json['view'])),
      layers: List.unmodifiable([
        for (final item in asJsonList(json['layers']))
          if (asJsonMap(item) case final map?) MapLayerSpec.fromJson(map),
      ]),
    );
  }
}
