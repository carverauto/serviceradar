import 'dart:async';

import '../../core/models/json_helpers.dart';
import '../../core/models/srql_result.dart';
import '../../core/network/http_transport.dart';
import '../../core/network/serviceradar_api.dart';
import '../../core/queries/query_builder.dart';
import '../../core/queries/question_model.dart';
import 'explore_models.dart';

/// Fine-grained traffic breakdown dimensions matching the Traffic screen chips.
enum TrafficBreakdownDimension {
  receiver('Receiver', TrafficSplit.talkers),
  sender('Sender', TrafficSplit.talkers),
  conversation('Conversation', TrafficSplit.talkers),
  application('Application', TrafficSplit.appsPorts),
  port('Port', TrafficSplit.appsPorts),
  protocol('Protocol', TrafficSplit.protocols),
  site('Site', TrafficSplit.sites);

  const TrafficBreakdownDimension(this.label, this.coarseSplit);
  final String label;
  final TrafficSplit coarseSplit;

  static TrafficBreakdownDimension fromSplit(TrafficSplit split) =>
      switch (split) {
        TrafficSplit.talkers => conversation,
        TrafficSplit.appsPorts => port,
        TrafficSplit.protocols => protocol,
        TrafficSplit.sites => site,
      };
}

/// Single time-bucketed flow total returned by `trafficOverTime`.
class TrafficTimePoint {
  const TrafficTimePoint({required this.timestamp, required this.totalBytes});
  final DateTime timestamp;
  final BigInt totalBytes;
}

/// Extended traffic breakdown with time-series points and exporter count.
class ExtendedTrafficBreakdown extends TrafficBreakdown {
  const ExtendedTrafficBreakdown({
    required super.split,
    required super.windowStart,
    required super.windowEnd,
    required super.totalBytes,
    required super.items,
    super.yesterdayBytes,
    super.serverHitLimit = false,
    super.allOthersBytes,
    this.dimension,
    this.series = const <TrafficTimePoint>[],
    this.exporterCount,
  });

  final TrafficBreakdownDimension? dimension;
  final List<TrafficTimePoint> series;
  final int? exporterCount;

  double get averageBitsPerSecond {
    final seconds = windowEnd.difference(windowStart).inSeconds;
    return seconds <= 0 ? 0 : (totalBytes.toDouble() * 8.0) / seconds;
  }

  double get topItemShare {
    if (items.isEmpty || totalBytes <= BigInt.zero) return 0;
    return (items.first.bytes.toDouble() / totalBytes.toDouble()).clamp(0, 1);
  }
}

/// Safe user-facing exception for non-timeout, non-StarRocks traffic errors.
class TrafficQueryException implements Exception {
  const TrafficQueryException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Safe user-facing exception for question execution failures.
class QuestionQueryException implements Exception {
  const QuestionQueryException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Single flow record enriched with optional exporter/geo/interface metadata
/// returned by `in:flows` without requiring optional columns in `stats:`.
class DetailedFlowEntry {
  const DetailedFlowEntry({
    required this.record,
    this.srcHost,
    this.dstCountry,
    this.dstAsn,
    this.app,
    this.bytesMeasured,
    this.samplingRate,
    this.durationSeconds,
    this.seenBy,
    this.inInterface,
    this.outInterface,
    this.zone,
    this.site,
  });

  final FlowRecord record;
  final String? srcHost;
  final String? dstCountry;
  final int? dstAsn;
  final String? app;
  final BigInt? bytesMeasured;
  final int? samplingRate;
  final int? durationSeconds;
  final String? seenBy;
  final String? inInterface;
  final String? outInterface;
  final String? zone;
  final String? site;

