import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/models/alert.dart';
import '../../core/models/device.dart';
import '../../core/models/json_helpers.dart';
import '../../core/models/srql_result.dart';
import '../../core/network/api_auth.dart';
import '../../core/network/http_transport.dart';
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
  Set<String> unstarredUids = const <String>{},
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

  final blockDownIndices = <int>{};
  var runStart = -1;
  void closeRun(int end) {
    if (runStart != -1 && end - runStart >= 12) {
      for (var j = runStart; j < end; j++) {
        blockDownIndices.add(j);
      }
    }
    runStart = -1;
  }

  for (var i = 0; i < sorted.length; i++) {
    final port = sorted[i];
    final index = port.ifIndex;
    if (index == null || !port.isUnexpectedlyDown) {
      closeRun(i);
      continue;
    }
    if (runStart != -1 && sorted[i - 1].ifIndex != index - 1) {
      closeRun(i);
    }
    if (runStart == -1) runStart = i;
  }
  closeRun(sorted.length);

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
      if (isImportantInterfaceKind(portClass) ||
          portClasses.containsKey(port.interfaceUid)) {
        reasons.add(PortImportanceReason.portClass);
      }
    }
    if (!unstarredUids.contains(port.interfaceUid) &&
        (port.favorited || starredUids.contains(port.interfaceUid))) {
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
abstract class DevicesDataSource {
  /// Optional cached fleet snapshot for instant tab-switch rendering.
  DeviceFleetSnapshot? get cachedFleet => null;

  /// Timestamp when [cachedFleet] was last fetched.
  DateTime? get cachedFleetAt => null;

  /// Notifies listeners when the cached fleet snapshot updates (for example
  /// after disk hydration or a background startup prefetch).
  ValueListenable<DeviceFleetSnapshot?>? get fleetListenable => null;

  Future<DeviceFleetSnapshot> loadFleet({required DateTime now});
  Future<List<DeviceRecord>> searchDevices(
    String query, {
    int limit = maxVisibleDeviceRows,
  });
  Future<DeviceDetailData> loadDeviceDetail(
    String deviceUid, {
    PortTimeRange range = PortTimeRange.last24h,
  });
  Future<List<DeviceMeasure>> loadDeviceMeasures(
    String deviceUid, {
    required PortTimeRange range,
  });
  Future<List<PortSeriesPoint>> loadPortSeries(
    String deviceUid,
    InterfaceRecord port, {
    required PortTimeRange range,
  });
}

/// Production SRQL-backed [DevicesDataSource] using [SrqlQueryBuilder].
///
/// Queries run independently in parallel so partial server limitations (such
/// as HTTP 400 on `availability_changed_at` or `network` grouping) degrade
/// gracefully without crashing the fleet or detail screens.
class SrqlDevicesDataSource implements DevicesDataSource {
  SrqlDevicesDataSource({
    required this.api,
    required this.baseUri,
    required this.auth,
    this.loadDiskCache,
    this.saveDiskCache,
    this.clearDiskCache,
  });

  final ServiceRadarApi api;
  final Uri baseUri;
  final ApiAuth auth;
  final Future<({Map<String, Object?> snapshot, DateTime cachedAt})?>
  Function()?
  loadDiskCache;
  final Future<void> Function(Map<String, Object?> snapshot, DateTime cachedAt)?
  saveDiskCache;
  final Future<void> Function()? clearDiskCache;

  Future<SrqlResult> _srql(String query) async {
    try {
      return await auth.run(
        (token) => api.runSrqlQuery(
          baseUri: baseUri,
          accessToken: token,
          query: query,
        ),
      );
    } on MobileHttpException catch (error) {
      if (_deniesInventory(error, query)) _evictFleet();
      rethrow;
    }
  }

  static bool _deniesInventory(Object error, String query) =>
      error is MobileHttpException &&
      error.isAccessDenied &&
      (query == 'in:devices' || query.startsWith('in:devices '));

  void _evictFleet() {
    clearCache();
    final clear = clearDiskCache;
    if (clear != null) unawaited(clear().catchError((Object _) {}));
  }

  static const Duration _cacheTtl = Duration(seconds: 60);

  DeviceFleetSnapshot? _cachedFleet;
  DateTime? _cachedFleetAt;
  Future<DeviceFleetSnapshot>? _inFlightFleet;
  int _cacheGeneration = 0;
  final ValueNotifier<DeviceFleetSnapshot?> _fleetNotifier =
      ValueNotifier<DeviceFleetSnapshot?>(null);

  @override
  DeviceFleetSnapshot? get cachedFleet => _cachedFleet;

  @override
  DateTime? get cachedFleetAt => _cachedFleetAt;

  @override
  ValueListenable<DeviceFleetSnapshot?> get fleetListenable => _fleetNotifier;

  /// Clears all in-memory fleet, group-key, and segment caches.
  void clearCache() {
    _cacheGeneration++;
    _cachedFleet = null;
    _cachedFleetAt = null;
    _inFlightFleet = null;
    _rawKeysByGroup.clear();
    _segmentCache.clear();
    _fleetNotifier.value = null;
  }

  /// Populates the in-memory cache from [loadDiskCache] when empty.
  Future<void> hydrateFromDisk() async {
    final loader = loadDiskCache;
    if (_cachedFleet != null || loader == null) return;
    final gen = _cacheGeneration;
    ({Map<String, Object?> snapshot, DateTime cachedAt})? entry;
    try {
      entry = await loader();
    } catch (_) {
      return;
    }
    if (entry == null || gen != _cacheGeneration || _cachedFleet != null) {
      return;
    }
    final snapshot = DeviceFleetSnapshot.fromCacheJson(entry.snapshot);
    if (snapshot == null) return;
    _cachedFleet = snapshot;
    _cachedFleetAt = entry.cachedAt.toUtc();
    _rawKeysByGroup.clear();
    for (final groupEntry in snapshot.serverGroups.entries) {
      final map = <String, Set<String>>{};
      for (final group in groupEntry.value) {
        if (group.rawKeys.isNotEmpty) {
          map[group.id] = group.rawKeys.toSet();
        }
      }
      if (map.isNotEmpty) {
        _rawKeysByGroup[groupEntry.key] = map;
      }
    }
    _fleetNotifier.value = snapshot;
  }

  /// Hydrates cached fleet data from disk and quietly refreshes when missing
  /// or older than [_cacheTtl]. Never throws uncaught errors.
  Future<void> warmCache({required DateTime now}) async {
    await hydrateFromDisk();
    final cachedAt = _cachedFleetAt;
    final age = cachedAt == null
        ? null
        : now.toUtc().difference(cachedAt.toUtc());
    final isFresh =
        _cachedFleet != null &&
        age != null &&
        !age.isNegative &&
        age < _cacheTtl;
    if (isFresh) return;
    try {
      await loadFleet(now: now);
    } catch (_) {
      // Best-effort startup prefetch: swallow errors quietly.
    }
  }

  Future<void> _persistFleet(
    DeviceFleetSnapshot snapshot,
    DateTime cachedAt,
  ) async {
    final saver = saveDiskCache;
    if (saver == null) return;
    try {
      await saver(snapshot.toCacheJson(), cachedAt);
    } catch (_) {
      // Best-effort persistence: ignore cache write failures.
    }
  }

  /// Raw server keys behind normalized group labels so [loadGroupDevices]
  /// sends exact SRQL filters for merged device types (e.g. `ap` + `access_point`).
  final Map<DeviceGroupBy, Map<String, Set<String>>> _rawKeysByGroup =
      <DeviceGroupBy, Map<String, Set<String>>>{};

  final Map<String, ({List<DeviceRecord> rows, DateTime cachedAt})>
  _segmentCache = <String, ({List<DeviceRecord> rows, DateTime cachedAt})>{};

  List<DeviceRecord>? _readSegmentCache(String key, DateTime utcNow) {
    final entry = _segmentCache[key];
    if (entry == null) return null;
    final age = utcNow.difference(entry.cachedAt);
    if (age.isNegative || age >= _cacheTtl) {
      _segmentCache.remove(key);
      return null;
    }
    return entry.rows;
  }

  void _writeSegmentCache(
    String key,
    List<DeviceRecord> rows,
    DateTime utcNow,
    int gen,
  ) {
    if (gen != _cacheGeneration) return;
    _segmentCache[key] = (
      rows: List<DeviceRecord>.unmodifiable(rows),
      cachedAt: utcNow,
    );
  }

  bool _isHttp400(Object error) =>
      error is MobileHttpException && error.statusCode == 400;

  Future<SrqlResult?> _trySrql(
    String query, {
    void Function(Object error)? onError,
  }) async {
    try {
      return await _srql(query);
    } catch (err) {
      if (_deniesInventory(err, query)) rethrow;
      onError?.call(err);
      return null;
    }
  }

  Future<SrqlResult> _loadOfflineSegment(DateTime utcNow) async {
    try {
      return await _srql(
        SrqlQueryBuilder.devicesOfflineScale(
          now: utcNow,
          limit: maxVisibleDeviceRows,
        ),
      );
    } catch (err) {
      if (!_isHttp400(err)) rethrow;
      return _srql(
        'in:devices availability:unavailable sort:last_seen:desc '
        'limit:$maxVisibleDeviceRows',
      );
    }
  }

  Future<SrqlResult> _loadOnlineSegment() async {
    try {
      return await _srql(
        SrqlQueryBuilder.devicesOnlineScale(limit: maxVisibleDeviceRows),
      );
    } catch (err) {
      if (!_isHttp400(err)) rethrow;
      return _srql(
        'in:devices availability:available sort:hostname:asc '
        'limit:$maxVisibleDeviceRows',
      );
    }
  }

  /// Loads up to 100 fleet-wide devices for one availability segment so the
  /// headline Online/Offline drill-ins can switch tabs without starving.
  Future<List<DeviceRecord>> loadSegmentDevices({
    required bool online,
    required DateTime now,
  }) async {
    final utcNow = now.toUtc();
    final cacheKey = 'fleet|${online ? 'online' : 'offline'}';
    final cached = _readSegmentCache(cacheKey, utcNow);
    if (cached != null) return cached;

    final gen = _cacheGeneration;
    final result = online
        ? await _loadOnlineSegment()
        : await _loadOfflineSegment(utcNow);
    final rows = result.results
        .map(DeviceRecord.fromJson)
        .take(maxVisibleDeviceRows)
        .toList(growable: false);
    _writeSegmentCache(cacheKey, rows, utcNow, gen);
    return rows;
  }

  @override
  Future<DeviceFleetSnapshot> loadFleet({required DateTime now}) {
    final existing = _inFlightFleet;
    if (existing != null) return existing;
    late final Future<DeviceFleetSnapshot> future;
    future = _fetchFleet(now: now).whenComplete(() {
      if (identical(_inFlightFleet, future)) {
        _inFlightFleet = null;
      }
    });
    _inFlightFleet = future;
    return future;
  }

  Future<DeviceFleetSnapshot> _fetchFleet({required DateTime now}) async {
    final gen = _cacheGeneration;
    final utcNow = now.toUtc();
    Object? firstError;
    void recordError(Object error) => firstError ??= error;

    Future<SrqlResult?> loadOfflineSample() async {
      try {
        return await _loadOfflineSegment(utcNow);
      } catch (err) {
        if (err is MobileHttpException && err.isAccessDenied) rethrow;
        recordError(err);
        return null;
      }
    }

    // Phase 1: critical path (9 queries instead of 14). Per-dimension >30d
    // stale breakdowns and the stale sample are skipped unless staleCount > 0.
    final results = await Future.wait<SrqlResult?>(<Future<SrqlResult?>>[
      // 0: True totals by availability.
      _trySrql(
        'in:devices stats:"count() as devices by availability" limit:20',
        onError: recordError,
      ),
      // 1: Server-side group counts by type.
      _trySrql(
        'in:devices stats:"count() as devices by type,availability" limit:500',
        onError: recordError,
      ),
      // 2: Server-side group counts by vendor_name.
      _trySrql(
        'in:devices stats:"count() as devices by vendor_name,availability" '
        'limit:500',
        onError: recordError,
      ),
      // 3: Server-side group counts by tags.site.
      _trySrql(
        'in:devices stats:"count() as devices by tags.site,availability" '
        'limit:500',
        onError: recordError,
      ),
      // 4: Opportunistic server-side group counts by network.
      _trySrql(
        'in:devices stats:"count() as devices by network,availability" '
        'limit:500',
      ),
      // 5: 24-hour outage transition wave.
      _trySrql(
        'in:device_availability_history time:last_24h to_state:unavailable '
        'sort:changed_at:desc limit:500',
        onError: recordError,
      ),
      // 6: Sample offline devices (with HTTP 400 fallback).
      loadOfflineSample(),
      // 7: Sample online devices.
      _trySrql(
        'in:devices availability:available sort:hostname:asc '
        'limit:$maxVisibleDeviceRows',
        onError: recordError,
      ),
      // 8: Optional true >30d stale count (older servers may return HTTP 400).
      _trySrql(SrqlQueryBuilder.devicesNotSeenOver30DaysCount(now: utcNow)),
    ]);

    final totalsRes = results[0];
    final typeRes = results[1];
    final vendorRes = results[2];
    final siteRes = results[3];
    final networkRes = results[4];
    final historyRes = results[5];
    final offlineRes = results[6];
    final onlineRes = results[7];
    final staleCountRes = results[8];

    final anySucceeded = results.any((r) => r != null);
    final fatalError = firstError;
    if (!anySucceeded && fatalError != null) {
      throw fatalError;
    }

    final serverStaleCount = staleCountRes == null
        ? null
        : _parseCount(staleCountRes.results);

    // Phase 2: only fetch stale sample + per-dimension stale breakdowns when
    // the server confirms >30d stale devices exist.
    SrqlResult? staleRes;
    final staleByDimension = <int, List<Map<String, Object?>>>{};
    if (serverStaleCount != null && serverStaleCount > 0) {
      final phase2 = await Future.wait<SrqlResult?>(<Future<SrqlResult?>>[
        _trySrql(
          SrqlQueryBuilder.devicesNotSeenOver30Days(
            now: utcNow,
            limit: maxVisibleDeviceRows,
          ),
        ),
        for (final field in const <String>[
          'type',
          'vendor_name',
          'tags.site',
          'network',
        ])
          _trySrql(
            SrqlQueryBuilder.devicesNotSeenOver30DaysBy(field, now: utcNow),
          ),
      ]);
      staleRes = phase2[0];
      for (var i = 0; i < 4; i++) {
        staleByDimension[i] =
            phase2[i + 1]?.results ?? const <Map<String, Object?>>[];
      }
    }
    List<Map<String, Object?>> staleRowsAt(int dimIndex) =>
        staleByDimension[dimIndex] ?? const <Map<String, Object?>>[];

    final merged = <String, DeviceRecord>{};
    for (final res in <SrqlResult?>[offlineRes, onlineRes, staleRes]) {
      if (res == null) continue;
      for (final row in res.results) {
        final device = DeviceRecord.fromJson(row);
        if (device.uid.isNotEmpty) {
          merged[device.uid] = device;
        }
      }
    }
    final baseSnapshot = buildFleetSnapshot(
      merged.values.toList(growable: false),
      now: utcNow,
    );

    final totals = totalsRes != null
        ? _parseAvailabilityTotals(totalsRes.results)
        : null;
    final serverGroups = <DeviceGroupBy, List<DeviceGroupSummary>>{};
    final nextRawKeys = <DeviceGroupBy, Map<String, Set<String>>>{};

    if (typeRes != null) {
      final parsed = _parseServerGroupRows(
        typeRes.results,
        DeviceGroupBy.type,
        staleRows: staleRowsAt(0),
      );
      if (parsed.groups.isNotEmpty) {
        serverGroups[DeviceGroupBy.type] = parsed.groups;
        nextRawKeys[DeviceGroupBy.type] = parsed.rawKeys;
      }
    }
    if (vendorRes != null) {
      final parsed = _parseServerGroupRows(
        vendorRes.results,
        DeviceGroupBy.vendor,
        staleRows: staleRowsAt(1),
      );
      if (parsed.groups.isNotEmpty) {
        serverGroups[DeviceGroupBy.vendor] = parsed.groups;
        nextRawKeys[DeviceGroupBy.vendor] = parsed.rawKeys;
      }
    }
    var serverHasSiteTags = false;
    if (siteRes != null) {
      final parsed = _parseServerGroupRows(
        siteRes.results,
        DeviceGroupBy.site,
        staleRows: staleRowsAt(2),
      );
      serverHasSiteTags = parsed.hasNonEmptySite;
      if (serverHasSiteTags && parsed.groups.isNotEmpty) {
        serverGroups[DeviceGroupBy.site] = parsed.groups;
        nextRawKeys[DeviceGroupBy.site] = parsed.rawKeys;
      }
    }
    if (networkRes != null) {
      final parsed = _parseServerGroupRows(
        networkRes.results,
        DeviceGroupBy.network,
        staleRows: staleRowsAt(3),
      );
      if (parsed.groups.isNotEmpty) {
        serverGroups[DeviceGroupBy.network] = parsed.groups;
        nextRawKeys[DeviceGroupBy.network] = parsed.rawKeys;
      }
    }

    final waveBuckets = historyRes != null
        ? _parseOutageWave24h(historyRes.results, utcNow)
        : baseSnapshot.wentOffline24h;

    final notSeen30dCount = serverStaleCount ?? baseSnapshot.notSeen30dCount;

    final int totalCount;
    final int offlineCount;
    if (totals != null) {
      final stale = notSeen30dCount.clamp(0, totals.offline);
      offlineCount = totals.offline - stale;
      totalCount = totals.total - stale;
    } else {
      offlineCount = baseSnapshot.offlineCount;
      totalCount = baseSnapshot.totalCount;
    }
    final onlineCount = totals?.online ?? baseSnapshot.onlineCount;
    final unknownCount = totals?.unknown ?? baseSnapshot.unknownCount;

    final snapshot = DeviceFleetSnapshot(
      totalCount: totalCount,
      offlineCount: offlineCount,
      onlineCount: onlineCount,
      notSeen30dCount: notSeen30dCount,
      unknownCount: unknownCount,
      wentOffline24h: List<int>.unmodifiable(waveBuckets),
      hasSiteTags: baseSnapshot.hasSiteTags || serverHasSiteTags,
      devices: baseSnapshot.devices,
      asOf: utcNow,
      serverTotalOverride: totals == null ? null : totalCount,
      serverGroups: Map<DeviceGroupBy, List<DeviceGroupSummary>>.unmodifiable(
        serverGroups,
      ),
    );
    if (gen == _cacheGeneration) {
      _rawKeysByGroup
        ..clear()
        ..addAll(nextRawKeys);
      _cachedFleet = snapshot;
      _cachedFleetAt = utcNow;
      _fleetNotifier.value = snapshot;
      unawaited(_persistFleet(snapshot, utcNow));
    }
    return snapshot;
  }

  /// Loads up to [limit] matching devices for a server-counted group drill-in.
  ///
  /// When [availability] is `'available'` or `'unavailable'`, filters strictly
  /// to that segment on the server so groups with many offline devices never
  /// starve the online tab (and vice versa).
  Future<List<DeviceRecord>> loadGroupDevices({
    required DeviceGroupBy groupBy,
    required String groupKey,
    required DateTime now,
    List<String> rawKeys = const <String>[],
    String? availability,
    int limit = maxVisibleDeviceRows,
  }) async {
    final clamped = limit.clamp(1, maxVisibleDeviceRows);
    final cachedRawKeys = _rawKeysByGroup[groupBy]?[groupKey];
    final List<String> values;
    if (rawKeys.isNotEmpty) {
      values = rawKeys;
    } else if (cachedRawKeys != null && cachedRawKeys.isNotEmpty) {
      values = cachedRawKeys.toList(growable: false);
    } else if (groupBy == DeviceGroupBy.type) {
      values = groupKey == _otherDevicesLabel
          ? const <String>[_serverMissingLabel]
          : _fallbackRawKeysForTypeGroup(groupKey);
    } else {
      values = <String>[groupKey];
    }

    final clauses = <String>['in:devices'];
    switch (groupBy) {
      case DeviceGroupBy.type:
        clauses.add('type:${srqlValueList(values)}');
      case DeviceGroupBy.vendor:
        clauses.add(
          groupKey == _missingVendorLabel
              ? 'vendor_name:""'
              : 'vendor_name:${srqlValueList(values)}',
        );
      case DeviceGroupBy.site:
        clauses.add(
          groupKey == _missingSiteLabel
              ? '!tags:site'
              : 'tags.site:${srqlValueList(values)}',
        );
      case DeviceGroupBy.network:
        if (groupKey == _missingNetworkLabel) {
          clauses.addAll(const <String>['!ip:"%.%"', '!ip:"%:%"']);
        } else {
          clauses.add('ip:${srqlQuote(values.first)}');
        }
    }

    final availFilter = availability?.trim().toLowerCase();
    final utcNow = now.toUtc();
    final sortedRawKeys = List<String>.of(values)..sort();
    final cacheKey =
        'group|${groupBy.name}|$groupKey|${sortedRawKeys.join('\u0000')}|'
        '${availFilter ?? 'all'}|$clamped';
    final cached = _readSegmentCache(cacheKey, utcNow);
    if (cached != null) return cached;

    final gen = _cacheGeneration;
    final isAvailable = availFilter == 'available';
    final isUnavailable = availFilter == 'unavailable';
    if (isAvailable) {
      clauses.add('availability:available');
    } else if (isUnavailable) {
      clauses.add('availability:unavailable');
    }

    final cutoffClause = isUnavailable
        ? 'availability_changed_at:>='
              '${srqlIsoTime(utcNow.subtract(const Duration(days: 30)))}'
        : null;
    final primarySort = isAvailable
        ? 'sort:hostname:asc'
        : isUnavailable
        ? 'sort:last_seen:desc'
        : 'sort:availability:desc,hostname:asc';
    final primaryQuery = [
      ...clauses,
      ?cutoffClause,
      primarySort,
      'limit:$clamped',
    ].join(' ');
    SrqlResult result;
    var cutoffApplied = cutoffClause != null;
    try {
      result = await _srql(primaryQuery);
    } catch (err) {
      if (!_isHttp400(err)) rethrow;
      cutoffApplied = false;
      final fallbackSort = isAvailable ? '' : ' sort:hostname:asc';
      result = await _srql('${clauses.join(' ')}$fallbackSort limit:$clamped');
    }

    // If an exact type filter returned 0 rows, try a LIKE fallback using the
    // singular type term so case/wording drift never leaves a populated group empty.
    if (result.results.isEmpty &&
        groupBy == DeviceGroupBy.type &&
        groupKey != _otherDevicesLabel) {
      final singular = _singularTermForType(groupKey, values);
      final fallbackClauses = <String>[
        'in:devices',
        'type:${srqlQuote('%$singular%')}',
        if (isAvailable) 'availability:available',
        if (isUnavailable) 'availability:unavailable',
        if (cutoffApplied) ?cutoffClause,
      ];
      final fallback = await _trySrql(
        '${fallbackClauses.join(' ')} sort:hostname:asc limit:$clamped',
      );
      if (fallback != null && fallback.results.isNotEmpty) {
        result = fallback;
      }
    }

    final rows = result.results
        .map(DeviceRecord.fromJson)
        .take(clamped)
        .toList(growable: false);
    _writeSegmentCache(cacheKey, rows, utcNow, gen);
    return rows;
  }

  @override
  Future<List<DeviceRecord>> searchDevices(
    String query, {
    int limit = maxVisibleDeviceRows,
  }) async {
    final clamped = limit.clamp(1, maxVisibleDeviceRows);
    final result = await _srql(
      SrqlQueryBuilder.devicesSearch(query, limit: clamped),
    );
    return result.results
        .map(DeviceRecord.fromJson)
        .take(clamped)
        .toList(growable: false);
  }

  @override
  Future<DeviceDetailData> loadDeviceDetail(
    String deviceUid, {
    PortTimeRange range = PortTimeRange.last24h,
  }) async {
    Object? firstError;
    void recordError(Object error) => firstError ??= error;

    final measuresFuture = loadDeviceMeasures(
      deviceUid,
      range: range,
    ).catchError((Object _) => const <DeviceMeasure>[]);

    final results = await Future.wait<SrqlResult?>(<Future<SrqlResult?>>[
      _trySrql(SrqlQueryBuilder.deviceDetail(deviceUid), onError: recordError),
      _trySrql(
        SrqlQueryBuilder.openAlertsOfDevice(deviceUid),
        onError: recordError,
      ),
      _trySrql(
        SrqlQueryBuilder.deviceAvailabilityHistory(
          deviceUid,
          time: 'last_90d',
          limit: 500,
        ),
        onError: recordError,
      ),
      _trySrql(
        SrqlQueryBuilder.deviceInterfaces(deviceUid),
        onError: recordError,
      ),
    ]);

    final measures = await measuresFuture;

    final fatalError = firstError;
    if (!results.any((r) => r != null) && fatalError != null) {
      throw fatalError;
    }

    final detailResult = results[0];
    final alertsResult = results[1];
    final historyResult = results[2];
    final portsResult = results[3];

    final device = (detailResult != null && detailResult.results.isNotEmpty)
        ? DeviceRecord.fromJson(detailResult.results.first)
        : DeviceRecord(uid: deviceUid);

    final history = <DeviceAvailabilityEvent>[];
    if (historyResult != null) {
      for (final row in historyResult.results) {
        final rawTime = row['changed_at'] ?? row['timestamp'];
        final dt = asDateTime(rawTime);
        if (dt == null) continue;
        final state = (row['availability'] ?? row['to_state'])
            ?.toString()
            .trim()
            .toLowerCase();
        history.add(
          DeviceAvailabilityEvent(
            changedAt: dt,
            available: state == 'available' || state == 'online',
          ),
        );
      }
    }

    return DeviceDetailData(
      device: device,
      openAlerts: alertsResult == null
          ? const <AlertRecord>[]
          : alertsResult.results
                .map(AlertRecord.fromJson)
                .toList(growable: false),
      availabilityHistory: history,
      measures: measures,
      ports: portsResult == null
          ? const <InterfaceRecord>[]
          : portsResult.results
                .map(InterfaceRecord.fromJson)
                .toList(growable: false),
    );
  }

  @override
  Future<List<PortSeriesPoint>> loadPortSeries(
    String deviceUid,
    InterfaceRecord port, {
    required PortTimeRange range,
  }) async {
    final ifIndex = port.ifIndex;
    if (ifIndex == null) return const <PortSeriesPoint>[];
    final SrqlResult result;
    try {
      result = await _srql(
        SrqlQueryBuilder.interfaceTrafficSeries(
          deviceUid,
          ifIndex: ifIndex,
          time: _timeToken(range),
        ),
      );
    } catch (err) {
      if (_isHttp400(err)) return const <PortSeriesPoint>[];
      rethrow;
    }
    return parseInterfaceTrafficSeries(result.results);
  }

  @override
  Future<List<DeviceMeasure>> loadDeviceMeasures(
    String deviceUid, {
    required PortTimeRange range,
  }) async {
    final time = _timeToken(range);
    Future<DeviceMeasure?> load(_SysmonMeasure spec) async {
      final SrqlResult result;
      try {
        result = await _srql(
          SrqlQueryBuilder.deviceSysmonSeries(
            deviceUid,
            metricType: spec.metricType,
            metricName: spec.metricName,
            time: time,
          ),
        );
      } catch (err) {
        if (_isHttp400(err)) return null;
        rethrow;
      }
      return parseSysmonMeasure(spec.label, result.results);
    }

    final loaded = await Future.wait<DeviceMeasure?>(<Future<DeviceMeasure?>>[
      for (final spec in _sysmonMeasures) load(spec),
    ]);
    return <DeviceMeasure>[for (final measure in loaded) ?measure];
  }
}

String _timeToken(PortTimeRange range) => switch (range) {
  PortTimeRange.last1h => 'last_1h',
  PortTimeRange.last6h => 'last_6h',
  PortTimeRange.last24h => 'last_24h',
  PortTimeRange.last7d => 'last_7d',
};

class _SysmonMeasure {
  const _SysmonMeasure(this.label, this.metricType, this.metricName);

  final String label;
  final String metricType;
  final String metricName;
}

const List<_SysmonMeasure> _sysmonMeasures = <_SysmonMeasure>[
  _SysmonMeasure('CPU', 'sysmon.cpu', 'cpu.usage_percent'),
  _SysmonMeasure('Memory', 'sysmon.memory', 'memory.used_percent'),
];

/// Converts bucketed `{timestamp, value}` percent rows into a measure whose
/// samples run oldest to newest and whose value is the newest bucket. Returns
/// null when no bucket carries a finite value.
DeviceMeasure? parseSysmonMeasure(
  String label,
  List<Map<String, Object?>> rows,
) {
  final byTs = <DateTime, double>{};
  for (final row in rows) {
    final ts = asDateTime(row['timestamp'])?.toUtc();
    final value = (row['value'] as num?)?.toDouble();
    if (ts == null || value == null || !value.isFinite) continue;
    byTs[ts] = value;
  }
  if (byTs.isEmpty) return null;
  final timestamps = byTs.keys.toList()..sort();
  final samples = <double>[for (final ts in timestamps) byTs[ts]!];
  final latest = samples.last;
  return DeviceMeasure(
    label: label,
    value: latest.toStringAsFixed(latest.abs() >= 10 ? 0 : 1),
    unit: '%',
    samples: samples,
  );
}

const Set<String> _inboundOctetSeries = <String>{
  'ifHCInOctets',
  'ifInOctets',
  'network.bytes_recv',
};

const Set<String> _outboundOctetSeries = <String>{
  'ifHCOutOctets',
  'ifOutOctets',
  'network.bytes_sent',
};

/// Converts SRQL downsample rows (`{timestamp, series, value}`, where `value`
/// is a per-second octet rate split by `series:metric_name`) into bit-rate
/// points. When both 64-bit and 32-bit counters report the same bucket, the
/// larger reading wins instead of double counting.
List<PortSeriesPoint> parseInterfaceTrafficSeries(
  List<Map<String, Object?>> rows,
) {
  final inByTs = <DateTime, double>{};
  final outByTs = <DateTime, double>{};
  for (final row in rows) {
    final ts = asDateTime(row['timestamp'])?.toUtc();
    final value = (row['value'] as num?)?.toDouble();
    final series = row['series']?.toString();
    if (ts == null || value == null || !value.isFinite || series == null) {
      continue;
    }
    final bps = value * 8;
    if (_inboundOctetSeries.contains(series)) {
      final prev = inByTs[ts];
      if (prev == null || bps > prev) inByTs[ts] = bps;
      outByTs.putIfAbsent(ts, () => 0);
    } else if (_outboundOctetSeries.contains(series)) {
      final prev = outByTs[ts];
      if (prev == null || bps > prev) outByTs[ts] = bps;
      inByTs.putIfAbsent(ts, () => 0);
    }
  }
  final timestamps = inByTs.keys.toList()..sort();
  return <PortSeriesPoint>[
    for (final ts in timestamps)
      PortSeriesPoint(
        timestamp: ts,
        inBps: inByTs[ts] ?? 0,
        outBps: outByTs[ts] ?? 0,
      ),
  ];
}

int? _parseCount(List<Map<String, Object?>> rows) {
  if (rows.isEmpty) return 0;
  var total = 0;
  for (final row in rows) {
    final count = asInt(row['devices']) ?? asInt(row['count']);
    if (count == null) return null;
    total += count;
  }
  return total;
}

({int total, int online, int offline, int unknown}) _parseAvailabilityTotals(
  List<Map<String, Object?>> rows,
) {
  var online = 0;
  var offline = 0;
  var unknown = 0;
  for (final row in rows) {
    final count = asInt(row['devices']) ?? asInt(row['count']) ?? 0;
    if (count <= 0) continue;
    final state = _availabilityBucket(row);
    if (state == 'online') {
      online += count;
    } else if (state == 'offline') {
      offline += count;
    } else {
      unknown += count;
    }
  }
  return (
    total: online + offline + unknown,
    online: online,
    offline: offline,
    unknown: unknown,
  );
}

String _availabilityBucket(Map<String, Object?> row) {
  final raw =
      (row['availability'] ?? row['availability_state'] ?? row['is_available'])
          ?.toString()
          .trim()
          .toLowerCase();
  if (raw == 'available' || raw == 'online' || raw == 'true') return 'online';
  if (raw == 'unavailable' || raw == 'offline' || raw == 'false') {
    return 'offline';
  }
  return 'unknown';
}

({String label, String trimmed}) _serverGroupLabel(
  Map<String, Object?> row,
  DeviceGroupBy by,
) {
  final rawValue = switch (by) {
    DeviceGroupBy.type => (row['type'] ?? row['device_type'])?.toString(),
    DeviceGroupBy.vendor =>
      (row['vendor_name'] ?? row['vendor'] ?? row['manufacturer'])?.toString(),
    DeviceGroupBy.site => (row['tags.site'] ?? row['site'])?.toString(),
    DeviceGroupBy.network =>
      (row['network'] ?? row['subnet'] ?? row['cidr'])?.toString(),
  };
  final rawTrimmed = rawValue?.trim() ?? '';
  final isMissing =
      by != DeviceGroupBy.type && rawTrimmed == _serverMissingLabel;
  final trimmed = isMissing ? '' : rawTrimmed;
  final label = switch (by) {
    DeviceGroupBy.type => classifyDeviceKind(trimmed).name,
    DeviceGroupBy.vendor => trimmed.isEmpty ? _missingVendorLabel : trimmed,
    DeviceGroupBy.site => trimmed.isEmpty ? _missingSiteLabel : trimmed,
    DeviceGroupBy.network => trimmed.isEmpty ? _missingNetworkLabel : trimmed,
  };
  return (label: label, trimmed: trimmed);
}

({
  List<DeviceGroupSummary> groups,
  Map<String, Set<String>> rawKeys,
  bool hasNonEmptySite,
})
_parseServerGroupRows(
  List<Map<String, Object?>> rows,
  DeviceGroupBy by, {
  List<Map<String, Object?>> staleRows = const <Map<String, Object?>>[],
}) {
  final accum = <String, ({int off, int on, int unk})>{};
  final rawKeys = <String, Set<String>>{};
  var hasNonEmptySite = false;

  for (final row in rows) {
    final count = asInt(row['devices']) ?? asInt(row['count']) ?? 0;
    if (count <= 0) continue;

    final (:label, :trimmed) = _serverGroupLabel(row, by);
    if (by == DeviceGroupBy.site && trimmed.isNotEmpty) {
      hasNonEmptySite = true;
    }

    if (trimmed.isNotEmpty) {
      (rawKeys[label] ??= <String>{}).add(trimmed);
    }

    final prev = accum[label] ?? (off: 0, on: 0, unk: 0);
    final bucket = _availabilityBucket(row);
    accum[label] = switch (bucket) {
      'offline' => (off: prev.off + count, on: prev.on, unk: prev.unk),
      'online' => (off: prev.off, on: prev.on + count, unk: prev.unk),
      _ => (off: prev.off, on: prev.on, unk: prev.unk + count),
    };
  }

  final staleByLabel = <String, int>{};
  for (final row in staleRows) {
    final count = asInt(row['devices']) ?? asInt(row['count']) ?? 0;
    if (count <= 0) continue;
    final label = _serverGroupLabel(row, by).label;
    staleByLabel[label] = (staleByLabel[label] ?? 0) + count;
  }
  final notSeenByLabel = <String, int>{};
  staleByLabel.forEach((label, stale) {
    final prev = accum[label];
    if (prev == null) return;
    final removed = stale.clamp(0, prev.off);
    notSeenByLabel[label] = removed;
    accum[label] = (off: prev.off - removed, on: prev.on, unk: prev.unk);
  });
  accum.removeWhere((_, v) => v.off + v.on + v.unk <= 0);

  final entries = accum.entries.toList(growable: false);
  entries.sort((a, b) {
    final offCmp = b.value.off.compareTo(a.value.off);
    if (offCmp != 0) return offCmp;
    final totalA = a.value.off + a.value.on + a.value.unk;
    final totalB = b.value.off + b.value.on + b.value.unk;
    final totalCmp = totalB.compareTo(totalA);
    if (totalCmp != 0) return totalCmp;
    return a.key.toLowerCase().compareTo(b.key.toLowerCase());
  });

  var maxOffline = 0;
  var maxTotal = 1;
  for (final e in entries) {
    final total = e.value.off + e.value.on + e.value.unk;
    if (e.value.off > maxOffline) maxOffline = e.value.off;
    if (total > maxTotal) maxTotal = total;
  }
  final denom = maxOffline > 0 ? maxOffline : maxTotal;

  final groups = entries
      .map((e) {
        final total = e.value.off + e.value.on + e.value.unk;
        return DeviceGroupSummary(
          id: e.key,
          label: e.key,
          groupBy: by,
          totalCount: total,
          offlineCount: e.value.off,
          onlineCount: e.value.on,
          notSeen30dCount: notSeenByLabel[e.key] ?? 0,
          unknownCount: e.value.unk,
          fraction: (e.value.off > 0 ? e.value.off : total) / denom,
          rawKeys: rawKeys[e.key]?.toList(growable: false) ?? const <String>[],
        );
      })
      .toList(growable: false);

  return (groups: groups, rawKeys: rawKeys, hasNonEmptySite: hasNonEmptySite);
}

const String _serverMissingLabel = 'Unknown';
const String _otherDevicesLabel = 'Other devices';
const String _missingVendorLabel = 'Unknown vendor';
const String _missingSiteLabel = 'Untagged';
const String _missingNetworkLabel = 'No address';

const Map<String, List<String>> _fallbackTypeRawKeys = <String, List<String>>{
  'access points': <String>['Access Point', 'access_point', 'ap', 'wap'],
  'cameras': <String>['Camera', 'camera', 'webcam'],
  'desktops': <String>['Desktop', 'desktop', 'workstation'],
  'firewalls': <String>['Firewall', 'firewall'],
  'hubs': <String>['Hub', 'hub'],
  'hypervisors': <String>['Hypervisor', 'hypervisor'],
  'iot devices': <String>['IoT', 'iot', 'IoT Device'],
  'laptops': <String>['Laptop', 'laptop', 'notebook'],
  'load balancers': <String>['Load Balancer', 'load_balancer', 'loadbalancer'],
  'phones': <String>['Phone', 'phone', 'mobile', 'smartphone'],
  'printers': <String>['Printer', 'printer'],
  'routers': <String>['Router', 'router', 'gateway'],
  'sensors': <String>['Sensor', 'sensor'],
  'servers': <String>['Server', 'server'],
  'storage': <String>['Storage', 'storage', 'NAS', 'nas'],
  'switches': <String>['Switch', 'switch'],
  'tablets': <String>['Tablet', 'tablet', 'iPad'],
  'ups': <String>['UPS', 'ups'],
  'virtual machines': <String>['Virtual Machine', 'virtual_machine', 'vm'],
};

List<String> _fallbackRawKeysForTypeGroup(String groupKey) {
  final lower = groupKey.trim().toLowerCase();
  final mapped = _fallbackTypeRawKeys[lower];
  if (mapped != null) return mapped;

  final candidates = <String>{groupKey.trim()};
  if (lower.endsWith('es') && groupKey.length > 3) {
    candidates.add(groupKey.substring(0, groupKey.length - 2));
  }
  if (lower.endsWith('s') && groupKey.length > 2) {
    candidates.add(groupKey.substring(0, groupKey.length - 1));
  }
  return candidates.toList(growable: false);
}

String _singularTermForType(String groupKey, List<String> rawValues) {
  final lower = groupKey.trim().toLowerCase();
  final mapped = _fallbackTypeRawKeys[lower];
  if (mapped != null && mapped.isNotEmpty) {
    return mapped.first;
  }
  if (rawValues.isNotEmpty && rawValues.first.trim().isNotEmpty) {
    return rawValues.first.trim();
  }
  if (lower.endsWith('es') && groupKey.length > 3) {
    return groupKey.substring(0, groupKey.length - 2);
  }
  if (lower.endsWith('s') && groupKey.length > 2) {
    return groupKey.substring(0, groupKey.length - 1);
  }
  return groupKey.trim();
}

List<int> _parseOutageWave24h(
  List<Map<String, Object?>> rows,
  DateTime utcNow,
) {
  final buckets = List<int>.filled(24, 0);
  final windowStart = utcNow.subtract(const Duration(hours: 24));
  for (final row in rows) {
    final dt = asDateTime(row['changed_at'] ?? row['timestamp'])?.toUtc();
    if (dt == null || dt.isBefore(windowStart) || dt.isAfter(utcNow)) continue;
    final elapsedHours = dt.difference(windowStart).inHours.clamp(0, 23);
    buckets[elapsedHours]++;
  }
  return buckets;
}
