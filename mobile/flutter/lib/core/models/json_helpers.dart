/// Safe JSON coercion helpers used across all API and SRQL models.
///
/// Server payloads may serialize Decimal values as strings, 64-bit nanosecond
/// timestamps as integers or strings, and optional fields as `null`.
library;

Map<String, Object?>? asJsonMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      if (entry.key is String) {
        result[entry.key as String] = entry.value;
      }
    }
    return result;
  }
  return null;
}

List<Object?> asJsonList(Object? value) {
  if (value is List<Object?>) return value;
  if (value is List) return List<Object?>.from(value);
  return const [];
}

String? asString(Object? value) {
  if (value == null) return null;
  if (value is String) return value;
  return null;
}

String asStringOrEmpty(Object? value) => asString(value) ?? '';

bool? asBool(Object? value) {
  if (value is bool) return value;
  if (value is int) return value != 0;
  if (value is String) {
    if (value == 'true') return true;
    if (value == 'false') return false;
  }
  return null;
}

int? asInt(Object? value) {
  if (value is int) return value;
  if (value is double && value.isFinite && value == value.truncateToDouble()) {
    return value.toInt();
  }
  if (value is BigInt && value.isValidInt) return value.toInt();
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    final parsed = int.tryParse(trimmed);
    if (parsed != null) return parsed;
    final parsedDouble = double.tryParse(trimmed);
    if (parsedDouble != null &&
        parsedDouble.isFinite &&
        parsedDouble == parsedDouble.truncateToDouble()) {
      return parsedDouble.toInt();
    }
  }
  return null;
}

BigInt? asBigInt(Object? value) {
  if (value is BigInt) return value;
  if (value is int) return BigInt.from(value);
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    return BigInt.tryParse(trimmed);
  }
  return null;
}

double? asDouble(Object? value) {
  if (value is double) return value.isFinite ? value : null;
  if (value is int) return value.toDouble();
  if (value is BigInt) return value.toDouble();
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    final parsed = double.tryParse(trimmed);
    if (parsed != null && parsed.isFinite) return parsed;
  }
  return null;
}

DateTime? asDateTime(Object? value) {
  final text = asString(value);
  if (text == null) return null;
  final trimmed = text.trim();
  if (trimmed.isEmpty) return null;
  return DateTime.tryParse(trimmed)?.toUtc();
}

List<String> asStringList(Object? value) {
  final result = <String>[];
  for (final item in asJsonList(value)) {
    final text = asString(item);
    if (text != null) result.add(text);
  }
  return List.unmodifiable(result);
}

Map<String, String> asStringMap(Object? value) {
  final map = asJsonMap(value);
  if (map == null) return const {};
  final result = <String, String>{};
  for (final entry in map.entries) {
    final v = entry.value;
    if (v is String) {
      result[entry.key] = v;
    } else if (v != null) {
      result[entry.key] = v.toString();
    }
  }
  return Map.unmodifiable(result);
}

final _validPercentEscape = RegExp(r'%[0-9a-fA-F]{2}');

/// Validates a relative `web_path` returned by the server.
///
/// Rejects empty strings, paths not starting with a single `/`, whitespace or
/// control characters, backslashes, schemes, and malformed `%` escapes (a `%`
/// not followed by two hexadecimal digits).
String? sanitizeWebPath(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (!trimmed.startsWith('/') || trimmed.startsWith('//')) return null;
  if (trimmed.contains('\\')) return null;
  for (var i = 0; i < trimmed.length; i++) {
    final code = trimmed.codeUnitAt(i);
    if (code <= 0x20 || code == 0x7f) return null;
    if (code == 0x25) {
      // '%' must introduce two hex digits.
      if (i + 2 >= trimmed.length) return null;
      final triplet = trimmed.substring(i, i + 3);
      if (!_validPercentEscape.hasMatch(triplet)) return null;
      i += 2;
    }
  }
  return trimmed;
}

final _hexOnlyPattern = RegExp(r'^[0-9a-fA-F]+$');
final _uuidCharsPattern = RegExp(r'^[0-9a-fA-F-]+$');

/// Returns `true` when [value] looks like a full `sr:<uuid>` identifier rather
/// than a human-readable name.
bool isRawSrDeviceId(String? value) {
  final trimmed = value?.trim() ?? '';
  return trimmed.startsWith('sr:') && trimmed.length > 14;
}

/// Formats long ServiceRadar or UUID device identifiers into a compact form
/// (e.g. `sr:019a4f8b-1234-4abc-9def-0123456789ab` -> `sr·019a4f8b`).
String formatShortDeviceId(String raw) {
  final trimmed = raw.trim();
  if (trimmed.startsWith('sr:')) {
    final hex = trimmed.substring(3).replaceAll('-', '');
    if (hex.length >= 8 && _hexOnlyPattern.hasMatch(hex)) {
      return 'sr·${hex.substring(0, 8)}';
    }
  }
  if (trimmed.length >= 32 &&
      trimmed.contains('-') &&
      _uuidCharsPattern.hasMatch(trimmed)) {
    return trimmed.substring(0, 8);
  }
  return trimmed;
}

/// Picks the best human-readable label for a device without ever dumping a raw
/// `sr:<uuid>` identifier.
String formatDisplayDeviceLabel({
  String? hostname,
  String? displayName,
  String? ip,
  String? deviceUid,
  String fallback = 'Unknown device',
}) {
  for (final candidate in <String?>[hostname, displayName, ip]) {
    final trimmed = candidate?.trim();
    if (trimmed != null && trimmed.isNotEmpty && !isRawSrDeviceId(trimmed)) {
      return trimmed;
    }
  }
  final uid = deviceUid?.trim();
  if (uid != null && uid.isNotEmpty) {
    return formatShortDeviceId(uid);
  }
  return fallback;
}
