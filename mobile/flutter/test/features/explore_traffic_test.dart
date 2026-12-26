import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/network/api_auth.dart';
import 'package:serviceradar_mobile/core/network/http_transport.dart';
import 'package:serviceradar_mobile/core/network/serviceradar_api.dart';
import 'package:serviceradar_mobile/features/explore/explore.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

final DateTime _fixedNow = DateTime.utc(2026, 6, 15, 14, 37, 42);

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
    home: child,
  );
}

MobileHttpResponse _jsonResponse(int statusCode, Map<String, Object?> body) {
  return MobileHttpResponse(
    statusCode: statusCode,
    headers: const <String, String>{'content-type': 'application/json'},
    bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
  );
}

class _StubSrqlHttpClient implements MobileHttpClient {
  _StubSrqlHttpClient(this.onQuery);

  final Future<MobileHttpResponse> Function(String query) onQuery;

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) {
    final decoded = jsonDecode(utf8.decode(request.body ?? Uint8List(0)));
    final query = (decoded is Map ? decoded['query'] : '')?.toString() ?? '';
    return onQuery(query);
  }

  @override
  void close() {}
}

class _CompleterTrafficSource implements TrafficDataSource {
  final Completer<TrafficBreakdown> pending = Completer<TrafficBreakdown>();

  @override
  Future<TrafficBreakdown> loadBreakdown({
    required TrafficSplit split,
    required TrafficTimeRange range,
    required DateTime now,
  }) => pending.future;

  @override
  Future<List<FlowRecord>> loadFlows({
    required DateTime start,
    required DateTime end,
    String? filterClause,
    int limit = 100,
  }) async => const <FlowRecord>[];
}

SrqlTrafficDataSource _makeSource(
  Future<MobileHttpResponse> Function(String query) onQuery,
) {
  return SrqlTrafficDataSource(
    api: ServiceRadarApi(httpClient: _StubSrqlHttpClient(onQuery)),
    baseUri: Uri.parse('https://demo.example.invalid'),
    auth: const StaticApiAuth('tok'),
  );
}

MobileHttpResponse _defaultTrafficResponse(String query) {
  if (query.contains('bucket:')) {
    return _jsonResponse(200, {
      'results': [
        {'bucket': '2026-06-15T14:00:00Z', 'total_bytes': 15000000},
        {'bucket': '2026-06-15T14:01:00Z', 'total_bytes': 30000000},
      ],
    });
  }
  if (query.contains('count_distinct') && query.contains('2026-06-14')) {
    return _jsonResponse(200, {
      'results': [
        {'total_bytes': 40000000, 'exporters': 2},
      ],
    });
  }
  if (query.contains('count_distinct')) {
    return _jsonResponse(200, {
      'results': [
        {'total_bytes': 45000000, 'exporters': 3},
      ],
    });
  }
  return _jsonResponse(200, {
    'results': [
      {
        'dst_endpoint_ip': '192.0.2.10',
        'dst_country_iso2': 'US',
        'asn': 64512,
        'total_bytes': 30000000,
      },
      {'dst_endpoint_ip': '198.51.100.20', 'total_bytes': 15000000},
    ],
  });
}

ExtendedTrafficBreakdown _syntheticBreakdown({
  List<TrafficTimePoint> series = const <TrafficTimePoint>[],
  Duration seriesBucket = const Duration(minutes: 1),
  BigInt? totalBytes,
}) {
  final window = TrafficTimeRange.last1h.windowEndingAtLastWholeMinute(
    _fixedNow,
  );
  final total = totalBytes ?? BigInt.from(450000000); // 1 Mbit/s avg over 1h.
  return ExtendedTrafficBreakdown(
    split: TrafficSplit.talkers,
    dimension: TrafficBreakdownDimension.receiver,
    windowStart: window.start,
    windowEnd: window.end,
    totalBytes: total,
    yesterdayBytes: total,
    items: <TrafficBarItem>[
      TrafficBarItem(
        id: 'bar_0',
        label: '192.0.2.10',
        bytes: BigInt.from(300000000),
      ),
      TrafficBarItem(
        id: 'bar_1',
        label: '198.51.100.20',
        bytes: BigInt.from(150000000),
      ),
    ],
    series: series,
    seriesBucket: seriesBucket,
    exporterCount: 2,
  );
}

