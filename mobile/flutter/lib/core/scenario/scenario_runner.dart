import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../auth/app_lock.dart';
import '../auth/oauth_session.dart';
import '../network/http_transport.dart';
import '../storage/installation_store.dart';
import 'app_session.dart';

part 'scenario_fakes.dart';

class ScenarioFailure implements Exception {
  const ScenarioFailure(this.scenarioName, this.message);
  final String scenarioName;
  final String message;

  @override
  String toString() => 'Scenario "$scenarioName" failed: $message';
}

const _allowedTopKeys = {'about', 'after', 'steps'};
const _allowedDoParams = {
  'start': <String>{},
  'restart': <String>{},
  'connect': {'address'},
  'sign_in': {'browser', 'seconds'},
  'retry': <String>{},
  'refresh': <String>{},
  'open_folder': {'folder'},
  'load_more': <String>{},
  'open_dashboard': {'dashboard', 'folder'},
  'set_variable': {'name', 'value'},
  'sign_out': <String>{},
  'lock_after': {'seconds'},
  'leave': {'seconds'},
  'unlock': <String>{},
};
const _allowedExpectKeys = {
  'screen',
  'address',
  'problem',
  'notice',
  'installations',
  'signed_in',
  'pages',
  'more',
  'variables',
  'panels',
  'locked',
  'sent',
};
const _allowedAnswerKeys = {
  'file',
  'json',
  'text',
  'failure',
  'status',
  'leave',
};

/// Replays shared JSON scenarios from `contracts/mobile/scenarios/` against the
/// real [AppSession], [OAuthSessionManager], [AppLockController], and
/// [ServiceRadarApi].
class ScenarioRunner {
  ScenarioRunner({required this.contractsDir});

  final Directory contractsDir;

