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
const _plusOrigin = 'https://ops.example.org:8443/ops+west';
const _folder = '00000000-0000-4000-8000-00000000000f';
const _dashboard = '00000000-0000-4000-8000-00000000000d';
const _path = '/dashboard/power?folder=$_folder';

class _DashboardServer implements MobileHttpClient {
  String path = _path;
  String id = _dashboard;
  String packageSlug = 'energy';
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
            'id': packageSlug,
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

  Future<
    ({
      ProviderContainer container,
      InstallationStore store,
      InstallationRecord installation,
      InstallationApiAuth auth,
    })
  >
  startSession(String origin) async {
    final store = InstallationStore(InMemoryKeyValueStore());
    final installation = await store.upsertInstallation(serverAddress: origin);
    await store.saveTokens(
      installation.id,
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
    final auth = InstallationApiAuth(
      container.read(authTokenResolverProvider),
      installation: installation,
      baseUri: Uri.parse(origin),
    );
    return (
      container: container,
      store: store,
      installation: installation,
      auth: auth,
    );
  }

  Widget dashboard(
    TargetPlatform platform, {
    required ProviderContainer container,
    required ApiAuth auth,
    String origin = _origin,
    bool package = false,
    String packageSlug = 'energy',
    bool catalog = false,
    bool inline = false,
  }) {
    final base = Uri.parse(origin);
    final Widget home;
    if (catalog) {
      home = DashboardsScreen(api: api, baseUri: base, auth: auth);
    } else if (inline) {
      home = Scaffold(
        body: ListView(
          children: [
            DashboardPanelsInline(
              api: api,
              baseUri: base,
              auth: auth,
              dashboardId: package ? packageSlug : _dashboard,
              dashboardType: package ? 'package' : 'authored',
            ),
          ],
        ),
      );
    } else {
      home = DashboardDetailScreen(
        api: api,
        baseUri: base,
        auth: auth,
        dashboardId: package ? packageSlug : _dashboard,
        dashboardType: package ? 'package' : 'authored',
        folder: package ? null : _folder,
      );
    }
    return UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: buildShiftTheme(Brightness.light, platform),
        home: home,
      ),
    );
  }

  for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets(
      '$platform copies an authorized template link without sharing panel state or opening the browser',
      (tester) async {
        final session = await startSession(_origin);
        await tester.pumpWidget(
          dashboard(platform, container: session.container, auth: session.auth),
        );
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
        final session = await startSession(_origin);
        await tester.pumpWidget(
          dashboard(
            platform,
            container: session.container,
            auth: session.auth,
            catalog: true,
          ),
        );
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
    'accepts admin and published package slugs on saved RFC 3986 prefixes',
    (tester) async {
      final session = await startSession(_plusOrigin);
      for (final slug in [
        'energy--west',
        'energy-',
        'energy_west',
        'e',
        '_ops',
      ]) {
        server
          ..packageSlug = slug
          ..id = slug
          ..path = '/dashboards/$slug';
        await tester.pumpWidget(
          dashboard(
            TargetPlatform.android,
            container: session.container,
            auth: session.auth,
            origin: _plusOrigin,
            package: true,
            packageSlug: slug,
            inline: true,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Copy link'));
        await tester.pumpAndSettle();
      }
      expect(copied, [
        '$_plusOrigin/dashboards/energy--west',
        '$_plusOrigin/dashboards/energy-',
        '$_plusOrigin/dashboards/energy_west',
        '$_plusOrigin/dashboards/e',
        '$_plusOrigin/dashboards/_ops',
      ]);
      expect(opened, isEmpty);
    },
  );

  testWidgets(
    'unsupported package panel keeps web actions, invalidated on installation change',
    (tester) async {
      server
        ..path = '/dashboards/energy'
        ..id = 'energy'
        ..kind = 'unsupported';
      final first = await startSession(_origin);
      await tester.pumpWidget(
        dashboard(
          TargetPlatform.android,
          container: first.container,
          auth: first.auth,
          package: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('not supported'), findsOneWidget);
      await tester.tap(find.text('Copy link'));
      await tester.pumpAndSettle();
      server.path = '/dashboards/other';
      final second = await startSession('https://other.example.org');
      await tester.pumpWidget(
        dashboard(
          TargetPlatform.android,
          container: second.container,
          auth: second.auth,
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
      final first = await startSession(_origin);
      await tester.pumpWidget(
        dashboard(
          TargetPlatform.android,
          container: first.container,
          auth: first.auth,
          catalog: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Copy link'), findsOneWidget);
      server.path = '/dashboards/energy?token=invalid';
      final second = await startSession('https://other.example.org');
      await tester.pumpWidget(
        dashboard(
          TargetPlatform.android,
          container: second.container,
          auth: second.auth,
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

  testWidgets(
    'switching active server, locking app, or non-session auth withdraws web actions',
    (tester) async {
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
      final auth = InstallationApiAuth(
        container.read(authTokenResolverProvider),
        installation: selected,
        baseUri: Uri.parse(_origin),
      );
      await tester.pumpWidget(
        dashboard(TargetPlatform.iOS, container: container, auth: auth),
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

      final locked = await startSession(_origin);
      await tester.pumpWidget(
        dashboard(
          TargetPlatform.iOS,
          container: locked.container,
          auth: locked.auth,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Copy link'), findsOneWidget);
      locked.container.read(appLockStateProvider.notifier).lock();
      await tester.pumpAndSettle();
      expect(find.text('Copy link'), findsNothing);
      expect(find.text('Open in browser'), findsNothing);

      final unlocked = await startSession(_origin);
      await tester.pumpWidget(
        dashboard(
          TargetPlatform.iOS,
          container: unlocked.container,
          auth: const StaticApiAuth('synthetic-private-token'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Power'), findsOneWidget);
      expect(find.text('Copy link'), findsNothing);
      expect(find.text('Open in browser'), findsNothing);
      expect(copied, isEmpty);
      expect(opened, isEmpty);
    },
  );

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
        '/dashboards/-energy',
        '/dashboards/e',
        '/oauth/token',
      ]) {
        server.path = path;
        n++;
        final origin = '$_origin/$n';
        final session = await startSession(origin);
        await tester.pumpWidget(
          dashboard(
            TargetPlatform.iOS,
            container: session.container,
            auth: session.auth,
            origin: origin,
          ),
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
