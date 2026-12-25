import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../core/arrow/arrow_decoder.dart';
import '../../core/models/panel_data.dart';
import '../../theme/shift_theme.dart';

/// User-visible notice when a map panel specifies more than [maxMapLayers].
const String mapLayerCapNotice =
    'Not all layers are shown, because a map can have at most 6.';

/// Notice displayed when all decoded map layers contain zero renderable features.
const String mapEmptyNotice = 'There is nothing to show on this map.';

/// Resolves a [MapColorToken] or named Shift color key to a concrete [Color].
Color resolveMapTokenColor(
  String? tokenOrHex,
  ShiftPalette palette, {
  Color? fallback,
}) {
  final defaultColor = fallback ?? palette.colors.brandFill;
  if (tokenOrHex == null || tokenOrHex.isEmpty) return defaultColor;
  final lower = tokenOrHex.toLowerCase().trim();
  return switch (lower) {
    'brand' => palette.colors.brandFill,
    'ink' => palette.colors.ink,
    'muted' => palette.colors.muted,
    'ok' || 'up' || 'healthy' => palette.status.ok.fill,
    'warning' || 'warn' || 'degraded' => palette.status.warning.fill,
    'critical' || 'error' || 'down' => palette.status.critical.fill,
    'unknown' => palette.status.unknown.fill,
    _ => _parseHexColor(tokenOrHex) ?? defaultColor,
  };
}

/// Resolves a light/dark [MapColorToken] for the active [ShiftPalette].
Color resolveMapColorToken(MapColorToken token, ShiftPalette palette) {
  final isDark = palette.brightness == Brightness.dark;
  final raw = token.token ?? (isDark ? token.dark : token.light);
  return resolveMapTokenColor(raw, palette);
}

Color? _parseHexColor(String raw) {
  final trimmed = raw.trim();
  if (!trimmed.startsWith('#')) return null;
  final hex = trimmed.substring(1);
  if (hex.length == 6) {
    final value = int.tryParse('FF$hex', radix: 16);
    return value == null ? null : Color(value);
  }
  if (hex.length == 8) {
    final value = int.tryParse(hex, radix: 16);
    return value == null ? null : Color(value);
  }
  return null;
}

String mapCssHex(Color color) {
  final r = (color.r * 255).round().clamp(0, 255);
  final g = (color.g * 255).round().clamp(0, 255);
  final b = (color.b * 255).round().clamp(0, 255);
  return '#'
      '${r.toRadixString(16).padLeft(2, '0')}'
      '${g.toRadixString(16).padLeft(2, '0')}'
      '${b.toRadixString(16).padLeft(2, '0')}';
}

/// Decoded layer payload paired with its spec and GeoJSON FeatureCollection.
class PlannedMapLayer {
  const PlannedMapLayer({
    required this.spec,
    required this.features,
    required this.truncated,
    required this.unplacedCount,
  });

  final MapLayerSpec spec;
  final List<Map<String, Object?>> features;
  final bool truncated;
  final int unplacedCount;

  bool get isEmpty => features.isEmpty;

  Map<String, Object?> toFeatureCollection() => <String, Object?>{
    'type': 'FeatureCollection',
    'features': features,
  };

  String toFeatureCollectionJson() => jsonEncode(toFeatureCollection());
}

/// Resolved basemap source: either an admin-provided URL or offline style JSON.
sealed class MapBasemapSelection {
  const MapBasemapSelection();
}

final class RemoteMapBasemap extends MapBasemapSelection {
  const RemoteMapBasemap(this.url);
  final String url;
}

final class OfflineMapBasemap extends MapBasemapSelection {
  const OfflineMapBasemap(this.styleJson);
  final String styleJson;
}

/// Raw Arrow IPC layer payload supplied to [MapLayerPlan.build].
class RawMapLayerPayload {
  const RawMapLayerPayload({
    required this.layerId,
    required this.bytes,
    this.truncated = false,
    this.unplacedHeader = 0,
  });

  final String layerId;
  final Uint8List bytes;
  final bool truncated;
  final int unplacedHeader;
}

/// Pure-Dart plan capturing layer capping, Arrow-to-GeoJSON conversion,
/// metadata notices, and basemap style selection.
class MapLayerPlan {
  const MapLayerPlan({
    required this.layers,
    required this.exceedsLayerLimit,
    required this.notes,
    required this.basemap,
    required this.totalFeatures,
    required this.totalUnplaced,
    required this.anyTruncated,
  });

  final List<PlannedMapLayer> layers;
  final bool exceedsLayerLimit;
  final List<String> notes;
  final MapBasemapSelection basemap;
  final int totalFeatures;
  final int totalUnplaced;
  final bool anyTruncated;

