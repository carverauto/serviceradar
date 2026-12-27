part of 'question_model.dart';

String _joinTitle(List<String> values, String sep) {
  final first = values.first;
  final capped = '${first[0].toUpperCase()}${first.substring(1)}';
  if (values.length == 1) return capped;
  return [capped, ...values.skip(1)].join(sep);
}

String _defaultSort(QuestionKind kind) => switch (kind) {
  QuestionKind.logs => 'sort:timestamp:desc',
  QuestionKind.alerts => 'sort:severity:desc,triggered_at:desc,id:desc',
  QuestionKind.ports => 'sort:if_name:asc',
  QuestionKind.devices => 'sort:is_available:asc,availability:asc,hostname:asc',
  QuestionKind.events => 'sort:time:desc',
  QuestionKind.agents => 'sort:last_seen:desc',
};

String _renderGroupStats(QuestionKind kind, String by) => switch ((kind, by)) {
  (QuestionKind.logs, 'level') =>
    'stats:"count() as lines by severity" sort:lines:desc limit:100',
  (QuestionKind.alerts, 'device') =>
    'stats:"count() as alerts by device_uid" sort:alerts:desc limit:100',
  (QuestionKind.alerts, 'status') =>
    'stats:"count() as alerts by status" sort:alerts:desc limit:20',
  (QuestionKind.ports, 'device') =>
    'stats:"count() as ports by device_id" sort:ports:desc limit:100',
  (QuestionKind.events, 'severity') =>
    'stats:"count() as events by severity_id" sort:events:desc limit:100',
  _ => 'stats:"count() as total by $by" sort:total:desc limit:100',
};

String _groupFromStatsField(QuestionKind kind, String field) =>
    switch ((kind, field)) {
      (QuestionKind.logs, 'severity' || 'severity_text' || 'level') => 'level',
      (QuestionKind.alerts, 'device_uid') => 'device',
      (QuestionKind.ports, 'device_id') => 'device',
      (QuestionKind.events, 'severity_id') => 'severity',
      _ => field,
    };

final RegExp _bareSrqlValue = RegExp(r'^[A-Za-z0-9_]+$');

String _srqlTokenList(List<String> values) {
  String render(String v) => _bareSrqlValue.hasMatch(v) ? v : srqlQuote(v);
  if (values.length == 1) return render(values.first);
  return '(${values.map(render).join(',')})';
}

const List<String> _openAlertStatusValues = [
  'pending',
  'acknowledged',
  'escalated',
];

List<String> _renderCondition(
  QuestionKind kind,
  String key,
  QuestionCondition cond,
) {
  if (cond.values.isEmpty) return const [];
  final bang = cond.negated ? '!' : '';
  switch ((kind, key)) {
    case (QuestionKind.logs, 'level'):
      return [
        switch (cond.values.first) {
          'error' => logErrorSeverityFilter,
          'warning' => logWarningSeverityFilter,
          'info' => logInfoSeverityFilter,
          _ => '',
        },
      ].where((s) => s.isNotEmpty).toList();
    case (QuestionKind.logs, 'device'):
    case (QuestionKind.ports, 'device'):
      return ['${bang}device_id:${srqlValueList(cond.values)}'];
    case (QuestionKind.logs, 'text'):
      return ['${bang}body:${srqlQuote('%${cond.values.first}%')}'];
    case (QuestionKind.logs, 'trace'):
      return ['${bang}trace_id:${srqlQuote(cond.values.first)}'];
    case (QuestionKind.alerts, 'severity'):
      final expanded = <String>[];
      for (final v in cond.values) {
        final aliases = v == 'critical' ? const ['critical', 'emergency'] : [v];
        for (final e in aliases) {
          if (!expanded.contains(e)) expanded.add(e);
        }
      }
      return ['${bang}severity:${_srqlTokenList(expanded)}'];
    case (QuestionKind.alerts, 'state'):
      final expanded = <String>[];
      for (final v in cond.values) {
        for (final e in v == 'open' ? _openAlertStatusValues : [v]) {
          if (!expanded.contains(e)) expanded.add(e);
        }
      }
      return ['${bang}status:${_srqlTokenList(expanded)}'];
    case (QuestionKind.alerts, 'device'):
    case (QuestionKind.events, 'device'):
      return ['${bang}device_uid:${srqlValueList(cond.values)}'];
    case (QuestionKind.devices, 'site'):
      return ['${bang}tags.site:${srqlValueList(cond.values)}'];
    case (QuestionKind.ports, 'state'):
      if (cond.values.first == 'down') {
        return const ['if_admin_status:1', 'if_oper_status:2'];
      }
      return const ['if_oper_status:1'];
    case (QuestionKind.devices, 'state'):
      final mapped = cond.values.first == 'offline'
          ? 'unavailable'
          : 'available';
      return ['${bang}availability:$mapped'];
    case (QuestionKind.devices, 'added'):
      return const ['first_seen:last_7d'];
    case (QuestionKind.devices, 'text'):
      return ['${bang}ip:${srqlQuote(cond.values.first)}'];
    case (QuestionKind.events, 'severity'):
      return const ['severity:(High,Critical,Fatal)'];
    case (QuestionKind.agents, 'state'):
      return const ['status:(connecting,disconnected,unavailable)'];
    default:
      return const [];
  }
}

