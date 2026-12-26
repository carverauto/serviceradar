import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'scale_anomaly_detail.dart';
import 'scale_shared.dart';

export 'scale_anomaly_detail.dart';

/// Status filter for the scaled Anomalies overview.
enum ScaleAnomalyStatusFilter {
  open('Open'),
  allRecent('All recent');

  const ScaleAnomalyStatusFilter(this.label);
  final String label;
}

/// Grouping axis for the scaled Anomalies overview.
enum ScaleAnomalyGroupBy {
  severity('Severity'),
  metricClass('Metric class'),
  device('Device');

  const ScaleAnomalyGroupBy(this.label);
  final String label;
}

/// Scaled Anomalies overview grouped by severity, metric class, or device,
/// showing distinct device counts and opening a centered evidence chart.
class ScaleAnomaliesScreen extends StatefulWidget {
  const ScaleAnomaliesScreen({
    super.key,
    required this.anomalies,
    this.now,
    this.initialGroupBy = ScaleAnomalyGroupBy.device,
    this.staleSince,
    this.offline = false,
    this.loadEvidence,
    this.onOpenDevice,
  });

  final List<ScaleAnomalyItem> anomalies;
  final DateTime? now;
  final ScaleAnomalyGroupBy initialGroupBy;
  final DateTime? staleSince;
  final bool offline;
  final Future<ScaleAnomalyItem> Function(ScaleAnomalyItem item)? loadEvidence;
  final ValueChanged<String>? onOpenDevice;

  @override
  State<ScaleAnomaliesScreen> createState() => _ScaleAnomaliesScreenState();
}

