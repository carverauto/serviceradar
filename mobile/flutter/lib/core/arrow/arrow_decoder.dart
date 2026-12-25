import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as arrow;
import 'package:dartarrow/ipc.dart' as ipc;

import '../models/panel_data.dart';

/// Column types allowed by the ServiceRadar mobile Arrow IPC contract.
enum ArrowColumnType { boolean, int64, float64, utf8 }

/// Thrown when an Arrow IPC payload violates format or contract limits.
class ArrowDecodeException implements Exception {
  const ArrowDecodeException(this.message);
  final String message;

  @override
  String toString() => 'ArrowDecodeException: $message';
}

class ArrowColumn {
  const ArrowColumn({
    required this.name,
    required this.type,
    required this.values,
  });

  final String name;
  final ArrowColumnType type;

  /// Typed column values (`bool?`, `int?`, `double?`, or `String?`).
  final List<Object?> values;

  int get length => values.length;
}

/// Decoded columnar Arrow table ready for display and MapLibre GeoJSON export.
class ArrowTable {
  ArrowTable({required List<ArrowColumn> columns, required this.numRows})
    : columns = List.unmodifiable(columns),
      _columnIndex = Map.unmodifiable({
        for (var i = 0; i < columns.length; i++) columns[i].name: i,
      });

  final List<ArrowColumn> columns;
  final int numRows;
  final Map<String, int> _columnIndex;

  int get numColumns => columns.length;
  bool get isEmpty => numRows == 0;

  ArrowColumn? columnByName(String name) {
    final idx = _columnIndex[name];
    return idx == null ? null : columns[idx];
  }

  Object? valueAt(int row, String columnName) {
    final idx = _columnIndex[columnName];
    if (idx == null) return null;
    final col = columns[idx].values;
    return row >= 0 && row < col.length ? col[row] : null;
  }

  List<Object?> rowAt(int row) => [
    for (final column in columns) column.values[row],
  ];

  List<List<Object?>> toRows() => [for (var r = 0; r < numRows; r++) rowAt(r)];

  /// Builds GeoJSON Feature objects suitable for a MapLibre GeoJSON source.
  ///
  /// For `line` layers, uses `sourcePosition` and `targetPosition` to emit
  /// `LineString` features; otherwise uses `position` to emit `Point` features.
  /// Rows missing valid finite coordinates are omitted and counted in
  /// [unplacedCount].
  ({List<Map<String, Object?>> features, int unplacedCount}) toGeoJsonFeatures(
    MapLayerSpec spec,
  ) {
    final isLine = spec.type == 'line';
    final features = <Map<String, Object?>>[];
    var unplaced = 0;

    for (var r = 0; r < numRows; r++) {
      final Map<String, Object?>? geometry;
      if (isLine) {
        geometry = _lineGeometry(r, spec.sourcePosition, spec.targetPosition);
      } else {
        geometry = _pointGeometry(r, spec.position);
      }
      if (geometry == null) {
        unplaced++;
        continue;
      }
      final properties = <String, Object?>{};
      for (final col in columns) {
        final v = col.values[r];
        if (v != null) {
          properties[col.name] = v;
        }
      }
      features.add({
        'type': 'Feature',
        'geometry': geometry,
        'properties': properties,
      });
    }
    return (features: features, unplacedCount: unplaced);
  }

  Map<String, Object?>? _pointGeometry(int row, List<String> position) {
    if (position.length < 2) return null;
    final lon = _asCoord(valueAt(row, position[0]));
    final lat = _asCoord(valueAt(row, position[1]));
    if (lon == null || lat == null) return null;
    if (lon < -180 || lon > 180 || lat < -90 || lat > 90) return null;
    return {
      'type': 'Point',
      'coordinates': [lon, lat],
    };
  }

  Map<String, Object?>? _lineGeometry(
    int row,
    List<String> sourcePos,
    List<String> targetPos,
  ) {
    if (sourcePos.length < 2 || targetPos.length < 2) return null;
    final sLon = _asCoord(valueAt(row, sourcePos[0]));
    final sLat = _asCoord(valueAt(row, sourcePos[1]));
    final tLon = _asCoord(valueAt(row, targetPos[0]));
    final tLat = _asCoord(valueAt(row, targetPos[1]));
    if (sLon == null || sLat == null || tLon == null || tLat == null) {
      return null;
    }
    if (sLon < -180 ||
        sLon > 180 ||
        sLat < -90 ||
        sLat > 90 ||
        tLon < -180 ||
        tLon > 180 ||
        tLat < -90 ||
        tLat > 90) {
      return null;
    }
    return {
      'type': 'LineString',
      'coordinates': [
        [sLon, sLat],
        [tLon, tLat],
      ],
    };
  }

  static double? _asCoord(Object? value) {
    if (value is double && value.isFinite) return value;
    if (value is int) return value.toDouble();
    return null;
  }
}

/// Thin decoder over `package:dartarrow/ipc.dart` enforcing the mobile Arrow
/// IPC contract limits.
final class ArrowDecoder {
  const ArrowDecoder._();

