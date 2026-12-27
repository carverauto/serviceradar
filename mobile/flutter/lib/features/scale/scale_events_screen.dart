import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/models/json_helpers.dart';
import '../../core/models/scale_models.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'event_detail_screen.dart';
import 'scale_shared.dart';

/// Selectable time window for the scaled Events overview.
enum ScaleEventTimeRange {
  last1h('1h', Duration(hours: 1)),
  last24h('24h', Duration(hours: 24)),
  last7d('7d', Duration(days: 7)),
  last30d('30d', Duration(days: 30));

  const ScaleEventTimeRange(this.label, this.duration);
  final String label;
  final Duration duration;
}

/// Grouping axis for the scaled Events overview.
enum ScaleEventGroupBy {
  severityId('Severity'),
  logName('Log name'),
  device('Device');

  const ScaleEventGroupBy(this.label);
  final String label;
}

/// Enriched event record with numeric `severity_id` and optional baseline
/// count for unusual-volume detection.
class ScaleEventRecord {
  const ScaleEventRecord({
    required this.event,
    required this.severityId,
    this.count = 1,
    this.baselineCount,
    this.aggregated = false,
    this.raw = const <String, Object?>{},
  });

  /// Parses either a grouped `in:events` stats row (`events` count by
  /// `severity_id`, `log_name`, `device`) or a raw event row from older
  /// servers.
  factory ScaleEventRecord.fromRow(Map<String, Object?> row) {
    final severityId = asInt(row['severity_id']) ?? 0;
    final count = asInt(row['events']);
    if (count == null) {
      final parsed = NetworkEvent.fromJson(row);
      final topHost =
          asString(row['device_hostname']) ??
          asString(row['hostname']) ??
          asString(row['host']);
      final event =
          (parsed.deviceHostname?.trim().isNotEmpty == true ||
              topHost == null ||
              topHost.trim().isEmpty ||
              isRawSrDeviceId(topHost))
          ? parsed
          : NetworkEvent(
              id: parsed.id,
              message: parsed.message,
              severity: parsed.severity,
              status: parsed.status,
              activityName: parsed.activityName,
              logName: parsed.logName,
              deviceUid: parsed.deviceUid,
              deviceHostname: topHost.trim(),
              traceId: parsed.traceId,
              time: parsed.time,
            );
      return ScaleEventRecord(
        event: event,
        severityId: severityId,
        raw: Map<String, Object?>.unmodifiable(row),
      );
    }
    final logName = asString(row['log_name']);
    final device = asString(row['device'])?.trim();
    final deviceUid = device == null || device.isEmpty || device == 'Unknown'
        ? null
        : device;
    return ScaleEventRecord(
      event: NetworkEvent(
        id: '$severityId|${logName ?? ''}|${deviceUid ?? ''}',
        logName: logName,
        deviceUid: deviceUid,
      ),
      severityId: severityId,
      count: count,
      aggregated: true,
    );
  }

  final NetworkEvent event;

  /// Canonical OCSF-style numeric severity (e.g. 5=Critical/Fatal, 4=High,
  /// 3=Medium/Warning, 2=Low, 1=Info, 0=Unknown).
  final int severityId;
  final int count;
  final int? baselineCount;
  final bool aggregated;
  final Map<String, Object?> raw;

  ScaleEventRecord withDeviceHostname(String hostname) {
    final trimmed = hostname.trim();
    if (trimmed.isEmpty || isRawSrDeviceId(trimmed)) return this;
    return ScaleEventRecord(
      event: NetworkEvent(
        id: event.id,
        message: event.message,
        severity: event.severity,
        status: event.status,
        activityName: event.activityName,
        logName: event.logName,
        deviceUid: event.deviceUid,
        deviceHostname: trimmed,
        traceId: event.traceId,
        time: event.time,
      ),
      severityId: severityId,
      count: count,
      baselineCount: baselineCount,
      aggregated: aggregated,
      raw: raw,
    );
  }

