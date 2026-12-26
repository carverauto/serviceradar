import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'explore_models.dart';

/// Single-flows drill-in screen launched from a Traffic breakdown bar.
///
/// Matches the borderless Shift single-flows mockup: circular back + breadcrumb
/// + overflow header, condensed headline (`"<N> flows, <size>"`), proportional
/// horizontal bar rows with `HH:mm:ss` timestamps, and expandable inline
/// `From` → `To` detail cards with 2-column flow facts.
class TrafficDetailScreen extends StatefulWidget {
  const TrafficDetailScreen({
    super.key,
    required this.title,
    required this.windowStart,
    required this.windowEnd,
    required this.range,
    this.filterClause,
    this.dataSource,
    this.initialFlows,
  });

  final String title;
  final DateTime windowStart;
  final DateTime windowEnd;
  final TrafficTimeRange range;
  final String? filterClause;
  final TrafficDataSource? dataSource;
  final List<FlowRecord>? initialFlows;

  @override
  State<TrafficDetailScreen> createState() => _TrafficDetailScreenState();
}

class _TrafficDetailScreenState extends State<TrafficDetailScreen> {
  late TrafficTimeRange _range;
  late DateTime _windowStart;
  late DateTime _windowEnd;
  List<DetailedFlowEntry> _entries = const <DetailedFlowEntry>[];
  int? _expandedIndex = 0;
  bool _loading = false;
  bool _timedOut = false;
  String? _error;
  int _loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    _range = widget.range;
    _windowStart = widget.windowStart;
    _windowEnd = widget.windowEnd;
    if (widget.initialFlows != null) {
      _entries = widget.initialFlows!
          .map((record) => DetailedFlowEntry(record: record))
          .toList(growable: false);
      _expandedIndex = _entries.isEmpty ? null : 0;
    } else if (widget.dataSource != null) {
      _loadFlows();
    }
  }

  @override
  void didUpdateWidget(covariant TrafficDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filterClause != widget.filterClause ||
        oldWidget.range != widget.range) {
      _range = widget.range;
      _windowStart = widget.windowStart;
      _windowEnd = widget.windowEnd;
      _loadFlows();
    }
  }

  Future<void> _loadFlows() async {
    final source = widget.dataSource;
    if (source == null) return;
    final generation = ++_loadGeneration;
    bool isCurrent() => mounted && generation == _loadGeneration;
    setState(() {
      _loading = true;
      _timedOut = false;
      _error = null;
    });
    try {
      final List<DetailedFlowEntry> loaded;
      if (source is SrqlTrafficDataSource) {
        loaded = await source.loadDetailedFlows(
          start: _windowStart,
          end: _windowEnd,
          filterClause: widget.filterClause,
          limit: maxExploreListRows,
        );
      } else {
        final rows = await source.loadFlows(
          start: _windowStart,
          end: _windowEnd,
          filterClause: widget.filterClause,
          limit: maxExploreListRows,
        );
        loaded = rows
            .map((record) => DetailedFlowEntry(record: record))
            .toList(growable: false);
      }
      if (!isCurrent()) return;
      final capped = loaded.take(maxExploreListRows).toList(growable: false);
      setState(() {
        _entries = capped;
        _expandedIndex = capped.isEmpty ? null : 0;
        _loading = false;
      });
    } on TrafficTimeoutException {
      if (!isCurrent()) return;
      setState(() {
        _loading = false;
        _timedOut = true;
      });
    } catch (err) {
      if (!isCurrent()) return;
      setState(() {
        _loading = false;
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  void _tryShorterTime() {
    final shorter = _range.shorter;
    if (shorter == null) {
      _loadFlows();
      return;
    }
    setState(() {
      _range = shorter;
      _windowStart = _windowEnd.subtract(shorter.duration);
    });
    _loadFlows();
  }

  void _copyValue(String label, String value) {
    Clipboard.setData(ClipboardData(text: value));
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('Copied $label')));
  }

  void _showMoreMenu() {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const SizedBox(height: ShiftSpacing.small),
            if (widget.dataSource != null)
              ListTile(
                leading: const Icon(Icons.refresh_rounded),
                title: const Text('Refresh flows'),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  _loadFlows();
                },
              ),
            ListTile(
              leading: const Icon(Icons.copy_rounded),
              title: const Text('Copy target'),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _copyValue(widget.title, widget.title);
              },
            ),
            const SizedBox(height: ShiftSpacing.small),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            _BreadcrumbHeader(
              title: widget.title,
              onBack: () => Navigator.of(context).maybePop(),
              onMore: _showMoreMenu,
            ),
            Expanded(child: _buildBody(palette)),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(ShiftPalette palette) {
    if (_loading) {
      return ListView.separated(
        padding: const EdgeInsets.all(ShiftSpacing.side),
        itemCount: 6,
        separatorBuilder: (_, _) => const SizedBox(height: ShiftSpacing.medium),
        itemBuilder: (_, _) => ShiftSkeleton.block(height: 52),
      );
    }
    if (_timedOut) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(ShiftSpacing.large),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                'This took too long',
                style: ShiftTypography.title.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: ShiftSpacing.large),
              Wrap(
                spacing: ShiftSpacing.betweenButtons,
                children: <Widget>[
                  FilledButton(
                    onPressed: _loadFlows,
                    child: const Text('Try again'),
                  ),
                  if (_range.shorter != null)
                    OutlinedButton(
                      onPressed: _tryShorterTime,
                      child: const Text('Shorter time'),
                    ),
                ],
              ),
            ],
          ),
        ),
      );
    }
    if (_error != null) {
      return ShiftErrorView(message: _error!, onRetry: _loadFlows);
    }
    if (_entries.isEmpty) {
      return const ShiftEmptyView(
        icon: Icons.swap_horiz_rounded,
        title: 'No matching flows',
        message: 'Try a longer time range to see recent traffic.',
      );
    }

    final totalBytes = _entries.fold<BigInt>(
      BigInt.zero,
      (acc, entry) => acc + entry.record.bytesTotal,
    );
    final maxBytes = _entries.fold<BigInt>(
      BigInt.one,
      (acc, entry) =>
          entry.record.bytesTotal > acc ? entry.record.bytesTotal : acc,
    );
    final noun = _entries.length == 1 ? 'flow' : 'flows';
    final headline = '${_entries.length} $noun, ${formatBytes(totalBytes)}';
    final windowNote =
        'From ${_formatShortClock(_windowStart)} to ${_formatShortClock(_windowEnd)}';

    return ListView(
      key: const ValueKey<String>('traffic_flows_list'),
      padding: EdgeInsets.only(
        bottom: ShiftSpacing.xlarge + 48 + MediaQuery.paddingOf(context).bottom,
      ),
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            ShiftSpacing.small,
            ShiftSpacing.side,
            ShiftSpacing.xsmall,
          ),
          child: Text(
            headline,
            key: const ValueKey<String>('traffic_detail_headline'),
            style: ShiftTypography.narrow.alertTitle.toTextStyle(
              color: palette.colors.ink,
              platform: palette.platform,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            0,
            ShiftSpacing.side,
            ShiftSpacing.medium,
          ),
          child: Text(
            windowNote,
            style: ShiftTypography.detail.toTextStyle(
              color: palette.colors.muted,
              platform: palette.platform,
            ),
          ),
        ),
        const ShiftHairlineDivider(indent: 0),
        for (var i = 0; i < _entries.length; i++) ...<Widget>[
          _FlowTimelineRow(
            index: i,
            entry: _entries[i],
            fraction:
                (_entries[i].record.bytesTotal.toDouble() / maxBytes.toDouble())
                    .clamp(0.06, 1.0),
            expanded: _expandedIndex == i,
            onToggle: () {
              setState(() {
                _expandedIndex = _expandedIndex == i ? null : i;
              });
            },
            onCopySource: _copyValue,
            onCopyDestination: _copyValue,
          ),
          const ShiftHairlineDivider(indent: 0),
        ],
      ],
    );
  }
}

