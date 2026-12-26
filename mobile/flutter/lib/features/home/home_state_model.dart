import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/widgets/shift_state_field.dart';

/// Priority-ordered verdict states for Home Variant A.
///
/// Priority order:
/// 1. No devices/alerts permission -> [guard]
/// 2. Offline or stale (>10 min old) -> [stale] (NEVER green)
/// 3. Unacknowledged critical/emergency alert within last 24h -> [critical]
/// 4. Acknowledged critical/emergency alert within last 24h -> [criticalAck]
/// 5. Small fault / warning / older (>24h) unacked alert -> [warning]
/// 6. All healthy -> [calm]
enum HomeVerdictKind { critical, criticalAck, warning, calm, stale, guard }

/// Aggregate counts displayed in the two 3-up overview grids on Home.
class HomeCounts {
  const HomeCounts({
    this.devicesTotal = 0,
    this.devicesOnline = 0,
    this.devicesOffline = 0,
    this.camerasTotal = 0,
    this.camerasOnline = 0,
    this.servicesTotal = 0,
    this.servicesUp = 0,
    this.requestsTotal = 0,
    this.requestsFailed = 0,
    this.riskHighCount = 0,
    this.eventsLast12h = 0,
  });

  final int devicesTotal;
  final int devicesOnline;
  final int devicesOffline;
  final int camerasTotal;
  final int camerasOnline;
  final int servicesTotal;
  final int servicesUp;
  final int requestsTotal;
  final int requestsFailed;
  final int riskHighCount;
  final int eventsLast12h;

  int get servicesDown => (servicesTotal - servicesUp).clamp(0, servicesTotal);
  int get camerasOffline =>
      (camerasTotal - camerasOnline).clamp(0, camerasTotal);
}

/// Recent operational event rendered in the last-12h list on Home.
class HomeEventItem {
  const HomeEventItem({
    required this.id,
    required this.title,
    required this.timestamp,
    this.source,
    this.severity = AlertSeverity.info,
    this.deviceUid,
    this.deviceHostname,
    this.raw = const <String, Object?>{},
  });

  final String id;
  final String title;
  final DateTime timestamp;
  final String? source;
  final AlertSeverity severity;
  final String? deviceUid;
  final String? deviceHostname;
  final Map<String, Object?> raw;

  /// Human-readable device or source label without dumping a raw `sr:<uuid>`.
  String? get displaySource {
    final label = formatDisplayDeviceLabel(
      hostname: deviceHostname,
      displayName: source,
      deviceUid: deviceUid,
      fallback: '',
    );
    return label.isEmpty ? null : label;
  }
}

/// Status bucket along a 24-hour aligned lane.
enum LaneSegmentStatus { ok, warning, critical, unknown }

/// Hourly traffic rate summary rendered above the 24-hour status lanes.
class HomeTrafficSummary {
  const HomeTrafficSummary({
    required this.headline,
    required this.value,
    required this.unit,
    required this.points,
    this.topSenderLabel,
    this.referenceLabel,
  });

  final String headline;
  final String value;
  final String unit;

  /// Evenly spaced hourly rates in bit/s spanning `[now - 24h, now]`.
  final List<double> points;
  final String? topSenderLabel;
  final String? referenceLabel;
}

/// One 24-hour lane (e.g., Alerts, Devices, Services) in [OneDayLanes].
class OneDayLaneData {
  const OneDayLaneData({
    required this.label,
    required this.summary,
    required this.segments,
  });

  final String label;
  final String summary;

  /// Evenly spaced buckets spanning `[now - 24h, now]`.
  final List<LaneSegmentStatus> segments;
}

/// Computed Home verdict driving the [ShiftStateField] header and actions.
class HomeVerdict {
  const HomeVerdict({
    required this.kind,
    required this.headline,
    this.fieldState,
    this.subtitle,
    this.meta,
    this.primaryActionLabel,
    this.secondaryActionLabel,
    this.primaryAlert,
    this.activeCriticalCount = 0,
    this.acknowledgedCriticalCount = 0,
  });