  String get severityLabel => switch (severityId) {
    >= 5 => 'Critical',
    4 => 'High',
    3 => 'Medium',
    2 => 'Low',
    1 => 'Info',
    _ => 'Unknown',
  };

  String get displayLogName => (event.logName?.trim().isNotEmpty == true)
      ? event.logName!.trim()
      : (event.activityName?.trim().isNotEmpty == true
            ? event.activityName!.trim()
            : 'General event');

  String get displayDevice => formatDisplayDeviceLabel(
    hostname: event.deviceHostname,
    deviceUid: event.deviceUid,
  );

  bool get isUnusual {
    final base = baselineCount;
    if (base == null) return false;
    return count >= base * 2 && (count - base) >= 20;
  }
}

/// Scaled Events overview grouped by `severity_id`, `log_name`, or `device`
/// over a selectable time range with worst-first proportional bars and an
/// aligned `"now"` timeline.
class ScaleEventsScreen extends StatefulWidget {
  const ScaleEventsScreen({
    super.key,
    required this.events,
    this.now,
    this.initialRange = ScaleEventTimeRange.last24h,
    this.initialGroupBy = ScaleEventGroupBy.logName,
    this.staleSince,
    this.offline = false,
    this.onRangeChanged,
    this.onEventTap,
  });

  final List<ScaleEventRecord> events;
  final DateTime? now;
  final ScaleEventTimeRange initialRange;
  final ScaleEventGroupBy initialGroupBy;
  final DateTime? staleSince;
  final bool offline;
  final ValueChanged<ScaleEventTimeRange>? onRangeChanged;
  final ValueChanged<ScaleEventRecord>? onEventTap;

  @override
  State<ScaleEventsScreen> createState() => _ScaleEventsScreenState();
}

class _ScaleEventsScreenState extends State<ScaleEventsScreen> {
  final TextEditingController _searchController = TextEditingController();
  late ScaleEventTimeRange _range;
  late ScaleEventGroupBy _groupBy;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _range = widget.initialRange;
    _groupBy = widget.initialGroupBy;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  DateTime get _now => (widget.now ?? DateTime.now()).toUtc();

  List<ScaleEventRecord> get _inRange {
    final cutoff = _now.subtract(_range.duration);
    final q = _query.trim().toLowerCase();
    return widget.events.where((e) {
      final t = e.event.time;
      if (t != null && t.toUtc().isBefore(cutoff)) return false;
      if (q.isEmpty) return true;
      final hay =
          '${e.event.message ?? ''} ${e.displayLogName} ${e.displayDevice} ${e.severityLabel}'
              .toLowerCase();
      return hay.contains(q);
    }).toList();
  }

  String _groupKey(ScaleEventRecord record, ScaleEventGroupBy axis) {
    return switch (axis) {
      ScaleEventGroupBy.severityId => record.severityLabel,
      ScaleEventGroupBy.logName => record.displayLogName,
      ScaleEventGroupBy.device => record.displayDevice,
    };
  }

  String _secondaryKey(ScaleEventRecord record) {
    return switch (_groupBy) {
      ScaleEventGroupBy.severityId => record.displayLogName,
      ScaleEventGroupBy.logName => record.displayDevice,
      ScaleEventGroupBy.device => record.displayLogName,
    };
  }

  String _secondaryAxisLabel() {
    return switch (_groupBy) {
      ScaleEventGroupBy.severityId => 'log name',
      ScaleEventGroupBy.logName => 'device',
      ScaleEventGroupBy.device => 'log name',
    };
  }

  int _worstSeverityId(List<ScaleEventRecord> list) {
    var best = 0;
    for (final item in list) {
      if (item.severityId > best) best = item.severityId;
    }
    return best;
  }

  int _sumCounts(List<ScaleEventRecord> list) =>
      list.fold<int>(0, (sum, e) => sum + e.count);

  Color _severityColor(ShiftPalette palette, int severityId) {
    if (severityId >= 5) return palette.status.critical.fill;
    if (severityId == 4) return palette.status.critical.foreground;
    if (severityId == 3) return palette.status.warning.fill;
    if (severityId == 2) return palette.colors.muted;
    if (severityId == 1) return palette.chart[0];
    return palette.status.unknown.fill;
  }

