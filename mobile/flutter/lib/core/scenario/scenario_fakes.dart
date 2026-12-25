part of 'scenario_runner.dart';

/// Deterministic clock for scenario replay, starting at `2026-06-12T12:00:00Z`.
class FakeClock implements Clock {
  FakeClock([DateTime? initial])
    : _now = (initial ?? DateTime.utc(2026, 6, 12, 12)).toUtc();

  DateTime _now;

  @override
  DateTime now() => _now;

  void advance(Duration delta) {
    _now = _now.add(delta);
  }
}

class _AlwaysPassAuthProvider implements DeviceAuthProvider {
  @override
  Future<bool> authenticate({required String reason}) async => true;
}

class _FakeBrowser implements OAuthBrowserLauncher {
  int _nextCode = 1;
  String nextBehavior = 'approve';
  int? nextSeconds;
  final FakeClock _clock;

  _FakeBrowser(this._clock);

  @override
  Future<BrowserAuthResult> authorize(Uri authorizationUri) async {
    if (nextSeconds != null && nextSeconds! > 0) {
      _clock.advance(Duration(seconds: nextSeconds!));
    }
    final state = authorizationUri.queryParameters['state'] ?? '';
    return switch (nextBehavior) {
      'approve' => BrowserAuthApproved(
        code: 'code-${_nextCode++}',
        state: state,
      ),
      'refuse' => const BrowserAuthRefused(),
      'close' => const BrowserAuthClosed(),
      _ => throw FormatException('Unknown browser action: $nextBehavior'),
    };
  }
}

class _RecordedRequest {
  const _RecordedRequest({
    required this.method,
    required this.path,
    required this.query,
    required this.form,
    required this.json,
  });

  final String method;
  final String path;
  final Map<String, String> query;
  final Map<String, String>? form;
  final Object? json;

  String get key => '$method $path';

  @override
  String toString() => '$key query=$query form=$form json=$json';
}

class _ScenarioAnswer {
  const _ScenarioAnswer({
    required this.status,
    this.bodyBytes,
    this.failure,
    this.leaveSeconds,
    this.contentType = 'application/json',
  });

  final int status;
  final Uint8List? bodyBytes;
  final String? failure;
  final int? leaveSeconds;
  final String contentType;
}

class _ScriptedHttpClient implements MobileHttpClient {
  _ScriptedHttpClient({required this.clock, required this.onLeave});

  final FakeClock clock;
  final void Function(int seconds) onLeave;
  final Map<String, _ScenarioAnswer> answers = {};
  final List<_RecordedRequest> sentSinceExpect = [];

  @override
  Future<MobileHttpResponse> send(MobileHttpRequest request) async {
    final key = '${request.method} ${request.uri.path}';
    Map<String, String>? form;
    Object? jsonBody;
    final body = request.body;
    final contentType = request.headers['content-type'] ?? '';
    if (body != null && body.isNotEmpty) {
      final text = utf8.decode(body);
      if (contentType.contains('x-www-form-urlencoded')) {
        form = Uri.splitQueryString(text);
      } else if (contentType.contains('json')) {
        jsonBody = jsonDecode(text);
      }
    }

    sentSinceExpect.add(
      _RecordedRequest(
        method: request.method,
        path: request.uri.path,
        query: Map.unmodifiable(request.uri.queryParameters),
        form: form == null ? null : Map.unmodifiable(form),
        json: jsonBody,
      ),
    );

    final answer = answers[key];
    if (answer == null) {
      throw StateError('No scripted answer for "$key"');
    }
    if (answer.leaveSeconds != null) {
      clock.advance(Duration(seconds: answer.leaveSeconds!));
      onLeave(answer.leaveSeconds!);
    }
    if (answer.failure != null) {
      throw switch (answer.failure) {
        'offline' => const MobileHttpException(
          kind: MobileHttpErrorKind.offline,
        ),
        'untrusted_certificate' => const MobileHttpException(
          kind: MobileHttpErrorKind.untrustedCertificate,
        ),
        'timeout' => const MobileHttpException(
          kind: MobileHttpErrorKind.timeout,
        ),
        final other => FormatException('Unknown failure kind: $other'),
      };
    }
    return MobileHttpResponse(
      statusCode: answer.status,
      headers: {'content-type': answer.contentType},
      bodyBytes: answer.bodyBytes ?? Uint8List(0),
    );
  }

  @override
  void close() {}
}
