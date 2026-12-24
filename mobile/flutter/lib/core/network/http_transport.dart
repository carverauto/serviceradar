import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cronet_http/cronet_http.dart';
import 'package:cupertino_http/cupertino_http.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Default byte cap for JSON/API responses (8 MiB).
const int defaultMaxResponseBytes = 8 * 1024 * 1024;

/// Byte cap for discovery responses (`/.well-known/serviceradar/mobile`, 1 MiB).
const int discoveryMaxResponseBytes = 1 * 1024 * 1024;

/// Byte cap for Apache Arrow IPC map layer responses (32 MiB).
const int arrowMaxResponseBytes = 32 * 1024 * 1024;

/// Maximum honored `Retry-After` delay (1 hour).
const Duration maxRetryAfter = Duration(hours: 1);

/// Default request timeout.
const Duration defaultRequestTimeout = Duration(seconds: 30);

enum MobileHttpErrorKind {
  offline('offline'),
  timeout('timeout'),
  untrustedCertificate('untrusted_certificate'),
  httpStatus('http_status'),
  responseTooLarge('response_too_large'),
  invalidResponse('invalid_response');

  const MobileHttpErrorKind(this.wireName);
  final String wireName;
}

/// Safe, sanitized HTTP error that never exposes raw server stack traces or
/// database internals to UI surfaces.
class MobileHttpException implements Exception {
  const MobileHttpException({
    required this.kind,
    this.statusCode,
    this.retryAfter,
    this.message,
    this.responseBody,
    this.responseHeaders = const {},
  });

  final MobileHttpErrorKind kind;
  final int? statusCode;
  final Duration? retryAfter;

  /// Safe, user-presentable message (never raw server/DB internals).
  final String? message;

  /// Retained only for internal API classifiers (e.g. 404 alert vs route checks
  /// and OAuth `invalid_grant` checks); never displayed directly.
  final String? responseBody;
  final Map<String, String> responseHeaders;

  String get userMessage =>
      message ??
      switch (kind) {
        MobileHttpErrorKind.offline => 'Unable to reach the server.',
        MobileHttpErrorKind.timeout => 'The server took too long to respond.',
        MobileHttpErrorKind.untrustedCertificate =>
          'The server certificate is not trusted by this device.',
        MobileHttpErrorKind.responseTooLarge =>
          'The server response exceeded the allowed size.',
        MobileHttpErrorKind.invalidResponse =>
          'The server returned an unexpected response.',
        MobileHttpErrorKind.httpStatus =>
          statusCode == 401
              ? 'Your session is no longer valid.'
              : statusCode == 403
              ? 'You do not have permission for this action.'
              : statusCode == 429
              ? 'Too many requests. Please try again later.'
              : 'The request failed (${statusCode ?? 'error'}).',
      };

  @override
  String toString() =>
      'MobileHttpException(${kind.wireName}'
      '${statusCode == null ? '' : ', status=$statusCode'})';
}

class MobileHttpRequest {
  MobileHttpRequest({
    required this.method,
    required this.uri,
    Map<String, String>? headers,
    this.body,
    this.maxResponseBytes = defaultMaxResponseBytes,
    this.timeout = defaultRequestTimeout,
  }) : headers = Map.unmodifiable(headers ?? const {});

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final Uint8List? body;
  final int maxResponseBytes;
  final Duration timeout;
}

class MobileHttpResponse {
  MobileHttpResponse({
    required this.statusCode,
    required Map<String, String> headers,
    required this.bodyBytes,
  }) : headers = Map.unmodifiable({
         for (final entry in headers.entries)
           entry.key.toLowerCase(): entry.value,
       });

  final int statusCode;

  /// Lower-cased HTTP response headers.
  final Map<String, String> headers;
  final Uint8List bodyBytes;

  String? header(String name) => headers[name.toLowerCase()];
  String? get contentType => header('content-type');
}

/// Abstract HTTP transport used by [ServiceRadarApi] and scenario tests.
abstract interface class MobileHttpClient {
  Future<MobileHttpResponse> send(MobileHttpRequest request);
  void close();
}

/// Parses an HTTP `Retry-After` header (delta-seconds or HTTP-date), clamping
/// the resulting delay to `[Duration.zero, maxRetryAfter]`.
Duration? parseRetryAfter(String? rawValue, {DateTime? now}) {
  if (rawValue == null) return null;
  final trimmed = rawValue.trim();
  if (trimmed.isEmpty) return null;

  final seconds = int.tryParse(trimmed);
  if (seconds != null) {
    if (seconds <= 0) return Duration.zero;
    final duration = Duration(seconds: seconds);
    return duration > maxRetryAfter ? maxRetryAfter : duration;
  }

  try {
    final target = HttpDate.parse(trimmed).toUtc();
    final reference = (now ?? DateTime.now()).toUtc();
    final delta = target.difference(reference);
    if (delta <= Duration.zero) return Duration.zero;
    return delta > maxRetryAfter ? maxRetryAfter : delta;
  } on FormatException {
    return null;
  } on HttpException {
    return null;
  }
}

final _nsErrorCodeRegex = RegExp(r'\bcode=(-?\d+)\b');

