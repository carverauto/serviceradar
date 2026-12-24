import 'package:flutter/foundation.dart';

import '../../core/models/json_helpers.dart';
import '../../core/queries/question_model.dart';

export 'explore_data_source.dart';

/// Maximum locally saved questions in "Your questions".
const int maxSavedQuestions = 100;

/// Maximum rows displayed in traffic/question lists.
const int maxExploreListRows = 100;

/// Scale pages reachable from Explore topic sections without coupling Explore
/// directly to `lib/features/scale/`.
enum ExploreScaleTopic {
  services('Services'),
  requests('Requests'),
  websites('Websites'),
  pathTraces('Path traces'),
  bgpPeers('BGP peers'),
  atlas('Atlas'),
  logs('Logs'),
  events('Events'),
  anomalies('Anomalies'),
  weaknesses('Weaknesses & findings'),
  agentsGateways('Agents & gateways');

  const ExploreScaleTopic(this.label);
  final String label;
}

/// Flow/traffic breakdown split dimensions.
enum TrafficSplit {
  talkers('Talkers'),
  appsPorts('Apps / Ports'),
  protocols('Protocols'),
  sites('Sites');

  const TrafficSplit(this.label);
  final String label;
}

/// Supported traffic time windows ending strictly at the last whole minute.
enum TrafficTimeRange {
  last15m('15m', Duration(minutes: 15)),
  last1h('1h', Duration(hours: 1)),
  last6h('6h', Duration(hours: 6)),
  last24h('24h', Duration(hours: 24));

  const TrafficTimeRange(this.label, this.duration);
  final String label;
  final Duration duration;

  /// Returns the next shorter range for timeout recovery, or `null` at minimum.
  TrafficTimeRange? get shorter => switch (this) {
    TrafficTimeRange.last24h => TrafficTimeRange.last6h,
    TrafficTimeRange.last6h => TrafficTimeRange.last1h,
    TrafficTimeRange.last1h => TrafficTimeRange.last15m,
    TrafficTimeRange.last15m => null,
  };

  /// Computes `[start, end]` where `end` is truncated to the last whole minute.
  ({DateTime start, DateTime end}) windowEndingAtLastWholeMinute(DateTime now) {
    final utc = now.toUtc();
    final end = DateTime.utc(
      utc.year,
      utc.month,
      utc.day,
      utc.hour,
      utc.minute,
    );
    return (start: end.subtract(duration), end: end);
  }
}

/// Exception thrown when a traffic query times out.
class TrafficTimeoutException implements Exception {
  const TrafficTimeoutException([
    this.message = 'This traffic view took too long to respond.',
  ]);
  final String message;

  @override
  String toString() => message;
}

/// Exception thrown when StarRocks / flow recording is absent.
class TrafficStarRocksRequiredException implements Exception {
  const TrafficStarRocksRequiredException();
}

/// Single horizontal bar entry in the Traffic breakdown.
@immutable
class TrafficBarItem {
  const TrafficBarItem({
    required this.id,
    required this.label,
    required this.bytes,
    this.subtitle,
    this.openable = true,
    this.isAllOthers = false,
    this.filterClause,
  });

  final String id;
  final String label;
  final String? subtitle;
  final BigInt bytes;
  final bool openable;
  final bool isAllOthers;
  final String? filterClause;
}

/// Complete Traffic breakdown response for a split + time window.
@immutable
class TrafficBreakdown {
  const TrafficBreakdown({
    required this.split,
    required this.windowStart,
    required this.windowEnd,
    required this.totalBytes,
    required this.items,
    this.yesterdayBytes,
    this.serverHitLimit = false,
    this.allOthersBytes,
  });

  final TrafficSplit split;
  final DateTime windowStart;
  final DateTime windowEnd;
  final BigInt totalBytes;
  final BigInt? yesterdayBytes;
  final bool serverHitLimit;
  final BigInt? allOthersBytes;

  /// Top 10 items (callers should display `"All others"` only when
  /// [serverHitLimit] is true).
  final List<TrafficBarItem> items;

  /// Visible bars capped at top 10, appending `"All others"` strictly when
  /// [serverHitLimit] is true.
  List<TrafficBarItem> get visibleBars {
    final top = items.where((i) => !i.isAllOthers).take(10).toList();
    if (serverHitLimit &&
        allOthersBytes != null &&
        allOthersBytes! > BigInt.zero) {
      top.add(
        TrafficBarItem(
          id: '__all_others__',
          label: 'All others',
          bytes: allOthersBytes!,
          openable: false,
          isAllOthers: true,
        ),
      );
    }
    return List<TrafficBarItem>.unmodifiable(top);
  }
}

/// Single flow record for the Traffic drill-in screen.
@immutable
class FlowRecord {
  const FlowRecord({
    required this.srcIp,
    required this.dstIp,
    required this.bytesTotal,
    this.srcPort,
    this.dstPort,
    this.protocolName,
    this.timestamp,
  });

