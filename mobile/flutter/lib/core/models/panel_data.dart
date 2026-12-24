import 'json_helpers.dart';

part 'map_panel_data.dart';

class PanelError {
  const PanelError({required this.code, required this.message});

  final String code;
  final String message;

  factory PanelError.fromJson(Map<String, Object?> json) {
    return PanelError(
      code: asStringOrEmpty(json['code']),
      message: asStringOrEmpty(json['message']),
    );
  }
}

class PanelTrendPoint {
  const PanelTrendPoint({required this.timestamp, required this.value});

  final DateTime? timestamp;
  final double? value;

  static List<PanelTrendPoint> listFromJson(Object? raw) {
    final result = <PanelTrendPoint>[];
    for (final entry in asJsonList(raw)) {
      final pair = asJsonList(entry);
      if (pair.length < 2) continue;
      result.add(
        PanelTrendPoint(
          timestamp: asDateTime(pair[0]),
          value: asDouble(pair[1]),
        ),
      );
    }
    return List.unmodifiable(result);
  }
}

class PanelEnvelope {
  const PanelEnvelope({
    required this.panelId,
    required this.type,
    this.generatedAt,
    this.data,
    this.error,
  });

  final String panelId;
  final String type;
  final DateTime? generatedAt;
  final PanelData? data;
  final PanelError? error;

  factory PanelEnvelope.fromJson(Map<String, Object?> json) {
    final errorJson = asJsonMap(json['error']);
    final dataJson = asJsonMap(json['data']);
    return PanelEnvelope(
      panelId: asStringOrEmpty(json['panel_id']),
      type: asStringOrEmpty(json['type']),
      generatedAt: asDateTime(json['generated_at']),
      error: errorJson == null ? null : PanelError.fromJson(errorJson),
      data: dataJson == null ? null : PanelData.fromJson(dataJson),
    );
  }
}

/// Sealed union covering all 10 mobile dashboard panel data kinds.
sealed class PanelData {
  const PanelData(this.kind);
  final String kind;

  factory PanelData.fromJson(Map<String, Object?> json) {
    final kind = asStringOrEmpty(json['kind']);
    return switch (kind) {
      'value' => ValuePanelData.fromJson(json),
      'gauge' => GaugePanelData.fromJson(json),
      'availability' => AvailabilityPanelData.fromJson(json),
      'series' => SeriesPanelData.fromJson(json),
      'categories' => CategoriesPanelData.fromJson(json),
      'status_list' => StatusListPanelData.fromJson(json),
      'table' => TablePanelData.fromJson(json),
      'pivot' => PivotPanelData.fromJson(json),
      'map' => MapPanelData.fromJson(json),
      _ => UnsupportedPanelData(kind: kind.isEmpty ? 'unsupported' : kind),
    };
  }
}

final class ValuePanelData extends PanelData {
  const ValuePanelData({
    this.value,
    this.text,
    this.unit,
    this.label,
    this.severity,
    this.trend = const [],
  }) : super('value');

  final double? value;
  final String? text;
  final String? unit;
  final String? label;
  final String? severity;
  final List<PanelTrendPoint> trend;

  factory ValuePanelData.fromJson(Map<String, Object?> json) {
    return ValuePanelData(
      value: asDouble(json['value']),
      text: asString(json['text']),
      unit: asString(json['unit']),
      label: asString(json['label']),
      severity: asString(json['severity']),
      trend: PanelTrendPoint.listFromJson(json['trend']),
    );
  }
}

final class GaugePanelData extends PanelData {
  const GaugePanelData({
    this.value,
    this.min = 0,
    this.max = 100,
    this.text,
    this.unit,
    this.label,
    this.severity,
    this.trend = const [],
  }) : super('gauge');

  final double? value;
  final double min;
  final double max;
  final String? text;
  final String? unit;
  final String? label;
  final String? severity;
  final List<PanelTrendPoint> trend;

  factory GaugePanelData.fromJson(Map<String, Object?> json) {
    return GaugePanelData(
      value: asDouble(json['value']),
      min: asDouble(json['min']) ?? 0,
      max: asDouble(json['max']) ?? 100,
      text: asString(json['text']),
      unit: asString(json['unit']),
      label: asString(json['label']),
      severity: asString(json['severity']),
      trend: PanelTrendPoint.listFromJson(json['trend']),
    );
  }
}

final class AvailabilityPanelData extends PanelData {
  const AvailabilityPanelData({
    required this.available,
    required this.total,
    this.ratio,
    this.text,
    this.label,
    this.severity,
    this.trend = const [],
  }) : super('availability');

  final int available;
  final int total;
  final double? ratio;
  final String? text;
  final String? label;
  final String? severity;
  final List<PanelTrendPoint> trend;

  factory AvailabilityPanelData.fromJson(Map<String, Object?> json) {
    return AvailabilityPanelData(
      available: asInt(json['available']) ?? 0,
      total: asInt(json['total']) ?? 0,
      ratio: asDouble(json['ratio']),
      text: asString(json['text']),
      label: asString(json['label']),
      severity: asString(json['severity']),
      trend: PanelTrendPoint.listFromJson(json['trend']),
    );
  }
}

class PanelSeries {
  const PanelSeries({required this.name, required this.points});

  final String name;
  final List<PanelTrendPoint> points;

  factory PanelSeries.fromJson(Map<String, Object?> json) {
    return PanelSeries(
      name: asStringOrEmpty(json['name']),
      points: PanelTrendPoint.listFromJson(json['points']),
    );
  }
}

final class SeriesPanelData extends PanelData {
  const SeriesPanelData({
    required this.series,
    this.style = 'line',
    this.unit,
    this.truncated = false,
  }) : super('series');

