import 'dart:convert';
import 'dart:typed_data';

import '../models/alert.dart';
import '../models/bootstrap.dart';
import '../models/dashboard.dart';
import '../models/discovery.dart';
import '../models/json_helpers.dart';
import '../models/panel_data.dart';
import '../models/srql_result.dart';
import 'http_transport.dart';

part 'serviceradar_api_dashboards.dart';

/// Raw Apache Arrow IPC response plus server metadata headers.
class LayerDataResponse {
  const LayerDataResponse({
    required this.bytes,
    required this.truncated,
    required this.unplaced,
  });

  final Uint8List bytes;
  final bool truncated;
  final int unplaced;
}

/// Token response returned by `POST /oauth/token`.
class TokenResponse {
  const TokenResponse({
    required this.accessToken,
    required this.refreshToken,
    required this.tokenType,
    required this.expiresInSeconds,
  });

  final String accessToken;
  final String? refreshToken;
  final String tokenType;
  final int expiresInSeconds;

  static TokenResponse? tryFromJson(Object? decoded) {
    final map = asJsonMap(decoded);
    if (map == null) return null;
    final accessToken = asString(map['access_token']);
    if (accessToken == null || accessToken.isEmpty) return null;
    return TokenResponse(
      accessToken: accessToken,
      refreshToken: asString(map['refresh_token']),
      tokenType: asString(map['token_type']) ?? 'Bearer',
      expiresInSeconds: asInt(map['expires_in']) ?? 3600,
    );
  }
}

