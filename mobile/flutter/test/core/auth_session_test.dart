import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/auth/app_lock.dart';
import 'package:serviceradar_mobile/core/auth/oauth_session.dart';
import 'package:serviceradar_mobile/core/models/models.dart';
import 'package:serviceradar_mobile/core/network/http_transport.dart';
import 'package:serviceradar_mobile/core/network/serviceradar_api.dart';
import 'package:serviceradar_mobile/core/scenario/scenario_runner.dart';
import 'package:serviceradar_mobile/core/storage/installation_store.dart';
import 'package:serviceradar_mobile/features/fieldsurvey/fieldsurvey.dart';
import 'package:serviceradar_mobile/features/home/home_state_model.dart';

class _TestHttpClient implements MobileHttpClient {
  _TestHttpClient(this.handler);
  final Future<MobileHttpResponse> Function(MobileHttpRequest) handler;
  int callCount = 0;

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) {
    callCount++;
    return handler(request);
  }

  @override
  void close() {}
}

class _UnreadableIndexStore extends InMemoryKeyValueStore {
  @override
  Future<Map<String, String>> readAll() async =>
      throw StateError('keystore entry could not be decrypted');
}

class _ToggleAuth implements DeviceAuthProvider {
  bool allow = false;
  @override
  Future<bool> authenticate({required String reason}) async => allow;
}

MobileHttpResponse _jsonResponse(
  int status,
  Object payload, {
  Map<String, String> headers = const {},
}) => MobileHttpResponse(
  statusCode: status,
  headers: {'content-type': 'application/json', ...headers},
  bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(payload))),
);

const _endpoints = OAuthEndpoints(
  authorizationPath: '/oauth/authorize',
  tokenPath: '/oauth/token',
  revocationPath: '/oauth/revoke',
  clientId: 'serviceradar-mobile',
  redirectUri: 'com.serviceradar.mobile:/oauth/callback',
  scope: 'mobile',
);

const Map<String, Object?> _discoveryPayload = {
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
};

