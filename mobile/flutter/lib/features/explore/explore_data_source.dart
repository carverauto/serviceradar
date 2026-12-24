import 'dart:async';

import '../../core/models/json_helpers.dart';
import '../../core/network/serviceradar_api.dart';
import '../../core/queries/query_builder.dart';
import '../../core/queries/question_model.dart';
import 'explore_models.dart';

/// Data source contract for Traffic screens.
abstract interface class TrafficDataSource {
  Future<TrafficBreakdown> loadBreakdown({
    required TrafficSplit split,
    required TrafficTimeRange range,
    required DateTime now,
  });

  Future<List<FlowRecord>> loadFlows({
    required DateTime start,
    required DateTime end,
    String? filterClause,
    int limit = maxExploreListRows,
  });
}

/// Production SRQL-backed [TrafficDataSource].
class SrqlTrafficDataSource implements TrafficDataSource {
  SrqlTrafficDataSource({
    required this.api,
    required this.baseUri,
    required this.accessToken,
  });

  final ServiceRadarApi api;
  final Uri baseUri;
  final String accessToken;

  @override
  Future<TrafficBreakdown> loadBreakdown({
    required TrafficSplit split,
    required TrafficTimeRange range,
    required DateTime now,
  }) async {
    final window = range.windowEndingAtLastWholeMinute(now);
    final prevStart = window.start.subtract(const Duration(days: 1));
    final prevEnd = window.end.subtract(const Duration(days: 1));

    const limit = 100;
    final query = switch (split) {
      TrafficSplit.talkers => SrqlQueryBuilder.trafficByConversation(
        start: window.start,
        end: window.end,
        limit: limit,
      ),
      TrafficSplit.appsPorts => SrqlQueryBuilder.trafficByPort(
        start: window.start,
        end: window.end,
        limit: limit,
      ),
      TrafficSplit.protocols => SrqlQueryBuilder.trafficByTransport(
        start: window.start,
        end: window.end,
        limit: limit,
      ),
      TrafficSplit.sites => SrqlQueryBuilder.trafficByExporter(
        start: window.start,
        end: window.end,
        limit: limit,
      ),
    };

    try {
      final result = await api.runSrqlQuery(
        baseUri: baseUri,
        accessToken: accessToken,
        query: query,
      );
      if (result.error?.toLowerCase().contains('starrocks_required') == true) {
        throw const TrafficStarRocksRequiredException();
      }
      final prevTotalRes = await api.runSrqlQuery(
        baseUri: baseUri,
        accessToken: accessToken,
        query: SrqlQueryBuilder.trafficTotal(start: prevStart, end: prevEnd),
      );
      final totalRes = await api.runSrqlQuery(
        baseUri: baseUri,
        accessToken: accessToken,
        query: SrqlQueryBuilder.trafficTotal(
          start: window.start,
          end: window.end,
        ),
      );

      final items = <TrafficBarItem>[];
      var summed = BigInt.zero;
      for (var i = 0; i < result.results.length; i++) {
        final row = result.results[i];
        final bytes = asBigInt(row['total_bytes']) ?? BigInt.zero;
        summed += bytes;
        final label = switch (split) {
          TrafficSplit.talkers =>
            '${asStringOrEmpty(row['src_endpoint_ip'])} → ${asStringOrEmpty(row['dst_endpoint_ip'])}',
          TrafficSplit.appsPorts =>
            '${asString(row['protocol_name']) ?? 'Port'} ${asInt(row['dst_endpoint_port']) ?? ''}'
                .trim(),
          TrafficSplit.protocols => asString(row['protocol_name']) ?? 'Other',
          TrafficSplit.sites =>
            asString(row['exporter_name']) ??
                asStringOrEmpty(row['sampler_address']),
        };
        final filterClause = switch (split) {
          TrafficSplit.talkers =>
            'src_endpoint_ip:${srqlQuote(asStringOrEmpty(row['src_endpoint_ip']))}',
          TrafficSplit.appsPorts =>
            row['dst_endpoint_port'] != null
                ? 'dst_endpoint_port:${asInt(row['dst_endpoint_port'])}'
                : null,
          TrafficSplit.protocols =>
            row['protocol_name'] != null
                ? 'protocol_name:${srqlQuote(asStringOrEmpty(row['protocol_name']))}'
                : null,
          TrafficSplit.sites =>
            row['sampler_address'] != null
                ? 'sampler_address:${srqlQuote(asStringOrEmpty(row['sampler_address']))}'
                : null,
        };
        items.add(
          TrafficBarItem(
            id: 'bar_$i',
            label: label.isEmpty ? 'Unknown' : label,
            bytes: bytes,
            openable: true,
            filterClause: filterClause,
          ),
        );
      }

      final totalBytes = totalRes.results.isNotEmpty
          ? (asBigInt(totalRes.results.first['total_bytes']) ?? summed)
          : summed;
      final yesterdayBytes = prevTotalRes.results.isNotEmpty
          ? asBigInt(prevTotalRes.results.first['total_bytes'])
          : null;
      final hitLimit = result.results.length >= limit;
      final topTenSum = items
          .take(10)
          .fold<BigInt>(BigInt.zero, (acc, item) => acc + item.bytes);
      final others = totalBytes > topTenSum ? totalBytes - topTenSum : null;

      return TrafficBreakdown(
        split: split,
        windowStart: window.start,
        windowEnd: window.end,
        totalBytes: totalBytes,
        yesterdayBytes: yesterdayBytes,
        serverHitLimit: hitLimit,
        allOthersBytes: hitLimit ? others : null,
        items: items,
      );
    } on TimeoutException {
      throw const TrafficTimeoutException();
    }
  }