  final List<PanelSeries> series;
  final String style;
  final String? unit;
  final bool truncated;

  factory SeriesPanelData.fromJson(Map<String, Object?> json) {
    return SeriesPanelData(
      series: List.unmodifiable([
        for (final item in asJsonList(json['series']))
          if (asJsonMap(item) case final map?) PanelSeries.fromJson(map),
      ]),
      style: asString(json['style']) ?? 'line',
      unit: asString(json['unit']),
      truncated: asBool(json['truncated']) ?? false,
    );
  }
}

class CategoryItem {
  const CategoryItem({
    required this.label,
    this.value,
    this.text,
    this.severity,
  });

  final String label;
  final double? value;
  final String? text;
  final String? severity;

  factory CategoryItem.fromJson(Map<String, Object?> json) {
    return CategoryItem(
      label: asStringOrEmpty(json['label']),
      value: asDouble(json['value']),
      text: asString(json['text']),
      severity: asString(json['severity']),
    );
  }
}

final class CategoriesPanelData extends PanelData {
  const CategoriesPanelData({
    required this.items,
    this.unit,
    this.truncated = false,
  }) : super('categories');

  final List<CategoryItem> items;
  final String? unit;
  final bool truncated;

  factory CategoriesPanelData.fromJson(Map<String, Object?> json) {
    return CategoriesPanelData(
      items: List.unmodifiable([
        for (final item in asJsonList(json['items']))
          if (asJsonMap(item) case final map?) CategoryItem.fromJson(map),
      ]),
      unit: asString(json['unit']),
      truncated: asBool(json['truncated']) ?? false,
    );
  }
}

class StatusListItem {
  const StatusListItem({
    required this.label,
    required this.status,
    this.statusText,
    this.detail,
  });

  final String label;
  final String status;
  final String? statusText;
  final String? detail;

  factory StatusListItem.fromJson(Map<String, Object?> json) {
    return StatusListItem(
      label: asStringOrEmpty(json['label']),
      status: asString(json['status']) ?? 'unknown',
      statusText: asString(json['status_text']),
      detail: asString(json['detail']),
    );
  }
}

final class StatusListPanelData extends PanelData {
  const StatusListPanelData({required this.items, this.truncated = false})
    : super('status_list');

  final List<StatusListItem> items;
  final bool truncated;

  factory StatusListPanelData.fromJson(Map<String, Object?> json) {
    return StatusListPanelData(
      items: List.unmodifiable([
        for (final item in asJsonList(json['items']))
          if (asJsonMap(item) case final map?) StatusListItem.fromJson(map),
      ]),
      truncated: asBool(json['truncated']) ?? false,
    );
  }
}

class TableColumnDef {
  const TableColumnDef({
    required this.key,
    required this.label,
    required this.type,
  });

  final String key;
  final String label;
  final String type;

  factory TableColumnDef.fromJson(Map<String, Object?> json) {
    final key = asStringOrEmpty(json['key']);
    return TableColumnDef(
      key: key,
      label: asString(json['label']) ?? key,
      type: asString(json['type']) ?? 'string',
    );
  }
}

final class TablePanelData extends PanelData {
  const TablePanelData({
    required this.columns,
    required this.rows,
    this.truncated = false,
  }) : super('table');

  /// Deduplicated by column key, keeping the first occurrence.
  final List<TableColumnDef> columns;
  final List<List<Object?>> rows;
  final bool truncated;

  factory TablePanelData.fromJson(Map<String, Object?> json) {
    final rawCols = asJsonList(json['columns']);
    final seen = <String>{};
    final columns = <TableColumnDef>[];
    final keptIndices = <int>[];
    for (var i = 0; i < rawCols.length; i++) {
      final map = asJsonMap(rawCols[i]);
      if (map == null) continue;
      final col = TableColumnDef.fromJson(map);
      if (col.key.isEmpty || !seen.add(col.key)) continue;
      columns.add(col);
      keptIndices.add(i);
    }
    final rows = <List<Object?>>[];
    for (final rawRow in asJsonList(json['rows'])) {
      final rowList = asJsonList(rawRow);
      rows.add(
        List.unmodifiable([
          for (final idx in keptIndices)
            idx < rowList.length ? rowList[idx] : null,
        ]),
      );
    }
    return TablePanelData(
      columns: List.unmodifiable(columns),
      rows: List.unmodifiable(rows),
      truncated: asBool(json['truncated']) ?? false,
    );
  }
}

class PivotRow {
  const PivotRow({required this.label, required this.cells});

  final String label;
  final List<double?> cells;

  factory PivotRow.fromJson(Map<String, Object?> json) {
    return PivotRow(
      label: asStringOrEmpty(json['label']),
      cells: List.unmodifiable([
        for (final cell in asJsonList(json['cells'])) asDouble(cell),
      ]),
    );
  }
}

final class PivotPanelData extends PanelData {
  const PivotPanelData({
    required this.columns,
    required this.rows,
    this.rowLabel = '',
    this.truncated = false,
  }) : super('pivot');

  final String rowLabel;
  final List<String> columns;
  final List<PivotRow> rows;
  final bool truncated;

  factory PivotPanelData.fromJson(Map<String, Object?> json) {
    return PivotPanelData(
      rowLabel: asStringOrEmpty(json['row_label']),
      columns: asStringList(json['columns']),
      rows: List.unmodifiable([
        for (final item in asJsonList(json['rows']))
          if (asJsonMap(item) case final map?) PivotRow.fromJson(map),
      ]),
      truncated: asBool(json['truncated']) ?? false,
    );
  }
}

final class UnsupportedPanelData extends PanelData {
  const UnsupportedPanelData({required String kind}) : super(kind);
}
