import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/app/router.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/main.dart';

class _StubHttpClient implements MobileHttpClient {
  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    if (request.uri.path == '/api/mobile/v1/bootstrap') {
      return _json(<String, Object?>{
        'api_level': 1,
        'user': <String, Object?>{
          'id': 'user-synthetic-001',
          'display_name': 'Example Operator',
          'email': 'operator@example.com',
          'role': 'admin',
        },
        'permissions': <String>['devices.view', 'alerts.view'],
        'features': <Map<String, Object?>>[
          for (final id in const <String>[
            'dashboards',
            'devices',
            'cameras',
            'observability',
            'flows',
          ])
            <String, Object?>{'id': id, 'available': true},
        ],
      });
    }
    if (request.uri.path == '/api/query') {
      return _json(<String, Object?>{
        'results': <Object?>[],
        'pagination': <String, Object?>{},
      });
    }
    return _json(<String, Object?>{'data': <String, Object?>{}});
  }

  MobileHttpResponse _json(Object body) => MobileHttpResponse(
    statusCode: 200,
    headers: const <String, String>{'content-type': 'application/json'},
    bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
  );

  @override
  void close() {}
}

class _StubDeviceAuth implements DeviceAuthProvider {
  const _StubDeviceAuth();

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
  testWidgets(
    'AppLockGate blocks Android predictive back gesture while locked without popping underlying routes',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
      final store = await _seededStore();
      final container = ProviderContainer(
        overrides: [
          secureKeyValueStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(_StubHttpClient()),
          deviceAuthProvider.overrideWithValue(const _StubDeviceAuth()),
          clockProvider.overrideWithValue(clock),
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
      await container.read(appLockStateProvider.notifier).setTimeoutSeconds(60);

      container.read(appRouterProvider).push(AppRoutes.settings);
      await tester.pumpAndSettle();
      expect(find.text('Security & App Lock'), findsOneWidget);

      for (final state in const <AppLifecycleState>[
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      clock.advance(const Duration(minutes: 5));
      for (final state in const <AppLifecycleState>[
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

      const codec = StandardMethodCodec();
      Future<Object?> sendPredictiveBack() async {
        ByteData? startReply;
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'flutter/backgesture',
          codec.encodeMethodCall(
            const MethodCall('startBackGesture', <String, Object?>{
              'touchOffset': <double>[10.0, 300.0],
              'progress': 0.1,
              'swipeEdge': 0,
            }),
          ),
          (reply) => startReply = reply,
        );
        ByteData? commitReply;
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'flutter/backgesture',
          codec.encodeMethodCall(const MethodCall('commitBackGesture')),
          (reply) => commitReply = reply,
        );
        await tester.pumpAndSettle();
        expect(startReply, isNotNull);
        expect(commitReply, isNotNull);
        codec.decodeEnvelope(commitReply!);
        return codec.decodeEnvelope(startReply!);
      }

      RoutePopDisposition settingsPopDisposition() => ModalRoute.of(
        tester.element(find.text('Security & App Lock', skipOffstage: false)),
      )!.popDisposition;

      // Android predictive back gesture (startBackGesture + commitBackGesture)
      // while locked must not pop Settings underneath AppLockScreen.
      expect(settingsPopDisposition(), RoutePopDisposition.doNotPop);
      expect(await sendPredictiveBack(), isA<bool>());
      expect(
        find.byKey(const ValueKey<String>('app_lock_screen')),
        findsOneWidget,
      );

      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('app_lock_screen')),
        findsNothing,
      );
      expect(find.text('Security & App Lock'), findsOneWidget);
      expect(settingsPopDisposition(), RoutePopDisposition.pop);

      // Once unlocked, the same predictive back gesture pops Settings.
      expect(await sendPredictiveBack(), isA<bool>());
      expect(find.text('Security & App Lock'), findsNothing);
    },
  );
}
