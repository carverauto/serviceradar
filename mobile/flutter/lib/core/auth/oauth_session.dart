import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../models/discovery.dart';
import '../models/json_helpers.dart';
import '../network/http_transport.dart';
import '../network/serviceradar_api.dart';
import '../storage/installation_store.dart';
import 'app_lock.dart';

/// Standard OAuth2 parameters required by the ServiceRadar mobile contract.
class OAuthConfig {
  const OAuthConfig({
    this.clientId = 'serviceradar-mobile',
    this.scope = 'mobile',
    this.redirectUri = 'com.serviceradar.mobile:/oauth/callback',
  });

  final String clientId;
  final String scope;
  final String redirectUri;
}

/// PKCE `S256` verifier/challenge pair.
class PkceChallenge {
  const PkceChallenge({
    required this.verifier,
    required this.challenge,
    this.method = 'S256',
  });

  final String verifier;
  final String challenge;
  final String method;

  static PkceChallenge generate([Random? random]) {
    final rng = random ?? Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    final verifier = _base64UrlNoPad(bytes);
    return fromVerifier(verifier);
  }

  static PkceChallenge fromVerifier(String verifier) {
    final digest = sha256.convert(ascii.encode(verifier));
    return PkceChallenge(
      verifier: verifier,
      challenge: _base64UrlNoPad(digest.bytes),
    );
  }

  static String _base64UrlNoPad(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');
}

sealed class BrowserAuthResult {
  const BrowserAuthResult();
}

final class BrowserAuthApproved extends BrowserAuthResult {
  const BrowserAuthApproved({required this.code, required this.state});
  final String code;
  final String state;
}

final class BrowserAuthRefused extends BrowserAuthResult {
  const BrowserAuthRefused();
}

final class BrowserAuthClosed extends BrowserAuthResult {
  const BrowserAuthClosed();
}

/// Abstract launcher for OAuth browser authentication (`flutter_web_auth_2` in
/// production, stubbed in tests/scenarios).
abstract interface class OAuthBrowserLauncher {
  Future<BrowserAuthResult> authorize(Uri authorizationUri);
}

enum RefreshStatus { refreshed, unanswered, sessionEnded, noToken, interrupted }

class RefreshOutcome {
  const RefreshOutcome({required this.status, this.accessToken, this.notice});

  final RefreshStatus status;
  final String? accessToken;
  final String? notice;
}

/// Coordinates PKCE sign-in, single-flight token refresh with a 60-second retry
/// window on unanswered refreshes, interruption on new sign-in, and complete
/// local wipe on sign-out.
class OAuthSessionManager {
  OAuthSessionManager({
    required this._api,
    required this._store,
    this._clock = const SystemClock(),
    this.deviceName = 'ServiceRadar Mobile',
  });

  static const Duration retryWindow = Duration(seconds: 60);

  final ServiceRadarApi _api;
  final InstallationStore _store;
  final Clock _clock;
  final String deviceName;

  int _sessionEpoch = 0;
  Future<RefreshOutcome>? _inFlightRefresh;
  String? _inFlightRefreshInstallationId;
  DateTime? _lastUnansweredRefreshAt;
  String? _lastUnansweredInstallationId;

  int get sessionEpoch => _sessionEpoch;

  /// Builds the OAuth2 authorization URI including PKCE `S256`, `state`,
  /// `installation_id`, and `device_name`.
  Uri buildAuthorizationUri({
    required Uri baseUri,
    required OAuthEndpoints endpoints,
    required PkceChallenge pkce,
    required String state,
    required String installationId,
  }) {
    final basePath = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    return Uri(
      scheme: baseUri.scheme,
      host: baseUri.host,
      port: baseUri.hasPort ? baseUri.port : null,
      path: '$basePath${endpoints.authorizationPath}',
      queryParameters: {
        'response_type': 'code',
        'client_id': endpoints.clientId,
        'redirect_uri': endpoints.redirectUri,
        'scope': endpoints.scope,
        'code_challenge': pkce.challenge,
        'code_challenge_method': pkce.method,
        'state': state,
        'installation_id': installationId,
        'device_name': deviceName,
      },
    );
  }

