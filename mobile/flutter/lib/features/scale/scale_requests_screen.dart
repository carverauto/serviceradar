import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/models/json_helpers.dart';
import '../../core/models/scale_models.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'scale_shared.dart';

/// Ranking metric for the scaled Requests screen.
///
/// The displayed figure, proportional bar fill, and sort order ALL derive from
/// the exact same numeric getter on [ScaleServiceStat] / [ScaleOperationStat].
enum ScaleRequestMetric {
  errorRate('Error rate'),
  p95Ms('p95 latency'),
  p99Ms('p99 latency');

  const ScaleRequestMetric(this.label);
  final String label;
}

/// Aggregated statistics for one operation inside a service.
class ScaleOperationStat {
  const ScaleOperationStat({
    required this.operationName,
    required this.requestCount,
    required this.errorCount,
    required this.p95Ms,
    required this.p99Ms,
    this.sampleTraces = const <TraceSummary>[],
  });

  final String operationName;
  final int requestCount;
  final int errorCount;
  final double p95Ms;
  final double p99Ms;
  final List<TraceSummary> sampleTraces;

  double get errorRatePercent =>
      requestCount <= 0 ? 0.0 : (errorCount * 100.0) / requestCount;

  double valueFor(ScaleRequestMetric metric) => switch (metric) {
    ScaleRequestMetric.errorRate => errorRatePercent,
    ScaleRequestMetric.p95Ms => p95Ms,
    ScaleRequestMetric.p99Ms => p99Ms,
  };
}

/// Aggregated statistics for one root service (`in:otel_trace_summaries`).
class ScaleServiceStat {
  const ScaleServiceStat({
    required this.serviceName,
    required this.requestCount,
    required this.errorCount,
    required this.p95Ms,
    required this.p99Ms,
    this.operations = const <ScaleOperationStat>[],
  });

  final String serviceName;
  final int requestCount;
  final int errorCount;
  final double p95Ms;
  final double p99Ms;
  final List<ScaleOperationStat> operations;

  double get errorRatePercent =>
      requestCount <= 0 ? 0.0 : (errorCount * 100.0) / requestCount;

  double valueFor(ScaleRequestMetric metric) => switch (metric) {
    ScaleRequestMetric.errorRate => errorRatePercent,
    ScaleRequestMetric.p95Ms => p95Ms,
    ScaleRequestMetric.p99Ms => p99Ms,
  };

  /// Builds service stats from grouped `in:otel_trace_summaries` rows.
  ///
  /// [serviceRows] are grouped `by root_service_name` with `min_count`, so
  /// they carry server-computed `total`, `errors`, `p95_ms` and `p99_ms` for
  /// services above the sample threshold. [operationRows] are grouped
  /// `by root_service_name,root_span_name` without a threshold; services that
  /// only appear there were below `min_count` and keep their summed totals
  /// so they are counted as excluded rather than ranked.
  static List<ScaleServiceStat> fromStatsRows(
    List<Map<String, Object?>> serviceRows,
    List<Map<String, Object?>> operationRows,
  ) {
    String serviceOf(Map<String, Object?> row) {
      final name = asString(row['root_service_name'])?.trim();
      return name == null || name.isEmpty ? 'Unknown service' : name;
    }

    final opsByService = <String, List<ScaleOperationStat>>{};
    for (final row in operationRows) {
      final op = asString(row['root_span_name'])?.trim();
      opsByService
          .putIfAbsent(serviceOf(row), () => <ScaleOperationStat>[])
          .add(
            ScaleOperationStat(
              operationName: op == null || op.isEmpty
                  ? 'Unknown operation'
                  : op,
              requestCount: asInt(row['total']) ?? 0,
              errorCount: asInt(row['errors']) ?? 0,
              p95Ms: asDouble(row['p95_ms']) ?? 0,
              p99Ms: asDouble(row['p99_ms']) ?? 0,
            ),
          );
    }

    final result = <ScaleServiceStat>[];
    final seen = <String>{};
    for (final row in serviceRows) {
      final name = serviceOf(row);
      if (!seen.add(name)) continue;
      result.add(
        ScaleServiceStat(
          serviceName: name,
          requestCount: asInt(row['total']) ?? 0,
          errorCount: asInt(row['errors']) ?? 0,
          p95Ms: asDouble(row['p95_ms']) ?? 0,
          p99Ms: asDouble(row['p99_ms']) ?? 0,
          operations: opsByService[name] ?? const <ScaleOperationStat>[],
        ),
      );
    }
    for (final entry in opsByService.entries) {
      if (seen.contains(entry.key)) continue;
      result.add(
        ScaleServiceStat(
          serviceName: entry.key,
          requestCount: entry.value.fold<int>(
            0,
            (sum, op) => sum + op.requestCount,
          ),
          errorCount: entry.value.fold<int>(
            0,
            (sum, op) => sum + op.errorCount,
          ),
          p95Ms: 0,
          p99Ms: 0,
          operations: entry.value,
        ),
      );
    }
    return result;
  }