class _BreadcrumbHeader extends StatelessWidget {
  const _BreadcrumbHeader({
    required this.title,
    required this.onBack,
    required this.onMore,
  });

  final String title;
  final VoidCallback onBack;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.small,
        ShiftSpacing.side,
        ShiftSpacing.small,
      ),
      child: Row(
        children: <Widget>[
          ShiftCircleButton(
            icon: Icons.chevron_left_rounded,
            tooltip: 'Back',
            onPressed: onBack,
          ),
          const SizedBox(width: ShiftSpacing.medium),
          Expanded(
            child: Row(
              children: <Widget>[
                InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: onBack,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      'All',
                      style: ShiftTypography.label
                          .toTextStyle(
                            color: palette.colors.brand,
                            platform: palette.platform,
                          )
                          .copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Icon(
                    Icons.chevron_right_rounded,
                    size: 16,
                    color: palette.colors.muted,
                  ),
                ),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.label
                        .toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        )
                        .copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: ShiftSpacing.small),
          ShiftCircleButton(
            icon: Icons.more_horiz_rounded,
            tooltip: 'More options',
            onPressed: onMore,
          ),
        ],
      ),
    );
  }
}

class _FlowTimelineRow extends StatelessWidget {
  const _FlowTimelineRow({
    required this.index,
    required this.entry,
    required this.fraction,
    required this.expanded,
    required this.onToggle,
    required this.onCopySource,
    required this.onCopyDestination,
  });