  /// Generates a fresh opaque CSRF `state` token.
  String generateState([Random? random]) {
    final rng = random ?? Random.secure();
    final bytes = List<int>.generate(24, (_) => rng.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// Exchanges an authorization code for tokens and persists them.
  ///
  /// Bumps [_sessionEpoch] so any earlier in-flight refresh cannot overwrite
  /// the newly established session.
  Future<StoredTokens> completeSignIn({
    required InstallationRecord installation,
    required Uri baseUri,
    required OAuthEndpoints endpoints,
    required String code,
    required PkceChallenge pkce,
  }) async {
    _sessionEpoch++;
    _lastUnansweredRefreshAt = null;
    _lastUnansweredInstallationId = null;

    final response = await _api.exchangeAuthorizationCode(
      baseUri: baseUri,
      tokenPath: endpoints.tokenPath,
      clientId: endpoints.clientId,
      redirectUri: endpoints.redirectUri,
      code: code,
      codeVerifier: pkce.verifier,
      installationId: installation.id,
      deviceName: deviceName,
    );
    final tokens = StoredTokens(
      accessToken: response.accessToken,
      refreshToken: response.refreshToken,
      expiresAt: _clock.now().add(Duration(seconds: response.expiresInSeconds)),
    );
    await _store.saveTokens(installation.id, tokens);
    return tokens;
  }

  /// Performs a single-flight token refresh for [installation].
  ///
  /// - Concurrent callers share the same in-flight `POST /oauth/token`.
  /// - An unanswered/offline failure keeps the existing refresh token and
  ///   returns [RefreshStatus.unanswered] (never ending the session).
  /// - If [respectRetryWindow] is true and a refresh failed with `unanswered`
  ///   less than 60 seconds ago for this installation, returns `unanswered`
  ///   immediately without hammering the server.
  /// - A refusal (`invalid_grant` / HTTP 400/401) wipes tokens ONLY (preserving
  ///   saved queries) and returns [RefreshStatus.sessionEnded] with notice
  ///   `"session_ended"`.
  /// - If a new sign-in starts while refresh is in flight, the refresh does not
  ///   overwrite tokens and returns [RefreshStatus.interrupted] with notice
  ///   `"session_ended"`.
  Future<RefreshOutcome> refresh({
    required InstallationRecord installation,
    required Uri baseUri,
    required OAuthEndpoints endpoints,
    bool respectRetryWindow = false,
  }) {
    final existing = _inFlightRefresh;
    if (existing != null && _inFlightRefreshInstallationId == installation.id) {
      return existing;
    }

    if (respectRetryWindow &&
        _lastUnansweredInstallationId == installation.id &&
        _lastUnansweredRefreshAt != null &&
        _clock.now().difference(_lastUnansweredRefreshAt!) < retryWindow) {
      return Future.value(
        const RefreshOutcome(status: RefreshStatus.unanswered),
      );
    }

    final future = _runRefresh(
      installation: installation,
      baseUri: baseUri,
      endpoints: endpoints,
      startEpoch: _sessionEpoch,
    );
    _inFlightRefresh = future;
    _inFlightRefreshInstallationId = installation.id;
    future.whenComplete(() {
      if (identical(_inFlightRefresh, future)) {
        _inFlightRefresh = null;
        _inFlightRefreshInstallationId = null;
      }
    });
    return future;
  }

  Future<RefreshOutcome> _runRefresh({
    required InstallationRecord installation,
    required Uri baseUri,
    required OAuthEndpoints endpoints,
    required int startEpoch,
  }) async {
    final tokens = await _store.loadTokens(installation.id);
    final refreshToken = tokens?.refreshToken;
    if (refreshToken == null || refreshToken.isEmpty) {
      return const RefreshOutcome(
        status: RefreshStatus.noToken,
        notice: 'session_ended',
      );
    }

    try {
      final response = await _api.refreshToken(
        baseUri: baseUri,
        tokenPath: endpoints.tokenPath,
        clientId: endpoints.clientId,
        refreshToken: refreshToken,
      );
      if (_sessionEpoch != startEpoch) {
        return const RefreshOutcome(
          status: RefreshStatus.interrupted,
          notice: 'session_ended',
        );
      }
      final updated = StoredTokens(
        accessToken: response.accessToken,
        refreshToken: response.refreshToken ?? refreshToken,
        expiresAt: _clock.now().add(
          Duration(seconds: response.expiresInSeconds),
        ),
      );
      await _store.saveTokens(installation.id, updated);
      _lastUnansweredRefreshAt = null;
      _lastUnansweredInstallationId = null;
      return RefreshOutcome(
        status: RefreshStatus.refreshed,
        accessToken: updated.accessToken,
      );
    } on MobileHttpException catch (error) {
      if (_sessionEpoch != startEpoch) {
        return const RefreshOutcome(
          status: RefreshStatus.interrupted,
          notice: 'session_ended',
        );
      }
      if (_isRefreshRefused(error)) {
        // Session ended: delete tokens only, keeping saved queries and server entry.
        await _store.clearTokensOnly(installation.id);
        _lastUnansweredRefreshAt = null;
        _lastUnansweredInstallationId = null;
        return const RefreshOutcome(
          status: RefreshStatus.sessionEnded,
          notice: 'session_ended',
        );
      }
      _lastUnansweredRefreshAt = _clock.now();
      _lastUnansweredInstallationId = installation.id;
      return const RefreshOutcome(status: RefreshStatus.unanswered);
    }
  }

  bool _isRefreshRefused(MobileHttpException error) {
    if (error.kind != MobileHttpErrorKind.httpStatus) return false;
    final status = error.statusCode;
    if (status == 401 || status == 403) return true;
    if (status == 400) {
      final body = error.responseBody;
      if (body == null) return true;
      try {
        final decoded = asJsonMap(jsonDecode(body));
        final err = asString(decoded?['error'])?.toLowerCase();
        return err == 'invalid_grant' ||
            err == 'invalid_token' ||
            err == 'unauthorized_client' ||
            err == null;
      } on FormatException {
        return true;
      }
    }
    return false;
  }

  /// Signs out of [installation], attempting best-effort server revocation and
  /// ALWAYS wiping local tokens, cache, and saved queries even if stored state
  /// is unreadable or revocation fails.
  Future<void> signOut({
    required InstallationRecord installation,
    Uri? baseUri,
    OAuthEndpoints? endpoints,
  }) async {
    _sessionEpoch++;
    _lastUnansweredRefreshAt = null;
    _lastUnansweredInstallationId = null;
    String? tokenToRevoke;
    try {
      final tokens = await _store.loadTokens(installation.id);
      tokenToRevoke = tokens?.refreshToken ?? tokens?.accessToken;
    } on Object {
      tokenToRevoke = null;
    }
    try {
      if (tokenToRevoke != null &&
          tokenToRevoke.isNotEmpty &&
          baseUri != null &&
          endpoints != null) {
        await _api.revokeToken(
          baseUri: baseUri,
          revocationPath: endpoints.revocationPath,
          clientId: endpoints.clientId,
          token: tokenToRevoke,
        );
      }
    } on Object {
      // Best-effort revocation; local wipe still proceeds unconditionally.
    } finally {
      await _store.wipeForSignOut(installation.id);
    }
  }
}
