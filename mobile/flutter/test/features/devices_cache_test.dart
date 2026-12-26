import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/app/router.dart';
import 'package:serviceradar_mobile/core/models/device.dart';
import 'package:serviceradar_mobile/core/network/api_auth.dart';
import 'package:serviceradar_mobile/core/network/http_transport.dart';
import 'package:serviceradar_mobile/core/network/serviceradar_api.dart';
import 'package:serviceradar_mobile/core/storage/installation_store.dart';
import 'package:serviceradar_mobile/features/devices/devices.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

final DateTime _fixedNow = DateTime.utc(2026, 8, 12, 14, 30, 0);
final Uri _baseUri = Uri.parse('https://fleet.example.com');

class _RecordingHttpClient implements MobileHttpClient {
  _RecordingHttpClient(this.handler);

  final Future<MobileHttpResponse> Function(String query) handler;
  final List<String> seenQueries = <String>[];

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    final decoded = request.body == null
        ? const <String, Object?>{}
        : (jsonDecode(utf8.decode(request.body!)) as Map<String, Object?>);
    final query = (decoded['query'] ?? '').toString();
    seenQueries.add(query);
    return handler(query);
  }

  @override
  void close() {}
}

MobileHttpResponse _srqlJson(List<Map<String, Object?>> results) {
  final body = jsonEncode(<String, Object?>{
    'results': results,
    'pagination': <String, Object?>{'limit': results.length},
  });
  return MobileHttpResponse(
    statusCode: 200,
    headers: const <String, String>{'content-type': 'application/json'},
    bodyBytes: Uint8List.fromList(utf8.encode(body)),
  );
}

MobileHttpResponse _httpError(int statusCode, String message) {
  final body = jsonEncode(<String, Object?>{'error': message});
  return MobileHttpResponse(
    statusCode: statusCode,
    headers: const <String, String>{'content-type': 'application/json'},
    bodyBytes: Uint8List.fromList(utf8.encode(body)),
  );
}

DeviceRecord _sampleDevice(int index, {bool available = true}) {
  final changedAt = _fixedNow.subtract(Duration(hours: index % 12 + 1));
  return DeviceRecord(
    uid: 'sr:00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}',
    hostname: 'edge-$index.example.com',
    name: 'Edge Node $index',
    ip: '192.0.2.${(index % 250) + 1}',
    mac: '02:00:5e:00:00:${(index % 250).toRadixString(16).padLeft(2, '0')}',
    deviceType: index.isEven ? 'Switch' : 'Router',
    availabilityState: available ? 'available' : 'unavailable',
    isAvailable: available,
    isActive: true,
    isManaged: true,
    availabilityChangedAt: changedAt,
    lastSeen: _fixedNow.subtract(const Duration(minutes: 5)),
    firstSeen: _fixedNow.subtract(const Duration(days: 60)),
    agentId: 'agent-west',
    gatewayId: 'gw-01',
    model: 'ExampleSwitch-24',
    riskLevel: 'low',
    tags: const <String, String>{'site': 'lab-west', 'vendor': 'ExampleCorp'},
  );
}

