import 'json_helpers.dart';

class AnomalyEpisode {
  const AnomalyEpisode({
    required this.episodeUid,
    required this.status,
    this.deviceUid,
    this.metricName,
    this.metricClass,
    this.ifIndex,
    this.severityId,
    this.peakSeverityId,
    this.openedAt,
    this.lastSeenAt,
    this.peakScore,
  });

  final String episodeUid;
  final String status;
  final String? deviceUid;
  final String? metricName;
  final String? metricClass;
  final int? ifIndex;
  final int? severityId;
  final int? peakSeverityId;
  final DateTime? openedAt;
  final DateTime? lastSeenAt;
  final double? peakScore;

  bool get isOpen => status.toLowerCase() == 'open';

  String? get severity => ocsfSeverityLabel(severityId ?? peakSeverityId);

  factory AnomalyEpisode.fromJson(Map<String, Object?> json) {
    return AnomalyEpisode(
      episodeUid: asStringOrEmpty(json['episode_uid']),
      status: asStringOrEmpty(json['status']),
      deviceUid: asString(json['device_uid']),
      metricName: asString(json['metric_name']),
      metricClass: asString(json['metric_class']),
      ifIndex: asInt(json['if_index']),
      severityId: asInt(json['severity_id']),
      peakSeverityId: asInt(json['peak_severity_id']),
      openedAt: asDateTime(json['opened_at']),
      lastSeenAt: asDateTime(json['last_seen_at']),
      peakScore: asDouble(json['peak_score']),
    );
  }
}

String? ocsfSeverityLabel(int? severityId) => switch (severityId) {
  null => null,
  6 => 'emergency',
  5 => 'critical',
  4 => 'high',
  3 => 'medium',
  2 => 'low',
  1 => 'info',
  _ => 'unknown',
};

class AnomalyTransition {
  const AnomalyTransition({
    required this.episodeUid,
    this.transition,
    this.reason,
    this.sampleValue,
    this.score,
    this.driftTarget,
    this.observedAt,
  });

  final String episodeUid;
  final String? transition;
  final String? reason;
  final double? sampleValue;
  final double? score;
  final double? driftTarget;
  final DateTime? observedAt;

  factory AnomalyTransition.fromJson(Map<String, Object?> json) {
    return AnomalyTransition(
      episodeUid: asStringOrEmpty(json['episode_uid']),
      transition: asString(json['transition']),
      reason: asString(json['reason']),
      sampleValue: asDouble(json['sample_value']),
      score: asDouble(json['score']),
      driftTarget: asDouble(json['drift_target']),
      observedAt: asDateTime(json['observed_at']),
    );
  }
}

/// Effective display classification for a BGP peer session.
///
/// Always checks `confidence` before `state` so unverified or low-confidence
/// telemetry never presents as a confirmed up/down outage.
enum BgpPeerAssessment { unverified, up, down, unknown }

class BgpPeerSession {
  const BgpPeerSession({
    required this.peerIp,
    required this.routerIp,
    this.peerAsn,
    this.confidence,
    this.state,
    this.eventType,
    this.reason,
    this.lastChangedAt,
  });

  final String peerIp;
  final String routerIp;
  final int? peerAsn;
  final String? confidence;
  final String? state;
  final String? eventType;
  final String? reason;
  final DateTime? lastChangedAt;

  /// Evaluates `confidence` BEFORE `state` / `eventType`.
  BgpPeerAssessment get assessment {
    final conf = confidence?.trim().toLowerCase();
    if (conf == 'low' ||
        conf == 'unverified' ||
        conf == 'uncertain' ||
        conf == 'unknown' ||
        conf == 'stale') {
      return BgpPeerAssessment.unverified;
    }
    final normalizedState = (state ?? eventType)?.trim().toLowerCase();
    if (normalizedState == 'peer_up' ||
        normalizedState == 'up' ||
        normalizedState == 'established') {
      return BgpPeerAssessment.up;
    }
    if (normalizedState == 'peer_down' ||
        normalizedState == 'down' ||
        normalizedState == 'idle') {
      return BgpPeerAssessment.down;
    }
    return BgpPeerAssessment.unknown;
  }

