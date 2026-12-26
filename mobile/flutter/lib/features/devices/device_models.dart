import 'package:flutter/foundation.dart';

import '../../core/models/alert.dart';
import '../../core/models/device.dart';
import '../../core/models/json_helpers.dart';
import '../../core/queries/query_builder.dart';

export 'device_ports_logic.dart';

/// Threshold separating small flat fleets from large grouped fleets.
const int smallFleetMaxDevices = 25;

/// Hard cap for rendered device rows on mobile.
const int maxVisibleDeviceRows = maxDevicesScaleRows;

/// Grouping dimensions for large fleets (worst-first order).
enum DeviceGroupBy {
  type('Type'),
  network('Network'),
  vendor('Vendor'),
  site('Site');

  const DeviceGroupBy(this.label);
  final String label;
}

/// Reason a switch/router port is highlighted as a "port that matters".
enum PortImportanceReason {
  neighbor('Neighbor'),
  portClass('WAN'),
  starred('Starred'),
  downBlock('12+ down block');

  const PortImportanceReason(this.label);
  final String label;
}

/// Time range choices for port traffic charts.
enum PortTimeRange {
  last1h('1h', Duration(hours: 1)),
  last6h('6h', Duration(hours: 6)),
  last24h('24h', Duration(hours: 24)),
  last7d('7d', Duration(days: 7));

  const PortTimeRange(this.label, this.duration);
  final String label;
  final Duration duration;
}

/// Direction toggle for port traffic charts.
enum PortDirection {
  both('Both'),
  inbound('In'),
  outbound('Out');

  const PortDirection(this.label);
  final String label;
}

/// Single availability transition entry on a device detail timeline.
@immutable
class DeviceAvailabilityEvent {
  const DeviceAvailabilityEvent({
    required this.changedAt,
    required this.available,
  });

  final DateTime changedAt;
  final bool available;
}

/// Single reply-time or agent health measure on a device detail screen.
@immutable
class DeviceMeasure {
  const DeviceMeasure({
    required this.label,
    required this.value,
    this.unit,
    this.samples = const <double>[],
  });

  final String label;
  final String value;
  final String? unit;
  final List<double> samples;
}

/// Single throughput sample for a port chart.
@immutable
class PortSeriesPoint {
  const PortSeriesPoint({
    required this.timestamp,
    required this.inBps,
    required this.outBps,
  });

  final DateTime timestamp;
  final double inBps;
  final double outBps;
}

/// Annotated port entry produced by [classifyPorts].
@immutable
class ClassifiedPort {
  const ClassifiedPort({
    required this.port,
    this.reasons = const <PortImportanceReason>[],
    this.neighborName,
    this.portClass,
    this.noticedAt,
  });

  final InterfaceRecord port;
  final List<PortImportanceReason> reasons;
  final String? neighborName;
  final String? portClass;
  final DateTime? noticedAt;

  bool get isUp => port.isOperUp;
  bool get isImportant => reasons.isNotEmpty;
  bool get isQuietDown => !port.isOperUp && reasons.isEmpty;

  String get displayName {
    final name = port.ifName?.trim();
    if (name != null && name.isNotEmpty) return name;
    if (port.ifIndex != null) return 'Port ${port.ifIndex}';
    return port.interfaceUid;
  }

  DateTime? get effectiveNoticedAt =>
      noticedAt ?? port.operStatusChangedAt ?? port.timestamp;
}

/// Partitioned view of a device's ports.
@immutable
class ClassifiedPortsSummary {
  const ClassifiedPortsSummary({
    required this.upPorts,
    required this.importantDownPorts,
    required this.quietDownPorts,
  });

  final List<ClassifiedPort> upPorts;
  final List<ClassifiedPort> importantDownPorts;
  final List<ClassifiedPort> quietDownPorts;

  int get totalCount =>
      upPorts.length + importantDownPorts.length + quietDownPorts.length;
}

/// Summary counts for a single device group (worst-first sorted).
@immutable
class DeviceGroupSummary {
  const DeviceGroupSummary({
    required this.id,
    required this.label,
    required this.groupBy,
    required this.totalCount,
    required this.offlineCount,
    required this.onlineCount,
    required this.notSeen30dCount,
    required this.unknownCount,
    required this.fraction,
    this.devices = const <DeviceRecord>[],
    this.rawKeys = const <String>[],
  });

  final String id;
  final String label;
  final DeviceGroupBy groupBy;
  final int totalCount;
  final int offlineCount;
  final int onlineCount;
  final int notSeen30dCount;
  final int unknownCount;
  final double fraction;
  final List<DeviceRecord> devices;
  final List<String> rawKeys;