  List<int> _timelineBuckets(List<ScaleEventRecord> events, int bucketCount) {
    final buckets = List<int>.filled(bucketCount, 0);
    final end = _now;
    final start = end.subtract(_range.duration);
    final spanMs = math.max(_range.duration.inMilliseconds, 1);

    for (final item in events) {
      final t = item.event.time?.toUtc();
      if (t == null) continue;
      final offsetMs = t.difference(start).inMilliseconds;
      if (offsetMs < 0 || offsetMs > spanMs) continue;
      final idx = math.min(
        bucketCount - 1,
        (offsetMs / spanMs * bucketCount).floor(),
      );
      buckets[idx] += item.count;
    }
    return buckets;
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final records = _inRange;
    final totalEvents = _sumCounts(records);
    final criticalEvents = records.where((e) => e.severityId >= 5).toList();
    final criticalTotal = _sumCounts(criticalEvents);
    final unusualEvents = records.where((e) => e.isUnusual).toList();
    final missingDeviceCount = records
        .where(
          (e) =>
              (e.event.deviceUid == null ||
                  e.event.deviceUid!.trim().isEmpty) &&
              (e.event.deviceHostname == null ||
                  e.event.deviceHostname!.trim().isEmpty),
        )
        .length;
    final missingTimeCount = records
        .where((e) => !e.aggregated && e.event.time == null)
        .length;
    final hasTimeline = records.any((e) => e.event.time != null);

    final grouped = <String, List<ScaleEventRecord>>{};
    for (final item in records) {
      final key = _groupKey(item, _groupBy);
      grouped.putIfAbsent(key, () => <ScaleEventRecord>[]).add(item);
    }
    // Always worst severity first, then total count descending.
    final sortedKeys = grouped.keys.toList()
      ..sort((a, b) {
        final sevCmp = _worstSeverityId(grouped[b]!)
            .compareTo(_worstSeverityId(grouped[a]!));
        if (sevCmp != 0) return sevCmp;
        return _sumCounts(grouped[b]!).compareTo(_sumCounts(grouped[a]!));
      });
    final maxGroupTotal = sortedKeys.isEmpty
        ? 1
        : sortedKeys.map((k) => _sumCounts(grouped[k]!)).reduce(math.max);

    final startTime = _now.subtract(_range.duration);
    final startLabel =
        _range == ScaleEventTimeRange.last1h ||
            _range == ScaleEventTimeRange.last24h
        ? formatScaleHourMinute(startTime.toLocal())
        : '-${_range.label}';
    final buckets = _timelineBuckets(records, 24);

    final unknowns = <String>[
      if (missingDeviceCount > 0)
        '${formatScaleCount(missingDeviceCount)} event groups lack a device name',
      if (missingTimeCount > 0)
        '${formatScaleCount(missingTimeCount)} event groups lack a timestamp',
    ];

    final headline = criticalTotal > 0
        ? '${formatScaleCount(criticalTotal)} critical events in last ${_range.label}'
        : '${formatScaleCount(totalEvents)} events in last ${_range.label}';

    final maxUnusualValue = unusualEvents.isEmpty
        ? 1.0
        : unusualEvents
              .map((e) => math.max(e.count, e.baselineCount ?? 0).toDouble())
              .reduce(math.max);

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          ScaleTopBar(
            searchController: _searchController,
            searchHint: 'Search events',
            onSearchChanged: (value) => setState(() => _query = value),
          ),
          if (widget.offline || widget.staleSince != null)
            ShiftStaleBanner(since: widget.staleSince, offline: widget.offline),
          ScaleFilterBar<ScaleEventTimeRange>(
            options: ScaleEventTimeRange.values,
            selected: _range,
            labelOf: (r) => r.label,
            onSelected: (r) {
              setState(() => _range = r);
              widget.onRangeChanged?.call(r);
            },
          ),
          Expanded(
            child: records.isEmpty
                ? (_query.trim().isNotEmpty
                      ? ScaleNoMatchesView(query: _query)
                      : ShiftEmptyView(
                          title: 'No events in last ${_range.label}',
                          message: 'Try a wider time range.',
                        ))
                : ListView(
                    padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
                    children: <Widget>[
                      ScaleHeadline(
                        headline: headline,
                        detail:
                            '${formatScaleCount(totalEvents)} events across ${formatScaleCount(grouped.length)} groups',
                        unknownsNotes: unknowns,
                        accentColor: criticalTotal > 0
                            ? palette.status.critical.foreground
                            : null,
                      ),
                      // Aligned timeline strip with "now" exactly 20pt from right edge.
                      if (hasTimeline)
                        ColoredBox(
                          color: palette.colors.surface,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              vertical: ShiftSpacing.medium,
                            ),
                            child: Column(
                              children: <Widget>[
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: ShiftSpacing.side,
                                  ),
                                  child: SizedBox(
                                    height: 44,
                                    width: double.infinity,
                                    child: CustomPaint(
                                      painter: _EventVolumePainter(
                                        buckets: buckets,
                                        barColor: palette.chart[0],
                                        trackColor: palette.colors.subtle,
                                      ),
                                    ),
                                  ),
                                ),
                                AlignedTimelineAxis(
                                  startLabel: startLabel,
                                  endLabel: 'now',
                                  showTrack: true,
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (criticalEvents.isNotEmpty) ...<Widget>[
                        const ShiftSectionHeader(title: 'Critical events'),
                        ScaleSectionSurface(
                          children: <Widget>[
                            for (
                              var i = 0;
                              i < criticalEvents.length && i < 8;
                              i++
                            ) ...<Widget>[
                              if (i > 0) const ShiftHairlineDivider(),
                              _buildEventRow(palette, criticalEvents[i]),
                            ],
                          ],
                        ),
                      ],
                      if (unusualEvents.isNotEmpty) ...<Widget>[
                        const ScaleSectionHeaderRow(
                          title: 'More than yesterday',
                          trailing: ScaleComparisonLegend(
                            nowLabel: 'now',
                            baselineLabel: 'yesterday',
                          ),
                        ),
                        ScaleSectionSurface(
                          children: <Widget>[
                            for (
                              var i = 0;
                              i < unusualEvents.length;
                              i++
                            ) ...<Widget>[
                              if (i > 0) const ShiftHairlineDivider(),
                              _buildComparisonRow(
                                palette,
                                unusualEvents[i],
                                maxUnusualValue,
                              ),
                            ],
                          ],
                        ),
                      ],
                      const ShiftSectionHeader(title: 'Grouped events'),
                      ScaleFilterBar<ScaleEventGroupBy>(
                        options: ScaleEventGroupBy.values,
                        selected: _groupBy,
                        labelOf: (axis) => axis.label,
                        onSelected: (axis) => setState(() => _groupBy = axis),
                      ),
                      ScaleSectionSurface(
                        children: <Widget>[
                          for (
                            var i = 0;
                            i < sortedKeys.length;
                            i++
                          ) ...<Widget>[
                            if (i > 0) const ShiftHairlineDivider(),
                            _buildGroup(
                              palette,
                              sortedKeys[i],
                              grouped[sortedKeys[i]]!,
                              maxGroupTotal,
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

  Widget _buildGroup(
    ShiftPalette palette,
    String key,
    List<ScaleEventRecord> items,
    int maxGroupTotal,
  ) {
    final total = _sumCounts(items);
    final worstId = _worstSeverityId(items);
    return ExpandableScaleGroup<ScaleEventRecord>(
      title: key,
      subtitle: items
          .firstWhere((e) => e.severityId == worstId, orElse: () => items.first)
          .severityLabel,
      totalCount: total,
      countOf: (e) => e.count,
      fraction: maxGroupTotal <= 0 ? 0 : total / maxGroupTotal,
      barColor: _severityColor(palette, worstId),
      members: items
          .map(
            (e) => ScaleGroupMember<ScaleEventRecord>(
              id: e.event.id,
              item: e,
              searchText:
                  '${e.event.message ?? ''} ${e.displayLogName} ${e.displayDevice} ${e.severityLabel}',
            ),
          )
          .toList(),
      memberBuilder: (ctx, item) => _buildEventRow(palette, item),
      subGroupAxisLabel: _secondaryAxisLabel(),
      subGroupKeyOf: _secondaryKey,
      searchHint: 'Search events in $key',
    );
  }

  Widget _buildComparisonRow(
    ShiftPalette palette,
    ScaleEventRecord record,
    double maxValue,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: ShiftSpacing.side,
        vertical: 12,
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: _severityColor(palette, record.severityId),
            ),
          ),
          const SizedBox(width: ShiftSpacing.small),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  record.displayLogName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ShiftTypography.body.toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Usually ${formatScaleCount(record.baselineCount!)} · ${record.severityLabel}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ShiftTypography.caption.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: ShiftSpacing.small),
          ScaleDualBar(
            nowValue: record.count.toDouble(),
            baselineValue: record.baselineCount!.toDouble(),
            maxValue: maxValue,
          ),
          const SizedBox(width: ShiftSpacing.small),
          SizedBox(
            width: 48,
            child: Text(
              formatScaleCount(record.count),
              textAlign: TextAlign.right,
              style: ShiftTypography.narrow.rowFigure.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _openEvent(ScaleEventRecord record) {
    if (record.aggregated) return;
    if (widget.onEventTap != null) {
      widget.onEventTap!(record);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => EventDetailScreen(
          id: record.event.id,
          title: record.event.message?.trim().isNotEmpty == true
              ? record.event.message!.trim()
              : record.displayLogName,
          severity: record.event.severity ?? record.severityLabel,
          severityId: record.severityId,
          timestamp: record.event.time ?? _now,
          source:
              asString(record.raw['host']) ?? asString(record.raw['source']),
          deviceUid: record.event.deviceUid,
          deviceHostname: record.event.deviceHostname,
          raw: record.raw,
          now: _now,
        ),
      ),
    );
  }

  Widget _buildEventRow(ShiftPalette palette, ScaleEventRecord record) {
    final title = record.event.message?.trim().isNotEmpty == true
        ? record.event.message!.trim()
        : record.displayLogName;
    final age = formatScaleAge(record.event.time, _now);
    final subtitle = <String>[
      record.severityLabel,
      record.displayDevice,
      if (age.isNotEmpty) age,
    ].join(' · ');

    return ShiftRow(
      title: title,
      subtitle: subtitle,
      value: record.aggregated || record.count > 1
          ? formatScaleCount(record.count)
          : null,
      leading: Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: _severityColor(palette, record.severityId),
        ),
      ),
      trailing: record.aggregated ? ShiftTrailing.none : ShiftTrailing.chevron,
      onTap: record.aggregated ? null : () => _openEvent(record),
    );
  }
}

class _EventVolumePainter extends CustomPainter {
  const _EventVolumePainter({
    required this.buckets,
    required this.barColor,
    required this.trackColor,
  });

  final List<int> buckets;
  final Color barColor;
  final Color trackColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (buckets.isEmpty) return;
    final maxVal = buckets.reduce(math.max);
    final gap = 2.0;
    final barWidth = math.max(
      1.0,
      (size.width - gap * (buckets.length - 1)) / buckets.length,
    );
    final trackPaint = Paint()..color = trackColor;
    final barPaint = Paint()..color = barColor;

    for (var i = 0; i < buckets.length; i++) {
      final left = i * (barWidth + gap);
      final value = buckets[i];
      if (value <= 0 || maxVal <= 0) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(left, size.height - 2, barWidth, 2),
            const Radius.circular(1),
          ),
          trackPaint,
        );
        continue;
      }
      final h = math.max(3.0, (value / maxVal) * size.height);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, size.height - h, barWidth, h),
          const Radius.circular(1.5),
        ),
        barPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _EventVolumePainter oldDelegate) {
    return oldDelegate.buckets != buckets || oldDelegate.barColor != barColor;
  }
}