  factory DetailedFlowEntry.fromJson(Map<String, Object?> json) {
    final durationMs = asInt(json['duration_ms']);
    final durationSec =
        asInt(json['duration_seconds']) ??
        (durationMs != null ? (durationMs / 1000).round() : null);
    return DetailedFlowEntry(
      record: FlowRecord.fromJson(json),
      srcHost: asString(json['src_hostname']) ?? asString(json['src_host']),
      dstCountry: asString(json['dst_country_iso2']),
      dstAsn: asInt(json['dst_as_number']) ?? asInt(json['asn']),
      app: asString(json['app']),
      bytesMeasured: _asBytesBigInt(json['bytes_sampled']),
      samplingRate: asInt(json['sampling_rate']),
      durationSeconds: durationSec,
      seenBy:
          asString(json['exporter_name']) ?? asString(json['sampler_address']),
      inInterface:
          asString(json['in_if_name']) ?? asString(json['input_interface']),
      outInterface:
          asString(json['out_if_name']) ?? asString(json['output_interface']),
      zone: asString(json['src_zone']) ?? asString(json['zone']),
      site: asString(json['site']),
    );
  }
}

BigInt? _asBytesBigInt(Object? value) {
  final direct = asBigInt(value);
  if (direct != null) return direct;
  final dbl = asDouble(value);
  if (dbl != null && dbl.isFinite) return BigInt.from(dbl.round());
  return null;
}

bool _isStarRocksHttpError(MobileHttpException err) {
  final code = err.statusCode;
  if (code != 400 && code != 409 && code != 502) return false;
  final body = (err.responseBody ?? '').toLowerCase();
  return body.contains('starrocks');
}

bool _hasStarRocksText(String? error) =>
    error != null && error.toLowerCase().contains('starrocks');

const Set<String> _countKeys = {
  'lines',
  'alerts',
  'cameras',
  'devices',
  'ports',
  'events',
  'agents',
  'total',
  'count',
};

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

  Future<SrqlResult> _runTrafficQuery(
    String query, {
    String? fallbackQuery,
  }) async {
    try {
      final result = await api.runSrqlQuery(
        baseUri: baseUri,
        accessToken: accessToken,
        query: query,
      );
      if (_hasStarRocksText(result.error)) {
        throw const TrafficStarRocksRequiredException();
      }
      if (result.error != null && result.error!.isNotEmpty) {
        throw TrafficQueryException(result.error!);
      }
      return result;
    } on TimeoutException {
      throw const TrafficTimeoutException();
    } on MobileHttpException catch (err) {
      if (_isStarRocksHttpError(err)) {
        throw const TrafficStarRocksRequiredException();
      }
      if (err.statusCode == 400 &&
          fallbackQuery != null &&
          fallbackQuery != query) {
        return _runTrafficQuery(fallbackQuery);
      }
      if (err.kind == MobileHttpErrorKind.timeout) {
        throw const TrafficTimeoutException();
      }
      throw TrafficQueryException(err.userMessage);
    }
  }

  Future<SrqlResult> _runTrafficTotal(DateTime start, DateTime end) {
    final primary = SrqlQueryBuilder.trafficTotal(start: start, end: end);
    final fallback =
        'in:flows ${srqlTimeRange(start, end)} '
        'stats:"sum(bytes_total) as total_bytes"';
    return _runTrafficQuery(primary, fallbackQuery: fallback);
  }

  @override
  Future<TrafficBreakdown> loadBreakdown({
    required TrafficSplit split,
    required TrafficTimeRange range,
    required DateTime now,
  }) => loadDimensionBreakdown(
    dimension: TrafficBreakdownDimension.fromSplit(split),
    range: range,
    now: now,
  );

