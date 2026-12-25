import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/core/models/panel_data.dart';
import 'package:serviceradar_mobile/core/network/api_auth.dart';
import 'package:serviceradar_mobile/core/network/http_transport.dart';
import 'package:serviceradar_mobile/core/network/serviceradar_api.dart';
import 'package:serviceradar_mobile/features/dashboards/dashboards.dart';
import 'package:serviceradar_mobile/features/fieldsurvey/fieldsurvey.dart';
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

MobileHttpResponse _jsonResponse(
  Object body, {
  int statusCode = 200,
  Map<String, String> headers = const {'content-type': 'application/json'},
}) {
  return MobileHttpResponse(
    statusCode: statusCode,
    headers: headers,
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
  final contractsDir = Directory('../../contracts/mobile');
  final testBaseUri = Uri.parse('https://demo.example.com');
  const testToken = 'synthetic-bearer-token-001';

  group('PanelRenderer all 10 kinds + errors', () {
    testWidgets('renders value, gauge, availability, series, categories', (
      tester,
    ) async {
      final valueEnv = PanelEnvelope(
        panelId: 'p-val',
        type: 'stat',
        data: ValuePanelData(
          value: 42,
          text: '42',
          unit: 'ms',
          label: 'Median latency',
          trend: [
            PanelTrendPoint(
              timestamp: DateTime.utc(2026, 6, 12, 10),
              value: 40,
            ),
            PanelTrendPoint(
              timestamp: DateTime.utc(2026, 6, 12, 11),
              value: 38,
            ),
            PanelTrendPoint(
              timestamp: DateTime.utc(2026, 6, 12, 12),
              value: 42,
            ),
          ],
        ),
      );
      final gaugeEnv = const PanelEnvelope(
        panelId: 'p-gauge',
        type: 'gauge',
        data: GaugePanelData(
          value: 76,
          min: 0,
          max: 100,
          text: '76',
          unit: '%',
          label: 'Disk used',
          severity: 'warning',
        ),
      );
      final availEnv = const PanelEnvelope(
        panelId: 'p-avail',
        type: 'availability',
        data: AvailabilityPanelData(
          available: 9,
          total: 12,
          ratio: 0.75,
          text: '75.0%',
          label: 'Core switches',
        ),
      );
      final seriesEnv = PanelEnvelope(
        panelId: 'p-series',
        type: 'area',
        data: SeriesPanelData(
          style: 'area',
          unit: 'Mbps',
          series: [
            PanelSeries(
              name: 'Bits in',
              points: [
                PanelTrendPoint(
                  timestamp: DateTime.utc(2026, 6, 12, 10),
                  value: 64,
                ),
                PanelTrendPoint(
                  timestamp: DateTime.utc(2026, 6, 12, 11),
                  value: null,
                ),
                PanelTrendPoint(
                  timestamp: DateTime.utc(2026, 6, 12, 12),
                  value: 81.25,
                ),
              ],
            ),
          ],
        ),
      );
      final catEnv = const PanelEnvelope(
        panelId: 'p-cat',
        type: 'bar',
        data: CategoriesPanelData(
          items: [
            CategoryItem(label: 'router', value: 12, text: '12'),
            CategoryItem(
              label: 'switch',
              value: 30,
              text: '30',
              severity: 'warning',
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: ListView(
              children: [
                PanelRenderer(envelope: valueEnv),
                PanelRenderer(envelope: gaugeEnv),
                PanelRenderer(envelope: availEnv),
                PanelRenderer(envelope: seriesEnv),
                PanelRenderer(envelope: catEnv),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Median latency'), findsOneWidget);
      expect(find.text('Disk used'), findsOneWidget);
      expect(find.text('75.0%'), findsOneWidget);
      expect(find.text('9 of 12'), findsOneWidget);
      expect(find.text('Bits in (Mbps)'), findsOneWidget);
      expect(find.text('router'), findsOneWidget);
      expect(find.text('switch'), findsOneWidget);
    });

    testWidgets(
      'renders status_list, table, pivot, map (headless), unsupported',
      (tester) async {
        final statusEnv = const PanelEnvelope(
          panelId: 'p-status',
          type: 'status_list',
          data: StatusListPanelData(
            items: [
              StatusListItem(
                label: 'host01.example.com',
                status: 'ok',
                statusText: 'ok',
              ),
              StatusListItem(
                label: 'host02.example.com',
                status: 'warning',
                statusText: 'degraded',
                detail: 'High latency',
              ),
            ],
          ),
        );
        final tableEnv = const PanelEnvelope(
          panelId: 'p-table',
          type: 'table',
          data: TablePanelData(
            truncated: true,
            columns: [
              TableColumnDef(
                key: 'hostname',
                label: 'Hostname',
                type: 'string',
              ),
              TableColumnDef(key: 'ports', label: 'Ports', type: 'number'),
              TableColumnDef(key: 'managed', label: 'Managed', type: 'boolean'),
            ],
            rows: [
              ['host01.example.com', 48, true],
              ['host02.example.com', null, false],
            ],
          ),
        );
        final pivotEnv = const PanelEnvelope(
          panelId: 'p-pivot',
          type: 'pivot',
          data: PivotPanelData(
            rowLabel: 'Site',
            columns: ['down', 'up', 'Total'],
            rows: [
              PivotRow(label: 'SITE01', cells: [2, 40, 42]),
              PivotRow(label: 'SITE02', cells: [null, 17, 17]),
            ],
          ),
        );
        final mapEnv = const PanelEnvelope(
          panelId: 'p-map',
          type: 'map',
          data: MapPanelData(
            layers: [
              MapLayerSpec(
                id: 'sites',
                type: 'scatterplot',
                position: ['longitude', 'latitude'],
              ),
            ],
          ),
        );
        final unsupportedEnv = const PanelEnvelope(
          panelId: 'p-unknown',
          type: 'heatmap',
          data: UnsupportedPanelData(kind: 'heatmap_matrix'),
        );

        await tester.pumpWidget(
          _wrap(
            Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    PanelRenderer(envelope: statusEnv),
                    PanelRenderer(envelope: tableEnv),
                    PanelRenderer(envelope: pivotEnv),
                    PanelRenderer(envelope: mapEnv, headlessMap: true),
                    PanelRenderer(envelope: unsupportedEnv),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('host01.example.com'), findsNWidgets(2));
        expect(find.text('High latency'), findsOneWidget);
        expect(find.text('Yes'), findsOneWidget);
        expect(find.text('No'), findsOneWidget);
        expect(
          find.text('Results were truncated. Narrow the range or open on web.'),
          findsOneWidget,
        );
        // No placeholder dashes in table/pivot cells.
        expect(find.text('-'), findsNothing);
        expect(find.text('—'), findsNothing);
        expect(find.text('SITE01'), findsOneWidget);
        expect(find.text('SITE02'), findsOneWidget);
        expect(find.text('1 layers · 0 features'), findsOneWidget);
        expect(find.textContaining('heatmap_matrix'), findsOneWidget);
      },
    );

    testWidgets('handles forbidden, starrocks_required, and query_failed', (
      tester,
    ) async {
      var retried = false;
      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: ListView(
              children: [
                const PanelRenderer(
                  envelope: PanelEnvelope(
                    panelId: 'e1',
                    type: 'stat',
                    error: PanelError(code: 'forbidden', message: 'Denied'),
                  ),
                ),
                const PanelRenderer(
                  envelope: PanelEnvelope(
                    panelId: 'e2',
                    type: 'line',
                    error: PanelError(
                      code: 'starrocks_required',
                      message: 'StarRocks missing',
                    ),
                  ),
                ),
                PanelRenderer(
                  envelope: const PanelEnvelope(
                    panelId: 'e3',
                    type: 'stat',
                    error: PanelError(
                      code: 'query_failed',
                      message: 'Temporary timeout',
                    ),
                  ),
                  onRetry: () => retried = true,
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.text('You do not have access to this panel'), findsOneWidget);
      expect(
        find.text('Traffic between hosts is not recorded here'),
        findsOneWidget,
      );
      expect(find.text('Temporary timeout'), findsOneWidget);
      // Only query_failed exposes the Try again button.
      expect(find.text('Try again'), findsOneWidget);

      await tester.tap(find.text('Try again'));
      expect(retried, isTrue);
    });
  });

  group('DashboardsScreen & DashboardDetailScreen', () {
    testWidgets(
      'lists authored and package dashboards, toggles favorite, paginates',
      (tester) async {
        final fake = _FakeHttpClient((req) async {
          expect(req.headers['authorization'], 'Bearer $testToken');
          if (req.uri.path == '/api/mobile/v1/dashboards') {
            final page = req.uri.queryParameters['page'] ?? '0';
            if (page == '0') {
              return _jsonResponse({
                'breadcrumbs': [],
                'folders': [
                  {'id': 'f-site01', 'title': 'SITE01', 'path': []},
                ],
                'favorites': [],
                'templates': [],
                'dashboards': [
                  {
                    'id': 'dash-1',
                    'type': 'authored',
                    'title': 'Core overview',
                    'favorite': false,
                    'template': false,
                    'native': false,
                    'path': [],
                  },
                  {
                    'id': 'terminal-map',
                    'type': 'package',
                    'title': 'Terminal map',
                    'favorite': false,
                    'template': false,
                    'native': true,
                    'path': [],
                  },
                ],
                'next_page': 1,
              });
            }
            return _jsonResponse({
              'breadcrumbs': [],
              'folders': [],
              'favorites': [],
              'templates': [],
              'dashboards': [
                {
                  'id': 'dash-2',
                  'type': 'authored',
                  'title': 'Edge health',
                  'favorite': false,
                  'template': false,
                  'native': false,
                  'path': [],
                },
              ],
              'next_page': null,
            });
          }
          if (req.uri.path.endsWith('/favorite')) {
            return _jsonResponse({'ok': true});
          }
          return _jsonResponse({}, statusCode: 404);
        });

        await tester.pumpWidget(
          _wrap(
            DashboardsScreen(
              api: ServiceRadarApi(httpClient: fake),
              baseUri: testBaseUri,
              auth: const StaticApiAuth(testToken),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(AppBar), findsNothing);
        expect(find.byTooltip('Back'), findsOneWidget);
        expect(find.text('Find a dashboard'), findsOneWidget);
        expect(find.text('SITE01'), findsOneWidget);
        expect(find.text('Core overview'), findsOneWidget);
        expect(find.text('Terminal map'), findsOneWidget);
        expect(find.text('Package'), findsOneWidget);
        expect(find.text('Load more'), findsOneWidget);

        await tester.tap(find.text('Load more'));
        await tester.pumpAndSettle();
        expect(find.text('Edge health'), findsOneWidget);

        await tester.tap(find.byTooltip('Add favorite').first);
        await tester.pumpAndSettle();

        final starIcon = tester.widget<Icon>(
          find.descendant(
            of: find.byTooltip('Remove favorite').first,
            matching: find.byType(Icon),
          ),
        );
        expect(starIcon.icon, Icons.star_rounded);
        expect(
          starIcon.color,
          ShiftColors.forBrightness(Brightness.light).brand,
        );

        final favReq = fake.requests.lastWhere(
          (r) => r.uri.path.endsWith('/favorite'),
        );
        expect(favReq.method, 'POST');
        expect(favReq.uri.path, '/api/mobile/v1/dashboards/favorite');
        expect(jsonDecode(utf8.decode(favReq.body!)), {
          'type': 'authored',
          'id': 'dash-1',
          'favorite': true,
        });
      },
    );

    testWidgets(
      'isolates panel error while sibling succeeds and dedupes variables',
      (tester) async {
        final fake = _FakeHttpClient((req) async {
          if (req.uri.path == '/api/mobile/v1/dashboards/authored/d-iso') {
            return _jsonResponse({
              'id': 'd-iso',
              'title': 'Isolation check',
              'favorite': false,
              'template': false,
              'variables': [
                {
                  'name': 'site',
                  'label': 'Site',
                  'type': 'string',
                  'default': 'SITE01',
                  'options': ['SITE01', 'SITE02'],
                },
                {
                  'name': 'site',
                  'label': 'Duplicate Site',
                  'type': 'string',
                  'default': 'SITE99',
                  'options': ['SITE99'],
                },
              ],
              'panels': [
                {
                  'id': 'p-ok',
                  'title': 'Online devices',
                  'type': 'stat',
                  'layout': {'x': 0, 'y': 0, 'w': 6, 'h': 4},
                  'refresh_seconds': 0,
                },
                {
                  'id': 'p-fail',
                  'title': 'Flow warehouse',
                  'type': 'line',
                  'layout': {'x': 6, 'y': 0, 'w': 6, 'h': 4},
                  'refresh_seconds': 0,
                },
              ],
            });
          }
          if (req.uri.path.endsWith('/panels/p-ok/data')) {
            return _jsonResponse({
              'panel_id': 'p-ok',
              'type': 'stat',
              'data': {
                'kind': 'value',
                'value': 128,
                'text': '128',
                'label': 'Reachable',
              },
              'error': null,
            });
          }
          if (req.uri.path.endsWith('/panels/p-fail/data')) {
            return _jsonResponse({
              'panel_id': 'p-fail',
              'type': 'line',
              'data': null,
              'error': {
                'code': 'starrocks_required',
                'message': 'Warehouse unavailable',
              },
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
              dashboardId: 'd-iso',
              dashboardType: 'authored',
              onPinHome: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(AppBar), findsNothing);
        expect(find.byType(Card), findsNothing);
        expect(find.byTooltip('Back'), findsOneWidget);
        expect(find.text('128'), findsOneWidget);
        expect(
          find.text('Traffic between hosts is not recorded here'),
          findsOneWidget,
        );
        // Duplicate variable name keeps the first occurrence only.
        expect(find.text('Site: SITE01'), findsOneWidget);
        expect(find.textContaining('Duplicate Site'), findsNothing);
      },
    );

    testWidgets('pinned dashboard panels render inline from the server', (
      tester,
    ) async {
      final fake = _FakeHttpClient((req) async {
        if (req.uri.path == '/api/mobile/v1/dashboards/authored/d-home') {
          return _jsonResponse({
            'id': 'd-home',
            'title': 'Edge health',
            'favorite': false,
            'template': false,
            'variables': [],
            'panels': [
              {
                'id': 'p-ok',
                'title': 'Online devices',
                'type': 'stat',
                'layout': {'x': 0, 'y': 0, 'w': 6, 'h': 4},
                'refresh_seconds': 0,
              },
            ],
          });
        }
        if (req.uri.path.endsWith('/panels/p-ok/data')) {
          return _jsonResponse({
            'panel_id': 'p-ok',
            'type': 'stat',
            'data': {
              'kind': 'value',
              'value': 64,
              'text': '64',
              'label': 'Reachable',
            },
            'error': null,
          });
        }
        return _jsonResponse({}, statusCode: 404);
      });

      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: ListView(
              children: <Widget>[
                DashboardPanelsInline(
                  api: ServiceRadarApi(httpClient: fake),
                  baseUri: testBaseUri,
                  auth: const StaticApiAuth(testToken),
                  dashboardId: 'd-home',
                  dashboardType: 'authored',
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('64'), findsOneWidget);
      final panelReq = fake.requests.lastWhere(
        (r) => r.uri.path.endsWith('/panels/p-ok/data'),
      );
      expect(panelReq.headers['authorization'], 'Bearer $testToken');
      final panelBody =
          jsonDecode(utf8.decode(panelReq.body!)) as Map<String, Object?>;
      expect(panelBody['time'], 'last_24h');
    });

    testWidgets('one failing map layer request keeps the other layers', (
      tester,
    ) async {
      final arrowBytes = File(
        '${contractsDir.path}/layer_sites.arrow',
      ).readAsBytesSync();
      final fake = _FakeHttpClient((req) async {
        final path = req.uri.path;
        if (path == '/api/mobile/v1/dashboards/authored/d-map') {
          return _jsonResponse({
            'id': 'd-map',
            'title': 'Site map',
            'favorite': false,
            'template': false,
            'variables': [],
            'panels': [
              {
                'id': 'p-map',
                'title': 'Sites',
                'type': 'map',
                'layout': {'x': 0, 'y': 0, 'w': 12, 'h': 6},
                'refresh_seconds': 0,
              },
            ],
          });
        }
        if (path.endsWith('/panels/p-map/data')) {
          return _jsonResponse({
            'panel_id': 'p-map',
            'type': 'map',
            'data': {
              'kind': 'map',
              'layers': [
                {
                  'id': 'sites',
                  'type': 'scatterplot',
                  'position': ['longitude', 'latitude'],
                },
                {
                  'id': 'links',
                  'type': 'scatterplot',
                  'position': ['longitude', 'latitude'],
                },
              ],
            },
            'error': null,
          });
        }
        if (path.endsWith('/layers/sites/data')) {
          return MobileHttpResponse(
            statusCode: 200,
            headers: const {
              'content-type': 'application/vnd.apache.arrow.file',
            },
            bodyBytes: arrowBytes,
          );
        }
        return _jsonResponse({}, statusCode: 500);
      });

      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: ListView(
              children: <Widget>[
                DashboardPanelsInline(
                  api: ServiceRadarApi(httpClient: fake),
                  baseUri: testBaseUri,
                  auth: const StaticApiAuth(testToken),
                  dashboardId: 'd-map',
                  dashboardType: 'authored',
                  headlessMap: true,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        fake.requests.any((r) => r.uri.path.endsWith('/layers/links/data')),
        isTrue,
      );
      expect(find.text('Could not load this panel right now.'), findsNothing);
      expect(
        find.textContaining(RegExp(r'layers · [1-9]\d* features$')),
        findsOneWidget,
      );
      expect(
        find.text('1 map layer could not be loaded and is not shown.'),
        findsOneWidget,
      );
    });

    testWidgets('a map whose layers all fail offers a retry', (tester) async {
      final fake = _FakeHttpClient((req) async {
        final path = req.uri.path;
        if (path == '/api/mobile/v1/dashboards/authored/d-map') {
          return _jsonResponse({
            'id': 'd-map',
            'title': 'Site map',
            'favorite': false,
            'template': false,
            'variables': [],
            'panels': [
              {
                'id': 'p-map',
                'title': 'Sites',
                'type': 'map',
                'layout': {'x': 0, 'y': 0, 'w': 12, 'h': 6},
                'refresh_seconds': 0,
              },
            ],
          });
        }
        if (path.endsWith('/panels/p-map/data')) {
          return _jsonResponse({
            'panel_id': 'p-map',
            'type': 'map',
            'data': {
              'kind': 'map',
              'layers': [
                {
                  'id': 'sites',
                  'type': 'scatterplot',
                  'position': ['longitude', 'latitude'],
                },
              ],
            },
            'error': null,
          });
        }
        return _jsonResponse({}, statusCode: 500);
      });

      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: ListView(
              children: <Widget>[
                DashboardPanelsInline(
                  api: ServiceRadarApi(httpClient: fake),
                  baseUri: testBaseUri,
                  auth: const StaticApiAuth(testToken),
                  dashboardId: 'd-map',
                  dashboardType: 'authored',
                  headlessMap: true,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Could not load this map right now.'), findsOneWidget);
      expect(find.textContaining('features'), findsNothing);
    });

    testWidgets('pinned dashboard panels reload when the dashboard changes', (
      tester,
    ) async {
      final fake = _FakeHttpClient((req) async {
        final match = RegExp(
          r'^/api/mobile/v1/dashboards/authored/(d-first|d-second)$',
        ).firstMatch(req.uri.path);
        if (match != null) {
          return _jsonResponse({
            'id': match.group(1),
            'title': 'Board ${match.group(1)}',
            'favorite': false,
            'template': false,
            'variables': [],
            'panels': [
              {
                'id': 'p-${match.group(1)}',
                'title': 'Count',
                'type': 'stat',
                'layout': {'x': 0, 'y': 0, 'w': 6, 'h': 4},
                'refresh_seconds': 0,
              },
            ],
          });
        }
        final text = req.uri.path.endsWith('/panels/p-d-first/data')
            ? '11'
            : req.uri.path.endsWith('/panels/p-d-second/data')
            ? '22'
            : null;
        if (text == null) return _jsonResponse({}, statusCode: 404);
        return _jsonResponse({
          'panel_id': 'p',
          'type': 'stat',
          'data': {'kind': 'value', 'text': text, 'label': 'Count'},
          'error': null,
        });
      });
      final api = ServiceRadarApi(httpClient: fake);
      var dashboardId = 'd-first';

      await tester.pumpWidget(
        _wrap(
          StatefulBuilder(
            builder: (context, setState) => Scaffold(
              body: ListView(
                children: <Widget>[
                  TextButton(
                    onPressed: () => setState(() => dashboardId = 'd-second'),
                    child: const Text('Switch'),
                  ),
                  DashboardPanelsInline(
                    api: api,
                    baseUri: testBaseUri,
                    auth: const StaticApiAuth(testToken),
                    dashboardId: dashboardId,
                    dashboardType: 'authored',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('11'), findsOneWidget);

      await tester.tap(find.text('Switch'));
      await tester.pumpAndSettle();

      expect(find.text('22'), findsOneWidget);
      expect(find.text('11'), findsNothing);
    });

    testWidgets('pinned dashboard shows a retryable error when it fails', (
      tester,
    ) async {
      final fake = _FakeHttpClient(
        (req) async => _jsonResponse({}, statusCode: 403),
      );

      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: ListView(
              children: <Widget>[
                DashboardPanelsInline(
                  api: ServiceRadarApi(httpClient: fake),
                  baseUri: testBaseUri,
                  auth: const StaticApiAuth(testToken),
                  dashboardId: 'd-gone',
                  dashboardType: 'authored',
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.text('You do not have permission to view this dashboard.'),
        findsOneWidget,
      );
      expect(find.text('Try again'), findsOneWidget);
    });

    testWidgets('pin button on the Home dashboard unpins back to Overview', (
      tester,
    ) async {
      final fake = _FakeHttpClient((req) async {
        if (req.uri.path == '/api/mobile/v1/dashboards/authored/d-home') {
          return _jsonResponse({
            'id': 'd-home',
            'title': 'Edge health',
            'favorite': false,
            'template': false,
            'variables': [],
            'panels': [],
          });
        }
        return _jsonResponse({}, statusCode: 404);
      });
      var pinned = 0;
      var unpinned = 0;

      await tester.pumpWidget(
        _wrap(
          DashboardDetailScreen(
            api: ServiceRadarApi(httpClient: fake),
            baseUri: testBaseUri,
            auth: const StaticApiAuth(testToken),
            dashboardId: 'd-home',
            dashboardType: 'authored',
            isPinnedHome: true,
            onPinHome: (_) => pinned++,
            onUnpinHome: () => unpinned++,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Pinned as Home'));
      await tester.pump();

      expect(unpinned, 1);
      expect(pinned, 0);
      expect(find.byTooltip('Pin as Home'), findsOneWidget);
    });
  });

  group('MapLayerPlan & MapTileRetryPolicy', () {
    test('caps map layers at 6 and emits user-visible notice', () {
      final panel = MapPanelData(
        layers: [
          for (var i = 0; i < 8; i++)
            MapLayerSpec(
              id: 'layer-$i',
              type: 'scatterplot',
              position: ['longitude', 'latitude'],
            ),
        ],
      );

      final plan = MapLayerPlan.build(
        data: panel,
        payloads: const {},
        brightness: Brightness.light,
      );

      expect(plan.exceedsLayerLimit, isTrue);
      expect(plan.layers.length, 6);
      expect(plan.notes, contains(mapLayerCapNotice));
    });

    test('converts layer_sites.arrow to GeoJSON features cleanly', () {
      final arrowFile = File('${contractsDir.path}/layer_sites.arrow');
      final bytes = arrowFile.readAsBytesSync();
      final panel = MapPanelData(
        layers: [
          const MapLayerSpec(
            id: 'sites',
            type: 'scatterplot',
            position: ['longitude', 'latitude'],
          ),
        ],
      );

      final plan = MapLayerPlan.build(
        data: panel,
        payloads: {
          'sites': RawMapLayerPayload(
            layerId: 'sites',
            bytes: bytes,
            truncated: true,
            unplacedHeader: 2,
          ),
        },
        brightness: Brightness.dark,
      );

      expect(plan.layers.single.features, isNotEmpty);
      final first = plan.layers.single.features.first;
      expect(first['type'], 'Feature');
      expect((first['geometry'] as Map<String, Object?>)['type'], 'Point');
      expect(plan.anyTruncated, isTrue);
      expect(plan.totalUnplaced, greaterThanOrEqualTo(2));
      expect(plan.notes.any((n) => n.contains('truncated')), isTrue);
      expect(plan.notes.any((n) => n.contains('no valid coordinates')), isTrue);
    });

    test('one unreadable layer payload does not break the whole map', () {
      final bytes = File('${contractsDir.path}/layer_sites.arrow')
          .readAsBytesSync();
      final panel = MapPanelData(
        layers: [
          const MapLayerSpec(
            id: 'sites',
            type: 'scatterplot',
            position: ['longitude', 'latitude'],
          ),
          const MapLayerSpec(
            id: 'broken',
            type: 'scatterplot',
            position: ['longitude', 'latitude'],
          ),
        ],
      );

      final plan = MapLayerPlan.build(
        data: panel,
        payloads: {
          'sites': RawMapLayerPayload(layerId: 'sites', bytes: bytes),
          'broken': RawMapLayerPayload(
            layerId: 'broken',
            bytes: bytes.sublist(0, bytes.length ~/ 2),
          ),
        },
        brightness: Brightness.light,
      );

      final byId = {for (final l in plan.layers) l.spec.id: l};
      expect(byId['sites']!.features, isNotEmpty);
      expect(byId['broken']!.features, isEmpty);
      expect(
        plan.notes,
        contains('1 map layer could not be read and is not shown.'),
      );
    });

    test('a layer that failed to load is called out on the map', () {
      final bytes = File('${contractsDir.path}/layer_sites.arrow')
          .readAsBytesSync();
      const panel = MapPanelData(
        layers: [
          MapLayerSpec(
            id: 'sites',
            type: 'scatterplot',
            position: ['longitude', 'latitude'],
          ),
          MapLayerSpec(
            id: 'links',
            type: 'line',
            position: ['longitude', 'latitude'],
          ),
        ],
      );

      final plan = MapLayerPlan.build(
        data: panel,
        payloads: {
          'sites': RawMapLayerPayload(layerId: 'sites', bytes: bytes),
        },
        brightness: Brightness.light,
      );

      expect(
        plan.notes,
        contains('1 map layer could not be loaded and is not shown.'),
      );
    });

    test('map style signature ignores data but tracks layer styling', () {
      const base = MapPanelData(
        layers: [MapLayerSpec(id: 'sites', type: 'scatterplot', color: 'ok')],
      );
      const sameStyle = MapPanelData(
        layers: [MapLayerSpec(id: 'sites', type: 'scatterplot', color: 'ok')],
      );
      const restyled = MapPanelData(
        layers: [MapLayerSpec(id: 'sites', type: 'scatterplot', color: 'bad')],
      );
      const removed = MapPanelData(layers: []);

      expect(mapLayerStyleSignature(sameStyle), mapLayerStyleSignature(base));
      expect(
        mapLayerStyleSignature(restyled),
        isNot(mapLayerStyleSignature(base)),
      );
      expect(
        mapLayerStyleSignature(removed),
        isNot(mapLayerStyleSignature(base)),
      );
    });

    test('offline style fallback never uses keyless CARTO URLs', () {
      final defaultSelection = MapLayerPlan.resolveBasemap(
        adminBasemap: null,
        brightness: Brightness.light,
      );
      expect(defaultSelection, isA<OfflineMapBasemap>());
      final json = (defaultSelection as OfflineMapBasemap).styleJson;
      expect(json.toLowerCase(), isNot(contains('carto')));
      final decoded = jsonDecode(json) as Map<String, Object?>;
      expect(decoded['version'], 8);
      expect(decoded['sources'], isA<Map<String, Object?>>());

      final rejectedCarto = MapLayerPlan.resolveBasemap(
        adminBasemap: const {
          'light_url': 'https://basemaps.cartocdn.com/gl/positron/style.json',
        },
        brightness: Brightness.light,
      );
      expect(rejectedCarto, isA<OfflineMapBasemap>());

      final acceptedCustom = MapLayerPlan.resolveBasemap(
        adminBasemap: const {
          'light_url': 'https://tiles.example.com/shift-light.json',
        },
        brightness: Brightness.light,
      );
      expect(acceptedCustom, isA<RemoteMapBasemap>());
      expect(
        (acceptedCustom as RemoteMapBasemap).url,
        'https://tiles.example.com/shift-light.json',
      );
    });

    test('plain http basemap URLs fall back to the offline style', () {
      final selection = MapLayerPlan.resolveBasemap(
        adminBasemap: const {
          'light_url': 'http://tiles.example.com/shift-light.json',
        },
        brightness: Brightness.light,
      );
      expect(selection, isA<OfflineMapBasemap>());
    });

    test('panel numbers beyond the int range are not clamped', () {
      expect(formatPanelNumber(42.0), '42');
      expect(formatPanelNumber(3.14159), '3.14');
      expect(formatPanelNumber(1e18), '1000000000000000000');
      expect(formatPanelNumber(1e25), '1e+25');
      expect(formatPanelNumber(-1e25), '-1e+25');
    });

    test('chart range stays finite when values span the double range', () {
      final range = paddedChartRange(-1.5e308, 1.5e308);
      expect(range.minY.isFinite, isTrue);
      expect(range.maxY.isFinite, isTrue);
      expect((range.maxY - range.minY).isFinite, isTrue);
      expect(range.minY, lessThan(range.maxY));

      final flat = paddedChartRange(5, 5);
      expect(flat.minY, lessThan(5));
      expect(flat.maxY, greaterThan(5));

      final normal = paddedChartRange(0, 100);
      expect(normal.minY, -10);
      expect(normal.maxY, 110);
    });

    test(
      'tile retry policy applies bounded exponential backoff and falls back',
      () {
        final policy = MapTileRetryPolicy(
          maxRetries: 4,
          baseDelay: const Duration(milliseconds: 500),
          maxDelay: const Duration(seconds: 3),
        );

        expect(policy.nextRetryDelay(), const Duration(milliseconds: 500));
        expect(policy.nextRetryDelay(), const Duration(milliseconds: 1000));
        expect(policy.nextRetryDelay(), const Duration(milliseconds: 2000));
        expect(policy.nextRetryDelay(), const Duration(milliseconds: 3000));
        expect(policy.nextRetryDelay(), isNull);
        expect(policy.fellBackToOffline, isTrue);
        expect(policy.nextRetryDelay(), isNull);
      },
    );
  });

  group('FieldSurveyChannel & FieldSurveyScreen', () {
    const channel = MethodChannel(FieldSurveyChannel.channelName);
    final recordedCalls = <MethodCall>[];

    tearDown(() {
      recordedCalls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('reports LiDAR supported on iOS and forwards bearer token', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            recordedCalls.add(call);
            return switch (call.method) {
              'checkCapability' => {'supported': true, 'hasLidar': true},
              'startSurvey' => {
                'ok': true,
                'surveyId': 'srv-001',
                'message': 'Started',
              },
              'listLocalSurveys' => [
                {
                  'id': 'srv-001',
                  'title': 'Floor 2',
                  'sampleCount': 24,
                  'uploaded': false,
                },
              ],
              'uploadSurvey' => {'ok': true, 'surveyId': 'srv-001'},
              _ => null,
            };
          });

      final client = FieldSurveyChannel(
        channel: channel,
        platformOverride: TargetPlatform.iOS,
      );
      final cap = await client.checkCapability();
      expect(cap.supported, isTrue);
      expect(cap.hasLidar, isTrue);

      final start = await client.startSurvey(
        serverUrl: testBaseUri,
        bearerToken: testToken,
      );
      expect(start.ok, isTrue);
      final startArgs =
          recordedCalls.firstWhere((c) => c.method == 'startSurvey').arguments
              as Map<Object?, Object?>;
      expect(startArgs['serverUrl'], 'https://demo.example.com');
      expect(startArgs['bearerToken'], testToken);
      expect(startArgs.containsKey('password'), isFalse);

      final surveys = await client.listLocalSurveys();
      expect(surveys.single.title, 'Floor 2');

      final upload = await client.uploadSurvey(
        surveyId: 'srv-001',
        serverUrl: testBaseUri,
        bearerToken: testToken,
      );
      expect(upload.ok, isTrue);
    });

    test('surfaces a native not_implemented capture as a failure', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            throw PlatformException(
              code: 'not_implemented',
              message: 'LiDAR room capture is not available in this build yet.',
            );
          });
      final client = FieldSurveyChannel(
        channel: channel,
        platformOverride: TargetPlatform.iOS,
      );

      final start = await client.startSurvey(
        serverUrl: testBaseUri,
        bearerToken: testToken,
      );
      expect(start.ok, isFalse);
      expect(
        start.message,
        'LiDAR room capture is not available in this build yet.',
      );

      final upload = await client.uploadSurvey(
        surveyId: 'srv-001',
        serverUrl: testBaseUri,
        bearerToken: testToken,
      );
      expect(upload.ok, isFalse);
    });

    testWidgets('FieldSurveyScreen keeps the start message after refreshing', (
      tester,
    ) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            return switch (call.method) {
              'checkCapability' => {'supported': true, 'hasLidar': true},
              'startSurvey' => {'ok': true, 'message': 'Capture started'},
              'listLocalSurveys' => <Object?>[],
              _ => null,
            };
          });
      final client = FieldSurveyChannel(
        channel: channel,
        platformOverride: TargetPlatform.iOS,
      );
      await tester.pumpWidget(
        _wrap(
          FieldSurveyScreen(
            channel: client,
            serverUrl: testBaseUri,
            auth: const StaticApiAuth(testToken),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Start survey'));
      await tester.pumpAndSettle();

      expect(find.text('Capture started'), findsOneWidget);
      expect(find.text('Start survey'), findsOneWidget);
    });

    test('gracefully reports unavailable on Android', () async {
      final client = FieldSurveyChannel(
        channel: channel,
        platformOverride: TargetPlatform.android,
      );
      final cap = await client.checkCapability();
      expect(cap.supported, isFalse);
      expect(cap.hasLidar, isFalse);
      expect(cap.reason, FieldSurveyCapability.lidarRequiredMessage);
    });

    testWidgets('FieldSurveyScreen renders unavailable message on Android', (
      tester,
    ) async {
      final client = FieldSurveyChannel(
        channel: channel,
        platformOverride: TargetPlatform.android,
      );
      await tester.pumpWidget(
        _wrap(
          FieldSurveyScreen(
            channel: client,
            serverUrl: testBaseUri,
            auth: const StaticApiAuth(testToken),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Unavailable on this device'), findsOneWidget);
      expect(
        find.text('FieldSurvey requires an iPhone or iPad with LiDAR'),
        findsOneWidget,
      );
    });
  });
}
