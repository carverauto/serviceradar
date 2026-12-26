import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/unack_alert_bar.dart';
import 'package:serviceradar_mobile/core/models/alert.dart';
import 'package:serviceradar_mobile/core/models/device.dart';
import 'package:serviceradar_mobile/core/network/api_auth.dart';
import 'package:serviceradar_mobile/core/network/http_transport.dart';
import 'package:serviceradar_mobile/core/network/serviceradar_api.dart';
import 'package:serviceradar_mobile/core/storage/installation_store.dart';
import 'package:serviceradar_mobile/features/devices/devices.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/device_icon_widget.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

final DateTime _fixedNow = DateTime.utc(2026, 8, 12, 14, 30, 0);
final Uri _baseUri = Uri.parse('https://demo.example.invalid');

typedef _SrqlHandler = MobileHttpResponse Function(
  String query,
  MobileHttpRequest request,
);

class _FakeHttpClient implements MobileHttpClient {
  _FakeHttpClient(this.handler);

  final _SrqlHandler handler;
  final List<String> seenQueries = <String>[];

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    final decoded = request.body == null
        ? const <String, Object?>{}
        : (jsonDecode(utf8.decode(request.body!)) as Map<String, Object?>);
    final query = (decoded['query'] ?? '').toString();
    seenQueries.add(query);
    return handler(query, request);
  }

  @override
  void close() {}
}

MobileHttpResponse _srqlScalarJson(String column, Object value) {
  final body = jsonEncode(<String, Object?>{
    'results': <Object>[value],
    'schema': <String, Object?>{
      'columns': <String>[column],
    },
  });
  return MobileHttpResponse(
    statusCode: 200,
    headers: const <String, String>{'content-type': 'application/json'},
    bodyBytes: Uint8List.fromList(utf8.encode(body)),
  );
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

class _ScriptedDevicesSource extends DevicesDataSource {
  _ScriptedDevicesSource({
    this.fleet,
    this.cachedFleet,
    this.cachedFleetAt,
    this.detail,
    this.measures,
    this.portSeries,
  });

  final Future<DeviceFleetSnapshot> Function(DateTime now)? fleet;
  @override
  final DeviceFleetSnapshot? cachedFleet;
  @override
  final DateTime? cachedFleetAt;
  final Future<DeviceDetailData> Function(String uid, PortTimeRange range)?
  detail;
  final Future<List<DeviceMeasure>> Function(PortTimeRange range)? measures;
  final Future<List<PortSeriesPoint>> Function(PortTimeRange range)? portSeries;
  final List<PortTimeRange> measureRanges = <PortTimeRange>[];
  int loadFleetCalls = 0;

  @override
  Future<DeviceFleetSnapshot> loadFleet({required DateTime now}) {
    loadFleetCalls++;
    if (fleet != null) return fleet!(now);
    throw UnimplementedError();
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
  }) => detail!(deviceUid, range);

  @override
  Future<List<DeviceMeasure>> loadDeviceMeasures(
    String deviceUid, {
    required PortTimeRange range,
  }) {
    measureRanges.add(range);
    return measures!(range);
  }

  @override
  Future<List<PortSeriesPoint>> loadPortSeries(
    String deviceUid,
    InterfaceRecord port, {
    required PortTimeRange range,
  }) => portSeries == null
      ? Future<List<PortSeriesPoint>>.value(const <PortSeriesPoint>[])
      : portSeries!(range);
}

void _usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Widget _wrap(Widget child, {Brightness brightness = Brightness.light}) {
  return MaterialApp(
    theme: buildShiftTheme(brightness, TargetPlatform.iOS),
    home: child,
  );
}