  final HomeVerdictKind kind;
  final ShiftFieldState? fieldState;
  final String headline;
  final String? subtitle;
  final String? meta;
  final String? primaryActionLabel;
  final String? secondaryActionLabel;
  final AlertRecord? primaryAlert;
  final int activeCriticalCount;
  final int acknowledgedCriticalCount;

  bool get isCritical => kind == HomeVerdictKind.critical;
  bool get isCriticalAck => kind == HomeVerdictKind.criticalAck;
  bool get isOutage => isCritical || isCriticalAck;
  bool get isStale => kind == HomeVerdictKind.stale;
  bool get isGuard => kind == HomeVerdictKind.guard;
}

/// Maximum age before cached Home data is considered stale.
const Duration homeStaleThreshold = Duration(minutes: 10);

/// Formats a timestamp as device-local `HH:mm`.
String formatShortTime(DateTime timestamp) {
  final local = timestamp.toLocal();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}

/// Computes the Home Variant A verdict following owner decision A7:
/// - Critical/emergency alerts strictly older than 24 hours do NOT keep Home red.
/// - Offline or stale (>10 minutes) state NEVER renders as green/calm.
/// - Green/calm requires a successful fetch: a failed refresh ([error]) or a
///   cold load with no [lastUpdatedAt] renders as stale instead.
/// - Users without devices or alerts permission see the Guard view.
HomeVerdict computeHomeState({
  required List<AlertRecord> alerts,
  required HomeCounts counts,
  required DateTime now,
  DateTime? lastUpdatedAt,
  bool isOffline = false,
  String? error,
  bool canViewDevices = true,
  bool canViewAlerts = true,
}) {
  final utcNow = now.toUtc();

  // 6. Guard view when the user has neither devices nor alerts permission.
  if (!canViewDevices && !canViewAlerts) {
    return const HomeVerdict(
      kind: HomeVerdictKind.guard,
      headline: 'Limited access',
      subtitle: 'Your account does not have permission to view devices or alerts on this server.',
    );
  }

  // 5. Offline or stale (>10 min): hatched edge, NEVER green.
  final isStaleByAge =
      lastUpdatedAt != null &&
      utcNow.difference(lastUpdatedAt.toUtc()) > homeStaleThreshold;
  if (isOffline || isStaleByAge) {
    final stamp = lastUpdatedAt != null ? formatShortTime(lastUpdatedAt) : null;
    return HomeVerdict(
      kind: HomeVerdictKind.stale,
      fieldState: ShiftFieldState.stale,
      headline: isOffline ? 'No connection' : 'Saved view',
      subtitle: isOffline
          ? 'Showing the last information saved on this device.'
          : 'Live updates have paused for more than 10 minutes.',
      meta: stamp != null ? 'as of $stamp' : null,
      primaryActionLabel: 'Try again',
      secondaryActionLabel: canViewAlerts ? 'Alerts' : null,
    );
  }

  final openAlerts = [
    for (final a in alerts)
      if (a.isOpen) a,
  ]..sort((a, b) => a.severity.compareTo(b.severity));

  // 1. Unacknowledged, unsnoozed critical/emergency alert within last 24 hours.
  final redAlerts = [
    for (final a in openAlerts)
      if (a.triggersHomeRed(utcNow)) a,
  ];
  if (redAlerts.isNotEmpty) {
    final primary = redAlerts.first;
    final count = redAlerts.length;
    final subtitle = count == 1
        ? primary.title
        : '$count critical alerts in the last 24 hours';
    return HomeVerdict(
      kind: HomeVerdictKind.critical,
      fieldState: ShiftFieldState.critical,
      headline: count == 1 ? 'Critical alert' : '$count critical alerts',
      subtitle: subtitle,
      meta: primary.triggeredAt != null
          ? 'Since ${formatShortTime(primary.triggeredAt!)}'
          : null,
      primaryActionLabel: 'Acknowledge',
      secondaryActionLabel: 'Open',
      primaryAlert: primary,
      activeCriticalCount: count,
    );
  }

  // 2. Acknowledged (unsnoozed) critical/emergency alert within last 24 hours.
  final ackCriticalAlerts = [
    for (final a in openAlerts)
      if (a.status == AlertStatus.acknowledged &&
          a.severity.isHighPriority &&
          !a.isSnoozedAt(utcNow) &&
          !a.isOlderThan24Hours(utcNow))
        a,
  ];
  if (ackCriticalAlerts.isNotEmpty) {
    final primary = ackCriticalAlerts.first;
    final count = ackCriticalAlerts.length;
    return HomeVerdict(
      kind: HomeVerdictKind.criticalAck,
      fieldState: ShiftFieldState.criticalAck,
      headline: count == 1
          ? 'Acknowledged outage'
          : '$count acknowledged critical alerts',
      subtitle: count == 1 ? primary.title : 'Being worked on by the team',
      meta: primary.acknowledgedAt != null
          ? 'Acknowledged ${formatShortTime(primary.acknowledgedAt!)}'
          : null,
      primaryActionLabel: 'Open',
      secondaryActionLabel: 'Snooze',
      primaryAlert: primary,
      acknowledgedCriticalCount: count,
    );
  }

  // 3. Small fault / warning / older (>24h) unacked alert.
  final warningAlerts = [
    for (final a in openAlerts)
      if (!a.isSnoozedAt(utcNow) &&
          (a.severity == AlertSeverity.warning ||
              (a.severity.isHighPriority &&
                  a.status.isUnacknowledgedOpen &&
                  a.isOlderThan24Hours(utcNow))))
        a,
  ];
  final hasOlderCritical = warningAlerts.any(
    (a) => a.severity.isHighPriority && a.isOlderThan24Hours(utcNow),
  );
  final hasSmallFault =
      warningAlerts.isNotEmpty ||
      counts.devicesOffline > 0 ||
      counts.servicesDown > 0 ||
      counts.camerasOffline > 0;

  if (hasSmallFault) {
    final headline = hasOlderCritical
        ? 'Needs review'
        : warningAlerts.isNotEmpty
        ? (warningAlerts.length == 1
              ? '1 warning alert'
              : '${warningAlerts.length} warning alerts')
        : counts.devicesOffline > 0
        ? (counts.devicesOffline == 1
              ? '1 device offline'
              : '${counts.devicesOffline} devices offline')
        : counts.servicesDown > 0
        ? (counts.servicesDown == 1
              ? '1 service down'
              : '${counts.servicesDown} services down')
        : counts.camerasOffline == 1
        ? '1 camera offline'
        : '${counts.camerasOffline} cameras offline';

    final subtitle = hasOlderCritical
        ? 'Older critical alert remains open from more than 24 hours ago.'
        : warningAlerts.isNotEmpty
        ? warningAlerts.first.title
        : 'Everything else is reachable.';

    return HomeVerdict(
      kind: HomeVerdictKind.warning,
      fieldState: ShiftFieldState.warning,
      headline: headline,
      subtitle: subtitle,
      meta: lastUpdatedAt != null
          ? 'Updated ${formatShortTime(lastUpdatedAt)}'
          : null,
      primaryActionLabel: canViewAlerts ? 'Open' : 'Devices',
      secondaryActionLabel: 'Refresh',
      primaryAlert: warningAlerts.isNotEmpty ? warningAlerts.first : null,
    );
  }

  if (error != null || lastUpdatedAt == null) {
    return HomeVerdict(
      kind: HomeVerdictKind.stale,
      fieldState: ShiftFieldState.stale,
      headline: error != null ? 'Could not refresh' : 'Checking status',
      subtitle: error ?? 'Loading the latest status from the server.',
      meta: lastUpdatedAt != null
          ? 'as of ${formatShortTime(lastUpdatedAt)}'
          : null,
      primaryActionLabel: 'Try again',
      secondaryActionLabel: canViewAlerts ? 'Alerts' : null,
    );
  }

  // 4. All healthy.
  final openCount = openAlerts.length;
  return HomeVerdict(
    kind: HomeVerdictKind.calm,
    fieldState: ShiftFieldState.calm,
    headline: 'All reachable',
    subtitle: openCount == 0
        ? 'No open alerts.'
        : openCount == 1
        ? '1 open alert, none urgent.'
        : '$openCount open alerts, none urgent.',
    meta: 'Updated ${formatShortTime(lastUpdatedAt)}',
    primaryActionLabel: canViewAlerts ? 'Alerts' : 'Devices',
    secondaryActionLabel: 'Explore',
  );
}
