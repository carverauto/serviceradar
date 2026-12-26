import 'json_helpers.dart';

/// Alert severity ordered from highest priority to lowest:
/// `emergency` > `critical` > `warning` > `info`.
enum AlertSeverity implements Comparable<AlertSeverity> {
  emergency('emergency', 4),
  critical('critical', 3),
  warning('warning', 2),
  info('info', 1),
  unknown('unknown', 0);

  const AlertSeverity(this.wireName, this.rank);
  final String wireName;
  final int rank;

  static AlertSeverity fromWire(String? value) {
    final normalized = value?.trim().toLowerCase();
    for (final s in values) {
      if (s.wireName == normalized) return s;
    }
    return AlertSeverity.unknown;
  }

  bool get isHighPriority =>
      this == AlertSeverity.emergency || this == AlertSeverity.critical;

  /// Descending priority comparator (`emergency` comes before `info`).
  @override
  int compareTo(AlertSeverity other) => other.rank.compareTo(rank);
}

enum AlertStatus {
  pending('pending'),
  escalated('escalated'),
  acknowledged('acknowledged'),
  resolved('resolved'),
  unknown('unknown');

  const AlertStatus(this.wireName);
  final String wireName;

  static AlertStatus fromWire(String? value) {
    final normalized = value?.trim().toLowerCase();
    for (final s in values) {
      if (s.wireName == normalized) return s;
    }
    return AlertStatus.unknown;
  }

  /// Open alerts include `pending`, `escalated`, and `acknowledged`.
  bool get isOpen =>
      this == AlertStatus.pending ||
      this == AlertStatus.escalated ||
      this == AlertStatus.acknowledged;

  bool get isUnacknowledgedOpen =>
      this == AlertStatus.pending || this == AlertStatus.escalated;
}

enum AlertActionType {
  acknowledge('acknowledge'),
  snooze('snooze'),
  unsnooze('unsnooze'),
  resolve('resolve');

  const AlertActionType(this.pathSegment);
  final String pathSegment;
}

/// Distinguishes a server missing the alert action endpoint from a deleted alert.
enum AlertNotFoundKind { routeMissing, alertDeleted }

class AlertRecord {
  const AlertRecord({
    required this.id,
    required this.title,
    required this.severity,
    required this.status,
    this.description,
    this.deviceUid,
    this.agentUid,
    this.eventId,
    this.sourceType,
    this.sourceId,
    this.metricName,
    this.metricValue,
    this.thresholdValue,
    this.comparison,
    this.triggeredAt,
    this.escalatedAt,
    this.escalationReason,
    this.acknowledgedAt,
    this.acknowledgedBy,
    this.snoozeUntil,
    this.resolvedAt,
    this.resolvedBy,
    this.resolutionNote,
    this.tags = const [],
    this.metadata = const {},
    this.rawMetadata = const {},
  });

  final String id;
  final String title;
  final AlertSeverity severity;
  final AlertStatus status;
  final String? description;
  final String? deviceUid;
  final String? agentUid;
  final String? eventId;
  final String? sourceType;
  final String? sourceId;
  final String? metricName;
  final double? metricValue;
  final double? thresholdValue;
  final String? comparison;
  final DateTime? triggeredAt;
  final DateTime? escalatedAt;
  final String? escalationReason;
  final DateTime? acknowledgedAt;
  final String? acknowledgedBy;
  final DateTime? snoozeUntil;
  final DateTime? resolvedAt;
  final String? resolvedBy;
  final String? resolutionNote;
  final List<String> tags;
  final Map<String, String> metadata;
  final Map<String, Object?> rawMetadata;

  bool get isOpen => status.isOpen;

  bool isSnoozedAt(DateTime now) {
    final until = snoozeUntil;
    return until != null && until.isAfter(now.toUtc());
  }

