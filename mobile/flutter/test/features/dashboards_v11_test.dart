import 'dart:convert';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/models/panel_data.dart';
import 'package:serviceradar_mobile/core/network/api_auth.dart';
import 'package:serviceradar_mobile/core/network/http_transport.dart';
import 'package:serviceradar_mobile/core/network/serviceradar_api.dart';
import 'package:serviceradar_mobile/features/dashboards/dashboards.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

class _FakeHttpClient implements MobileHttpClient {
  _FakeHttpClient(this._handler);

  final Future<MobileHttpResponse> Function(MobileHttpRequest request) _handler;
  final List<MobileHttpRequest> requests = [];

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) {
    requests.add(request);
    return _handler(request);
  }

  @override
  void close() {}
}

MobileHttpResponse _jsonResponse(Object body, {int statusCode = 200}) {
  return MobileHttpResponse(
    statusCode: statusCode,
    headers: const {'content-type': 'application/json'},
    bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
  );
}

Widget _wrap(Widget child, {Brightness brightness = Brightness.light}) {
  return MaterialApp(
    theme: buildShiftTheme(brightness, TargetPlatform.iOS),
    home: child,
  );
}

void main() {
  final testBaseUri = Uri.parse('https://demo.example.com');
  const testToken = 'synthetic-bearer-token-v11';

  group('KpiGridPanelView', () {
    testWidgets('renders items with severities, units, captions, and nulls', (
      tester,
    ) async {
      const env = PanelEnvelope(
        panelId: 'p-kpi',
        type: 'kpi_grid',
        data: KpiGridPanelData(
          items: [
            KpiGridItem(
              label: 'LCP p75',
              value: 2180,
              text: '2,180',
              unit: 'ms',
              severity: 'ok',
              caption: 'Target <= 2.5s',
            ),
            KpiGridItem(
              label: 'INP p75',
              value: 265,
              unit: 'ms',
              severity: 'warning',
              caption: 'Needs improvement',
            ),
            KpiGridItem(
              label: 'Error rate',
              value: 4.2,
              unit: '%',
              severity: 'critical',
            ),
            KpiGridItem(label: 'TTFB p75', unit: 'ms'),
          ],
        ),
      );

      await tester.pumpWidget(
        _wrap(
          const Scaffold(
            body: SingleChildScrollView(
              padding: EdgeInsets.all(16),
              child: PanelRenderer(envelope: env),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('LCP p75'), findsOneWidget);
      expect(find.text('2,180'), findsOneWidget);
      expect(find.text('Target <= 2.5s'), findsOneWidget);
      expect(find.text('INP p75'), findsOneWidget);
      expect(find.text('265'), findsOneWidget);
      expect(find.text('Error rate'), findsOneWidget);
      expect(find.text('4.2'), findsOneWidget);
      expect(find.text('TTFB p75'), findsOneWidget);
      expect(find.text('No data'), findsOneWidget);
      expect(find.text('—'), findsNothing);
    });

    testWidgets('uses 2 columns on phone and 3 columns on wide width', (
      tester,
    ) async {
      const env = PanelEnvelope(
        panelId: 'p-kpi-cols',
        type: 'kpi_grid',
        data: KpiGridPanelData(
          items: [
            KpiGridItem(label: 'Metric A', value: 10),
            KpiGridItem(label: 'Metric B', value: 20),
            KpiGridItem(label: 'Metric C', value: 30),
          ],
        ),
      );

      await tester.pumpWidget(
        _wrap(
          const Scaffold(
            body: Center(
              child: SizedBox(width: 390, child: PanelRenderer(envelope: env)),
            ),
          ),
        ),
      );
      await tester.pump();
      final phoneA = tester.getTopLeft(find.text('Metric A'));
      final phoneB = tester.getTopLeft(find.text('Metric B'));
      final phoneC = tester.getTopLeft(find.text('Metric C'));
      expect(phoneA.dy, phoneB.dy);
      expect(phoneC.dy, greaterThan(phoneA.dy));

      await tester.pumpWidget(
        _wrap(
          const Scaffold(
            body: Center(
              child: SizedBox(width: 720, child: PanelRenderer(envelope: env)),
            ),
          ),
        ),
      );
      await tester.pump();
      final wideA = tester.getTopLeft(find.text('Metric A'));
      final wideB = tester.getTopLeft(find.text('Metric B'));
      final wideC = tester.getTopLeft(find.text('Metric C'));
      expect(wideA.dy, wideB.dy);
      expect(wideB.dy, wideC.dy);
    });
  });

  group('SeriesPanelChart v1.1', () {
    testWidgets('keeps a missing sample as a gap at its shared timestamp', (
      tester,
    ) async {
      final data = PanelData.fromJson({
        'kind': 'series',
        'style': 'line',
        'unit': 'ms',
        'series': [
          {
            'name': 'A',
            'points': [
              ['2026-06-12T10:00:00Z', 10],
              ['2026-06-12T11:00:00Z', 20],
            ],
          },
          {
            'name': 'B',
            'points': [
              ['2026-06-12T10:00:00Z', null],
              ['2026-06-12T11:00:00Z', 8],
            ],
          },
        ],
      });
      final series = (data as SeriesPanelData).series;
      expect(series[1].points.map((p) => p.value).toList(), [null, 8]);

      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(16),
              child: PanelRenderer(
                envelope: PanelEnvelope(
                  panelId: 'p-gap',
                  type: 'line',
                  data: data,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final bars = tester
          .widget<LineChart>(find.byType(LineChart))
          .data
          .lineBarsData;
      expect(bars[0].dotData.show, isFalse);
      expect(bars[1].spots[0], FlSpot.nullSpot);
      expect(bars[1].spots[1].x, 1);
      expect(bars[1].spots[1].y, 8);
      expect(bars[1].dotData.show, isTrue);
      expect(
        bars[1].dotData.checkToShowDot(bars[1].spots[0], bars[1]),
        isFalse,
      );
      expect(bars[1].dotData.checkToShowDot(bars[1].spots[1], bars[1]), isTrue);
      final painter = bars[1].dotData.getDotPainter(
        bars[1].spots[1],
        100,
        bars[1],
        1,
      );
      expect(painter, isA<FlDotCirclePainter>());
      final circle = painter as FlDotCirclePainter;
      expect(circle.radius, greaterThan(0));
      expect(circle.color, bars[1].color);
    });

    testWidgets(
      'draws dots only for isolated finite samples and preserves all-null series',
      (tester) async {
        final env = PanelEnvelope(
          panelId: 'p-isolated',
          type: 'line',
          data: SeriesPanelData(
            style: 'line',
            series: [
              PanelSeries(
                name: 'All Null',
                points: [
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 10, 0),
                    value: null,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 11, 0),
                    value: null,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 12, 0),
                    value: null,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 13, 0),
                    value: null,
                  ),
                ],
              ),
              PanelSeries(
                name: 'Sparse',
                points: [
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 10, 0),
                    value: null,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 11, 0),
                    value: 8,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 12, 0),
                    value: null,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 13, 0),
                    value: double.nan,
                  ),
                ],
              ),
              PanelSeries(
                name: 'Mixed',
                points: [
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 10, 0),
                    value: 5,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 11, 0),
                    value: null,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 12, 0),
                    value: 12,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 13, 0),
                    value: 14,
                  ),
                ],
              ),
            ],
          ),
        );

        await tester.pumpWidget(
          _wrap(
            Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(16),
                child: PanelRenderer(envelope: env),
              ),
            ),
          ),
        );
        await tester.pump();

        final chart = tester.widget<LineChart>(find.byType(LineChart));
        final bars = chart.data.lineBarsData;
        final palette = ShiftPalette.of(tester.element(find.byType(LineChart)));
        expect(bars.length, 3);
        expect(bars[0].color, palette.chart[0]);
        expect(bars[0].dotData.show, isFalse);
        expect(find.text('All Null'), findsOneWidget);
        expect(find.text('Sparse'), findsOneWidget);
        expect(find.text('Mixed'), findsOneWidget);

        // Sparse: [null, 8, null, NaN] -> dot only at index 1 in series-1 color.
        expect(bars[1].color, palette.chart[1]);
        expect(bars[1].dotData.show, isTrue);
        expect(
          bars[1].dotData.checkToShowDot(bars[1].spots[1], bars[1]),
          isTrue,
        );
        expect(
          bars[1].dotData.checkToShowDot(const FlSpot(1.5, 8), bars[1]),
          isFalse,
        );
        final sparsePainter = bars[1].dotData.getDotPainter(
          bars[1].spots[1],
          33,
          bars[1],
          1,
        ) as FlDotCirclePainter;
        expect(sparsePainter.color, palette.chart[1]);
        expect(sparsePainter.radius, greaterThan(0));

        // Mixed: [5, null, 12, 14] -> dot only at isolated index 0, not 2 or 3.
        expect(bars[2].color, palette.chart[2]);
        expect(bars[2].dotData.show, isTrue);
        expect(
          bars[2].dotData.checkToShowDot(bars[2].spots[0], bars[2]),
          isTrue,
        );
        expect(
          bars[2].dotData.checkToShowDot(bars[2].spots[2], bars[2]),
          isFalse,
        );
        expect(
          bars[2].dotData.checkToShowDot(bars[2].spots[3], bars[2]),
          isFalse,
        );
      },
    );

    testWidgets(
      'configures smooth curves, thresholds, x-axis time labels, and touch tooltip',
      (tester) async {
        final env = PanelEnvelope(
          panelId: 'p-lcp',
          type: 'line',
          data: SeriesPanelData(
            style: 'line',
            unit: 'ms',
            thresholds: const [
              PanelThreshold(
                value: 2500,
                severity: 'warning',
                label: 'Needs work',
              ),
              PanelThreshold(value: 4000, severity: 'critical', label: 'Poor'),
            ],
            series: [
              PanelSeries(
                name: 'LCP p75',
                points: [
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 10, 0),
                    value: 1900,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 12, 0),
                    value: 2250,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 14, 0),
                    value: 2100,
                  ),
                ],
              ),
              PanelSeries(
                name: 'FCP p75',
                points: [
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 10, 0),
                    value: 1100,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 12, 0),
                    value: 1320,
                  ),
                  PanelTrendPoint(
                    timestamp: DateTime.utc(2026, 6, 12, 14, 0),
                    value: 1240,
                  ),
                ],
              ),
            ],
          ),
        );

        await tester.pumpWidget(
          _wrap(
            Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(16),
                child: PanelRenderer(envelope: env),
              ),
            ),
          ),
        );
        await tester.pump();

        final chart = tester.widget<LineChart>(find.byType(LineChart));
        final chartData = chart.data;
        expect(chartData.lineTouchData.enabled, isTrue);
        expect(chartData.lineTouchData.handleBuiltInTouches, isTrue);
        expect(chartData.lineBarsData.length, 2);
        expect(chartData.lineBarsData[0].isCurved, isTrue);
        expect(chartData.lineBarsData[0].preventCurveOverShooting, isTrue);
        expect(chartData.lineBarsData[0].curveSmoothness, 0.25);

        final lines = chartData.extraLinesData.horizontalLines;
        expect(lines.length, 2);
        expect(lines[0].y, 2500);
        expect(lines[0].dashArray, [4, 4]);
        expect(lines[1].y, 4000);
        // Both thresholds are within 2.5x of 2250, so y-axis max covers 4000.
        expect(chartData.maxY, greaterThan(4000));
        expect(chartData.titlesData.bottomTitles.sideTitles.showTitles, isTrue);

        // Legend includes series and threshold badges.
        expect(find.text('LCP p75 (ms)'), findsOneWidget);
        expect(find.text('FCP p75 (ms)'), findsOneWidget);
        expect(find.text('Needs work (2,500 ms)'), findsOneWidget);
        expect(find.text('Poor (4,000 ms)'), findsOneWidget);
      },
    );

    testWidgets('omits far-above thresholds so small series are not squashed', (
      tester,
    ) async {
      final env = PanelEnvelope(
        panelId: 'p-small',
        type: 'line',
        data: SeriesPanelData(
          style: 'line',
          unit: 'ms',
          thresholds: const [
            PanelThreshold(value: 2500, severity: 'warning', label: 'High'),
          ],
          series: [
            PanelSeries(
              name: 'TTFB',
              points: [
                PanelTrendPoint(
                  timestamp: DateTime.utc(2026, 6, 12, 10, 0),
                  value: 18,
                ),
                PanelTrendPoint(
                  timestamp: DateTime.utc(2026, 6, 12, 11, 0),
                  value: 24,
                ),
              ],
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(16),
              child: PanelRenderer(envelope: env),
            ),
          ),
        ),
      );
      await tester.pump();

      final chart = tester.widget<LineChart>(find.byType(LineChart));
      expect(chart.data.maxY, lessThan(100));
      expect(chart.data.extraLinesData.horizontalLines, isEmpty);
    });
  });

  group('TablePanelView v1.1', () {
    testWidgets(
      'formats units, renders severity pills, and opens explicit detail sheet with link',
      (tester) async {
        String? linkedType;
        String? linkedId;
        const env = PanelEnvelope(
          panelId: 'p-routes',
          type: 'table',
          data: TablePanelData(
            columns: [
              TableColumnDef(key: 'route', label: 'Route', type: 'string'),
              TableColumnDef(
                key: 'lcp',
                label: 'LCP',
                type: 'number',
                unit: 'ms',
              ),
            ],
            rows: [
              ['/checkout', 2180],
              ['/home', 940],
            ],
            rowSeverities: [
              [null, 'warning'],
              [null, 'ok'],
            ],
            rowDetails: [
              TableRowDetail(
                title: 'Checkout route',
                fields: [
                  TableRowDetailField(
                    label: 'Host',
                    value: 'web01.example.com',
                  ),
                  TableRowDetailField(label: 'Origin IP', value: '192.0.2.10'),
                ],
                link: TableRowDetailLink(type: 'device', id: 'dev-001'),
              ),
            ],
          ),
        );

        await tester.pumpWidget(
          _wrap(
            Scaffold(
              body: PanelRenderer(
                envelope: env,
                onFeatureLink: (type, id) {
                  linkedType = type;
                  linkedId = id;
                },
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('2,180 ms'), findsOneWidget);
        expect(find.text('940 ms'), findsOneWidget);

        // Tap row 0 -> explicit detail sheet with action button.
        await tester.tap(find.text('/checkout'));
        await tester.pumpAndSettle();

        expect(find.text('Checkout route'), findsOneWidget);
        expect(find.text('web01.example.com'), findsOneWidget);
        expect(find.text('192.0.2.10'), findsOneWidget);
        expect(find.text('Open device'), findsOneWidget);

        await tester.tap(find.text('Open device'));
        await tester.pumpAndSettle();

        expect(linkedType, 'device');
        expect(linkedId, 'dev-001');

        // Tap row 1 (no explicit rowDetail) -> fallback sheet with columns.
        await tester.tap(find.text('/home'));
        await tester.pumpAndSettle();

        expect(find.text('Route'), findsWidgets);
        expect(find.text('LCP'), findsWidgets);
        expect(find.text('Open device'), findsNothing);
      },
    );
  });

  group('DashboardDetailScreen section tabs', () {
    testWidgets('renders tabs when >= 2 sections exist and switches cleanly', (
      tester,
    ) async {
      final fake = _FakeHttpClient((req) async {
        if (req.uri.path == '/api/mobile/v1/dashboards/package/web-rum') {
          return _jsonResponse({
            'id': 'web-rum',
            'title': 'Web RUM',
            'favorite': false,
            'template': false,
            'variables': [],
            'panels': [
              {
                'id': 'p-ov',
                'title': 'Core Web Vitals',
                'type': 'kpi_grid',
                'section': 'Overview',
                'layout': {'x': 0, 'y': 0, 'w': 12, 'h': 3},
                'refresh_seconds': 0,
              },
              {
                'id': 'p-rt',
                'title': 'Slow routes',
                'type': 'table',
                'section': 'Routes',
                'layout': {'x': 0, 'y': 3, 'w': 12, 'h': 4},
                'refresh_seconds': 0,
              },
              {
                'id': 'p-gen',
                'title': 'Collector notes',
                'type': 'stat',
                'layout': {'x': 0, 'y': 7, 'w': 12, 'h': 2},
                'refresh_seconds': 0,
              },
            ],
          });
        }
        if (req.uri.path.endsWith('/panels/p-ov/data')) {
          return _jsonResponse({
            'panel_id': 'p-ov',
            'type': 'kpi_grid',
            'data': {
              'kind': 'kpi_grid',
              'items': [
                {'label': 'LCP p75', 'value': 2180, 'unit': 'ms'},
              ],
            },
          });
        }
        if (req.uri.path.endsWith('/panels/p-rt/data')) {
          return _jsonResponse({
            'panel_id': 'p-rt',
            'type': 'table',
            'data': {
              'kind': 'table',
              'columns': [
                {'key': 'route', 'label': 'Route', 'type': 'string'},
              ],
              'rows': [
                ['/pricing'],
              ],
            },
          });
        }
        if (req.uri.path.endsWith('/panels/p-gen/data')) {
          return _jsonResponse({
            'panel_id': 'p-gen',
            'type': 'stat',
            'data': {'kind': 'value', 'value': 42, 'label': 'Beacons/s'},
          });
        }
        return _jsonResponse({}, statusCode: 404);
      });

      await tester.pumpWidget(
        _wrap(
          DashboardDetailScreen(
            api: ServiceRadarApi(httpClient: fake),
            baseUri: testBaseUri,
            auth: const StaticApiAuth(testToken),
            dashboardId: 'web-rum',
            dashboardType: 'package',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('dashboard_section_tabs')),
        findsOneWidget,
      );
      expect(find.text('Overview'), findsOneWidget);
      expect(find.text('Routes'), findsOneWidget);
      expect(find.text('General'), findsOneWidget);
      expect(find.text('Core Web Vitals'), findsOneWidget);
      expect(find.text('Slow routes'), findsNothing);
      expect(find.text('Collector notes'), findsNothing);

      final fetchesBeforeSwitch = fake.requests
          .where((r) => r.uri.path.endsWith('/data'))
          .length;
      expect(fetchesBeforeSwitch, 3);

      await tester.tap(find.text('Routes'));
      await tester.pumpAndSettle();

      expect(find.text('Slow routes'), findsOneWidget);
      expect(find.text('/pricing'), findsOneWidget);
      expect(find.text('Core Web Vitals'), findsNothing);

      // Switching tabs uses cached panel states with zero refetches.
      final fetchesAfterSwitch = fake.requests
          .where((r) => r.uri.path.endsWith('/data'))
          .length;
      expect(fetchesAfterSwitch, fetchesBeforeSwitch);

      await tester.tap(find.text('General'));
      await tester.pumpAndSettle();
      expect(find.text('Collector notes'), findsOneWidget);
      expect(find.text('Beacons/s'), findsOneWidget);
    });

    testWidgets('hides section tab strip when 0 or 1 distinct sections exist', (
      tester,
    ) async {
      final fake = _FakeHttpClient((req) async {
        if (req.uri.path == '/api/mobile/v1/dashboards/authored/d-one') {
          return _jsonResponse({
            'id': 'd-one',
            'title': 'Single section',
            'favorite': false,
            'template': false,
            'variables': [],
            'panels': [
              {
                'id': 'p1',
                'title': 'Panel One',
                'type': 'stat',
                'section': 'Overview',
                'layout': {'x': 0, 'y': 0, 'w': 12, 'h': 3},
                'refresh_seconds': 0,
              },
              {
                'id': 'p2',
                'title': 'Panel Two',
                'type': 'stat',
                'layout': {'x': 0, 'y': 3, 'w': 12, 'h': 3},
                'refresh_seconds': 0,
              },
            ],
          });
        }
        return _jsonResponse({
          'panel_id': 'p',
          'type': 'stat',
          'data': {'kind': 'value', 'value': 10},
        });
      });

      await tester.pumpWidget(
        _wrap(
          DashboardDetailScreen(
            api: ServiceRadarApi(httpClient: fake),
            baseUri: testBaseUri,
            auth: const StaticApiAuth(testToken),
            dashboardId: 'd-one',
            dashboardType: 'authored',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('dashboard_section_tabs')),
        findsNothing,
      );
      expect(find.text('Panel One'), findsOneWidget);
      expect(find.text('Panel Two'), findsOneWidget);
    });
  });
}