bool _consumeClause(
  QuestionKind kind,
  String token,
  Map<String, QuestionCondition> out,
) {
  final negated = token.startsWith('!');
  final raw = negated ? token.substring(1) : token;
  final colon = raw.indexOf(':');
  if (colon <= 0) return false;
  final key = raw.substring(0, colon);
  final valueRaw = raw.substring(colon + 1);
  final values = _parseClauseValues(valueRaw);

  switch ((kind, key)) {
    case (QuestionKind.logs, 'severity'):
      if (negated) return false;
      if (values.contains('error') || values.contains('fatal')) {
        out['level'] = const QuestionCondition(values: ['error']);
        return true;
      }
      if (values.contains('warning') || values.contains('warn')) {
        out['level'] = const QuestionCondition(values: ['warning']);
        return true;
      }
      if (values.contains('info')) {
        out['level'] = const QuestionCondition(values: ['info']);
        return true;
      }
      return false;
    case (QuestionKind.logs, 'device_id'):
    case (QuestionKind.ports, 'device_id'):
      out['device'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.logs, 'body'):
      final cleaned = values
          .map((v) => v.replaceAll(RegExp(r'^%|%$'), ''))
          .toList();
      out['text'] = QuestionCondition(values: cleaned, negated: negated);
      return true;
    case (QuestionKind.logs, 'trace_id'):
      out['trace'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.alerts, 'severity'):
      final normalized = <String>[];
      for (final v in values) {
        if (v == 'emergency') {
          if (!normalized.contains('critical')) normalized.add('critical');
        } else if (!normalized.contains(v)) {
          normalized.add(v);
        }
      }
      out['severity'] = QuestionCondition(values: normalized, negated: negated);
      return true;
    case (QuestionKind.alerts, 'status'):
      final isOpen = _openAlertStatusValues.every(values.contains);
      final normalized = <String>[];
      for (final v in values) {
        final mapped = isOpen && _openAlertStatusValues.contains(v)
            ? 'open'
            : v;
        if (!normalized.contains(mapped)) normalized.add(mapped);
      }
      out['state'] = QuestionCondition(values: normalized, negated: negated);
      return true;
    case (QuestionKind.alerts, 'device_uid'):
    case (QuestionKind.events, 'device_uid'):
      out['device'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.devices, 'tags.site'):
      out['site'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.ports, 'if_admin_status'):
      if (negated) return false;
      out['_if_admin'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.ports, 'if_oper_status'):
      if (negated) return false;
      out['_if_oper'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.devices, 'availability'):
      if (values.length != 1) return false;
      final mapped = switch (values.single) {
        'available' => 'online',
        'unavailable' => 'offline',
        _ => null,
      };
      if (mapped == null) return false;
      out['state'] = QuestionCondition(values: [mapped], negated: negated);
      return true;
    case (QuestionKind.devices, 'first_seen'):
      if (!negated && valueRaw == 'last_7d') {
        out['added'] = const QuestionCondition(values: ['week']);
        return true;
      }
      return false;
    case (QuestionKind.devices, 'ip'):
      out['text'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.events, 'severity'):
      if (negated) return false;
      if (values.contains('High') || values.contains('Critical')) {
        out['severity'] = const QuestionCondition(values: ['high']);
        return true;
      }
      return false;
    case (QuestionKind.agents, 'status'):
      if (negated) return false;
      if (values.contains('disconnected') || values.contains('unavailable')) {
        out['state'] = const QuestionCondition(values: ['offline']);
        return true;
      }
      return false;
    default:
      return false;
  }
}

final RegExp _countGroupingStats = RegExp(r'^count\(\) as (\w+) by (\w+)$');

({String alias, String field})? _countGroupingFromToken(String token) {
  final unquoted = _unquote(token.substring('stats:'.length));
  final match = _countGroupingStats.firstMatch(unquoted);
  if (match == null) return null;
  return (alias: match.group(1)!, field: match.group(2)!);
}

/// Returns the count alias and grouping field when [srql] carries a single
/// `stats:"count() as <alias> by <field>"` clause.
({String alias, String field})? srqlCountGrouping(String srql) {
  for (final token in _tokenize(srql.trim())) {
    if (token.startsWith('stats:')) return _countGroupingFromToken(token);
  }
  return null;
}