  /// Aggregates raw [TraceSummary] rows into per-service and per-operation
  /// stats for convenience or client-side preview.
  static List<ScaleServiceStat> aggregateTraces(List<TraceSummary> traces) {
    final byService = <String, List<TraceSummary>>{};
    for (final trace in traces) {
      final svc = (trace.rootServiceName?.trim().isNotEmpty == true)
          ? trace.rootServiceName!.trim()
          : 'Unknown service';
      byService.putIfAbsent(svc, () => <TraceSummary>[]).add(trace);
    }

    final result = <ScaleServiceStat>[];
    for (final entry in byService.entries) {
      final list = entry.value;
      final durations =
          list.map((t) => t.durationMs).whereType<double>().toList()..sort();
      final errors = list.where((t) => t.hasError).length;

      final byOp = <String, List<TraceSummary>>{};
      for (final trace in list) {
        final op = (trace.rootSpanName?.trim().isNotEmpty == true)
            ? trace.rootSpanName!.trim()
            : 'Unknown operation';
        byOp.putIfAbsent(op, () => <TraceSummary>[]).add(trace);
      }

      final ops = byOp.entries.map((opEntry) {
        final opDurations =
            opEntry.value.map((t) => t.durationMs).whereType<double>().toList()
              ..sort();
        return ScaleOperationStat(
          operationName: opEntry.key,
          requestCount: opEntry.value.length,
          errorCount: opEntry.value.where((t) => t.hasError).length,
          p95Ms: _percentile(opDurations, 0.95),
          p99Ms: _percentile(opDurations, 0.99),
          sampleTraces: opEntry.value,
        );
      }).toList();

      result.add(
        ScaleServiceStat(
          serviceName: entry.key,
          requestCount: list.length,
          errorCount: errors,
          p95Ms: _percentile(durations, 0.95),
          p99Ms: _percentile(durations, 0.99),
          operations: ops,
        ),
      );
    }
    return result;
  }

  static double _percentile(List<double> sortedValues, double p) {
    if (sortedValues.isEmpty) return 0.0;
    final idx = ((sortedValues.length - 1) * p).round().clamp(
      0,
      sortedValues.length - 1,
    );
    return sortedValues[idx];
  }
}

/// Formats a request ranking figure matching [ScaleRequestMetric].
String formatRequestMetricValue(double value, ScaleRequestMetric metric) {
  return switch (metric) {
    ScaleRequestMetric.errorRate => '${value.toStringAsFixed(1)}%',
    ScaleRequestMetric.p95Ms || ScaleRequestMetric.p99Ms =>
      value >= 1000
          ? '${(value / 1000).toStringAsFixed(2)} s'
          : '${value.toStringAsFixed(0)} ms',
  };
}

/// Scaled Requests overview (`in:otel_trace_summaries`).
///
/// Key invariants:
/// - Enforces and visibly states a minimum sample threshold (default 1,000
///   requests in the last hour).
/// - Displayed figure, bar fill, and sort order all use the exact same number.
/// - Services below the threshold are excluded from rankings and counted in
///   the grey unknowns note beneath the headline.
class ScaleRequestsScreen extends StatefulWidget {
  const ScaleRequestsScreen({
    super.key,
    required this.services,
    this.minSamples = 1000,
    this.windowLabel = 'in the last hour',
    this.initialMetric = ScaleRequestMetric.errorRate,
    this.staleSince,
    this.offline = false,
  });

