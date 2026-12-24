import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/models/bootstrap.dart';
import 'package:serviceradar_mobile/core/models/device.dart';
import 'package:serviceradar_mobile/core/queries/question_model.dart';
import 'package:serviceradar_mobile/features/devices/devices.dart';
import 'package:serviceradar_mobile/features/explore/explore.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

final DateTime _fixedNow = DateTime.utc(2026, 6, 15, 14, 37, 42);

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
    home: child,
  );
}

List<DeviceRecord> _syntheticDevices(int count, {bool withSite = true}) {
  return List<DeviceRecord>.generate(count, (i) {
    final isOffline = i == 0 || i == 1;
    final isUnknown = i == 2;
    final isStale = i == 3;
    return DeviceRecord(
      uid: 'dev-$i',
      hostname: i == 0
          ? 'core-switch-building-alpha-floor-04.example.invalid'
          : 'node-${i.toString().padLeft(3, '0')}.example.invalid',
      ip: i < 20 ? '192.0.2.${(i % 250) + 1}' : '198.51.100.${(i % 250) + 1}',
      deviceType: i.isEven ? 'switch' : 'server',
      availabilityState: isStale
          ? 'unavailable'
          : isOffline
          ? 'unavailable'
          : isUnknown
          ? 'unknown'
          : 'available',
      availabilityChangedAt: isStale
          ? _fixedNow.subtract(const Duration(days: 45))
          : isOffline
          ? _fixedNow.subtract(const Duration(hours: 2))
          : _fixedNow.subtract(const Duration(days: 2)),
      lastSeen: _fixedNow.subtract(const Duration(minutes: 5)),
      model: i.isEven ? 'SwitchX 48' : 'RackSrv 2U',
      tags: withSite
          ? <String, String>{'site': i.isEven ? 'north' : 'south'}
          : const <String, String>{},
    );
  });
}

class _FakeTimeoutTrafficSource implements TrafficDataSource {
  @override
  Future<TrafficBreakdown> loadBreakdown({
    required TrafficSplit split,
    required TrafficTimeRange range,
    required DateTime now,
  }) async {
    throw const TrafficTimeoutException();
  }

  @override
  Future<List<FlowRecord>> loadFlows({
    required DateTime start,
    required DateTime end,
    String? filterClause,
    int limit = 100,
  }) async => const <FlowRecord>[];
}