class _ScaleAnomaliesScreenState extends State<ScaleAnomaliesScreen> {
  final TextEditingController _searchController = TextEditingController();
  late ScaleAnomalyGroupBy _groupBy;
  late ScaleAnomalyStatusFilter _statusFilter;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _groupBy = widget.initialGroupBy;
    _statusFilter = _initialStatusFilter(widget.anomalies);
  }

  static ScaleAnomalyStatusFilter _initialStatusFilter(
    List<ScaleAnomalyItem> anomalies,
  ) {
    final hasOpen = anomalies.any((a) => a.episode.isOpen);
    if (!hasOpen && anomalies.isNotEmpty) {
      return ScaleAnomalyStatusFilter.allRecent;
    }
    return ScaleAnomalyStatusFilter.open;
  }

  static String _statusLabel(String rawStatus) {
    return switch (rawStatus.trim().toLowerCase()) {
      'open' => 'Open',
      'cleared' => 'Cleared',
      'stale_closed' => 'Closed',
      'closed' => 'Closed',
      '' => 'Unknown',
      final other =>
        other[0].toUpperCase() + other.substring(1).replaceAll('_', ' '),
    };
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  DateTime get _now => (widget.now ?? DateTime.now()).toUtc();

  String _groupKey(ScaleAnomalyItem item, ScaleAnomalyGroupBy axis) {
    return switch (axis) {
      ScaleAnomalyGroupBy.severity => item.displaySeverity,
      ScaleAnomalyGroupBy.metricClass => item.displayMetricClass,
      ScaleAnomalyGroupBy.device => item.displayDevice,
    };
  }

  String _secondaryKey(ScaleAnomalyItem item) {
    return switch (_groupBy) {
      ScaleAnomalyGroupBy.severity => item.displayDevice,
      ScaleAnomalyGroupBy.metricClass => item.displayDevice,
      ScaleAnomalyGroupBy.device => item.displayMetricClass,
    };
  }

  String _secondaryAxisLabel() {
    return switch (_groupBy) {
      ScaleAnomalyGroupBy.severity => 'device',
      ScaleAnomalyGroupBy.metricClass => 'device',
      ScaleAnomalyGroupBy.device => 'metric class',
    };
  }

  int _distinctDeviceCount(Iterable<ScaleAnomalyItem> items) {
    final ids = <String>{};
    for (final item in items) {
      final key = item.episode.deviceUid?.trim();
      if (key != null && key.isNotEmpty) ids.add(key);
    }
    return ids.length;
  }

  int _worstRank(Iterable<ScaleAnomalyItem> items) {
    var best = 0;
    for (final item in items) {
      if (item.severityRank > best) best = item.severityRank;
    }
    return best;
  }

  Color _severityColor(ShiftPalette palette, int rank) {
    if (rank >= 3) return palette.status.critical.fill;
    if (rank == 2) return palette.status.warning.fill;
    if (rank == 1) return palette.colors.muted;
    return palette.status.unknown.fill;
  }

  void _openDetail(ScaleAnomalyItem item) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) {
          final load = widget.loadEvidence;
          if (load == null) {
            return ScaleAnomalyDetailScreen(
              item: item,
              now: _now,
              onOpenDevice: widget.onOpenDevice,
            );
          }
          return ScaleAnomalyDetailLoader(
            item: item,
            loadEvidence: load,
            now: _now,
            onOpenDevice: widget.onOpenDevice,
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final q = _query.trim().toLowerCase();
    final showingAllRecent =
        _statusFilter == ScaleAnomalyStatusFilter.allRecent;
    final allOpenCount = widget.anomalies.where((a) => a.episode.isOpen).length;
    final endedCount = widget.anomalies.length - allOpenCount;
    final visible =
        widget.anomalies.where((a) {
          if (!showingAllRecent && !a.episode.isOpen) return false;
          if (q.isEmpty) return true;
          final hay =
              '${a.displayTitle} ${a.displayDevice} ${a.displayMetricClass} ${a.displaySeverity} ${a.episode.status} ${_statusLabel(a.episode.status)}'
                  .toLowerCase();
          return hay.contains(q);
        }).toList()..sort((a, b) {
          if (showingAllRecent && a.episode.isOpen != b.episode.isOpen) {
            return a.episode.isOpen ? -1 : 1;
          }
          final rankCmp = b.severityRank.compareTo(a.severityRank);
          if (rankCmp != 0) return rankCmp;
          final timeA =
              a.episode.lastSeenAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final timeB =
              b.episode.lastSeenAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          return timeB.compareTo(timeA);
        });
    final distinctDevices = _distinctDeviceCount(visible);
    final missingBaselineCount = visible
        .where((a) => a.usualValue == null || a.currentValue == null)
        .length;
    final missingDeviceCount = visible
        .where(
          (a) =>
              a.episode.deviceUid == null ||
              a.episode.deviceUid!.trim().isEmpty,
        )
        .length;

    final grouped = <String, List<ScaleAnomalyItem>>{};
    for (final item in visible) {
      grouped.putIfAbsent(_groupKey(item, _groupBy), () => []).add(item);
    }
    final sortedKeys = grouped.keys.toList()
      ..sort((a, b) {
        final rankCmp = _worstRank(grouped[b]!)
            .compareTo(_worstRank(grouped[a]!));
        if (rankCmp != 0) return rankCmp;
        return grouped[b]!.length.compareTo(grouped[a]!.length);
      });
    final maxCount = scaleMaxGroupCount(grouped.values);

    final unknowns = <String>[
      if (missingDeviceCount > 0)
        '${formatScaleCount(missingDeviceCount)} ${showingAllRecent ? 'anomalies' : 'open anomalies'} lack a device ID',
      if (missingBaselineCount > 0)
        '${formatScaleCount(missingBaselineCount)} lack usual-value evidence',
    ];

    final hasComparisons = visible.any(
      (a) => a.currentValue != null && a.usualValue != null,
    );

    final String headline;
    if (!showingAllRecent) {
      headline =
          '${formatScaleCount(visible.length)} open ${visible.length == 1 ? 'anomaly' : 'anomalies'} on ${formatScaleCount(distinctDevices)} ${distinctDevices == 1 ? 'device' : 'devices'}';
    } else if (allOpenCount == 0) {
      headline =
          '0 open · ${formatScaleCount(visible.length)} recent ${visible.length == 1 ? 'anomaly' : 'anomalies'} on ${formatScaleCount(distinctDevices)} ${distinctDevices == 1 ? 'device' : 'devices'}';
    } else {
      final visibleOpenCount = visible.where((a) => a.episode.isOpen).length;
      headline =
          '${formatScaleCount(visible.length)} ${visible.length == 1 ? 'anomaly' : 'anomalies'} (${formatScaleCount(visibleOpenCount)} open) on ${formatScaleCount(distinctDevices)} ${distinctDevices == 1 ? 'device' : 'devices'}';
    }

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          ScaleTopBar(
            searchController: _searchController,
            searchHint: 'Search a device or measure',
            onSearchChanged: (value) => setState(() => _query = value),
          ),
          if (widget.offline || widget.staleSince != null)
            ShiftStaleBanner(since: widget.staleSince, offline: widget.offline),
          Expanded(
            child: visible.isEmpty
                ? (q.isNotEmpty
                      ? ScaleNoMatchesView(query: _query)
                      : (!showingAllRecent && widget.anomalies.isNotEmpty
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  ScaleFilterBar<ScaleAnomalyStatusFilter>(
                                    options: ScaleAnomalyStatusFilter.values,
                                    selected: _statusFilter,
                                    labelOf: (filter) => filter.label,
                                    onSelected: (filter) =>
                                        setState(() => _statusFilter = filter),
                                  ),
                                  const Expanded(
                                    child: ShiftEmptyView(
                                      title: 'No open anomalies',
                                      message: 'Switch to All recent to see ended episodes.',
                                    ),
                                  ),
                                ],
                              )
                            : const ShiftEmptyView(
                                title: 'No open anomalies',
                                message: 'Open anomaly episodes appear grouped here.',
                              )))
                : ListView(
                    padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
                    children: <Widget>[
                      ScaleHeadline(
                        headline: headline,
                        unknownsNotes: unknowns,
                      ),
                      ScaleFilterBar<ScaleAnomalyStatusFilter>(
                        options: ScaleAnomalyStatusFilter.values,
                        selected: _statusFilter,
                        labelOf: (filter) => filter.label,
                        onSelected: (filter) =>
                            setState(() => _statusFilter = filter),
                      ),
                      ScaleFilterBar<ScaleAnomalyGroupBy>(
                        options: ScaleAnomalyGroupBy.values,
                        selected: _groupBy,
                        labelOf: (axis) => axis.label,
                        onSelected: (axis) => setState(() => _groupBy = axis),
                      ),
                      ScaleSectionHeaderRow(
                        title: showingAllRecent
                            ? 'Recent anomaly groups'
                            : 'Open anomaly groups',
                        trailing: hasComparisons
                            ? const ScaleComparisonLegend(
                                nowLabel: 'now',
                                baselineLabel: 'usual',
                              )
                            : null,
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
                              maxCount,
                            ),
                          ],
                        ],
                      ),
                      if (!showingAllRecent && endedCount > 0) ...<Widget>[
                        const ShiftSectionHeader(title: 'History'),
                        ScaleSectionSurface(
                          children: <Widget>[
                            ScaleSummaryRow(
                              title: 'Ended anomalies',
                              value: formatScaleCount(endedCount),
                            ),
                          ],
                        ),
                      ],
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
    List<ScaleAnomalyItem> items,
    int maxCount,
  ) {
    final groupDevices = _distinctDeviceCount(items);
    final hasOpen = items.any((a) => a.episode.isOpen);
    final subtitle = _groupBy == ScaleAnomalyGroupBy.device
        ? '${items.first.displaySeverity} · ${items.length} ${items.length == 1 ? 'episode' : 'episodes'}'
        : '${formatScaleCount(groupDevices)} ${groupDevices == 1 ? 'device' : 'devices'}';

    return ExpandableScaleGroup<ScaleAnomalyItem>(
      title: key,
      subtitle: subtitle,
      totalCount: items.length,
      fraction: items.length / maxCount,
      barColor: hasOpen
          ? _severityColor(palette, _worstRank(items))
          : palette.status.unknown.fill,
      members: items
          .map(
            (a) => ScaleGroupMember<ScaleAnomalyItem>(
              id: a.episode.episodeUid,
              item: a,
              searchText:
                  '${a.displayTitle} ${a.displayDevice} ${a.displayMetricClass} ${a.displaySeverity} ${a.episode.status} ${_statusLabel(a.episode.status)}',
            ),
          )
          .toList(),
      memberBuilder: (ctx, item) => _buildAnomalyRow(palette, item),
      subGroupAxisLabel: _secondaryAxisLabel(),
      subGroupKeyOf: _secondaryKey,
      searchHint: 'Search anomalies in $key',
    );
  }

  Widget _buildAnomalyRow(ShiftPalette palette, ScaleAnomalyItem item) {
    final age = formatScaleAge(item.effectiveAnomalyAt, _now);
    final title = item.displayTitle;
    final isOpen = item.episode.isOpen;
    final subtitleParts = <String>[
      item.displaySeverity,
      item.displayDevice,
      if (age.isNotEmpty) age,
    ];
    final hasEvidence = item.currentValue != null && item.usualValue != null;
    final evidenceText = hasEvidence
        ? '${formatAnomalyValue(item.currentValue!, unit: item.unit)} vs ${formatAnomalyValue(item.usualValue!, unit: item.unit)}'
        : null;
    return InkWell(
      onTap: () => _openDetail(item),
      splashColor: palette.colors.selected,
      highlightColor: palette.colors.selected,
      child: Padding(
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
                color: isOpen
                    ? _severityColor(palette, item.severityRank)
                    : palette.status.unknown.fill,
              ),
            ),
            const SizedBox(width: ShiftSpacing.small),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ShiftTypography.body.toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          ),
                        ),
                      ),
                      if (!isOpen) ...<Widget>[
                        const SizedBox(width: ShiftSpacing.xsmall),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: palette.colors.subtle,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: palette.colors.outline),
                          ),
                          child: Text(
                            _statusLabel(item.episode.status),
                            style: ShiftTypography.caption.toTextStyle(
                              color: palette.colors.muted,
                              platform: palette.platform,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    evidenceText != null
                        ? '${subtitleParts.join(' · ')} · $evidenceText'
                        : subtitleParts.join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.caption.toTextStyle(
                      color: palette.colors.muted,
                      platform: palette.platform,
                    ),
                  ),
                ],
              ),
            ),
            if (hasEvidence) ...<Widget>[
              const SizedBox(width: ShiftSpacing.small),
              ScaleDualBar(
                nowValue: item.currentValue!.abs(),
                baselineValue: item.usualValue!.abs(),
                maxValue: math.max(
                  math.max(item.currentValue!.abs(), item.usualValue!.abs()),
                  1.0,
                ),
              ),
            ],
            const SizedBox(width: ShiftSpacing.xsmall),
            Icon(
              Icons.chevron_right_rounded,
              size: 20,
              color: palette.colors.muted,
            ),
          ],
        ),
      ),
    );
  }
}