  /// Alerts triggered strictly more than 24 hours ago are excluded from Home red.
  bool isOlderThan24Hours(DateTime now) {
    final triggered = triggeredAt;
    if (triggered == null) return false;
    return now.toUtc().difference(triggered.toUtc()) >
        const Duration(hours: 24);
  }

  /// Whether this alert turns the Home summary red.
  ///
  /// Requires an open, unacknowledged, unsnoozed emergency/critical alert
  /// triggered within the last 24 hours.
  bool triggersHomeRed(DateTime now) {
    if (!status.isUnacknowledgedOpen) return false;
    if (!severity.isHighPriority) return false;
    if (isSnoozedAt(now)) return false;
    if (isOlderThan24Hours(now)) return false;
    return true;
  }

  factory AlertRecord.fromJson(Map<String, Object?> json) {
    final rawMeta = asJsonMap(json['metadata']);
    final frozenRawMeta = (rawMeta == null || rawMeta.isEmpty)
        ? const <String, Object?>{}
        : Map<String, Object?>.unmodifiable(rawMeta);
    return AlertRecord(
      id: asStringOrEmpty(json['id']),
      title: asStringOrEmpty(json['title']),
      severity: AlertSeverity.fromWire(asString(json['severity'])),
      status: AlertStatus.fromWire(asString(json['status'])),
      description: asString(json['description']),
      deviceUid: asString(json['device_uid']),
      agentUid: asString(json['agent_uid']),
      eventId:
          asString(json['event_id']) ?? asString(frozenRawMeta['event_id']),
      sourceType: asString(json['source_type']),
      sourceId: asString(json['source_id']),
      metricName: asString(json['metric_name']),
      metricValue: asDouble(json['metric_value']),
      thresholdValue: asDouble(json['threshold_value']),
      comparison: asString(json['comparison']),
      triggeredAt: asDateTime(json['triggered_at']),
      escalatedAt: asDateTime(json['escalated_at']),
      escalationReason: asString(json['escalation_reason']),
      acknowledgedAt: asDateTime(json['acknowledged_at']),
      acknowledgedBy: asString(json['acknowledged_by']),
      snoozeUntil: asDateTime(json['snooze_until']),
      resolvedAt: asDateTime(json['resolved_at']),
      resolvedBy: asString(json['resolved_by']),
      resolutionNote: asString(json['resolution_note']),
      tags: asStringList(json['tags']),
      metadata: asStringMap(frozenRawMeta),
      rawMetadata: frozenRawMeta,
    );
  }
}

sealed class AlertActionResult {
  const AlertActionResult();
}

final class AlertActionApplied extends AlertActionResult {
  const AlertActionApplied({required this.alert, required this.applied});
  final AlertRecord alert;
  final bool applied;
}

final class AlertActionNotFound extends AlertActionResult {
  const AlertActionNotFound(this.kind);
  final AlertNotFoundKind kind;
}

/// Classifies an HTTP 404 body from an alert action endpoint.
///
/// A JSON response identifying the missing alert (`{"error":"not_found"}` /
/// `alert_not_found` / message mentioning alert) indicates the alert was
/// deleted; HTML or generic router 404 bodies indicate the server lacks the
/// mobile alert action route.
AlertNotFoundKind classifyAlert404({
  required String body,
  required String? contentType,
  Object? decodedJson,
}) {
  final isJson =
      contentType != null && contentType.toLowerCase().contains('json');
  final map = asJsonMap(decodedJson);
  if (isJson && map != null) {
    final errorCode = (asString(map['error']) ?? asString(map['code']) ?? '')
        .toLowerCase();
    final message = (asString(map['message']) ?? '').toLowerCase();
    if (errorCode == 'route_not_found' ||
        errorCode == 'no_route' ||
        message.contains('no route')) {
      return AlertNotFoundKind.routeMissing;
    }
    if (errorCode == 'alert_not_found' ||
        errorCode == 'not_found' ||
        message.contains('alert')) {
      return AlertNotFoundKind.alertDeleted;
    }
  }
  return AlertNotFoundKind.routeMissing;
}