  /// Loads a fine-grained breakdown; yesterday & time-series run best-effort.
  Future<ExtendedTrafficBreakdown> loadDimensionBreakdown({
    required TrafficBreakdownDimension dimension,
    required TrafficTimeRange range,
    required DateTime now,
  }) async {
    final window = range.windowEndingAtLastWholeMinute(now);
    const limit = 100;
    final result = await _runTrafficQuery(
      _queryForDimension(dimension, window.start, window.end, limit),
      fallbackQuery: _fallbackQueryForDimension(
        dimension,
        window.start,
        window.end,
        limit,
      ),
    );

    final items = <TrafficBarItem>[];
    var summed = BigInt.zero;
    for (var i = 0; i < result.results.length; i++) {
      final row = result.results[i];
      final bytes =
          _asBytesBigInt(row['total_bytes']) ??
          _asBytesBigInt(row['bytes_total']) ??
          BigInt.zero;
      summed += bytes;
      items.add(_barItemFromRow(dimension, row, i, bytes));
    }

    // Yesterday lookback runs independently so failures never hide today.
    BigInt? yesterdayBytes;
    try {
      final prevRes = await _runTrafficTotal(
        window.start.subtract(const Duration(days: 1)),
        window.end.subtract(const Duration(days: 1)),
      );
      if (prevRes.results.isNotEmpty) {
        yesterdayBytes = _asBytesBigInt(prevRes.results.first['total_bytes']);
      }
    } catch (_) {}

    var totalBytes = summed;
    int? exporterCount;
    try {
      final totalRes = await _runTrafficTotal(window.start, window.end);
      if (totalRes.results.isNotEmpty) {
        totalBytes =
            _asBytesBigInt(totalRes.results.first['total_bytes']) ?? summed;
        exporterCount = asInt(totalRes.results.first['exporters']);
      }
    } catch (_) {}

    final series = await _loadSeriesBestEffort(window.start, window.end, range);
    final hitLimit = result.results.length >= limit;
    final topSum = items.take(10).fold(BigInt.zero, (a, b) => a + b.bytes);

    return ExtendedTrafficBreakdown(
      split: dimension.coarseSplit,
      dimension: dimension,
      windowStart: window.start,
      windowEnd: window.end,
      totalBytes: totalBytes,
      yesterdayBytes: yesterdayBytes,
      serverHitLimit: hitLimit,
      allOthersBytes: hitLimit && totalBytes > topSum
          ? totalBytes - topSum
          : null,
      items: items,
      series: series,
      exporterCount: exporterCount,
    );
  }

  String _queryForDimension(
    TrafficBreakdownDimension dim,
    DateTime start,
    DateTime end,
    int limit,
  ) => switch (dim) {
    TrafficBreakdownDimension.receiver => SrqlQueryBuilder.trafficByReceiver(
      start: start,
      end: end,
      limit: limit,
    ),
    TrafficBreakdownDimension.sender => SrqlQueryBuilder.trafficBySender(
      start: start,
      end: end,
      limit: limit,
    ),
    TrafficBreakdownDimension.conversation =>
      SrqlQueryBuilder.trafficByConversation(
        start: start,
        end: end,
        limit: limit,
      ),
    TrafficBreakdownDimension.application =>
      SrqlQueryBuilder.trafficByApplication(
        start: start,
        end: end,
        limit: limit,
      ),
    TrafficBreakdownDimension.port => SrqlQueryBuilder.trafficByPort(
      start: start,
      end: end,
      limit: limit,
    ),
    TrafficBreakdownDimension.protocol => SrqlQueryBuilder.trafficByTransport(
      start: start,
      end: end,
      limit: limit,
    ),
    TrafficBreakdownDimension.site => SrqlQueryBuilder.trafficByExporter(
      start: start,
      end: end,
      limit: limit,
    ),
  };

  String _fallbackQueryForDimension(
    TrafficBreakdownDimension dim,
    DateTime start,
    DateTime end,
    int limit,
  ) {
    final time = srqlTimeRange(start, end);
    return switch (dim) {
      TrafficBreakdownDimension.receiver =>
        'in:flows $time stats:"sum(bytes_total) as total_bytes by dst_endpoint_ip" sort:total_bytes:desc limit:$limit',
      TrafficBreakdownDimension.sender =>
        'in:flows $time stats:"sum(bytes_total) as total_bytes by src_endpoint_ip" sort:total_bytes:desc limit:$limit',
      TrafficBreakdownDimension.conversation =>
        'in:flows $time stats:"sum(bytes_total) as total_bytes by src_endpoint_ip,dst_endpoint_ip" sort:total_bytes:desc limit:$limit',
      TrafficBreakdownDimension.application =>
        'in:flows $time stats:"sum(bytes_total) as total_bytes by app" sort:total_bytes:desc limit:$limit',
      TrafficBreakdownDimension.port =>
        'in:flows $time stats:"sum(bytes_total) as total_bytes by protocol_name,dst_endpoint_port" sort:total_bytes:desc limit:$limit',
      TrafficBreakdownDimension.protocol =>
        'in:flows $time stats:"sum(bytes_total) as total_bytes by protocol_name" sort:total_bytes:desc limit:$limit',
      TrafficBreakdownDimension.site =>
        'in:flows $time stats:"sum(bytes_total) as total_bytes by sampler_address" sort:total_bytes:desc limit:$limit',
    };
  }

