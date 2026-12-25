import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'scale_ports_models.dart';
import 'scale_shared.dart';

export 'scale_ports_models.dart';

/// Grouping axis for important lost-link ports.
enum ScalePortGroupBy {
  device('Device'),
  site('Site');

  const ScalePortGroupBy(this.label);
  final String label;
}

/// Scaled Ports page — surfaces ONLY "ports that matter", never a flat
/// "Ports of all devices" list or an "All" tab.
class ScalePortsScreen extends StatefulWidget {
  const ScalePortsScreen({
    super.key,
    required this.ports,
    this.silentDeviceCount = 0,
    this.silentDevicePortCount = 0,
    this.initialGroupBy = ScalePortGroupBy.device,
    this.staleSince,
    this.offline = false,
    this.onStarPortsRequested,
    this.onPortTap,
  });

  final List<ScalePortRecord> ports;
  final int silentDeviceCount;
  final int silentDevicePortCount;
  final ScalePortGroupBy initialGroupBy;
  final DateTime? staleSince;
  final bool offline;
  final VoidCallback? onStarPortsRequested;
  final ValueChanged<ScalePortRecord>? onPortTap;

  @override
  State<ScalePortsScreen> createState() => _ScalePortsScreenState();
}

class _ScalePortsScreenState extends State<ScalePortsScreen> {
  final TextEditingController _searchController = TextEditingController();
  late ScalePortGroupBy _groupBy;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _groupBy = widget.initialGroupBy;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  List<ScalePortRecord> get _filteredPorts {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return widget.ports;
    return widget.ports.where((p) {
      final hay =
          '${p.displayName} ${p.displayDevice} ${p.displaySite} ${p.port.ifAlias ?? ''} ${p.neighborName ?? ''} ${p.classifications.join(' ')}'
              .toLowerCase();
      return hay.contains(q);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final blocks = detectPortDarkBlocks(widget.ports);
    final blockPortUids = <String>{for (final b in blocks) ...b.interfaceUids};
    final visiblePorts = _filteredPorts;
    final visibleUids = <String>{
      for (final p in visiblePorts) p.port.interfaceUid,
    };
    final detailBlock = blocks
        .where((b) => b.interfaceUids.any(visibleUids.contains))
        .firstOrNull;
    final noMatches = visiblePorts.isEmpty && _query.trim().isNotEmpty;

    final anyMarkedImportant = widget.ports.any((p) => p.isExplicitlyImportant);
    final downPorts = visiblePorts.where((p) => p.isUnexpectedlyDown).toList();
    final importantDown = downPorts
        .where(
          (p) =>
              p.isExplicitlyImportant ||
              blockPortUids.contains(p.port.interfaceUid),
        )
        .toList();
    final otherDownCount = downPorts.length - importantDown.length;

    final grouped = <String, List<ScalePortRecord>>{};
    for (final p in importantDown) {
      final key = _groupBy == ScalePortGroupBy.device
          ? p.displayDevice
          : p.displaySite;
      grouped.putIfAbsent(key, () => <ScalePortRecord>[]).add(p);
    }
    final sortedKeys = grouped.keys.toList()
      ..sort((a, b) => grouped[b]!.length.compareTo(grouped[a]!.length));

    final errorRanked = visiblePorts.where((p) => p.errorRate != null).toList()
      ..sort((a, b) => b.errorRate!.compareTo(a.errorRate!));
    final topErrors = errorRanked.take(5).toList();
    final maxErrorRate = topErrors.isEmpty ? 1.0 : topErrors.first.errorRate!;

    final portsWithRate = visiblePorts.where((p) => p.rateBps != null).toList();
    final missingSpeedCount = portsWithRate
        .where((p) => !p.hasKnownSpeed)
        .length;
    final utilRanked =
        portsWithRate.where((p) => p.utilizationPercent != null).toList()..sort(
          (a, b) => b.utilizationPercent!.compareTo(a.utilizationPercent!),
        );
    final topUtil = utilRanked.take(5).toList();

    final headline = importantDown.isNotEmpty
        ? _buildHeadline(importantDown)
        : 'No important ports lost link';
    final unknowns = <String>[
      if (widget.silentDeviceCount > 0)
        '${formatScaleCount(widget.silentDeviceCount)} devices do not answer; their ${formatScaleCount(widget.silentDevicePortCount)} ports are unknown',
      if (missingSpeedCount > 0)
        '${formatScaleCount(missingSpeedCount)} ${missingSpeedCount == 1 ? 'port lacks' : 'ports lack'} a known speed and ${missingSpeedCount == 1 ? 'was' : 'were'} skipped from load ranking',
    ];

    final searchHint = widget.ports.isEmpty
        ? 'Search ports'
        : 'Search ${formatScaleCount(widget.ports.length)} ports';

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          ScaleTopBar(
            searchController: _searchController,
            searchHint: searchHint,
            onSearchChanged: (value) => setState(() => _query = value),
          ),
          if (widget.offline || widget.staleSince != null)
            ShiftStaleBanner(since: widget.staleSince, offline: widget.offline),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
              children: <Widget>[
                if (noMatches)
                  ScaleNoMatchesView(query: _query)
                else
                  ScaleHeadline(
                    headline: headline,
                    detail: detailBlock != null
                        ? '${formatScaleCount(detailBlock.count)} side by side on ${detailBlock.deviceName}'
                        : null,
                    unknownsNotes: unknowns,
                    accentColor: importantDown.isNotEmpty
                        ? palette.status.critical.foreground
                        : null,
                  ),
                if (!noMatches &&
                    !anyMarkedImportant &&
                    widget.ports.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: ShiftSpacing.side,
                      vertical: ShiftSpacing.small,
                    ),
                    child: OutlinedButton.icon(
                      onPressed: widget.onStarPortsRequested,
                      icon: const Icon(Icons.star_outline_rounded, size: 18),
                      label: const Text('Star important ports'),
                    ),
                  ),
                if (importantDown.isNotEmpty) ...<Widget>[
                  const ShiftSectionHeader(title: 'Important lost links'),
                  ScaleFilterBar<ScalePortGroupBy>(
                    options: ScalePortGroupBy.values,
                    selected: _groupBy,
                    labelOf: (g) => g.label,
                    onSelected: (g) => setState(() => _groupBy = g),
                  ),
                  ScaleSectionSurface(
                    children: <Widget>[
                      for (var i = 0; i < sortedKeys.length; i++) ...<Widget>[
                        if (i > 0) const ShiftHairlineDivider(),
                        _buildGroupRow(
                          palette,
                          sortedKeys[i],
                          grouped[sortedKeys[i]]!,
                          blockPortUids,
                        ),
                      ],
                    ],
                  ),
                ],
                // Quiet, non-red summary line for other down ports (NO trailing glyph).
                if (otherDownCount > 0) ...<Widget>[
                  const ShiftSectionHeader(title: 'Other ports without link'),
                  ScaleSectionSurface(
                    children: <Widget>[
                      Padding(
                        key: const ValueKey<String>(
                          'scale_ports_other_down_line',
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: ShiftSpacing.side,
                          vertical: 14,
                        ),
                        child: Text(
                          '${formatScaleCount(otherDownCount)} other ${otherDownCount == 1 ? 'port is' : 'ports are'} down and not marked important',
                          style: ShiftTypography.detail.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (topErrors.isNotEmpty) ...<Widget>[
                  const ShiftSectionHeader(title: 'Errors in the last hour'),
                  ScaleSectionSurface(
                    children: <Widget>[
                      for (var i = 0; i < topErrors.length; i++) ...<Widget>[
                        if (i > 0) const ShiftHairlineDivider(),
                        ScaleMetricBarRow(
                          label:
                              '${topErrors[i].displayName} · ${topErrors[i].displayDevice}',
                          subtitle: topErrors[i].noticedAt != null
                              ? 'noticed at ${formatScaleHourMinute(topErrors[i].noticedAt!.toLocal())}'
                              : null,
                          value: topErrors[i].errorRate!,
                          maxValue: maxErrorRate,
                          formattedValue: topErrors[i].oneInNPacketsLabel!,
                          barColor: palette.status.warning.fill,
                          valueWidth: 112,
                          trailing: widget.onPortTap != null
                              ? ShiftTrailing.chevron
                              : ShiftTrailing.none,
                          onTap: widget.onPortTap != null
                              ? () => widget.onPortTap!(topErrors[i])
                              : null,
                        ),
                      ],
                    ],
                  ),
                ],
                if (topUtil.isNotEmpty) ...<Widget>[
                  const ShiftSectionHeader(title: 'Nearly full'),
                  ScaleSectionSurface(
                    children: <Widget>[
                      for (var i = 0; i < topUtil.length; i++) ...<Widget>[
                        if (i > 0) const ShiftHairlineDivider(),
                        ScaleMetricBarRow(
                          label:
                              '${topUtil[i].displayName} · ${topUtil[i].displayDevice}',
                          value: topUtil[i].utilizationPercent!,
                          maxValue: 100.0,
                          formattedValue:
                              '${topUtil[i].utilizationPercent!.toStringAsFixed(0)}%',
                          barColor: topUtil[i].utilizationPercent! >= 80
                              ? palette.status.warning.fill
                              : palette.chart[0],
                          trailing: widget.onPortTap != null
                              ? ShiftTrailing.chevron
                              : ShiftTrailing.none,
                          onTap: widget.onPortTap != null
                              ? () => widget.onPortTap!(topUtil[i])
                              : null,
                        ),
                      ],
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

  String _buildHeadline(List<ScalePortRecord> importantDown) {
    final first = importantDown.first;
    if (importantDown.length == 1) {
      return '${first.displayName} on ${first.displayDevice} has no link';
    }
    return '${formatScaleCount(importantDown.length)} important ports lost their link';
  }

  Widget _buildGroupRow(
    ShiftPalette palette,
    String groupKey,
    List<ScalePortRecord> members,
    Set<String> blockPortUids,
  ) {
    final noticedAt = members
        .map((p) => p.noticedAt)
        .whereType<DateTime>()
        .fold<DateTime?>(
          null,
          (latest, dt) => latest == null || dt.isAfter(latest) ? dt : latest,
        );
    final deviceStripPorts = _groupBy == ScalePortGroupBy.device
        ? (widget.ports.where((p) => p.displayDevice == groupKey).toList()
            ..sort((a, b) => a.ifIndex.compareTo(b.ifIndex)))
        : const <ScalePortRecord>[];

    final subtitleParts = <String>[
      if (noticedAt != null)
        'noticed at ${formatScaleHourMinute(noticedAt.toLocal())}',
      if (members.any((p) => blockPortUids.contains(p.port.interfaceUid)))
        'dark block',
    ];

    return ExpandableScaleGroup<ScalePortRecord>(
      title: groupKey,
      subtitle: subtitleParts.join(' · '),
      leading: deviceStripPorts.isNotEmpty
          ? SizedBox(
              width: 48,
              height: 16,
              child: CustomPaint(
                key: ValueKey<String>('scale_port_strip_$groupKey'),
                painter: MiniPortStripPainter(
                  ports: deviceStripPorts,
                  downColor: palette.status.critical.fill,
                  upColor: palette.colors.subtle,
                ),
              ),
            )
          : null,
      totalCount: members.length,
      members: members
          .map(
            (p) => ScaleGroupMember<ScalePortRecord>(
              id: p.port.interfaceUid,
              item: p,
              searchText:
                  '${p.displayName} ${p.displayDevice} ${p.port.ifAlias ?? ''} ${p.classifications.join(' ')}',
            ),
          )
          .toList(),
      memberBuilder: (ctx, item) => _buildPortRow(palette, item, blockPortUids),
      subGroupAxisLabel: _groupBy == ScalePortGroupBy.device
          ? 'class'
          : 'device',
      subGroupKeyOf: (p) => _groupBy == ScalePortGroupBy.device
          ? (p.classifications.isNotEmpty
                ? p.classifications.first
                : (p.hasNeighbor
                      ? 'Neighbor link'
                      : (blockPortUids.contains(p.port.interfaceUid)
                            ? 'Dark block'
                            : 'Starred')))
          : p.displayDevice,
      searchHint: 'Search ports in $groupKey',
    );
  }

  Widget _buildPortRow(
    ShiftPalette palette,
    ScalePortRecord record,
    Set<String> blockPortUids,
  ) {
    final reasons = <String>[
      if (record.hasNeighbor)
        record.neighborName?.isNotEmpty == true
            ? 'to ${record.neighborName}'
            : 'neighbor',
      ...record.classifications,
      if (record.port.favorited) 'starred',
      if (blockPortUids.contains(record.port.interfaceUid)) 'dark block',
      if (record.noticedAt != null)
        'noticed at ${formatScaleHourMinute(record.noticedAt!.toLocal())}',
    ];

    return ShiftRow(
      title: '${record.displayName} · ${record.displayDevice}',
      subtitle: reasons.join(' · '),
      value: record.isUnexpectedlyDown ? 'No link' : null,
      leading: Icon(
        record.port.favorited ? Icons.star_rounded : Icons.cable_rounded,
        size: 18,
        color: record.isUnexpectedlyDown
            ? palette.status.critical.fill
            : palette.colors.muted,
      ),
      trailing: widget.onPortTap != null
          ? ShiftTrailing.chevron
          : ShiftTrailing.none,
      onTap: widget.onPortTap != null ? () => widget.onPortTap!(record) : null,
    );
  }
}
