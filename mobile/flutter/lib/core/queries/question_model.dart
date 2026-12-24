/// Deterministic no-SRQL sentence question engine supporting:
/// `logs`, `alerts`, `cameras`, `ports`, `devices`, `events`, and `agents`.
///
/// Supports round-trip SRQL generation, preserving unknown clauses as
/// `"N more condition(s)"`, view modes (`list`, `group`, `time`), and one-tap
/// relaxation when a query returns zero results.
library;

import 'query_builder.dart';

part 'question_codec.dart';

enum QuestionKind {
  logs('logs', 'in:logs'),
  alerts('alerts', 'in:alerts'),
  cameras('cameras', 'in:camera_sources'),
  ports('ports', 'in:interfaces'),
  devices('devices', 'in:devices'),
  events('events', 'in:events'),
  agents('agents', 'in:agents');

  const QuestionKind(this.wireName, this.sourceClause);
  final String wireName;
  final String sourceClause;

  static QuestionKind? fromSource(String source) {
    for (final k in values) {
      if (k.sourceClause == source) return k;
    }
    return null;
  }
}

enum QuestionViewMode { list, group, time }

class QuestionView {
  const QuestionView._(this.mode, this.value);

  const QuestionView.list() : this._(QuestionViewMode.list, null);
  const QuestionView.group(String by) : this._(QuestionViewMode.group, by);
  const QuestionView.time(String bucket)
    : this._(QuestionViewMode.time, bucket);

  final QuestionViewMode mode;
  final String? value;

  @override
  bool operator ==(Object other) =>
      other is QuestionView && other.mode == mode && other.value == value;

  @override
  int get hashCode => Object.hash(mode, value);
}

class QuestionCondition {
  const QuestionCondition({required this.values, this.negated = false});

  final List<String> values;
  final bool negated;