  /// Builds a [MapLayerPlan] from a [MapPanelData] spec and optional raw Arrow
  /// payloads keyed by layer id.
  static MapLayerPlan build({
    required MapPanelData data,
    required Map<String, RawMapLayerPayload> payloads,
    required Brightness brightness,
    Map<String, Object?>? adminBasemap,
  }) {
    final displayed = data.displayedLayers;
    final planned = <PlannedMapLayer>[];
    var totalFeatures = 0;
    var totalUnplaced = 0;
    var anyTruncated = false;
    var unreadableLayers = 0;
    var missingLayers = 0;

    for (final spec in displayed) {
      final raw = payloads[spec.id];
      if (raw == null) {
        if (payloads.isNotEmpty) missingLayers++;
        planned.add(
          PlannedMapLayer(
            spec: spec,
            features: const [],
            truncated: false,
            unplacedCount: 0,
          ),
        );
        continue;
      }

      final ArrowTable table;
      try {
        table = ArrowDecoder.decode(raw.bytes);
      } on ArrowDecodeException {
        unreadableLayers++;
        planned.add(
          PlannedMapLayer(
            spec: spec,
            features: const [],
            truncated: false,
            unplacedCount: 0,
          ),
        );
        continue;
      }
      final converted = spec.type == 'arc'
          ? _toArcGeoJsonFeatures(table, spec)
          : table.toGeoJsonFeatures(spec);
      final unplaced = math.max(converted.unplacedCount, raw.unplacedHeader);
      totalFeatures += converted.features.length;
      totalUnplaced += unplaced;
      if (raw.truncated) anyTruncated = true;

      planned.add(
        PlannedMapLayer(
          spec: spec,
          features: List.unmodifiable(converted.features),
          truncated: raw.truncated,
          unplacedCount: unplaced,
        ),
      );
    }

    final notes = <String>[];
    if (data.exceedsLayerLimit) {
      notes.add(mapLayerCapNotice);
    }
    if (unreadableLayers > 0) {
      notes.add(
        unreadableLayers == 1
            ? '1 map layer could not be read and is not shown.'
            : '$unreadableLayers map layers could not be read and are not shown.',
      );
    }
    if (missingLayers > 0) {
      notes.add(
        missingLayers == 1
            ? '1 map layer could not be loaded and is not shown.'
            : '$missingLayers map layers could not be loaded and are not shown.',
      );
    }
    if (anyTruncated) {
      notes.add(
        'Some map features were truncated to stay within mobile limits.',
      );
    }
    if (totalUnplaced > 0) {
      notes.add(
        '$totalUnplaced ${totalUnplaced == 1 ? "item has" : "items have"} '
        'no valid coordinates and cannot be shown on the map.',
      );
    }
    if (totalFeatures == 0 && payloads.isNotEmpty) {
      notes.add(mapEmptyNotice);
    }

    final basemap = resolveBasemap(
      adminBasemap: adminBasemap,
      brightness: brightness,
    );

    return MapLayerPlan(
      layers: List.unmodifiable(planned),
      exceedsLayerLimit: data.exceedsLayerLimit,
      notes: List.unmodifiable(notes),
      basemap: basemap,
      totalFeatures: totalFeatures,
      totalUnplaced: totalUnplaced,
      anyTruncated: anyTruncated,
    );
  }

  /// Selects an admin-configured basemap URL (never keyless CARTO) or falls
  /// back to the bundled offline Natural Earth GeoJSON style JSON.
  static MapBasemapSelection resolveBasemap({
    required Map<String, Object?>? adminBasemap,
    required Brightness brightness,
  }) {
    final isDark = brightness == Brightness.dark;
    if (adminBasemap != null) {
      final candidate = isDark
          ? (adminBasemap['dark_url'] ?? adminBasemap['dark'])
          : (adminBasemap['light_url'] ?? adminBasemap['light']);
      final url = candidate is String ? candidate.trim() : null;
      if (url != null &&
          url.isNotEmpty &&
          !url.toLowerCase().contains('cartocdn.com') &&
          !url.toLowerCase().contains('basemaps.carto')) {
        final uri = Uri.tryParse(url);
        if (uri != null && uri.scheme == 'https' && uri.host.isNotEmpty) {
          return RemoteMapBasemap(url);
        }
      }
    }
    return OfflineMapBasemap(buildOfflineStyleJson(brightness));
  }