  Map<String, Object?> toCacheJson() => <String, Object?>{
    'id': id,
    'label': label,
    'group_by': groupBy.name,
    'total_count': totalCount,
    'offline_count': offlineCount,
    'online_count': onlineCount,
    'not_seen_30d_count': notSeen30dCount,
    'unknown_count': unknownCount,
    'fraction': fraction,
    if (rawKeys.isNotEmpty) 'raw_keys': rawKeys,
  };

  static DeviceGroupSummary? fromCacheJson(Map<String, Object?> json) {
    final id = asString(json['id']);
    final label = asString(json['label']);
    final groupByName = asString(json['group_by']);
    final totalCount = asInt(json['total_count']);
    final offlineCount = asInt(json['offline_count']);
    final onlineCount = asInt(json['online_count']);
    final notSeen30dCount = asInt(json['not_seen_30d_count']);
    final unknownCount = asInt(json['unknown_count']);
    final fraction = asDouble(json['fraction']);
    if (id == null ||
        label == null ||
        groupByName == null ||
        totalCount == null ||
        offlineCount == null ||
        onlineCount == null ||
        notSeen30dCount == null ||
        unknownCount == null ||
        fraction == null) {
      return null;
    }
    DeviceGroupBy? groupBy;
    for (final candidate in DeviceGroupBy.values) {
      if (candidate.name == groupByName) {
        groupBy = candidate;
        break;
      }
    }
    if (groupBy == null) return null;
    return DeviceGroupSummary(
      id: id,
      label: label,
      groupBy: groupBy,
      totalCount: totalCount,
      offlineCount: offlineCount,
      onlineCount: onlineCount,
      notSeen30dCount: notSeen30dCount,
      unknownCount: unknownCount,
      fraction: fraction,
      rawKeys: asStringList(json['raw_keys']),
    );
  }
}

/// Formats an integer count with thousands separators (e.g. `1,000`, `50,000`).
String formatDeviceCount(int value) {
  final isNegative = value < 0;
  final digits = value.abs().toString();
  final buffer = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) {
      buffer.write(',');
    }
    buffer.write(digits[i]);
  }
  return isNegative ? '-${buffer.toString()}' : buffer.toString();
}

/// Fleet-level aggregate rendered by `DevicesScreen`.
@immutable
class DeviceFleetSnapshot {
  const DeviceFleetSnapshot({
    required this.totalCount,
    required this.offlineCount,
    required this.onlineCount,
    required this.notSeen30dCount,
    required this.unknownCount,
    required this.wentOffline24h,
    required this.hasSiteTags,
    required this.devices,
    this.asOf,
    this.serverTotalOverride,
    this.serverGroups = const <DeviceGroupBy, List<DeviceGroupSummary>>{},
  });

  final int totalCount;
  final int offlineCount;
  final int onlineCount;
  final int notSeen30dCount;
  final int unknownCount;

  /// Exactly 24 hourly buckets (oldest -> newest) computed from
  /// `availability_changed_at`, never `last_seen`.
  final List<int> wentOffline24h;
  final bool hasSiteTags;
  final List<DeviceRecord> devices;
  final DateTime? asOf;
  final int? serverTotalOverride;

  /// Optional server-aggregated group summaries keyed by dimension.
  /// When present and non-empty for a dimension, `DevicesScreen` renders these
  /// true fleet counts instead of counting only the loaded sample rows.
  final Map<DeviceGroupBy, List<DeviceGroupSummary>> serverGroups;

  bool get isSmallFleet => totalCount <= smallFleetMaxDevices;

  String get primaryHeadline {
    if (offlineCount > 0) {
      return '${formatDeviceCount(offlineCount)} offline';
    }
    if (onlineCount > 0) {
      return 'All ${formatDeviceCount(onlineCount)} devices are online';
    }
    if (totalCount > 0) {
      return '${formatDeviceCount(totalCount)} devices';
    }
    return 'No devices yet';
  }

  static const int _maxCachedDevices = 200;

  Map<String, Object?> toCacheJson() => <String, Object?>{
    'total_count': totalCount,
    'offline_count': offlineCount,
    'online_count': onlineCount,
    'not_seen_30d_count': notSeen30dCount,
    'unknown_count': unknownCount,
    'went_offline_24h': wentOffline24h,
    'has_site_tags': hasSiteTags,
    if (asOf != null) 'as_of': asOf!.toUtc().toIso8601String(),
    if (serverTotalOverride != null)
      'server_total_override': serverTotalOverride,
    if (serverGroups.isNotEmpty)
      'server_groups': <String, Object?>{
        for (final entry in serverGroups.entries)
          entry.key.name: entry.value
              .map((g) => g.toCacheJson())
              .toList(growable: false),
      },
    if (devices.isNotEmpty)
      'devices': devices
          .take(_maxCachedDevices)
          .map((d) => d.toCacheJson())
          .toList(growable: false),
  };

