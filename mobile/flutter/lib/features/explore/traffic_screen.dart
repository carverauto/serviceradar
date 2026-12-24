import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'explore_models.dart';
import 'traffic_detail_screen.dart';

/// StarRocks flow breakdown screen (`in:flows`).
///
/// Rules:
/// - Shows [ShiftNoStarRocksView] immediately when StarRocks is absent.
/// - Time window always ends at the last whole minute.
/// - Split switcher: Talkers, Apps/Ports, Protocols, Sites.
/// - Top-10 horizontal bars; top 3 openable bars get Shift chart colors `0..2`.
/// - `"All others"` row appears ONLY when `serverHitLimit == true`.
/// - Yesterday comparison shows `"Much like yesterday"` when `|delta| < 5%`.
/// - Timeout error offers BOTH `Try again` AND `Shorter time`.
class TrafficScreen extends StatefulWidget {
  const TrafficScreen({
    super.key,
    this.starRocksRequired = false,
    this.dataSource,
    this.initialBreakdown,
    this.now,
    this.onShareGuide,
  });

  final bool starRocksRequired;
  final TrafficDataSource? dataSource;
  final TrafficBreakdown? initialBreakdown;
  final DateTime? now;
  final VoidCallback? onShareGuide;

  @override
  State<TrafficScreen> createState() => _TrafficScreenState();
}