  TrafficBarItem _barItemFromRow(
    TrafficBreakdownDimension dim,
    Map<String, Object?> row,
    int index,
    BigInt bytes,
  ) {
    String? geoAsn(String countryKey) {
      final c = asString(row[countryKey]);
      final asn = asInt(row['asn']);
      final parts = [
        if (c != null && c.isNotEmpty) c,
        if (asn != null && asn > 0) 'AS $asn',
      ];
      return parts.isEmpty ? null : parts.join(', ');
    }

    String? eqFilter(String key) => row[key] != null
        ? '$key:${srqlQuote(asStringOrEmpty(row[key]))}'
        : null;

    final (label, subtitle, filter) = switch (dim) {
      TrafficBreakdownDimension.receiver => (
        asStringOrEmpty(row['dst_endpoint_ip']),
        geoAsn('dst_country_iso2'),
        eqFilter('dst_endpoint_ip'),
      ),
      TrafficBreakdownDimension.sender => (
        asStringOrEmpty(row['src_endpoint_ip']),
        geoAsn('src_country_iso2'),
        eqFilter('src_endpoint_ip'),
      ),
      TrafficBreakdownDimension.conversation => (
        '${asStringOrEmpty(row['src_endpoint_ip'])} → ${asStringOrEmpty(row['dst_endpoint_ip'])}',
        null,
        eqFilter('src_endpoint_ip'),
      ),
      TrafficBreakdownDimension.application => (
        asString(row['app']) ?? 'Other',
        null,
        eqFilter('app'),
      ),
      TrafficBreakdownDimension.port => (
        '${asString(row['protocol_name']) ?? 'Port'} ${asInt(row['dst_endpoint_port']) ?? ''}'
            .trim(),
        asString(row['protocol_name']),
        row['dst_endpoint_port'] != null
            ? 'dst_endpoint_port:${asInt(row['dst_endpoint_port'])}'
            : null,
      ),
      TrafficBreakdownDimension.protocol => (
        asString(row['protocol_name']) ?? 'Other',
        null,
        eqFilter('protocol_name'),
      ),
      TrafficBreakdownDimension.site => (
        asString(row['exporter_name']) ??
            asStringOrEmpty(row['sampler_address']),
        asString(row['exporter_name']) != null &&
                asString(row['sampler_address']) !=
                    asString(row['exporter_name'])
            ? asString(row['sampler_address'])
            : null,
        eqFilter('sampler_address'),
      ),
    };

    return TrafficBarItem(
      id: 'bar_$index',
      label: label.isEmpty ? 'Unknown' : label,
      subtitle: subtitle,
      bytes: bytes,
      openable: true,
      filterClause: filter,
    );
  }