QuestionView? _parseStatsView(QuestionKind kind, String token) {
  final grouping = _countGroupingFromToken(token);
  if (grouping == null) return null;
  return QuestionView.group(_groupFromStatsField(kind, grouping.field));
}

String? _describeTime(String? time, DateTime? now) {
  if (time == null || time.isEmpty) return null;
  return switch (time) {
    'time:last_30m' => 'last 30 minutes',
    'time:last_1h' => 'last hour',
    'time:last_6h' => 'last 6 hours',
    'time:last_24h' => 'last 24 hours',
    'time:last_7d' => 'last 7 days',
    'time:last_30d' => 'last 30 days',
    _ => _describeAbsoluteTime(time, now) ?? 'another time',
  };
}

String? _describeAbsoluteTime(String token, DateTime? now) {
  final match = RegExp(r'^time:\[([^,]+),([^\]]+)\]$').firstMatch(token);
  if (match == null) return null;
  final start = DateTime.tryParse(match.group(1)!)?.toUtc();
  final end = DateTime.tryParse(match.group(2)!)?.toUtc();
  if (start == null || end == null) return null;
  final ref = (now ?? DateTime.now()).toUtc();
  String hm(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final sameDayAsRef =
      start.year == ref.year &&
      start.month == ref.month &&
      start.day == ref.day;
  if (sameDayAsRef &&
      end.year == ref.year &&
      end.month == ref.month &&
      end.day == ref.day) {
    return '${hm(start)} to ${hm(end)}';
  }
  if (ref.difference(start).inDays < 7 && ref.difference(start).inDays >= 0) {
    final endLabel = end.day == start.day || end.difference(start).inHours <= 2
        ? hm(end)
        : '${days[end.weekday - 1]} ${hm(end)}';
    return '${days[start.weekday - 1]} ${hm(start)} to $endLabel';
  }
  return '${start.day} ${months[start.month - 1]} ${hm(start)} to ${hm(end)}';
}

String? _widenTime(String? time) => switch (time) {
  'time:last_30m' => 'time:last_1h',
  'time:last_1h' => 'time:last_6h',
  'time:last_6h' => 'time:last_24h',
  'time:last_24h' => 'time:last_7d',
  'time:last_7d' => 'time:last_30d',
  _ => null,
};

List<String> _tokenize(String input) {
  final tokens = <String>[];
  final buf = StringBuffer();
  var inQuotes = false;
  var parenDepth = 0;
  var escaped = false;
  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    if (escaped) {
      buf.write(ch);
      escaped = false;
      continue;
    }
    if (ch == r'\' && inQuotes) {
      buf.write(ch);
      escaped = true;
      continue;
    }
    if (ch == '"') {
      inQuotes = !inQuotes;
      buf.write(ch);
      continue;
    }
    if (!inQuotes) {
      if (ch == '(') parenDepth++;
      if (ch == ')' && parenDepth > 0) parenDepth--;
      if (ch.trim().isEmpty && parenDepth == 0) {
        if (buf.isNotEmpty) {
          tokens.add(buf.toString());
          buf.clear();
        }
        continue;
      }
    }
    buf.write(ch);
  }
  if (buf.isNotEmpty) tokens.add(buf.toString());
  return tokens;
}

List<String> _parseClauseValues(String raw) {
  final inner = raw.startsWith('(') && raw.endsWith(')')
      ? raw.substring(1, raw.length - 1)
      : raw;
  final result = <String>[];
  final buf = StringBuffer();
  var inQuotes = false;
  var escaped = false;
  for (var i = 0; i < inner.length; i++) {
    final ch = inner[i];
    if (escaped) {
      buf.write(ch);
      escaped = false;
      continue;
    }
    if (ch == r'\' && inQuotes) {
      buf.write(ch);
      escaped = true;
      continue;
    }
    if (ch == '"') {
      inQuotes = !inQuotes;
      buf.write(ch);
      continue;
    }
    if (ch == ',' && !inQuotes) {
      result.add(_unquote(buf.toString().trim()));
      buf.clear();
      continue;
    }
    buf.write(ch);
  }
  if (buf.isNotEmpty) result.add(_unquote(buf.toString().trim()));
  return result;
}

String _unquote(String value) {
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    final inner = value.substring(1, value.length - 1);
    final buf = StringBuffer();
    for (var i = 0; i < inner.length; i++) {
      if (inner[i] == r'\' && i + 1 < inner.length) {
        buf.write(inner[++i]);
      } else {
        buf.write(inner[i]);
      }
    }
    return buf.toString();
  }
  return value;
}
