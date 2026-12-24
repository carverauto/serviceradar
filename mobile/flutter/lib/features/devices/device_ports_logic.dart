import '../../core/models/alert.dart';
import '../../core/models/device.dart';
import '../../core/network/serviceradar_api.dart';
import '../../core/queries/query_builder.dart';
import 'device_models.dart';

/// Partitions and highlights ports on a device:
/// - Up ports first
/// - "Ports that matter" highlighted (inventory neighbor, class e.g. WAN,
///   starred, or solid block of >=12 adjacent down ports)
/// - Remaining down ports collected quietly (never red)
ClassifiedPortsSummary classifyPorts(
  List<InterfaceRecord> ports, {
  Set<String> neighborUids = const <String>{},
  Set<String> starredUids = const <String>{},
  Map<String, String> portClasses = const <String, String>{},
  Map<String, String> portNeighbors = const <String, String>{},
  Map<String, DateTime> noticedAtByUid = const <String, DateTime>{},
}) {
  final sorted = List<InterfaceRecord>.of(ports)
    ..sort((a, b) {
      final ia = a.ifIndex ?? 0;
      final ib = b.ifIndex ?? 0;
      if (ia != ib) return ia.compareTo(ib);
      return (a.ifName ?? '').compareTo(b.ifName ?? '');
    });

  // Detect solid blocks of >= 12 adjacent down ports (by sorted ifIndex order).
  final blockDownIndices = <int>{};
  var runStart = -1;
  for (var i = 0; i <= sorted.length; i++) {
    final isDown = i < sorted.length && !sorted[i].isOperUp;
    if (isDown && runStart == -1) {
      runStart = i;
    } else if (!isDown && runStart != -1) {
      final runLen = i - runStart;
      if (runLen >= 12) {
        for (var j = runStart; j < i; j++) {
          blockDownIndices.add(j);
        }
      }
      runStart = -1;
    }
  }

  final up = <ClassifiedPort>[];
  final importantDown = <ClassifiedPort>[];
  final quietDown = <ClassifiedPort>[];

  for (var i = 0; i < sorted.length; i++) {
    final port = sorted[i];
    final reasons = <PortImportanceReason>[];
    final neighborName = portNeighbors[port.interfaceUid];
    final portClass =
        portClasses[port.interfaceUid] ??
        (port.interfaceKind?.trim().isNotEmpty == true
            ? port.interfaceKind!.trim()
            : null);

    if (neighborUids.contains(port.interfaceUid) ||
        (neighborName != null && neighborName.isNotEmpty)) {
      reasons.add(PortImportanceReason.neighbor);
    }
    if (portClass != null && portClass.isNotEmpty) {
      final lower = portClass.toLowerCase();
      if (lower == 'wan' ||
          lower == 'uplink' ||
          lower == 'trunk' ||
          portClasses.containsKey(port.interfaceUid)) {
        reasons.add(PortImportanceReason.portClass);
      }
    }
    if (port.favorited || starredUids.contains(port.interfaceUid)) {
      reasons.add(PortImportanceReason.starred);
    }
    if (blockDownIndices.contains(i)) {
      reasons.add(PortImportanceReason.downBlock);
    }

    final classified = ClassifiedPort(
      port: port,
      reasons: List<PortImportanceReason>.unmodifiable(reasons),
      neighborName: neighborName,
      portClass: portClass,
      noticedAt: noticedAtByUid[port.interfaceUid],
    );

    if (port.isOperUp) {
      up.add(classified);
    } else if (reasons.isNotEmpty) {
      importantDown.add(classified);
    } else {
      quietDown.add(classified);
    }
  }

  return ClassifiedPortsSummary(
    upPorts: List<ClassifiedPort>.unmodifiable(up),
    importantDownPorts: List<ClassifiedPort>.unmodifiable(importantDown),
    quietDownPorts: List<ClassifiedPort>.unmodifiable(quietDown),
  );
}

