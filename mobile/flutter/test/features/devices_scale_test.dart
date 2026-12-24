import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/unack_alert_bar.dart';
import 'package:serviceradar_mobile/core/models/alert.dart';
import 'package:serviceradar_mobile/core/models/device.dart';
import 'package:serviceradar_mobile/core/network/http_transport.dart';
import 'package:serviceradar_mobile/core/network/serviceradar_api.dart';
import 'package:serviceradar_mobile/features/devices/devices.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/device_icon_widget.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';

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

Widget _wrap(Widget child, {Brightness brightness = Brightness.light}) {
  return MaterialApp(
    theme: buildShiftTheme(brightness, TargetPlatform.iOS),
    home: child,
  );
}

void main() {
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
            <String, Object?>{'availability': 'available', 'devices': 50700},
            <String, Object?>{'availability': 'unavailable', 'devices': 12},
            <String, Object?>{'availability': 'unknown', 'devices': 48},
          ]);
        }
        if (query.contains('stats:"count() as devices by type,availability"')) {
          return _srqlJson(<Map<String, Object?>>[
            <String, Object?>{
              'type': 'ap',
              'availability': 'unavailable',
              'devices': 4,
            },
            <String, Object?>{
              'type': 'access_point',
              'availability': 'available',
              'devices': 11896,
            },
            <String, Object?>{
              'type': 'switch',
              'availability': 'unavailable',
              'devices': 8,
            },
            <String, Object?>{
              'type': 'switch',
              'availability': 'available',
              'devices': 5992,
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
              'devices': 9,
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
              'devices': 50760,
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
        accessToken: 'synthetic-token',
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
      expect(snapshot.totalCount, 50760);
      expect(snapshot.onlineCount, 50700);
      expect(snapshot.offlineCount, 12);
      expect(snapshot.unknownCount, 48);

      // No non-empty site tags -> hasSiteTags stays false.
      expect(snapshot.hasSiteTags, isFalse);
      expect(snapshot.serverGroups.containsKey(DeviceGroupBy.site), isFalse);

      // Network HTTP 400 omitted gracefully so UI can derive /24 locally.
      expect(snapshot.serverGroups.containsKey(DeviceGroupBy.network), isFalse);

      // Type groups merged `ap` + `access_point` under "Access points".
      final typeGroups = snapshot.serverGroups[DeviceGroupBy.type]!;
      expect(typeGroups.first.label, 'Switches');
      expect(typeGroups.first.offlineCount, 8);
      expect(typeGroups.first.onlineCount, 5992);
      expect(typeGroups[1].label, 'Access points');
      expect(typeGroups[1].offlineCount, 4);
      expect(typeGroups[1].onlineCount, 11896);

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
        accessToken: 'expired-token',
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
          accessToken: 'synthetic-token',
        );

        final detail = await source.loadDeviceDetail('dev-42');
        expect(detail.device.uid, 'dev-42');
        expect(detail.device.hostname, 'core-01.example.invalid');
        expect(detail.openAlerts.length, 1);
        expect(detail.availabilityHistory, isEmpty);
        expect(detail.ports, isEmpty);
      },
    );
  });

  group('Shift Devices visual fidelity', () {
    DeviceFleetSnapshot outageSnapshot({bool hasSiteTags = false}) {
      final buckets = List<int>.filled(24, 0);
      buckets[14] = 80;
      buckets[21] = 160;
      buckets[23] = 640;

      return DeviceFleetSnapshot(
        totalCount: 1300,
        offlineCount: 1020,
        onlineCount: 280,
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
              totalCount: 420,
              offlineCount: 324,
              onlineCount: 96,
              notSeen30dCount: 0,
              unknownCount: 0,
              fraction: 1.0,
            ),
            DeviceGroupSummary(
              id: 'Switches',
              label: 'Switches',
              groupBy: DeviceGroupBy.type,
              totalCount: 260,
              offlineCount: 202,
              onlineCount: 58,
              notSeen30dCount: 0,
              unknownCount: 0,
              fraction: 0.62,
            ),
            DeviceGroupSummary(
              id: 'Servers',
              label: 'Servers',
              groupBy: DeviceGroupBy.type,
              totalCount: 90,
              offlineCount: 52,
              onlineCount: 38,
              notSeen30dCount: 0,
              unknownCount: 0,
              fraction: 0.16,
            ),
          ],
          DeviceGroupBy.vendor: <DeviceGroupSummary>[
            DeviceGroupSummary(
              id: 'AcmeNet',
              label: 'AcmeNet',
              groupBy: DeviceGroupBy.vendor,
              totalCount: 1300,
              offlineCount: 1020,
              onlineCount: 280,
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
            DevicesScreen(initialSnapshot: outageSnapshot(), now: _fixedNow),
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.byType(ShiftPageHeader), findsOneWidget);
        expect(find.byType(ShiftPillSearchField), findsOneWidget);
        expect(
          find.byType(ShiftPillSegmentedControl<DeviceGroupBy>),
          findsOneWidget,
        );

        expect(find.text('1,020 offline'), findsOneWidget);
        expect(find.text('280 online'), findsOneWidget);
        expect(find.text('1,300 devices'), findsOneWidget);
        expect(find.text('seen in the last 30 days'), findsOneWidget);
        expect(find.text('24 h ago'), findsOneWidget);
        expect(find.text('12 h ago'), findsOneWidget);
        expect(find.text('now'), findsOneWidget);

        // True server counts and subtitles rendered with custom SVG icons.
        expect(find.text('Access points'), findsOneWidget);
        expect(find.text('324 offline, 96 online'), findsOneWidget);
        expect(find.text('420'), findsOneWidget);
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
          totalCount: 50760,
          offlineCount: 0,
          onlineCount: 50760,
          notSeen30dCount: 0,
          unknownCount: 0,
          wentOffline24h: List<int>.filled(24, 0),
          hasSiteTags: true,
          devices: const <DeviceRecord>[],
          asOf: _fixedNow,
        );

        await tester.pumpWidget(
          _wrap(
            DevicesScreen(initialSnapshot: healthy, now: _fixedNow),
            brightness: Brightness.dark,
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.text('All 50,760 devices are online'), findsOneWidget);
        expect(find.text('50,760 online'), findsOneWidget);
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
          accessToken: 'synthetic-token',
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
          accessToken: 'synthetic-token',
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
          accessToken: 'synthetic-token',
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
              totalCount: 420,
              offlineCount: 324,
              onlineCount: 96,
              groupBy: DeviceGroupBy.type,
              initialShowOnline: false,
            ),
          ),
        );

        expect(find.byType(AppBar), findsNothing);
        expect(find.text('420 access points'), findsOneWidget);
        expect(find.text('Offline 324'), findsOneWidget);
        expect(find.text('Online 96'), findsOneWidget);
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
        await tester.tap(find.text('Online 96'));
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
        accessToken: 'synthetic-token',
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
        client.seenQueries.any(
          (q) => q.contains('availability:unavailable sort:last_seen:desc'),
        ),
        isTrue,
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
}