void main() {
  test('InterfaceRecord prefers the recorded oper-status transition time for noticed-at', () {
    final port = InterfaceRecord.fromJson(const {
      'device_id': 'sr:sw-02',
      'interface_uid': 'ifindex:3',
      'if_index': 3,
      'if_admin_status': 1,
      'if_oper_status': 2,
      'interface_kind': 'uplink',
      'timestamp': '2026-12-24T10:00:00Z',
      'oper_status_changed_at': '2026-12-22T08:30:00Z',
    });
    final summary = classifyPorts(<InterfaceRecord>[port]);
    expect(summary.importantDownPorts, hasLength(1));
    expect(
      summary.importantDownPorts.single.effectiveNoticedAt,
      DateTime.utc(2026, 12, 22, 8, 30),
    );
  });

  group('SrqlDevicesDataSource live-server resilience & scale', () {
    test('falls back from availability_changed_at HTTP 400 to last_seen and keeps server totals/groups', () async {
      final client = _FakeHttpClient((query, _) {
        if (query.contains('availability_changed_at')) {
          return _httpError(400, 'unsupported field availability_changed_at');
        }
        if (query.contains('stats:"count() as devices by network')) {
          return _httpError(400, 'unsupported field network');
        }
        if (query.contains('stats:"count() as devices by availability"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{'availability': 'available', 'devices': 50000},
            <String, Object?>{'availability': 'unavailable', 'devices': 100},
            <String, Object?>{'availability': 'unknown', 'devices': 900},
          ]);
        }
        if (query.contains('stats:"count() as devices by type,availability"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'type': 'ap',
              'availability': 'unavailable',
              'devices': 100,
            },
            <String, Object?>{
              'type': 'access_point',
              'availability': 'available',
              'devices': 10000,
            },
            <String, Object?>{
              'type': 'switch',
              'availability': 'unavailable',
              'devices': 200,
            },
            <String, Object?>{
              'type': 'switch',
              'availability': 'available',
              'devices': 5000,
            },
          ]);
        }
        if (query.contains(
          'stats:"count() as devices by vendor_name,availability"',
        )) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'vendor_name': 'AcmeNet',
              'availability': 'unavailable',
              'devices': 10,
            },
            <String, Object?>{
              'vendor_name': 'AcmeNet',
              'availability': 'available',
              'devices': 4000,
            },
          ]);
        }
        if (query.contains(
          'stats:"count() as devices by tags.site,availability"',
        )) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'tags.site': null,
              'availability': 'available',
              'devices': 51000,
            },
          ]);
        }
        if (query.contains('in:device_availability_history')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'changed_at': _fixedNow
                  .subtract(const Duration(minutes: 25))
                  .toIso8601String(),
              'to_state': 'unavailable',
            },
            <String, Object?>{
              'changed_at': _fixedNow
                  .subtract(const Duration(minutes: 40))
                  .toIso8601String(),
              'to_state': 'unavailable',
            },
            <String, Object?>{
              'changed_at': _fixedNow
                  .subtract(const Duration(hours: 6))
                  .toIso8601String(),
              'to_state': 'unavailable',
            },
          ]);
        }
        if (query.contains('availability:unavailable sort:last_seen:desc')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'uid': 'off-1',
              'hostname': 'sw-edge-01.example.invalid',
              'ip': '198.51.100.10',
              'type': 'switch',
              'availability': 'unavailable',
            },
          ]);
        }
        if (query.contains('availability:available sort:hostname:asc')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'uid': 'on-1',
              'hostname': 'ap-lobby-01.example.invalid',
              'ip': '192.0.2.20',
              'type': 'ap',
              'availability': 'available',
            },
          ]);
        }
        if (query.contains('type:(') &&
            query.contains('sort:availability:desc')) {
          return _httpError(400, 'unsupported sort availability');
        }
        if (query.contains('type:(') && query.contains('sort:hostname:asc')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'uid': 'ap-1',
              'hostname': 'ap-north-01.example.invalid',
              'ip': '192.0.2.44',
              'type': 'access_point',
              'availability': 'available',
            },
          ]);
        }
        return _srqlJson(const <Map<String, Object?>>[]);
      });

      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final snapshot = await source.loadFleet(now: _fixedNow);

      // Fallback query was executed after HTTP 400.
      expect(
        client.seenQueries.any(
          (q) => q.contains('availability:unavailable sort:last_seen:desc'),
        ),
        isTrue,
      );

      // True fleet totals come from stats query, not 2-row sample.
      expect(snapshot.totalCount, 51000);
      expect(snapshot.onlineCount, 50000);
      expect(snapshot.offlineCount, 100);
      expect(snapshot.unknownCount, 900);

      // No non-empty site tags -> hasSiteTags stays false.
      expect(snapshot.hasSiteTags, isFalse);
      expect(snapshot.serverGroups.containsKey(DeviceGroupBy.site), isFalse);

      // Network HTTP 400 omitted gracefully so UI can derive /24 locally.
      expect(snapshot.serverGroups.containsKey(DeviceGroupBy.network), isFalse);

      // Type groups merged `ap` + `access_point` under "Access points".
      final typeGroups = snapshot.serverGroups[DeviceGroupBy.type]!;
      expect(typeGroups.first.label, 'Switches');
      expect(typeGroups.first.offlineCount, 200);
      expect(typeGroups.first.onlineCount, 5000);
      expect(typeGroups[1].label, 'Access points');
      expect(typeGroups[1].offlineCount, 100);
      expect(typeGroups[1].onlineCount, 10000);

      // Vendor group populated from server.
      expect(
        snapshot.serverGroups[DeviceGroupBy.vendor]!.single.label,
        'AcmeNet',
      );

      // 24h wave buckets came from device_availability_history.
      expect(snapshot.wentOffline24h.length, 24);
      expect(snapshot.wentOffline24h.fold<int>(0, (a, b) => a + b), 3);
      expect(snapshot.wentOffline24h[23], 2);

      // loadGroupDevices uses merged raw keys for "Access points" and falls
      // back to sort:hostname:asc when sort:availability:desc returns 400.
      final groupRows = await source.loadGroupDevices(
        groupBy: DeviceGroupBy.type,
        groupKey: 'Access points',
        now: _fixedNow,
      );
      expect(groupRows.length, 1);
      final lastGroupQuery = client.seenQueries.last;
      expect(lastGroupQuery, contains('type:'));
      expect(lastGroupQuery, contains('ap'));
      expect(lastGroupQuery, contains('access_point'));
      expect(lastGroupQuery, contains('sort:hostname:asc'));
    });

    test('loadFleet rethrows when every query fails', () async {
      final client = _FakeHttpClient((_, _) => _httpError(401, 'unauthorized'));
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('expired-token'),
      );

      await expectLater(
        source.loadFleet(now: _fixedNow),
        throwsA(isA<MobileHttpException>()),
      );
    });

    test(
      'loadDeviceDetail tolerates failing history and interfaces queries',
      () async {
        final client = _FakeHttpClient((query, _) {
          if (query.contains('in:device_availability_history')) {
            return _httpError(400, 'history unavailable');
          }
          if (query.contains('in:interfaces')) {
            return _httpError(500, 'interfaces error');
          }
          if (query.contains('in:alerts')) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{
                'id': 'alt-1',
                'title': 'Synthetic outage',
                'severity': 'critical',
                'status': 'pending',
              },
            ]);
          }
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'uid': 'dev-42',
              'hostname': 'core-01.example.invalid',
              'ip': '203.0.113.5',
              'type': 'router',
              'availability': 'unavailable',
            },
          ]);
        });

        final source = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: client),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
        );

        final detail = await source.loadDeviceDetail('dev-42');
        expect(detail.device.uid, 'dev-42');
        expect(detail.device.hostname, 'core-01.example.invalid');
        expect(detail.openAlerts.length, 1);
        expect(detail.availabilityHistory, isEmpty);
        expect(detail.ports, isEmpty);
      },
    );

    test('loadDeviceDetail requests the 90-day availability window', () async {
      final client = _FakeHttpClient(
        (_, _) => _srqlJson(const <Map<String, Object?>>[]),
      );
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      await source.loadDeviceDetail('dev-42');

      final historyQuery = client.seenQueries.singleWhere(
        (q) => q.startsWith('in:device_availability_history'),
      );
      expect(historyQuery, contains('time:last_90d'));
      expect(historyQuery, isNot(contains('time:last_7d')));
    });

    test('loadPortSeries sends the interface traffic contract query and converts octet rates to bits', () async {
      final client = _FakeHttpClient(
        (_, _) => _srqlJson(<Map<String, Object?>>[
          <String, Object?>{
            'timestamp': '2026-08-12T14:00:00Z',
            'series': 'ifHCInOctets',
            'value': 125.0,
          },
          <String, Object?>{
            'timestamp': '2026-08-12T14:00:00Z',
            'series': 'ifInOctets',
            'value': 100.0,
          },
          <String, Object?>{
            'timestamp': '2026-08-12T14:00:00Z',
            'series': 'ifHCOutOctets',
            'value': 250.0,
          },
          <String, Object?>{
            'timestamp': '2026-08-12T13:45:00Z',
            'series': 'network.bytes_recv',
            'value': 10.0,
          },
        ]),
      );
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final points = await source.loadPortSeries(
        'sr:00000000-0000-4000-8000-0000000000d1',
        const InterfaceRecord(
          deviceId: 'sr:00000000-0000-4000-8000-0000000000d1',
          interfaceUid: 'if-3',
          ifIndex: 3,
        ),
        range: PortTimeRange.last24h,
      );

      // Matches `interface_traffic_last_24h` in contracts/mobile.
      expect(
        client.seenQueries.single,
        'in:timeseries_metrics '
        'device_id:"sr:00000000-0000-4000-8000-0000000000d1" if_index:3 '
        'metric_name:("ifHCInOctets","ifHCOutOctets","ifInOctets",'
        '"ifOutOctets","network.bytes_recv","network.bytes_sent") '
        'time:last_24h bucket:15m agg:rate series:metric_name '
        'sort:timestamp:desc',
      );
      expect(points.length, 2);
      expect(points.first.timestamp, DateTime.utc(2026, 8, 12, 13, 45));
      expect(points.first.inBps, 80);
      expect(points.first.outBps, 0);
      expect(points.last.inBps, 1000);
      expect(points.last.outBps, 2000);
    });

    test(
      'loadPortSeries skips the query when the port has no ifIndex',
      () async {
        final client = _FakeHttpClient(
          (_, _) => _srqlJson(const <Map<String, Object?>>[]),
        );
        final source = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: client),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
        );

        final points = await source.loadPortSeries(
          'dev-42',
          const InterfaceRecord(deviceId: 'dev-42', interfaceUid: 'if-x'),
          range: PortTimeRange.last1h,
        );

        expect(points, isEmpty);
        expect(client.seenQueries, isEmpty);
      },
    );

    test('loadGroupDevices drills into the server Unknown bucket with missing-value filters', () async {
      final client = _FakeHttpClient((query, _) {
        if (query.contains('stats:"count() as devices by type,availability"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'type': 'Unknown',
              'availability': 'unavailable',
              'devices': 10,
            },
          ]);
        }
        if (query.contains(
          'stats:"count() as devices by vendor_name,availability"',
        )) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'vendor_name': 'Unknown',
              'availability': 'unavailable',
              'devices': 20,
            },
          ]);
        }
        if (query.contains(
          'stats:"count() as devices by tags.site,availability"',
        )) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'tags.site': 'Unknown',
              'availability': 'available',
              'devices': 30,
            },
            <String, Object?>{
              'tags.site': 'SITE01',
              'availability': 'available',
              'devices': 40,
            },
          ]);
        }
        if (query.contains('stats:"count() as devices by network')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'network': 'Unknown',
              'availability': 'available',
              'devices': 50,
            },
          ]);
        }
        if (query.contains('stats:')) {
          return _srqlJson(const <Map<String, Object?>>[]);
        }
        return _srqlJson(<Map<String, Object?>>[
          <String, Object?>{'uid': 'dev-1', 'availability': 'available'},
        ]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final snapshot = await source.loadFleet(now: _fixedNow);
      final labels = <DeviceGroupBy, List<String>>{
        for (final entry in snapshot.serverGroups.entries)
          entry.key: entry.value.map((g) => g.label).toList(),
      };
      expect(labels[DeviceGroupBy.type], <String>['Other devices']);
      expect(labels[DeviceGroupBy.vendor], <String>['Unknown vendor']);
      expect(labels[DeviceGroupBy.site], contains('Untagged'));
      expect(labels[DeviceGroupBy.network], <String>['No address']);

      Future<String> drill(DeviceGroupBy by, String key) async {
        await source.loadGroupDevices(
          groupBy: by,
          groupKey: key,
          now: _fixedNow,
          availability: 'available',
        );
        return client.seenQueries.last;
      }

      expect(
        await drill(DeviceGroupBy.type, 'Other devices'),
        startsWith('in:devices type:"Unknown" availability:available'),
      );
      expect(
        await drill(DeviceGroupBy.vendor, 'Unknown vendor'),
        startsWith('in:devices vendor_name:"" availability:available'),
      );
      expect(
        await drill(DeviceGroupBy.site, 'Untagged'),
        startsWith('in:devices !tags:site availability:available'),
      );
      final networkQuery = await drill(DeviceGroupBy.network, 'No address');
      expect(networkQuery, contains('!ip:"%.%" !ip:"%:%"'));
      expect(networkQuery, isNot(contains('ip:"No address"')));
      expect(networkQuery, isNot(contains('ip:"Unknown"')));
    });

    test('loadGroupDevices retries without sort after HTTP 400 on the online segment', () async {
      final client = _FakeHttpClient((query, _) {
        if (query.contains('sort:')) {
          return _httpError(400, 'unsupported filter');
        }
        return _srqlJson(<Map<String, Object?>>[
          <String, Object?>{'uid': 'dev-1', 'availability': 'available'},
        ]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final rows = await source.loadGroupDevices(
        groupBy: DeviceGroupBy.vendor,
        groupKey: 'AcmeNet',
        now: _fixedNow,
        availability: 'available',
      );

      expect(rows.single.uid, 'dev-1');
      expect(
        client.seenQueries.last,
        'in:devices vendor_name:"AcmeNet" availability:available limit:100',
      );
    });

    test('loadFleet excludes server-counted >30-day stale devices from headline totals', () async {
      final client = _FakeHttpClient((query, _) {
        if (query.contains('stats:"count() as devices"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{'devices': 400},
          ]);
        }
        if (query.contains('stats:"count() as devices by availability"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{'availability': 'available', 'devices': 5000},
            <String, Object?>{'availability': 'unavailable', 'devices': 1000},
          ]);
        }
        return _srqlJson(const <Map<String, Object?>>[]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final snapshot = await source.loadFleet(now: _fixedNow);

      expect(snapshot.notSeen30dCount, 400);
      expect(snapshot.offlineCount, 600);
      expect(snapshot.onlineCount, 5000);
      expect(snapshot.totalCount, 5600);
    });
  });

  group('Shift Devices visual fidelity', () {
    DeviceFleetSnapshot outageSnapshot({bool hasSiteTags = false}) {
      final buckets = List<int>.filled(24, 0);
      buckets[14] = 100;
      buckets[21] = 200;
      buckets[23] = 500;

      return DeviceFleetSnapshot(
        totalCount: 1000,
        offlineCount: 800,
        onlineCount: 200,
        notSeen30dCount: 0,
        unknownCount: 0,
        wentOffline24h: buckets,
        hasSiteTags: hasSiteTags,
        devices: const <DeviceRecord>[],
        asOf: _fixedNow,
        serverGroups: const <DeviceGroupBy, List<DeviceGroupSummary>>{
          DeviceGroupBy.type: <DeviceGroupSummary>[
            DeviceGroupSummary(
              id: 'Access points',
              label: 'Access points',
              groupBy: DeviceGroupBy.type,
              totalCount: 400,
              offlineCount: 300,
              onlineCount: 100,
              notSeen30dCount: 0,
              unknownCount: 0,
              fraction: 1.0,
            ),
            DeviceGroupSummary(
              id: 'Switches',
              label: 'Switches',
              groupBy: DeviceGroupBy.type,
              totalCount: 200,
              offlineCount: 150,
              onlineCount: 50,
              notSeen30dCount: 0,
              unknownCount: 0,
              fraction: 0.5,
            ),
            DeviceGroupSummary(
              id: 'Servers',
              label: 'Servers',
              groupBy: DeviceGroupBy.type,
              totalCount: 100,
              offlineCount: 50,
              onlineCount: 50,
              notSeen30dCount: 0,
              unknownCount: 0,
              fraction: 0.17,
            ),
          ],
          DeviceGroupBy.vendor: <DeviceGroupSummary>[
            DeviceGroupSummary(
              id: 'AcmeNet',
              label: 'AcmeNet',
              groupBy: DeviceGroupBy.vendor,
              totalCount: 1000,
              offlineCount: 800,
              onlineCount: 200,
              notSeen30dCount: 0,
              unknownCount: 0,
              fraction: 1.0,
            ),
          ],
        },
      );
    }

    testWidgets(
      'outage state renders Shift chrome, no AppBar, wave chart, and server group counts',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrap(
            DevicesScreen(
              initialSnapshot: outageSnapshot(),
              clock: () => _fixedNow,
            ),
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.byType(ShiftPageHeader), findsOneWidget);
        expect(find.byType(ShiftPillSearchField), findsOneWidget);
        expect(
          find.byType(ShiftPillSegmentedControl<DeviceGroupBy>),
          findsOneWidget,
        );

        expect(find.text('800 offline'), findsOneWidget);
        expect(find.text('200 online'), findsOneWidget);
        expect(find.text('1,000 devices'), findsOneWidget);
        expect(find.text('seen in the last 30 days'), findsOneWidget);
        expect(find.text('24 h ago'), findsOneWidget);
        expect(find.text('12 h ago'), findsOneWidget);
        expect(find.text('now'), findsOneWidget);

        // True server counts and subtitles rendered with custom SVG icons.
        expect(find.text('Access points'), findsOneWidget);
        expect(find.text('300 offline, 100 online'), findsOneWidget);
        expect(find.text('400'), findsOneWidget);
        expect(find.byType(DeviceIconWidget), findsNWidgets(3));

        // Site pill hidden when hasSiteTags is false.
        expect(find.text('Site'), findsNothing);

        // Switch to Vendor segment hides type icons and shows server vendor row.
        await tester.tap(find.text('Vendor'));
        await tester.pumpAndSettle();
        expect(find.text('AcmeNet'), findsOneWidget);
        expect(find.byType(DeviceIconWidget), findsNothing);

        // Scrollable list leaves room for ShiftFloatingTabBar.
        final listView = tester.widget<ListView>(
          find.byKey(const ValueKey<String>('devices_large_fleet_list')),
        );
        expect(listView.padding, const EdgeInsets.only(bottom: 96));
      },
    );

    testWidgets(
      'healthy fleet renders "All <online> devices are online" in dark mode',
      (tester) async {
        final healthy = DeviceFleetSnapshot(
          totalCount: 50000,
          offlineCount: 0,
          onlineCount: 50000,
          notSeen30dCount: 0,
          unknownCount: 0,
          wentOffline24h: List<int>.filled(24, 0),
          hasSiteTags: true,
          devices: const <DeviceRecord>[],
          asOf: _fixedNow,
        );

        await tester.pumpWidget(
          _wrap(
            DevicesScreen(initialSnapshot: healthy, clock: () => _fixedNow),
            brightness: Brightness.dark,
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.text('All 50,000 devices are online'), findsOneWidget);
        expect(find.text('50,000 online'), findsOneWidget);
        expect(find.text('Site'), findsOneWidget);
      },
    );
  });

  group('Group rawKeys persistence & Shift group/detail screens', () {
    test(
      'rawKeys survive fresh SrqlDevicesDataSource and avoid plural type bug',
      () async {
        final loadClient = _FakeHttpClient((query, _) {
          if (query.contains(
            'stats:"count() as devices by type,availability"',
          )) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{
                'type': 'Camera',
                'availability': 'available',
                'devices': 4,
              },
              <String, Object?>{
                'type': 'Server',
                'availability': 'unavailable',
                'devices': 2,
              },
            ]);
          }
          return _srqlJson(const <Map<String, Object?>>[]);
        });
        final initialSource = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: loadClient),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
        );
        final snapshot = await initialSource.loadFleet(now: _fixedNow);
        final types = snapshot.serverGroups[DeviceGroupBy.type]!;
        final cameras = types.firstWhere((g) => g.label == 'Cameras');
        final servers = types.firstWhere((g) => g.label == 'Servers');
        expect(cameras.rawKeys, contains('Camera'));
        expect(servers.rawKeys, contains('Server'));

        // Simulate router.dart creating a brand-new SrqlDevicesDataSource with
        // an empty _rawKeysByGroup cache.
        final freshClient = _FakeHttpClient((query, _) {
          if (query.contains('type:"Camera"')) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{
                'uid': 'cam-1',
                'hostname': 'cam-gate-01.example.invalid',
                'ip': '192.0.2.10',
                'type': 'Camera',
                'availability': 'available',
              },
            ]);
          }
          if (query.contains('type:"Server"')) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{
                'uid': 'srv-1',
                'hostname': 'srv-app-01.example.invalid',
                'ip': '198.51.100.20',
                'type': 'Server',
                'availability': 'unavailable',
              },
            ]);
          }
          return _srqlJson(const <Map<String, Object?>>[]);
        });
        final freshSource = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: freshClient),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
        );

        final camRows = await freshSource.loadGroupDevices(
          groupBy: DeviceGroupBy.type,
          groupKey: cameras.id,
          rawKeys: cameras.rawKeys,
          now: _fixedNow,
        );
        final srvRows = await freshSource.loadGroupDevices(
          groupBy: DeviceGroupBy.type,
          groupKey: servers.id,
          rawKeys: servers.rawKeys,
          now: _fixedNow,
        );

        expect(camRows.single.uid, 'cam-1');
        expect(srvRows.single.uid, 'srv-1');
        expect(freshClient.seenQueries.first, contains('type:"Camera"'));
        expect(freshClient.seenQueries.first, isNot(contains('"Cameras"')));
        expect(freshClient.seenQueries[1], contains('type:"Server"'));
        expect(freshClient.seenQueries[1], isNot(contains('"Servers"')));
      },
    );

    test(
      'loadGroupDevices falls back to singular LIKE when exact type returns 0',
      () async {
        final client = _FakeHttpClient((query, _) {
          if (query.contains('type:"%Camera%"')) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{
                'uid': 'cam-fallback',
                'hostname': 'cam-dock-02.example.invalid',
                'ip': '203.0.113.55',
                'type': 'IP Camera',
                'availability': 'available',
              },
            ]);
          }
          return _srqlJson(const <Map<String, Object?>>[]);
        });
        final freshSource = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: client),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
        );

        final rows = await freshSource.loadGroupDevices(
          groupBy: DeviceGroupBy.type,
          groupKey: 'Cameras',
          now: _fixedNow,
        );
        expect(rows.single.uid, 'cam-fallback');
        expect(
          client.seenQueries.any((q) => q.contains('type:"%Camera%"')),
          isTrue,
        );
      },
    );

    testWidgets(
      'DeviceGroupScreen renders Shift header, switcher, filter pills, and outage clusters',
      (tester) async {
        final devices = <DeviceRecord>[
          DeviceRecord(
            uid: 'ap-c1',
            hostname: 'ap-west-01.example.invalid',
            ip: '198.51.100.10',
            deviceType: 'access_point',
            availabilityState: 'unavailable',
            availabilityChangedAt: _fixedNow.subtract(
              const Duration(minutes: 16),
            ),
            model: 'AirNode Pro',
          ),
          DeviceRecord(
            uid: 'ap-c2',
            hostname: 'ap-west-02.example.invalid',
            ip: '198.51.100.11',
            deviceType: 'access_point',
            availabilityState: 'unavailable',
            availabilityChangedAt: _fixedNow.subtract(
              const Duration(minutes: 18),
            ),
            model: 'AirNode Pro',
          ),
          DeviceRecord(
            uid: 'ap-solo',
            hostname: 'ap-east-09.example.invalid',
            ip: '192.0.2.206',
            deviceType: 'access_point',
            availabilityState: 'unavailable',
            availabilityChangedAt: _fixedNow.subtract(
              const Duration(hours: 1, minutes: 19),
            ),
            model: 'WaveMesh 6',
          ),
          for (var i = 0; i < 18; i++)
            DeviceRecord(
              uid: 'ap-extra-$i',
              hostname: 'ap-extra-$i.example.invalid',
              ip: '192.0.2.${i + 10}',
              deviceType: 'access_point',
              availabilityState: 'unavailable',
              availabilityChangedAt: _fixedNow.subtract(Duration(hours: 3 + i)),
              model: 'WaveMesh 6',
            ),
          const DeviceRecord(
            uid: 'ap-on',
            hostname: 'ap-lobby-01.example.invalid',
            ip: '203.0.113.12',
            deviceType: 'access_point',
            availabilityState: 'available',
            model: 'AirNode Pro',
          ),
        ];

        await tester.pumpWidget(
          _wrap(
            DeviceGroupScreen(
              title: 'Access points',
              devices: devices,
              now: _fixedNow,
              totalCount: 400,
              offlineCount: 300,
              onlineCount: 100,
              groupBy: DeviceGroupBy.type,
              initialShowOnline: false,
            ),
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.text('400 access points'), findsOneWidget);
        expect(find.text('Offline 300'), findsOneWidget);
        expect(find.text('Online 100'), findsOneWidget);
        expect(find.text('All networks'), findsOneWidget);
        expect(find.text('All vendors'), findsOneWidget);
        expect(find.text('Went offline together'), findsOneWidget);
        expect(find.text('One by one'), findsOneWidget);
        expect(find.text('1 h 19 min'), findsOneWidget);

        // Tapping the cluster row opens individual devices without double
        // prefixing the title or re-clustering them infinitely.
        await tester.tap(find.text('2 access points'));
        await tester.pumpAndSettle();
        expect(find.text('2 access points'), findsOneWidget);
        expect(find.text('2 2 access points'), findsNothing);
        expect(find.text('Went offline together'), findsNothing);
        expect(find.byType(DeviceRow), findsNWidgets(2));
        expect(find.text('ap-west-01.example.invalid'), findsOneWidget);
        expect(find.text('ap-west-02.example.invalid'), findsOneWidget);

        // Pop back to the group screen and switch to Online.
        await tester.tap(find.byTooltip('Back'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Online 100'));
        await tester.pumpAndSettle();
        expect(find.text('ap-lobby-01.example.invalid'), findsOneWidget);
      },
    );

    testWidgets(
      'DeviceDetailScreen renders borderless Shift header, availability bar, port grid, and metric switcher',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final device = DeviceRecord(
          uid: 'rtr-1',
          hostname: 'edge-rtr-01.example.invalid',
          ip: '192.0.2.1',
          deviceType: 'router',
          availabilityState: 'available',
          availabilityChangedAt: _fixedNow.subtract(const Duration(days: 44)),
          tags: const <String, String>{'site': 'SITE01'},
        );
        final detail = DeviceDetailData(
          device: device,
          availabilityHistory: <DeviceAvailabilityEvent>[
            DeviceAvailabilityEvent(
              changedAt: _fixedNow.subtract(const Duration(days: 20)),
              available: false,
            ),
            DeviceAvailabilityEvent(
              changedAt: _fixedNow.subtract(
                const Duration(days: 20, hours: -2),
              ),
              available: true,
            ),
          ],
          ports: const <InterfaceRecord>[
            InterfaceRecord(
              deviceId: 'rtr-1',
              interfaceUid: 'p-1',
              ifIndex: 1,
              ifName: 'Port 1',
              ifAdminStatus: 1,
              ifOperStatus: 2,
              interfaceKind: 'wan',
            ),
            InterfaceRecord(
              deviceId: 'rtr-1',
              interfaceUid: 'p-2',
              ifIndex: 2,
              ifName: 'Port 2',
              ifAdminStatus: 1,
              ifOperStatus: 1,
            ),
            InterfaceRecord(
              deviceId: 'rtr-1',
              interfaceUid: 'p-3',
              ifIndex: 3,
              ifName: 'Port 3',
              ifAdminStatus: 1,
              ifOperStatus: 1,
              inErrors: 14,
            ),
          ],
          measures: const <DeviceMeasure>[
            DeviceMeasure(
              label: 'In',
              value: '592',
              unit: 'Mbit/s',
              samples: <double>[400, 480, 592, 540],
            ),
            DeviceMeasure(
              label: 'Out',
              value: '358',
              unit: 'Mbit/s',
              samples: <double>[180, 220, 358, 310],
            ),
          ],
        );

        await tester.pumpWidget(
          _wrap(
            DeviceDetailScreen(
              device: device,
              initialDetail: detail,
              now: _fixedNow,
            ),
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.byType(ShiftCircleButton), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('device_detail_hostname')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('device_availability_bar')),
          findsOneWidget,
        );
        expect(find.text('1 outage'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('device_port_tile_matrix')),
          findsOneWidget,
        );
        expect(find.text('All 3 ports'), findsOneWidget);
        expect(find.text('Traffic'), findsOneWidget);
        expect(find.text('Reply time'), findsOneWidget);
        expect(find.text('Errors'), findsOneWidget);
        expect(find.text('592'), findsOneWidget);
        expect(find.text('358'), findsOneWidget);

        // In and Out render side-by-side on one horizontal row, with no dashes.
        expect(find.text('—'), findsNothing);
        final inCenter = tester.getCenter(find.text('In'));
        final outCenter = tester.getCenter(find.text('Out'));
        expect((inCenter.dy - outCenter.dy).abs(), lessThan(4));
        expect(inCenter.dx, lessThan(outCenter.dx));
      },
    );

    testWidgets(
      'DeviceDetailScreen preserves port casing, omits missing Out dash, and middle-ellipsizes neighbor hostnames',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final device = DeviceRecord(
          uid: 'rtr-2',
          hostname: 'edge-rtr-01.example.invalid',
          ip: '192.0.2.1',
          deviceType: 'router',
          availabilityState: 'available',
          availabilityChangedAt: _fixedNow.subtract(const Duration(days: 14)),
          tags: const <String, String>{'site': 'North'},
        );
        final detail = DeviceDetailData(
          device: device,
          ports: const <InterfaceRecord>[
            InterfaceRecord(
              deviceId: 'rtr-2',
              interfaceUid: 'p-1',
              ifIndex: 1,
              ifName: 'Gi0/0/1',
              ifAdminStatus: 1,
              ifOperStatus: 2,
              interfaceKind: 'wan',
            ),
            InterfaceRecord(
              deviceId: 'rtr-2',
              interfaceUid: 'p-23',
              ifIndex: 23,
              ifName: 'Gi0/0/23',
              ifAdminStatus: 1,
              ifOperStatus: 1,
              inErrors: 180,
            ),
          ],
          portNeighbors: const <String, String>{
            'p-23': 'dist-sw-02.example.invalid',
          },
          measures: const <DeviceMeasure>[
            DeviceMeasure(
              label: 'Traffic',
              value: '3.48',
              unit: 'Gbit/s',
              samples: <double>[2.1, 3.48, 2.9],
            ),
          ],
        );

        await tester.pumpWidget(
          _wrap(
            DeviceDetailScreen(
              device: device,
              initialDetail: detail,
              now: _fixedNow,
            ),
          ),
        );

        expect(
          find.text('Gi0/0/1 is down, Gi0/0/23 has errors'),
          findsOneWidget,
        );
        expect(find.text('Gi0/0/1 is down, gi0/0/23 has errors'), findsNothing);
        expect(find.text('—'), findsNothing);
        expect(find.text('Out'), findsNothing);
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is MiddleEllipsisText &&
                w.text == 'Gi0/0/23, to dist-sw-02.example.invalid',
          ),
          findsOneWidget,
        );

        // Switching to Reply time with no reply sample also omits any dash.
        await tester.tap(find.text('Reply time'));
        await tester.pumpAndSettle();
        expect(find.text('—'), findsNothing);
      },
    );
  });

  group('UnackAlertBar swipe dismiss & count cap', () {
    List<AlertRecord> makeCriticalAlerts(int count) {
      return <AlertRecord>[
        for (var i = 0; i < count; i++)
          AlertRecord(
            id: 'crit-$i',
            title: 'Synthetic link down $i',
            severity: AlertSeverity.critical,
            status: AlertStatus.pending,
            deviceUid: 'dev-$i',
            triggeredAt: _fixedNow.subtract(Duration(minutes: i)),
          ),
      ];
    }

    testWidgets(
      'caps >99 as "99+ critical alerts" and dismisses on swipe left',
      (tester) async {
        var dismissCount = 0;
        await tester.pumpWidget(
          _wrap(
            Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: UnackAlertBar(
                  alerts: makeCriticalAlerts(100),
                  onShow: () {},
                  onAcknowledge: () {},
                  onDismiss: () => dismissCount++,
                ),
              ),
            ),
          ),
        );

        expect(find.text('99+ critical alerts'), findsOneWidget);
        expect(find.textContaining('need attention'), findsNothing);
        expect(find.byType(Dismissible), findsOneWidget);

        await tester.drag(find.byType(Dismissible), const Offset(-500, 0));
        await tester.pumpAndSettle();

        expect(dismissCount, 1);
        expect(find.text('99+ critical alerts'), findsNothing);
        expect(find.byType(Dismissible), findsNothing);
      },
    );

    testWidgets('dismisses cleanly on swipe right', (tester) async {
      var dismissCount = 0;
      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: UnackAlertBar(
                alerts: makeCriticalAlerts(3),
                onShow: () {},
                onAcknowledge: () {},
                onDismiss: () => dismissCount++,
              ),
            ),
          ),
        ),
      );

      expect(find.text('3 critical alerts'), findsOneWidget);

      await tester.drag(find.byType(Dismissible), const Offset(500, 0));
      await tester.pumpAndSettle();

      expect(dismissCount, 1);
      expect(find.text('3 critical alerts'), findsNothing);
      expect(find.byType(Dismissible), findsNothing);
    });
  });

  group('Group availability segment loading', () {
    test('loadGroupDevices filters availability:available separately from 100+ offline switches', () async {
      final client = _FakeHttpClient((query, _) {
        if (query.contains('availability:available')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'uid': 'sw-on-1',
              'hostname': 'sw-core-01.example.invalid',
              'ip': '192.0.2.11',
              'type': 'Switch',
              'availability': 'available',
            },
          ]);
        }
        if (query.contains('availability:unavailable') &&
            query.contains('sort:last_seen:desc')) {
          return _httpError(400, 'unsupported sort last_seen');
        }
        if (query.contains('availability:unavailable') &&
            query.contains('sort:hostname:asc')) {
          return _srqlJson(<Map<String, Object?>>[
            for (var i = 0; i < 100; i++)
              <String, Object?>{
                'uid': 'sw-off-$i',
                'hostname': 'sw-off-$i.example.invalid',
                'ip': '198.51.100.${i % 250 + 1}',
                'type': 'Switch',
                'availability': 'unavailable',
              },
          ]);
        }
        // Unfiltered query mimics the bug where all 100 rows are offline.
        return _srqlJson(<Map<String, Object?>>[
          for (var i = 0; i < 100; i++)
            <String, Object?>{
              'uid': 'sw-off-$i',
              'hostname': 'sw-off-$i.example.invalid',
              'ip': '198.51.100.${i % 250 + 1}',
              'type': 'Switch',
              'availability': 'unavailable',
            },
        ]);
      });

      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final onlineRows = await source.loadGroupDevices(
        groupBy: DeviceGroupBy.type,
        groupKey: 'Switches',
        rawKeys: const <String>['Switch'],
        availability: 'available',
        now: _fixedNow,
      );
      expect(onlineRows.single.uid, 'sw-on-1');
      expect(onlineRows.single.availabilityState, 'available');
      expect(
        effectiveDevicePresence(onlineRows.single, _fixedNow),
        DevicePresence.online,
      );
      expect(
        client.seenQueries.first,
        contains('availability:available sort:hostname:asc limit:100'),
      );

      final offlineRows = await source.loadGroupDevices(
        groupBy: DeviceGroupBy.type,
        groupKey: 'Switches',
        rawKeys: const <String>['Switch'],
        availability: 'unavailable',
        now: _fixedNow,
      );
      expect(offlineRows.length, 100);
      expect(
        client.seenQueries,
        contains(
          'in:devices type:"Switch" availability:unavailable '
          'availability_changed_at:>=2026-07-13T14:30:00Z '
          'sort:last_seen:desc limit:100',
        ),
      );
      expect(
        client.seenQueries.last,
        contains('availability:unavailable sort:hostname:asc limit:100'),
      );
    });

    testWidgets(
      'DeviceGroupScreen defaults to Online and fetches/caches Offline & Online segments',
      (tester) async {
        var onlineCalls = 0;
        var offlineCalls = 0;
        const onlineSwitch = DeviceRecord(
          uid: 'sw-on-1',
          hostname: 'sw-core-01.example.invalid',
          ip: '192.0.2.10',
          deviceType: 'switch',
          availabilityState: 'available',
        );
        final offlineSwitch = DeviceRecord(
          uid: 'sw-off-1',
          hostname: 'sw-edge-99.example.invalid',
          ip: '198.51.100.99',
          deviceType: 'switch',
          availabilityState: 'unavailable',
          availabilityChangedAt: _fixedNow.subtract(
            const Duration(minutes: 42),
          ),
        );

        await tester.pumpWidget(
          _wrap(
            DeviceGroupScreen(
              title: 'Switches',
              devices: const <DeviceRecord>[onlineSwitch],
              now: _fixedNow,
              totalCount: 150,
              offlineCount: 120,
              onlineCount: 30,
              groupBy: DeviceGroupBy.type,
              onLoadSegment: (online) async {
                if (online) {
                  onlineCalls++;
                  return const <DeviceRecord>[onlineSwitch];
                }
                offlineCalls++;
                return <DeviceRecord>[offlineSwitch];
              },
            ),
          ),
        );

        // Online pill appears first and is active by default.
        final onlinePos = tester.getTopLeft(find.text('Online 30'));
        final offlinePos = tester.getTopLeft(find.text('Offline 120'));
        expect(onlinePos.dx, lessThan(offlinePos.dx));
        expect(find.text('sw-core-01.example.invalid'), findsOneWidget);
        expect(find.text('sw-edge-99.example.invalid'), findsNothing);
        expect(onlineCalls, 0);
        expect(offlineCalls, 0);

        // Tap Offline -> fetches offline segment from server and renders it.
        await tester.tap(find.text('Offline 120'));
        await tester.pumpAndSettle();
        expect(offlineCalls, 1);
        expect(find.text('sw-edge-99.example.invalid'), findsOneWidget);
        expect(find.text('sw-core-01.example.invalid'), findsNothing);

        // Tap Online -> instant cached return, no extra fetch.
        await tester.tap(find.text('Online 30'));
        await tester.pumpAndSettle();
        expect(onlineCalls, 0);
        expect(offlineCalls, 1);
        expect(find.text('sw-core-01.example.invalid'), findsOneWidget);
      },
    );

    testWidgets(
      'DeviceGroupScreen fetches the active segment when the preloaded sample only holds the other segment',
      (tester) async {
        var offlineCalls = 0;
        const onlineSwitch = DeviceRecord(
          uid: 'sw-on-2',
          hostname: 'sw-core-02.example.invalid',
          ip: '192.0.2.20',
          deviceType: 'switch',
          availabilityState: 'available',
        );
        final offlineSwitch = DeviceRecord(
          uid: 'sw-off-2',
          hostname: 'sw-edge-98.example.invalid',
          ip: '198.51.100.98',
          deviceType: 'switch',
          availabilityState: 'unavailable',
          availabilityChangedAt: _fixedNow.subtract(const Duration(minutes: 5)),
        );

        await tester.pumpWidget(
          _wrap(
            DeviceGroupScreen(
              title: 'Switches',
              devices: const <DeviceRecord>[onlineSwitch],
              now: _fixedNow,
              totalCount: 11,
              offlineCount: 10,
              onlineCount: 1,
              groupBy: DeviceGroupBy.type,
              initialShowOnline: false,
              onLoadSegment: (online) async {
                if (!online) offlineCalls++;
                return online
                    ? const <DeviceRecord>[onlineSwitch]
                    : <DeviceRecord>[offlineSwitch];
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(offlineCalls, 1);
        expect(find.text('sw-edge-98.example.invalid'), findsOneWidget);
        expect(find.text('sw-core-02.example.invalid'), findsNothing);
      },
    );

    testWidgets(
      '3 offline controllers sharing availabilityChangedAt list directly and open DeviceDetailScreen',
      (tester) async {
        final sharedOutageTime = _fixedNow.subtract(
          const Duration(minutes: 12),
        );
        final controllers = <DeviceRecord>[
          for (var i = 1; i <= 3; i++)
            DeviceRecord(
              uid: 'ctrl-$i',
              hostname: 'ctrl-0$i.example.invalid',
              ip: '198.51.100.${i + 20}',
              deviceType: 'controller',
              availabilityState: 'unavailable',
              availabilityChangedAt: sharedOutageTime,
            ),
        ];

        await tester.pumpWidget(
          _wrap(
            DeviceGroupScreen(
              title: 'Controllers',
              devices: controllers,
              now: _fixedNow,
              totalCount: 3,
              offlineCount: 3,
              onlineCount: 0,
              groupBy: DeviceGroupBy.type,
            ),
          ),
        );

        expect(find.text('3 controllers'), findsOneWidget);
        expect(find.text('Went offline together'), findsNothing);
        expect(find.text('3 3 controllers'), findsNothing);
        expect(find.byType(DeviceRow), findsNWidgets(3));
        expect(find.text('ctrl-01.example.invalid'), findsOneWidget);
        expect(find.text('ctrl-02.example.invalid'), findsOneWidget);
        expect(find.text('ctrl-03.example.invalid'), findsOneWidget);

        await tester.tap(find.text('ctrl-02.example.invalid'));
        await tester.pumpAndSettle();
        expect(find.byType(DeviceDetailScreen), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('device_detail_hostname')),
          findsOneWidget,
        );
      },
    );
  });
  group('Device detail metrics, errors and stars', () {
    const uid = 'sr:00000000-0000-4000-8000-0000000000d1';
    const port = InterfaceRecord(
      deviceId: uid,
      interfaceUid: 'ifindex:7',
      ifIndex: 7,
      ifName: 'ge-0/0/7',
      ifOperStatus: 2,
    );

    test(
      'loadPortSeries returns no samples on HTTP 400 and rethrows other errors',
      () async {
        var status = 400;
        final client = _FakeHttpClient(
          (_, _) => _httpError(status, 'unsupported series'),
        );
        final source = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: client),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
        );

        final points = await source.loadPortSeries(
          uid,
          port,
          range: PortTimeRange.last1h,
        );
        expect(points, isEmpty);
        expect(client.seenQueries, hasLength(1));

        status = 503;
        await expectLater(
          source.loadPortSeries(uid, port, range: PortTimeRange.last1h),
          throwsA(isA<MobileHttpException>()),
        );
      },
    );

    testWidgets(
      'PortDetailScreen shows why the series failed above the retry',
      (tester) async {
        _usePhoneViewport(tester);
        var attempts = 0;
        final source = _ScriptedDevicesSource(
          portSeries: (_) async {
            attempts++;
            throw StateError('traffic series unavailable');
          },
        );

        await tester.pumpWidget(
          _wrap(
            PortDetailScreen(
              deviceUid: uid,
              deviceName: 'host01.example.com',
              classifiedPort: const ClassifiedPort(port: port),
              dataSource: source,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final error = find.byKey(const ValueKey<String>('port_series_error'));
        expect(error, findsOneWidget);
        expect(
          tester.widget<Text>(error).data,
          contains('traffic series unavailable'),
        );
        await tester.tap(find.text('Try again'));
        await tester.pumpAndSettle();
        expect(attempts, 2);
      },
    );

    testWidgets(
      'DeviceDetailScreen opens on System when only CPU and memory load',
      (tester) async {
        _usePhoneViewport(tester);
        await tester.pumpWidget(
          _wrap(
            DeviceDetailScreen(
              device: const DeviceRecord(uid: uid),
              initialDetail: const DeviceDetailData(
                device: DeviceRecord(uid: uid, hostname: 'host01.example.com'),
                measures: <DeviceMeasure>[
                  DeviceMeasure(
                    label: 'CPU',
                    value: '37',
                    unit: '%',
                    samples: <double>[20, 37],
                  ),
                ],
              ),
              now: _fixedNow,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('CPU'), findsOneWidget);
        expect(find.textContaining('No traffic samples'), findsNothing);
      },
    );

    testWidgets(
      'DeviceDetailScreen keeps shown metrics and reports a failed range change',
      (tester) async {
        _usePhoneViewport(tester);
        var fail = true;
        final source = _ScriptedDevicesSource(
          measures: (range) async {
            if (fail) throw StateError('metrics backend busy');
            return const <DeviceMeasure>[
              DeviceMeasure(
                label: 'CPU',
                value: '64',
                unit: '%',
                samples: <double>[50, 64],
              ),
            ];
          },
        );

        await tester.pumpWidget(
          _wrap(
            DeviceDetailScreen(
              device: const DeviceRecord(uid: uid),
              initialDetail: const DeviceDetailData(
                device: DeviceRecord(uid: uid, hostname: 'host01.example.com'),
                measures: <DeviceMeasure>[
                  DeviceMeasure(
                    label: 'CPU',
                    value: '37',
                    unit: '%',
                    samples: <double>[20, 37],
                  ),
                ],
              ),
              dataSource: source,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('24 hours'));
        await tester.pumpAndSettle();

        final banner = find.byKey(
          const ValueKey<String>('device_metrics_error_banner'),
        );
        expect(banner, findsOneWidget);
        expect(find.text('37'), findsOneWidget);
        expect(find.text('24 hours'), findsOneWidget);

        fail = false;
        await tester.tap(
          find.descendant(of: banner, matching: find.text('Try again')),
        );
        await tester.pumpAndSettle();

        expect(source.measureRanges, <PortTimeRange>[
          PortTimeRange.last7d,
          PortTimeRange.last7d,
        ]);
        expect(banner, findsNothing);
        expect(find.text('64'), findsOneWidget);
        expect(find.text('7 days'), findsOneWidget);
      },
    );

    testWidgets(
      'DeviceDetailScreen falls back to the loaded range when a quick second range change fails',
      (tester) async {
        _usePhoneViewport(tester);
        final pending = <PortTimeRange, Completer<List<DeviceMeasure>>>{};
        final source = _ScriptedDevicesSource(
          measures: (range) {
            final completer = Completer<List<DeviceMeasure>>();
            pending[range] = completer;
            return completer.future;
          },
        );

        await tester.pumpWidget(
          _wrap(
            DeviceDetailScreen(
              device: const DeviceRecord(uid: uid),
              initialDetail: const DeviceDetailData(
                device: DeviceRecord(uid: uid, hostname: 'host01.example.com'),
                measures: <DeviceMeasure>[
                  DeviceMeasure(
                    label: 'CPU',
                    value: '37',
                    unit: '%',
                    samples: <double>[20, 37],
                  ),
                ],
              ),
              dataSource: source,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('24 hours'));
        await tester.pump();
        await tester.tap(find.text('7 days'));
        await tester.pump();
        expect(source.measureRanges, <PortTimeRange>[
          PortTimeRange.last7d,
          PortTimeRange.last1h,
        ]);

        pending[PortTimeRange.last1h]!.completeError(
          StateError('metrics backend busy'),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('device_metrics_error_banner')),
          findsOneWidget,
        );
        expect(find.text('37'), findsOneWidget);
        expect(find.text('24 hours'), findsOneWidget);
        expect(find.text('7 days'), findsNothing);
      },
    );

    test(
      'loadFleet removes >30-day stale devices from each breakdown group',
      () async {
        final client = _FakeHttpClient((query, _) {
          if (query.contains('stats:"count() as devices by availability"')) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{'availability': 'available', 'devices': 500},
              <String, Object?>{'availability': 'unavailable', 'devices': 300},
            ]);
          }
          if (query.contains(
            'stats:"count() as devices by type,availability"',
          )) {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{
                'type': 'switch',
                'availability': 'available',
                'devices': 200,
              },
              <String, Object?>{
                'type': 'switch',
                'availability': 'unavailable',
                'devices': 250,
              },
              <String, Object?>{
                'type': 'printer',
                'availability': 'available',
                'devices': 300,
              },
              <String, Object?>{
                'type': 'printer',
                'availability': 'unavailable',
                'devices': 50,
              },
            ]);
          }
          if (query ==
              'in:devices availability:unavailable '
                  'availability_changed_at:<2026-07-13T14:30:00Z '
                  'stats:"count() as devices" limit:1') {
            return _srqlScalarJson('devices', 120);
          }
          if (query ==
              'in:devices availability:unavailable '
                  'availability_changed_at:<2026-07-13T14:30:00Z '
                  'stats:"count() as devices by type" limit:500') {
            return _srqlJson(<Map<String, Object?>>[
              <String, Object?>{'type': 'switch', 'devices': 100},
              <String, Object?>{'type': 'printer', 'devices': 20},
            ]);
          }
          return _srqlJson(const <Map<String, Object?>>[]);
        });
        final source = SrqlDevicesDataSource(
          api: ServiceRadarApi(httpClient: client),
          baseUri: _baseUri,
          auth: const StaticApiAuth('synthetic-token'),
        );

        final snapshot = await source.loadFleet(now: _fixedNow);

        expect(snapshot.totalCount, 680);
        expect(snapshot.offlineCount, 180);
        final groups = {
          for (final g in snapshot.serverGroups[DeviceGroupBy.type]!)
            g.label: g,
        };
        expect(groups['Switches']!.offlineCount, 150);
        expect(groups['Switches']!.totalCount, 350);
        expect(groups['Switches']!.notSeen30dCount, 100);
        expect(groups['Printers']!.offlineCount, 30);
        expect(groups['Printers']!.totalCount, 330);
        expect(
          groups.values.fold<int>(0, (sum, g) => sum + g.totalCount),
          snapshot.totalCount,
        );
      },
    );

    test('loadGroupDevices offline drops the 30-day cutoff only when the server rejects it', () async {
      final client = _FakeHttpClient((query, _) {
        if (query.contains('availability_changed_at')) {
          return _httpError(400, 'unknown field availability_changed_at');
        }
        return _srqlJson(<Map<String, Object?>>[
          <String, Object?>{'uid': 'dev-off-1', 'availability': 'unavailable'},
        ]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final rows = await source.loadGroupDevices(
        groupBy: DeviceGroupBy.vendor,
        groupKey: 'AcmeNet',
        now: _fixedNow,
        availability: 'unavailable',
      );

      expect(rows.single.uid, 'dev-off-1');
      expect(client.seenQueries, <String>[
        'in:devices vendor_name:"AcmeNet" availability:unavailable '
            'availability_changed_at:>=2026-07-13T14:30:00Z '
            'sort:last_seen:desc limit:100',
        'in:devices vendor_name:"AcmeNet" availability:unavailable '
            'sort:hostname:asc limit:100',
      ]);
    });

    test('loadDeviceMeasures sends the sysmon contract queries and orders samples oldest first', () async {
      final client = _FakeHttpClient((query, _) {
        if (query.contains('metric_type:"sysmon.memory"')) {
          return _httpError(400, 'unsupported metric_type');
        }
        return _srqlJson(<Map<String, Object?>>[
          <String, Object?>{
            'timestamp': '2026-08-12T14:25:00Z',
            'series': null,
            'value': 41.6,
          },
          <String, Object?>{
            'timestamp': '2026-08-12T14:20:00Z',
            'series': null,
            'value': 12.0,
          },
          <String, Object?>{
            'timestamp': '2026-08-12T14:15:00Z',
            'series': null,
            'value': null,
          },
        ]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final measures = await source.loadDeviceMeasures(
        uid,
        range: PortTimeRange.last6h,
      );

      // Matches `device_cpu_last_6h` in contracts/mobile.
      expect(
        client.seenQueries,
        contains(
          'in:timeseries_metrics '
          'device_id:"sr:00000000-0000-4000-8000-0000000000d1" '
          'metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" '
          'time:last_6h bucket:5m agg:avg sort:timestamp:desc',
        ),
      );
      expect(
        client.seenQueries,
        contains(
          'in:timeseries_metrics '
          'device_id:"sr:00000000-0000-4000-8000-0000000000d1" '
          'metric_type:"sysmon.memory" metric_name:"memory.used_percent" '
          'time:last_6h bucket:5m agg:avg sort:timestamp:desc',
        ),
      );
      expect(measures, hasLength(1));
      expect(measures.single.label, 'CPU');
      expect(measures.single.samples, <double>[12.0, 41.6]);
      expect(measures.single.value, '42');
      expect(measures.single.unit, '%');
    });

    test('loadDeviceDetail carries measures for the requested range', () async {
      final client = _FakeHttpClient((query, _) {
        if (query.startsWith('in:timeseries_metrics')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'timestamp': '2026-08-12T14:00:00Z',
              'series': null,
              'value': 5.26,
            },
          ]);
        }
        return _srqlJson(const <Map<String, Object?>>[]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final detail = await source.loadDeviceDetail(
        uid,
        range: PortTimeRange.last1h,
      );

      expect(detail.measures.map((m) => m.label), <String>['CPU', 'Memory']);
      expect(detail.measures.first.value, '5.3');
      final metricQueries = client.seenQueries
          .where((q) => q.startsWith('in:timeseries_metrics'))
          .toList();
      expect(metricQueries, hasLength(2));
      expect(
        metricQueries,
        everyElement(contains('time:last_1h bucket:1m agg:avg')),
      );
    });

    test('loadSegmentDevices(online) falls back when the multi-column sort returns HTTP 400', () async {
      final client = _FakeHttpClient((query, _) {
        if (query.contains('sort:hostname:asc,ip:asc,uid:asc')) {
          return _httpError(400, 'unsupported sort');
        }
        if (query ==
            'in:devices availability:available sort:hostname:asc limit:100') {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'uid': 'sr:on-1',
              'hostname': 'host01.example.com',
              'ip': '192.0.2.21',
              'availability': 'available',
            },
          ]);
        }
        return _httpError(500, 'unexpected query');
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final rows = await source.loadSegmentDevices(
        online: true,
        now: _fixedNow,
      );

      expect(rows.map((d) => d.uid), <String>['sr:on-1']);
      expect(client.seenQueries, hasLength(2));
    });

    testWidgets(
      'DeviceDetailScreen shows an error with retry when the first load fails',
      (tester) async {
        _usePhoneViewport(tester);
        var attempts = 0;
        final source = _ScriptedDevicesSource(
          detail: (id, _) async {
            attempts++;
            if (attempts == 1) throw StateError('detail unavailable');
            return DeviceDetailData(
              device: DeviceRecord(uid: id, hostname: 'host01.example.com'),
            );
          },
        );

        await tester.pumpWidget(
          _wrap(
            DeviceDetailScreen(
              device: const DeviceRecord(uid: uid),
              dataSource: source,
              now: _fixedNow,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(ShiftErrorView), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('device_detail_list')),
          findsNothing,
        );

        await tester.tap(find.text('Try again'));
        await tester.pumpAndSettle();

        expect(attempts, 2);
        expect(find.byType(ShiftErrorView), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('device_detail_error_banner')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('device_detail_list')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'DeviceDetailScreen keeps shown detail and adds a retry banner when a refresh fails',
      (tester) async {
        _usePhoneViewport(tester);
        var attempts = 0;
        final source = _ScriptedDevicesSource(
          detail: (id, _) async {
            attempts++;
            throw StateError('refresh unavailable');
          },
        );

        await tester.pumpWidget(
          _wrap(
            DeviceDetailScreen(
              device: const DeviceRecord(uid: uid),
              initialDetail: const DeviceDetailData(
                device: DeviceRecord(uid: uid, hostname: 'host01.example.com'),
              ),
              dataSource: source,
              now: _fixedNow,
            ),
          ),
        );
        expect(attempts, 0);

        await tester.tap(find.byTooltip('More options'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Refresh'));
        await tester.pumpAndSettle();

        expect(attempts, 1);
        final banner = find.byKey(
          const ValueKey<String>('device_detail_error_banner'),
        );
        expect(banner, findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('device_detail_hostname')),
          findsOneWidget,
        );

        await tester.tap(
          find.descendant(of: banner, matching: find.text('Try again')),
        );
        await tester.pumpAndSettle();
        expect(attempts, 2);
      },
    );

    testWidgets(
      'DeviceDetailScreen ignores a slower response for an earlier range',
      (tester) async {
        _usePhoneViewport(tester);
        final pending = <PortTimeRange, Completer<List<DeviceMeasure>>>{};
        final source = _ScriptedDevicesSource(
          measures: (range) {
            final completer = Completer<List<DeviceMeasure>>();
            pending[range] = completer;
            return completer.future;
          },
        );

        await tester.pumpWidget(
          _wrap(
            DeviceDetailScreen(
              device: const DeviceRecord(uid: uid),
              initialDetail: const DeviceDetailData(
                device: DeviceRecord(uid: uid, hostname: 'host01.example.com'),
              ),
              dataSource: source,
              now: _fixedNow,
            ),
          ),
        );
        await tester.tap(find.text('System'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('24 hours'));
        await tester.pump();
        await tester.tap(find.text('7 days'));
        await tester.pump();
        expect(source.measureRanges, <PortTimeRange>[
          PortTimeRange.last7d,
          PortTimeRange.last1h,
        ]);

        pending[PortTimeRange.last1h]!.complete(const <DeviceMeasure>[
          DeviceMeasure(
            label: 'CPU',
            value: '37',
            unit: '%',
            samples: <double>[30, 37],
          ),
        ]);
        await tester.pumpAndSettle();
        pending[PortTimeRange.last7d]!.complete(const <DeviceMeasure>[
          DeviceMeasure(
            label: 'CPU',
            value: '83',
            unit: '%',
            samples: <double>[80, 83],
          ),
        ]);
        await tester.pumpAndSettle();

        expect(find.text('1 hour'), findsOneWidget);
        expect(find.text('37'), findsOneWidget);
        expect(find.text('83'), findsNothing);
      },
    );

    testWidgets('DeviceDetailScreen restores and persists the device star', (
      tester,
    ) async {
      _usePhoneViewport(tester);
      final persisted = <bool>[];

      await tester.pumpWidget(
        _wrap(
          DeviceDetailScreen(
            device: const DeviceRecord(uid: uid),
            initialDetail: const DeviceDetailData(
              device: DeviceRecord(uid: uid, hostname: 'host01.example.com'),
            ),
            now: _fixedNow,
            loadStarred: () async => true,
            onStarredChanged: (starred) async => persisted.add(starred),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byTooltip('Unstar device'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('device_detail_star_button')),
      );
      await tester.pumpAndSettle();

      expect(persisted, <bool>[false]);
      expect(find.byTooltip('Star device'), findsOneWidget);
    });

    test('InstallationStore keeps starred devices per installation and wipes them on sign-out', () async {
      final store = InstallationStore(InMemoryKeyValueStore());

      await store.setDeviceStarred('inst-a', 'sr:dev-1', starred: true);
      await store.setDeviceStarred('inst-a', 'sr:dev-2', starred: true);
      await store.setDeviceStarred('inst-b', 'sr:dev-3', starred: true);
      await store.setDeviceStarred('inst-a', 'sr:dev-1', starred: false);

      expect(await store.loadStarredDeviceUids('inst-a'), <String>{'sr:dev-2'});
      expect(await store.loadStarredDeviceUids('inst-b'), <String>{'sr:dev-3'});

      await store.wipeForSignOut('inst-a');

      expect(await store.loadStarredDeviceUids('inst-a'), isEmpty);
      expect(await store.loadStarredDeviceUids('inst-b'), <String>{'sr:dev-3'});
    });

    testWidgets(
      'DeviceGroupScreen does not refetch a preloaded segment that came back empty',
      (tester) async {
        _usePhoneViewport(tester);
        var calls = 0;

        await tester.pumpWidget(
          _wrap(
            DeviceGroupScreen(
              title: 'Switches',
              devices: const <DeviceRecord>[],
              now: _fixedNow,
              totalCount: 5,
              offlineCount: 0,
              onlineCount: 5,
              groupBy: DeviceGroupBy.type,
              preloadedSegmentOnline: true,
              onLoadSegment: (online) async {
                calls++;
                return const <DeviceRecord>[];
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(calls, 0);
      },
    );

    testWidgets(
      'DeviceGroupScreen reports the server total when the loaded segment is a subset',
      (tester) async {
        _usePhoneViewport(tester);
        final online = <DeviceRecord>[
          for (var i = 1; i <= 3; i++)
            DeviceRecord(
              uid: 'sr:sw-$i',
              hostname: 'host0$i.example.com',
              ip: '192.0.2.${i + 30}',
              deviceType: 'switch',
              availabilityState: 'available',
            ),
        ];

        await tester.pumpWidget(
          _wrap(
            DeviceGroupScreen(
              title: 'Switches',
              devices: online,
              now: _fixedNow,
              totalCount: 1200,
              offlineCount: 200,
              onlineCount: 1000,
              groupBy: DeviceGroupBy.type,
              preloadedSegmentOnline: true,
              onLoadSegment: (_) async => online,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('group_cap_notice')),
          findsOneWidget,
        );
        expect(
          find.text('Showing first 3 of 1,000. Search to narrow down.'),
          findsOneWidget,
        );
      },
    );
  });

  group('Devices caching & fast load', () {
    test('loadFleet skips per-dimension stale queries when staleCount is 0 and caches fleet', () async {
      final client = _FakeHttpClient((query, _) {
        if (query.contains('stats:"count() as devices"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{'devices': 0},
          ]);
        }
        if (query.contains('stats:"count() as devices by availability"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{'availability': 'available', 'devices': 200},
            <String, Object?>{'availability': 'unavailable', 'devices': 5},
          ]);
        }
        return _srqlJson(const <Map<String, Object?>>[]);
      });
      final source = SrqlDevicesDataSource(
        api: ServiceRadarApi(httpClient: client),
        baseUri: _baseUri,
        auth: const StaticApiAuth('synthetic-token'),
      );

      final snapshot = await source.loadFleet(now: _fixedNow);

      expect(source.cachedFleet, same(snapshot));
      expect(source.cachedFleetAt, _fixedNow);
      // 9 Phase 1 queries only; none of the 5 Phase 2 stale queries ran.
      expect(client.seenQueries, hasLength(9));
      expect(
        client.seenQueries.any(
          (q) =>
              q.contains('stats:"count() as devices by') &&
              q.contains('availability_changed_at:<'),
        ),
        isFalse,
      );
      expect(
        client.seenQueries.any(
          (q) =>
              q.contains('availability_changed_at:<') && !q.contains('stats:'),
        ),
        isFalse,
      );

      // loadSegmentDevices caches for 60s.
      await source.loadSegmentDevices(online: true, now: _fixedNow);
      final queriesAfterFirst = client.seenQueries.length;
      await source.loadSegmentDevices(
        online: true,
        now: _fixedNow.add(const Duration(seconds: 30)),
      );
      expect(client.seenQueries.length, queriesAfterFirst);
    });

    testWidgets(
      'DevicesScreen renders fresh cachedFleet immediately without skeleton or refetch',
      (tester) async {
        _usePhoneViewport(tester);
        final cached = DeviceFleetSnapshot(
          totalCount: 40,
          offlineCount: 2,
          onlineCount: 38,
          notSeen30dCount: 0,
          unknownCount: 0,
          wentOffline24h: List<int>.filled(24, 0),
          hasSiteTags: false,
          devices: const <DeviceRecord>[],
          asOf: _fixedNow,
        );
        final source = _ScriptedDevicesSource(
          cachedFleet: cached,
          cachedFleetAt: _fixedNow.subtract(const Duration(seconds: 20)),
          fleet: (_) async => cached,
        );

        await tester.pumpWidget(
          _wrap(DevicesScreen(dataSource: source, clock: () => _fixedNow)),
        );

        // Immediately visible with zero skeleton and zero refetch.
        expect(find.text('2 offline'), findsOneWidget);
        expect(find.byType(ShiftSkeleton), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('devices_refreshing_indicator')),
          findsNothing,
        );
        expect(source.loadFleetCalls, 0);
      },
    );

    testWidgets(
      'DevicesScreen keeps stale cachedFleet visible during silent refresh and transient error',
      (tester) async {
        _usePhoneViewport(tester);
        final completer = Completer<DeviceFleetSnapshot>();
        final cached = DeviceFleetSnapshot(
          totalCount: 60,
          offlineCount: 4,
          onlineCount: 56,
          notSeen30dCount: 0,
          unknownCount: 0,
          wentOffline24h: List<int>.filled(24, 0),
          hasSiteTags: false,
          devices: const <DeviceRecord>[],
          asOf: _fixedNow.subtract(const Duration(minutes: 2)),
        );
        final source = _ScriptedDevicesSource(
          cachedFleet: cached,
          cachedFleetAt: _fixedNow.subtract(const Duration(minutes: 2)),
          fleet: (_) => completer.future,
        );

        await tester.pumpWidget(
          _wrap(DevicesScreen(dataSource: source, clock: () => _fixedNow)),
        );

        expect(find.text('4 offline'), findsOneWidget);
        expect(find.byType(ShiftSkeleton), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('devices_refreshing_indicator')),
          findsOneWidget,
        );
        expect(source.loadFleetCalls, 1);

        completer.completeError(Exception('temporary offline'));
        await tester.pumpAndSettle();

        expect(find.text('4 offline'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('devices_stale_banner')),
          findsOneWidget,
        );
        expect(find.byType(ShiftErrorView), findsNothing);
      },
    );
  });
}