  final List<ScaleServiceStat> services;
  final int minSamples;
  final String windowLabel;
  final ScaleRequestMetric initialMetric;
  final DateTime? staleSince;
  final bool offline;

  @override
  State<ScaleRequestsScreen> createState() => _ScaleRequestsScreenState();
}

class _ScaleRequestsScreenState extends State<ScaleRequestsScreen> {
  final TextEditingController _searchController = TextEditingController();
  late ScaleRequestMetric _metric;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _metric = widget.initialMetric;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final q = _query.trim().toLowerCase();
    final matchedServices = q.isEmpty
        ? widget.services
        : widget.services.where((s) {
            if (s.serviceName.toLowerCase().contains(q)) return true;
            return s.operations.any(
              (op) => op.operationName.toLowerCase().contains(q),
            );
          }).toList();
    final eligible =
        matchedServices
            .where((s) => s.requestCount >= widget.minSamples)
            .toList()
          ..sort((a, b) => b.valueFor(_metric).compareTo(a.valueFor(_metric)));
    final excludedCount = matchedServices.length - eligible.length;

    final totalRequests = matchedServices.fold<int>(
      0,
      (sum, s) => sum + s.requestCount,
    );
    final totalErrors = matchedServices.fold<int>(
      0,
      (sum, s) => sum + s.errorCount,
    );
    final overallErrorPct = totalRequests <= 0
        ? 0.0
        : (totalErrors * 100.0) / totalRequests;

    final maxMetricValue = eligible.isEmpty
        ? 1.0
        : math.max(
            eligible.first.valueFor(_metric),
            _metric == ScaleRequestMetric.errorRate ? 0.1 : 1.0,
          );

    final thresholdNote =
        'Services with at least ${formatScaleCount(widget.minSamples)} requests ${widget.windowLabel}';

    final unknowns = <String>[
      thresholdNote,
      if (excludedCount > 0)
        '${formatScaleCount(excludedCount)} ${excludedCount == 1 ? 'service was' : 'services were'} below ${formatScaleCount(widget.minSamples)} requests and excluded from rankings',
    ];