  final int index;
  final DetailedFlowEntry entry;
  final double fraction;
  final bool expanded;
  final VoidCallback onToggle;
  final void Function(String label, String value) onCopySource;
  final void Function(String label, String value) onCopyDestination;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final record = entry.record;
    final tsLabel = record.timestamp != null
        ? _formatClockWithSeconds(record.timestamp!)
        : 'Flow ${index + 1}';
    final sizeParts = _formatBytesParts(record.bytesTotal);
    final barColor = expanded
        ? palette.chart[0]
        : Color.alphaBlend(
            palette.colors.outline.withValues(alpha: 0.48),
            palette.colors.canvas,
          );

    return Container(
      color: expanded ? palette.colors.surface : Colors.transparent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          InkWell(
            key: ValueKey<String>('flow_bar_$index'),
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: ShiftSpacing.side,
                vertical: 14,
              ),
              child: Row(
                children: <Widget>[
                  SizedBox(
                    width: 78,
                    child: Text(
                      tsLabel,
                      style: ShiftTypography.label
                          .toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          )
                          .copyWith(fontWeight: FontWeight.w500),
                    ),
                  ),
                  const SizedBox(width: ShiftSpacing.small),
                  Expanded(
                    child: SizedBox(
                      height: 16,
                      child: Stack(
                        alignment: Alignment.centerLeft,
                        children: <Widget>[
                          Container(height: 1.2, color: palette.colors.line),
                          FractionallySizedBox(
                            widthFactor: math.max(0.06, fraction),
                            child: Container(
                              height: 15,
                              decoration: BoxDecoration(
                                color: barColor,
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: ShiftSpacing.medium),
                  RichText(
                    text: TextSpan(
                      children: <InlineSpan>[
                        TextSpan(
                          text: sizeParts.value,
                          style: ShiftTypography.narrow.rowFigure.toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          ),
                        ),
                        TextSpan(
                          text: ' ${sizeParts.unit}',
                          style: ShiftTypography.caption
                              .toTextStyle(
                                color: palette.colors.muted,
                                platform: palette.platform,
                              )
                              .copyWith(fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (expanded)
            _FlowExpandedCard(
              entry: entry,
              onCopySource: onCopySource,
              onCopyDestination: onCopyDestination,
            ),
        ],
      ),
    );
  }
}

class _FlowExpandedCard extends StatelessWidget {
  const _FlowExpandedCard({
    required this.entry,
    required this.onCopySource,
    required this.onCopyDestination,
  });

  final DetailedFlowEntry entry;
  final void Function(String label, String value) onCopySource;
  final void Function(String label, String value) onCopyDestination;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final record = entry.record;
    final srcEndpoint =
        '${record.srcIp}${record.srcPort != null ? ':${record.srcPort}' : ''}';
    final srcHeading = entry.srcHost != null && entry.srcHost!.isNotEmpty
        ? entry.srcHost!
        : srcEndpoint;
    final dstEndpoint =
        '${record.dstIp}${record.dstPort != null ? ':${record.dstPort}' : ''}';
    final dstGeoParts = <String>[
      if (entry.dstCountry != null && entry.dstCountry!.isNotEmpty)
        entry.dstCountry!,
      if (entry.dstAsn != null && entry.dstAsn! > 0) 'AS ${entry.dstAsn}',
    ];
    final protoParts = <String>[
      if (entry.app != null && entry.app!.isNotEmpty) entry.app!,
      if (record.protocolName != null && record.protocolName!.isNotEmpty)
        record.dstPort != null
            ? '${record.protocolName} port ${record.dstPort}'
            : record.protocolName!,
    ];
    final tags = <String>[
      if (entry.zone != null && entry.zone!.isNotEmpty) 'zone: ${entry.zone}',
      if (entry.site != null && entry.site!.isNotEmpty) 'site: ${entry.site}',
    ];
    final measuredLabel = entry.samplingRate != null && entry.samplingRate! > 1
        ? 'Measured, 1 packet in ${entry.samplingRate}'
        : 'Measured';
    final measuredValue = entry.bytesMeasured != null
        ? formatBytes(entry.bytesMeasured!)
        : '—';
    final durationValue = entry.durationSeconds != null
        ? '${entry.durationSeconds} s'
        : '—';
    final seenByValue = entry.seenBy != null && entry.seenBy!.isNotEmpty
        ? entry.seenBy!
        : '—';
    final inValue = entry.inInterface != null && entry.inInterface!.isNotEmpty
        ? entry.inInterface!
        : '—';
    final outValue =
        entry.outInterface != null && entry.outInterface!.isNotEmpty
        ? entry.outInterface!
        : '—';

    return Padding(
      key: const ValueKey<String>('flow_expanded_detail'),
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.xsmall,
        ShiftSpacing.side,
        ShiftSpacing.large,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                SizedBox(
                  width: 30,
                  child: Column(
                    children: <Widget>[
                      const SizedBox(height: 18),
                      Icon(
                        Icons.dns_outlined,
                        size: 20,
                        color: palette.colors.ink,
                      ),
                      Expanded(
                        child: Container(
                          width: 1.5,
                          margin: const EdgeInsets.symmetric(vertical: 8),
                          color: palette.colors.outline.withValues(alpha: 0.55),
                        ),
                      ),
                      Icon(
                        Icons.language_rounded,
                        size: 20,
                        color: palette.colors.ink,
                      ),
                      const SizedBox(height: 22),
                    ],
                  ),
                ),
                const SizedBox(width: ShiftSpacing.small),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        'From',
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                      Text(
                        srcHeading,
                        style: ShiftTypography.heading.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                      if (srcHeading != srcEndpoint)
                        Text(
                          srcEndpoint,
                          style: ShiftTypography.detail.toTextStyle(
                            color: palette.colors.ink,
                            platform: palette.platform,
                          ),
                        ),
                      if (tags.isNotEmpty) ...<Widget>[
                        const SizedBox(height: ShiftSpacing.small),
                        Wrap(
                          spacing: ShiftSpacing.small,
                          runSpacing: 6,
                          children: <Widget>[
                            for (final tag in tags)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: palette.colors.subtle,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  tag,
                                  style: ShiftTypography.caption.toTextStyle(
                                    color: palette.colors.ink,
                                    platform: palette.platform,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                      const SizedBox(height: ShiftSpacing.medium),
                      Text(
                        'To',
                        style: ShiftTypography.caption.toTextStyle(
                          color: palette.colors.muted,
                          platform: palette.platform,
                        ),
                      ),
                      Text(
                        record.dstIp.isNotEmpty ? record.dstIp : dstEndpoint,
                        style: ShiftTypography.heading.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                      if (dstGeoParts.isNotEmpty)
                        Text(
                          dstGeoParts.join(', '),
                          style: ShiftTypography.detail.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                      if (protoParts.isNotEmpty)
                        Text(
                          protoParts.join(', '),
                          style: ShiftTypography.detail.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: ShiftSpacing.large),
          _FactRow(
            leftLabel: 'Size, estimated',
            leftValue: formatBytes(record.bytesTotal),
            rightLabel: measuredLabel,
            rightValue: measuredValue,
          ),
          const SizedBox(height: ShiftSpacing.medium),
          _FactRow(
            leftLabel: 'Lasted',
            leftValue: durationValue,
            rightLabel: 'Seen by',
            rightValue: seenByValue,
          ),
          const SizedBox(height: ShiftSpacing.medium),
          _FactRow(
            leftLabel: 'In',
            leftValue: inValue,
            rightLabel: 'Out',
            rightValue: outValue,
          ),
          const SizedBox(height: ShiftSpacing.large),
          Wrap(
            spacing: ShiftSpacing.large,
            runSpacing: ShiftSpacing.small,
            children: <Widget>[
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () => onCopySource('source address', srcEndpoint),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text(
                    'Copy $srcHeading',
                    style: ShiftTypography.label
                        .toTextStyle(
                          color: palette.colors.brand,
                          platform: palette.platform,
                        )
                        .copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () => onCopyDestination(
                  'destination address',
                  record.dstIp.isNotEmpty ? record.dstIp : dstEndpoint,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text(
                    'Copy destination',
                    style: ShiftTypography.label
                        .toTextStyle(
                          color: palette.colors.brand,
                          platform: palette.platform,
                        )
                        .copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _FactRow extends StatelessWidget {
  const _FactRow({
    required this.leftLabel,
    required this.leftValue,
    required this.rightLabel,
    required this.rightValue,
  });

  final String leftLabel;
  final String leftValue;
  final String rightLabel;
  final String rightValue;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                leftLabel,
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                leftValue,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ShiftTypography.heading.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: ShiftSpacing.medium),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                rightLabel,
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                rightValue,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ShiftTypography.heading.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

String _formatClockWithSeconds(DateTime time) {
  final local = time.toLocal();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  final ss = local.second.toString().padLeft(2, '0');
  return '$hh:$mm:$ss';
}

String _formatShortClock(DateTime time) {
  final local = time.toLocal();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  return '$hh:$mm';
}

({String value, String unit}) _formatBytesParts(BigInt bytes) {
  final v = bytes.toDouble();
  if (v >= 1e12) return (value: (v / 1e12).toStringAsFixed(1), unit: 'TB');
  if (v >= 1e9) return (value: (v / 1e9).toStringAsFixed(1), unit: 'GB');
  if (v >= 1e6) return (value: (v / 1e6).toStringAsFixed(0), unit: 'MB');
  if (v >= 1e3) return (value: (v / 1e3).toStringAsFixed(0), unit: 'KB');
  return (value: bytes.toString(), unit: 'B');
}