  /// Builds an offline MapLibre v8 style JSON using simplified Natural Earth
  /// landmass polygons styled with [ShiftMapColors]. Zero external tile URLs.
  static String buildOfflineStyleJson(Brightness brightness) {
    final colors = ShiftMapColors.forBrightness(brightness);
    final style = <String, Object?>{
      'version': 8,
      'name': 'ServiceRadar Offline Shift',
      'sources': <String, Object?>{
        'offline-land': <String, Object?>{
          'type': 'geojson',
          'data': _simplifiedWorldLandGeoJson,
        },
      },
      'layers': <Map<String, Object?>>[
        <String, Object?>{
          'id': 'background',
          'type': 'background',
          'paint': <String, Object?>{'background-color': mapCssHex(colors.sea)},
        },
        <String, Object?>{
          'id': 'land-fill',
          'type': 'fill',
          'source': 'offline-land',
          'paint': <String, Object?>{
            'fill-color': mapCssHex(colors.land),
            'fill-outline-color': mapCssHex(colors.border),
          },
        },
      ],
    };
    return jsonEncode(style);
  }
}

/// Converts `arc` layer rows into smooth curved GeoJSON `LineString` features.
({List<Map<String, Object?>> features, int unplacedCount})
_toArcGeoJsonFeatures(ArrowTable table, MapLayerSpec spec) {
  final features = <Map<String, Object?>>[];
  var unplaced = 0;
  final sPos = spec.sourcePosition;
  final tPos = spec.targetPosition;
  if (sPos.length < 2 || tPos.length < 2) {
    return (features: const [], unplacedCount: table.numRows);
  }

  for (var r = 0; r < table.numRows; r++) {
    final sLon = _coord(table.valueAt(r, sPos[0]));
    final sLat = _coord(table.valueAt(r, sPos[1]));
    final tLon = _coord(table.valueAt(r, tPos[0]));
    final tLat = _coord(table.valueAt(r, tPos[1]));
    if (!_validCoord(sLon, sLat) || !_validCoord(tLon, tLat)) {
      unplaced++;
      continue;
    }

    final coordinates = _arcCurvePoints(sLon!, sLat!, tLon!, tLat!);
    final properties = <String, Object?>{};
    for (final col in table.columns) {
      final value = col.values[r];
      if (value != null) properties[col.name] = value;
    }
    features.add(<String, Object?>{
      'type': 'Feature',
      'geometry': <String, Object?>{
        'type': 'LineString',
        'coordinates': coordinates,
      },
      'properties': properties,
    });
  }
  return (features: features, unplacedCount: unplaced);
}

List<List<double>> _arcCurvePoints(
  double sLon,
  double sLat,
  double tLon,
  double tLat, {
  int segments = 16,
}) {
  final dx = tLon - sLon;
  final dy = tLat - sLat;
  final distance = math.sqrt(dx * dx + dy * dy);
  final bend = math.min(12.0, distance * 0.18);
  final midLon = (sLon + tLon) / 2;
  final midLat = ((sLat + tLat) / 2 + bend).clamp(-89.0, 89.0);

  return <List<double>>[
    for (var i = 0; i <= segments; i++)
      _quadBezier(sLon, sLat, midLon, midLat, tLon, tLat, i / segments),
  ];
}

List<double> _quadBezier(
  double x0,
  double y0,
  double cx,
  double cy,
  double x1,
  double y1,
  double t,
) {
  final inv = 1 - t;
  final x = inv * inv * x0 + 2 * inv * t * cx + t * t * x1;
  final y = inv * inv * y0 + 2 * inv * t * cy + t * t * y1;
  return <double>[x, y.clamp(-90.0, 90.0)];
}

double? _coord(Object? raw) {
  if (raw is double && raw.isFinite) return raw;
  if (raw is int) return raw.toDouble();
  return null;
}

bool _validCoord(double? lon, double? lat) =>
    lon != null &&
    lat != null &&
    lon >= -180 &&
    lon <= 180 &&
    lat >= -90 &&
    lat <= 90;

/// Bounded exponential backoff policy solving MapLibre's single-attempt tile
/// and style failure bug.
class MapTileRetryPolicy {
  MapTileRetryPolicy({
    this.maxRetries = 4,
    this.baseDelay = const Duration(milliseconds: 500),
    this.maxDelay = const Duration(seconds: 8),
  });

  final int maxRetries;
  final Duration baseDelay;
  final Duration maxDelay;

  int _attempts = 0;
  bool _fellBackToOffline = false;

  int get attempts => _attempts;
  bool get fellBackToOffline => _fellBackToOffline;
  bool get hasRetriesRemaining => _attempts < maxRetries;

