import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/app/router.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/features/auth/connect_screen.dart';
import 'package:serviceradar_mobile/main.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';

class _FakeHttpClient implements MobileHttpClient {
  _FakeHttpClient();

  final List<MobileHttpRequest> requests = [];

  int get requestCount => requests.length;

  int countFor(String path) =>
      requests.where((request) => request.uri.path == path).length;

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    requests.add(request);
    if (request.uri.path == '/api/mobile/v1/bootstrap') {
      return _json({
        'api_level': 1,
        'user': {
          'id': 'user-synthetic-001',
          'display_name': 'Example Operator',
          'email': 'operator@example.com',
          'role': 'admin',
        },
        'permissions': ['devices.view', 'alerts.view'],
        'features': [
          for (final id in const [
            'dashboards',
            'devices',
            'cameras',
            'observability',
            'flows',
          ])
            {'id': id, 'available': true},
        ],
      });
    }
    if (request.uri.path == '/api/query') {
      return _json({
        'results': <Object?>[],
        'pagination': <String, Object?>{},
      });
    }
    return MobileHttpResponse(
      statusCode: 404,
      headers: const {'content-type': 'application/json'},
      bodyBytes: Uint8List.fromList(utf8.encode('{"error":"not_found"}')),
    );
  }

  MobileHttpResponse _json(Object body) => MobileHttpResponse(
    statusCode: 200,
    headers: const {'content-type': 'application/json'},
    bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
  );

  @override
  void close() {}
}

class _FakeDeviceAuth implements DeviceAuthProvider {
  const _FakeDeviceAuth();

  @override
  Future<bool> authenticate({required String reason}) async => true;
}

Future<InMemoryKeyValueStore> _seededStore() async {
  final store = InMemoryKeyValueStore();
  final installationStore = InstallationStore(store);
  final record = await installationStore.upsertInstallation(
    id: 'inst-synthetic-001',
    serverAddress: 'https://demo.example.com',
    displayName: 'demo.example.com',
  );
  await installationStore.setActiveInstallationId(record.id);
  await installationStore.saveTokens(
    record.id,
    const StoredTokens(accessToken: 'synthetic-access-token-001'),
  );
  return store;
}