/// Formats a timestamp cleanly as `HH:mm` or `d MMM HH:mm` for `"noticed at"`.
String formatNoticedAt(DateTime timestamp, {DateTime? now}) {
  final utc = timestamp.toUtc();
  final ref = (now ?? DateTime.now()).toUtc();
  final hh = utc.hour.toString().padLeft(2, '0');
  final mm = utc.minute.toString().padLeft(2, '0');
  if (utc.year == ref.year && utc.month == ref.month && utc.day == ref.day) {
    return '$hh:$mm';
  }
  const months = <String>[
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return '${utc.day} ${months[utc.month - 1]} $hh:$mm';
}

/// Formats link speed in human-readable units.
String? formatLinkSpeed(BigInt? speedBps) {
  if (speedBps == null || speedBps <= BigInt.zero) return null;
  final bps = speedBps.toDouble();
  if (bps >= 1e9) {
    return '${(bps / 1e9).toStringAsFixed(bps % 1e9 == 0 ? 0 : 1)} Gbps';
  }
  if (bps >= 1e6) return '${(bps / 1e6).toStringAsFixed(0)} Mbps';
  if (bps >= 1e3) return '${(bps / 1e3).toStringAsFixed(0)} kbps';
  return '${speedBps.toString()} bps';
}

/// Data source contract for the Devices Scale screens.
abstract interface class DevicesDataSource {
  Future<DeviceFleetSnapshot> loadFleet({required DateTime now});
  Future<List<DeviceRecord>> searchDevices(
    String query, {
    int limit = maxVisibleDeviceRows,
  });
  Future<DeviceDetailData> loadDeviceDetail(String deviceUid);
  Future<List<PortSeriesPoint>> loadPortSeries(
    String deviceUid,
    String interfaceUid, {
    required PortTimeRange range,
  });
}

/// Production SRQL-backed [DevicesDataSource] using [SrqlQueryBuilder].
class SrqlDevicesDataSource implements DevicesDataSource {
  SrqlDevicesDataSource({
    required this.api,
    required this.baseUri,
    required this.accessToken,
  });

  final ServiceRadarApi api;
  final Uri baseUri;
  final String accessToken;

  @override
  Future<DeviceFleetSnapshot> loadFleet({required DateTime now}) async {
    final offlineResult = await api.runSrqlQuery(
      baseUri: baseUri,
      accessToken: accessToken,
      query: SrqlQueryBuilder.devicesOfflineScale(
        now: now,
        limit: maxVisibleDeviceRows,
      ),
    );
    final onlineResult = await api.runSrqlQuery(
      baseUri: baseUri,
      accessToken: accessToken,
      query: SrqlQueryBuilder.devicesOnlineScale(limit: maxVisibleDeviceRows),
    );
    final staleResult = await api.runSrqlQuery(
      baseUri: baseUri,
      accessToken: accessToken,
      query: SrqlQueryBuilder.devicesNotSeenOver30Days(
        now: now,
        limit: maxVisibleDeviceRows,
      ),
    );
    final merged = <String, DeviceRecord>{};
    for (final row in <Map<String, Object?>>[
      ...offlineResult.results,
      ...onlineResult.results,
      ...staleResult.results,
    ]) {
      final device = DeviceRecord.fromJson(row);
      if (device.uid.isNotEmpty) {
        merged[device.uid] = device;
      }
    }
    return buildFleetSnapshot(merged.values.toList(growable: false), now: now);
  }

  @override
  Future<List<DeviceRecord>> searchDevices(
    String query, {
    int limit = maxVisibleDeviceRows,
  }) async {
    final clamped = limit.clamp(1, maxVisibleDeviceRows);
    final result = await api.runSrqlQuery(
      baseUri: baseUri,
      accessToken: accessToken,
      query: SrqlQueryBuilder.devicesSearch(query, limit: clamped),
    );
    return result.results
        .map(DeviceRecord.fromJson)
        .take(clamped)
        .toList(growable: false);
  }

  @override
  Future<DeviceDetailData> loadDeviceDetail(String deviceUid) async {
    final detailResult = await api.runSrqlQuery(
      baseUri: baseUri,
      accessToken: accessToken,
      query: SrqlQueryBuilder.deviceDetail(deviceUid),
    );
    final alertsResult = await api.runSrqlQuery(
      baseUri: baseUri,
      accessToken: accessToken,
      query: SrqlQueryBuilder.openAlertsOfDevice(deviceUid),
    );
    final historyResult = await api.runSrqlQuery(
      baseUri: baseUri,
      accessToken: accessToken,
      query: SrqlQueryBuilder.deviceAvailabilityHistory(deviceUid),
    );
    final portsResult = await api.runSrqlQuery(
      baseUri: baseUri,
      accessToken: accessToken,
      query: SrqlQueryBuilder.deviceInterfaces(deviceUid),
    );

    final device = detailResult.results.isNotEmpty
        ? DeviceRecord.fromJson(detailResult.results.first)
        : DeviceRecord(uid: deviceUid);

    final history = <DeviceAvailabilityEvent>[];
    for (final row in historyResult.results) {
      final rawTime = row['changed_at'] ?? row['timestamp'];
      final dt = rawTime is String ? DateTime.tryParse(rawTime) : null;
      if (dt == null) continue;
      final state = row['availability']?.toString().toLowerCase();
      history.add(
        DeviceAvailabilityEvent(
          changedAt: dt,
          available: state == 'available' || state == 'online',
          reason: row['reason']?.toString(),
        ),
      );
    }

    return DeviceDetailData(
      device: device,
      openAlerts: alertsResult.results
          .map(AlertRecord.fromJson)
          .toList(growable: false),
      availabilityHistory: history,
      ports: portsResult.results
          .map(InterfaceRecord.fromJson)
          .toList(growable: false),
    );
  }

  @override
  Future<List<PortSeriesPoint>> loadPortSeries(
    String deviceUid,
    String interfaceUid, {
    required PortTimeRange range,
  }) async {
    final timeToken = switch (range) {
      PortTimeRange.last1h => 'last_1h',
      PortTimeRange.last6h => 'last_6h',
      PortTimeRange.last24h => 'last_24h',
      PortTimeRange.last7d => 'last_7d',
    };
    final result = await api.runSrqlQuery(
      baseUri: baseUri,
      accessToken: accessToken,
      query: SrqlQueryBuilder.deviceMetricSeries(
        deviceUid,
        metricType: 'interface',
        metricName: 'bps:$interfaceUid',
        time: timeToken,
      ),
    );
    final points = <PortSeriesPoint>[];
    for (final row in result.results) {
      final rawTs = row['timestamp'] ?? row['bucket'];
      final ts = rawTs is String ? DateTime.tryParse(rawTs) : null;
      if (ts == null) continue;
      final inVal = (row['in_bps'] as num?)?.toDouble() ?? 0;
      final outVal = (row['out_bps'] as num?)?.toDouble() ?? 0;
      points.add(PortSeriesPoint(timestamp: ts, inBps: inVal, outBps: outVal));
    }
    return points;
  }
}