  static DeviceFleetSnapshot? fromCacheJson(Map<String, Object?> json) {
    final totalCount = asInt(json['total_count']);
    final offlineCount = asInt(json['offline_count']);
    final onlineCount = asInt(json['online_count']);
    final notSeen30dCount = asInt(json['not_seen_30d_count']);
    final unknownCount = asInt(json['unknown_count']);
    final hasSiteTags = asBool(json['has_site_tags']);
    if (totalCount == null ||
        offlineCount == null ||
        onlineCount == null ||
        notSeen30dCount == null ||
        unknownCount == null ||
        hasSiteTags == null) {
      return null;
    }

    final rawBuckets = json['went_offline_24h'];
    if (rawBuckets is! List || rawBuckets.length != 24) return null;
    final wentOffline24h = <int>[];
    for (final entry in rawBuckets) {
      final count = asInt(entry);
      if (count == null) return null;
      wentOffline24h.add(count);
    }

    final serverGroups = <DeviceGroupBy, List<DeviceGroupSummary>>{};
    final rawServerGroups = json['server_groups'];
    if (rawServerGroups != null) {
      final groupsMap = asJsonMap(rawServerGroups);
      if (groupsMap == null) return null;
      for (final entry in groupsMap.entries) {
        DeviceGroupBy? groupBy;
        for (final candidate in DeviceGroupBy.values) {
          if (candidate.name == entry.key) {
            groupBy = candidate;
            break;
          }
        }
        if (groupBy == null) continue;
        final rawList = entry.value;
        if (rawList is! List) return null;
        final parsed = <DeviceGroupSummary>[];
        for (final item in rawList) {
          final itemMap = asJsonMap(item);
          if (itemMap == null) continue;
          final summary = DeviceGroupSummary.fromCacheJson(itemMap);
          if (summary != null) parsed.add(summary);
        }
        if (parsed.isNotEmpty) {
          serverGroups[groupBy] = List<DeviceGroupSummary>.unmodifiable(parsed);
        }
      }
    }

    final devices = <DeviceRecord>[];
    final rawDevices = json['devices'];
    if (rawDevices != null) {
      if (rawDevices is! List) return null;
      for (final item in rawDevices) {
        if (devices.length >= _maxCachedDevices) break;
        final itemMap = asJsonMap(item);
        if (itemMap == null) continue;
        final device = DeviceRecord.fromJson(itemMap);
        if (device.uid.isNotEmpty) devices.add(device);
      }
    }

    return DeviceFleetSnapshot(
      totalCount: totalCount,
      offlineCount: offlineCount,
      onlineCount: onlineCount,
      notSeen30dCount: notSeen30dCount,
      unknownCount: unknownCount,
      wentOffline24h: List<int>.unmodifiable(wentOffline24h),
      hasSiteTags: hasSiteTags,
      devices: List<DeviceRecord>.unmodifiable(devices),
      asOf: asDateTime(json['as_of']),
      serverTotalOverride: asInt(json['server_total_override']),
      serverGroups: Map<DeviceGroupBy, List<DeviceGroupSummary>>.unmodifiable(
        serverGroups,
      ),
    );
  }
}

/// Full detail bundle for `DeviceDetailScreen`.
@immutable
class DeviceDetailData {
  const DeviceDetailData({
    required this.device,
    this.openAlerts = const <AlertRecord>[],
    this.availabilityHistory = const <DeviceAvailabilityEvent>[],
    this.measures = const <DeviceMeasure>[],
    this.ports = const <InterfaceRecord>[],
    this.neighborUids = const <String>{},
    this.starredPortUids = const <String>{},
    this.portClasses = const <String, String>{},
    this.portNeighbors = const <String, String>{},
  });

  final DeviceRecord device;
  final List<AlertRecord> openAlerts;
  final List<DeviceAvailabilityEvent> availabilityHistory;
  final List<DeviceMeasure> measures;
  final List<InterfaceRecord> ports;
  final Set<String> neighborUids;
  final Set<String> starredPortUids;
  final Map<String, String> portClasses;
  final Map<String, String> portNeighbors;
}

