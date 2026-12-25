import 'dart:convert';

import '../../core/models/alert.dart';
import '../../core/models/json_helpers.dart';
import '../../core/models/scale_models.dart';
import 'scale_anomaly_queries.dart';

const List<String> _leadingTags = <String>['core_id', 'mount_point', 'label'];
final RegExp _hexPattern = RegExp(r'^[0-9a-fA-F]+$');

String? _nonBlank(Object? value) {
  final str = asString(value);
  if (str == null) return null;
  final trimmed = str.trim();
  return trimmed.isEmpty ? null : trimmed;
}

String _decodeHex(String value) {
  if (value.isNotEmpty && value.length.isEven && _hexPattern.hasMatch(value)) {
    try {
      final bytes = <int>[
        for (var i = 0; i < value.length; i += 2)
          int.parse(value.substring(i, i + 2), radix: 16),
      ];
      return utf8.decode(bytes);
    } on FormatException {
      return value;
    }
  }
  return value;
}

/// Decoded representation of a `v2:` or `v2|` anomaly series key, matching
/// `ServiceRadarWebNGWeb.AnomalySeriesKey`.
class DecodedAnomalySeriesKey {
  const DecodedAnomalySeriesKey({
    required this.raw,
    this.components = const <String, String>{},
    this.tags = const <String, String>{},
  });

  final String raw;
  final Map<String, String> components;
  final Map<String, String> tags;

  /// Parses a `v2:` or `v2|` series key with hex-encoded component values and
  /// `tag_<hexKey>=<hexValue>` tag entries.
  static DecodedAnomalySeriesKey? decode(String? value) {
    final trimmed = value?.trim() ?? '';
    if (trimmed.isEmpty) return null;

    final String delimiter;
    if (trimmed.startsWith('v2:')) {
      delimiter = ':';
    } else if (trimmed.startsWith('v2|')) {
      delimiter = '|';
    } else {
      return null;
    }

    final parts = trimmed.split(delimiter);
    if (parts.isEmpty || parts.first != 'v2') return null;

    final components = <String, String>{};
    final tags = <String, String>{};
    for (var i = 1; i < parts.length; i++) {
      final part = parts[i];
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final key = part.substring(0, eq);
      final encodedValue = part.substring(eq + 1);
      if (key.startsWith('tag_')) {
        final decodedKey = _decodeHex(key.substring(4));
        if (decodedKey.isNotEmpty) {
          tags[decodedKey] = _decodeHex(encodedValue);
        }
      } else {
        components[key] = _decodeHex(encodedValue);
      }
    }

    if (components.isEmpty && tags.isEmpty) return null;
    return DecodedAnomalySeriesKey(
      raw: trimmed,
      components: Map<String, String>.unmodifiable(components),
      tags: Map<String, String>.unmodifiable(tags),
    );
  }

  String? get metric => _nonBlank(components['metric']);

  String? get metricClass {
    final cls = _nonBlank(components['class']);
    final family = _nonBlank(components['family']);
    if (cls != null && family != null) return '$cls/$family';
    return cls ?? family;
  }

  int? get ifIndex {
    final parsed = asInt(components['if_index']);
    return (parsed != null && parsed > 0) ? parsed : null;
  }

  String? get identity =>
      _nonBlank(components['identity']) ?? _nonBlank(components['hint']);

  String? get interfaceLabel {
    final name = _nonBlank(tags['if_name']) ?? _nonBlank(tags['label']);
    final idx = ifIndex;
    if (name != null && idx != null) return '$name (ifIndex $idx)';
    if (name != null) return name;
    if (idx != null) return 'Interface $idx';
    return null;
  }

  String? get mountPoint => _nonBlank(tags['mount_point']);

  String? get coreId => _nonBlank(tags['core_id']);

  String? get sensorName =>
      _nonBlank(tags['sensor_name']) ??
      _nonBlank(tags['sensor']) ??
      _nonBlank(tags['sensor_id']);