/// Classifies platform HTTP exceptions without ever leaking internal strings.
MobileHttpException classifyNetworkError(Object error) {
  if (error is MobileHttpException) return error;
  if (error is TimeoutException) {
    return const MobileHttpException(kind: MobileHttpErrorKind.timeout);
  }
  if (error is HandshakeException || error is TlsException) {
    return const MobileHttpException(
      kind: MobileHttpErrorKind.untrustedCertificate,
    );
  }
  if (error is NSErrorClientException) {
    final codeMatch = _nsErrorCodeRegex.firstMatch(error.toString());
    final code = codeMatch == null ? null : int.tryParse(codeMatch.group(1)!);
    // Apple NSURLErrorDomain TLS / certificate failures.
    if (code != null && code <= -1200 && code >= -1206) {
      return const MobileHttpException(
        kind: MobileHttpErrorKind.untrustedCertificate,
      );
    }
    if (code == -1001) {
      return const MobileHttpException(kind: MobileHttpErrorKind.timeout);
    }
    return const MobileHttpException(kind: MobileHttpErrorKind.offline);
  }
  if (error is NetworkException) {
    final internal = error.cronetInternalErrorCode;
    // Chromium net_error_list.h: ERR_CERT_* (-200..-299), ERR_SSL_* (-107, -113).
    if ((internal <= -200 && internal >= -299) ||
        internal == -107 ||
        internal == -113 ||
        internal == -126 ||
        internal == -148 ||
        internal == -149 ||
        internal == -150) {
      return const MobileHttpException(
        kind: MobileHttpErrorKind.untrustedCertificate,
      );
    }
    // Cronet ERROR_TIMED_OUT (4) or ERROR_CONNECTION_TIMED_OUT (6).
    if (error.errorCode == 4 || error.errorCode == 6) {
      return const MobileHttpException(kind: MobileHttpErrorKind.timeout);
    }
    return const MobileHttpException(kind: MobileHttpErrorKind.offline);
  }
  if (error is SocketException ||
      error is HttpException ||
      error is http.ClientException) {
    return const MobileHttpException(kind: MobileHttpErrorKind.offline);
  }
  return const MobileHttpException(kind: MobileHttpErrorKind.offline);
}

/// Wraps any `package:http` [http.Client] with strict streaming byte caps,
/// timeouts, and sanitized error classification.
class BoundedHttpClient implements MobileHttpClient {
  BoundedHttpClient(this._inner, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final http.Client _inner;
  final DateTime Function() _now;

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    try {
      final httpRequest = http.Request(request.method, request.uri);
      httpRequest.headers.addAll(request.headers);
      if (request.body != null) {
        httpRequest.bodyBytes = request.body!;
      }

      final streamed = await _inner.send(httpRequest).timeout(request.timeout);

      final declaredLength = streamed.contentLength;
      if (declaredLength != null && declaredLength > request.maxResponseBytes) {
        throw const MobileHttpException(
          kind: MobileHttpErrorKind.responseTooLarge,
        );
      }

      final builder = BytesBuilder(copy: false);
      var total = 0;
      await for (final chunk in streamed.stream.timeout(request.timeout)) {
        total += chunk.length;
        if (total > request.maxResponseBytes) {
          throw const MobileHttpException(
            kind: MobileHttpErrorKind.responseTooLarge,
          );
        }
        builder.add(chunk);
      }

      final response = MobileHttpResponse(
        statusCode: streamed.statusCode,
        headers: streamed.headers,
        bodyBytes: builder.takeBytes(),
      );

      if (response.statusCode == 429) {
        final retryAfter = parseRetryAfter(
          response.header('retry-after'),
          now: _now(),
        );
        if (retryAfter != null) {
          return MobileHttpResponse(
            statusCode: response.statusCode,
            headers: {
              ...response.headers,
              'x-serviceradar-retry-after-seconds': '${retryAfter.inSeconds}',
            },
            bodyBytes: response.bodyBytes,
          );
        }
      }
      return response;
    } on Object catch (error) {
      throw classifyNetworkError(error);
    }
  }

  @override
  void close() => _inner.close();
}

/// Creates the production [MobileHttpClient] using the platform's native TLS
/// stack so OS trust stores and user-installed CAs are honored automatically.
///
/// Never disables TLS verification or installs a permissive certificate
/// callback.
MobileHttpClient createPlatformHttpClient() {
  if (Platform.isIOS || Platform.isMacOS) {
    final config = URLSessionConfiguration.ephemeralSessionConfiguration()
      ..waitsForConnectivity = false;
    return BoundedHttpClient(CupertinoClient.fromSessionConfiguration(config));
  }
  if (Platform.isAndroid) {
    final engine = CronetEngine.build(
      cacheMode: CacheMode.memory,
      cacheMaxSize: 2 * 1024 * 1024,
      enableQuic: true,
    );
    return BoundedHttpClient(
      CronetClient.fromCronetEngine(engine, closeEngine: true),
    );
  }
  // Standard OS-verified client for desktop test/tool hosts.
  return BoundedHttpClient(IOClient(HttpClient()));
}
