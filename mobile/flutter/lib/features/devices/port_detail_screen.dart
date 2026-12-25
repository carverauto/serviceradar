import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'device_models.dart';

/// Detail screen for a single port with `"noticed at"` timestamps (never
/// `"since"`), In/Out direction switcher, and time-range chart via `fl_chart`.
class PortDetailScreen extends StatefulWidget {
  const PortDetailScreen({
    super.key,
    required this.deviceUid,
    required this.deviceName,
    required this.classifiedPort,
    this.isStarred = false,
    this.onToggleStar,
    this.dataSource,
    this.initialSeries,
    this.now,
  });

  final String deviceUid;
  final String deviceName;
  final ClassifiedPort classifiedPort;
  final bool isStarred;
  final ValueChanged<bool>? onToggleStar;
  final DevicesDataSource? dataSource;
  final List<PortSeriesPoint>? initialSeries;
  final DateTime? now;

  @override
  State<PortDetailScreen> createState() => _PortDetailScreenState();
}

class _PortDetailScreenState extends State<PortDetailScreen> {
  PortTimeRange _range = PortTimeRange.last1h;
  PortDirection _direction = PortDirection.both;
  late bool _starred;
  List<PortSeriesPoint> _series = const <PortSeriesPoint>[];
  bool _loading = false;
  String? _error;
  int _seriesGeneration = 0;

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _starred = widget.isStarred;
    _series = widget.initialSeries ?? const <PortSeriesPoint>[];
    if (widget.initialSeries == null && widget.dataSource != null) {
      _loadSeries();
    }
  }

  Future<void> _loadSeries() async {
    final source = widget.dataSource;
    if (source == null) return;
    final generation = ++_seriesGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = await source.loadPortSeries(
        widget.deviceUid,
        widget.classifiedPort.port,
        range: _range,
      );
      if (!mounted || generation != _seriesGeneration) return;
      setState(() {
        _series = data;
        _loading = false;
      });
    } catch (err) {
      if (!mounted || generation != _seriesGeneration) return;
      setState(() {
        _loading = false;
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final port = widget.classifiedPort;
    final noticed = port.effectiveNoticedAt;

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          SafeArea(
            bottom: false,
            child: Padding(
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
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: ShiftSpacing.medium),
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        port.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.narrow.pageTitle.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: ShiftSpacing.small),
                  Tooltip(
                    message: _starred ? 'Unstar port' : 'Star port',
                    child: Semantics(
                      button: true,
                      label: _starred ? 'Unstar port' : 'Star port',
                      child: Material(
                        color: palette.colors.subtle,
                        shape: const CircleBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          key: const ValueKey<String>('port_star_button'),
                          onTap: () {
                            final next = !_starred;
                            setState(() => _starred = next);
                            widget.onToggleStar?.call(next);
                          },
                          customBorder: const CircleBorder(),
                          child: SizedBox(
                            width: 44,
                            height: 44,
                            child: Icon(
                              _starred
                                  ? Icons.star_rounded
                                  : Icons.star_outline_rounded,
                              size: 20,
                              color: _starred
                                  ? palette.status.warning.foreground
                                  : palette.colors.ink,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: ListView(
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
                        port.isUp ? 'Up' : 'Down',
                        style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                          color: port.isUp
                              ? palette.status.ok.foreground
                              : port.isImportant
                              ? palette.status.critical.foreground
                              : palette.status.unknown.foreground,
                          platform: palette.platform,
                        ),
                      ),
                      if (noticed != null)
                        Text(
                          'noticed at ${formatNoticedAt(noticed, now: _now)}',
                          key: const ValueKey<String>('port_noticed_at'),
                          style: ShiftTypography.detail.toTextStyle(
                            color: palette.colors.muted,
                            platform: palette.platform,
                          ),
                        ),
                    ],
                  ),
                ),
                _SwitcherRow<PortDirection>(
                  options: PortDirection.values,
                  selected: _direction,
                  labelOf: (d) => d.label,
                  keyPrefix: 'port_dir_',
                  onSelected: (next) => setState(() => _direction = next),
                ),
                const SizedBox(height: ShiftSpacing.small),
                _SwitcherRow<PortTimeRange>(
                  options: PortTimeRange.values,
                  selected: _range,
                  labelOf: (r) => r.label,
                  keyPrefix: 'port_range_',
                  onSelected: (next) {
                    setState(() => _range = next);
                    _loadSeries();
                  },
                ),
                const SizedBox(height: ShiftSpacing.medium),
                Container(
                  margin: const EdgeInsets.symmetric(
                    horizontal: ShiftSpacing.side,
                  ),
                  padding: const EdgeInsets.all(ShiftSpacing.medium),
                  decoration: BoxDecoration(
                    color: palette.colors.surface,
                    borderRadius: BorderRadius.circular(ShiftRadii.surface),
                    border: Border.all(color: palette.colors.line),
                  ),
                  height: 180,
                  child: _loading
                      ? Center(child: ShiftSkeleton.block(height: 120))
                      : _error != null
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Text(
                                _error!,
                                key: const ValueKey<String>(
                                  'port_series_error',
                                ),
                                textAlign: TextAlign.center,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                                style: ShiftTypography.detail.toTextStyle(
                                  color: palette.colors.muted,
                                  platform: palette.platform,
                                ),
                              ),
                              TextButton(
                                onPressed: _loadSeries,
                                child: const Text('Try again'),
                              ),
                            ],
                          ),
                        )
                      : _series.isEmpty
                      ? Center(
                          child: Text(
                            'No traffic samples for this range',
                            style: ShiftTypography.detail.toTextStyle(
                              color: palette.colors.muted,
                              platform: palette.platform,
                            ),
                          ),
                        )
                      : _PortChart(series: _series, direction: _direction),
                ),
                const ShiftSectionHeader(title: 'Details'),
                if (formatLinkSpeed(port.port.speedBps) != null) ...<Widget>[
                  ShiftRow(
                    title: 'Speed',
                    value: formatLinkSpeed(port.port.speedBps),
                  ),
                  const ShiftHairlineDivider(),
                ],
                if (port.neighborName != null &&
                    port.neighborName!.isNotEmpty) ...<Widget>[
                  ShiftRow(title: 'Neighbor', value: port.neighborName),
                  const ShiftHairlineDivider(),
                ],
                if (port.port.mtu != null) ...<Widget>[
                  ShiftRow(title: 'MTU', value: '${port.port.mtu}'),
                  const ShiftHairlineDivider(),
                ],
                if (port.port.duplex != null &&
                    port.port.duplex!.isNotEmpty) ...<Widget>[
                  ShiftRow(title: 'Duplex', value: port.port.duplex),
                  const ShiftHairlineDivider(),
                ],
                if (port.port.inErrors != null || port.port.outErrors != null)
                  ShiftRow(
                    title: 'Errors (in / out)',
                    value:
                        '${(port.port.inErrors ?? 0).toInt()} / ${(port.port.outErrors ?? 0).toInt()}',
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SwitcherRow<T> extends StatelessWidget {
  const _SwitcherRow({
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

class _PortChart extends StatelessWidget {
  const _PortChart({required this.series, required this.direction});

  final List<PortSeriesPoint> series;
  final PortDirection direction;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final bars = <LineChartBarData>[
      if (direction == PortDirection.both || direction == PortDirection.inbound)
        LineChartBarData(
          spots: <FlSpot>[
            for (var i = 0; i < series.length; i++)
              FlSpot(i.toDouble(), series[i].inBps),
          ],
          isCurved: true,
          preventCurveOverShooting: true,
          color: palette.chart[0],
          barWidth: 2,
          dotData: const FlDotData(show: false),
        ),
      if (direction == PortDirection.both ||
          direction == PortDirection.outbound)
        LineChartBarData(
          spots: <FlSpot>[
            for (var i = 0; i < series.length; i++)
              FlSpot(i.toDouble(), series[i].outBps),
          ],
          isCurved: true,
          preventCurveOverShooting: true,
          color: palette.chart[1],
          barWidth: 2,
          dotData: const FlDotData(show: false),
        ),
    ];

    return LineChart(
      LineChartData(
        gridData: FlGridData(
          show: true,
          drawVerticalLine: false,
          getDrawingHorizontalLine: (_) =>
              FlLine(color: palette.colors.line, strokeWidth: 1),
        ),
        titlesData: const FlTitlesData(show: false),
        borderData: FlBorderData(show: false),
        lineBarsData: bars,
      ),
    );
  }
}
