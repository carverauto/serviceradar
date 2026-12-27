/// Deterministic no-SRQL sentence question engine supporting:
/// `logs`, `alerts`, `ports`, `devices`, `events`, and `agents`.
///
/// Supports round-trip SRQL generation, preserving unknown clauses as
/// `"N more condition(s)"`, view modes (`list`, `group`), and one-tap
/// relaxation when a query returns zero results.
library;

import 'query_builder.dart';

part 'question_codec.dart';

enum QuestionKind {
  logs('logs', 'in:logs'),
  alerts('alerts', 'in:alerts'),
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

enum QuestionViewMode { list, group }

class QuestionView {
  const QuestionView._(this.mode, this.value);

  const QuestionView.list() : this._(QuestionViewMode.list, null);
  const QuestionView.group(String by) : this._(QuestionViewMode.group, by);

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
    this.customSource,
  }) : conditions = Map.unmodifiable(conditions),
       extra = List.unmodifiable(extra),
       _tokenOrder = null;

  SentenceQuestion._withOrder({
    required this.kind,
    Map<String, QuestionCondition> conditions = const {},
    this.time,
    this.view = const QuestionView.list(),
    List<String> extra = const [],
    this.sort,
    this.customSource,
    List<int>? tokenOrder,
  }) : conditions = Map.unmodifiable(conditions),
       extra = List.unmodifiable(extra),
       _tokenOrder = tokenOrder == null ? null : List.unmodifiable(tokenOrder);

  static const int _timeSlot = -1;
  static const int _sortSlot = -2;

  final QuestionKind kind;
  final Map<String, QuestionCondition> conditions;
  final String? time;
  final QuestionView view;

  /// Unrecognized SRQL clauses preserved verbatim across round-trips.
  final List<String> extra;
  final String? sort;

  /// Optional `in:<entity>` source for entities outside [QuestionKind]
  /// (for example `in:flows`, `in:otel_traces`, or `in:camera_sources`).
  final String? customSource;

  /// Original token order for parsed custom-source queries whose layout differs
  /// from [toSrql]'s default order. Negative entries are [_timeSlot] and
  /// [_sortSlot]; non-negative entries index into [extra].
  final List<int>? _tokenOrder;

  /// True when targeting an entity outside the 6 built-in [QuestionKind]s.
  bool get isCustomEntity => customSource != null && customSource!.isNotEmpty;

  /// Bare entity name without the `in:` prefix (e.g. `logs`, `flows`).
  String get sourceEntity {
    final source = isCustomEntity ? customSource! : kind.sourceClause;
    return source.startsWith('in:') ? source.substring(3) : source;
  }

  SentenceQuestion copyWith({
    QuestionKind? kind,
    Map<String, QuestionCondition>? conditions,
    String? time,
    bool clearTime = false,
    QuestionView? view,
    List<String>? extra,
    String? sort,
    bool clearSort = false,
    String? customSource,
    bool clearCustomSource = false,
  }) {
    final nextKind = kind ?? this.kind;
    final nextExtra = extra ?? this.extra;
    final nextCustomSource = clearCustomSource
        ? null
        : (customSource ?? this.customSource);
    final keepOrder =
        _tokenOrder != null &&
        nextKind == this.kind &&
        nextCustomSource == this.customSource;
    final nextOrder = keepOrder
        ? (extra == null
              ? _tokenOrder
              : _reconcileTokenOrder(_tokenOrder, this.extra, nextExtra))
        : null;
    return SentenceQuestion._withOrder(
      kind: nextKind,
      conditions: conditions ?? this.conditions,
      time: clearTime ? null : (time ?? this.time),
      view: view ?? this.view,
      extra: nextExtra,
      sort: clearSort ? null : (sort ?? this.sort),
      customSource: nextCustomSource,
      tokenOrder: nextOrder,
    );
  }

  static List<int> _reconcileTokenOrder(
    List<int> oldOrder,
    List<String> oldExtra,
    List<String> newExtra,
  ) {
    if (newExtra.isEmpty) {
      return <int>[
        for (final slot in oldOrder)
          if (slot < 0) slot,
      ];
    }
    if (newExtra.length == oldExtra.length) {
      return oldOrder;
    }
    if (newExtra.length == oldExtra.length - 1) {
      var removed = -1;
      var j = 0;
      for (var i = 0; i < oldExtra.length; i++) {
        if (j < newExtra.length && oldExtra[i] == newExtra[j]) {
          j++;
        } else if (removed == -1) {
          removed = i;
        } else {
          removed = -2;
          break;
        }
      }
      if (removed >= 0 && j == newExtra.length) {
        return <int>[
          for (final slot in oldOrder)
            if (slot != removed) slot > removed ? slot - 1 : slot,
        ];
      }
    }
    if (newExtra.length > oldExtra.length) {
      var isPrefix = true;
      for (var i = 0; i < oldExtra.length; i++) {
        if (newExtra[i] != oldExtra[i]) {
          isPrefix = false;
          break;
        }
      }
      if (isPrefix) {
        return <int>[
          ...oldOrder,
          for (var i = oldExtra.length; i < newExtra.length; i++) i,
        ];
      }
    }
    final reconciled = <int>[];
    var nextExtra = 0;
    for (final slot in oldOrder) {
      if (slot < 0) {
        reconciled.add(slot);
      } else if (nextExtra < newExtra.length) {
        reconciled.add(nextExtra++);
      }
    }
    while (nextExtra < newExtra.length) {
      reconciled.add(nextExtra++);
    }
    return reconciled;
  }

  /// Renders this question back into deterministic SRQL.
  String toSrql() {
    if (isCustomEntity) {
      final parts = <String>[customSource!];
      final order = _tokenOrder;
      if (order != null) {
        var sawTime = false;
        var sawSort = false;
        for (final slot in order) {
          if (slot == _timeSlot) {
            sawTime = true;
            if (time != null && time!.isNotEmpty) parts.add(time!);
          } else if (slot == _sortSlot) {
            sawSort = true;
            if (sort != null && sort!.isNotEmpty) parts.add(sort!);
          } else if (slot >= 0 && slot < extra.length) {
            parts.add(extra[slot]);
          }
        }
        if (!sawTime && time != null && time!.isNotEmpty) parts.add(time!);
        if (!sawSort && sort != null && sort!.isNotEmpty) parts.add(sort!);
        return parts.join(' ');
      }
      parts.addAll(extra);
      if (time != null && time!.isNotEmpty) {
        parts.add(time!);
      }
      if (sort != null && sort!.isNotEmpty) {
        parts.add(sort!);
      }
      return parts.join(' ');
    }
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
    }
    return parts.join(' ');
  }

  /// Renders the human-readable sentence without exposing SRQL syntax.
  String describe({Map<String, String> names = const {}, DateTime? now}) {
    final buffer = StringBuffer(
      isCustomEntity ? _customSubjectPhrase() : _subjectPhrase(names),
    );
    final timeLabel = _describeTime(time, now);
    if (timeLabel != null) {
      buffer.write(', $timeLabel');
    }
    if (!isCustomEntity && view.mode == QuestionViewMode.group) {
      buffer.write(', by ${view.value}');
    }
    if (extra.isNotEmpty) {
      final n = extra.length;
      buffer.write(', $n more condition${n == 1 ? '' : 's'}');
    }
    return buffer.toString();
  }

  String _customSubjectPhrase() {
    final entity = sourceEntity.replaceAll('_', ' ').trim();
    if (entity.isEmpty) return 'Items';
    return '${entity[0].toUpperCase()}${entity.substring(1)}';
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
  static SentenceQuestion? parse(String srql) =>
      _parseStructured(_tokenize(srql.trim()));

  static bool _sameTokens(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static SentenceQuestion? _parseStructured(List<String> tokens) {
    if (tokens.isEmpty) return null;

    QuestionKind? kind;
    final conditions = <String, QuestionCondition>{};
    final extra = <String>[];
    String? time;
    String? sort;
    QuestionView view = const QuestionView.list();
    var sawStats = false;
    var hasSeverityMatchAny = false;
    final severityTokens = <String>[];
    final limits = <String>[];

    for (final token in tokens) {
      if (token.startsWith('in:')) {
        if (kind != null) return null; // Multiple sources unsupported.
        kind = QuestionKind.fromSource(token);
        if (kind == null) return null;
        continue;
      }
      if (token.startsWith('limit:')) {
        limits.add(token);
        continue;
      }
      if (token.startsWith('bucket:') || token.startsWith('agg:')) {
        return null;
      }
      if (token == 'severity_match:any') {
        hasSeverityMatchAny = true;
        severityTokens.add(token);
        continue;
      }
      if (token.startsWith('severity_number:')) {
        if (kind == QuestionKind.logs) {
          severityTokens.add(token);
          continue;
        }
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
        if (kind == null) return null;
        sawStats = true;
        final parsedView = _parseStatsView(kind, token);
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
    if (kind != QuestionKind.logs || !conditions.containsKey('level')) {
      extra.addAll(severityTokens);
    }
    if (!sawStats) extra.addAll(limits);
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

    return SentenceQuestion(
      kind: kind,
      conditions: conditions,
      time: time,
      view: view,
      extra: extra,
      sort: sawStats ? null : sort,
    );
  }

  /// Parses either a built-in [QuestionKind] query (via [parse]) or an
  /// arbitrary single-source catalog entity query (e.g. `in:flows ...`),
  /// preserving every other clause verbatim so [toSrql] reproduces it.
  static SentenceQuestion? parseAny(String srql) {
    final tokens = _tokenize(srql.trim());
    if (tokens.isEmpty) return null;
    final direct = _parseStructured(tokens);
    if (direct != null && _sameTokens(_tokenize(direct.toSrql()), tokens)) {
      return direct;
    }

    String? source;
    String? time;
    String? sort;
    var timeCount = 0;
    var sortCount = 0;
    final extra = <String>[];
    final order = <int>[];
    final validSource = RegExp(r'^in:[a-z][a-z0-9_]*$');

    for (final token in tokens) {
      if (token.startsWith('in:')) {
        if (source != null || !validSource.hasMatch(token)) return null;
        source = token;
        continue;
      }
      if (token.startsWith('time:')) {
        timeCount++;
        time = token;
        order.add(_timeSlot);
        continue;
      }
      if (token.startsWith('sort:')) {
        sortCount++;
        sort = token;
        order.add(_sortSlot);
        continue;
      }
      order.add(extra.length);
      extra.add(token);
    }

    if (source == null) return null;
    final kind = QuestionKind.fromSource(source) ?? QuestionKind.events;
    if (timeCount <= 1 && sortCount <= 1) {
      final split = SentenceQuestion(
        kind: kind,
        customSource: source,
        time: time,
        sort: sort,
        extra: extra,
      );
      if (_sameTokens(_tokenize(split.toSrql()), tokens)) return split;
      return SentenceQuestion._withOrder(
        kind: kind,
        customSource: source,
        time: time,
        sort: sort,
        extra: extra,
        tokenOrder: order,
      );
    }

    return SentenceQuestion(
      kind: kind,
      customSource: source,
      extra: [
        for (final token in tokens)
          if (token != source) token,
      ],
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
        if (trace != null) {
          buf.write(trace.negated ? ' outside one trace' : ' of one trace');
        }
      case QuestionKind.alerts:
        final sev = conditions['severity'];
        if (sev != null && sev.values.isNotEmpty && !sev.negated) {
          buf.write('${_joinTitle(sev.values, ' or ')} alerts');
        } else {
          buf.write('Alerts');
        }
        if (sev != null && sev.values.isNotEmpty && sev.negated) {
          buf.write(' not ${sev.values.join(' or ')}');
        }
        final state = conditions['state'];
        if (state != null && state.values.isNotEmpty) {
          buf.write(' ${_not(state)}${state.values.join(' or ')}');
        }
        _appendDevice(buf, 'about', names);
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
          buf.write(' ${_not(state)}${state.values.first}');
        }
        final added = conditions['added'];
        if (added?.values.firstOrNull == 'week') {
          buf.write(' added in the last 7 days');
        }
        final site = conditions['site'];
        if (site != null && site.values.isNotEmpty) {
          buf.write(' ${_not(site)}at ${site.values.join(' or ')}');
        }
        final text = conditions['text'];
        if (text != null && text.values.isNotEmpty) {
          buf.write(text.negated ? ' without ' : ' with ');
          buf.write(text.values.first);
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

  static String _not(QuestionCondition condition) =>
      condition.negated ? 'not ' : '';

  void _appendDevice(StringBuffer buf, String prep, Map<String, String> names) {
    final device = conditions['device'];
    if (device == null || device.values.isEmpty) return;
    buf.write(' ${_not(device)}$prep ');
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
