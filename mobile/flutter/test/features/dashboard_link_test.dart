import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/dashboards/dashboards.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

const _origin = 'https://ops.example.org:8443/ops';
const _folder = '00000000-0000-4000-8000-00000000000f';
const _dashboard = '00000000-0000-4000-8000-00000000000d';
const _path = '/dashboard/power?folder=$_folder';
const _auth = StaticApiAuth('synthetic-private-token');

class _DashboardServer implements MobileHttpClient {
  String path = _path;
  String id = _dashboard;
  String kind = 'value';
  final requests = <MobileHttpRequest>[];

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    requests.add(request);
    final endpoint = request.uri.path;
    final Object body;
    if (endpoint.contains('/panels/')) {
      body = {
        'panel_id': 'power',
        'type': 'stat',
        'data': {
          'kind': kind,
          'text': '73 percent',
          'value': 73,
          'label': 'Load',
        },
      };
    } else if (endpoint.endsWith('/dashboards')) {
      body = {
        'dashboards': [
          {
            'type': 'package',
            'id': 'energy',
            'title': 'Web only',
            'native': false,
            'web_path': path,
          },
        ],
      };
    } else {
      body = {
        'id': id,
        'title': 'Power',
        'template': id == _dashboard,
        'web_path': path,
        'folder': {'id': _folder},
        'panels': [
          {'id': 'power', 'title': 'Power draw', 'type': 'stat'},
        ],
        'variables': [
          {'name': 'secret', 'default': 'not-for-links'},
        ],
      };
    }
    return MobileHttpResponse(
      statusCode: 200,
      headers: const {},
      bodyBytes: utf8.encode(jsonEncode(body)),
    );
  }

  @override
  void close() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const launcher = MethodChannel('plugins.flutter.io/url_launcher');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _DashboardServer server;
  late ServiceRadarApi api;
  final copied = <String>[];
  final opened = <String>[];

  setUp(() {
    server = _DashboardServer();
    api = ServiceRadarApi(httpClient: server);
    copied.clear();
    opened.clear();
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add(call.arguments['text'] as String);
      }
      return null;
    });
    messenger.setMockMethodCallHandler(launcher, (call) async {
      expect(call.method, 'launch');
      expect(call.arguments['headers'], isEmpty);
      opened.add(call.arguments['url'] as String);
      return true;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    messenger.setMockMethodCallHandler(launcher, null);
  });

  Widget dashboard(
    TargetPlatform platform, {
    String origin = _origin,
    bool package = false,
    bool catalog = false,
    ApiAuth auth = _auth,
  }) {
    final base = Uri.parse(origin);
    return MaterialApp(
      theme: buildShiftTheme(Brightness.light, platform),
      home: catalog
          ? DashboardsScreen(api: api, baseUri: base, auth: auth)
          : DashboardDetailScreen(
              api: api,
              baseUri: base,
              auth: auth,
              dashboardId: package ? 'energy' : _dashboard,
              dashboardType: package ? 'package' : 'authored',
              folder: package ? null : _folder,
            ),
    );
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets(
      '$platform copies an authorized template link without sharing panel state or opening the browser',
      (tester) async {
        await tester.pumpWidget(dashboard(platform));
        await tester.pumpAndSettle();
        expect(find.text('73 percent'), findsOneWidget);
        expect(
          find.textContaining('browser may ask you to sign in'),
          findsOneWidget,
        );
        final before = server.requests.length;
        await tester.tap(find.text('Copy link'));
        await tester.pumpAndSettle();
        expect(copied, ['$_origin$_path']);
        expect(opened, isEmpty);
        expect(server.requests, hasLength(before));
        await tester.tap(find.text('Open in browser'));
        await tester.pumpAndSettle();
        expect(opened, copied);
      },
    );
    testWidgets(
      '$platform copies a web-only package without requesting mobile panels',
      (tester) async {
        server.path = '/dashboards/energy';
        await tester.pumpWidget(dashboard(platform, catalog: true));
        await tester.pumpAndSettle();
        expect(find.text('Web only'), findsOneWidget);
        await tester.tap(find.text('Copy link'));
        await tester.pumpAndSettle();
        expect(copied, ['$_origin/dashboards/energy']);
        expect(opened, isEmpty);
        expect(server.requests, hasLength(1));
      },
    );
  }
  testWidgets(
    'unsupported package panel keeps web actions, invalidated on installation change',
    (tester) async {
      server
        ..path = '/dashboards/energy'
        ..id = 'energy'
        ..kind = 'unsupported';
      await tester.pumpWidget(dashboard(TargetPlatform.android, package: true));
      await tester.pumpAndSettle();
      expect(find.textContaining('not supported'), findsOneWidget);
      await tester.tap(find.text('Copy link'));
      await tester.pumpAndSettle();
      server.path = '/dashboards/other';
      await tester.pumpWidget(
        dashboard(
          TargetPlatform.android,
          origin: 'https://other.example.org',
          package: true,
        ),
      );
      expect(find.text('Copy link'), findsNothing);
      await tester.pumpAndSettle();
      expect(find.text('Copy link'), findsNothing);
      expect(copied, ['$_origin/dashboards/energy']);
      expect(opened, isEmpty);
    },
  );

  testWidgets(
    'a new installation cannot reuse a web-only destination from the catalog',
    (tester) async {
      server.path = '/dashboards/energy';
      await tester.pumpWidget(dashboard(TargetPlatform.android, catalog: true));
      await tester.pumpAndSettle();
      expect(find.text('Copy link'), findsOneWidget);
      server.path = '/dashboards/energy?token=invalid';
      await tester.pumpWidget(
        dashboard(
          TargetPlatform.android,
          origin: 'https://other.example.org',
          catalog: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Copy link'), findsNothing);
      expect(server.requests.last.uri.host, 'other.example.org');
      expect(copied, isEmpty);
    },
  );

  testWidgets('switching the active server withdraws a still-mounted link', (
    tester,
  ) async {
    final store = InstallationStore(InMemoryKeyValueStore());
    final other = await store.upsertInstallation(
      serverAddress: 'https://other.example.org',
    );
    final selected = await store.upsertInstallation(serverAddress: _origin);
    await store.saveTokens(
      selected.id,
      const StoredTokens(accessToken: 'synthetic-session'),
    );
    final container = ProviderContainer(
      overrides: [
        installationStoreProvider.overrideWithValue(store),
        mobileHttpClientProvider.overrideWithValue(server),
      ],
    );
    addTearDown(container.dispose);
    await container.read(installationsProvider.future);
    final session = InstallationApiAuth(
      container.read(authTokenResolverProvider),
      installation: selected,
      baseUri: Uri.parse(_origin),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: dashboard(TargetPlatform.iOS, auth: session),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Copy link'), findsOneWidget);
    expect(
      server.requests.first.headers['authorization'],
      'Bearer synthetic-session',
    );
    await container.read(installationsProvider.notifier).select(other.id);
    await tester.pumpAndSettle();
    expect(find.text('Copy link'), findsNothing);
    expect(find.text('Open in browser'), findsNothing);
    expect(copied, isEmpty);
    expect(opened, isEmpty);
  });

  testWidgets(
    'invalid routes and unrelated folders have no browser or clipboard actions',
    (tester) async {
      var n = 0;
      for (final path in [
        'https://other.example.org/dashboard/power',
        '//other.example.org/dashboard/power',
        '/dashboard/power?access_token=x',
        '/dashboard/power#fragment',
        '/dashboard/power/../other',
        '/dashboard/%2Fother',
        '/dashboard/power?folder=$_dashboard',
        '$_path&folder=$_folder',
        '$_path&other=x',
        '/dashboard/$_folder',
        '/dashboards/power',
        '/oauth/token',
      ]) {
        server.path = path;
        n++;
        await tester.pumpWidget(
          dashboard(TargetPlatform.iOS, origin: '$_origin/$n'),
        );
        await tester.pumpAndSettle();
        expect(find.text('Power'), findsOneWidget);
        expect(find.text('Copy link'), findsNothing, reason: path);
        expect(find.text('Open in browser'), findsNothing, reason: path);
      }
      expect(copied, isEmpty);
      expect(opened, isEmpty);
    },
  );
}