void main() {
  testWidgets('ServiceRadarApp launches on ConnectScreen when signed out', (
    tester,
  ) async {
    final store = InMemoryKeyValueStore();
    final client = _FakeHttpClient();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          secureKeyValueStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(client),
          deviceAuthProvider.overrideWithValue(_FakeDeviceAuth()),
        ],
        child: const ServiceRadarRouterView(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('ServiceRadar'), findsOneWidget);
    expect(find.text('Know what broke, and what broke first.'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('connect_server_field')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('app_shell_bottom_nav')),
      findsNothing,
    );
    expect(client.requestCount, 0);
  });

  testWidgets(
    'signed-in app renders AppShell tabs, Explore, Settings, and honors AppLockGate',
    (tester) async {
      final store = await _seededStore();
      final client = _FakeHttpClient();
      final container = ProviderContainer(
        overrides: [
          secureKeyValueStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(client),
          deviceAuthProvider.overrideWithValue(_FakeDeviceAuth()),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const ServiceRadarRouterView(),
        ),
      );
      await tester.pumpAndSettle();

      expect(client.countFor('/api/mobile/v1/bootstrap'), greaterThan(0));
      expect(client.countFor('/api/query'), greaterThan(0));
      for (final request in client.requests) {
        expect(
          request.uri.path,
          isIn(['/api/mobile/v1/bootstrap', '/api/query']),
        );
        expect(request.uri.host, 'demo.example.com');
        expect(
          request.headers['authorization'],
          'Bearer synthetic-access-token-001',
        );
      }

      // Shell tabs are rendered after session resolution.
      final nav = find.byKey(const ValueKey<String>('app_shell_bottom_nav'));
      expect(nav, findsOneWidget);
      for (final label in const [
        'Home',
        'Alerts',
        'Devices',
        'Cameras',
        'Explore',
      ]) {
        expect(
          find.descendant(of: nav, matching: find.text(label)),
          findsOneWidget,
        );
      }

      // Navigate to Explore tab and verify Traffic & Dashboards entries.
      await tester.tap(
        find.descendant(of: nav, matching: find.text('Explore')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('explore_traffic_card')),
        findsOneWidget,
      );
      expect(find.text('Dashboards'), findsWidgets);

      // Switch back to Home and open Settings.
      await tester.tap(find.descendant(of: nav, matching: find.text('Home')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('Settings'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('settings_lock_timeout_row')),
        findsOneWidget,
      );

      // AppLockGate replaces the entire UI when locked.
      container.read(appLockStateProvider.notifier).lock();
      await tester.pumpAndSettle();
      final requestsWhileLocked = client.requestCount;
      expect(
        find.byKey(const ValueKey<String>('app_lock_screen')),
        findsOneWidget,
      );
      expect(find.text('ServiceRadar is locked'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('settings_lock_timeout_row')),
        findsNothing,
      );
      await tester.pump(const Duration(minutes: 5));
      expect(client.requestCount, requestsWhileLocked);

      // Unlock restores access.
      await tester.tap(
        find.byKey(const ValueKey<String>('app_lock_unlock_button')),
      );
      await tester.pumpAndSettle();
      expect(find.text('ServiceRadar is locked'), findsNothing);
      expect(find.text('Settings'), findsOneWidget);
    },
  );

  ProviderContainer signedInContainer(
    InMemoryKeyValueStore store,
    _FakeHttpClient client, {
    Clock? clock,
  }) {
    final container = ProviderContainer(
      overrides: [
        secureKeyValueStoreProvider.overrideWithValue(store),
        mobileHttpClientProvider.overrideWithValue(client),
        deviceAuthProvider.overrideWithValue(const _FakeDeviceAuth()),
        if (clock != null) clockProvider.overrideWithValue(clock),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<void> pumpApp(WidgetTester tester, ProviderContainer container) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const ServiceRadarRouterView(),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('signed-in user can open connect to add another server', (
    tester,
  ) async {
    final container = signedInContainer(
      await _seededStore(),
      _FakeHttpClient(),
    );
    await pumpApp(tester, container);
    final router = container.read(appRouterProvider);
    final nav = find.byKey(const ValueKey<String>('app_shell_bottom_nav'));
    final connectField = find.byKey(
      const ValueKey<String>('connect_server_field'),
    );

    router.go(AppRoutes.connect);
    await tester.pumpAndSettle();
    expect(nav, findsOneWidget);
    expect(connectField, findsNothing);

    router.go('${AppRoutes.connect}?add=1');
    await tester.pumpAndSettle();
    expect(connectField, findsOneWidget);
    expect(nav, findsNothing);
  });

  testWidgets('forced session expiry tells the user why on sign-in', (
    tester,
  ) async {
    final container = signedInContainer(
      InMemoryKeyValueStore(),
      _FakeHttpClient(),
    );
    container.read(sessionEndedNoticeProvider).mark();
    await pumpApp(tester, container);

    expect(
      find.byKey(const ValueKey<String>('connect_server_field')),
      findsOneWidget,
    );
    expect(
      find.text('Your session ended. Sign in again to continue.'),
      findsOneWidget,
    );
    expect(container.read(sessionEndedNoticeProvider).take(), isFalse);
  });

  testWidgets('connect shows only notices it recognizes', (tester) async {
    Future<void> pumpConnect(String notice) async {
      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [
            secureKeyValueStoreProvider.overrideWithValue(
              InMemoryKeyValueStore(),
            ),
            mobileHttpClientProvider.overrideWithValue(_FakeHttpClient()),
            deviceAuthProvider.overrideWithValue(const _FakeDeviceAuth()),
          ],
          child: MaterialApp(
            theme: buildShiftTheme(Brightness.light, TargetPlatform.iOS),
            home: ConnectScreen(initialNotice: notice),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pumpConnect('Call 555-0100 now');
    expect(find.textContaining('555-0100'), findsNothing);

    await pumpConnect('session_ended');
    expect(
      find.text('Your session ended. Sign in again to continue.'),
      findsOneWidget,
    );
  });

  testWidgets('returning after the lock timeout locks the app', (
    tester,
  ) async {
    final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
    final container = signedInContainer(
      await _seededStore(),
      _FakeHttpClient(),
      clock: clock,
    );
    await pumpApp(tester, container);
    await container.read(appLockStateProvider.notifier).setTimeoutSeconds(60);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('app_lock_screen')), findsNothing);

    for (final state in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    clock.advance(const Duration(minutes: 5));
    for (final state in const [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey<String>('app_lock_screen')),
      findsOneWidget,
    );
  });
}