/// Classifies presence of [device] using `availability_changed_at` for the
/// 30-day rule (never treating stale >30d devices as active red offline).
DevicePresence effectiveDevicePresence(DeviceRecord device, DateTime now) {
  final cutoff = now.toUtc().subtract(const Duration(days: 30));
  final state = device.availabilityState?.trim().toLowerCase();
  final isDown =
      state == 'unavailable' ||
      state == 'offline' ||
      (state == null && device.isAvailable == false);
  final isUp =
      state == 'available' ||
      state == 'online' ||
      (state == null && device.isAvailable == true);

  if (isDown) {
    final changed = device.availabilityChangedAt;
    if (changed != null && changed.toUtc().isBefore(cutoff)) {
      return DevicePresence.notSeenOver30Days;
    }
    return DevicePresence.offline;
  }
  if (isUp) {
    return DevicePresence.online;
  }
  final changed = device.availabilityChangedAt;
  if (changed != null && changed.toUtc().isBefore(cutoff)) {
    return DevicePresence.notSeenOver30Days;
  }
  return DevicePresence.unknown;
}

/// Builds a [DeviceFleetSnapshot] from [devices] at [now].
///
/// The 24-hour "went offline in 24 h" wave buckets strictly read
/// `availabilityChangedAt` and NEVER fall back to `lastSeen`.
DeviceFleetSnapshot buildFleetSnapshot(
  List<DeviceRecord> devices, {
  required DateTime now,
  int? serverTotalOverride,
}) {
  final utcNow = now.toUtc();
  final windowStart = utcNow.subtract(const Duration(hours: 24));
  final buckets = List<int>.filled(24, 0);

  var offline = 0;
  var online = 0;
  var stale30d = 0;
  var unknown = 0;
  var hasSites = false;

  for (final device in devices) {
    final site = device.site?.trim();
    if (site != null && site.isNotEmpty) {
      hasSites = true;
    }

    final presence = effectiveDevicePresence(device, utcNow);
    switch (presence) {
      case DevicePresence.offline:
        offline++;
      case DevicePresence.online:
        online++;
      case DevicePresence.notSeenOver30Days:
        stale30d++;
      case DevicePresence.unknown:
        unknown++;
    }

    // Strictly use availabilityChangedAt for the 24h went-offline chart.
    final changed = device.availabilityChangedAt?.toUtc();
    if (presence == DevicePresence.offline &&
        changed != null &&
        !changed.isBefore(windowStart) &&
        !changed.isAfter(utcNow)) {
      final elapsedHours = changed.difference(windowStart).inHours;
      final index = elapsedHours.clamp(0, 23);
      buckets[index]++;
    }
  }

  return DeviceFleetSnapshot(
    totalCount: serverTotalOverride ?? devices.length - stale30d,
    offlineCount: offline,
    onlineCount: online,
    notSeen30dCount: stale30d,
    unknownCount: unknown,
    wentOffline24h: List<int>.unmodifiable(buckets),
    hasSiteTags: hasSites,
    devices: List<DeviceRecord>.unmodifiable(devices),
    asOf: utcNow,
    serverTotalOverride: serverTotalOverride,
  );
}

/// Formats an IP address as its `/24` (IPv4) or `/64` (IPv6) prefix.
String networkPrefixFor(String? ip) {
  final trimmed = ip?.trim() ?? '';
  if (trimmed.isEmpty) return 'No address';

  if (trimmed.contains('.')) {
    final parts = trimmed.split('.');
    if (parts.length == 4) {
      return '${parts[0]}.${parts[1]}.${parts[2]}.0/24';
    }
  }
  if (trimmed.contains(':')) {
    final clean = trimmed.split('%').first;
    final halves = clean.split('::');
    final head = halves.first.isEmpty
        ? <String>[]
        : halves.first.split(':').where((p) => p.isNotEmpty).toList();
    final tail = halves.length > 1 && halves[1].isNotEmpty
        ? halves[1].split(':').where((p) => p.isNotEmpty).toList()
        : <String>[];
    final missing = (8 - head.length - tail.length).clamp(0, 8);
    final expanded = <String>[
      ...head,
      ...List<String>.filled(missing, '0'),
      ...tail,
    ];
    if (expanded.length >= 4) {
      return '${expanded.sublist(0, 4).join(':')}::/64';
    }
    return '$clean/64';
  }
  return trimmed;
}

/// Resolves a device vendor label from tags or model.
String vendorFor(DeviceRecord device) {
  final tagVendor = device.tags['vendor']?.trim();
  if (tagVendor != null && tagVendor.isNotEmpty) return tagVendor;
  final tagMfr = device.tags['manufacturer']?.trim();
  if (tagMfr != null && tagMfr.isNotEmpty) return tagMfr;
  final model = device.model?.trim();
  if (model != null && model.isNotEmpty) {
    return model.split(RegExp(r'\s+')).first;
  }
  return 'Unknown vendor';
}