  final String srcIp;
  final String dstIp;
  final int? srcPort;
  final int? dstPort;
  final String? protocolName;
  final BigInt bytesTotal;
  final DateTime? timestamp;

  factory FlowRecord.fromJson(Map<String, Object?> json) {
    return FlowRecord(
      srcIp: asStringOrEmpty(json['src_endpoint_ip']),
      dstIp: asStringOrEmpty(json['dst_endpoint_ip']),
      srcPort: asInt(json['src_endpoint_port']),
      dstPort: asInt(json['dst_endpoint_port']),
      protocolName: asString(json['protocol_name']),
      bytesTotal: asBigInt(json['bytes_total']) ?? BigInt.zero,
      timestamp: asDateTime(json['time']) ?? asDateTime(json['timestamp']),
    );
  }
}

/// Computes the plain-language comparison against yesterday.
///
/// Strictly returns `"Much like yesterday"` when `|delta| < 5%`.
String? yesterdayComparisonLabel(BigInt todayBytes, BigInt? yesterdayBytes) {
  if (yesterdayBytes == null || yesterdayBytes <= BigInt.zero) {
    return null;
  }
  final today = todayBytes.toDouble();
  final yest = yesterdayBytes.toDouble();
  final pct = ((today - yest) / yest) * 100.0;
  if (pct.abs() < 5.0) {
    return 'Much like yesterday';
  }
  final rounded = pct.abs().round();
  return pct > 0
      ? '$rounded% more than yesterday'
      : '$rounded% less than yesterday';
}

/// Formats byte counts cleanly with binary/decimal readability.
String formatBytes(BigInt bytes) {
  final value = bytes.toDouble();
  if (value >= 1e12) return '${(value / 1e12).toStringAsFixed(1)} TB';
  if (value >= 1e9) return '${(value / 1e9).toStringAsFixed(1)} GB';
  if (value >= 1e6) return '${(value / 1e6).toStringAsFixed(1)} MB';
  if (value >= 1e3) return '${(value / 1e3).toStringAsFixed(1)} KB';
  return '${bytes.toString()} B';
}

/// Locally saved question entry (max [maxSavedQuestions]).
@immutable
class SavedQuestion {
  const SavedQuestion({
    required this.id,
    required this.title,
    required this.srql,
    required this.savedAt,
  });

  final String id;
  final String title;
  final String srql;
  final DateTime savedAt;
}

/// Local-only store for "Your questions", strictly capped at 100 entries.
class SavedQuestionsController extends ChangeNotifier {
  SavedQuestionsController({List<SavedQuestion> initial = const []})
    : _items = List<SavedQuestion>.of(initial.take(maxSavedQuestions));

  final List<SavedQuestion> _items;

  List<SavedQuestion> get items => List<SavedQuestion>.unmodifiable(_items);

  bool containsSrql(String srql) => _items.any((q) => q.srql == srql);

  void toggle(SentenceQuestion question, {DateTime? now}) {
    final srql = question.toSrql();
    final idx = _items.indexWhere((q) => q.srql == srql);
    if (idx >= 0) {
      _items.removeAt(idx);
      notifyListeners();
      return;
    }
    _items.insert(
      0,
      SavedQuestion(
        id: 'q_${(now ?? DateTime.now()).microsecondsSinceEpoch}',
        title: question.describe(now: now),
        srql: srql,
        savedAt: (now ?? DateTime.now()).toUtc(),
      ),
    );
    if (_items.length > maxSavedQuestions) {
      _items.removeRange(maxSavedQuestions, _items.length);
    }
    notifyListeners();
  }

  void removeById(String id) {
    _items.removeWhere((q) => q.id == id);
    notifyListeners();
  }
}

/// Group bucket rendered when `question.view.mode == QuestionViewMode.group`.
@immutable
class QuestionGroupBucket {
  const QuestionGroupBucket({required this.label, required this.count});
  final String label;
  final int count;
}

/// Hourly histogram bar rendered when `question.view.mode == QuestionViewMode.time`.
@immutable
class QuestionHourBucket {
  const QuestionHourBucket({
    required this.hour,
    required this.count,
    this.isCurrentHourIncomplete = false,
  });

  final DateTime hour;
  final int count;
  final bool isCurrentHourIncomplete;
}

/// Result payload for `QuestionResultsScreen`.
@immutable
class QuestionResultsData {
  const QuestionResultsData({
    required this.totalCount,
    this.rows = const <Map<String, Object?>>[],
    this.groups = const <QuestionGroupBucket>[],
    this.hourly = const <QuestionHourBucket>[],
  });

  final int totalCount;
  final List<Map<String, Object?>> rows;
  final List<QuestionGroupBucket> groups;
  final List<QuestionHourBucket> hourly;
}
