import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/models/bootstrap.dart';
import 'package:serviceradar_mobile/core/models/device.dart';
import 'package:serviceradar_mobile/core/network/api_auth.dart';
import 'package:serviceradar_mobile/core/network/http_transport.dart';
import 'package:serviceradar_mobile/core/network/serviceradar_api.dart';
import 'package:serviceradar_mobile/core/queries/question_model.dart';
import 'package:serviceradar_mobile/features/devices/devices.dart';
import 'package:serviceradar_mobile/features/explore/explore.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

final DateTime _fixedNow = DateTime.utc(2026, 6, 15, 14, 37, 42);

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
    home: child,
  );
}

const EdgeInsets _shellBottomInsets = EdgeInsets.only(top: 24, bottom: 144);

Widget _wrapWithInsets(Widget child, EdgeInsets padding) {
  return MaterialApp(
    theme: buildShiftTheme(Brightness.light, TargetPlatform.android),
    home: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(padding: padding, viewPadding: padding),
        child: child,
      ),
    ),
  );
}

Future<double> _lastListChildBottomAfterScrollToEnd(
  WidgetTester tester,
  Finder list,
) async {
  final scrollable = find
      .descendant(of: list, matching: find.byType(Scrollable))
      .first;
  final position = tester.state<ScrollableState>(scrollable).position;
  expect(position.maxScrollExtent, greaterThan(0));
  position.jumpTo(position.maxScrollExtent);
  await tester.pumpAndSettle();
  final sliver = tester.renderObject<RenderSliverMultiBoxAdaptor>(
    find.descendant(of: list, matching: find.byType(SliverList)).first,
  );
  final last = sliver.lastChild!;
  return last.localToGlobal(Offset(0, last.size.height)).dy;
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

class _FakeTrafficSource implements TrafficDataSource {
  _FakeTrafficSource(this.breakdown);
  final TrafficBreakdown breakdown;

  @override
  Future<TrafficBreakdown> loadBreakdown({
    required TrafficSplit split,
    required TrafficTimeRange range,
    required DateTime now,
  }) async => breakdown;

  @override
  Future<List<FlowRecord>> loadFlows({
    required DateTime start,
    required DateTime end,
    String? filterClause,
    int limit = 100,
  }) async => const <FlowRecord>[];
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

class _StubHttpClient implements MobileHttpClient {
  _StubHttpClient(this._handler, [this._getHandler]);
  final Future<MobileHttpResponse> Function(String query) _handler;
  final Future<MobileHttpResponse> Function(MobileHttpRequest request)?
  _getHandler;

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    if (request.method == 'GET' && _getHandler != null) {
      return _getHandler(request);
    }
    final decoded = jsonDecode(utf8.decode(request.body ?? Uint8List(0)));
    final query = (decoded is Map ? decoded['query'] : '')?.toString() ?? '';
    return _handler(query);
  }

  @override
  void close() {}
}

MobileHttpResponse _jsonResponse(int status, Map<String, Object?> body) =>
    MobileHttpResponse(
      statusCode: status,
      headers: const {'content-type': 'application/json'},
      bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
    );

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

    test('classifyPorts only promotes contiguous unexpectedly-down runs to a block', () {
      final ports = <InterfaceRecord>[
        for (var idx = 1; idx <= 24; idx += 2)
          InterfaceRecord(
            deviceId: 'sw-2',
            interfaceUid: 'gap-$idx',
            ifIndex: idx,
            ifAdminStatus: 1,
            ifOperStatus: 2,
          ),
        for (var idx = 100; idx < 112; idx++)
          InterfaceRecord(
            deviceId: 'sw-2',
            interfaceUid: 'admin-$idx',
            ifIndex: idx,
            ifAdminStatus: 2,
            ifOperStatus: 2,
          ),
      ];

      final classified = classifyPorts(ports);

      expect(classified.importantDownPorts, isEmpty);
      expect(classified.quietDownPorts.length, 24);
    });

    test('classifyPorts lets a local unstar override a server favorite', () {
      const port = InterfaceRecord(
        deviceId: 'sw-3',
        interfaceUid: 'fav-1',
        ifIndex: 1,
        ifAdminStatus: 1,
        ifOperStatus: 2,
        favorited: true,
      );

      final favorite = classifyPorts(const <InterfaceRecord>[port]);
      expect(
        favorite.importantDownPorts.single.reasons,
        contains(PortImportanceReason.starred),
      );
      final unstarred = classifyPorts(
        const <InterfaceRecord>[port],
        unstarredUids: const <String>{'fav-1'},
      );
      expect(unstarred.importantDownPorts, isEmpty);
      expect(unstarred.quietDownPorts.single.port.interfaceUid, 'fav-1');
    });

    testWidgets(
      'small fleet renders flat offline-first list with middle ellipsis',
      (tester) async {
        final devices = _syntheticDevices(6, withSite: true);
        final snapshot = buildFleetSnapshot(devices, now: _fixedNow);
        await tester.pumpWidget(
          _wrap(
            DevicesScreen(initialSnapshot: snapshot, clock: () => _fixedNow),
          ),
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
          _wrap(
            DevicesScreen(initialSnapshot: snapshot, clock: () => _fixedNow),
          ),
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
        await tester.pumpWidget(_wrap(ExploreScreen(clock: () => _fixedNow)));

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
        _wrap(
          TrafficScreen(initialBreakdown: breakdown, clock: () => _fixedNow),
        ),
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
            clock: () => _fixedNow,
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

    testWidgets('Traffic keeps the time range picker on an empty window', (
      tester,
    ) async {
      final breakdown = TrafficBreakdown(
        split: TrafficSplit.talkers,
        windowStart: _fixedNow.subtract(const Duration(hours: 1)),
        windowEnd: _fixedNow,
        totalBytes: BigInt.zero,
        items: const <TrafficBarItem>[],
      );

      await tester.pumpWidget(
        _wrap(
          TrafficScreen(initialBreakdown: breakdown, clock: () => _fixedNow),
        ),
      );

      expect(find.text('No flow data for this window'), findsOneWidget);
      expect(find.byType(PopupMenuButton<TrafficTimeRange>), findsOneWidget);
      expect(find.text('1 hour'), findsOneWidget);
    });

    testWidgets('Traffic hides Compare when there is no yesterday total', (
      tester,
    ) async {
      final breakdown = TrafficBreakdown(
        split: TrafficSplit.talkers,
        windowStart: _fixedNow.subtract(const Duration(hours: 1)),
        windowEnd: _fixedNow,
        totalBytes: BigInt.from(1000000),
        items: <TrafficBarItem>[
          TrafficBarItem(
            id: 'a',
            label: '192.0.2.1 → 198.51.100.1',
            bytes: BigInt.from(1000000),
          ),
        ],
      );

      await tester.pumpWidget(
        _wrap(
          TrafficScreen(initialBreakdown: breakdown, clock: () => _fixedNow),
        ),
      );

      expect(find.text('Compare'), findsNothing);
    });

    testWidgets('Traffic peak rate uses each bucket duration', (tester) async {
      final start = _fixedNow.subtract(const Duration(hours: 1));
      final breakdown = ExtendedTrafficBreakdown(
        split: TrafficSplit.talkers,
        dimension: TrafficBreakdownDimension.receiver,
        windowStart: start,
        windowEnd: _fixedNow,
        totalBytes: BigInt.from(150000000),
        items: <TrafficBarItem>[
          TrafficBarItem(
            id: 'a',
            label: '192.0.2.1',
            bytes: BigInt.from(150000000),
          ),
        ],
        series: <TrafficTimePoint>[
          TrafficTimePoint(
            timestamp: start.add(const Duration(minutes: 10)),
            totalBytes: BigInt.from(75000000),
          ),
          TrafficTimePoint(
            timestamp: start.add(const Duration(minutes: 40)),
            totalBytes: BigInt.from(75000000),
          ),
        ],
      );

      await tester.pumpWidget(
        _wrap(
          TrafficScreen(initialBreakdown: breakdown, clock: () => _fixedNow),
        ),
      );

      // 75 MB in one 1-minute bucket is 75e6 * 8 / 60 = 10 Mbit/s.
      expect(find.text('10 Mbit/s'), findsOneWidget);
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

    testWidgets(
      'builder star follows the edited draft and results star follows the store',
      (tester) async {
        final initial = SentenceQuestion(
          kind: QuestionKind.logs,
          conditions: const <String, QuestionCondition>{
            'text': QuestionCondition(values: <String>['timeout']),
          },
          time: 'time:last_1h',
          extra: const <String>['custom_field:alpha'],
        );
        final saved = SavedQuestionsController()
          ..toggle(initial, now: _fixedNow);
        final resultsStar = find.byKey(
          const ValueKey<String>('question_star_button'),
        );

        await tester.pumpWidget(
          _wrap(
            QuestionResultsScreen(
              initialQuestion: initial,
              initialResults: const QuestionResultsData(totalCount: 7),
              savedQuestions: saved,
              now: _fixedNow,
            ),
          ),
        );
        expect(
          find.descendant(
            of: resultsStar,
            matching: find.byIcon(Icons.star_rounded),
          ),
          findsOneWidget,
        );

        saved.toggle(initial, now: _fixedNow);
        await tester.pump();
        expect(
          find.descendant(
            of: resultsStar,
            matching: find.byIcon(Icons.star_outline_rounded),
          ),
          findsOneWidget,
        );

        saved.toggle(initial, now: _fixedNow);
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey<String>('question_change_button')),
        );
        await tester.pumpAndSettle();

        final sheet = find.byType(QuestionBuilderSheet);
        expect(
          find.descendant(of: sheet, matching: find.byIcon(Icons.star_rounded)),
          findsOneWidget,
        );

        await tester.tap(find.text('1 extra filter'));
        await tester.pump();
        expect(
          find.descendant(
            of: sheet,
            matching: find.byIcon(Icons.star_outline_rounded),
          ),
          findsOneWidget,
        );

        await tester.tap(
          find.descendant(
            of: sheet,
            matching: find.byIcon(Icons.star_outline_rounded),
          ),
        );
        await tester.pump();
        expect(saved.items.length, 2);
        expect(
          find.descendant(of: sheet, matching: find.byIcon(Icons.star_rounded)),
          findsOneWidget,
        );
      },
    );

    testWidgets('Explore links Ports that matter and Open alerts', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(800, 4000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_wrap(ExploreScreen(clock: () => _fixedNow)));

      expect(find.text('Ports that matter'), findsOneWidget);
      expect(find.text('Open alerts'), findsOneWidget);
      expect(find.text('Path traces'), findsNothing);
    });

    testWidgets(
      'builder drops a stale result count and stars the edited question',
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
              initialResults: const QuestionResultsData(totalCount: 7),
              savedQuestions: saved,
              now: _fixedNow,
            ),
          ),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('question_change_button')),
        );
        await tester.pumpAndSettle();

        final showButton = find.byKey(
          const ValueKey<String>('builder_show_button'),
        );
        expect(
          find.descendant(of: showButton, matching: find.textContaining('7')),
          findsOneWidget,
        );

        await tester.tap(find.text('1 extra filter'));
        await tester.pump();
        expect(
          find.descendant(of: showButton, matching: find.textContaining('7')),
          findsNothing,
        );

        await tester.tap(
          find.descendant(
            of: find.byType(QuestionBuilderSheet),
            matching: find.byIcon(Icons.star_outline_rounded),
          ),
        );
        await tester.pump();
        final edited = initial.copyWith(extra: const <String>[]);
        expect(saved.items.length, 1);
        expect(saved.containsSrql(edited.toSrql()), isTrue);
      },
    );

    test(
      'SrqlTrafficDataSource classifies StarRocks HTTP errors & timeouts',
      () async {
        for (final code in <int>[400, 409, 502]) {
          final api = ServiceRadarApi(
            httpClient: _StubHttpClient(
              (_) async => _jsonResponse(code, {'error': 'starrocks_required'}),
            ),
          );
          final source = SrqlTrafficDataSource(
            api: api,
            baseUri: Uri.parse('https://demo.example.invalid'),
            auth: const StaticApiAuth('tok'),
          );
          await expectLater(
            source.loadBreakdown(
              split: TrafficSplit.talkers,
              range: TrafficTimeRange.last1h,
              now: _fixedNow,
            ),
            throwsA(isA<TrafficStarRocksRequiredException>()),
          );
        }

        final timeoutApi = ServiceRadarApi(
          httpClient: _StubHttpClient(
            (_) async => throw const MobileHttpException(
              kind: MobileHttpErrorKind.timeout,
            ),
          ),
        );
        final timeoutSource = SrqlTrafficDataSource(
          api: timeoutApi,
          baseUri: Uri.parse('https://demo.example.invalid'),
          auth: const StaticApiAuth('tok'),
        );
        await expectLater(
          timeoutSource.loadBreakdown(
            split: TrafficSplit.talkers,
            range: TrafficTimeRange.last1h,
            now: _fixedNow,
          ),
          throwsA(isA<TrafficTimeoutException>()),
        );
      },
    );

    test(
      'SrqlTrafficDataSource survives yesterday failure and parses series',
      () async {
        final api = ServiceRadarApi(
          httpClient: _StubHttpClient((query) async {
            if (query.contains('sum(bytes_total)') &&
                query.contains('2026-06-14')) {
              return _jsonResponse(500, {'error': 'lookback failed'});
            }
            if (query.contains('bucket:1m')) {
              return _jsonResponse(200, {
                'results': [
                  {'bucket': '2026-06-15T14:00:00Z', 'total_bytes': 12000000},
                  {'bucket': '2026-06-15T14:01:00Z', 'total_bytes': 18000000},
                ],
              });
            }
            if (query.contains('count_distinct')) {
              return _jsonResponse(200, {
                'results': [
                  {'total_bytes': 60000000, 'exporters': 4},
                ],
              });
            }
            return _jsonResponse(200, {
              'results': [
                {
                  'dst_endpoint_ip': '192.0.2.10',
                  'dst_country_iso2': 'US',
                  'asn': 64500,
                  'total_bytes': 40000000,
                },
                {'dst_endpoint_ip': '198.51.100.20', 'total_bytes': 20000000},
              ],
            });
          }),
        );
        final source = SrqlTrafficDataSource(
          api: api,
          baseUri: Uri.parse('https://demo.example.invalid'),
          auth: const StaticApiAuth('tok'),
        );
        final res = await source.loadDimensionBreakdown(
          dimension: TrafficBreakdownDimension.receiver,
          range: TrafficTimeRange.last1h,
          now: _fixedNow,
        );
        expect(res.items.length, 2);
        expect(res.items.first.label, '192.0.2.10');
        expect(res.items.first.subtitle, 'US, AS 64500');
        expect(res.yesterdayBytes, isNull);
        expect(res.exporterCount, 4);
        expect(res.series.length, 2);
      },
    );

    test(
      'SrqlQuestionResultsDataSource handles errors and group/time modes',
      () async {
        final errApi = ServiceRadarApi(
          httpClient: _StubHttpClient(
            (_) async => _jsonResponse(503, {'error': 'down'}),
          ),
        );
        final errSource = SrqlQuestionResultsDataSource(
          api: errApi,
          baseUri: Uri.parse('https://demo.example.invalid'),
          auth: const StaticApiAuth('tok'),
        );
        await expectLater(
          errSource.runQuestion(
            SentenceQuestion(kind: QuestionKind.logs, time: 'time:last_1h'),
            now: _fixedNow,
          ),
          throwsA(isA<QuestionQueryException>()),
        );

        final groupApi = ServiceRadarApi(
          httpClient: _StubHttpClient(
            (_) async => _jsonResponse(200, {
              'results': [
                {'severity': 'error', 'lines': 7},
                {'severity': 'warning', 'lines': 12},
              ],
            }),
          ),
        );
        final groupRes =
            await SrqlQuestionResultsDataSource(
              api: groupApi,
              baseUri: Uri.parse('https://demo.example.invalid'),
              auth: const StaticApiAuth('tok'),
            ).runQuestion(
              SentenceQuestion(
                kind: QuestionKind.logs,
                time: 'time:last_1h',
                view: const QuestionView.group('level'),
              ),
              now: _fixedNow,
            );
        expect(groupRes.totalCount, 19);
        expect(groupRes.groups.first.label, 'warning');
      },
    );

    test('SrqlQuestionResultsDataSource keeps non-count stats results as rows', () async {
      final seen = <String>[];
      final api = ServiceRadarApi(
        httpClient: _StubHttpClient((query) async {
          seen.add(query);
          return _jsonResponse(200, {
            'results': [
              {'dst_endpoint_ip': '192.0.2.10', 'total_bytes': 4096},
              {'dst_endpoint_ip': '198.51.100.20', 'total_bytes': 1024},
            ],
          });
        }),
      );
      const srql =
          'in:flows stats:"sum(bytes_total) as total_bytes by dst_endpoint_ip"';
      final res = await SrqlQuestionResultsDataSource(
        api: api,
        baseUri: Uri.parse('https://demo.example.invalid'),
        auth: const StaticApiAuth('tok'),
      ).runRawSrql(srql, now: _fixedNow, grouped: true);

      expect(seen.single, srql);
      expect(res.groups, isEmpty);
      expect(res.totalCount, 2);
      expect(res.rows.map((r) => r['total_bytes']), [4096, 1024]);
    });

    test(
      'SrqlQuestionResultsDataSource retries without sort after HTTP 400',
      () async {
        final seen = <String>[];
        final api = ServiceRadarApi(
          httpClient: _StubHttpClient((query) async {
            seen.add(query);
            if (query.contains('sort:')) {
              return _jsonResponse(400, {'error': 'unsupported sort field'});
            }
            return _jsonResponse(200, {
              'results': [
                {'uid': 'dev-1'},
              ],
            });
          }),
        );
        final res =
            await SrqlQuestionResultsDataSource(
              api: api,
              baseUri: Uri.parse('https://demo.example.invalid'),
              auth: const StaticApiAuth('tok'),
            ).runQuestion(
              SentenceQuestion(
                kind: QuestionKind.devices,
                time: 'time:last_1h',
              ),
              now: _fixedNow,
            );

        expect(res.rows.length, 1);
        expect(seen.length, 2);
        expect(seen.first, contains('sort:'));
        expect(seen.last, isNot(contains('sort:')));
        expect(seen.last, startsWith('in:devices'));
      },
    );

    test('SrqlTrafficDataSource keeps both endpoints and protocol on drill-in filters', () async {
      final api = ServiceRadarApi(
        httpClient: _StubHttpClient((query) async {
          if (query.contains('dst_endpoint_port')) {
            return _jsonResponse(200, {
              'results': [
                {
                  'protocol_name': 'udp',
                  'dst_endpoint_port': 53,
                  'total_bytes': 1000,
                },
              ],
            });
          }
          return _jsonResponse(200, {
            'results': [
              {
                'src_endpoint_ip': '192.0.2.1',
                'dst_endpoint_ip': '198.51.100.2',
                'total_bytes': 1000,
              },
            ],
          });
        }),
      );
      final source = SrqlTrafficDataSource(
        api: api,
        baseUri: Uri.parse('https://demo.example.invalid'),
        auth: const StaticApiAuth('tok'),
      );

      final conversation = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.conversation,
        range: TrafficTimeRange.last1h,
        now: _fixedNow,
      );
      expect(
        conversation.items.first.filterClause,
        'src_endpoint_ip:"192.0.2.1" dst_endpoint_ip:"198.51.100.2"',
      );

      final port = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.port,
        range: TrafficTimeRange.last1h,
        now: _fixedNow,
      );
      expect(
        port.items.first.filterClause,
        'protocol_name:"udp" dst_endpoint_port:53',
      );
    });

    test(
      'SrqlTrafficDataSource flow list retries without sort after HTTP 400',
      () async {
        final seen = <String>[];
        final api = ServiceRadarApi(
          httpClient: _StubHttpClient((query) async {
            seen.add(query);
            if (query.contains('sort:time:desc')) {
              return _jsonResponse(400, {'error': 'unsupported sort field'});
            }
            return _jsonResponse(200, {'results': <Object?>[]});
          }),
        );
        final source = SrqlTrafficDataSource(
          api: api,
          baseUri: Uri.parse('https://demo.example.invalid'),
          auth: const StaticApiAuth('tok'),
        );

        final flows = await source.loadDetailedFlows(
          start: _fixedNow.subtract(const Duration(hours: 1)),
          end: _fixedNow,
          filterClause: 'dst_endpoint_port:53',
        );

        expect(flows, isEmpty);
        expect(seen.length, 2);
        expect(seen.last, contains('dst_endpoint_port:53'));
        expect(seen.last, isNot(contains('sort:')));
        expect(seen.last, endsWith('limit:100'));
      },
    );

    test('SrqlTrafficDataSource falls back on HTTP 400 for receiver, site, and trafficTotal', () async {
      final seenQueries = <String>[];
      final api = ServiceRadarApi(
        httpClient: _StubHttpClient((query) async {
          seenQueries.add(query);
          if (query.contains('dst_country_iso2') ||
              query.contains('exporter_name') ||
              query.contains('count_distinct(sampler_address)')) {
            return _jsonResponse(400, {'error': 'unknown column'});
          }
          if (query.contains('bucket:1m')) {
            return _jsonResponse(200, {
              'results': [
                {'bucket': '2026-06-15T14:00:00Z', 'value': 1000},
                {'bucket': '2026-06-15T14:01:00Z', 'bytes_total': 2000},
                {'bucket': '2026-06-15T14:02:00Z', 'sum': 3000},
              ],
            });
          }
          if (query.contains('by dst_endpoint_ip')) {
            return _jsonResponse(200, {
              'results': [
                {'dst_endpoint_ip': '192.0.2.55', 'total_bytes': 9000000},
              ],
            });
          }
          if (query.contains('by sampler_address')) {
            return _jsonResponse(200, {
              'results': [
                {'sampler_address': '198.51.100.1', 'total_bytes': 7000000},
              ],
            });
          }
          return _jsonResponse(200, {
            'results': [
              {'total_bytes': 9500000},
            ],
          });
        }),
      );
      final source = SrqlTrafficDataSource(
        api: api,
        baseUri: Uri.parse('https://demo.example.invalid'),
        auth: const StaticApiAuth('tok'),
      );

      final receiver = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow,
      );
      expect(receiver.items.single.label, '192.0.2.55');
      expect(receiver.totalBytes, BigInt.from(9500000));
      expect(receiver.exporterCount, isNull);
      expect(receiver.series.map((p) => p.totalBytes.toInt()), [
        1000,
        2000,
        3000,
      ]);
      expect(
        seenQueries.any(
          (q) =>
              q.contains(
                'stats:"sum(bytes_total) as total_bytes by dst_endpoint_ip"',
              ) &&
              q.contains('limit:100'),
        ),
        isTrue,
      );
      expect(
        seenQueries.any(
          (q) => q.endsWith('stats:"sum(bytes_total) as total_bytes"'),
        ),
        isTrue,
      );

      final site = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.site,
        range: TrafficTimeRange.last1h,
        now: _fixedNow,
      );
      expect(site.items.single.label, '198.51.100.1');
      expect(
        seenQueries.any(
          (q) =>
              q.contains(
                'stats:"sum(bytes_total) as total_bytes by sampler_address"',
              ) &&
              q.contains('limit:100'),
        ),
        isTrue,
      );
    });

    testWidgets(
      'ExploreScreen loads real dashboards without hardcoded fake titles',
      (tester) async {
        String? openedId;
        final api = ServiceRadarApi(
          httpClient: _StubHttpClient(
            (_) async => _jsonResponse(200, {'results': []}),
            (req) async {
              expect(req.uri.path, '/api/mobile/v1/dashboards');
              return _jsonResponse(200, {
                'favorites': [
                  {
                    'id': 'dash-fav-1',
                    'type': 'authored',
                    'title': 'Backbone Overview',
                    'favorite': true,
                  },
                ],
                'dashboards': [
                  {
                    'id': 'dash-2',
                    'type': 'package',
                    'title': 'WAN Capacity',
                    'favorite': false,
                  },
                ],
              });
            },
          ),
        );

        await tester.pumpWidget(
          _wrap(
            ExploreScreen(
              api: api,
              baseUri: Uri.parse('https://demo.example.invalid'),
              auth: const StaticApiAuth('tok'),
              clock: () => _fixedNow,
              onOpenDashboard: (d) => openedId = d.id,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Night desk'), findsNothing);
        expect(find.text('Internet uplinks'), findsNothing);
        expect(find.text('All 2'), findsOneWidget);
        expect(find.text('Backbone Overview'), findsOneWidget);
        expect(find.text('WAN Capacity'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('explore_dashboard_dash-fav-1')),
        );
        expect(openedId, 'dash-fav-1');
      },
    );

    testWidgets(
      'ExploreScreen shows concise traffic pct, 186pt 2-line dashboard cards, and clean Ask subtitle',
      (tester) async {
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final breakdown = TrafficBreakdown(
          split: TrafficSplit.talkers,
          windowStart: _fixedNow.subtract(const Duration(hours: 1)),
          windowEnd: _fixedNow,
          totalBytes: BigInt.from(342900000000),
          items: <TrafficBarItem>[
            TrafficBarItem(
              id: 'rx-1',
              label: '198.51.100.24',
              bytes: BigInt.from(123444000000),
            ),
            TrafficBarItem(
              id: 'rx-2',
              label: '192.0.2.45',
              bytes: BigInt.from(90000000000),
            ),
          ],
        );

        final api = ServiceRadarApi(
          httpClient: _StubHttpClient(
            (_) async => _jsonResponse(200, {'results': []}),
            (_) async => _jsonResponse(200, {
              'favorites': [
                {
                  'id': 'dash-1',
                  'type': 'authored',
                  'title': 'Core Network Overview',
                  'favorite': true,
                },
              ],
              'dashboards': [
                {
                  'id': 'dash-2',
                  'type': 'package',
                  'title': 'WAN & Edge Capacity',
                  'favorite': false,
                },
              ],
            }),
          ),
        );

        await tester.pumpWidget(
          _wrap(
            ExploreScreen(
              trafficDataSource: _FakeTrafficSource(breakdown),
              api: api,
              baseUri: Uri.parse('https://demo.example.invalid'),
              auth: const StaticApiAuth('tok'),
              clock: () => _fixedNow,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(MiddleEllipsisText), findsWidgets);
        expect(find.text(' · 36%'), findsOneWidget);
        expect(find.text('762 Mbit/s, last hour'), findsOneWidget);
        expect(
          find.text('Logs, alerts, devices, ports and events'),
          findsOneWidget,
        );

        final cardSize = tester.getSize(
          find.byKey(const ValueKey<String>('explore_dashboard_dash-1')),
        );
        expect(cardSize.width, 186);

        final cardTitle = tester.widget<Text>(
          find.text('Core Network Overview'),
        );
        expect(cardTitle.maxLines, 2);
        expect(cardTitle.overflow, TextOverflow.ellipsis);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'TrafficScreen uses MiddleEllipsisText on host subtitles and shows back button only when canPop',
      (tester) async {
        final breakdown = TrafficBreakdown(
          split: TrafficSplit.talkers,
          windowStart: _fixedNow.subtract(const Duration(hours: 1)),
          windowEnd: _fixedNow,
          totalBytes: BigInt.from(342900000000),
          items: <TrafficBarItem>[
            TrafficBarItem(
              id: 'rx-1',
              label: '198.51.100.24',
              subtitle: 'app-gw-01.example.invalid',
              bytes: BigInt.from(123444000000),
            ),
          ],
        );

        await tester.pumpWidget(
          _wrap(
            TrafficScreen(initialBreakdown: breakdown, clock: () => _fixedNow),
          ),
        );
        expect(find.byTooltip('Back'), findsNothing);
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is MiddleEllipsisText &&
                w.text == 'app-gw-01.example.invalid',
          ),
          findsOneWidget,
        );

        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => TrafficScreen(
                          initialBreakdown: breakdown,
                          clock: () => _fixedNow,
                        ),
                      ),
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.byType(ShiftCircleButton), findsNWidgets(2));
        expect(find.byTooltip('Back'), findsOneWidget);
      },
    );

    testWidgets(
      'TrafficScreen final breakdown row scrolls clear of the bottom system insets',
      (tester) async {
        tester.view.physicalSize = const Size(390, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final breakdown = TrafficBreakdown(
          split: TrafficSplit.talkers,
          windowStart: _fixedNow.subtract(const Duration(hours: 1)),
          windowEnd: _fixedNow,
          totalBytes: BigInt.from(400000000),
          items: <TrafficBarItem>[
            for (var i = 0; i < 30; i++)
              TrafficBarItem(
                id: 'talker-$i',
                label: '198.51.100.${i + 1}',
                subtitle: 'host${i.toString().padLeft(2, '0')}.example.com',
                bytes: BigInt.from(10000000 - i * 1000),
              ),
          ],
        );

        await tester.pumpWidget(
          _wrapWithInsets(
            TrafficScreen(initialBreakdown: breakdown, clock: () => _fixedNow),
            _shellBottomInsets,
          ),
        );
        await tester.pumpAndSettle();

        final bottom = await _lastListChildBottomAfterScrollToEnd(
          tester,
          find.byKey(const ValueKey<String>('traffic_breakdown_list')),
        );
        expect(bottom, lessThanOrEqualTo(640 - _shellBottomInsets.bottom));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'TrafficDetailScreen final flow row scrolls clear of the bottom system insets',
      (tester) async {
        tester.view.physicalSize = const Size(390, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final flows = <FlowRecord>[
          for (var i = 0; i < 40; i++)
            FlowRecord(
              srcIp: '192.0.2.${i + 10}',
              srcPort: 50000 + i,
              dstIp: '203.0.113.77',
              dstPort: 443,
              protocolName: 'TCP',
              bytesTotal: BigInt.from(1000000 + i),
              timestamp: _fixedNow.subtract(Duration(seconds: i)),
            ),
        ];

        await tester.pumpWidget(
          _wrapWithInsets(
            TrafficDetailScreen(
              title: '203.0.113.77',
              windowStart: _fixedNow.subtract(const Duration(hours: 1)),
              windowEnd: _fixedNow,
              range: TrafficTimeRange.last1h,
              initialFlows: flows,
            ),
            _shellBottomInsets,
          ),
        );
        await tester.pumpAndSettle();

        final bottom = await _lastListChildBottomAfterScrollToEnd(
          tester,
          find.byKey(const ValueKey<String>('traffic_flows_list')),
        );
        expect(bottom, lessThanOrEqualTo(640 - _shellBottomInsets.bottom));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'ExploreScreen never shows hardcoded fake dashboard titles when empty',
      (tester) async {
        await tester.pumpWidget(_wrap(ExploreScreen(clock: () => _fixedNow)));
        await tester.pumpAndSettle();

        expect(find.text('Night desk'), findsNothing);
        expect(find.text('Internet uplinks'), findsNothing);
        expect(find.text('Edge health'), findsNothing);
      },
    );

    testWidgets(
      'TrafficDetailScreen and QuestionResultsScreen are borderless (no AppBar)',
      (tester) async {
        final flows = <FlowRecord>[
          FlowRecord(
            srcIp: '192.0.2.141',
            srcPort: 51514,
            dstIp: '203.0.113.77',
            dstPort: 443,
            protocolName: 'TCP',
            bytesTotal: BigInt.from(32000000),
            timestamp: _fixedNow,
          ),
          FlowRecord(
            srcIp: '192.0.2.142',
            srcPort: 51515,
            dstIp: '203.0.113.77',
            dstPort: 443,
            protocolName: 'TCP',
            bytesTotal: BigInt.from(18000000),
            timestamp: _fixedNow.subtract(const Duration(seconds: 47)),
          ),
        ];

        await tester.pumpWidget(
          _wrap(
            TrafficDetailScreen(
              title: '203.0.113.77',
              windowStart: _fixedNow.subtract(const Duration(hours: 1)),
              windowEnd: _fixedNow,
              range: TrafficTimeRange.last1h,
              initialFlows: flows,
            ),
          ),
        );
        expect(find.byType(AppBar), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('traffic_detail_headline')),
          findsOneWidget,
        );
        expect(find.text('2 flows, 50.0 MB'), findsOneWidget);
        expect(find.text('All'), findsOneWidget);
        expect(find.text('Size, estimated'), findsOneWidget);
        expect(find.text('Seen by'), findsOneWidget);

        await tester.pumpWidget(
          _wrap(
            QuestionResultsScreen(
              initialQuestion: SentenceQuestion(
                kind: QuestionKind.logs,
                time: 'time:last_1h',
              ),
              initialResults: const QuestionResultsData(totalCount: 0),
              now: _fixedNow,
            ),
          ),
        );
        expect(find.byType(AppBar), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('question_sentence_tap')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('question_change_button')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('question_star_button')),
          findsOneWidget,
        );

        // Overflow menu opens "This question as SRQL".
        await tester.tap(
          find.byKey(const ValueKey<String>('question_more_menu')),
        );
        await tester.pumpAndSettle();
        expect(find.text('This question as SRQL'), findsOneWidget);
      },
    );
  });
}
