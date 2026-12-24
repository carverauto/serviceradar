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
  QuestionKind.cameras => 'sort:display_name:asc',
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
  (QuestionKind.cameras, 'maker') =>
    'stats:"count() as cameras by vendor" sort:cameras:desc limit:100',
  _ => 'stats:"count() as total by $by" sort:total:desc limit:100',
};

String _renderTimeStats(QuestionKind kind, String bucket) => switch (kind) {
  QuestionKind.logs =>
    'stats:"count() as lines by time:$bucket" sort:bucket:asc',
  QuestionKind.alerts =>
    'stats:"count() as alerts by time:$bucket" sort:bucket:asc',
  _ => 'stats:"count() as total by time:$bucket" sort:bucket:asc',
};

List<String> _renderCondition(
  QuestionKind kind,
  String key,
  QuestionCondition cond,
) {
  final bang = cond.negated ? '!' : '';
  switch ((kind, key)) {
    case (QuestionKind.logs, 'level'):
      return [
        switch (cond.values.firstOrNull) {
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
        if (v == 'critical') {
          expanded.addAll(['critical', 'emergency']);
        } else {
          expanded.add(v);
        }
      }
      return [
        expanded.length == 1
            ? '${bang}severity:${expanded.first}'
            : '${bang}severity:(${expanded.join(',')})',
      ];
    case (QuestionKind.alerts, 'state'):
      final expanded = <String>[];
      for (final v in cond.values) {
        if (v == 'open') {
          expanded.addAll(['pending', 'escalated']);
        } else {
          expanded.add(v);
        }
      }
      return [
        expanded.length == 1
            ? '${bang}status:${expanded.first}'
            : '${bang}status:(${expanded.join(',')})',
      ];
    case (QuestionKind.alerts, 'device'):
    case (QuestionKind.events, 'device'):
      return ['${bang}device_uid:${srqlValueList(cond.values)}'];
    case (QuestionKind.cameras, 'state'):
      if (cond.values.firstOrNull == 'offline') {
        return const [
          '!availability:available',
          '!availability:online',
          '!availability:active',
          '!availability:healthy',
        ];
      }
      return const ['availability:(available,online,active,healthy)'];
    case (QuestionKind.cameras, 'site'):
    case (QuestionKind.devices, 'site'):
      return ['${bang}tags.site:${srqlValueList(cond.values)}'];
    case (QuestionKind.cameras, 'maker'):
      return ['${bang}vendor:${srqlValueList(cond.values)}'];
    case (QuestionKind.ports, 'state'):
      if (cond.values.firstOrNull == 'down') {
        return const ['if_admin_status:1', 'if_oper_status:2'];
      }
      return const ['if_oper_status:1'];
    case (QuestionKind.devices, 'state'):
      final mapped = cond.values.firstOrNull == 'offline'
          ? 'unavailable'
          : 'available';
      return ['${bang}availability:$mapped'];
    case (QuestionKind.devices, 'added'):
      return const ['first_seen:last_7d'];
    case (QuestionKind.devices, 'text'):
      return ['ip:${srqlQuote(cond.values.first)}'];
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
      final normalized = <String>[];
      for (final v in values) {
        if (v == 'pending' || v == 'escalated') {
          if (!normalized.contains('open')) normalized.add('open');
        } else if (!normalized.contains(v)) {
          normalized.add(v);
        }
      }
      out['state'] = QuestionCondition(values: normalized, negated: negated);
      return true;
    case (QuestionKind.alerts, 'device_uid'):
    case (QuestionKind.events, 'device_uid'):
      out['device'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.cameras, 'availability'):
      if (negated) {
        out['_cam_not_avail'] = QuestionCondition(
          values: values,
          negated: true,
        );
      } else {
        out['_cam_avail'] = QuestionCondition(values: values);
      }
      return true;
    case (QuestionKind.cameras, 'tags.site'):
    case (QuestionKind.devices, 'tags.site'):
      out['site'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.cameras, 'vendor'):
      out['maker'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.ports, 'if_admin_status'):
      out['_if_admin'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.ports, 'if_oper_status'):
      out['_if_oper'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.devices, 'availability'):
      final mapped = values.firstOrNull == 'unavailable' ? 'offline' : 'online';
      out['state'] = QuestionCondition(values: [mapped], negated: negated);
      return true;
    case (QuestionKind.devices, 'first_seen'):
      if (valueRaw == 'last_7d') {
        out['added'] = const QuestionCondition(values: ['week']);
        return true;
      }
      return false;
    case (QuestionKind.devices, 'ip'):
      out['text'] = QuestionCondition(values: values, negated: negated);
      return true;
    case (QuestionKind.events, 'severity'):
      if (values.contains('High') || values.contains('Critical')) {
        out['severity'] = const QuestionCondition(values: ['high']);
        return true;
      }
      return false;
    case (QuestionKind.agents, 'status'):
      if (values.contains('disconnected') || values.contains('unavailable')) {
        out['state'] = const QuestionCondition(values: ['offline']);
        return true;
      }
      return false;
    default:
      return false;
  }
}

QuestionView? _parseStatsView(String token) {
  final raw = token.substring('stats:'.length);
  final unquoted = _unquote(raw);
  final byTime = RegExp(r'by time:(\w+)$').firstMatch(unquoted);
  if (byTime != null) {
    return QuestionView.time(byTime.group(1)!);
  }
  final byField = RegExp(r'by (\w+)$').firstMatch(unquoted);
  if (byField != null) {
    final field = byField.group(1)!;
    final mapped = switch (field) {
      'severity' => 'level',
      'device_uid' => 'device',
      'vendor' => 'maker',
      _ => field,
    };
    return QuestionView.group(mapped);
  }
  return null;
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