  @override
  Future<List<FlowRecord>> loadFlows({
    required DateTime start,
    required DateTime end,
    String? filterClause,
    int limit = maxExploreListRows,
  }) async {
    final clamped = limit.clamp(1, maxExploreListRows);
    try {
      final result = await api.runSrqlQuery(
        baseUri: baseUri,
        accessToken: accessToken,
        query: SrqlQueryBuilder.trafficFlows(
          start: start,
          end: end,
          filterClause: filterClause,
          limit: clamped,
        ),
      );
      return result.results
          .map(FlowRecord.fromJson)
          .take(clamped)
          .toList(growable: false);
    } on TimeoutException {
      throw const TrafficTimeoutException();
    }
  }
}

/// Data source contract for executing a [SentenceQuestion].
abstract interface class QuestionResultsDataSource {
  Future<QuestionResultsData> runQuestion(
    SentenceQuestion question, {
    required DateTime now,
  });
}

/// Production SRQL-backed [QuestionResultsDataSource].
class SrqlQuestionResultsDataSource implements QuestionResultsDataSource {
  SrqlQuestionResultsDataSource({
    required this.api,
    required this.baseUri,
    required this.accessToken,
  });

  final ServiceRadarApi api;
  final Uri baseUri;
  final String accessToken;

  @override
  Future<QuestionResultsData> runQuestion(
    SentenceQuestion question, {
    required DateTime now,
  }) async {
    final srql = question.toSrql();
    final result = await api.runSrqlQuery(
      baseUri: baseUri,
      accessToken: accessToken,
      query: question.view.mode == QuestionViewMode.list
          ? '$srql limit:$maxExploreListRows'
          : srql,
    );

    if (question.view.mode == QuestionViewMode.group) {
      final groups = <QuestionGroupBucket>[];
      var total = 0;
      for (final row in result.results) {
        final count =
            asInt(row['lines']) ??
            asInt(row['alerts']) ??
            asInt(row['cameras']) ??
            asInt(row['total']) ??
            0;
        total += count;
        final label = row.entries
            .firstWhere(
              (e) =>
                  e.key != 'lines' &&
                  e.key != 'alerts' &&
                  e.key != 'cameras' &&
                  e.key != 'total',
              orElse: () => const MapEntry('label', 'Other'),
            )
            .value
            ?.toString();
        groups.add(
          QuestionGroupBucket(
            label: (label == null || label.isEmpty) ? 'Unknown' : label,
            count: count,
          ),
        );
      }
      return QuestionResultsData(totalCount: total, groups: groups);
    }

    if (question.view.mode == QuestionViewMode.time) {
      final utcNow = now.toUtc();
      final currentHour = DateTime.utc(
        utcNow.year,
        utcNow.month,
        utcNow.day,
        utcNow.hour,
      );
      final hourly = <QuestionHourBucket>[];
      var total = 0;
      for (final row in result.results) {
        final bucket = asDateTime(row['bucket']) ?? asDateTime(row['time']);
        if (bucket == null) continue;
        final count =
            asInt(row['lines']) ??
            asInt(row['alerts']) ??
            asInt(row['total']) ??
            0;
        total += count;
        final bUtc = bucket.toUtc();
        hourly.add(
          QuestionHourBucket(
            hour: bUtc,
            count: count,
            isCurrentHourIncomplete:
                bUtc.year == currentHour.year &&
                bUtc.month == currentHour.month &&
                bUtc.day == currentHour.day &&
                bUtc.hour == currentHour.hour,
          ),
        );
      }
      return QuestionResultsData(totalCount: total, hourly: hourly);
    }

    final capped = result.results
        .take(maxExploreListRows)
        .toList(growable: false);
    return QuestionResultsData(totalCount: capped.length, rows: capped);
  }
}

/// Plain-language plural noun for a [QuestionKind].
String nounForQuestionKind(QuestionKind kind) => switch (kind) {
  QuestionKind.logs => 'log lines',
  QuestionKind.alerts => 'alerts',
  QuestionKind.cameras => 'cameras',
  QuestionKind.ports => 'ports',
  QuestionKind.devices => 'devices',
  QuestionKind.events => 'events',
  QuestionKind.agents => 'agents',
};