  /// Records a failure and returns the next backoff delay, or `null` when
  /// retries are exhausted (at which point the widget switches to offline style).
  Duration? nextRetryDelay() {
    if (_attempts >= maxRetries) {
      _fellBackToOffline = true;
      return null;
    }
    final factor = 1 << _attempts;
    _attempts++;
    final rawMs = baseDelay.inMilliseconds * factor;
    final clampedMs = math.min(rawMs, maxDelay.inMilliseconds);
    return Duration(milliseconds: clampedMs);
  }
}

/// Simplified offline Natural Earth-compatible world landmass polygons so the
/// map remains legible with zero external network calls or keyless CARTO URLs.
const Map<String, Object?> _simplifiedWorldLandGeoJson = <String, Object?>{
  'type': 'FeatureCollection',
  'features': <Map<String, Object?>>[
    <String, Object?>{
      'type': 'Feature',
      'properties': <String, Object?>{'name': 'North America'},
      'geometry': <String, Object?>{
        'type': 'Polygon',
        'coordinates': <List<List<double>>>[
          <List<double>>[
            <double>[-168, 66],
            <double>[-140, 70],
            <double>[-100, 70],
            <double>[-78, 62],
            <double>[-55, 52],
            <double>[-66, 44],
            <double>[-75, 35],
            <double>[-81, 25],
            <double>[-97, 22],
            <double>[-83, 9],
            <double>[-79, 8],
            <double>[-92, 15],
            <double>[-105, 20],
            <double>[-117, 32],
            <double>[-125, 49],
            <double>[-140, 60],
            <double>[-168, 66],
          ],
        ],
      },
    },
    <String, Object?>{
      'type': 'Feature',
      'properties': <String, Object?>{'name': 'South America'},
      'geometry': <String, Object?>{
        'type': 'Polygon',
        'coordinates': <List<List<double>>>[
          <List<double>>[
            <double>[-79, 10],
            <double>[-62, 10],
            <double>[-35, -6],
            <double>[-42, -23],
            <double>[-53, -34],
            <double>[-67, -55],
            <double>[-75, -50],
            <double>[-71, -18],
            <double>[-81, -5],
            <double>[-79, 10],
          ],
        ],
      },
    },
    <String, Object?>{
      'type': 'Feature',
      'properties': <String, Object?>{'name': 'Europe'},
      'geometry': <String, Object?>{
        'type': 'Polygon',
        'coordinates': <List<List<double>>>[
          <List<double>>[
            <double>[-10, 36],
            <double>[3, 37],
            <double>[15, 38],
            <double>[28, 41],
            <double>[40, 48],
            <double>[60, 68],
            <double>[30, 71],
            <double>[10, 64],
            <double>[-5, 58],
            <double>[-10, 51],
            <double>[-10, 36],
          ],
        ],
      },
    },
    <String, Object?>{
      'type': 'Feature',
      'properties': <String, Object?>{'name': 'Africa'},
      'geometry': <String, Object?>{
        'type': 'Polygon',
        'coordinates': <List<List<double>>>[
          <List<double>>[
            <double>[-17, 15],
            <double>[-6, 36],
            <double>[10, 37],
            <double>[33, 31],
            <double>[43, 12],
            <double>[51, 11],
            <double>[40, -10],
            <double>[33, -26],
            <double>[18, -35],
            <double>[12, -17],
            <double>[9, 4],
            <double>[-8, 5],
            <double>[-17, 15],
          ],
        ],
      },
    },
    <String, Object?>{
      'type': 'Feature',
      'properties': <String, Object?>{'name': 'Asia'},
      'geometry': <String, Object?>{
        'type': 'Polygon',
        'coordinates': <List<List<double>>>[
          <List<double>>[
            <double>[28, 41],
            <double>[40, 48],
            <double>[60, 68],
            <double>[120, 72],
            <double>[170, 66],
            <double>[142, 54],
            <double>[135, 35],
            <double>[121, 24],
            <double>[108, 12],
            <double>[98, 2],
            <double>[78, 8],
            <double>[66, 25],
            <double>[52, 26],
            <double>[40, 36],
            <double>[28, 41],
          ],
        ],
      },
    },
    <String, Object?>{
      'type': 'Feature',
      'properties': <String, Object?>{'name': 'Australia'},
      'geometry': <String, Object?>{
        'type': 'Polygon',
        'coordinates': <List<List<double>>>[
          <List<double>>[
            <double>[114, -22],
            <double>[130, -12],
            <double>[143, -11],
            <double>[153, -27],
            <double>[147, -38],
            <double>[131, -32],
            <double>[115, -34],
            <double>[114, -22],
          ],
        ],
      },
    },
  ],
};