  Future<void> runFile(String scenarioFileName) async {
    final clock = FakeClock();
    final store = InstallationStore(InMemoryKeyValueStore());
    final browser = _FakeBrowser(clock);
    final appLock = AppLockController(
      authProvider: _AlwaysPassAuthProvider(),
      clock: clock,
    );
    final http = _ScriptedHttpClient(
      clock: clock,
      onLeave: (seconds) =>
          appLock.onForeground(clock.now(), Duration(seconds: seconds)),
    );
    final session = AppSession(
      httpClient: http,
      store: store,
      browser: browser,
      appLock: appLock,
      clock: clock,
    );

    final steps = _loadScenarioSteps(scenarioFileName);
    if (steps.isEmpty || !(steps.last).containsKey('expect')) {
      throw ScenarioFailure(
        scenarioFileName,
        'Scenario must end with an expect step',
      );
    }

    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      if (step.containsKey('answers')) {
        if (step.length != 1) {
          throw ScenarioFailure(
            scenarioFileName,
            'Unexpected keys on answers step $i: ${step.keys}',
          );
        }
        final rawAnswers = step['answers'] as Map<String, Object?>;
        for (final entry in rawAnswers.entries) {
          http.answers[entry.key] = _parseAnswer(
            scenarioFileName,
            entry.value as Map<String, Object?>,
          );
        }
      } else if (step.containsKey('do')) {
        await _executeDo(scenarioFileName, step, session, browser, clock);
      } else if (step.containsKey('expect')) {
        if (step.length != 1) {
          throw ScenarioFailure(
            scenarioFileName,
            'Unexpected keys on expect step $i: ${step.keys}',
          );
        }
        _assertExpect(
          scenarioFileName,
          i,
          step['expect'] as Map<String, Object?>,
          session,
          http,
        );
      } else {
        throw ScenarioFailure(
          scenarioFileName,
          'Unknown step keys at step $i: ${step.keys}',
        );
      }
    }
  }

  List<Map<String, Object?>> _loadScenarioSteps(
    String fileName, [
    Set<String>? stack,
  ]) {
    final visited = stack ?? <String>{};
    if (!visited.add(fileName)) {
      throw ScenarioFailure(fileName, 'Cycle in "after" chain');
    }
    final file = File('${contractsDir.path}/scenarios/$fileName');
    if (!file.existsSync()) {
      throw ScenarioFailure(fileName, 'Missing scenario file: ${file.path}');
    }
    final decoded = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    for (final key in decoded.keys) {
      if (!_allowedTopKeys.contains(key)) {
        throw ScenarioFailure(fileName, 'Unknown top-level key "$key"');
      }
    }
    final result = <Map<String, Object?>>[];
    final after = decoded['after'] as String?;
    if (after != null) {
      result.addAll(_loadScenarioSteps(after, visited));
    }
    final rawSteps = decoded['steps'] as List<Object?>;
    for (final s in rawSteps) {
      result.add(s as Map<String, Object?>);
    }
    return result;
  }

  _ScenarioAnswer _parseAnswer(String scenarioName, Map<String, Object?> raw) {
    for (final key in raw.keys) {
      if (!_allowedAnswerKeys.contains(key)) {
        throw ScenarioFailure(scenarioName, 'Unknown answer key "$key"');
      }
    }
    final status = (raw['status'] as int?) ?? 200;
    final leave = raw['leave'] as int?;
    if (raw.containsKey('failure')) {
      return _ScenarioAnswer(
        status: status,
        failure: raw['failure'] as String,
        leaveSeconds: leave,
      );
    }
    if (raw.containsKey('file')) {
      final rel = raw['file'] as String;
      final file = File('${contractsDir.path}/$rel');
      if (!file.existsSync()) {
        throw ScenarioFailure(scenarioName, 'Missing contract file: $rel');
      }
      final bytes = file.readAsBytesSync();
      final ct = rel.endsWith('.arrow')
          ? 'application/vnd.apache.arrow.file'
          : 'application/json';
      return _ScenarioAnswer(
        status: status,
        bodyBytes: bytes,
        leaveSeconds: leave,
        contentType: ct,
      );
    }
    if (raw.containsKey('json')) {
      return _ScenarioAnswer(
        status: status,
        bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(raw['json']))),
        leaveSeconds: leave,
        contentType: 'application/json',
      );
    }
    if (raw.containsKey('text')) {
      return _ScenarioAnswer(
        status: status,
        bodyBytes: Uint8List.fromList(utf8.encode(raw['text'] as String)),
        leaveSeconds: leave,
        contentType: 'text/html',
      );
    }
    throw ScenarioFailure(scenarioName, 'Answer missing payload/failure');
  }

  Future<void> _executeDo(
    String scenarioName,
    Map<String, Object?> step,
    AppSession session,
    _FakeBrowser browser,
    FakeClock clock,
  ) async {
    final action = step['do'] as String;
    final allowedParams = _allowedDoParams[action];
    if (allowedParams == null) {
      throw ScenarioFailure(scenarioName, 'Unknown do action "$action"');
    }
    for (final key in step.keys) {
      if (key != 'do' && !allowedParams.contains(key)) {
        throw ScenarioFailure(
          scenarioName,
          'Unknown parameter "$key" for do action "$action"',
        );
      }
    }
    switch (action) {
      case 'start':
        await session.start();
      case 'restart':
        await session.restart();
      case 'connect':
        await session.connect(step['address'] as String);
      case 'sign_in':
        browser.nextBehavior = step['browser'] as String;
        browser.nextSeconds = step['seconds'] as int?;
        await session.signIn(browserLeaveSeconds: step['seconds'] as int?);
      case 'retry':
        await session.retry();
      case 'refresh':
        await session.refresh();
      case 'open_folder':
        await session.openFolder(step['folder'] as String);
      case 'load_more':
        await session.loadMore();
      case 'open_dashboard':
        await session.openDashboard(
          dashboardId: step['dashboard'] as String,
          folder: step['folder'] as String?,
        );
      case 'set_variable':
        await session.setVariable(
          step['name'] as String,
          step['value'] as String,
        );
      case 'sign_out':
        await session.signOut();
      case 'lock_after':
        await session.setLockAfter(step['seconds'] as int?);
      case 'leave':
        final seconds = step['seconds'] as int;
        clock.advance(Duration(seconds: seconds));
        await session.leave(seconds);
      case 'unlock':
        await session.unlock();
    }
  }

  void _assertExpect(
    String scenarioName,
    int stepIndex,
    Map<String, Object?> expectMap,
    AppSession session,
    _ScriptedHttpClient http,
  ) {
    Never fail(String msg) =>
        throw ScenarioFailure(scenarioName, 'step $stepIndex: $msg');

    for (final key in expectMap.keys) {
      if (!_allowedExpectKeys.contains(key)) {
        fail('unknown expect key "$key"');
      }
    }

    if (expectMap.containsKey('screen') &&
        session.screen != expectMap['screen']) {
      fail('screen expected ${expectMap['screen']}, got ${session.screen}');
    }
    if (expectMap.containsKey('address') &&
        session.address != expectMap['address']) {
      fail('address expected ${expectMap['address']}, got ${session.address}');
    }
    if (expectMap.containsKey('problem') &&
        session.problem != expectMap['problem']) {
      fail('problem expected ${expectMap['problem']}, got ${session.problem}');
    }
    if (expectMap.containsKey('notice') &&
        session.notice != expectMap['notice']) {
      fail('notice expected ${expectMap['notice']}, got ${session.notice}');
    }
    if (expectMap.containsKey('locked') &&
        session.locked != expectMap['locked']) {
      fail('locked expected ${expectMap['locked']}, got ${session.locked}');
    }
    if (expectMap.containsKey('signed_in') &&
        session.signedIn != expectMap['signed_in']) {
      fail(
        'signed_in expected ${expectMap['signed_in']}, got ${session.signedIn}',
      );
    }
    if (expectMap.containsKey('more') && session.more != expectMap['more']) {
      fail('more expected ${expectMap['more']}, got ${session.more}');
    }
    if (expectMap.containsKey('installations')) {
      final expected = (expectMap['installations'] as List<Object?>)
          .cast<String>();
      final actual = session.visibleInstallations;
      if (!_deepEquals(actual, expected)) {
        fail('installations expected $expected, got $actual');
      }
    }
    if (expectMap.containsKey('pages')) {
      final expected = expectMap['pages'];
      if (!_deepEquals(session.pages, expected)) {
        fail('pages expected $expected, got ${session.pages}');
      }
    }
    if (expectMap.containsKey('variables')) {
      final expected = expectMap['variables'];
      if (!_deepEquals(session.variables, expected)) {
        fail('variables expected $expected, got ${session.variables}');
      }
    }
    if (expectMap.containsKey('panels')) {
      final expectedPanels = expectMap['panels'] as Map<String, Object?>;
      for (final entry in expectedPanels.entries) {
        final actual = session.panels[entry.key];
        if (actual == null) {
          fail('missing panel ${entry.key}');
        }
        final exp = entry.value as Map<String, Object?>;
        if (exp.containsKey('text') && actual.text != exp['text']) {
          fail(
            'panel ${entry.key} text expected ${exp['text']}, got ${actual.text}',
          );
        }
        if (exp.containsKey('error') && actual.error != exp['error']) {
          fail(
            'panel ${entry.key} error expected ${exp['error']}, got ${actual.error}',
          );
        }
        if (exp.containsKey('message') && actual.message != exp['message']) {
          fail(
            'panel ${entry.key} message expected ${exp['message']}, got ${actual.message}',
          );
        }
        if (exp.containsKey('layers') &&
            !_deepEquals(actual.layers, exp['layers'])) {
          fail(
            'panel ${entry.key} layers expected ${exp['layers']}, got ${actual.layers}',
          );
        }
        if (exp.containsKey('notes') &&
            !_deepEquals(actual.notes, exp['notes'])) {
          fail(
            'panel ${entry.key} notes expected ${exp['notes']}, got ${actual.notes}',
          );
        }
      }
    }
    final actualSent = List<_RecordedRequest>.of(http.sentSinceExpect);
    http.sentSinceExpect.clear();
    if (expectMap.containsKey('sent')) {
      final expectedSent = (expectMap['sent'] as List<Object?>)
          .cast<Map<String, Object?>>();
      _assertSentMatches(fail, expectedSent, actualSent);
    }
  }

  void _assertSentMatches(
    void Function(String) fail,
    List<Map<String, Object?>> expected,
    List<_RecordedRequest> actual,
  ) {
    if (expected.length != actual.length) {
      fail(
        'sent count mismatch: expected ${expected.length} ($expected), '
        'got ${actual.length} ($actual)',
      );
    }
    final remaining = List<_RecordedRequest>.of(actual);
    for (final exp in expected) {
      final matchIdx = remaining.indexWhere((req) => _requestMatches(exp, req));
      if (matchIdx < 0) {
        fail('missing expected request $exp in actual $remaining');
      }
      remaining.removeAt(matchIdx);
    }
  }

  bool _requestMatches(Map<String, Object?> exp, _RecordedRequest req) {
    if (exp['request'] != req.key) return false;
    if (exp.containsKey('query')) {
      final q = exp['query'] as Map<String, Object?>;
      if (!_deepEquals(req.query, q)) return false;
    }
    if (exp.containsKey('form')) {
      final expectedForm = exp['form'] as Map<String, Object?>;
      final actualForm = req.form;
      if (actualForm == null) return false;
      for (final entry in expectedForm.entries) {
        if (actualForm[entry.key] != entry.value) return false;
      }
    }
    if (exp.containsKey('json')) {
      if (!_deepEquals(req.json, exp['json'])) return false;
    }
    return true;
  }

  bool _deepEquals(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a == b) return true;
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final key in a.keys) {
        if (!b.containsKey(key) || !_deepEquals(a[key], b[key])) return false;
      }
      return true;
    }
    return false;
  }
}