    final failingCount = eligible
        .where((s) => s.errorRatePercent >= 1.0)
        .length;
    final headline = failingCount > 0
        ? '${formatScaleCount(failingCount)} ${failingCount == 1 ? 'service is' : 'services are'} failing above 1%'
        : '${formatScaleCount(totalRequests)} requests · ${overallErrorPct.toStringAsFixed(1)}% failed';

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          ScaleTopBar(
            searchController: _searchController,
            searchHint: 'Search a service or request',
            onSearchChanged: (value) => setState(() => _query = value),
          ),
          if (widget.offline || widget.staleSince != null)
            ShiftStaleBanner(since: widget.staleSince, offline: widget.offline),
          Expanded(
            child: widget.services.isEmpty
                ? const ShiftEmptyView(
                    title: 'No requests recorded',
                    message:
                        'Trace summaries appear here once services emit spans.',
                  )
                : matchedServices.isEmpty
                ? ScaleNoMatchesView(query: _query)
                : ListView(
                    padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
                    children: <Widget>[
                      ScaleHeadline(
                        headline: headline,
                        detail:
                            '${formatScaleCount(totalRequests)} total · ${formatScaleCount(totalErrors)} failed ${widget.windowLabel}',
                        unknownsNotes: unknowns,
                        accentColor: failingCount > 0
                            ? palette.status.critical.foreground
                            : null,
                      ),
                      ScaleFilterBar<ScaleRequestMetric>(
                        options: ScaleRequestMetric.values,
                        selected: _metric,
                        labelOf: (m) => m.label,
                        onSelected: (m) => setState(() => _metric = m),
                      ),
                      const ShiftSectionHeader(title: 'Services ranked'),
                      if (eligible.isEmpty)
                        ScaleSectionSurface(
                          children: <Widget>[
                            ScaleSummaryRow(
                              title:
                                  'No service reached ${formatScaleCount(widget.minSamples)} requests',
                              subtitle: widget.windowLabel,
                            ),
                          ],
                        )
                      else
                        ScaleSectionSurface(
                          children: <Widget>[
                            for (
                              var i = 0;
                              i < eligible.length;
                              i++
                            ) ...<Widget>[
                              if (i > 0) const ShiftHairlineDivider(),
                              _buildServiceRow(
                                palette,
                                eligible[i],
                                maxMetricValue,
                              ),
                            ],
                          ],
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildServiceRow(
    ShiftPalette palette,
    ScaleServiceStat service,
    double maxMetricValue,
  ) {
    final val = service.valueFor(_metric);
    final formatted = formatRequestMetricValue(val, _metric);
    final barColor = switch (_metric) {
      ScaleRequestMetric.errorRate =>
        val >= 1.0 ? palette.status.critical.fill : palette.colors.brandFill,
      ScaleRequestMetric.p95Ms || ScaleRequestMetric.p99Ms =>
        val >= 1000.0 ? palette.status.warning.fill : palette.chart[0],
    };

    return ScaleMetricBarRow(
      key: ValueKey<String>('scale_request_service_${service.serviceName}'),
      label: service.serviceName,
      subtitle:
          '${formatScaleCount(service.requestCount)} req · ${formatScaleCount(service.errorCount)} failed',
      value: val,
      maxValue: maxMetricValue,
      formattedValue: formatted,
      barColor: barColor,
      trailing: service.operations.isNotEmpty
          ? ShiftTrailing.chevron
          : ShiftTrailing.none,
      onTap: service.operations.isNotEmpty
          ? () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => ScaleServiceOperationsScreen(
                  service: service,
                  metric: _metric,
                  minSamples: widget.minSamples,
                  windowLabel: widget.windowLabel,
                ),
              ),
            )
          : null,
    );
  }
}

/// Operations drill-in page for a single service.
class ScaleServiceOperationsScreen extends StatelessWidget {
  const ScaleServiceOperationsScreen({
    super.key,
    required this.service,
    required this.metric,
    required this.minSamples,
    required this.windowLabel,
  });

  final ScaleServiceStat service;
  final ScaleRequestMetric metric;
  final int minSamples;
  final String windowLabel;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final sortedOps = List<ScaleOperationStat>.from(service.operations)
      ..sort((a, b) => b.valueFor(metric).compareTo(a.valueFor(metric)));
    final maxVal = sortedOps.isEmpty
        ? 1.0
        : math.max(
            sortedOps.first.valueFor(metric),
            metric == ScaleRequestMetric.errorRate ? 0.1 : 1.0,
          );

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          ScaleTopBar(title: service.serviceName),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
              children: <Widget>[
                ScaleHeadline(
                  headline:
                      '${formatScaleCount(service.requestCount)} requests · ${formatRequestMetricValue(service.valueFor(metric), metric)} ${metric.label.toLowerCase()}',
                  detail:
                      '${formatScaleCount(service.errorCount)} failed $windowLabel',
                  unknownsNotes: <String>[
                    'Ranked by ${metric.label.toLowerCase()} using the same figure, bar, and sort order',
                  ],
                ),
                const ShiftSectionHeader(title: 'Operations'),
                ScaleSectionSurface(
                  children: <Widget>[
                    for (var i = 0; i < sortedOps.length; i++) ...<Widget>[
                      if (i > 0) const ShiftHairlineDivider(),
                      ScaleMetricBarRow(
                        label: sortedOps[i].operationName,
                        subtitle:
                            '${formatScaleCount(sortedOps[i].requestCount)} req · ${formatScaleCount(sortedOps[i].errorCount)} failed',
                        value: sortedOps[i].valueFor(metric),
                        maxValue: maxVal,
                        formattedValue: formatRequestMetricValue(
                          sortedOps[i].valueFor(metric),
                          metric,
                        ),
                        barColor:
                            metric == ScaleRequestMetric.errorRate &&
                                sortedOps[i].errorRatePercent >= 1.0
                            ? palette.status.critical.fill
                            : palette.chart[0],
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