void main() {
  final baseUri = Uri.parse('https://host01.example.com');

  group('OAuthSessionManager & InstallationStore', () {
    test('single-flight refresh shares one HTTP request', () async {
      final clock = FakeClock();
      final store = InstallationStore(InMemoryKeyValueStore());
      final inst = await store.upsertInstallation(
        serverAddress: 'host01.example.com',
      );
      await store.saveTokens(
        inst.id,
        const StoredTokens(accessToken: 'old', refreshToken: 'r1'),
      );

      final completer = Completer<MobileHttpResponse>();
      final client = _TestHttpClient((_) => completer.future);
      final session = OAuthSessionManager(
        api: ServiceRadarApi(httpClient: client, now: clock.now),
        store: store,
        clock: clock,
      );

      final f1 = session.refresh(
        installation: inst,
        baseUri: baseUri,
        endpoints: _endpoints,
      );
      final f2 = session.refresh(
        installation: inst,
        baseUri: baseUri,
        endpoints: _endpoints,
      );
      await Future<void>.delayed(Duration.zero);
      expect(client.callCount, 1);

      completer.complete(
        _jsonResponse(200, {
          'access_token': 'new-access',
          'refresh_token': 'r2',
          'token_type': 'Bearer',
          'expires_in': 3600,
        }),
      );

      final results = await Future.wait([f1, f2]);
      expect(results[0].status, RefreshStatus.refreshed);
      expect(results[1].status, RefreshStatus.refreshed);
      expect((await store.loadTokens(inst.id))?.accessToken, 'new-access');
    });

    test(
      '60s retry window prevents repeated calls after unanswered refresh',
      () async {
        final clock = FakeClock();
        final store = InstallationStore(InMemoryKeyValueStore());
        final inst = await store.upsertInstallation(
          serverAddress: 'host01.example.com',
        );
        await store.saveTokens(
          inst.id,
          const StoredTokens(accessToken: 'old', refreshToken: 'r1'),
        );

        final client = _TestHttpClient(
          (_) async => throw const MobileHttpException(
            kind: MobileHttpErrorKind.offline,
          ),
        );
        final session = OAuthSessionManager(
          api: ServiceRadarApi(httpClient: client, now: clock.now),
          store: store,
          clock: clock,
        );

        final first = await session.refresh(
          installation: inst,
          baseUri: baseUri,
          endpoints: _endpoints,
          respectRetryWindow: true,
        );
        expect(first.status, RefreshStatus.unanswered);
        expect(client.callCount, 1);
        expect((await store.loadTokens(inst.id))?.refreshToken, 'r1');

        clock.advance(const Duration(seconds: 59));
        final second = await session.refresh(
          installation: inst,
          baseUri: baseUri,
          endpoints: _endpoints,
          respectRetryWindow: true,
        );
        expect(second.status, RefreshStatus.unanswered);
        expect(client.callCount, 1);

        clock.advance(const Duration(seconds: 1));
        await session.refresh(
          installation: inst,
          baseUri: baseUri,
          endpoints: _endpoints,
          respectRetryWindow: true,
        );
        expect(client.callCount, 2);
      },
    );

    test(
      'session expiry and a new sign-in drop the previous fleet inventory',
      () async {
        final clock = FakeClock();
        final store = InstallationStore(InMemoryKeyValueStore());
        final inst = await store.upsertInstallation(
          serverAddress: 'host01.example.com',
        );
        Future<void> seedFleets() async {
          final at = clock.now();
          await store.saveCachedDeviceFleet(inst.id, const {
            'total_count': 7,
          }, cachedAt: at);
          await store.saveCachedCameraFleet(inst.id, const {
            'total_count': 3,
          }, cachedAt: at);
          await store.saveStarredCameraIds(inst.id, {'cam-01'});
        }

        Future<bool> hasAnyFleet() async =>
            await store.loadCachedDeviceFleet(inst.id, now: clock.now()) !=
                null ||
            await store.loadCachedCameraFleet(inst.id, now: clock.now()) !=
                null;

        await store.saveTokens(
          inst.id,
          const StoredTokens(accessToken: 'a', refreshToken: 'r'),
        );
        await seedFleets();
        final client = _TestHttpClient((req) async {
          final body = utf8.decode(req.body!);
          if (body.contains('grant_type=refresh_token')) {
            return _jsonResponse(400, {'error': 'invalid_grant'});
          }
          return _jsonResponse(200, {
            'access_token': 'second-operator',
            'refresh_token': 'r2',
            'token_type': 'Bearer',
            'expires_in': 3600,
          });
        });
        final session = OAuthSessionManager(
          api: ServiceRadarApi(httpClient: client, now: clock.now),
          store: store,
          clock: clock,
        );

        final outcome = await session.refresh(
          installation: inst,
          baseUri: Uri.parse('https://host01.example.com'),
          endpoints: _endpoints,
        );
        expect(outcome.status, RefreshStatus.sessionEnded);
        expect(await hasAnyFleet(), isFalse);
        expect(await store.loadStarredCameraIds(inst.id), {'cam-01'});

        await seedFleets();
        await session.completeSignIn(
          installation: inst,
          baseUri: Uri.parse('https://host01.example.com'),
          endpoints: _endpoints,
          code: 'code-2',
          pkce: PkceChallenge.generate(),
        );
        expect(await hasAnyFleet(), isFalse);
        expect(
          (await store.loadTokens(inst.id))?.accessToken,
          'second-operator',
        );
      },
    );

    test(
      'fleet writes from before a new sign-in never reach the new session',
      () async {
        final clock = FakeClock();
        final store = InstallationStore(InMemoryKeyValueStore());
        final inst = await store.upsertInstallation(
          serverAddress: 'host01.example.com',
        );
        await store.saveTokens(
          inst.id,
          const StoredTokens(accessToken: 'a', refreshToken: 'r'),
        );
        final previousScope = await store.loadFleetCacheScope(inst.id);
        final exchange = Completer<MobileHttpResponse>();
        final client = _TestHttpClient((_) => exchange.future);
        final session = OAuthSessionManager(
          api: ServiceRadarApi(httpClient: client, now: clock.now),
          store: store,
          clock: clock,
        );

        final signIn = session.completeSignIn(
          installation: inst,
          baseUri: Uri.parse('https://host01.example.com'),
          endpoints: _endpoints,
          code: 'code-2',
          pkce: PkceChallenge.generate(),
        );
        await store.saveCachedDeviceFleet(
          inst.id,
          const {'total_count': 7},
          scope: previousScope,
          cachedAt: clock.now(),
        );
        exchange.complete(
          _jsonResponse(200, {
            'access_token': 'second-operator',
            'refresh_token': 'r2',
            'token_type': 'Bearer',
            'expires_in': 3600,
          }),
        );
        await signIn;
        final nextScope = await store.loadFleetCacheScope(inst.id);
        expect(
          await store.loadCachedDeviceFleet(
            inst.id,
            scope: nextScope,
            now: clock.now(),
          ),
          isNull,
        );

        await store.saveCachedCameraFleet(
          inst.id,
          const {'total_count': 3},
          scope: previousScope,
          cachedAt: clock.now(),
        );
        expect(
          await store.loadCachedCameraFleet(
            inst.id,
            scope: nextScope,
            now: clock.now(),
          ),
          isNull,
        );

        await store.saveCachedCameraFleet(
          inst.id,
          const {'total_count': 4},
          scope: nextScope,
          cachedAt: clock.now(),
        );
        expect(
          (await store.loadCachedCameraFleet(
            inst.id,
            scope: nextScope,
            now: clock.now(),
          ))?.snapshot['total_count'],
          4,
        );
        expect(
          await store.loadCachedCameraFleet(
            inst.id,
            scope: previousScope,
            now: clock.now(),
          ),
          isNull,
        );
      },
    );

    test('new sign-in interrupts in-flight refresh cleanly', () async {
      final clock = FakeClock();
      final store = InstallationStore(InMemoryKeyValueStore());
      final inst = await store.upsertInstallation(
        serverAddress: 'host01.example.com',
      );
      await store.saveTokens(
        inst.id,
        const StoredTokens(accessToken: 'old', refreshToken: 'r1'),
      );

      final refreshCompleter = Completer<MobileHttpResponse>();
      final client = _TestHttpClient((req) async {
        final body = utf8.decode(req.body!);
        if (body.contains('grant_type=refresh_token')) {
          return refreshCompleter.future;
        }
        return _jsonResponse(200, {
          'access_token': 'fresh-signin',
          'refresh_token': 'r-fresh',
          'token_type': 'Bearer',
          'expires_in': 3600,
        });
      });

      final session = OAuthSessionManager(
        api: ServiceRadarApi(httpClient: client, now: clock.now),
        store: store,
        clock: clock,
      );

      final refreshFuture = session.refresh(
        installation: inst,
        baseUri: baseUri,
        endpoints: _endpoints,
      );
      await session.completeSignIn(
        installation: inst,
        baseUri: baseUri,
        endpoints: _endpoints,
        code: 'code-1',
        pkce: PkceChallenge.generate(),
      );

      refreshCompleter.complete(
        _jsonResponse(200, {
          'access_token': 'stale-refresh',
          'refresh_token': 'r-stale',
          'token_type': 'Bearer',
          'expires_in': 3600,
        }),
      );

      final outcome = await refreshFuture;
      expect(outcome.status, RefreshStatus.interrupted);
      expect(outcome.notice, 'session_ended');
      expect((await store.loadTokens(inst.id))?.accessToken, 'fresh-signin');
    });

    test(
      'sign-out always wipes tokens and saved queries even if corrupt',
      () async {
        final kv = InMemoryKeyValueStore();
        final store = InstallationStore(kv);
        final inst = await store.upsertInstallation(
          serverAddress: 'host01.example.com',
        );
        await kv.write('sr.tokens.${inst.id}', '{not-valid-json');
        await store.saveQuery(
          inst.id,
          'u1',
          SavedQuery(
            id: 'q1',
            title: 'Errors',
            query: 'in:logs',
            savedAt: DateTime.utc(2026, 6, 12),
          ),
        );

        final session = OAuthSessionManager(
          api: ServiceRadarApi(
            httpClient: _TestHttpClient(
              (_) async => throw const MobileHttpException(
                kind: MobileHttpErrorKind.offline,
              ),
            ),
          ),
          store: store,
        );

        await session.signOut(
          installation: inst,
          baseUri: baseUri,
          endpoints: _endpoints,
        );
        expect(await kv.read('sr.tokens.${inst.id}'), isNull);
        expect(await store.loadSavedQueries(inst.id, 'u1'), isEmpty);
      },
    );

    test('sign-out revokes the refresh token and finishes when the keystore index is unreadable', () async {
      final kv = _UnreadableIndexStore();
      final store = InstallationStore(kv);
      final inst = await store.upsertInstallation(
        serverAddress: 'host01.example.com',
      );
      await store.saveTokens(
        inst.id,
        const StoredTokens(accessToken: 'a1', refreshToken: 'r1'),
      );
      final requests = <MobileHttpRequest>[];
      final session = OAuthSessionManager(
        api: ServiceRadarApi(
          httpClient: _TestHttpClient((req) async {
            requests.add(req);
            return _jsonResponse(200, {});
          }),
        ),
        store: store,
      );

      await session.signOut(
        installation: inst,
        baseUri: baseUri,
        endpoints: _endpoints,
      );

      expect(requests, hasLength(1));
      expect(requests.single.uri.path, '/oauth/revoke');
      expect(utf8.decode(requests.single.body!), contains('token=r1'));
      expect(await kv.read('sr.tokens.${inst.id}'), isNull);
    });

    test(
      'session expiry keeps saved queries and caps at 100 per user',
      () async {
        final store = InstallationStore(InMemoryKeyValueStore());
        final inst = await store.upsertInstallation(
          serverAddress: 'host01.example.com',
        );
        await store.saveTokens(
          inst.id,
          const StoredTokens(accessToken: 'a', refreshToken: 'r'),
        );
        for (var i = 0; i < 105; i++) {
          await store.saveQuery(
            inst.id,
            'u1',
            SavedQuery(
              id: 'q$i',
              title: 'Query $i',
              query: 'in:logs',
              savedAt: DateTime.utc(2026, 6, 12),
            ),
          );
        }
        await store.clearTokensOnly(inst.id);
        expect(await store.loadTokens(inst.id), isNull);
        final saved = await store.loadSavedQueries(inst.id, 'u1');
        expect(saved.length, 100);
        expect(saved.first.id, 'q104');
      },
    );

    test(
      'PKCE authorization URI includes S256, installation_id, device_name',
      () {
        final session = OAuthSessionManager(
          api: ServiceRadarApi(
            httpClient: _TestHttpClient((_) async => _jsonResponse(200, {})),
          ),
          store: InstallationStore(InMemoryKeyValueStore()),
          deviceName: 'Field Phone',
        );
        final pkce = PkceChallenge.generate();
        final uri = session.buildAuthorizationUri(
          baseUri: baseUri,
          endpoints: _endpoints,
          pkce: pkce,
          state: 'state-1',
          installationId: 'inst-1',
        );
        expect(uri.queryParameters['client_id'], 'serviceradar-mobile');
        expect(uri.queryParameters['scope'], 'mobile');
        expect(
          uri.queryParameters['redirect_uri'],
          'com.serviceradar.mobile:/oauth/callback',
        );
        expect(uri.queryParameters['code_challenge_method'], 'S256');
        expect(uri.queryParameters['installation_id'], 'inst-1');
        expect(uri.queryParameters['device_name'], 'Field Phone');
        expect(uri.queryParameters.containsKey('login_hint'), isFalse);

        final hintedUri = session.buildAuthorizationUri(
          baseUri: baseUri,
          endpoints: _endpoints,
          pkce: pkce,
          state: 'state-2',
          installationId: 'inst-1',
          loginHint: '  operator@example.com  ',
        );
        expect(hintedUri.queryParameters['login_hint'], 'operator@example.com');
      },
    );

    test('recordLastUser persists email across session expiry and sign-out until removed', () async {
      final store = InstallationStore(InMemoryKeyValueStore());
      final inst = await store.upsertInstallation(
        serverAddress: 'https://host01.example.com',
        displayName: 'host01.example.com',
      );

      expect(
        await store.recordLastUser(
          inst.id,
          userId: 'user-synthetic-1',
          email: 'operator@example.com',
        ),
        isTrue,
      );
      // Repeating the same values is a no-op.
      expect(
        await store.recordLastUser(
          inst.id,
          userId: 'user-synthetic-1',
          email: 'operator@example.com',
        ),
        isFalse,
      );

      await store.clearTokensOnly(inst.id);
      final afterExpiry = await store.loadActiveInstallation();
      expect(afterExpiry?.serverAddress, 'https://host01.example.com');
      expect(afterExpiry?.lastUserId, 'user-synthetic-1');
      expect(afterExpiry?.lastUserEmail, 'operator@example.com');

      await store.wipeForSignOut(inst.id);
      final afterSignOut = await store.loadActiveInstallation();
      expect(afterSignOut?.serverAddress, 'https://host01.example.com');
      expect(afterSignOut?.lastUserEmail, 'operator@example.com');

      await store.removeInstallation(inst.id);
      expect(await store.loadActiveInstallation(), isNull);
    });
  });

  group('AppLockController request gate', () {
    test(
      'blocks network traffic while locked and releases on unlock',
      () async {
        final auth = _ToggleAuth();
        final lock = AppLockController(
          authProvider: auth,
          initialTimeoutSeconds: 0,
        )..lock();
        final client = _TestHttpClient(
          (_) async => _jsonResponse(200, {'ok': true}),
        );
        final api = ServiceRadarApi(
          httpClient: client,
          requestGate: lock.runWhenUnlocked,
        );

        final pending = api.getSrqlCatalog(
          baseUri: baseUri,
          accessToken: 'token',
        );
        await Future<void>.delayed(Duration.zero);
        expect(client.callCount, 0);

        auth.allow = true;
        expect(await lock.unlock(), isTrue);
        await pending;
        expect(client.callCount, 1);
      },
    );

    test(
      'cold start holds requests until hydration, then locks when enabled',
      () async {
        final auth = _ToggleAuth()..allow = true;
        final lock = AppLockController(authProvider: auth)..beginHydration();
        final client = _TestHttpClient(
          (_) async => _jsonResponse(200, {'ok': true}),
        );
        final api = ServiceRadarApi(
          httpClient: client,
          requestGate: lock.runWhenUnlocked,
        );

        final pending = api.getSrqlCatalog(baseUri: baseUri, accessToken: 't');
        await Future<void>.delayed(Duration.zero);
        expect(client.callCount, 0);
        expect(await lock.unlock(), isFalse);

        lock.completeHydration(300);
        expect(lock.isLocked, isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(client.callCount, 0);

        expect(await lock.unlock(), isTrue);
        await pending;
        expect(client.callCount, 1);
      },
    );

    test('cold start with app lock off releases held requests', () async {
      final lock = AppLockController(authProvider: _ToggleAuth())
        ..beginHydration();
      final client = _TestHttpClient(
        (_) async => _jsonResponse(200, {'ok': true}),
      );
      final api = ServiceRadarApi(
        httpClient: client,
        requestGate: lock.runWhenUnlocked,
      );
      final pending = api.getSrqlCatalog(baseUri: baseUri, accessToken: 't');
      lock.completeHydration(null);
      await pending;
      expect(lock.isLocked, isFalse);
      expect(client.callCount, 1);
    });
  });

  group('server address and discovery validation', () {
    test('normalizes to https and refuses cleartext or other schemes', () {
      expect(
        ServiceRadarApi.normalizeServerAddress('HTTPS://Host01.Example.com/'),
        Uri.parse('https://host01.example.com'),
      );
      expect(
        ServiceRadarApi.normalizeServerAddress('host01.example.com:8443'),
        Uri.parse('https://host01.example.com:8443'),
      );
      expect(
        ServiceRadarApi.normalizeServerAddress('http://host01.example.com'),
        isNull,
      );
      expect(
        ServiceRadarApi.normalizeServerAddress('HTTP://host01.example.com'),
        isNull,
      );
      expect(
        ServiceRadarApi.normalizeServerAddress('ftp://host01.example.com'),
        isNull,
      );
    });

    Map<String, Object?> discovery({
      String redirectUri = 'com.serviceradar.mobile:/oauth/callback',
      String authorizationPath = '/oauth/authorize',
    }) => {
      'product': 'serviceradar',
      'api_level': 1,
      'oauth': {
        'authorization_path': authorizationPath,
        'token_path': '/oauth/token',
        'revocation_path': '/oauth/revoke',
        'client_id': 'serviceradar-mobile',
        'redirect_uri': redirectUri,
        'scope': 'mobile',
      },
      'sign_in': {'available': true},
    };

    test('accepts the registered RFC 8252 redirect URI', () {
      expect(DiscoveryInfo.parse(discovery()), isA<DiscoveryParseSuccess>());
    });

    test('rejects foreign redirect URIs and non-local endpoint paths', () {
      for (final bad in [
        discovery(redirectUri: 'https://attacker.example.net/callback'),
        discovery(redirectUri: 'com.serviceradar.mobile://oauth/callback'),
        discovery(authorizationPath: '//attacker.example.net/authorize'),
        discovery(authorizationPath: '/oauth/../authorize'),
      ]) {
        expect(DiscoveryInfo.parse(bad), isA<DiscoveryParseFailure>());
      }
    });
  });

  group('API transport, caps, and alert 404 classification', () {
    test(
      'caps Retry-After at 1 hour and enforces 1 MiB discovery limit',
      () async {
        final now = DateTime.utc(2026, 6, 12, 12);
        expect(parseRetryAfter('7200', now: now), const Duration(hours: 1));
        expect(parseRetryAfter('45', now: now), const Duration(seconds: 45));

        final bigClient = BoundedHttpClient(
          MockClient.streaming((request, body) async {
            return http.StreamedResponse(
              Stream.value(Uint8List(discoveryMaxResponseBytes + 1)),
              200,
            );
          }),
        );
        final api = ServiceRadarApi(httpClient: bigClient);
        await expectLater(
          () => api.discover(baseUri),
          throwsA(
            isA<MobileHttpException>().having(
              (e) => e.kind,
              'kind',
              MobileHttpErrorKind.responseTooLarge,
            ),
          ),
        );
      },
    );

    test('distinguishes alert-deleted 404 from route-missing 404', () async {
      final routeMissingApi = ServiceRadarApi(
        httpClient: _TestHttpClient(
          (_) async => MobileHttpResponse(
            statusCode: 404,
            headers: const {'content-type': 'text/html'},
            bodyBytes: Uint8List.fromList(
              utf8.encode('<html>Not Found</html>'),
            ),
          ),
        ),
      );
      final res1 = await routeMissingApi.alertAction(
        baseUri: baseUri,
        accessToken: 't',
        alertId: 'a1',
        action: AlertActionType.acknowledge,
      );
      expect(
        res1,
        isA<AlertActionNotFound>().having(
          (r) => r.kind,
          'kind',
          AlertNotFoundKind.routeMissing,
        ),
      );

      final deletedApi = ServiceRadarApi(
        httpClient: _TestHttpClient(
          (_) async => _jsonResponse(404, {
            'error': 'alert_not_found',
            'message': 'Alert not found',
          }),
        ),
      );
      final res2 = await deletedApi.alertAction(
        baseUri: baseUri,
        accessToken: 't',
        alertId: 'a1',
        action: AlertActionType.acknowledge,
      );
      expect(
        res2,
        isA<AlertActionNotFound>().having(
          (r) => r.kind,
          'kind',
          AlertNotFoundKind.alertDeleted,
        ),
      );
    });

    test(
      'reads x-serviceradar-truncated and x-serviceradar-unplaced headers',
      () async {
        final api = ServiceRadarApi(
          httpClient: _TestHttpClient(
            (_) async => MobileHttpResponse(
              statusCode: 200,
              headers: const {
                'content-type': 'application/vnd.apache.arrow.file',
                'X-ServiceRadar-Truncated': 'true',
                'X-ServiceRadar-Unplaced': '4',
              },
              bodyBytes: Uint8List.fromList([1, 2, 3]),
            ),
          ),
        );
        final layer = await api.getLayerData(
          baseUri: baseUri,
          accessToken: 't',
          type: 'authored',
          dashboardId: 'd1',
          panelId: 'p1',
          layerId: 'l1',
        );
        expect(layer.truncated, isTrue);
        expect(layer.unplaced, 4);
        expect(layer.bytes, [1, 2, 3]);
      },
    );

    test('alertAction snooze sends exact duration wire format', () async {
      final sentBodies = <Map<String, Object?>>[];
      final api = ServiceRadarApi(
        httpClient: _TestHttpClient((req) async {
          sentBodies.add(
            jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>,
          );
          return _jsonResponse(200, {
            'applied': true,
            'alert': {
              'id': 'a-1',
              'title': 'Synthetic alert',
              'severity': 'warning',
              'status': 'pending',
            },
          });
        }),
      );
      const cases = <(Duration, String)>[
        (Duration(minutes: 15), '15m'),
        (Duration(hours: 1), '1h'),
        (Duration(hours: 4), '4h'),
        (Duration(hours: 24), '24h'),
      ];
      for (final (duration, expected) in cases) {
        await api.alertAction(
          baseUri: baseUri,
          accessToken: 'tok',
          alertId: 'a-1',
          action: AlertActionType.snooze,
          snoozeDuration: duration,
        );
        expect(sentBodies.last, {'duration': expected});
        expect(sentBodies.last.containsKey('duration_minutes'), isFalse);
      }
      await expectLater(
        () => api.alertAction(
          baseUri: baseUri,
          accessToken: 'tok',
          alertId: 'a-1',
          action: AlertActionType.snooze,
          snoozeDuration: const Duration(minutes: 30),
        ),
        throwsArgumentError,
      );
    });
  });

  group('Providers live-server resilience', () {
    test(
      'AlertsController falls back on HTTP 400 and sorts client-side',
      () async {
        final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
        final store = InstallationStore(InMemoryKeyValueStore());
        final inst = await store.upsertInstallation(
          serverAddress: 'host01.example.com',
        );
        await store.saveTokens(
          inst.id,
          const StoredTokens(accessToken: 'tok', refreshToken: 'r1'),
        );
        final queries = <String>[];
        final client = _TestHttpClient((req) async {
          final body =
              jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
          final query = body['query'] as String;
          queries.add(query);
          if (query.contains('sort:severity:desc')) {
            return _jsonResponse(400, {'error': 'unsupported sort'});
          }
          return _jsonResponse(200, {
            'results': [
              {
                'id': 'a-low',
                'title': 'Low alert',
                'severity': 'info',
                'status': 'pending',
                'triggered_at': '2026-06-12T11:55:00Z',
              },
              {
                'id': 'a-crit',
                'title': 'Critical alert',
                'severity': 'critical',
                'status': 'pending',
                'triggered_at': '2026-06-12T11:00:00Z',
              },
            ],
            'pagination': <String, Object?>{},
          });
        });

        final container = ProviderContainer(
          overrides: [
            clockProvider.overrideWithValue(clock),
            installationStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(client),
          ],
        );
        addTearDown(container.dispose);
        await container.read(installationsProvider.future);
        await container.read(alertsControllerProvider.notifier).refresh();

        expect(queries.length, 2);
        expect(queries[1], contains('sort:triggered_at:desc'));
        final alerts = container.read(alertsControllerProvider).alerts;
        expect(alerts.map((a) => a.id).toList(), ['a-crit', 'a-low']);
      },
    );

    test(
      'InstallationApiAuth resolves per call and shares one refresh on 401s',
      () async {
        final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
        final store = InstallationStore(InMemoryKeyValueStore());
        final inst = await store.upsertInstallation(
          serverAddress: 'host01.example.com',
        );
        await store.saveTokens(
          inst.id,
          StoredTokens(
            accessToken: 'revoked',
            refreshToken: 'r1',
            expiresAt: clock.now().add(const Duration(hours: 1)),
          ),
        );
        var refreshCalls = 0;
        final seenTokens = <String?>[];
        final client = _TestHttpClient((req) async {
          if (req.uri.path == '/.well-known/serviceradar/mobile') {
            return _jsonResponse(200, {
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
          if (req.uri.path == '/oauth/token') {
            refreshCalls++;
            return _jsonResponse(200, {
              'access_token': 'rotated',
              'refresh_token': 'r2',
              'token_type': 'Bearer',
              'expires_in': 3600,
            });
          }
          seenTokens.add(req.headers['authorization']);
          if (req.headers['authorization'] != 'Bearer rotated') {
            return _jsonResponse(401, {'error': 'invalid_token'});
          }
          return _jsonResponse(200, {
            'results': <Object?>[],
            'pagination': <String, Object?>{},
          });
        });

        final container = ProviderContainer(
          overrides: [
            clockProvider.overrideWithValue(clock),
            installationStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(client),
          ],
        );
        addTearDown(container.dispose);
        await container.read(installationsProvider.future);
        final api = container.read(serviceRadarApiProvider);
        final auth = InstallationApiAuth(
          container.read(authTokenResolverProvider),
          installation: inst,
          baseUri: baseUri,
        );
        Future<SrqlResult> query() => auth.run(
          (token) => api.runSrqlQuery(
            baseUri: baseUri,
            accessToken: token,
            query: 'in:devices limit:1',
          ),
        );

        await Future.wait([query(), query()]);
        expect(refreshCalls, 1);
        expect(seenTokens.where((t) => t == 'Bearer revoked'), hasLength(2));

        await query();
        expect(refreshCalls, 1);
        expect(seenTokens.last, 'Bearer rotated');

        await store.wipeForSignOut(inst.id);
        await expectLater(
          query(),
          throwsA(
            isA<MobileHttpException>().having(
              (e) => e.statusCode,
              'statusCode',
              401,
            ),
          ),
        );
      },
    );

    test('HomeDataController handles partial failures, log fallback, and 401 refresh', () async {
      final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
      final store = InstallationStore(InMemoryKeyValueStore());
      final inst = await store.upsertInstallation(
        serverAddress: 'host01.example.com',
      );
      await store.saveTokens(
        inst.id,
        StoredTokens(
          accessToken: 'expired',
          refreshToken: 'r1',
          expiresAt: clock.now().subtract(const Duration(minutes: 1)),
        ),
      );
      var refreshCalls = 0;
      var forced401Once = false;
      final client = _TestHttpClient((req) async {
        if (req.uri.path == '/.well-known/serviceradar/mobile') {
          return _jsonResponse(200, {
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
        if (req.uri.path == '/oauth/token') {
          refreshCalls++;
          return _jsonResponse(200, {
            'access_token': refreshCalls == 1 ? 'fresh' : 'fresh-2',
            'refresh_token': 'r${refreshCalls + 1}',
            'token_type': 'Bearer',
            'expires_in': 3600,
          });
        }
        final body = jsonDecode(utf8.decode(req.body!)) as Map<String, Object?>;
        final query = body['query'] as String;
        if (!forced401Once &&
            query.startsWith(
              'in:devices stats:"count() as devices by risk_level"',
            )) {
          forced401Once = true;
          return _jsonResponse(401, {'error': 'invalid_token'});
        }
        expect(
          req.headers['authorization'],
          anyOf('Bearer fresh', 'Bearer fresh-2'),
        );
        if (query.startsWith(
          'in:devices stats:"count() as devices by availability"',
        )) {
          return _jsonResponse(200, {
            'results': [
              {'availability': 'available', 'devices': 3},
              {'availability': 'unavailable', 'devices': 1},
              {'availability': 'unknown', 'devices': 2},
            ],
            'pagination': <String, Object?>{},
          });
        }
        if (query.startsWith('in:camera_sources')) {
          return _jsonResponse(403, {'error': 'forbidden'});
        }
        if (query.startsWith('in:flows')) {
          return _jsonResponse(400, {'error': 'starrocks_required'});
        }
        if (query.startsWith('in:logs') &&
            query.contains('severity_match:any')) {
          return _jsonResponse(400, {'error': 'unsupported filter'});
        }
        if (query.contains('rollup_stats:severity')) {
          return _jsonResponse(200, {
            'results': [
              {'fatal': 1, 'error': 2, 'warning': 4},
            ],
            'pagination': <String, Object?>{},
          });
        }
        if (query.startsWith('in:device_availability_history')) {
          return _jsonResponse(200, {
            'results': [
              {
                'device_uid': 'dev-1',
                'changed_at': '2026-06-12T11:30:00Z',
                'from_state': 'available',
                'to_state': 'unavailable',
              },
            ],
            'pagination': <String, Object?>{},
          });
        }
        if (query.startsWith('in:alerts')) {
          return _jsonResponse(200, {
            'results': [
              {'severity': 'critical', 'status': 'pending', 'alerts': 1},
            ],
            'pagination': <String, Object?>{},
          });
        }
        return _jsonResponse(200, {
          'results': <Object?>[],
          'pagination': <String, Object?>{},
        });
      });

      final container = ProviderContainer(
        overrides: [
          clockProvider.overrideWithValue(clock),
          installationStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);
      await container.read(installationsProvider.future);
      await container.read(homeDataControllerProvider.notifier).refresh();

      expect(refreshCalls, 2);
      final state = container.read(homeDataControllerProvider);
      expect(state.isOffline, isFalse);
      expect(state.error, isNull);
      expect(state.counts.devicesTotal, 6);
      expect(state.counts.devicesOnline, 3);
      expect(state.counts.devicesOffline, 1);
      expect(
        state.laneSeries.firstWhere((l) => l.label == 'Outages').summary,
        '1 drop',
      );
      final laneLabels = state.laneSeries.map((l) => l.label).toList();
      expect(laneLabels, ['Outages', 'Alerts', 'Log errors']);
      expect(
        state.laneSeries
            .firstWhere((l) => l.label == 'Log errors')
            .segments
            .single,
        LaneSegmentStatus.critical,
      );
    });

    test(
      'HomeDataController marks offline when all core queries fail',
      () async {
        final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
        final store = InstallationStore(InMemoryKeyValueStore());
        final inst = await store.upsertInstallation(
          serverAddress: 'host01.example.com',
        );
        await store.saveTokens(
          inst.id,
          const StoredTokens(accessToken: 'tok', refreshToken: 'r1'),
        );
        final client = _TestHttpClient(
          (_) async => throw const MobileHttpException(
            kind: MobileHttpErrorKind.offline,
          ),
        );
        final container = ProviderContainer(
          overrides: [
            clockProvider.overrideWithValue(clock),
            installationStoreProvider.overrideWithValue(store),
            mobileHttpClientProvider.overrideWithValue(client),
          ],
        );
        addTearDown(container.dispose);
        await container.read(installationsProvider.future);
        await container.read(homeDataControllerProvider.notifier).refresh();

        final state = container.read(homeDataControllerProvider);
        expect(state.isOffline, isTrue);
        expect(state.error, isNotNull);
      },
    );
  });

  group('App lock, sign-out, and callback hardening', () {
    ProviderContainer lockContainer({
      required FakeClock clock,
      required InstallationStore store,
      required MobileHttpClient client,
      DeviceAuthProvider? deviceAuth,
    }) {
      final container = ProviderContainer(
        overrides: [
          clockProvider.overrideWithValue(clock),
          installationStoreProvider.overrideWithValue(store),
          mobileHttpClientProvider.overrideWithValue(client),
          deviceAuthProvider.overrideWithValue(deviceAuth ?? _ToggleAuth()),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    _TestHttpClient discoveryClient(
      Future<MobileHttpResponse> Function(MobileHttpRequest) handler,
    ) => _TestHttpClient((req) async {
      if (req.uri.path == '/.well-known/serviceradar/mobile') {
        return _jsonResponse(200, _discoveryPayload);
      }
      return handler(req);
    });

    test('resume after the timeout locks when hidden follows paused', () async {
      final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
      final container = lockContainer(
        clock: clock,
        store: InstallationStore(InMemoryKeyValueStore()),
        client: _TestHttpClient((_) async => _jsonResponse(200, {})),
      );
      final notifier = container.read(appLockStateProvider.notifier);
      await notifier.setTimeoutSeconds(60);
      expect(container.read(appLockStateProvider).timeoutSeconds, 60);

      notifier.onBackground();
      clock.advance(const Duration(minutes: 5));
      notifier.onBackground();
      expect(notifier.onForeground(), isTrue);

      final snapshot = container.read(appLockStateProvider);
      expect(snapshot.isLocked, isTrue);
      expect(snapshot.timeoutSeconds, 60);
      expect(snapshot.isHydrating, isFalse);
    });

    test('a short background then hidden stays unlocked', () async {
      final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
      final container = lockContainer(
        clock: clock,
        store: InstallationStore(InMemoryKeyValueStore()),
        client: _TestHttpClient((_) async => _jsonResponse(200, {})),
      );
      final notifier = container.read(appLockStateProvider.notifier);
      await notifier.setTimeoutSeconds(60);

      notifier.onBackground();
      clock.advance(const Duration(seconds: 10));
      notifier.onBackground();
      expect(notifier.onForeground(), isFalse);
      expect(container.read(appLockStateProvider).isLocked, isFalse);
    });

    test('immediate lock does not relock on resume after unlock', () async {
      final auth = _ToggleAuth()..allow = true;
      final lock = AppLockController(
        authProvider: auth,
        clock: FakeClock(DateTime.utc(2026, 6, 12, 12)),
        initialTimeoutSeconds: 0,
      )..lock();

      lock.onBackground();
      expect(await lock.unlock(), isTrue);
      expect(lock.onForeground(), isFalse);
      expect(lock.isLocked, isFalse);

      lock.onBackground();
      expect(lock.onForeground(), isTrue);
    });

    test('a corrupted lock timeout fails closed', () async {
      final kv = InMemoryKeyValueStore();
      final store = InstallationStore(kv);
      await kv.write('sr.lock_timeout_seconds', 'not-a-number');
      expect(await store.loadLockTimeoutSeconds(), 0);
      await kv.write('sr.lock_timeout_seconds', '-5');
      expect(await store.loadLockTimeoutSeconds(), 0);
      await kv.write('sr.lock_timeout_seconds', '300');
      expect(await store.loadLockTimeoutSeconds(), 300);
      await kv.delete('sr.lock_timeout_seconds');
      expect(await store.loadLockTimeoutSeconds(), isNull);
    });

    test('InstallationApiAuth hands out no token while locked', () async {
      final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
      final store = InstallationStore(InMemoryKeyValueStore());
      final inst = await store.upsertInstallation(
        serverAddress: 'host01.example.com',
      );
      await store.saveTokens(
        inst.id,
        const StoredTokens(accessToken: 'tok', refreshToken: 'r1'),
      );
      final deviceAuth = _ToggleAuth();
      final container = lockContainer(
        clock: clock,
        store: store,
        client: _TestHttpClient((_) async => _jsonResponse(200, {})),
        deviceAuth: deviceAuth,
      );
      await container.read(installationsProvider.future);
      final notifier = container.read(appLockStateProvider.notifier)..lock();

      final auth = InstallationApiAuth(
        container.read(authTokenResolverProvider),
        installation: inst,
        baseUri: baseUri,
      );
      final seen = <String>[];
      final pending = auth.run((token) async {
        seen.add(token);
        return token;
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(seen, isEmpty);

      deviceAuth.allow = true;
      expect(await notifier.unlock(), isTrue);
      expect(await pending, 'tok');
      expect(seen, ['tok']);
    });

    test('sign-out drops the cached bootstrap without a widget', () async {
      final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
      final store = InstallationStore(InMemoryKeyValueStore());
      final inst = await store.upsertInstallation(
        serverAddress: 'host01.example.com',
      );
      await store.setActiveInstallationId(inst.id);
      await store.saveTokens(
        inst.id,
        const StoredTokens(accessToken: 'tok', refreshToken: 'r1'),
      );
      var bootstrapCalls = 0;
      var revokeCalls = 0;
      final client = discoveryClient((req) async {
        if (req.uri.path == '/oauth/revoke') {
          revokeCalls++;
          return _jsonResponse(200, <String, Object?>{});
        }
        if (req.uri.path == '/api/mobile/v1/bootstrap') {
          bootstrapCalls++;
          return _jsonResponse(200, {
            'api_level': 1,
            'user': {
              'id': 'user-synthetic-001',
              'display_name': 'Example Operator',
              'email': 'operator@example.com',
              'role': 'viewer',
            },
            'permissions': <String>[],
            'features': <Object?>[],
          });
        }
        return _jsonResponse(404, {'error': 'not_found'});
      });
      final container = lockContainer(
        clock: clock,
        store: store,
        client: client,
      );
      await container.read(installationsProvider.future);
      final before = await container.read(bootstrapProvider.future);
      expect(before?.user.displayName, 'Example Operator');

      await container.read(authTokenResolverProvider).signOut(inst);

      expect(revokeCalls, 1);
      expect(await store.loadTokens(inst.id), isNull);
      expect(await container.read(bootstrapProvider.future), isNull);
      expect(bootstrapCalls, 1);
    });

    test('removing an inactive server keeps the active session', () async {
      final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
      final store = InstallationStore(InMemoryKeyValueStore());
      final active = await store.upsertInstallation(
        serverAddress: 'host01.example.com',
      );
      final other = await store.upsertInstallation(
        serverAddress: 'host02.example.com',
      );
      await store.setActiveInstallationId(active.id);
      for (final inst in [active, other]) {
        await store.saveTokens(
          inst.id,
          const StoredTokens(accessToken: 'tok', refreshToken: 'r1'),
        );
      }
      var bootstrapCalls = 0;
      final client = discoveryClient((req) async {
        if (req.uri.path == '/oauth/revoke') {
          return _jsonResponse(200, <String, Object?>{});
        }
        if (req.uri.path == '/api/mobile/v1/bootstrap') {
          bootstrapCalls++;
          return _jsonResponse(200, {
            'api_level': 1,
            'user': {
              'id': 'user-synthetic-002',
              'display_name': 'Example Operator',
              'email': 'operator@example.com',
              'role': 'viewer',
            },
            'permissions': <String>[],
            'features': <Object?>[],
          });
        }
        return _jsonResponse(404, {'error': 'not_found'});
      });
      final container = lockContainer(
        clock: clock,
        store: store,
        client: client,
      );
      await container.read(installationsProvider.future);
      await container.read(bootstrapProvider.future);
      final generation = container.read(signOutGenerationProvider);

      await container.read(authTokenResolverProvider).signOut(other);

      expect(await store.loadTokens(other.id), isNull);
      expect(await store.loadTokens(active.id), isNotNull);
      expect(container.read(signOutGenerationProvider), generation);
      final after = await container.read(bootstrapProvider.future);
      expect(after?.user.displayName, 'Example Operator');
      expect(bootstrapCalls, 1);
    });

    test('a refused refresh raises the session-ended notice once', () async {
      final clock = FakeClock(DateTime.utc(2026, 6, 12, 12));
      final store = InstallationStore(InMemoryKeyValueStore());
      final inst = await store.upsertInstallation(
        serverAddress: 'host01.example.com',
      );
      await store.saveTokens(
        inst.id,
        StoredTokens(
          accessToken: 'expired',
          refreshToken: 'r1',
          expiresAt: clock.now().subtract(const Duration(minutes: 1)),
        ),
      );
      final client = discoveryClient((req) async {
        if (req.uri.path == '/oauth/token') {
          return _jsonResponse(401, {'error': 'invalid_grant'});
        }
        return _jsonResponse(404, {'error': 'not_found'});
      });
      final container = lockContainer(
        clock: clock,
        store: store,
        client: client,
      );
      await container.read(installationsProvider.future);
      final notice = container.read(sessionEndedNoticeProvider);
      expect(notice.take(), isFalse);

      final token = await container
          .read(authTokenResolverProvider)
          .resolve(installation: inst, baseUri: baseUri);

      expect(token, isNull);
      expect(notice.take(), isTrue);
      expect(notice.take(), isFalse);
    });

    test('accepts only the registered OAuth callback URI', () {
      expect(
        isMobileOAuthCallback(
          Uri.parse('com.serviceradar.mobile:/oauth/callback?code=c&state=s'),
        ),
        isTrue,
      );
      for (final rejected in const [
        'com.serviceradar.mobile://evil.example.com/oauth/callback?code=c',
        'com.serviceradar.mobile:/oauth/other?code=c&state=s',
        'com.serviceradar.mobile:/oauth/callback/extra?code=c&state=s',
        'com.example.other:/oauth/callback?code=c&state=s',
        'https://host01.example.com/oauth/callback?code=c&state=s',
        'com.serviceradar.mobile:/oauth/callback?code=c&state=s#frag',
      ]) {
        expect(isMobileOAuthCallback(Uri.parse(rejected)), isFalse);
      }
    });

    test('FieldSurvey refuses to hand a token to a non-https server', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel(FieldSurveyChannel.channelName);
      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return {'ok': true};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final fieldSurvey = FieldSurveyChannel(
        channel: channel,
        platformOverride: TargetPlatform.iOS,
      );

      final insecure = Uri.parse('http://host01.example.com');
      final start = await fieldSurvey.startSurvey(
        serverUrl: insecure,
        bearerToken: 'tok',
      );
      final upload = await fieldSurvey.uploadSurvey(
        surveyId: 'survey-001',
        serverUrl: insecure,
        bearerToken: 'tok',
      );

      expect(start.ok, isFalse);
      expect(start.message, FieldSurveyChannel.insecureServerMessage);
      expect(upload.ok, isFalse);
      expect(upload.message, FieldSurveyChannel.insecureServerMessage);
      expect(calls, isEmpty);

      final secure = await fieldSurvey.startSurvey(
        serverUrl: baseUri,
        bearerToken: 'tok',
      );
      expect(secure.ok, isTrue);
      expect(calls.single.method, 'startSurvey');
    });

    test('FieldSurvey shows session-ended only for auth failures', () {
      final expired = fieldSurveyErrorResult(
        const MobileHttpException(
          kind: MobileHttpErrorKind.httpStatus,
          statusCode: 401,
        ),
      );
      expect(expired.ok, isFalse);
      expect(expired.message, 'Your session has ended. Sign in again.');

      final offline = fieldSurveyErrorResult(
        const MobileHttpException(kind: MobileHttpErrorKind.offline),
      );
      expect(offline.ok, isFalse);
      expect(offline.message, 'Unable to reach the server.');

      final forbidden = fieldSurveyErrorResult(
        const MobileHttpException(
          kind: MobileHttpErrorKind.httpStatus,
          statusCode: 403,
        ),
      );
      expect(forbidden.message, 'You do not have permission for this action.');

      final unexpected = fieldSurveyErrorResult(StateError('boom'));
      expect(unexpected.ok, isFalse);
      expect(unexpected.message, isNot(contains('session')));
    });
  });
}