  factory BgpPeerSession.fromJson(Map<String, Object?> json) {
    return BgpPeerSession(
      peerIp: asStringOrEmpty(json['peer_ip']),
      routerIp: asStringOrEmpty(json['router_ip']),
      peerAsn: asInt(json['peer_asn']),
      confidence: asString(json['confidence']),
      state: asString(json['state']),
      eventType: asString(json['event_type']),
      reason: asString(json['last_reason']) ?? asString(json['message']),
      lastChangedAt:
          asDateTime(json['last_transition_at']) ?? asDateTime(json['time']),
    );
  }
}

class NetworkEvent {
  const NetworkEvent({
    required this.id,
    this.message,
    this.severity,
    this.status,
    this.activityName,
    this.logName,
    this.deviceUid,
    this.deviceHostname,
    this.traceId,
    this.time,
  });

  final String id;
  final String? message;
  final String? severity;
  final String? status;
  final String? activityName;
  final String? logName;
  final String? deviceUid;
  final String? deviceHostname;
  final String? traceId;
  final DateTime? time;

  factory NetworkEvent.fromJson(Map<String, Object?> json) {
    final deviceMap = asJsonMap(json['device']);
    return NetworkEvent(
      id: asStringOrEmpty(json['id']),
      message: asString(json['message']),
      severity: asString(json['severity']),
      status: asString(json['status']),
      activityName: asString(json['activity_name']),
      logName: asString(json['log_name']),
      deviceUid: asString(deviceMap?['uid']) ?? asString(json['device_uid']),
      deviceHostname: asString(deviceMap?['hostname']),
      traceId: asString(json['trace_id']),
      time: asDateTime(json['time']),
    );
  }
}

class PortThatMatters {
  const PortThatMatters({
    required this.deviceId,
    required this.interfaceUid,
    this.ifName,
    this.ifAlias,
    this.ifAdminStatus,
    this.ifOperStatus,
    this.inErrors = 0,
    this.outErrors = 0,
    this.speedBps,
    this.favorited = false,
  });

  final String deviceId;
  final String interfaceUid;
  final String? ifName;
  final String? ifAlias;
  final int? ifAdminStatus;
  final int? ifOperStatus;
  final double inErrors;
  final double outErrors;
  final BigInt? speedBps;
  final bool favorited;

  bool get isUnexpectedlyDown => ifAdminStatus == 1 && ifOperStatus == 2;
  bool get hasErrors => inErrors > 0 || outErrors > 0;

  factory PortThatMatters.fromJson(Map<String, Object?> json) {
    return PortThatMatters(
      deviceId: asStringOrEmpty(json['device_id']),
      interfaceUid:
          asString(json['interface_uid']) ??
          asString(json['if_index']?.toString()) ??
          '',
      ifName: asString(json['if_name']),
      ifAlias: asString(json['if_alias']),
      ifAdminStatus: asInt(json['if_admin_status']),
      ifOperStatus: asInt(json['if_oper_status']),
      inErrors: asDouble(json['in_errors']) ?? 0,
      outErrors: asDouble(json['out_errors']) ?? 0,
      speedBps: asBigInt(json['speed_bps']) ?? asBigInt(json['if_speed']),
      favorited: asBool(json['favorited']) ?? false,
    );
  }
}

class TraceSummary {
  const TraceSummary({
    required this.traceId,
    this.rootServiceName,
    this.rootSpanName,
    this.durationMs,
    this.spanCount = 0,
    this.errorCount = 0,
    this.statusCode,
    this.statusMessage,
    this.startTimeUnixNano,
    this.endTimeUnixNano,
    this.timestamp,
  });

  final String traceId;
  final String? rootServiceName;
  final String? rootSpanName;
  final double? durationMs;
  final int spanCount;
  final int errorCount;
  final int? statusCode;
  final String? statusMessage;
  final BigInt? startTimeUnixNano;
  final BigInt? endTimeUnixNano;
  final DateTime? timestamp;

  bool get hasError => errorCount > 0 || statusCode == 2;

  factory TraceSummary.fromJson(Map<String, Object?> json) {
    return TraceSummary(
      traceId: asStringOrEmpty(json['trace_id']),
      rootServiceName: asString(json['root_service_name']),
      rootSpanName: asString(json['root_span_name']),
      durationMs: asDouble(json['duration_ms']),
      spanCount: asInt(json['span_count']) ?? 0,
      errorCount: asInt(json['error_count']) ?? 0,
      statusCode: asInt(json['status_code']),
      statusMessage: asString(json['status_message']),
      startTimeUnixNano: asBigInt(json['start_time_unix_nano']),
      endTimeUnixNano: asBigInt(json['end_time_unix_nano']),
      timestamp: asDateTime(json['timestamp']),
    );
  }
}