DeviceFleetSnapshot _sampleSnapshot({
  int offlineCount = 3,
  int onlineCount = 47,
  List<DeviceRecord>? devices,
}) {
  final wave = List<int>.generate(24, (i) => i == 22 ? 2 : (i == 23 ? 1 : 0));
  return DeviceFleetSnapshot(
    totalCount: offlineCount + onlineCount,
    offlineCount: offlineCount,
    onlineCount: onlineCount,
    notSeen30dCount: 2,
    unknownCount: 1,
    wentOffline24h: wave,
    hasSiteTags: true,
    devices:
        devices ??
        <DeviceRecord>[
          _sampleDevice(1, available: false),
          _sampleDevice(2, available: true),
        ],
    asOf: _fixedNow,
    serverTotalOverride: offlineCount + onlineCount,
    serverGroups: const <DeviceGroupBy, List<DeviceGroupSummary>>{
      DeviceGroupBy.type: <DeviceGroupSummary>[
        DeviceGroupSummary(
          id: 'Access points',
          label: 'Access points',
          groupBy: DeviceGroupBy.type,
          totalCount: 30,
          offlineCount: 2,
          onlineCount: 28,
          notSeen30dCount: 1,
          unknownCount: 0,
          fraction: 1.0,
          rawKeys: <String>['ap', 'access_point'],
        ),
      ],
      DeviceGroupBy.vendor: <DeviceGroupSummary>[
        DeviceGroupSummary(
          id: 'ExampleCorp',
          label: 'ExampleCorp',
          groupBy: DeviceGroupBy.vendor,
          totalCount: 50,
          offlineCount: 3,
          onlineCount: 47,
          notSeen30dCount: 1,
          unknownCount: 1,
          fraction: 1.0,
          rawKeys: <String>['ExampleCorp'],
        ),
      ],
    },
  );
}

class _ReactiveFakeDataSource extends DevicesDataSource {
  _ReactiveFakeDataSource({this.fleetNotifier});

  final ValueNotifier<DeviceFleetSnapshot?>? fleetNotifier;
  int loadFleetCalls = 0;
  Completer<DeviceFleetSnapshot>? pendingLoad;

  @override
  DeviceFleetSnapshot? get cachedFleet => fleetNotifier?.value;

  @override
  ValueListenable<DeviceFleetSnapshot?>? get fleetListenable => fleetNotifier;

  @override
  Future<DeviceFleetSnapshot> loadFleet({required DateTime now}) {
    loadFleetCalls++;
    final pending = pendingLoad;
    if (pending != null) return pending.future;
    return Future<DeviceFleetSnapshot>.value(_sampleSnapshot());
  }

  @override
  Future<List<DeviceRecord>> searchDevices(
    String query, {
    int limit = maxVisibleDeviceRows,
  }) async => const <DeviceRecord>[];

  @override
  Future<DeviceDetailData> loadDeviceDetail(
    String deviceUid, {
    PortTimeRange range = PortTimeRange.last24h,
  }) async => DeviceDetailData(device: _sampleDevice(1));

  @override
  Future<List<DeviceMeasure>> loadDeviceMeasures(
    String deviceUid, {
    required PortTimeRange range,
  }) async => const <DeviceMeasure>[];

  @override
  Future<List<PortSeriesPoint>> loadPortSeries(
    String deviceUid,
    InterfaceRecord port, {
    required PortTimeRange range,
  }) async => const <PortSeriesPoint>[];
}

Widget _wrap(Widget child) => MaterialApp(
  theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
  home: child,
);

