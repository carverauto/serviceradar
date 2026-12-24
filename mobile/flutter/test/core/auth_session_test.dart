import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:serviceradar_mobile/core/auth/app_lock.dart';
import 'package:serviceradar_mobile/core/auth/oauth_session.dart';
import 'package:serviceradar_mobile/core/models/models.dart';
import 'package:serviceradar_mobile/core/network/http_transport.dart';
import 'package:serviceradar_mobile/core/network/serviceradar_api.dart';
import 'package:serviceradar_mobile/core/scenario/scenario_runner.dart';
import 'package:serviceradar_mobile/core/storage/installation_store.dart';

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
        await kv.write('sr.cache.${inst.id}', 'cached');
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
        expect(await kv.read('sr.cache.${inst.id}'), isNull);
        expect(await store.loadSavedQueries(inst.id, 'u1'), isEmpty);
      },
    );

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
      },
    );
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
  });
}
