import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartarrow/arrow.dart' as arrow;
import 'package:dartarrow/ipc.dart' as ipc;
import 'package:flutter_test/flutter_test.dart';
import 'package:serviceradar_mobile/core/arrow/arrow_decoder.dart';
import 'package:serviceradar_mobile/core/models/panel_data.dart';

void main() {
  final contractsDir = Directory('../../contracts/mobile');
  final arrowDir = Directory('../../contracts/mobile/arrow');

  final fixtureNames = [
    'decimal_text',
    'sites_200',
    'types_with_nulls',
    'unicode_text',
    'zero_rows',
  ];

  group('ArrowDecoder staging fixtures', () {
    for (final name in fixtureNames) {
      test('$name.arrow matches $name.json', () {
        final arrowBytes = File('${arrowDir.path}/$name.arrow')
            .readAsBytesSync();
        final expected = jsonDecode(
          File('${arrowDir.path}/$name.json').readAsStringSync(),
        ) as Map<String, Object?>;

        final table = ArrowDecoder.decode(arrowBytes);
        final expectedCols = (expected['columns'] as List<Object?>)
            .cast<Map<String, Object?>>();
        final expectedRows = expected['rows'] as List<Object?>;

        expect(table.numColumns, expectedCols.length);
        expect(table.numRows, expectedRows.length);

        for (var i = 0; i < expectedCols.length; i++) {
          expect(table.columns[i].name, expectedCols[i]['name']);
          final expectedType = switch (expectedCols[i]['type']) {
            'Boolean' => ArrowColumnType.boolean,
            'Int64' => ArrowColumnType.int64,
            'Float64' => ArrowColumnType.float64,
            'Utf8' => ArrowColumnType.utf8,
            final other => fail('Unexpected fixture type $other'),
          };
          expect(table.columns[i].type, expectedType);
        }

        for (var r = 0; r < expectedRows.length; r++) {
          final expRow = expectedRows[r] as List<Object?>;
          final actualRow = table.rowAt(r);
          for (var c = 0; c < expRow.length; c++) {
            final expVal = expRow[c];
            final actVal = actualRow[c];
            if (expVal is num && actVal is double) {
              expect(actVal, expVal.toDouble());
              if (expVal == 0 && actVal == 0) {
                expect(actVal.isNegative, expVal.toDouble().isNegative);
              }
            } else {
              expect(actVal, expVal, reason: 'row $r col $c');
            }
          }
        }
      });
    }

    test('layer_sites.arrow decodes cleanly and builds GeoJSON features', () {
      final arrowBytes = File('${contractsDir.path}/layer_sites.arrow')
          .readAsBytesSync();
      final panelJson = jsonDecode(
        File('${contractsDir.path}/panel_map.json').readAsStringSync(),
      ) as Map<String, Object?>;
      final panel = PanelEnvelope.fromJson(panelJson);
      final mapData = panel.data! as MapPanelData;

      final table = ArrowDecoder.decode(arrowBytes);
      expect(table.numRows, greaterThan(0));
      expect(table.columnByName('longitude'), isNotNull);
      expect(table.columnByName('latitude'), isNotNull);

      final result = table.toGeoJsonFeatures(mapData.layers.first);
      expect(result.features.length + result.unplacedCount, table.numRows);
      expect(result.features, isNotEmpty);
      expect(result.features.first['type'], 'Feature');
      expect(
        (result.features.first['geometry'] as Map<String, Object?>)['type'],
        'Point',
      );
    });
  });

  group('ArrowDecoder limit enforcement', () {
    test('rejects empty bytes', () {
      expect(
        () => ArrowDecoder.decode(Uint8List(0)),
        throwsA(isA<ArrowDecodeException>()),
      );
    });

    test('rejects truncated IPC file', () {
      final valid = File('${arrowDir.path}/decimal_text.arrow')
          .readAsBytesSync();
      final truncated = Uint8List.sublistView(valid, 0, valid.length ~/ 2);
      expect(
        () => ArrowDecoder.decode(truncated),
        throwsA(isA<ArrowDecodeException>()),
      );
    });

    test('rejects oversized payload (>32 MiB)', () {
      final oversized = Uint8List(ArrowDecoder.maxBytes + 1);
      expect(
        () => ArrowDecoder.decode(oversized),
        throwsA(isA<ArrowDecodeException>()),
      );
    });

    test('rejects unsupported column type (Int32)', () {
      final batch = arrow.RecordBatch.fromArrays(
        [
          arrow.array([1, 2, 3], type: arrow.int32()),
        ],
        names: ['x'],
      );
      final writer = ipc.newFile(batch.schema)..writeBatch(batch);
      final bytes = writer.close();
      expect(
        () => ArrowDecoder.decode(bytes),
        throwsA(isA<ArrowDecodeException>()),
      );
    });

    test('rejects multiple record batches', () {
      final batch1 = arrow.RecordBatch.fromArrays(
        [
          arrow.array([1], type: arrow.int64()),
        ],
        names: ['x'],
      );
      final batch2 = arrow.RecordBatch.fromArrays(
        [
          arrow.array([2], type: arrow.int64()),
        ],
        names: ['x'],
      );
      final writer = ipc.newFile(batch1.schema)
        ..writeBatch(batch1)
        ..writeBatch(batch2);
      final bytes = writer.close();
      expect(
        () => ArrowDecoder.decode(bytes),
        throwsA(isA<ArrowDecodeException>()),
      );
    });

    test('rejects schemas with more than 64 columns', () {
      final batch = arrow.RecordBatch.fromArrays(
        [
          for (var i = 0; i < 65; i++) arrow.array([1], type: arrow.int64()),
        ],
        names: [for (var i = 0; i < 65; i++) 'c$i'],
      );
      final writer = ipc.newFile(batch.schema)..writeBatch(batch);
      final bytes = writer.close();
      expect(
        () => ArrowDecoder.decode(bytes),
        throwsA(isA<ArrowDecodeException>()),
      );
    });

    test('every corrupted payload surfaces only as ArrowDecodeException', () {
      final valid = File('${arrowDir.path}/decimal_text.arrow')
          .readAsBytesSync();
      for (var offset = 8; offset < valid.length - 8; offset += 5) {
        final corrupted = Uint8List.fromList(valid)
          ..fillRange(offset, offset + 4, 0xFF);
        try {
          ArrowDecoder.decode(corrupted);
        } on ArrowDecodeException {
          // Rejected through the contract exception, as required.
        }
      }
    });

    test('non-finite float64 values decode to null and stay JSON-safe', () {
      final batch = arrow.RecordBatch.fromArrays(
        [
          arrow.array([
            1.5,
            double.nan,
            double.infinity,
            double.negativeInfinity,
          ], type: arrow.float64()),
        ],
        names: ['v'],
      );
      final writer = ipc.newFile(batch.schema)..writeBatch(batch);
      final table = ArrowDecoder.decode(writer.close());
      expect(table.columnByName('v')!.values, [1.5, null, null, null]);
      expect(() => jsonEncode(table.toRows()), returnsNormally);
    });

    test('never returns columns whose length disagrees with numRows', () {
      final batch = arrow.RecordBatch.fromArrays(
        [
          arrow.array([5, 9], type: arrow.int64()),
          arrow.array([7, 11], type: arrow.int64()),
        ],
        names: ['a', 'b'],
      );
      final writer = ipc.newFile(batch.schema)..writeBatch(batch);
      final valid = writer.close();
      final rowCount = Uint8List(8)
        ..buffer.asByteData().setInt64(0, 2, Endian.little);
      var patched = 0;
      for (var offset = 0; offset <= valid.length - 8; offset++) {
        var matches = true;
        for (var i = 0; i < 8; i++) {
          if (valid[offset + i] != rowCount[i]) {
            matches = false;
            break;
          }
        }
        if (!matches) continue;
        patched++;
        final corrupted = Uint8List.fromList(valid);
        corrupted.buffer.asByteData().setInt64(offset, 1, Endian.little);
        try {
          final table = ArrowDecoder.decode(corrupted);
          for (final column in table.columns) {
            expect(column.values.length, table.numRows);
          }
        } on ArrowDecodeException {
          // Rejected through the contract exception, as required.
        }
      }
      expect(patched, greaterThan(0));
    });

    test('rejects batches with more than 20,000 rows', () {
      final batch = arrow.RecordBatch.fromArrays(
        [arrow.array(List<int>.filled(20001, 1), type: arrow.int64())],
        names: ['x'],
      );
      final writer = ipc.newFile(batch.schema)..writeBatch(batch);
      final bytes = writer.close();
      expect(
        () => ArrowDecoder.decode(bytes),
        throwsA(isA<ArrowDecodeException>()),
      );
    });
  });
}
