import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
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
    if (request.uri.path == '/.well-known/serviceradar/mobile') {
      return _json({
        'product': 'serviceradar',
        'api_level': 1,
        'oauth': {
          'authorization_path': '/oauth/authorize',
          'token_path': '/oauth/token',
          'revocation_path': '/oauth/revoke',
          'client_id': 'serviceradar-mobile',
          'redirect_uri': 'com.serviceradar.mobile:/oauth/callback',
          'scope': 'mobile',
        },
        'sign_in': {'available': true},
      });
    }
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
      return _json({'results': <Object?>[], 'pagination': <String, Object?>{}});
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

class _RecordingOAuthLauncher implements OAuthBrowserLauncher {
  final List<Uri> launchedUris = <Uri>[];

  @override
  Future<BrowserAuthResult> authorize(Uri authorizationUri) async {
    launchedUris.add(authorizationUri);
    return const BrowserAuthClosed();
  }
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

  testWidgets('returning after the lock timeout locks the app', (tester) async {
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

  testWidgets(
    'bootstrap remembers last login email and reconnect pre-fills host and login_hint',
    (tester) async {
      final store = await _seededStore();
      final client = _FakeHttpClient();
      final launcher = _RecordingOAuthLauncher();
      final container = ProviderContainer(
        overrides: [
          secureKeyValueStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(client),
          deviceAuthProvider.overrideWithValue(const _FakeDeviceAuth()),
          oauthBrowserLauncherProvider.overrideWithValue(launcher),
        ],
      );
      addTearDown(container.dispose);

      await pumpApp(tester, container);
      // Bootstrap records the user's email on the saved installation.
      final active = container.read(activeInstallationProvider);
      expect(active?.lastUserEmail, 'operator@example.com');
      expect(active?.lastUserId, 'user-synthetic-001');

      // Simulate session expiry (tokens cleared, installation retained).
      await container
          .read(installationStoreProvider)
          .clearTokensOnly(active!.id);
      container.read(sessionEndedNoticeProvider).mark();
      container.invalidate(activeApiSessionProvider);
      await tester.pumpAndSettle();

      // ConnectScreen pre-fills the remembered host and displays the account.
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey<String>('connect_server_field')),
      );
      expect(field.controller?.text, 'demo.example.com');
      expect(
        find.byKey(const ValueKey<String>('connect_remembered_account')),
        findsOneWidget,
      );
      expect(find.text('operator@example.com'), findsOneWidget);
      expect(find.text('Sign in'), findsOneWidget);

      // Tapping Sign in forwards login_hint to /oauth/authorize.
      final submitButton = find.byKey(
        const ValueKey<String>('connect_submit_button'),
      );
      await tester.ensureVisible(submitButton);
      await tester.tap(submitButton);
      await tester.pumpAndSettle();
      expect(launcher.launchedUris, hasLength(1));
      expect(
        launcher.launchedUris.single.queryParameters['login_hint'],
        'operator@example.com',
      );

      // Tapping Switch account omits login_hint on the next attempt.
      final switchButton = find.byKey(
        const ValueKey<String>('connect_switch_account_button'),
      );
      await tester.ensureVisible(switchButton);
      await tester.tap(switchButton);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('connect_remembered_account')),
        findsNothing,
      );
      await tester.ensureVisible(submitButton);
      await tester.tap(submitButton);
      await tester.pumpAndSettle();
      expect(launcher.launchedUris, hasLength(2));
      expect(
        launcher.launchedUris.last.queryParameters.containsKey('login_hint'),
        isFalse,
      );