  @override
  bool operator ==(Object other) {
    if (other is! QuestionCondition || other.negated != negated) return false;
    if (other.values.length != values.length) return false;
    for (var i = 0; i < values.length; i++) {
      if (other.values[i] != values[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(negated, Object.hashAll(values));
}

class RelaxationOption {
  const RelaxationOption({required this.label, required this.question});
  final String label;
  final SentenceQuestion question;
}

class SentenceQuestion {
  SentenceQuestion({
    required this.kind,
    Map<String, QuestionCondition> conditions = const {},
    this.time,
    this.view = const QuestionView.list(),
    List<String> extra = const [],
    this.sort,
  }) : conditions = Map.unmodifiable(conditions),
       extra = List.unmodifiable(extra);

  final QuestionKind kind;
  final Map<String, QuestionCondition> conditions;
  final String? time;
  final QuestionView view;

  /// Unrecognized SRQL clauses preserved verbatim across round-trips.
  final List<String> extra;
  final String? sort;

  SentenceQuestion copyWith({
    QuestionKind? kind,
    Map<String, QuestionCondition>? conditions,
    String? time,
    bool clearTime = false,
    QuestionView? view,
    List<String>? extra,
    String? sort,
    bool clearSort = false,
  }) {
    return SentenceQuestion(
      kind: kind ?? this.kind,
      conditions: conditions ?? this.conditions,
      time: clearTime ? null : (time ?? this.time),
      view: view ?? this.view,
      extra: extra ?? this.extra,
      sort: clearSort ? null : (sort ?? this.sort),
    );
  }

  /// Renders this question back into deterministic SRQL.
  String toSrql() {
    final parts = <String>[kind.sourceClause];
    if (kind == QuestionKind.ports) {
      parts.add('latest:true');
    }
    for (final entry in conditions.entries) {
      parts.addAll(_renderCondition(kind, entry.key, entry.value));
    }
    parts.addAll(extra);
    if (time != null && time!.isNotEmpty) {
      parts.add(time!);
    }
    switch (view.mode) {
      case QuestionViewMode.list:
        final sortClause = sort ?? _defaultSort(kind);
        if (sortClause.isNotEmpty) {
          parts.add(sortClause);
        }
      case QuestionViewMode.group:
        parts.add(_renderGroupStats(kind, view.value!));
      case QuestionViewMode.time:
        parts.add(_renderTimeStats(kind, view.value!));
    }
    return parts.join(' ');
  }

  /// Renders the human-readable sentence without exposing SRQL syntax.
  String describe({Map<String, String> names = const {}, DateTime? now}) {
    final buffer = StringBuffer(_subjectPhrase(names));
    final timeLabel = _describeTime(time, now);
    if (timeLabel != null) {
      buffer.write(', $timeLabel');
    }
    if (view.mode == QuestionViewMode.group) {
      buffer.write(', by ${view.value}');
    } else if (view.mode == QuestionViewMode.time) {
      final bucketLabel = view.value == '1h' ? 'hour' : view.value;
      buffer.write(', by $bucketLabel');
    }
    if (extra.isNotEmpty) {
      final n = extra.length;
      buffer.write(', $n more condition${n == 1 ? '' : 's'}');
    }
    return buffer.toString();
  }

  /// Suggests one-tap relaxations when a question yields zero results.
  List<RelaxationOption> relax() {
    final options = <RelaxationOption>[];
    if (conditions.containsKey('text')) {
      final next = Map<String, QuestionCondition>.of(conditions)
        ..remove('text');
      options.add(
        RelaxationOption(
          label: 'Remove text filter',
          question: copyWith(conditions: next),
        ),
      );
    }
    final widened = _widenTime(time);
    if (widened != null) {
      options.add(
        RelaxationOption(
          label: 'Expand time range',
          question: copyWith(time: widened),
        ),
      );
    } else if (time != null) {
      options.add(
        RelaxationOption(
          label: 'Search any time',
          question: copyWith(clearTime: true),
        ),
      );
    }
    for (final key in conditions.keys) {
      if (key == 'text') continue;
      final next = Map<String, QuestionCondition>.of(conditions)..remove(key);
      options.add(
        RelaxationOption(
          label: 'Remove $key filter',
          question: copyWith(conditions: next),
        ),
      );
    }
    if (extra.isNotEmpty) {
      options.add(
        RelaxationOption(
          label: 'Remove extra condition${extra.length == 1 ? '' : 's'}',
          question: copyWith(extra: const []),
        ),
      );
    }
    return List.unmodifiable(options);
  }

  /// Parses an SRQL string into a [SentenceQuestion], or returns `null` when
  /// the query cannot be represented safely as a sentence question.
  static SentenceQuestion? parse(String srql) {
    final tokens = _tokenize(srql.trim());
    if (tokens.isEmpty) return null;

    QuestionKind? kind;
    final conditions = <String, QuestionCondition>{};
    final extra = <String>[];
    String? time;
    String? sort;
    QuestionView view = const QuestionView.list();
    var sawStats = false;
    var hasSeverityMatchAny = false;

    for (final token in tokens) {
      if (token.startsWith('in:')) {
        if (kind != null) return null; // Multiple sources unsupported.
        kind = QuestionKind.fromSource(token);
        if (kind == null) return null;
        continue;
      }
      if (token.startsWith('limit:') ||
          token.startsWith('bucket:') ||
          token.startsWith('agg:')) {
        return null;
      }
      if (token == 'severity_match:any') {
        hasSeverityMatchAny = true;
        continue;
      }
      if (token.startsWith('severity_number:')) {
        if (kind == QuestionKind.logs) continue;
        extra.add(token);
        continue;
      }
      if (token.startsWith('time:')) {
        time = token; // Last time clause wins.
        continue;
      }
      if (token.startsWith('sort:')) {
        sort = token;
        continue;
      }
      if (token.startsWith('stats:')) {
        sawStats = true;
        final parsedView = _parseStatsView(token);
        if (parsedView == null) return null;
        view = parsedView;
        continue;
      }
      if (kind == null) return null;
      if (kind == QuestionKind.ports && token == 'latest:true') continue;

      final handled = _consumeClause(kind, token, conditions);
      if (!handled) {
        if (kind == QuestionKind.ports && token.startsWith('if_oper_status:')) {
          return null;
        }
        extra.add(token);
      }
    }

    if (kind == null) return null;
    if (kind == QuestionKind.logs &&
        conditions.containsKey('level') &&
        !hasSeverityMatchAny) {
      // Keep non-canonical severity filters as extra rather than misreading.
      return null;
    }
    if (kind == QuestionKind.ports) {
      // Ports requires admin+oper together for "down".
      final rawAdmin = conditions['_if_admin'];
      final rawOper = conditions['_if_oper'];
      final mutable = Map<String, QuestionCondition>.of(conditions)
        ..remove('_if_admin')
        ..remove('_if_oper');
      if (rawAdmin != null && rawOper != null) {
        if (rawAdmin.values.contains('1') && rawOper.values.contains('2')) {
          mutable['state'] = const QuestionCondition(values: ['down']);
        } else {
          return null;
        }
      } else if (rawOper != null) {
        if (rawOper.values.contains('1')) {
          mutable['state'] = const QuestionCondition(values: ['up']);
        } else {
          return null;
        }
      } else if (rawAdmin != null) {
        return null;
      }
      return SentenceQuestion(
        kind: kind,
        conditions: mutable,
        time: time,
        view: view,
        extra: extra,
        sort: sawStats ? null : sort,
      );
    }

    if (kind == QuestionKind.cameras) {
      final avail = conditions['_cam_avail'];
      final notAvail = conditions['_cam_not_avail'];
      final mutable = Map<String, QuestionCondition>.of(conditions)
        ..remove('_cam_avail')
        ..remove('_cam_not_avail');
      if (avail != null) {
        mutable['state'] = const QuestionCondition(values: ['online']);
      } else if (notAvail != null) {
        mutable['state'] = const QuestionCondition(values: ['offline']);
      }
      return SentenceQuestion(
        kind: kind,
        conditions: mutable,
        time: time,
        view: view,
        extra: extra,
        sort: sawStats ? null : sort,
      );
    }

    return SentenceQuestion(
      kind: kind,
      conditions: conditions,
      time: time,
      view: view,
      extra: extra,
      sort: sawStats ? null : sort,
    );
  }

  String _subjectPhrase(Map<String, String> names) {
    final buf = StringBuffer();
    switch (kind) {
      case QuestionKind.logs:
        final level = conditions['level'];
        buf.write(switch (level?.values.firstOrNull) {
          'error' => 'Errors',
          'warning' => 'Warnings',
          'info' => 'Info lines',
          _ => 'Log lines',
        });
        _appendDevice(buf, 'from', names);
        final text = conditions['text'];
        if (text != null && text.values.isNotEmpty) {
          buf.write(text.negated ? ' without ' : ' with ');
          buf.write(text.values.first);
        }
        final trace = conditions['trace'];
        if (trace != null) buf.write(' of one trace');
      case QuestionKind.alerts:
        final sev = conditions['severity'];
        if (sev != null && sev.values.isNotEmpty) {
          buf.write('${_joinTitle(sev.values, ' or ')} alerts');
        } else {
          buf.write('Alerts');
        }
        final state = conditions['state'];
        if (state != null && state.values.isNotEmpty) {
          final words = state.values.map(
            (v) => v == 'open' ? 'not acknowledged' : v,
          );
          buf.write(' ${words.join(' or ')}');
        }
        _appendDevice(buf, 'about', names);
      case QuestionKind.cameras:
        buf.write('Cameras');
        final state = conditions['state'];
        if (state != null && state.values.isNotEmpty) {
          buf.write(
            state.values.first == 'offline' ? ' not online' : ' online',
          );
        }
        final site = conditions['site'];
        if (site != null && site.values.isNotEmpty) {
          buf.write(site.negated ? ' not at ' : ' at ');
          buf.write(site.values.join(' or '));
        }
        final maker = conditions['maker'];
        if (maker != null && maker.values.isNotEmpty) {
          buf.write(' made by ${maker.values.join(' or ')}');
        }
      case QuestionKind.ports:
        buf.write('Ports');
        final state = conditions['state'];
        if (state?.values.firstOrNull == 'down') {
          buf.write(' down that should be up');
        } else if (state?.values.firstOrNull == 'up') {
          buf.write(' up');
        }
        _appendDevice(buf, 'on', names);
      case QuestionKind.devices:
        buf.write('Devices');
        final state = conditions['state'];
        if (state != null && state.values.isNotEmpty) {
          buf.write(' ${state.values.first}');
        }
        final added = conditions['added'];
        if (added?.values.firstOrNull == 'week') {
          buf.write(' added in the last 7 days');
        }
        final site = conditions['site'];
        if (site != null && site.values.isNotEmpty) {
          buf.write(' at ${site.values.join(' or ')}');
        }
        final text = conditions['text'];
        if (text != null && text.values.isNotEmpty) {
          buf.write(' with ${text.values.first}');
        }
      case QuestionKind.events:
        buf.write('Events');
        final sev = conditions['severity'];
        if (sev?.values.firstOrNull == 'high') {
          buf.write(' rated high and above');
        }
        _appendDevice(buf, 'from', names);
      case QuestionKind.agents:
        buf.write('Agents');
        final state = conditions['state'];
        if (state?.values.firstOrNull == 'offline') {
          buf.write(' not connected');
        }
    }
    return buf.toString();
  }

  void _appendDevice(StringBuffer buf, String prep, Map<String, String> names) {
    final device = conditions['device'];
    if (device == null || device.values.isEmpty) return;
    buf.write(' $prep ');
    final resolved = device.values.map((id) => names[id]).whereType<String>();
    if (resolved.isEmpty) {
      buf.write(
        device.values.length == 1
            ? 'one device'
            : '${device.values.length} devices',
      );
      return;
    }
    final first = resolved.first;
    final list = resolved.toList();
    if (list.length == 1) {
      buf.write(first);
    } else if (list.length == 2) {
      buf.write('${list[0]} or ${list[1]}');
    } else {
      buf.write('$first and ${list.length - 1} more');
    }
  }
}