void main() {
  group('Devices scale rules', () {
    test('wentOffline24h uses availabilityChangedAt, never lastSeen', () {
      final devices = <DeviceRecord>[
        DeviceRecord(
          uid: 'd-old',
          availabilityState: 'unavailable',
          availabilityChangedAt: _fixedNow.subtract(const Duration(days: 40)),
          lastSeen: _fixedNow.subtract(const Duration(minutes: 10)),
        ),
        DeviceRecord(
          uid: 'd-recent',
          availabilityState: 'unavailable',
          availabilityChangedAt: _fixedNow.subtract(const Duration(hours: 3)),
          lastSeen: _fixedNow.subtract(const Duration(days: 50)),
        ),
      ];
      final snap = buildFleetSnapshot(devices, now: _fixedNow);
      expect(snap.notSeen30dCount, 1);
      expect(snap.offlineCount, 1);
      expect(snap.wentOffline24h.fold<int>(0, (a, b) => a + b), 1);
    });

    test('networkPrefixFor computes /24 and /64', () {
      expect(networkPrefixFor('192.0.2.42'), '192.0.2.0/24');
      expect(networkPrefixFor('2001:db8:1:2::99'), '2001:db8:1:2::/64');
    });

    test(
      'classifyPorts puts up first, flags 12+ down block and quiet down',
      () {
        final ports = <InterfaceRecord>[
          const InterfaceRecord(
            deviceId: 'sw-1',
            interfaceUid: 'p-0',
            ifIndex: 1,
            ifName: 'eth0',
            ifAdminStatus: 1,
            ifOperStatus: 1,
          ),
          const InterfaceRecord(
            deviceId: 'sw-1',
            interfaceUid: 'p-wan',
            ifIndex: 2,
            ifName: 'wan0',
            ifAdminStatus: 1,
            ifOperStatus: 2,
            interfaceKind: 'wan',
          ),
          const InterfaceRecord(
            deviceId: 'sw-1',
            interfaceUid: 'p-quiet',
            ifIndex: 3,
            ifName: 'ge-0/0/3',
            ifAdminStatus: 1,
            ifOperStatus: 2,
          ),
          const InterfaceRecord(
            deviceId: 'sw-1',
            interfaceUid: 'p-up-mid',
            ifIndex: 4,
            ifName: 'ge-0/0/4',
            ifAdminStatus: 1,
            ifOperStatus: 1,
          ),
          for (var idx = 10; idx < 22; idx++)
            InterfaceRecord(
              deviceId: 'sw-1',
              interfaceUid: 'blk-$idx',
              ifIndex: idx,
              ifName: 'ge-0/0/$idx',
              ifAdminStatus: 1,
              ifOperStatus: 2,
            ),
        ];

        final classified = classifyPorts(
          ports,
          neighborUids: const <String>{'p-0'},
        );
        expect(classified.upPorts.length, 2);
        expect(classified.importantDownPorts.length, 13); // wan + 12 block
        expect(classified.quietDownPorts.length, 1);
        expect(
          classified.importantDownPorts
              .firstWhere((p) => p.port.interfaceUid == 'blk-10')
              .reasons,
          contains(PortImportanceReason.downBlock),
        );
      },
    );

    testWidgets(
      'small fleet renders flat offline-first list with middle ellipsis',
      (tester) async {
        final devices = _syntheticDevices(6, withSite: true);
        final snapshot = buildFleetSnapshot(devices, now: _fixedNow);
        await tester.pumpWidget(
          _wrap(DevicesScreen(initialSnapshot: snapshot, now: _fixedNow)),
        );

        expect(
          find.byKey(const ValueKey<String>('devices_small_fleet_list')),
          findsOneWidget,
        );
        expect(find.byType(MiddleEllipsisText), findsWidgets);
        expect(find.text('All'), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('quiet_not_seen_30d_row')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'large fleet has no All tab, wave chart, switcher, quiet 30d grey row',
      (tester) async {
        final devices = _syntheticDevices(32, withSite: true);
        final snapshot = buildFleetSnapshot(devices, now: _fixedNow);
        await tester.pumpWidget(
          _wrap(DevicesScreen(initialSnapshot: snapshot, now: _fixedNow)),
        );

        expect(
          find.byKey(const ValueKey<String>('devices_large_fleet_list')),
          findsOneWidget,
        );
        expect(find.text('All'), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('went_offline_wave_chart')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('group_by_type')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('group_by_network')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('group_by_vendor')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('group_by_site')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('devices_unknown_note')),
          findsOneWidget,
        );

        // Verify quiet 30d row is NOT red.
        final quietRowText = tester.widget<Text>(
          find.text('1 not seen for over 30 days'),
        );
        final palette = ShiftPalette.fromBrightness(
          Brightness.light,
          TargetPlatform.iOS,
        );
        expect(quietRowText.style?.color, isNot(palette.status.critical.fill));
        expect(
          quietRowText.style?.color,
          isNot(palette.status.critical.foreground),
        );
      },
    );

    testWidgets('DeviceGroupScreen caps rendered rows at 100', (tester) async {
      final many = _syntheticDevices(125, withSite: false);
      await tester.pumpWidget(
        _wrap(
          DeviceGroupScreen(title: 'Switches', devices: many, now: _fixedNow),
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('group_cap_notice')),
        findsOneWidget,
      );
      expect(find.textContaining('Showing first 100'), findsOneWidget);
    });

    testWidgets('DevicePortsScreen uses "noticed at" and never "since"', (
      tester,
    ) async {
      final ports = <InterfaceRecord>[
        InterfaceRecord(
          deviceId: 'sw-1',
          interfaceUid: 'p-1',
          ifIndex: 1,
          ifName: 'eth1',
          ifAdminStatus: 1,
          ifOperStatus: 2,
          interfaceKind: 'wan',
          timestamp: _fixedNow.subtract(const Duration(minutes: 15)),
        ),
        const InterfaceRecord(
          deviceId: 'sw-1',
          interfaceUid: 'p-2',
          ifIndex: 2,
          ifName: 'eth2',
          ifAdminStatus: 1,
          ifOperStatus: 2,
        ),
      ];
      await tester.pumpWidget(
        _wrap(
          DevicePortsScreen(
            deviceName: 'Switch A',
            deviceUid: 'sw-1',
            ports: ports,
            now: _fixedNow,
          ),
        ),
      );

      expect(find.textContaining('noticed at'), findsOneWidget);
      expect(find.textContaining('since'), findsNothing);
      expect(find.text('1 other ports down'), findsOneWidget);
    });
  });

  group('Explore & Traffic', () {
    testWidgets(
      'Explore puts Traffic first and never lists Ports of all devices',
      (tester) async {
        await tester.pumpWidget(_wrap(ExploreScreen(now: _fixedNow)));

        final trafficCard = find.byKey(
          const ValueKey<String>('explore_traffic_card'),
        );
        final yourQuestions = find.text('Your questions');
        expect(trafficCard, findsOneWidget);
        expect(yourQuestions, findsOneWidget);
        expect(
          tester.getTopLeft(trafficCard).dy,
          lessThan(tester.getTopLeft(yourQuestions).dy),
        );
        expect(find.textContaining('Ports of all devices'), findsNothing);
      },
    );

    testWidgets('Traffic shows ShiftNoStarRocksView when StarRocks absent', (
      tester,
    ) async {
      final bootstrap = BootstrapInfo(
        apiLevel: 1,
        user: const MobileUser(
          id: 'u1',
          displayName: 'Operator',
          email: 'op@example.invalid',
          role: 'admin',
        ),
        permissions: const <String>{},
        features: const <String, FeatureStatus>{
          'flows': FeatureStatus(
            id: MobileFeatureId.flows,
            rawId: 'flows',
            available: false,
            reason: FeatureUnavailableReason.starrocksRequired,
            rawReason: 'starrocks_required',
          ),
        },
      );
      await tester.pumpWidget(_wrap(ExploreScreen(bootstrap: bootstrap)));
      await tester.tap(
        find.byKey(const ValueKey<String>('explore_traffic_card')),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ShiftNoStarRocksView), findsOneWidget);
      expect(find.text(ShiftNoStarRocksView.headline), findsOneWidget);
    });

    test(
      'Traffic window ends at last whole minute & <5% says Much like yesterday',
      () {
        final window = TrafficTimeRange.last1h.windowEndingAtLastWholeMinute(
          _fixedNow,
        );
        expect(window.end.second, 0);
        expect(window.end.millisecond, 0);
        expect(
          yesterdayComparisonLabel(BigInt.from(1020), BigInt.from(1000)),
          'Much like yesterday',
        );
        expect(
          yesterdayComparisonLabel(BigInt.from(1250), BigInt.from(1000)),
          '25% more than yesterday',
        );
      },
    );

    testWidgets('Traffic hides All others unless serverHitLimit is true', (
      tester,
    ) async {
      final breakdown = TrafficBreakdown(
        split: TrafficSplit.talkers,
        windowStart: _fixedNow.subtract(const Duration(hours: 1)),
        windowEnd: _fixedNow,
        totalBytes: BigInt.from(102000000),
        yesterdayBytes: BigInt.from(100000000),
        serverHitLimit: false,
        allOthersBytes: BigInt.from(5000),
        items: <TrafficBarItem>[
          TrafficBarItem(
            id: 'a',
            label: '192.0.2.1 → 198.51.100.1',
            bytes: BigInt.from(60000000),
          ),
          TrafficBarItem(
            id: 'b',
            label: '192.0.2.2 → 198.51.100.2',
            bytes: BigInt.from(40000000),
          ),
        ],
      );

      await tester.pumpWidget(
        _wrap(TrafficScreen(initialBreakdown: breakdown, now: _fixedNow)),
      );
      expect(find.text('Much like yesterday'), findsOneWidget);
      expect(find.text('All others'), findsNothing);
    });

    testWidgets('Traffic timeout offers Try again and Shorter time', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          TrafficScreen(
            dataSource: _FakeTimeoutTrafficSource(),
            now: _fixedNow,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('traffic_try_again_button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('traffic_shorter_time_button')),
        findsOneWidget,
      );
    });
  });

  group('Sentence questions', () {
    test('SavedQuestionsController caps at 100 entries', () {
      final store = SavedQuestionsController();
      for (var i = 0; i < 120; i++) {
        store.toggle(
          SentenceQuestion(
            kind: QuestionKind.logs,
            conditions: <String, QuestionCondition>{
              'text': QuestionCondition(values: <String>['term-$i']),
            },
          ),
          now: _fixedNow.add(Duration(seconds: i)),
        );
      }
      expect(store.items.length, maxSavedQuestions);
    });

    testWidgets(
      'closed bar opens builder, preserves unknown clause, opens SRQL sheet',
      (tester) async {
        final initial = SentenceQuestion(
          kind: QuestionKind.logs,
          conditions: const <String, QuestionCondition>{
            'text': QuestionCondition(values: <String>['timeout']),
          },
          time: 'time:last_1h',
          extra: const <String>['custom_field:alpha'],
        );
        final saved = SavedQuestionsController();

        await tester.pumpWidget(
          _wrap(
            QuestionResultsScreen(
              initialQuestion: initial,
              initialResults: const QuestionResultsData(totalCount: 0),
              savedQuestions: saved,
              now: _fixedNow,
            ),
          ),
        );

        // Empty result offers one-tap condition relaxation.
        expect(
          find.byKey(const ValueKey<String>('question_empty_state')),
          findsOneWidget,
        );
        expect(find.text('Remove text filter'), findsOneWidget);

        // Star saves into local controller.
        await tester.tap(
          find.byKey(const ValueKey<String>('question_star_button')),
        );
        await tester.pump();
        expect(saved.items.length, 1);

        // Open builder via Change (N conditions) button.
        await tester.tap(
          find.byKey(const ValueKey<String>('question_change_button')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('builder_extra_chip')),
          findsOneWidget,
        );
        expect(find.text('1 more condition'), findsOneWidget);

        // Open "This question as SRQL" from builder overflow menu.
        await tester.tap(
          find.byKey(const ValueKey<String>('builder_more_menu')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('This question as SRQL'));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('srql_escape_title')),
          findsOneWidget,
        );
        expect(find.text('This question as SRQL'), findsOneWidget);
        final srqlField = tester.widget<TextField>(
          find.byKey(const ValueKey<String>('srql_escape_field')),
        );
        expect(srqlField.controller?.text, contains('custom_field:alpha'));
      },
    );
  });
}