void _usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  group('DeviceRecord & DeviceFleetSnapshot cache serialization', () {
    test('round-trips DeviceRecord fields through toCacheJson/fromJson', () {
      final original = _sampleDevice(42, available: false);
      final encoded = jsonDecode(
        jsonEncode(original.toCacheJson()),
      ) as Map<String, Object?>;
      final restored = DeviceRecord.fromJson(encoded);

      expect(restored.uid, original.uid);
      expect(restored.hostname, original.hostname);
      expect(restored.name, original.name);
      expect(restored.ip, original.ip);
      expect(restored.mac, original.mac);
      expect(restored.deviceType, original.deviceType);
      expect(restored.availabilityState, original.availabilityState);
      expect(restored.isAvailable, original.isAvailable);
      expect(restored.isActive, original.isActive);
      expect(restored.isManaged, original.isManaged);
      expect(restored.availabilityChangedAt, original.availabilityChangedAt);
      expect(restored.lastSeen, original.lastSeen);
      expect(restored.firstSeen, original.firstSeen);
      expect(restored.agentId, original.agentId);
      expect(restored.gatewayId, original.gatewayId);
      expect(restored.model, original.model);
      expect(restored.riskLevel, original.riskLevel);
      expect(restored.tags, original.tags);
    });

    test('round-trips DeviceFleetSnapshot with serverGroups, rawKeys, and device cap', () {
      final manyDevices = List<DeviceRecord>.generate(
        250,
        (i) => _sampleDevice(i + 1, available: i >= 3),
      );
      final original = _sampleSnapshot(devices: manyDevices);
      final json = jsonDecode(
        jsonEncode(original.toCacheJson()),
      ) as Map<String, Object?>;
      final restored = DeviceFleetSnapshot.fromCacheJson(json);

      expect(restored, isNotNull);
      expect(restored!.totalCount, original.totalCount);
      expect(restored.offlineCount, original.offlineCount);
      expect(restored.onlineCount, original.onlineCount);
      expect(restored.notSeen30dCount, original.notSeen30dCount);
      expect(restored.unknownCount, original.unknownCount);
      expect(restored.wentOffline24h, original.wentOffline24h);
      expect(restored.hasSiteTags, isTrue);
      expect(restored.asOf, _fixedNow);
      expect(restored.serverTotalOverride, original.serverTotalOverride);
      expect(restored.devices, hasLength(200));

      final typeGroups = restored.serverGroups[DeviceGroupBy.type];
      expect(typeGroups, isNotNull);
      expect(typeGroups!.single.id, 'Access points');
      expect(typeGroups.single.rawKeys, <String>['ap', 'access_point']);
      expect(typeGroups.single.fraction, 1.0);
    });

    test('returns null gracefully on malformed cache data', () {
      expect(
        DeviceGroupSummary.fromCacheJson(const <String, Object?>{'id': 'x'}),
        isNull,
      );
      expect(
        DeviceGroupSummary.fromCacheJson(const <String, Object?>{
          'id': 'x',
          'label': 'X',
          'group_by': 'invalid_dim',
          'total_count': 1,
          'offline_count': 0,
          'online_count': 1,
          'not_seen_30d_count': 0,
          'unknown_count': 0,
          'fraction': 1.0,
        }),
        isNull,
      );
      expect(
        DeviceFleetSnapshot.fromCacheJson(const <String, Object?>{}),
        isNull,
      );
      expect(
        DeviceFleetSnapshot.fromCacheJson(<String, Object?>{
          'total_count': 10,
          'offline_count': 1,
          'online_count': 9,
          'not_seen_30d_count': 0,
          'unknown_count': 0,
          'has_site_tags': false,
          'went_offline_24h': <int>[1, 2, 3],
        }),
        isNull,
      );
      expect(
        DeviceFleetSnapshot.fromCacheJson(<String, Object?>{
          'total_count': 10,
          'offline_count': 1,
          'online_count': 9,
          'not_seen_30d_count': 0,
          'unknown_count': 0,
          'has_site_tags': false,
          'went_offline_24h': List<int>.filled(24, 0),
          'server_groups': 'corrupt',
        }),
        isNull,
      );
    });
  });

  group('InstallationStore device fleet cache', () {
    test(
      'saves, loads, isolates per installation, and wipes on sign-out',
      () async {
        final kv = InMemoryKeyValueStore();
        final store = InstallationStore(kv);
        final snapshotJson = _sampleSnapshot().toCacheJson();

        await store.saveCachedDeviceFleet(
          'inst-a',
          snapshotJson,
          cachedAt: _fixedNow,
        );
        await store.saveCachedDeviceFleet(
          'inst-b',
          _sampleSnapshot(offlineCount: 9, onlineCount: 1).toCacheJson(),
          cachedAt: _fixedNow,
        );

        final loadedA = await store.loadCachedDeviceFleet(
          'inst-a',
          now: _fixedNow,
        );
        expect(loadedA, isNotNull);
        expect(loadedA!.cachedAt, _fixedNow);
        expect(
          DeviceFleetSnapshot.fromCacheJson(loadedA.snapshot)?.offlineCount,
          3,
        );

        await store.wipeForSignOut('inst-a');
        expect(
          await store.loadCachedDeviceFleet('inst-a', now: _fixedNow),
          isNull,
        );
        expect(
          await store.loadCachedDeviceFleet('inst-b', now: _fixedNow),
          isNotNull,
        );
      },
    );

    test('ignores and deletes snapshots older than 24 hours', () async {
      final kv = InMemoryKeyValueStore();
      final store = InstallationStore(kv);
      await store.saveCachedDeviceFleet(
        'inst-a',
        _sampleSnapshot().toCacheJson(),
        cachedAt: _fixedNow,
      );

      final withinDay = _fixedNow.add(const Duration(hours: 23));
      expect(
        await store.loadCachedDeviceFleet('inst-a', now: withinDay),
        isNotNull,
      );

      final pastDay = _fixedNow.add(const Duration(hours: 25));
      expect(await store.loadCachedDeviceFleet('inst-a', now: pastDay), isNull);
      expect(await kv.read('sr.device_fleet_cache.inst-a'), isNull);
      expect(
        await store.loadCachedDeviceFleet('inst-a', now: withinDay),
        isNull,
      );
    });

    test(
      'a session replaced by a new sign-in cannot read or write its snapshots',
      () async {
        final kv = InMemoryKeyValueStore();
        const installation = InstallationRecord(
          id: 'inst-a',
          serverAddress: 'fleet.example.com',
          displayName: 'fleet.example.com',
        );
        final container = ProviderContainer(
          overrides: [
            secureKeyValueStoreProvider.overrideWithValue(kv),
            mobileHttpClientProvider.overrideWithValue(
              _RecordingHttpClient(
                (_) async => _srqlJson(const <Map<String, Object?>>[]),
              ),
            ),
            activeApiSessionProvider.overrideWith(
              (ref) async => ActiveApiSession(
                installation: installation,
                baseUri: _baseUri,
                auth: const StaticApiAuth('synthetic-token'),
                fleetCacheScope: await ref
                    .read(installationStoreProvider)
                    .loadFleetCacheScope(installation.id),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        final store = container.read(installationStoreProvider);

        await store.rotateFleetCacheScope('inst-a');
        await container.read(activeApiSessionProvider.future);
        final oldSource = container.read(devicesDataSourceProvider)!;
        final now = DateTime.now().toUtc();
        await oldSource.saveDiskCache!(
          _sampleSnapshot(offlineCount: 7).toCacheJson(),
          now,
        );
        expect(await oldSource.loadDiskCache!(), isNotNull);

        await store.rotateFleetCacheScope('inst-a');
        container.invalidate(activeApiSessionProvider);
        await container.read(activeApiSessionProvider.future);
        final newSource = container.read(devicesDataSourceProvider)!;
        expect(identical(oldSource, newSource), isFalse);
        expect(await newSource.loadDiskCache!(), isNull);

        await oldSource.saveDiskCache!(
          _sampleSnapshot(offlineCount: 7).toCacheJson(),
          now,
        );
        expect(await newSource.loadDiskCache!(), isNull);
        expect(await store.loadCachedDeviceFleet('inst-a'), isNull);

        await newSource.saveDiskCache!(
          _sampleSnapshot(offlineCount: 1).toCacheJson(),
          now,
        );
        expect(await oldSource.loadDiskCache!(), isNull);
        final loaded = await newSource.loadDiskCache!();
        expect(
          DeviceFleetSnapshot.fromCacheJson(loaded!.snapshot)?.offlineCount,
          1,
        );
      },
    );

    test('returns null on corrupted stored JSON', () async {
      final kv = InMemoryKeyValueStore();
      await kv.write('sr.device_fleet_cache.inst-bad', '{not-json');
      final store = InstallationStore(kv);
      expect(await store.loadCachedDeviceFleet('inst-bad'), isNull);
    });
  });

  group('SrqlDevicesDataSource disk hydration, dedup & warmCache', () {
    test(
      'deduplicates concurrent loadFleet calls and persists to disk',
      () async {
        final gate = Completer<void>();
        Map<String, Object?>? savedSnapshot;
        DateTime? savedAt;
        final client = _RecordingHttpClient((query) async {
          await gate.future;
          if (query.contains('stats:"count() as devices"')) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{'devices': 0},
            ]);
          }
          if (query.contains('stats:"count() as devices by availability"')) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{'availability': 'available', 'devices': 95},
              <String, Object?>{'availability': 'unavailable', 'devices': 5},
            ]);
          }
          return _srqlJson(const <Map<String, Object?>>[]);
        });
        final source = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: client),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
          saveDiskCache: (snapshot, cachedAt) async {
            savedSnapshot = snapshot;
            savedAt = cachedAt;
          },
        );

        final f1 = source.loadFleet(now: _fixedNow);
        final f2 = source.loadFleet(now: _fixedNow);
        expect(identical(f1, f2), isTrue);

        gate.complete();
        final results = await Future.wait<DeviceFleetSnapshot>(
          <Future<DeviceFleetSnapshot>>[f1, f2],
        );

        expect(results[0], same(results[1]));
        expect(results[0].offlineCount, 5);
        expect(client.seenQueries, hasLength(9));
        expect(savedSnapshot, isNotNull);
        expect(savedAt, _fixedNow);
      },
    );

    test(
      'access denied evicts the in-memory and persisted fleet snapshot',
      () async {
        var deny = false;
        var diskCleared = 0;
        final client = _RecordingHttpClient((query) async {
          if (deny) return _httpError(403, 'forbidden');
          if (query.contains('stats:"count() as devices by availability"')) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{'availability': 'available', 'devices': 8},
              <String, Object?>{'availability': 'unavailable', 'devices': 2},
            ]);
          }
          return _srqlJson(const <Map<String, Object?>>[]);
        });
        final source = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: client),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
          clearDiskCache: () async => diskCleared++,
        );
        await source.loadFleet(now: _fixedNow);
        expect(source.cachedFleet?.offlineCount, 2);
        final emissions = <DeviceFleetSnapshot?>[];
        source.fleetListenable.addListener(
          () => emissions.add(source.fleetListenable.value),
        );

        deny = true;
        await expectLater(
          source.loadFleet(now: _fixedNow),
          throwsA(
            isA<MobileHttpException>().having(
              (e) => e.statusCode,
              'statusCode',
              403,
            ),
          ),
        );
        expect(source.cachedFleet, isNull);
        expect(source.cachedFleetAt, isNull);
        expect(emissions, <DeviceFleetSnapshot?>[null]);
        expect(diskCleared, isPositive);
      },
    );

    test(
      'denied inventory evicts even when availability history succeeds',
      () async {
        var deny = false;
        var diskCleared = 0;
        final client = _RecordingHttpClient((query) async {
          if (deny && query.startsWith('in:devices')) {
            return _httpError(403, 'forbidden');
          }
          if (query.startsWith('in:device_availability_history')) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{
                'device_id': 'sr:00000000-0000-4000-8000-000000000001',
                'to_state': 'unavailable',
                'changed_at': _fixedNow
                    .subtract(const Duration(hours: 1))
                    .toIso8601String(),
              },
            ]);
          }
          if (query.contains('stats:"count() as devices by availability"')) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{'availability': 'available', 'devices': 8},
              <String, Object?>{'availability': 'unavailable', 'devices': 2},
            ]);
          }
          return _srqlJson(const <Map<String, Object?>>[]);
        });
        final source = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: client),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
          clearDiskCache: () async => diskCleared++,
        );
        await source.loadFleet(now: _fixedNow);
        expect(source.cachedFleet, isNotNull);

        deny = true;
        await expectLater(
          source.loadFleet(now: _fixedNow),
          throwsA(
            isA<MobileHttpException>().having(
              (e) => e.statusCode,
              'statusCode',
              403,
            ),
          ),
        );
        expect(source.cachedFleet, isNull);
        expect(diskCleared, isPositive);
      },
    );

    test('a denied group drill-down evicts the cached fleet', () async {
      var deny = false;
      var diskCleared = 0;
      final client = _RecordingHttpClient((query) async {
        if (deny) return _httpError(403, 'forbidden');
        return _srqlJson(const <Map<String, Object?>>[]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
        clearDiskCache: () async => diskCleared++,
      );
      await source.loadFleet(now: _fixedNow);
      expect(source.cachedFleet, isNotNull);

      deny = true;
      await expectLater(
        source.loadGroupDevices(
          groupBy: DeviceGroupBy.vendor,
          groupKey: 'ExampleCorp',
          now: _fixedNow,
        ),
        throwsA(isA<MobileHttpException>()),
      );
      expect(source.cachedFleet, isNull);
      expect(diskCleared, isPositive);
    });

    test('a transient failure keeps the cached fleet snapshot', () async {
      var fail = false;
      var diskCleared = 0;
      final client = _RecordingHttpClient((query) async {
        if (fail) return _httpError(503, 'unavailable');
        return _srqlJson(const <Map<String, Object?>>[]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
        clearDiskCache: () async => diskCleared++,
      );
      final first = await source.loadFleet(now: _fixedNow);

      fail = true;
      await expectLater(
        source.loadFleet(now: _fixedNow),
        throwsA(isA<MobileHttpException>()),
      );
      expect(source.cachedFleet, same(first));
      expect(diskCleared, 0);
    });

    test(
      'hydrateFromDisk restores snapshot, rawKeys, and notifies listeners',
      () async {
        final cached = _sampleSnapshot();
        final client = _RecordingHttpClient(
          (_) async => _srqlJson(const <Map<String, Object?>>[]),
        );
        final source = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: client),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
          loadDiskCache: () async =>
              (snapshot: cached.toCacheJson(), cachedAt: _fixedNow),
        );
        DeviceFleetSnapshot? notified;
        source.fleetListenable.addListener(() {
          notified = source.fleetListenable.value;
        });

        await source.hydrateFromDisk();

        expect(source.cachedFleet, isNotNull);
        expect(source.cachedFleetAt, _fixedNow);
        expect(notified, same(source.cachedFleet));

        // Verify restored rawKeys drive exact SRQL filter in loadGroupDevices.
        await source.loadGroupDevices(
          groupBy: DeviceGroupBy.type,
          groupKey: 'Access points',
          now: _fixedNow,
        );
        expect(client.seenQueries.first, contains('ap'));
        expect(client.seenQueries.first, contains('access_point'));

        source.clearCache();
        expect(source.cachedFleet, isNull);
        expect(source.cachedFleetAt, isNull);
        expect(source.fleetListenable.value, isNull);
      },
    );

    test(
      'warmCache skips refresh when fresh and swallows errors when stale',
      () async {
        final cached = _sampleSnapshot();
        final freshClient = _RecordingHttpClient(
          (_) async => _srqlJson(const <Map<String, Object?>>[]),
        );
        final freshSource = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: freshClient),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
          loadDiskCache: () async => (
            snapshot: cached.toCacheJson(),
            cachedAt: _fixedNow.subtract(const Duration(seconds: 20)),
          ),
        );

        await freshSource.warmCache(now: _fixedNow);
        expect(freshSource.cachedFleet?.offlineCount, 3);
        expect(freshClient.seenQueries, isEmpty);

        final failingClient = _RecordingHttpClient(
          (_) async => _httpError(503, 'service unavailable'),
        );
        final staleSource = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: failingClient),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
          loadDiskCache: () async => (
            snapshot: cached.toCacheJson(),
            cachedAt: _fixedNow.subtract(const Duration(minutes: 5)),
          ),
        );

        // Must NOT throw even though all SRQL queries return 503.
        await staleSource.warmCache(now: _fixedNow);
        expect(staleSource.cachedFleet?.offlineCount, 3);
        expect(failingClient.seenQueries, hasLength(9));
      },
    );

    test('hydrateFromDisk skips overwrite and clearCache invalidates in-flight loadFleet', () async {
      final gate = Completer<void>();
      var saveCalls = 0;
      final client = _RecordingHttpClient((query) async {
        await gate.future;
        if (query.contains('stats:"count() as devices by availability"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{'availability': 'available', 'devices': 12},
            <String, Object?>{'availability': 'unavailable', 'devices': 8},
          ]);
        }
        return _srqlJson(const <Map<String, Object?>>[]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
        loadDiskCache: () async => (
          snapshot: _sampleSnapshot(
            offlineCount: 99,
            onlineCount: 1,
          ).toCacheJson(),
          cachedAt: _fixedNow,
        ),
        saveDiskCache: (_, _) async => saveCalls++,
      );

      final inFlight = source.loadFleet(now: _fixedNow);
      source.clearCache();
      gate.complete();
      await inFlight;

      expect(source.cachedFleet, isNull);
      expect(saveCalls, 0);

      await source.hydrateFromDisk();
      final first = source.cachedFleet;
      expect(first?.offlineCount, 99);
      await source.hydrateFromDisk();
      expect(source.cachedFleet, same(first));
    });
  });

  group('DevicesScreen instant hydration & live reactivity', () {
    testWidgets('hydrates from disk immediately before showing skeleton', (
      tester,
    ) async {
      _usePhoneViewport(tester);
      final cached = _sampleSnapshot(offlineCount: 4, onlineCount: 56);
      final gate = Completer<void>();
      final client = _RecordingHttpClient((query) async {
        await gate.future;
        if (query.contains('stats:"count() as devices"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{'devices': 0},
          ]);
        }
        if (query.contains('stats:"count() as devices by availability"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{'availability': 'available', 'devices': 59},
            <String, Object?>{'availability': 'unavailable', 'devices': 1},
          ]);
        }
        return _srqlJson(const <Map<String, Object?>>[]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
        loadDiskCache: () async => (
          snapshot: cached.toCacheJson(),
          cachedAt: _fixedNow.subtract(const Duration(minutes: 2)),
        ),
      );

      await tester.pumpWidget(
        _wrap(DevicesScreen(dataSource: source, clock: () => _fixedNow)),
      );
      // Let hydrateFromDisk complete without finishing network refresh.
      await tester.pump();
      await tester.pump();

      expect(find.text('4 offline'), findsOneWidget);
      expect(find.byType(ShiftSkeleton), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('devices_refreshing_indicator')),
        findsOneWidget,
      );

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('1 offline'), findsOneWidget);
    });

    testWidgets('updates smoothly when fleetListenable emits fresh snapshot', (
      tester,
    ) async {
      _usePhoneViewport(tester);
      final notifier = ValueNotifier<DeviceFleetSnapshot?>(null);
      addTearDown(notifier.dispose);
      final source = _ReactiveFakeDataSource(fleetNotifier: notifier)
        ..pendingLoad = Completer<DeviceFleetSnapshot>();

      await tester.pumpWidget(
        _wrap(DevicesScreen(dataSource: source, clock: () => _fixedNow)),
      );
      expect(find.byType(ShiftSkeleton), findsWidgets);

      notifier.value = _sampleSnapshot(offlineCount: 7, onlineCount: 43);
      await tester.pump();

      expect(find.text('7 offline'), findsOneWidget);
      expect(find.byType(ShiftSkeleton), findsNothing);

      source.pendingLoad!.complete(
        _sampleSnapshot(offlineCount: 2, onlineCount: 48),
      );
      await tester.pumpAndSettle();
      expect(find.text('2 offline'), findsOneWidget);
    });
  });
}