void main() {
  group('SrqlTrafficDataSource parallel load & SWR cache', () {
    test('issues all 4 queries concurrently', () async {
      final allFourArrived = Completer<void>();
      var inFlight = 0;
      var peakInFlight = 0;

      final source = _makeSource((query) async {
        inFlight++;
        if (inFlight > peakInFlight) peakInFlight = inFlight;
        if (inFlight == 4 && !allFourArrived.isCompleted) {
          allFourArrived.complete();
        }
        await allFourArrived.future.timeout(const Duration(seconds: 2));
        inFlight--;
        return _defaultTrafficResponse(query);
      });

      final res = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow,
      );

      expect(peakInFlight, 4);
      expect(res.items.length, 2);
      expect(res.yesterdayBytes, BigInt.from(40000000));
      expect(res.totalBytes, BigInt.from(45000000));
      expect(res.exporterCount, 3);
      expect(res.series.length, 2);
    });

    test(
      'rethrows primary errors even when secondary queries succeed',
      () async {
        final timeoutSource = _makeSource((query) async {
          if (query.contains('by dst_endpoint_ip')) {
            throw const MobileHttpException(kind: MobileHttpErrorKind.timeout);
          }
          return _defaultTrafficResponse(query);
        });
        await expectLater(
          timeoutSource.loadDimensionBreakdown(
            dimension: TrafficBreakdownDimension.receiver,
            range: TrafficTimeRange.last1h,
            now: _fixedNow,
          ),
          throwsA(isA<TrafficTimeoutException>()),
        );

        final errorSource = _makeSource((query) async {
          if (query.contains('by dst_endpoint_ip')) {
            return _jsonResponse(500, {'error': 'query failed'});
          }
          return _defaultTrafficResponse(query);
        });
        await expectLater(
          errorSource.loadDimensionBreakdown(
            dimension: TrafficBreakdownDimension.receiver,
            range: TrafficTimeRange.last1h,
            now: _fixedNow,
          ),
          throwsA(isA<TrafficQueryException>()),
        );

        final starRocksSource = _makeSource((query) async {
          if (query.contains('by dst_endpoint_ip')) {
            return _jsonResponse(400, {'error': 'starrocks_required'});
          }
          return _defaultTrafficResponse(query);
        });
        await expectLater(
          starRocksSource.loadDimensionBreakdown(
            dimension: TrafficBreakdownDimension.receiver,
            range: TrafficTimeRange.last1h,
            now: _fixedNow,
          ),
          throwsA(isA<TrafficStarRocksRequiredException>()),
        );
      },
    );

    test('swallows non-StarRocks secondary errors and rethrows StarRocks missing from secondary', () async {
      final flakySecondary = _makeSource((query) async {
        if (query.contains('count_distinct') || query.contains('bucket:')) {
          return _jsonResponse(500, {'error': 'secondary boom'});
        }
        return _defaultTrafficResponse(query);
      });
      final okRes = await flakySecondary.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow,
      );
      expect(okRes.items.length, 2);
      expect(okRes.totalBytes, BigInt.from(45000000));
      expect(okRes.yesterdayBytes, isNull);
      expect(okRes.series, isEmpty);

      for (final match in <String>['2026-06-14', 'bucket:']) {
        final missingSource = _makeSource((query) async {
          if (query.contains(match)) {
            return _jsonResponse(409, {'error': 'starrocks_required'});
          }
          return _defaultTrafficResponse(query);
        });
        await expectLater(
          missingSource.loadDimensionBreakdown(
            dimension: TrafficBreakdownDimension.receiver,
            range: TrafficTimeRange.last1h,
            now: _fixedNow,
          ),
          throwsA(isA<TrafficStarRocksRequiredException>()),
        );
      }
    });

    test('caches by (dimension, range) for 60s and honors clearCache / forceRefresh', () async {
      var calls = 0;
      final source = _makeSource((query) async {
        calls++;
        return _defaultTrafficResponse(query);
      });

      await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow,
      );
      expect(calls, 4);

      // Within 60s TTL: cache hit, no new queries.
      await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 30)),
      );
      expect(calls, 4);

      // Different dimension: cache miss.
      await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.sender,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 30)),
      );
      expect(calls, 8);

      // Different range: cache miss.
      await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last6h,
        now: _fixedNow.add(const Duration(seconds: 30)),
      );
      expect(calls, 12);

      // forceRefresh bypasses cache.
      final forced = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 40)),
        forceRefresh: true,
      );
      expect(calls, 16);

      // Past 60s TTL from latest fetch: stale entry is served immediately
      // and revalidated in the background.
      final revalidated = Completer<ExtendedTrafficBreakdown>();
      final stale = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 101)),
        onRevalidated: revalidated.complete,
      );
      expect(identical(stale, forced), isTrue);
      final fresh = await revalidated.future;
      expect(identical(fresh, stale), isFalse);
      expect(calls, 20);

      // The revalidated entry is fresh again: cache hit, no new queries.
      final cachedFresh = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 102)),
      );
      expect(identical(cachedFresh, fresh), isTrue);
      expect(calls, 20);

      // clearCache forces refetch even within TTL.
      source.clearCache();
      await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 105)),
      );
      expect(calls, 24);
    });
  });

  group('SWR revalidation failures', () {
    test('a StarRocks-required revalidation evicts the stale entry', () async {
      var starRocksGone = false;
      var calls = 0;
      final source = _makeSource((query) async {
        calls++;
        if (starRocksGone) {
          return _jsonResponse(409, {'error': 'starrocks_required'});
        }
        return _defaultTrafficResponse(query);
      });

      final first = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow,
      );

      starRocksGone = true;
      final unavailable = Completer<void>();
      var revalidatedCalls = 0;
      final stale = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 61)),
        onRevalidated: (_) => revalidatedCalls++,
        onStarRocksRequired: unavailable.complete,
      );
      expect(identical(stale, first), isTrue);
      await unavailable.future;
      expect(revalidatedCalls, 0);

      final callsBefore = calls;
      await expectLater(
        source.loadDimensionBreakdown(
          dimension: TrafficBreakdownDimension.receiver,
          range: TrafficTimeRange.last1h,
          now: _fixedNow.add(const Duration(seconds: 62)),
        ),
        throwsA(isA<TrafficStarRocksRequiredException>()),
      );
      expect(calls, greaterThan(callsBefore));
    });

    test('a transient revalidation failure keeps the stale entry', () async {
      var failing = false;
      var calls = 0;
      final source = _makeSource((query) async {
        calls++;
        if (failing) {
          return _jsonResponse(503, {'error': 'service_unavailable'});
        }
        return _defaultTrafficResponse(query);
      });

      final first = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow,
      );

      final callsAfterFirst = calls;
      failing = true;
      var unavailableCalls = 0;
      final stale = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 61)),
        onStarRocksRequired: () => unavailableCalls++,
      );
      expect(identical(stale, first), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(calls, greaterThan(callsAfterFirst));
      expect(unavailableCalls, 0);

      final again = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 62)),
      );
      expect(identical(again, first), isTrue);
    });

    test(
      'forceRefresh evicts the cached entry on StarRocks-required failure',
      () async {
        var starRocksGone = false;
        var calls = 0;
        final source = _makeSource((query) async {
          calls++;
          if (starRocksGone) {
            return _jsonResponse(409, {'error': 'starrocks_required'});
          }
          return _defaultTrafficResponse(query);
        });

        await source.loadDimensionBreakdown(
          dimension: TrafficBreakdownDimension.receiver,
          range: TrafficTimeRange.last1h,
          now: _fixedNow,
        );

        starRocksGone = true;
        await expectLater(
          source.loadDimensionBreakdown(
            dimension: TrafficBreakdownDimension.receiver,
            range: TrafficTimeRange.last1h,
            now: _fixedNow.add(const Duration(seconds: 10)),
            forceRefresh: true,
          ),
          throwsA(isA<TrafficStarRocksRequiredException>()),
        );

        final callsBefore = calls;
        await expectLater(
          source.loadDimensionBreakdown(
            dimension: TrafficBreakdownDimension.receiver,
            range: TrafficTimeRange.last1h,
            now: _fixedNow.add(const Duration(seconds: 15)),
          ),
          throwsA(isA<TrafficStarRocksRequiredException>()),
        );
        expect(calls, greaterThan(callsBefore));
      },
    );

    test('secondary StarRocks-required beats a transient primary failure and evicts cache', () async {
      var mode = 'ok';
      final source = _makeSource((query) async {
        if (mode == 'ok') return _defaultTrafficResponse(query);
        if (query.contains('by dst_endpoint_ip')) {
          if (mode == 'timeout_plus_sr') {
            throw const MobileHttpException(kind: MobileHttpErrorKind.timeout);
          }
          return _jsonResponse(503, {'error': 'service_unavailable'});
        }
        if (query.contains('bucket:')) {
          return _jsonResponse(409, {'error': 'starrocks_required'});
        }
        return _defaultTrafficResponse(query);
      });

      final first = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow,
      );

      // Background revalidation: primary 503 + secondary starrocks_required.
      mode = '503_plus_sr';
      final unavailable = Completer<void>();
      final stale = await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 61)),
        onStarRocksRequired: unavailable.complete,
      );
      expect(identical(stale, first), isTrue);
      await unavailable.future;

      // Subsequent load inside TTL sees the evicted entry, not stale data.
      mode = 'timeout_plus_sr';
      await expectLater(
        source.loadDimensionBreakdown(
          dimension: TrafficBreakdownDimension.receiver,
          range: TrafficTimeRange.last1h,
          now: _fixedNow.add(const Duration(seconds: 62)),
        ),
        throwsA(isA<TrafficStarRocksRequiredException>()),
      );

      // Re-seed cache, then verify forceRefresh also prioritizes secondary SR.
      mode = 'ok';
      await source.loadDimensionBreakdown(
        dimension: TrafficBreakdownDimension.receiver,
        range: TrafficTimeRange.last1h,
        now: _fixedNow.add(const Duration(seconds: 70)),
      );
      mode = 'timeout_plus_sr';
      await expectLater(
        source.loadDimensionBreakdown(
          dimension: TrafficBreakdownDimension.receiver,
          range: TrafficTimeRange.last1h,
          now: _fixedNow.add(const Duration(seconds: 75)),
          forceRefresh: true,
        ),
        throwsA(isA<TrafficStarRocksRequiredException>()),
      );
      await expectLater(
        source.loadDimensionBreakdown(
          dimension: TrafficBreakdownDimension.receiver,
          range: TrafficTimeRange.last1h,
          now: _fixedNow.add(const Duration(seconds: 76)),
        ),
        throwsA(isA<TrafficStarRocksRequiredException>()),
      );
    });
  });

  group('TrafficStackedAreaChart Y-axis labels', () {
    testWidgets(
      'renders top, mid, and 0 labels derived from series and indents time labels',
      (tester) async {
        // 30_000_000 bytes over 60s = 4.0 Mbit/s peak; mid = 2.0 Mbit/s.
        final series = <TrafficTimePoint>[
          TrafficTimePoint(
            timestamp: DateTime.utc(2026, 6, 15, 14, 0),
            totalBytes: BigInt.from(15000000),
          ),
          TrafficTimePoint(
            timestamp: DateTime.utc(2026, 6, 15, 14, 1),
            totalBytes: BigInt.from(30000000),
          ),
        ];

        await tester.pumpWidget(
          _wrap(
            Scaffold(
              body: TrafficStackedAreaChart(
                shares: const <double>[0.5, 0.3, 0.1, 0.1],
                series: series,
                seriesBucket: const Duration(minutes: 1),
                leftLabel: '14:00',
                centerLabel: '14:30',
                rightLabel: '15:00',
              ),
            ),
          ),
        );

        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_top')),
              )
              .data,
          '4.0 Mbit/s',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_mid')),
              )
              .data,
          '2.0 Mbit/s',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_bottom')),
              )
              .data,
          '0',
        );

        // Left time label should align right of the Y-axis column.
        final yTopRect = tester.getRect(
          find.byKey(const ValueKey('traffic_chart_y_axis_top')),
        );
        final leftTimeRect = tester.getRect(find.text('14:00'));
        expect(leftTimeRect.left, greaterThan(yTopRect.right));
      },
    );

    testWidgets(
      'honors explicit peakBitsPerSecond and hides ticks when muted',
      (tester) async {
        await tester.pumpWidget(
          _wrap(
            const Scaffold(
              body: TrafficStackedAreaChart(
                shares: <double>[0.6, 0.4],
                peakBitsPerSecond: 20e6,
                leftLabel: '14:00',
                rightLabel: '15:00',
              ),
            ),
          ),
        );

        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_top')),
              )
              .data,
          '20 Mbit/s',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_mid')),
              )
              .data,
          '10 Mbit/s',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_bottom')),
              )
              .data,
          '0',
        );

        await tester.pumpWidget(
          _wrap(
            const Scaffold(
              body: TrafficStackedAreaChart(
                shares: <double>[0.6, 0.4],
                peakBitsPerSecond: 20e6,
                muted: true,
                yAxisLabel: 'Muted axis',
              ),
            ),
          ),
        );

        expect(
          find.byKey(const ValueKey('traffic_chart_y_axis_top')),
          findsNothing,
        );
        expect(find.text('Muted axis'), findsOneWidget);
      },
    );
  });

  group('ExploreScreen & TrafficScreen integration', () {
    testWidgets(
      'ExploreScreen shows loading skeleton while fetching and Y-axis once loaded',
      (tester) async {
        final source = _CompleterTrafficSource();
        await tester.pumpWidget(
          _wrap(
            ExploreScreen(
              flowsStarRocksAvailable: true,
              trafficDataSource: source,
              clock: () => _fixedNow,
            ),
          ),
        );

        expect(
          find.byKey(const ValueKey('explore_traffic_loading')),
          findsOneWidget,
        );

        // Complete with empty series; Y-axis falls back to average bit rate (1.0 Mbit/s).
        source.pending.complete(_syntheticBreakdown());
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('explore_traffic_loading')),
          findsNothing,
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_top')),
              )
              .data,
          '1.0 Mbit/s',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_mid')),
              )
              .data,
          '500 kbit/s',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_bottom')),
              )
              .data,
          '0',
        );
      },
    );

    testWidgets(
      'TrafficScreen renders Y-axis labels from series and fallback average',
      (tester) async {
        // With series: 75_000_000 bytes / 60s = 10 Mbit/s peak.
        final withSeries = _syntheticBreakdown(
          series: <TrafficTimePoint>[
            TrafficTimePoint(
              timestamp: DateTime.utc(2026, 6, 15, 14, 0),
              totalBytes: BigInt.from(37500000),
            ),
            TrafficTimePoint(
              timestamp: DateTime.utc(2026, 6, 15, 14, 1),
              totalBytes: BigInt.from(75000000),
            ),
          ],
        );

        await tester.pumpWidget(
          _wrap(
            TrafficScreen(initialBreakdown: withSeries, clock: () => _fixedNow),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_top')),
              )
              .data,
          '10 Mbit/s',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_mid')),
              )
              .data,
          '5.0 Mbit/s',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_bottom')),
              )
              .data,
          '0',
        );

        // Without series: fallback to average rate (1.0 Mbit/s).
        await tester.pumpWidget(
          _wrap(
            TrafficScreen(
              key: const ValueKey('traffic_fallback'),
              initialBreakdown: _syntheticBreakdown(),
              clock: () => _fixedNow,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_top')),
              )
              .data,
          '1.0 Mbit/s',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_mid')),
              )
              .data,
          '500 kbit/s',
        );
        expect(
          tester
              .widget<Text>(
                find.byKey(const ValueKey('traffic_chart_y_axis_bottom')),
              )
              .data,
          '0',
        );
      },
    );
  });

  testWidgets('a long-lived Traffic screen reads the clock at each load', (
    tester,
  ) async {
    var clockNow = _fixedNow;
    final queries = <String>[];
    final source = _makeSource((query) async {
      queries.add(query);
      return _defaultTrafficResponse(query);
    });

    await tester.pumpWidget(
      _wrap(TrafficScreen(dataSource: source, clock: () => clockNow)),
    );
    await tester.pumpAndSettle();
    expect(queries, isNotEmpty);
    expect(queries.any((q) => q.contains('14:37:00')), isTrue);
    expect(queries.any((q) => q.contains('14:47:00')), isFalse);

    clockNow = _fixedNow.add(const Duration(minutes: 10));
    queries.clear();
    await tester.fling(
      find.byKey(const ValueKey<String>('traffic_breakdown_list')),
      const Offset(0, 400),
      1000,
    );
    await tester.pumpAndSettle();

    expect(queries, isNotEmpty);
    expect(queries.any((q) => q.contains('14:47:00')), isTrue);
    expect(queries.any((q) => q.contains('14:37:00')), isFalse);
  });

  testWidgets(
    'Traffic switches to the StarRocks-required view when revalidation reports it',
    (tester) async {
      var starRocksGone = false;
      var clockNow = _fixedNow;
      final source = _makeSource((query) async {
        if (starRocksGone) {
          return _jsonResponse(409, {'error': 'starrocks_required'});
        }
        return _defaultTrafficResponse(query);
      });

      await tester.pumpWidget(
        _wrap(TrafficScreen(dataSource: source, clock: () => clockNow)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ShiftNoStarRocksView), findsNothing);

      starRocksGone = true;
      clockNow = _fixedNow.add(const Duration(seconds: 61));
      await tester.pumpWidget(
        _wrap(
          TrafficScreen(
            key: const ValueKey<String>('second'),
            dataSource: source,
            clock: () => clockNow,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ShiftNoStarRocksView), findsOneWidget);
    },
  );

  testWidgets(
    'TrafficScreen pull-to-refresh evicts cache so next screen sees StarRocks-required',
    (tester) async {
      var starRocksGone = false;
      final clockNow = _fixedNow;
      final source = _makeSource((query) async {
        if (starRocksGone) {
          return _jsonResponse(409, {'error': 'starrocks_required'});
        }
        return _defaultTrafficResponse(query);
      });

      await tester.pumpWidget(
        _wrap(TrafficScreen(dataSource: source, clock: () => clockNow)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ShiftNoStarRocksView), findsNothing);

      starRocksGone = true;
      await tester.fling(
        find.byKey(const ValueKey<String>('traffic_breakdown_list')),
        const Offset(0, 400),
        1000,
      );
      await tester.pumpAndSettle();
      expect(find.byType(ShiftNoStarRocksView), findsOneWidget);

      // Opening a second screen inside the 60s TTL must not leak stale cache.
      await tester.pumpWidget(
        _wrap(
          TrafficScreen(
            key: const ValueKey<String>('after_forced_refresh'),
            dataSource: source,
            clock: () => clockNow.add(const Duration(seconds: 10)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ShiftNoStarRocksView), findsOneWidget);
    },
  );

  testWidgets(
    'ExploreScreen switches to unavailable state when revalidation reports StarRocks-required',
    (tester) async {
      var starRocksGone = false;
      var clockNow = _fixedNow;
      final source = _makeSource((query) async {
        if (starRocksGone) {
          return _jsonResponse(409, {'error': 'starrocks_required'});
        }
        return _defaultTrafficResponse(query);
      });

      await tester.pumpWidget(
        _wrap(
          ExploreScreen(
            flowsStarRocksAvailable: true,
            trafficDataSource: source,
            clock: () => clockNow,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Not recorded on this server'), findsNothing);

      starRocksGone = true;
      clockNow = _fixedNow.add(const Duration(seconds: 61));
      await tester.pumpWidget(
        _wrap(
          ExploreScreen(
            key: const ValueKey<String>('explore_revalidated'),
            flowsStarRocksAvailable: true,
            trafficDataSource: source,
            clock: () => clockNow,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Not recorded on this server'), findsOneWidget);
    },
  );
}