  /// Compact summary mirroring `AnomalySeriesKey.display/1`.
  String get displaySummary {
    final parts = <String>[];
    final partition = _nonBlank(components['partition']);
    if (partition != null) parts.add(partition);
    final cls = metricClass;
    if (cls != null) parts.add(cls);
    final id = identity;
    if (id != null) parts.add(id);
    final m = metric;
    if (m != null) parts.add('metric $m');
    final idx = ifIndex;
    if (idx != null) parts.add('ifIndex $idx');
    final tagSummary = _formatTagSummary(tags);
    if (tagSummary != null) parts.add(tagSummary);
    return parts.join(' | ');
  }

  static String? _formatTagSummary(Map<String, String> tags) {
    if (tags.isEmpty) return null;
    final entries = <String>[];
    for (final key in _leadingTags) {
      final value = _nonBlank(tags[key]);
      if (value != null) entries.add('$key=$value');
    }
    final extraKeys =
        tags.keys
            .where(
              (k) => !_leadingTags.contains(k) && _nonBlank(tags[k]) != null,
            )
            .toList()
          ..sort();
    for (final key in extraKeys) {
      entries.add('$key=${tags[key]!}');
    }
    return entries.isEmpty ? null : entries.join(' | ');
  }
}

/// Extracted anomaly metadata and query context for an [AlertRecord].
class AlertAnomalyContext {
  const AlertAnomalyContext({
    required this.alert,
    this.seriesKey,
    this.decoded,
    this.episodeUid,
    this.metricName,
    this.metricClass,
    this.ifIndex,
    this.deviceUid,
    this.reportingAgent,
    this.triggeredAt,
    this.score,
    this.tags = const <String, String>{},
  });

  final AlertRecord alert;
  final String? seriesKey;
  final DecodedAnomalySeriesKey? decoded;
  final String? episodeUid;
  final String? metricName;
  final String? metricClass;
  final int? ifIndex;
  final String? deviceUid;
  final String? reportingAgent;
  final DateTime? triggeredAt;
  final double? score;
  final Map<String, String> tags;

  /// Human-friendly title matching the web UI (`Outbound traffic · Interface 24`).
  String get displayTitle {
    final base = formatAnomalyMetricLabel(
      metricName,
      ifIndex: ifIndex,
      fallback: metricClass ?? 'Anomaly',
    );
    final decodedDetail =
        _nonBlank(tags['mount_point']) ??
        _nonBlank(tags['sensor_name']) ??
        _nonBlank(tags['sensor']) ??
        _nonBlank(tags['sensor_id']) ??
        (ifIndex == null && _nonBlank(tags['core_id']) != null
            ? 'Core ${tags['core_id']}'
            : null);
    if (decodedDetail != null && !base.contains(decodedDetail)) {
      return '$base · $decodedDetail';
    }
    return base;
  }

  /// Concise technical subtitle describing the triggering series.
  String? get detailSubtitle {
    final parts = <String>[];
    final title = displayTitle;
    final rawMetric = _nonBlank(metricName);
    if (rawMetric != null && rawMetric != title) {
      parts.add(rawMetric);
    }
    final ifName = _nonBlank(tags['if_name']) ?? _nonBlank(tags['label']);
    if (ifName != null) {
      parts.add(ifName);
    }
    final mount = _nonBlank(tags['mount_point']);
    if (mount != null && !title.contains(mount)) {
      parts.add(mount);
    }
    final core = _nonBlank(tags['core_id']);
    if (core != null && !title.contains('Core $core')) {
      parts.add('Core $core');
    }
    final sensor =
        _nonBlank(tags['sensor_name']) ??
        _nonBlank(tags['sensor']) ??
        _nonBlank(tags['sensor_id']);
    if (sensor != null && !title.contains(sensor)) {
      parts.add(sensor);
    }
    if (score != null && score!.isFinite) {
      parts.add('score ${score!.toStringAsFixed(1)}');
    }
    return parts.isEmpty ? null : parts.join(' · ');
  }

  /// Builds a [ScaleAnomalyItem] ready for [loadAnomalyEvidenceWithRunner].
  ScaleAnomalyItem toScaleAnomalyItem({
    String? resolvedDeviceUid,
    String? resolvedDeviceName,
  }) {
    final effectiveUid = _nonBlank(resolvedDeviceUid) ?? deviceUid;
    return ScaleAnomalyItem(
      episode: AnomalyEpisode(
        episodeUid: episodeUid ?? '',
        status: 'open',
        deviceUid: effectiveUid,
        metricName: metricName,
        metricClass: metricClass,
        ifIndex: ifIndex,
        openedAt: triggeredAt,
        peakScore: score,
      ),
      metricClass: metricClass,
      deviceName: resolvedDeviceName,
      currentValue: alert.metricValue,
      usualValue: alert.thresholdValue,
      unit: inferAnomalyUnit(metricName: metricName, metricClass: metricClass),
      anomalyAt: triggeredAt,
    );
  }
}

