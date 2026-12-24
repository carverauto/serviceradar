import 'package:material_ui/material_ui.dart';

import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'explore_models.dart';

/// Single-flows drill-in screen launched from a Traffic breakdown bar.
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
  List<FlowRecord> _flows = const <FlowRecord>[];
  bool _loading = false;
  bool _timedOut = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _range = widget.range;
    _windowStart = widget.windowStart;
    _windowEnd = widget.windowEnd;
    if (widget.initialFlows != null) {
      _flows = widget.initialFlows!;
    } else if (widget.dataSource != null) {
      _loadFlows();
    }
  }

  Future<void> _loadFlows() async {
    final source = widget.dataSource;
    if (source == null) return;
    setState(() {
      _loading = true;
      _timedOut = false;
      _error = null;
    });
    try {
      final rows = await source.loadFlows(
        start: _windowStart,
        end: _windowEnd,
        filterClause: widget.filterClause,
        limit: maxExploreListRows,
      );
      if (!mounted) return;
      setState(() {
        _flows = rows.take(maxExploreListRows).toList(growable: false);
        _loading = false;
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
      _loadFlows();
      return;
    }
    setState(() {
      _range = shorter;
      _windowStart = _windowEnd.subtract(shorter.duration);
    });
    _loadFlows();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Scaffold(
      backgroundColor: palette.colors.canvas,
      appBar: AppBar(title: Text(widget.title)),
      body: _loading
          ? ListView.separated(
              padding: const EdgeInsets.all(ShiftSpacing.side),
              itemCount: 6,
              separatorBuilder: (_, _) =>
                  const SizedBox(height: ShiftSpacing.medium),
              itemBuilder: (_, _) => ShiftSkeleton.block(height: 52),
            )
          : _timedOut
          ? Center(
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
            )
          : _error != null
          ? ShiftErrorView(message: _error!, onRetry: _loadFlows)
          : _flows.isEmpty
          ? const ShiftEmptyView(
              icon: Icons.swap_horiz_rounded,
              title: 'No matching flows',
              message: 'Try a longer time range to see recent traffic.',
            )
          : ListView.separated(
              key: const ValueKey<String>('traffic_flows_list'),
              padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
              itemCount: _flows.length,
              separatorBuilder: (_, _) => const ShiftHairlineDivider(),
              itemBuilder: (context, index) {
                final flow = _flows[index];
                final endpoint =
                    '${flow.srcIp}${flow.srcPort != null ? ':${flow.srcPort}' : ''} → '
                    '${flow.dstIp}${flow.dstPort != null ? ':${flow.dstPort}' : ''}';
                return ShiftRow(
                  title: endpoint,
                  subtitle: flow.protocolName,
                  value: formatBytes(flow.bytesTotal),
                );
              },
            ),
    );
  }
}