  Future<List<TrafficTimePoint>> _loadSeriesBestEffort(
    DateTime start,
    DateTime end,
    TrafficTimeRange range,
  ) async {
    try {
      final bucket =
          range == TrafficTimeRange.last15m || range == TrafficTimeRange.last1h
          ? '1m'
          : '5m';
      final res = await api.runSrqlQuery(
        baseUri: baseUri,
        accessToken: accessToken,
        query: SrqlQueryBuilder.trafficOverTime(
          start: start,
          end: end,
          bucket: bucket,
          limit: 500,
        ),
      );
      if (res.error != null && res.error!.isNotEmpty) return const [];
      final points = <TrafficTimePoint>[];
      for (final row in res.results) {
        final ts =
            asDateTime(row['bucket']) ??
            asDateTime(row['time']) ??
            asDateTime(row['timestamp']);
        if (ts == null) continue;
        final bytes =
            _asBytesBigInt(row['value']) ??
            _asBytesBigInt(row['bytes_total']) ??
            _asBytesBigInt(row['total_bytes']) ??
            _asBytesBigInt(row['sum']) ??
            BigInt.zero;
        points.add(TrafficTimePoint(timestamp: ts.toUtc(), totalBytes: bytes));
      }
      points.sort((a, b) => a.timestamp.compareTo(b.timestamp));
      return points;
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<List<FlowRecord>> loadFlows({
    required DateTime start,
    required DateTime end,
    String? filterClause,
    int limit = maxExploreListRows,
  }) async {
    final detailed = await loadDetailedFlows(
      start: start,
      end: end,
      filterClause: filterClause,
      limit: limit,
    );
    return detailed.map((e) => e.record).toList(growable: false);
  }

  /// Loads flow rows with optional geo/ASN/exporter/interface metadata.
  Future<List<DetailedFlowEntry>> loadDetailedFlows({
    required DateTime start,
    required DateTime end,
    String? filterClause,
    int limit = maxExploreListRows,
  }) async {
    final clamped = limit.clamp(1, maxExploreListRows);
    final result = await _runTrafficQuery(
      SrqlQueryBuilder.trafficFlows(
        start: start,
        end: end,
        filterClause: filterClause,
        limit: clamped,
      ),
    );
    return result.results
        .map(DetailedFlowEntry.fromJson)
        .take(clamped)
        .toList(growable: false);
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

  int _extractCount(Map<String, Object?> row) {
    for (final key in _countKeys) {
      final v = asInt(row[key]);
      if (v != null) return v;
    }
    return 0;
  }

  @override
  Future<QuestionResultsData> runQuestion(
    SentenceQuestion question, {
    required DateTime now,
  }) async {
    final srql = question.toSrql();
    final hasLimit = RegExp(r'\blimit:\d+').hasMatch(srql);
    final query = question.view.mode == QuestionViewMode.list && !hasLimit
        ? '$srql limit:$maxExploreListRows'
        : srql;

    try {
      final result = await api.runSrqlQuery(
        baseUri: baseUri,
        accessToken: accessToken,
        query: query,
      );
      if (_hasStarRocksText(result.error)) {
        throw const QuestionQueryException(
          'This server does not record flow data.',
        );
      }
      if (result.error != null && result.error!.isNotEmpty) {
        throw QuestionQueryException(result.error!);
      }

      if (question.view.mode == QuestionViewMode.group) {
        var total = 0;
        final groups = [
          for (final row in result.results)
            () {
              final count = _extractCount(row);
              total += count;
              final label = row.entries
                  .firstWhere(
                    (e) => !_countKeys.contains(e.key),
                    orElse: () => const MapEntry('label', 'Other'),
                  )
                  .value
                  ?.toString();
              return QuestionGroupBucket(
                label: (label == null || label.isEmpty) ? 'Unknown' : label,
                count: count,
              );
            }(),
        ]..sort((a, b) => b.count.compareTo(a.count));
        return QuestionResultsData(totalCount: total, groups: groups);
      }

      if (question.view.mode == QuestionViewMode.time) {
        final u = now.toUtc();
        var total = 0;
        final hourly = <QuestionHourBucket>[];
        for (final row in result.results) {
          final ts =
              asDateTime(row['bucket']) ??
              asDateTime(row['time']) ??
              asDateTime(row['timestamp']) ??
              asDateTime(row['hour']);
          if (ts == null) continue;
          final count = _extractCount(row);
          total += count;
          final b = ts.toUtc();
          hourly.add(
            QuestionHourBucket(
              hour: b,
              count: count,
              isCurrentHourIncomplete:
                  b.year == u.year &&
                  b.month == u.month &&
                  b.day == u.day &&
                  b.hour == u.hour,
            ),
          );
        }
        hourly.sort((a, b) => a.hour.compareTo(b.hour));
        return QuestionResultsData(totalCount: total, hourly: hourly);
      }

      final capped = result.results.take(maxExploreListRows).toList();
      return QuestionResultsData(totalCount: capped.length, rows: capped);
    } on QuestionQueryException {
      rethrow;
    } on TimeoutException {
      throw const QuestionQueryException(
        'This question took too long to respond. Try a shorter time range.',
      );
    } on MobileHttpException catch (err) {
      if (_isStarRocksHttpError(err)) {
        throw const QuestionQueryException(
          'This server does not record flow data.',
        );
      }
      if (err.kind == MobileHttpErrorKind.timeout) {
        throw const QuestionQueryException(
          'This question took too long to respond. Try a shorter time range.',
        );
      }
      throw QuestionQueryException(err.userMessage);
    }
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