/// Returns the grouping key for [device] along dimension [by].
String groupKeyFor(DeviceRecord device, DeviceGroupBy by) => switch (by) {
  DeviceGroupBy.type => device.kind.name,
  DeviceGroupBy.network => networkPrefixFor(device.ip),
  DeviceGroupBy.vendor => vendorFor(device),
  DeviceGroupBy.site =>
    (device.site != null && device.site!.trim().isNotEmpty)
        ? device.site!.trim()
        : 'Untagged',
};

/// Groups [devices] by [by], sorted worst-first (active offline desc, then
/// total desc, then label asc).
List<DeviceGroupSummary> groupDevices(
  List<DeviceRecord> devices,
  DeviceGroupBy by, {
  required DateTime now,
}) {
  final buckets = <String, List<DeviceRecord>>{};
  for (final device in devices) {
    final key = groupKeyFor(device, by);
    (buckets[key] ??= <DeviceRecord>[]).add(device);
  }

  final raw =
      <
        ({
          String key,
          List<DeviceRecord> items,
          int off,
          int on,
          int s30,
          int unk,
        })
      >[];
  var maxOffline = 0;
  var maxTotal = 1;

  for (final entry in buckets.entries) {
    var off = 0;
    var on = 0;
    var s30 = 0;
    var unk = 0;
    for (final d in entry.value) {
      switch (effectiveDevicePresence(d, now)) {
        case DevicePresence.offline:
          off++;
        case DevicePresence.online:
          on++;
        case DevicePresence.notSeenOver30Days:
          s30++;
        case DevicePresence.unknown:
          unk++;
      }
    }
    if (off > maxOffline) maxOffline = off;
    if (entry.value.length > maxTotal) maxTotal = entry.value.length;
    raw.add((
      key: entry.key,
      items: entry.value,
      off: off,
      on: on,
      s30: s30,
      unk: unk,
    ));
  }

  raw.sort((a, b) {
    final offCmp = b.off.compareTo(a.off);
    if (offCmp != 0) return offCmp;
    final totalCmp = b.items.length.compareTo(a.items.length);
    if (totalCmp != 0) return totalCmp;
    return a.key.toLowerCase().compareTo(b.key.toLowerCase());
  });

  final denom = maxOffline > 0 ? maxOffline : maxTotal;
  return raw
      .map(
        (g) => DeviceGroupSummary(
          id: g.key,
          label: g.key,
          groupBy: by,
          totalCount: g.items.length,
          offlineCount: g.off,
          onlineCount: g.on,
          notSeen30dCount: g.s30,
          unknownCount: g.unk,
          fraction: (g.off > 0 ? g.off : g.items.length) / denom,
          devices: List<DeviceRecord>.unmodifiable(
            sortDevicesOfflineFirst(g.items, now: now),
          ),
        ),
      )
      .toList(growable: false);
}

/// Sorts devices offline first, then unknown, then online by name asc, with
/// 30-day quiet entries last.
List<DeviceRecord> sortDevicesOfflineFirst(
  List<DeviceRecord> devices, {
  required DateTime now,
}) {
  int rank(DevicePresence p) => switch (p) {
    DevicePresence.offline => 0,
    DevicePresence.unknown => 1,
    DevicePresence.online => 2,
    DevicePresence.notSeenOver30Days => 3,
  };

  final sorted = List<DeviceRecord>.of(devices);
  sorted.sort((a, b) {
    final ra = rank(effectiveDevicePresence(a, now));
    final rb = rank(effectiveDevicePresence(b, now));
    if (ra != rb) return ra.compareTo(rb);
    return a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
  });
  return sorted;
}

/// Enforces the hard 100-row cap for rendered device lists.
List<DeviceRecord> capDeviceRows(List<DeviceRecord> devices) {
  if (devices.length <= maxVisibleDeviceRows) return devices;
  return devices.sublist(0, maxVisibleDeviceRows);
}

/// Filters [devices] by case-insensitive match against `hostname`, `name`, or
/// `ip`.
List<DeviceRecord> filterDevicesBySearch(
  List<DeviceRecord> devices,
  String query,
) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return devices;
  return devices
      .where((d) {
        final host = d.hostname?.toLowerCase() ?? '';
        final name = d.name?.toLowerCase() ?? '';
        final ip = d.ip?.toLowerCase() ?? '';
        return host.contains(needle) ||
            name.contains(needle) ||
            ip.contains(needle);
      })
      .toList(growable: false);
}
