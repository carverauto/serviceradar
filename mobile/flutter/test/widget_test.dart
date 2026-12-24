import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/main.dart';

class _FakeHttpClient implements MobileHttpClient {
  _FakeHttpClient();

  int requestCount = 0;

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    requestCount++;
    if (request.uri.path == '/api/mobile/v1/bootstrap') {
      return _json({
        'api_level': 1,
        'features': {
          'devices': {'available': true},
          'alerts': {'available': true},
          'cameras': {'available': true},
          'observability': {'available': true},
          'flows': {'available': true},
        },
      });
    }
    if (request.uri.path == '/api/mobile/v1/srql') {
      return _json({'results': <Object?>[]});
    }
    return _json({'results': <Object?>[]});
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
      expect(
        find.byKey(const ValueKey<String>('app_lock_screen')),
        findsOneWidget,
      );
      expect(find.text('ServiceRadar is locked'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('settings_lock_timeout_row')),
        findsNothing,
      );

      // Unlock restores access.
      await tester.tap(
        find.byKey(const ValueKey<String>('app_lock_unlock_button')),
      );
      await tester.pumpAndSettle();
      expect(find.text('ServiceRadar is locked'), findsNothing);
      expect(find.text('Settings'), findsOneWidget);
    },
  );
}