/// Typed REST/SRQL client for a single ServiceRadar installation.
///
/// Honors an optional [requestGate] so a locked app sends zero network requests
/// and holds in-flight completions until unlock.
class ServiceRadarApi {
  ServiceRadarApi({
    required this.httpClient,
    this._requestGate,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final MobileHttpClient httpClient;
  final Future<T> Function<T>(Future<T> Function() action)? _requestGate;
  final DateTime Function() _now;

  /// Normalizes user-entered server addresses to an `https://` origin URI.
  ///
  /// Returns `null` for any explicit non-`https` scheme, including cleartext
  /// `http://`.
  static Uri? normalizeServerAddress(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final withScheme = trimmed.contains('://') ? trimmed : 'https://$trimmed';
    final uri = Uri.tryParse(withScheme);
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) return null;
    if (uri.scheme != 'https') return null;
    if (uri.userInfo.isNotEmpty) return null;
    final cleanPath = uri.path.endsWith('/')
        ? uri.path.substring(0, uri.path.length - 1)
        : uri.path;
    return Uri(
      scheme: 'https',
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: cleanPath,
    );
  }

  Future<MobileHttpResponse> _execute(MobileHttpRequest request) {
    final gate = _requestGate;
    if (gate == null) return httpClient.send(request);
    return gate(() => httpClient.send(request));
  }

  Uri _endpoint(Uri baseUri, String path, [Map<String, String>? query]) {
    final basePath = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    return Uri(
      scheme: baseUri.scheme,
      host: baseUri.host,
      port: baseUri.hasPort ? baseUri.port : null,
      path: '$basePath$path',
      queryParameters: (query == null || query.isEmpty) ? null : query,
    );
  }

  Map<String, String> _authHeaders(
    String? accessToken, {
    String? contentType,
    String accept = 'application/json',
  }) {
    return {
      'accept': accept,
      'content-type': ?contentType,
      if (accessToken != null && accessToken.isNotEmpty)
        'authorization': 'Bearer $accessToken',
    };
  }

  Object? _tryDecodeJson(Uint8List bytes) {
    try {
      return jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
  }

  void _throwForHttpStatus(MobileHttpResponse response) {
    final retryAfter = response.statusCode == 429
        ? parseRetryAfter(response.header('retry-after'), now: _now())
        : null;
    throw MobileHttpException(
      kind: MobileHttpErrorKind.httpStatus,
      statusCode: response.statusCode,
      retryAfter: retryAfter,
      responseBody: utf8.decode(response.bodyBytes, allowMalformed: true),
      responseHeaders: response.headers,
    );
  }

  /// `GET /.well-known/serviceradar/mobile` (capped at 1 MiB).
  Future<DiscoveryParseResult> discover(Uri baseUri) async {
    final response = await _execute(
      MobileHttpRequest(
        method: 'GET',
        uri: _endpoint(baseUri, '/.well-known/serviceradar/mobile'),
        headers: const {'accept': 'application/json'},
        maxResponseBytes: discoveryMaxResponseBytes,
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      return const DiscoveryParseFailure(ConnectionProblem.notServiceRadar);
    }
    final decoded = _tryDecodeJson(response.bodyBytes);
    if (decoded == null) {
      return const DiscoveryParseFailure(ConnectionProblem.notServiceRadar);
    }
    return DiscoveryInfo.parse(decoded);
  }

  /// `POST /oauth/token` with `grant_type=authorization_code`.
  Future<TokenResponse> exchangeAuthorizationCode({
    required Uri baseUri,
    required String tokenPath,
    required String clientId,
    required String redirectUri,
    required String code,
    required String codeVerifier,
    String? installationId,
    String? deviceName,
  }) {
    final form = <String, String>{
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': redirectUri,
      'client_id': clientId,
      'code_verifier': codeVerifier,
      if (installationId != null && installationId.isNotEmpty)
        'installation_id': installationId,
      if (deviceName != null && deviceName.isNotEmpty)
        'device_name': deviceName,
    };
    return _postTokenForm(baseUri, tokenPath, form);
  }

  /// `POST /oauth/token` with `grant_type=refresh_token`.
  Future<TokenResponse> refreshToken({
    required Uri baseUri,
    required String tokenPath,
    required String clientId,
    required String refreshToken,
  }) {
    return _postTokenForm(baseUri, tokenPath, {
      'grant_type': 'refresh_token',
      'refresh_token': refreshToken,
      'client_id': clientId,
    });
  }

  Future<TokenResponse> _postTokenForm(
    Uri baseUri,
    String tokenPath,
    Map<String, String> form,
  ) async {
    final body = form.entries
        .map(
          (e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    final response = await _execute(
      MobileHttpRequest(
        method: 'POST',
        uri: _endpoint(baseUri, tokenPath),
        headers: const {
          'accept': 'application/json',
          'content-type': 'application/x-www-form-urlencoded',
        },
        body: Uint8List.fromList(utf8.encode(body)),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
    final parsed = TokenResponse.tryFromJson(
      _tryDecodeJson(response.bodyBytes),
    );
    if (parsed == null) {
      throw const MobileHttpException(
        kind: MobileHttpErrorKind.invalidResponse,
      );
    }
    return parsed;
  }

  /// `POST /oauth/revoke` (best effort; callers always clear local state).
  Future<void> revokeToken({
    required Uri baseUri,
    required String revocationPath,
    required String clientId,
    required String token,
  }) async {
    final body =
        'token=${Uri.encodeQueryComponent(token)}'
        '&client_id=${Uri.encodeQueryComponent(clientId)}';
    final response = await _execute(
      MobileHttpRequest(
        method: 'POST',
        uri: _endpoint(baseUri, revocationPath),
        headers: const {
          'accept': 'application/json',
          'content-type': 'application/x-www-form-urlencoded',
        },
        body: Uint8List.fromList(utf8.encode(body)),
      ),
    );
    if (response.statusCode >= 400) {
      _throwForHttpStatus(response);
    }
  }

  /// `GET /api/mobile/v1/bootstrap`.
  Future<BootstrapInfo> getBootstrap({
    required Uri baseUri,
    required String accessToken,
  }) async {
    final response = await _execute(
      MobileHttpRequest(
        method: 'GET',
        uri: _endpoint(baseUri, '/api/mobile/v1/bootstrap'),
        headers: _authHeaders(accessToken),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
    final info = BootstrapInfo.tryFromJson(_tryDecodeJson(response.bodyBytes));
    if (info == null) {
      throw const MobileHttpException(
        kind: MobileHttpErrorKind.invalidResponse,
      );
    }
    return info;
  }

  String _snoozeDurationWireValue(Duration duration) {
    if (duration == const Duration(minutes: 15)) return '15m';
    if (duration == const Duration(hours: 1)) return '1h';
    if (duration == const Duration(hours: 4)) return '4h';
    if (duration == const Duration(hours: 24)) return '24h';
    throw ArgumentError.value(
      duration,
      'snoozeDuration',
      'Must be one of 15m, 1h, 4h, or 24h',
    );
  }

  /// `POST /api/mobile/v1/alerts/:id/{acknowledge,snooze,unsnooze,resolve}`.
  ///
  /// Distinguishes a missing mobile route (404 HTML / route error) from a
  /// deleted alert (404 JSON identifying the alert).
  Future<AlertActionResult> alertAction({
    required Uri baseUri,
    required String accessToken,
    required String alertId,
    required AlertActionType action,
    Duration? snoozeDuration,
    String? note,
  }) async {
    final bodyMap = <String, Object?>{
      if (action == AlertActionType.snooze && snoozeDuration != null)
        'duration': _snoozeDurationWireValue(snoozeDuration),
      if (action == AlertActionType.resolve && note != null && note.isNotEmpty)
        'note': note,
    };
    final response = await _execute(
      MobileHttpRequest(
        method: 'POST',
        uri: _endpoint(
          baseUri,
          '/api/mobile/v1/alerts/${Uri.encodeComponent(alertId)}/${action.pathSegment}',
        ),
        headers: _authHeaders(accessToken, contentType: 'application/json'),
        body: Uint8List.fromList(utf8.encode(jsonEncode(bodyMap))),
      ),
    );
    if (response.statusCode == 404) {
      final decoded = _tryDecodeJson(response.bodyBytes);
      final bodyText = utf8.decode(response.bodyBytes, allowMalformed: true);
      return AlertActionNotFound(
        classifyAlert404(
          body: bodyText,
          contentType: response.contentType,
          decodedJson: decoded,
        ),
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
    final map = asJsonMap(_tryDecodeJson(response.bodyBytes));
    final alertMap = asJsonMap(map?['alert']);
    if (map == null || alertMap == null) {
      throw const MobileHttpException(
        kind: MobileHttpErrorKind.invalidResponse,
      );
    }
    return AlertActionApplied(
      alert: AlertRecord.fromJson(alertMap),
      applied: asBool(map['applied']) ?? true,
    );
  }

  /// `POST /api/query` (SRQL).
  Future<SrqlResult> runSrqlQuery({
    required Uri baseUri,
    required String accessToken,
    required String query,
    String? cursor,
    int? limit,
  }) async {
    final payload = jsonEncode({
      'query': query,
      if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      'limit': ?limit,
    });
    final response = await _execute(
      MobileHttpRequest(
        method: 'POST',
        uri: _endpoint(baseUri, '/api/query'),
        headers: _authHeaders(accessToken, contentType: 'application/json'),
        body: Uint8List.fromList(utf8.encode(payload)),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
    final map = asJsonMap(_tryDecodeJson(response.bodyBytes));
    if (map == null) {
      throw const MobileHttpException(
        kind: MobileHttpErrorKind.invalidResponse,
      );
    }
    return SrqlResult.fromJson(map);
  }

  /// Follows SRQL cursor pages up to [maxPages] and deduplicates rows by [keyOf].
  Future<List<Map<String, Object?>>> queryAllPages({
    required Uri baseUri,
    required String accessToken,
    required String query,
    required String Function(Map<String, Object?> row) keyOf,
    int maxPages = 5,
    int? limit,
  }) async {
    final accumulated = <Map<String, Object?>>[];
    String? cursor;
    final seenCursors = <String>{};
    for (var page = 0; page < maxPages; page++) {
      final result = await runSrqlQuery(
        baseUri: baseUri,
        accessToken: accessToken,
        query: query,
        cursor: cursor,
        limit: limit,
      );
      accumulated.addAll(result.results);
      final next = result.pagination.nextCursor;
      if (next == null || next.isEmpty || !seenCursors.add(next)) break;
      cursor = next;
    }
    return SrqlResult.deduplicate(accumulated, keyOf: keyOf);
  }

  /// `GET /api/srql/catalog`.
  Future<SrqlCatalog> getSrqlCatalog({
    required Uri baseUri,
    required String accessToken,
  }) async {
    final response = await _execute(
      MobileHttpRequest(
        method: 'GET',
        uri: _endpoint(baseUri, '/api/srql/catalog'),
        headers: _authHeaders(accessToken),
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _throwForHttpStatus(response);
    }
    final decoded = _tryDecodeJson(response.bodyBytes);
    if (decoded == null) {
      throw const MobileHttpException(
        kind: MobileHttpErrorKind.invalidResponse,
      );
    }
    return SrqlCatalog.fromJson(decoded);
  }
}