      // Adding a new server (?add=1) leaves the address input blank.
      container.read(appRouterProvider).go('${AppRoutes.connect}?add=1');
      await tester.pumpAndSettle();
      final addField = tester.widget<TextField>(
        find.byKey(const ValueKey<String>('connect_server_field')),
      );
      expect(addField.controller?.text, isEmpty);
      expect(addField.autofillHints, contains(AutofillHints.url));
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey<String>('connect_server_field')),
          matching: find.byType(AutofillGroup),
        ),
        findsOneWidget,
      );
    },
  );

  Future<void> lockOverSettings(WidgetTester tester) async {
    final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
    final container = signedInContainer(
      await _seededStore(),
      _FakeHttpClient(),
      clock: clock,
    );
    await pumpApp(tester, container);
    await container.read(appLockStateProvider.notifier).setTimeoutSeconds(60);

    container.read(appRouterProvider).push(AppRoutes.settings);
    await tester.pumpAndSettle();
    expect(find.text('Security & App Lock'), findsOneWidget);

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
  }

  testWidgets(
    'AppLockGate blocks system back while locked without popping underlying routes',
    (tester) async {
      await lockOverSettings(tester);

      // System back while locked must stay on AppLockScreen and must NOT pop
      // Settings underneath.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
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

      // Once unlocked, system back pops Settings normally.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Security & App Lock'), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('app_shell_bottom_nav')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'AppLockGate blocks Android predictive back gesture while locked without popping underlying routes',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await lockOverSettings(tester);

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

  testWidgets(
    'AppShell system back returns from secondary tabs to Home before exiting',
    (tester) async {
      final container = signedInContainer(
        await _seededStore(),
        _FakeHttpClient(),
      );
      await pumpApp(tester, container);

      final bottomNav = find.byKey(
        const ValueKey<String>('app_shell_bottom_nav'),
      );
      await tester.tap(
        find.descendant(of: bottomNav, matching: find.text('Explore')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Ask a question'), findsOneWidget);

      // First system back from Explore switches back to Home instead of
      // exiting the route.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Ask a question'), findsNothing);
      expect(bottomNav, findsOneWidget);
      final popScope = tester.widget<PopScope<Object?>>(
        find.ancestor(
          of: bottomNav,
          matching: find.byWidgetPredicate((w) => w is PopScope),
        ),
      );
      expect(popScope.canPop, isTrue);
    },
  );

  testWidgets(
    'ConnectScreen cancels autofill on unauthenticated dispose and commits on sign-in',
    (tester) async {
      List<bool?> autofillDecisions() => tester.testTextInput.log
          .where((call) => call.method == 'TextInput.finishAutofillContext')
          .map((call) => call.arguments as bool?)
          .toList();

      final client = _SignInHttpClient();
      final launcher = _ApprovingOAuthLauncher();
      final container = ProviderContainer(
        overrides: [
          secureKeyValueStoreProvider.overrideWithValue(
            InMemoryKeyValueStore(),
          ),
          mobileHttpClientProvider.overrideWithValue(client),
          deviceAuthProvider.overrideWithValue(const _FakeDeviceAuth()),
          oauthBrowserLauncherProvider.overrideWithValue(launcher),
        ],
      );
      addTearDown(container.dispose);

      await pumpApp(tester, container);
      await tester.enterText(
        find.byKey(const ValueKey<String>('connect_server_field')),
        'unverified.example.com',
      );
      tester.testTextInput.log.clear();

      // Navigating away without completing sign-in cancels autofill context.
      container.read(appRouterProvider).go(AppRoutes.installations);
      await tester.pumpAndSettle();
      expect(autofillDecisions(), <bool?>[false]);

      // Returning to ConnectScreen, retrying after a cancelled browser
      // sign-in and an invalid address, then completing sign-in commits
      // autofill without an earlier cancellation.
      container.read(appRouterProvider).go(AppRoutes.connect);
      await tester.pumpAndSettle();
      final serverField = find.byKey(
        const ValueKey<String>('connect_server_field'),
      );
      final submitButton = find.byKey(
        const ValueKey<String>('connect_submit_button'),
      );
      Future<void> submit(String address) async {
        await tester.enterText(serverField, address);
        await tester.ensureVisible(submitButton);
        await tester.tap(submitButton);
        await tester.pumpAndSettle();
      }

      tester.testTextInput.log.clear();
      launcher.refusalsRemaining = 1;
      await submit('demo.example.com');
      expect(find.text('Sign-in was cancelled.'), findsOneWidget);
      await submit('');
      expect(find.text('Sign-in was cancelled.'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('connect_error_banner')),
        findsOneWidget,
      );
      expect(autofillDecisions(), isEmpty);

      final approval = Completer<void>();
      launcher.approvalGate = approval;
      await tester.enterText(serverField, 'demo.example.com');
      await tester.ensureVisible(submitButton);
      await tester.tap(submitButton);
      await tester.pump();
      expect(find.text('Sign-in was cancelled.'), findsNothing);
      expect(autofillDecisions(), isEmpty);

      approval.complete();
      await tester.pumpAndSettle();
      expect(autofillDecisions(), isNotEmpty);
      expect(autofillDecisions().first, isTrue);
    },
  );
}

class _SignInHttpClient extends _FakeHttpClient {
  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    if (request.uri.path == '/oauth/token') {
      requests.add(request);
      return _json({
        'access_token': 'synthetic-access-token-002',
        'refresh_token': 'synthetic-refresh-token-002',
        'token_type': 'Bearer',
        'expires_in': 3600,
      });
    }
    return super.send(request);
  }
}

class _ApprovingOAuthLauncher implements OAuthBrowserLauncher {
  int refusalsRemaining = 0;
  Completer<void>? approvalGate;

  @override
  Future<BrowserAuthResult> authorize(Uri authorizationUri) async {
    if (refusalsRemaining > 0) {
      refusalsRemaining--;
      return const BrowserAuthClosed();
    }
    await approvalGate?.future;
    return BrowserAuthApproved(
      code: 'synthetic-auth-code',
      state: authorizationUri.queryParameters['state'] ?? '',
    );
  }
}
