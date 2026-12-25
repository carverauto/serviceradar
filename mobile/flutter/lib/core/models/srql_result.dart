import 'json_helpers.dart';

class SrqlPagination {
  const SrqlPagination({this.limit, this.nextCursor, this.prevCursor});

  final int? limit;
  final String? nextCursor;
  final String? prevCursor;

  bool get hasMore => nextCursor != null && nextCursor!.isNotEmpty;

  factory SrqlPagination.fromJson(Map<String, Object?>? json) {
    if (json == null) return const SrqlPagination();
    return SrqlPagination(
      limit: asInt(json['limit']),
      nextCursor: asString(json['next_cursor']),
      prevCursor: asString(json['prev_cursor']),
    );
  }
}

class SrqlResult {
  const SrqlResult({
    required this.results,
    required this.pagination,
    this.columns = const [],
    this.error,
  });

  final List<Map<String, Object?>> results;
  final SrqlPagination pagination;
  final List<String> columns;
  final String? error;

  factory SrqlResult.fromJson(Map<String, Object?> json) {
    final schemaMap = asJsonMap(json['schema']);
    final columns = schemaMap == null
        ? const <String>[]
        : asStringList(schemaMap['columns']);
    final scalarColumn = columns.length == 1 ? columns.first : null;
    final rows = <Map<String, Object?>>[];
    for (final item in asJsonList(json['results'])) {
      final map = asJsonMap(item);
      if (map != null) {
        rows.add(Map.unmodifiable(map));
      } else if (scalarColumn != null && item != null) {
        rows.add(Map.unmodifiable(<String, Object?>{scalarColumn: item}));
      }
    }
    return SrqlResult(
      results: List.unmodifiable(rows),
      pagination: SrqlPagination.fromJson(asJsonMap(json['pagination'])),
      columns: columns,
      error: asString(json['error']),
    );
  }

  /// Deduplicates rows across cursor pages using [keyOf], preserving order.
  static List<Map<String, Object?>> deduplicate(
    Iterable<Map<String, Object?>> rows, {
    required String Function(Map<String, Object?> row) keyOf,
  }) {
    final seen = <String>{};
    final output = <Map<String, Object?>>[];
    for (final row in rows) {
      final key = keyOf(row);
      if (key.isEmpty || seen.add(key)) {
        output.add(row);
      }
    }
    return List.unmodifiable(output);
  }
}

class SrqlEntityCatalogEntry {
  const SrqlEntityCatalogEntry({
    required this.name,
    this.label,
    this.fields = const [],
    this.knownValues = const {},
    this.defaultTime,
    this.defaultSortField,
    this.defaultSortDir,
    this.defaultFilterField,
    this.description,
  });

  final String name;
  final String? label;
  final List<String> fields;
  final Map<String, List<String>> knownValues;
  final String? defaultTime;
  final String? defaultSortField;
  final String? defaultSortDir;
  final String? defaultFilterField;
  final String? description;

  String get displayLabel {
    final trimmed = label?.trim();
    if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    if (name.isEmpty) return 'Entity';
    final words = name.replaceAll('_', ' ');
    return '${words[0].toUpperCase()}${words.substring(1)}';
  }

  factory SrqlEntityCatalogEntry.fromJson(Map<String, Object?> json) {
    final filterFields = asStringList(json['filter_fields']);
    final fallbackFields = asStringList(json['fields']);
    final rawKnown = asJsonMap(json['known_values']);
    final known = <String, List<String>>{};
    if (rawKnown != null) {
      for (final entry in rawKnown.entries) {
        final values = asStringList(entry.value);
        if (values.isNotEmpty) {
          known[entry.key] = List.unmodifiable(values);
        }
      }
    }
    return SrqlEntityCatalogEntry(
      name:
          asString(json['id']) ??
          asString(json['name']) ??
          asStringOrEmpty(json['entity']),
      label: asString(json['label']),
      fields: List.unmodifiable(
        filterFields.isNotEmpty ? filterFields : fallbackFields,
      ),
      knownValues: Map.unmodifiable(known),
      defaultTime: asString(json['default_time']),
      defaultSortField: asString(json['default_sort_field']),
      defaultSortDir: asString(json['default_sort_dir']),
      defaultFilterField: asString(json['default_filter_field']),
      description: asString(json['description']),
    );
  }
}

class SrqlCatalog {
  const SrqlCatalog({required this.entities});

  final List<SrqlEntityCatalogEntry> entities;

  static SrqlCatalog fromJson(Object? decoded) {
    final map = asJsonMap(decoded);
    final rawList = map != null ? map['entities'] : decoded;
    final entries = <SrqlEntityCatalogEntry>[];
    for (final item in asJsonList(rawList)) {
      final entryMap = asJsonMap(item);
      if (entryMap != null) {
        entries.add(SrqlEntityCatalogEntry.fromJson(entryMap));
      } else if (item is String) {
        entries.add(SrqlEntityCatalogEntry(name: item));
      }
    }
    return SrqlCatalog(entities: List.unmodifiable(entries));
  }
}