  static const int maxColumns = 64;
  static const int maxRows = 20000;
  static const int maxBytes = 32 * 1024 * 1024;
  static const int maxBatches = 1;

  static const ipc.IpcLimits _contractLimits = ipc.IpcLimits(
    maxDepth: 1,
    maxFields: maxColumns,
    maxRows: maxRows,
    maxValues: maxColumns * maxRows,
    maxMessageBytes: maxBytes,
    maxDictionaries: 0,
    maxBatches: maxBatches,
    // Reject compressed record batches; contract specifies uncompressed IPC.
    maxDecompressedBytes: 0,
  );

  /// Decodes an uncompressed single-batch Arrow IPC file into an [ArrowTable].
  ///
  /// Every malformed-payload failure surfaces as [ArrowDecodeException].
  static ArrowTable decode(Uint8List bytes) {
    try {
      return _decode(bytes);
    } on ArrowDecodeException {
      rethrow;
    } on FormatException catch (e) {
      throw ArrowDecodeException(e.message);
    } on UnsupportedError catch (e) {
      throw ArrowDecodeException(e.message ?? 'Unsupported Arrow feature');
    } on RangeError catch (e) {
      throw ArrowDecodeException('Malformed Arrow payload: ${e.message}');
    } on StateError catch (e) {
      throw ArrowDecodeException('Malformed Arrow payload: ${e.message}');
    } on ArgumentError catch (e) {
      throw ArrowDecodeException('Malformed Arrow payload: ${e.message}');
    } on TypeError {
      throw const ArrowDecodeException('Malformed Arrow payload');
    }
  }

  static ArrowTable _decode(Uint8List bytes) {
    if (bytes.length > maxBytes) {
      throw ArrowDecodeException(
        'Arrow payload exceeds $maxBytes bytes (${bytes.length})',
      );
    }
    if (bytes.isEmpty) {
      throw const ArrowDecodeException('Arrow payload is empty');
    }

    final reader = ipc.openFile(bytes, limits: _contractLimits);

    final schema = reader.schema;
    if (schema.length > maxColumns) {
      throw ArrowDecodeException(
        'Arrow schema has ${schema.length} columns (limit $maxColumns)',
      );
    }
    if (reader.numRecordBatches > maxBatches) {
      throw ArrowDecodeException(
        'Arrow file has ${reader.numRecordBatches} batches (limit $maxBatches)',
      );
    }

    final columnTypes = <ArrowColumnType>[
      for (final field in schema.fields) _validateType(field.name, field.type),
    ];

    if (reader.numRecordBatches == 0) {
      return ArrowTable(
        columns: [
          for (var i = 0; i < schema.length; i++)
            ArrowColumn(
              name: schema.fields[i].name,
              type: columnTypes[i],
              values: const [],
            ),
        ],
        numRows: 0,
      );
    }

    final batch = reader.getBatch(0);

    if (batch.numRows > maxRows) {
      throw ArrowDecodeException(
        'Arrow batch has ${batch.numRows} rows (limit $maxRows)',
      );
    }

    final columns = <ArrowColumn>[];
    for (var i = 0; i < schema.length; i++) {
      final colType = columnTypes[i];
      final rawValues = batch.columns[i].toDartList();
      if (rawValues.length != batch.numRows) {
        throw ArrowDecodeException(
          'Arrow column "${schema.fields[i].name}" has ${rawValues.length} '
          'values, expected ${batch.numRows}',
        );
      }
      columns.add(
        ArrowColumn(
          name: schema.fields[i].name,
          type: colType,
          values: List.unmodifiable([
            for (final value in rawValues) _normalizeValue(value, colType),
          ]),
        ),
      );
    }
    return ArrowTable(columns: columns, numRows: batch.numRows);
  }

  static ArrowColumnType _validateType(String name, arrow.DataType type) {
    if (type is arrow.BooleanType) return ArrowColumnType.boolean;
    if (type is arrow.IntegerType && type.bitWidth == 64 && type.signed) {
      return ArrowColumnType.int64;
    }
    if (type is arrow.FloatingType && type.bitWidth == 64) {
      return ArrowColumnType.float64;
    }
    if (type is arrow.Utf8Type &&
        type.offsetWidth == arrow.OffsetWidth.normal) {
      return ArrowColumnType.utf8;
    }
    throw ArrowDecodeException('Unsupported column type for "$name": $type');
  }

  static Object? _normalizeValue(Object? value, ArrowColumnType type) {
    if (value == null) return null;
    return switch (type) {
      ArrowColumnType.boolean => value as bool,
      ArrowColumnType.int64 =>
        value is BigInt && value.isValidInt ? value.toInt() : value,
      ArrowColumnType.float64 => _finiteOrNull((value as num).toDouble()),
      ArrowColumnType.utf8 => value as String,
    };
  }

  static double? _finiteOrNull(double value) => value.isFinite ? value : null;
}