class TraceSpan {
  const TraceSpan({
    required this.traceId,
    required this.spanId,
    this.parentSpanId,
    this.name,
    this.serviceName,
    this.statusCode,
    this.statusMessage,
    this.startTimeUnixNano,
    this.endTimeUnixNano,
    this.attributes,
  });

  final String traceId;
  final String spanId;
  final String? parentSpanId;
  final String? name;
  final String? serviceName;
  final int? statusCode;
  final String? statusMessage;
  final BigInt? startTimeUnixNano;
  final BigInt? endTimeUnixNano;
  final String? attributes;

  double? get durationMs {
    final start = startTimeUnixNano;
    final end = endTimeUnixNano;
    if (start == null || end == null || end < start) return null;
    return (end - start).toDouble() / 1e6;
  }

  factory TraceSpan.fromJson(Map<String, Object?> json) {
    return TraceSpan(
      traceId: asStringOrEmpty(json['trace_id']),
      spanId: asStringOrEmpty(json['span_id']),
      parentSpanId: asString(json['parent_span_id']),
      name: asString(json['name']),
      serviceName: asString(json['service_name']),
      statusCode: asInt(json['status_code']),
      statusMessage: asString(json['status_message']),
      startTimeUnixNano: asBigInt(json['start_time_unix_nano']),
      endTimeUnixNano: asBigInt(json['end_time_unix_nano']),
      attributes: asString(json['attributes']),
    );
  }
}

class VulnerabilityAssessment {
  const VulnerabilityAssessment({
    required this.cveId,
    required this.status,
    required this.kev,
    this.deviceUid,
    this.severity,
    this.assessment,
    this.disposition,
    this.title,
    this.lastSeenAt,
  });

  final String cveId;
  final String status;
  final bool kev;
  final String? deviceUid;
  final String? severity;
  final String? assessment;
  final String? disposition;
  final String? title;
  final DateTime? lastSeenAt;

  factory VulnerabilityAssessment.fromJson(Map<String, Object?> json) {
    return VulnerabilityAssessment(
      cveId: asStringOrEmpty(json['cve_id']),
      status: asStringOrEmpty(json['status']),
      kev: asBool(json['kev']) ?? false,
      deviceUid: asString(json['device_uid']),
      severity: asString(json['severity']),
      assessment: asString(json['assessment']),
      disposition: asString(json['disposition']),
      title: asString(json['title']),
      lastSeenAt: asDateTime(json['last_seen_at']),
    );
  }
}

class TrafficSummaryRow {
  const TrafficSummaryRow({
    required this.totalBytes,
    this.exporters = 0,
    this.label,
    this.secondaryLabel,
    this.asn,
  });

  final BigInt totalBytes;
  final int exporters;
  final String? label;
  final String? secondaryLabel;
  final int? asn;

  factory TrafficSummaryRow.fromJson(
    Map<String, Object?> json, {
    String? labelKey,
    String? secondaryKey,
  }) {
    return TrafficSummaryRow(
      totalBytes: asBigInt(json['total_bytes']) ?? BigInt.zero,
      exporters: asInt(json['exporters']) ?? 0,
      label: labelKey == null ? null : asString(json[labelKey]),
      secondaryLabel: secondaryKey == null
          ? null
          : asString(json[secondaryKey]),
      asn: asInt(json['asn']),
    );
  }
}

class TrafficSeriesPoint {
  const TrafficSeriesPoint({required this.timestamp, required this.bytes});

  final DateTime timestamp;
  final BigInt bytes;

  static TrafficSeriesPoint? tryFromJson(Map<String, Object?> json) {
    final ts =
        asDateTime(json['bucket']) ??
        asDateTime(json['timestamp']) ??
        asDateTime(json['time']);
    if (ts == null) return null;
    final bytes =
        asBigInt(json['value']) ??
        asBigInt(json['bytes_total']) ??
        asBigInt(json['total_bytes']) ??
        BigInt.zero;
    return TrafficSeriesPoint(timestamp: ts, bytes: bytes);
  }
}