class _TrafficScreenState extends State<TrafficScreen> {
  TrafficSplit _split = TrafficSplit.talkers;
  TrafficTimeRange _range = TrafficTimeRange.last1h;
  TrafficBreakdown? _breakdown;
  bool _loading = false;
  bool _timedOut = false;
  bool _starRocksMissing = false;
  String? _error;

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _starRocksMissing = widget.starRocksRequired;
    _breakdown = widget.initialBreakdown;
    if (!_starRocksMissing && _breakdown == null && widget.dataSource != null) {
      _loadBreakdown();
    }
  }

  Future<void> _loadBreakdown() async {
    final source = widget.dataSource;
    if (source == null || _starRocksMissing) return;
    setState(() {
      _loading = true;
      _timedOut = false;
      _error = null;
    });
    try {
      final result = await source.loadBreakdown(
        split: _split,
        range: _range,
        now: _now,
      );
      if (!mounted) return;
      setState(() {
        _breakdown = result;
        _loading = false;
      });
    } on TrafficStarRocksRequiredException {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _starRocksMissing = true;
      });
    } on TrafficTimeoutException {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _timedOut = true;
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  void _tryShorterTime() {
    final shorter = _range.shorter;
    if (shorter == null) {
      _loadBreakdown();
      return;
    }
    setState(() => _range = shorter);
    _loadBreakdown();
  }

  void _openDetail(TrafficBreakdown breakdown, TrafficBarItem item) {
    if (!item.openable || item.isAllOthers) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TrafficDetailScreen(
          title: item.label,
          windowStart: breakdown.windowStart,
          windowEnd: breakdown.windowEnd,
          range: _range,
          filterClause: item.filterClause,
          dataSource: widget.dataSource,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Scaffold(
      backgroundColor: palette.colors.canvas,
      appBar: AppBar(title: const Text('Traffic')),
      body: _starRocksMissing
          ? ShiftNoStarRocksView(onShareGuide: widget.onShareGuide)
          : Column(
              children: <Widget>[
                const SizedBox(height: ShiftSpacing.small),
                _ChipBar<TrafficTimeRange>(
                  options: TrafficTimeRange.values,
                  selected: _range,
                  labelOf: (r) => r.label,
                  keyPrefix: 'traffic_range_',
                  onSelected: (next) {
                    setState(() => _range = next);
                    _loadBreakdown();
                  },
                ),
                const SizedBox(height: ShiftSpacing.small),
                _ChipBar<TrafficSplit>(
                  options: TrafficSplit.values,
                  selected: _split,
                  labelOf: (s) => s.label,
                  keyPrefix: 'traffic_split_',
                  onSelected: (next) {
                    setState(() => _split = next);
                    _loadBreakdown();
                  },
                ),
                const SizedBox(height: ShiftSpacing.small),
                Expanded(child: _buildBody(palette)),
              ],
            ),
    );
  }

  Widget _buildBody(ShiftPalette palette) {
    if (_loading) {
      return ListView.separated(
        padding: const EdgeInsets.all(ShiftSpacing.side),
        itemCount: 6,
        separatorBuilder: (_, _) => const SizedBox(height: ShiftSpacing.medium),
        itemBuilder: (_, _) => ShiftSkeleton.block(height: 44),
      );
    }
    if (_timedOut) {
      return Center(
        key: const ValueKey<String>('traffic_timeout_view'),
        child: Padding(
          padding: const EdgeInsets.all(ShiftSpacing.large),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.hourglass_empty_rounded,
                size: 32,
                color: palette.colors.muted,
              ),
              const SizedBox(height: ShiftSpacing.medium),
              Text(
                'Traffic took too long to load',
                textAlign: TextAlign.center,
                style: ShiftTypography.title.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: ShiftSpacing.small),
              Text(
                'Try again or look at a shorter time window.',
                textAlign: TextAlign.center,
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
              const SizedBox(height: ShiftSpacing.large),
              Wrap(
                spacing: ShiftSpacing.betweenButtons,
                runSpacing: ShiftSpacing.small,
                alignment: WrapAlignment.center,
                children: <Widget>[
                  FilledButton(
                    key: const ValueKey<String>('traffic_try_again_button'),
                    onPressed: _loadBreakdown,
                    child: const Text('Try again'),
                  ),
                  if (_range.shorter != null)
                    OutlinedButton(
                      key: const ValueKey<String>(
                        'traffic_shorter_time_button',
                      ),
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
      return ShiftErrorView(message: _error!, onRetry: _loadBreakdown);
    }

    final breakdown = _breakdown;
    if (breakdown == null || breakdown.visibleBars.isEmpty) {
      return const ShiftEmptyView(
        icon: Icons.swap_horiz_rounded,
        title: 'No flow data for this window',
        message: 'Try a longer time range or switch splits.',
      );
    }

    final bars = breakdown.visibleBars;
    final maxBytes = bars.fold<BigInt>(
      BigInt.one,
      (acc, item) => item.bytes > acc ? item.bytes : acc,
    );
    final comparison = yesterdayComparisonLabel(
      breakdown.totalBytes,
      breakdown.yesterdayBytes,
    );
    var openableColoredCount = 0;

    return ListView(
      key: const ValueKey<String>('traffic_breakdown_list'),
      padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            ShiftSpacing.side,
            ShiftSpacing.small,
            ShiftSpacing.side,
            ShiftSpacing.medium,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                formatBytes(breakdown.totalBytes),
                key: const ValueKey<String>('traffic_total_bytes'),
                style: ShiftTypography.narrow.pageTitle.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
              if (comparison != null) ...<Widget>[
                const SizedBox(height: 2),
                Text(
                  comparison,
                  key: const ValueKey<String>('traffic_yesterday_comparison'),
                  style: ShiftTypography.detail.toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  ),
                ),
              ],
            ],
          ),
        ),
        ShiftSectionHeader(title: 'Top ${breakdown.split.label.toLowerCase()}'),
        for (var i = 0; i < bars.length; i++) ...<Widget>[
          Builder(
            builder: (context) {
              final item = bars[i];
              Color barColor;
              if (item.openable &&
                  !item.isAllOthers &&
                  openableColoredCount < 3) {
                barColor = palette.chart[openableColoredCount];
                openableColoredCount++;
              } else {
                barColor = palette.colors.outline;
              }
              final fraction = (item.bytes.toDouble() / maxBytes.toDouble())
                  .clamp(0.0, 1.0);
              return _TrafficBarRow(
                item: item,
                fraction: fraction,
                barColor: barColor,
                onTap: item.openable && !item.isAllOthers
                    ? () => _openDetail(breakdown, item)
                    : null,
              );
            },
          ),
          if (i < bars.length - 1) const ShiftHairlineDivider(),
        ],
      ],
    );
  }
}

class _TrafficBarRow extends StatelessWidget {
  const _TrafficBarRow({
    required this.item,
    required this.fraction,
    required this.barColor,
    this.onTap,
  });

  final TrafficBarItem item;
  final double fraction;
  final Color barColor;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final content = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: ShiftSpacing.side,
        vertical: 12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  item.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ShiftTypography.body.toTextStyle(
                    color: item.isAllOthers
                        ? palette.colors.muted
                        : palette.colors.ink,
                    platform: palette.platform,
                  ),
                ),
              ),
              const SizedBox(width: ShiftSpacing.small),
              Text(
                formatBytes(item.bytes),
                style: ShiftTypography.narrow.rowFigure.toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                ),
              ),
              if (onTap != null) ...<Widget>[
                const SizedBox(width: ShiftSpacing.xsmall),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: palette.colors.muted,
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(ShiftRadii.bar),
            child: SizedBox(
              height: 6,
              width: double.infinity,
              child: Stack(
                children: <Widget>[
                  ColoredBox(color: palette.colors.subtle),
                  FractionallySizedBox(
                    widthFactor: fraction,
                    child: ColoredBox(
                      key: ValueKey<String>('traffic_bar_color_${item.id}'),
                      color: barColor,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );

    if (onTap == null) return content;
    return InkWell(
      key: ValueKey<String>('traffic_bar_${item.id}'),
      onTap: onTap,
      child: content,
    );
  }
}

class _ChipBar<T> extends StatelessWidget {
  const _ChipBar({
    required this.options,
    required this.selected,
    required this.labelOf,
    required this.keyPrefix,
    required this.onSelected,
  });

  final List<T> options;
  final T selected;
  final String Function(T value) labelOf;
  final String keyPrefix;
  final ValueChanged<T> onSelected;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      child: Row(
        children: <Widget>[
          for (var i = 0; i < options.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: ShiftSpacing.small),
            ChoiceChip(
              key: ValueKey<String>('$keyPrefix${labelOf(options[i])}'),
              label: Text(labelOf(options[i])),
              selected: options[i] == selected,
              showCheckmark: false,
              onSelected: (_) => onSelected(options[i]),
              backgroundColor: palette.colors.surface,
              selectedColor: palette.colors.ink,
              labelStyle: ShiftTypography.label.toTextStyle(
                color: options[i] == selected
                    ? palette.colors.surface
                    : palette.colors.ink,
                platform: palette.platform,
              ),
              side: BorderSide(
                color: options[i] == selected
                    ? palette.colors.ink
                    : palette.colors.line,
              ),
              shape: const StadiumBorder(),
            ),
          ],
        ],
      ),
    );
  }
}