bool _mentionsAnomaly(AlertRecord alert) {
  final sourceType = alert.sourceType?.toLowerCase() ?? '';
  if (sourceType.contains('anomaly')) return true;
  if (alert.title.toLowerCase().contains('anomaly')) return true;
  for (final tag in alert.tags) {
    if (tag.toLowerCase().contains('anomaly')) return true;
  }
  return false;
}

String? _firstSeriesKey(Map<String, Object?>? map) {
  if (map == null) return null;
  return _nonBlank(map['anomaly.series_key']) ?? _nonBlank(map['series_key']);
}

/// Extracts anomaly series context from [alert] when it was triggered by an
/// anomaly or carries enough metric/device/time identity to plot its chart.
AlertAnomalyContext? extractAlertAnomalyContext(AlertRecord alert) {
  final rawMeta = alert.rawMetadata;
  final groupValues = asJsonMap(rawMeta['group_values']);
  final incidentDiagnostics = asJsonMap(rawMeta['incident_diagnostics']);
  final incidentGroupValues = asJsonMap(incidentDiagnostics?['group_values']);
  final diagnostics = asJsonMap(rawMeta['diagnostics']);
  final diagnosticsGroupValues = asJsonMap(diagnostics?['group_values']);

  final seriesKey =
      _firstSeriesKey(groupValues) ??
      _firstSeriesKey(incidentGroupValues) ??
      _firstSeriesKey(diagnosticsGroupValues) ??
      _firstSeriesKey(rawMeta) ??
      _nonBlank(alert.metadata['anomaly.series_key']) ??
      _nonBlank(alert.metadata['series_key']);

  final decoded = DecodedAnomalySeriesKey.decode(seriesKey);

  final sourceTypeLower = alert.sourceType?.toLowerCase() ?? '';
  final episodeUid =
      _nonBlank(rawMeta['episode_uid']) ??
      _nonBlank(rawMeta['anomaly.episode_uid']) ??
      _nonBlank(groupValues?['anomaly.episode_uid']) ??
      _nonBlank(incidentGroupValues?['anomaly.episode_uid']) ??
      _nonBlank(diagnosticsGroupValues?['anomaly.episode_uid']) ??
      _nonBlank(alert.metadata['episode_uid']) ??
      _nonBlank(alert.metadata['anomaly.episode_uid']) ??
      (sourceTypeLower.contains('anomaly') ? _nonBlank(alert.sourceId) : null);

  final metricName = decoded?.metric ?? _nonBlank(alert.metricName);
  final deviceUid =
      _nonBlank(alert.deviceUid) ??
      _nonBlank(groupValues?['device']) ??
      _nonBlank(incidentGroupValues?['device']) ??
      _nonBlank(diagnosticsGroupValues?['device']) ??
      decoded?.identity;

  final isExplicitAnomaly = _mentionsAnomaly(alert);
  final hasMetricContext =
      metricName != null && deviceUid != null && alert.triggeredAt != null;

  if (decoded == null && !isExplicitAnomaly && !hasMetricContext) {
    return null;
  }

  final score =
      asDouble(rawMeta['score']) ??
      asDouble(rawMeta['peak_score']) ??
      asDouble(rawMeta['anomaly_score']) ??
      asDouble(incidentDiagnostics?['score']) ??
      asDouble(diagnostics?['score']);

  return AlertAnomalyContext(
    alert: alert,
    seriesKey: seriesKey,
    decoded: decoded,
    episodeUid: episodeUid,
    metricName: metricName,
    metricClass: decoded?.metricClass,
    ifIndex: decoded?.ifIndex,
    deviceUid: deviceUid,
    reportingAgent: _nonBlank(alert.agentUid),
    triggeredAt: alert.triggeredAt,
    score: score,
    tags: decoded?.tags ?? const <String, String>{},
  );
}
