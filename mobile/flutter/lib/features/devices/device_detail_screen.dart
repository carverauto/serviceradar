import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/alert.dart';
import '../../core/models/device.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'device_chart_format.dart';
import 'device_models.dart';
import 'device_ports_screen.dart';

enum _DetailMetricTab {
  traffic('Traffic'),
  replyTime('Reply time'),
  errors('Errors'),
  system('System');

  const _DetailMetricTab(this.label);
  final String label;
}

/// Shift device detail view matching `a-device-light.png` (no Material AppBar).
class DeviceDetailScreen extends StatefulWidget {
  const DeviceDetailScreen({
    super.key,
    required this.device,
    this.dataSource,
    this.initialDetail,
    this.now,
    this.onOpenAlert,
    this.loadStarred,
    this.onStarredChanged,
  });

  final DeviceRecord device;
  final DevicesDataSource? dataSource;
  final DeviceDetailData? initialDetail;
  final DateTime? now;
  final ValueChanged<AlertRecord>? onOpenAlert;

  /// Reads whether this device is starred for the active installation.
  final Future<bool> Function()? loadStarred;

  /// Persists a star toggle for the active installation.
  final Future<void> Function(bool starred)? onStarredChanged;

  @override
  State<DeviceDetailScreen> createState() => _DeviceDetailScreenState();
}

class _DeviceDetailScreenState extends State<DeviceDetailScreen> {
  DeviceDetailData? _detail;
  bool _loading = false;
  bool _starred = false;
  String? _error;
  _DetailMetricTab? _metricTab;
  PortTimeRange _timeRange = PortTimeRange.last24h;
  PortTimeRange _loadedRange = PortTimeRange.last24h;
  String? _measuresError;
  PortTimeRange? _measuresFailedRange;
  int _detailGeneration = 0;
  int _measuresGeneration = 0;

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _detail = widget.initialDetail;
    if (widget.initialDetail == null && widget.dataSource != null) {
      _loadDetail();
    }
    _loadStarred();
  }

  Future<void> _loadStarred() async {
    final load = widget.loadStarred;
    if (load == null) return;
    try {
      final starred = await load();
      if (!mounted) return;
      setState(() => _starred = starred);
    } catch (_) {
      return;
    }
  }

  Future<void> _toggleStarred() async {
    final next = !_starred;
    setState(() => _starred = next);
    final persist = widget.onStarredChanged;
    if (persist == null) return;
    try {
      await persist(next);
    } catch (_) {
      if (!mounted) return;
      setState(() => _starred = !next);
    }
  }

  Future<void> _loadDetail() async {
    final source = widget.dataSource;
    if (source == null) return;
    final generation = ++_detailGeneration;
    final measuresGeneration = ++_measuresGeneration;
    final range = _timeRange;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final loaded = await source.loadDeviceDetail(
        widget.device.uid,
        range: range,
      );
      if (!mounted || generation != _detailGeneration) return;
      final current = _detail;
      final measuresCurrent = measuresGeneration == _measuresGeneration;
      setState(() {
        _detail = measuresCurrent || current == null
            ? loaded
            : _withMeasures(loaded, current.measures);
        if (measuresCurrent) {
          _loadedRange = range;
          _measuresError = null;
          _measuresFailedRange = null;
        }
        _loading = false;
      });
    } catch (err) {
      if (!mounted || generation != _detailGeneration) return;
      setState(() {
        _loading = false;
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  Future<void> _loadMeasures() async {
    final source = widget.dataSource;
    if (source == null) return;
    final generation = ++_measuresGeneration;
    final range = _timeRange;
    try {
      final measures = await source.loadDeviceMeasures(
        widget.device.uid,
        range: range,
      );
      if (!mounted || generation != _measuresGeneration) return;
      setState(() {
        _loadedRange = range;
        _measuresError = null;
        _measuresFailedRange = null;
        _detail = _withMeasures(
          _detail ?? DeviceDetailData(device: widget.device),
          measures,
        );
      });
    } catch (err) {
      if (!mounted || generation != _measuresGeneration) return;
      setState(() {
        _timeRange = _loadedRange;
        _measuresFailedRange = range;
        _measuresError = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  void _retryMeasures() {
    final failed = _measuresFailedRange;
    if (failed == null) return;
    setState(() => _timeRange = failed);
    _loadMeasures();
  }

  void _openPorts(DeviceDetailData detail) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DevicePortsScreen(
          deviceName: detail.device.displayName,
          deviceUid: detail.device.uid,
          ports: detail.ports,
          neighborUids: detail.neighborUids,
          starredPortUids: detail.starredPortUids,
          portClasses: detail.portClasses,
          portNeighbors: detail.portNeighbors,
          dataSource: widget.dataSource,
          now: _now,
        ),
      ),
    );
  }

  void _cycleRange() {
    const ranges = PortTimeRange.values;
    final nextIdx = (ranges.indexOf(_timeRange) + 1) % ranges.length;
    setState(() => _timeRange = ranges[nextIdx]);
    _loadMeasures();
  }

  String _rangeLabel(PortTimeRange range) => switch (range) {
    PortTimeRange.last1h => '1 hour',
    PortTimeRange.last6h => '6 hours',
    PortTimeRange.last24h => '24 hours',
    PortTimeRange.last7d => '7 days',
  };

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final detail = _detail ?? DeviceDetailData(device: widget.device);
    final device = detail.device;
    final presence = effectiveDevicePresence(device, _now);
    final classifiedPorts = classifyPorts(
      detail.ports,
      neighborUids: detail.neighborUids,
      starredUids: detail.starredPortUids,
      portClasses: detail.portClasses,
      portNeighbors: detail.portNeighbors,
    );

    final statusWord = switch (presence) {
      DevicePresence.online => 'Online',
      DevicePresence.offline => 'Offline',
      DevicePresence.notSeenOver30Days => 'Not seen >30d',
      DevicePresence.unknown => 'Unknown',
    };
    final statusIcon = switch (presence) {
      DevicePresence.online => Icons.check_circle_rounded,
      DevicePresence.offline => Icons.cancel_rounded,
      DevicePresence.notSeenOver30Days ||
      DevicePresence.unknown => Icons.help_rounded,
    };
    final statusColor = switch (presence) {
      DevicePresence.online => palette.colors.muted,
      DevicePresence.offline => palette.status.critical.fill,
      DevicePresence.notSeenOver30Days ||
      DevicePresence.unknown => palette.status.unknown.fill,
    };
    final changed = device.availabilityChangedAt?.toUtc();
    final durationPhrase = changed != null
        ? ' for ${_formatDaysOrHours(_now.toUtc().difference(changed))}'
        : '';
    final typeLabel = device.kind.name == 'Other devices'
        ? (device.deviceType?.trim().isNotEmpty == true
              ? device.deviceType!.trim()
              : 'Device')
        : _singularKindLabel(device.kind.name);
    final site = device.site?.trim();
    final contextSuffix = <String>[
      if (durationPhrase.isNotEmpty) durationPhrase,
      if (site != null && site.isNotEmpty)
        ', $typeLabel at $site'
      else
        ', $typeLabel',
    ].join();

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                6,
                ShiftSpacing.xsmall,
                4,
              ),
              child: Row(
                children: <Widget>[
                  ShiftCircleButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const Spacer(),
                  IconButton(
                    key: const ValueKey<String>('device_detail_star_button'),
                    tooltip: _starred ? 'Unstar device' : 'Star device',
                    onPressed: _toggleStarred,
                    icon: Icon(
                      _starred
                          ? Icons.star_rounded
                          : Icons.star_outline_rounded,
                      color: _starred
                          ? palette.status.warning.fill
                          : palette.colors.ink,
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'More options',
                    icon: Icon(
                      Icons.more_vert_rounded,
                      color: palette.colors.ink,
                    ),
                    onSelected: (value) {
                      if (value == 'refresh') _loadDetail();
                      if (value == 'ports') _openPorts(detail);
                    },
                    itemBuilder: (_) => <PopupMenuEntry<String>>[
                      const PopupMenuItem<String>(
                        value: 'refresh',
                        child: Text('Refresh'),
                      ),
                      if (detail.ports.isNotEmpty)
                        PopupMenuItem<String>(
                          value: 'ports',
                          child: Text('All ${detail.ports.length} ports'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            Expanded(
              child: _error != null && _detail == null
                  ? ShiftErrorView(message: _error!, onRetry: _loadDetail)
                  : ListView(
                      key: const ValueKey<String>('device_detail_list'),
                      padding: const EdgeInsets.only(bottom: 96),
                      children: <Widget>[
                        if (_error != null)
                          _DetailErrorBanner(
                            message: _error!,
                            onRetry: _loadDetail,
                          ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(
                            ShiftSpacing.side,
                            6,
                            ShiftSpacing.side,
                            14,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              MiddleEllipsisText(
                                device.displayName,
                                key: const ValueKey<String>(
                                  'device_detail_hostname',
                                ),
                                style: ShiftTypography.narrow.verdict
                                    .toTextStyle(
                                      color: palette.colors.ink,
                                      platform: palette.platform,
                                    )
                                    .copyWith(fontSize: 36, height: 1.05),
                              ),
                              const SizedBox(height: 6),
                              Row(
                                children: <Widget>[
                                  Icon(
                                    statusIcon,
                                    size: 18,
                                    color: statusColor,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text.rich(
                                      TextSpan(
                                        children: <InlineSpan>[
                                          TextSpan(
                                            text: statusWord,
                                            style: ShiftTypography.body
                                                .toTextStyle(
                                                  color:
                                                      presence ==
                                                          DevicePresence.offline
                                                      ? palette
                                                            .status
                                                            .critical
                                                            .foreground
                                                      : palette.colors.ink,
                                                  platform: palette.platform,
                                                )
                                                .copyWith(
                                                  fontWeight: FontWeight.w700,
                                                ),
                                          ),
                                          TextSpan(
                                            text: contextSuffix,
                                            style: ShiftTypography.body
                                                .toTextStyle(
                                                  color: palette.colors.muted,
                                                  platform: palette.platform,
                                                ),
                                          ),
                                        ],
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        if (_loading)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: ShiftSpacing.side,
                            ),
                            child: ShiftSkeleton.block(height: 4),
                          ),
                        _AvailabilitySection(
                          events: detail.availabilityHistory,
                          presence: presence,
                          now: _now,
                        ),
                        const SizedBox(height: 18),
                        _PortsPreviewSection(
                          classified: classifiedPorts,
                          now: _now,
                          onOpenPorts: () => _openPorts(detail),
                        ),
                        const SizedBox(height: 18),
                        if (_measuresError != null)
                          _DetailErrorBanner(
                            key: const ValueKey<String>(
                              'device_metrics_error_banner',
                            ),
                            message: _measuresError!,
                            onRetry: _retryMeasures,
                          ),
                        _MetricsSection(
                          tab: _metricTab ?? _defaultMetricTab(detail.measures),
                          onTabChanged: (t) => setState(() => _metricTab = t),
                          range: _timeRange,
                          rangeLabel: _rangeLabel(_timeRange),
                          onCycleRange: _cycleRange,
                          measures: detail.measures,
                          ports: detail.ports,
                          now: _now,
                        ),
                        const SizedBox(height: 14),
                        const ShiftHairlineDivider(
                          indent: ShiftSpacing.side,
                          endIndent: ShiftSpacing.side,
                        ),
                        ShiftSectionHeader(
                          title: 'Open alerts (${detail.openAlerts.length})',
                        ),
                        if (detail.openAlerts.isEmpty)
                          const ShiftRow(
                            title: 'No open alerts',
                            subtitle: 'Includes pending, acknowledged, and escalated.',
                          )
                        else
                          for (
                            var i = 0;
                            i < detail.openAlerts.length;
                            i++
                          ) ...<Widget>[
                            ShiftRow(
                              title: detail.openAlerts[i].title.isNotEmpty
                                  ? detail.openAlerts[i].title
                                  : detail.openAlerts[i].id,
                              subtitle: detail.openAlerts[i].status.name,
                              value: detail.openAlerts[i].severity.name,
                              trailing: widget.onOpenAlert != null
                                  ? ShiftTrailing.chevron
                                  : ShiftTrailing.none,
                              onTap: widget.onOpenAlert != null
                                  ? () => widget.onOpenAlert!(
                                      detail.openAlerts[i],
                                    )
                                  : null,
                            ),
                            if (i < detail.openAlerts.length - 1)
                              const ShiftHairlineDivider(
                                indent: ShiftSpacing.side,
                                endIndent: ShiftSpacing.side,
                              ),
                          ],
                        const SizedBox(height: 6),
                        const ShiftHairlineDivider(
                          indent: ShiftSpacing.side,
                          endIndent: ShiftSpacing.side,
                        ),
                        const ShiftSectionHeader(title: 'Facts'),
                        _DeviceFactsSection(device: device),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AvailabilitySection extends StatelessWidget {
  const _AvailabilitySection({
    required this.events,
    required this.presence,
    required this.now,
  });

  final List<DeviceAvailabilityEvent> events;
  final DevicePresence presence;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final ref = now.toUtc();
    final windowStart = ref.subtract(const Duration(days: 90));
    final midDate = ref.subtract(const Duration(days: 45));

    final summary = _computeAvailabilitySummary(events, presence, ref);
    final pctLabel = summary.pct != null
        ? '${summary.pct!.toStringAsFixed(1)}% in 90 days'
        : 'Availability (90 days)';
    final outageLabel =
        '${summary.outages} ${summary.outages == 1 ? 'outage' : 'outages'}';
    final labelStyle = ShiftTypography.caption.toTextStyle(
      color: palette.colors.muted,
      platform: palette.platform,
    );

    return Padding(
      key: const ValueKey<String>('device_availability_section'),
      padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: <Widget>[
              Expanded(
                child: Text(
                  pctLabel,
                  style: ShiftTypography.narrow.section
                      .toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      )
                      .copyWith(fontSize: 22, fontWeight: FontWeight.w700),
                ),
              ),
              Text(
                outageLabel,
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 22,
            child: CustomPaint(
              key: const ValueKey<String>('device_availability_bar'),
              painter: _AvailabilityBarPainter(
                windowStart: windowStart,
                windowEnd: ref,
                outages: summary.spans,
                hasHistory: events.isNotEmpty,
                isOfflineNow: presence == DevicePresence.offline,
                baseColor: palette.colors.muted.withValues(alpha: 0.6),
                outageColor: palette.status.critical.fill,
                gapColor: palette.colors.muted.withValues(alpha: 0.45),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Text(_shortDate(windowStart), style: labelStyle),
              Text(_shortDate(midDate), style: labelStyle),
              Text('today', style: labelStyle),
            ],
          ),
        ],
      ),
    );
  }
}

({double? pct, int outages, List<(DateTime, DateTime)> spans})
_computeAvailabilitySummary(
  List<DeviceAvailabilityEvent> events,
  DevicePresence presence,
  DateTime now,
) {
  final start = now.subtract(const Duration(days: 90));
  if (events.isEmpty) {
    if (presence == DevicePresence.online) {
      return (pct: 100.0, outages: 0, spans: const <(DateTime, DateTime)>[]);
    }
    if (presence == DevicePresence.offline) {
      return (
        pct: null,
        outages: 1,
        spans: <(DateTime, DateTime)>[
          (now.subtract(const Duration(hours: 2)), now),
        ],
      );
    }
    return (pct: null, outages: 0, spans: const <(DateTime, DateTime)>[]);
  }

  final sorted = List<DeviceAvailabilityEvent>.of(events)
    ..sort((a, b) => a.changedAt.compareTo(b.changedAt));
  final spans = <(DateTime, DateTime)>[];
  DateTime? downStart;
  for (final ev in sorted) {
    final t = ev.changedAt.toUtc();
    if (!ev.available) {
      downStart ??= t.isBefore(start) ? start : t;
    } else if (downStart != null) {
      spans.add((downStart, t.isAfter(now) ? now : t));
      downStart = null;
    }
  }
  if (downStart != null) {
    spans.add((downStart, now));
  }

  final totalMs = now.difference(start).inMilliseconds;
  final downMs = spans.fold<int>(
    0,
    (acc, s) => acc + math.max(0, s.$2.difference(s.$1).inMilliseconds),
  );
  final pct = totalMs > 0
      ? (((totalMs - downMs) / totalMs) * 100.0).clamp(0.0, 100.0)
      : 100.0;
  return (pct: pct, outages: spans.length, spans: spans);
}

class _AvailabilityBarPainter extends CustomPainter {
  _AvailabilityBarPainter({
    required this.windowStart,
    required this.windowEnd,
    required this.outages,
    required this.hasHistory,
    required this.isOfflineNow,
    required this.baseColor,
    required this.outageColor,
    required this.gapColor,
  });

  final DateTime windowStart;
  final DateTime windowEnd;
  final List<(DateTime, DateTime)> outages;
  final bool hasHistory;
  final bool isOfflineNow;
  final Color baseColor;
  final Color outageColor;
  final Color gapColor;

  @override
  void paint(Canvas canvas, Size size) {
    final trackPaint = Paint()
      ..color = baseColor
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    const barY = 5.0;
    canvas.drawLine(Offset(0, barY), Offset(size.width, barY), trackPaint);

    // Subtle hatched gap segment when no history has been reported yet.
    if (!hasHistory && !isOfflineNow) {
      final hatchPaint = Paint()
        ..color = gapColor
        ..strokeWidth = 1.5;
      for (var x = size.width * 0.25; x < size.width * 0.31; x += 5) {
        canvas.drawLine(Offset(x, 0), Offset(x - 4, size.height), hatchPaint);
      }
    }

    final totalMs = windowEnd.difference(windowStart).inMilliseconds;
    if (totalMs <= 0) return;
    final notchPaint = Paint()..color = outageColor;
    for (final span in outages) {
      final sRatio = (span.$1.difference(windowStart).inMilliseconds / totalMs)
          .clamp(0.0, 1.0);
      final eRatio = (span.$2.difference(windowStart).inMilliseconds / totalMs)
          .clamp(0.0, 1.0);
      final left = sRatio * size.width;
      final right = math.max(left + 3.0, eRatio * size.width);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(left, 1, right, size.height - 1),
          const Radius.circular(1.5),
        ),
        notchPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _AvailabilityBarPainter oldDelegate) =>
      oldDelegate.outages != outages ||
      oldDelegate.hasHistory != hasHistory ||
      oldDelegate.baseColor != baseColor ||
      oldDelegate.outageColor != outageColor;
}

class _PortsPreviewSection extends StatelessWidget {
  const _PortsPreviewSection({
    required this.classified,
    required this.now,
    required this.onOpenPorts,
  });

  final ClassifiedPortsSummary classified;
  final DateTime now;
  final VoidCallback onOpenPorts;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final allPorts = <ClassifiedPort>[
      ...classified.upPorts,
      ...classified.importantDownPorts,
      ...classified.quietDownPorts,
    ]..sort((a, b) => (a.port.ifIndex ?? 0).compareTo(b.port.ifIndex ?? 0));

    final errorPorts = allPorts
        .where((p) => _portErrorCount(p.port) > 0)
        .toList(growable: false);
    final headline = _portsHeadline(classified, errorPorts);
    final previewRows = <ClassifiedPort>[
      ...classified.importantDownPorts,
      ...errorPorts.where((p) => p.isUp),
      if (classified.importantDownPorts.isEmpty && errorPorts.isEmpty)
        ...classified.upPorts,
    ].take(3).toList(growable: false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
          child: Text(
            headline,
            style: ShiftTypography.narrow.section
                .toTextStyle(
                  color: palette.colors.ink,
                  platform: palette.platform,
                )
                .copyWith(fontSize: 21, fontWeight: FontWeight.w700),
          ),
        ),
        const SizedBox(height: 10),
        if (allPorts.isEmpty)
          const ShiftRow(title: 'No ports reported')
        else ...<Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
            child: _PortTileMatrix(
              key: const ValueKey<String>('device_port_tile_matrix'),
              ports: allPorts.take(24).toList(growable: false),
              onTapPort: onOpenPorts,
            ),
          ),
          const SizedBox(height: 6),
          for (var i = 0; i < previewRows.length; i++) ...<Widget>[
            _PreviewPortRow(item: previewRows[i], now: now, onTap: onOpenPorts),
            if (i < previewRows.length - 1)
              const ShiftHairlineDivider(
                indent: 52,
                endIndent: ShiftSpacing.side,
              ),
          ],
          if (classified.quietDownPorts.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                6,
                ShiftSpacing.side,
                0,
              ),
              child: Text(
                '${classified.quietDownPorts.length} other ports down',
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.status.unknown.foreground,
                  platform: palette.platform,
                ),
              ),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const ValueKey<String>('open_all_ports_button'),
              onPressed: onOpenPorts,
              style: TextButton.styleFrom(
                foregroundColor: palette.colors.brand,
                padding: const EdgeInsets.symmetric(
                  horizontal: ShiftSpacing.side,
                  vertical: 6,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text('All ${classified.totalCount} ports'),
                  const SizedBox(width: 2),
                  const Icon(Icons.chevron_right_rounded, size: 18),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

String _portsHeadline(
  ClassifiedPortsSummary classified,
  List<ClassifiedPort> errorPorts,
) {
  if (classified.totalCount == 0) return 'Ports';
  final parts = <String>[];
  if (classified.importantDownPorts.length == 1) {
    parts.add('${classified.importantDownPorts.first.displayName} is down');
  } else if (classified.importantDownPorts.isNotEmpty) {
    parts.add('${classified.importantDownPorts.length} ports are down');
  }
  if (errorPorts.length == 1) {
    parts.add('${errorPorts.first.displayName} has errors');
  } else if (errorPorts.isNotEmpty) {
    parts.add('${errorPorts.length} ports have errors');
  }
  if (parts.isEmpty) {
    return classified.quietDownPorts.isEmpty
        ? 'All ${classified.totalCount} ports up'
        : '${classified.upPorts.length} of ${classified.totalCount} ports up';
  }
  return parts.join(', ');
}

class _PortTileMatrix extends StatelessWidget {
  const _PortTileMatrix({
    super.key,
    required this.ports,
    required this.onTapPort,
  });

  final List<ClassifiedPort> ports;
  final VoidCallback onTapPort;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final topRow = <ClassifiedPort>[];
    final bottomRow = <ClassifiedPort>[];
    for (var i = 0; i < ports.length; i++) {
      if (i.isEven) {
        topRow.add(ports[i]);
      } else {
        bottomRow.add(ports[i]);
      }
    }
    final numStyle = ShiftTypography.caption
        .toTextStyle(color: palette.colors.muted, platform: palette.platform)
        .copyWith(fontSize: 10);

    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = 4.0;
        final cols = math.max(1, topRow.length);
        final naturalWidth = (constraints.maxWidth - (cols - 1) * gap) / cols;
        final tileWidth = naturalWidth.clamp(22.0, 28.0);
        final tileHeight = (tileWidth / 0.92).roundToDouble();

        Widget buildRow(List<ClassifiedPort> row, {required bool labelsAbove}) {
          return Row(
            children: <Widget>[
              for (var i = 0; i < row.length; i++) ...<Widget>[
                SizedBox(
                  width: tileWidth,
                  child: Column(
                    children: <Widget>[
                      if (labelsAbove)
                        SizedBox(
                          height: 13,
                          child: (i == 0 || i == row.length - 1)
                              ? Text(
                                  '${row[i].port.ifIndex ?? (i * 2 + 1)}',
                                  style: numStyle,
                                )
                              : null,
                        ),
                      GestureDetector(
                        onTap: onTapPort,
                        child: SizedBox(
                          width: tileWidth,
                          height: tileHeight,
                          child: _PortTile(item: row[i]),
                        ),
                      ),
                      if (!labelsAbove)
                        SizedBox(
                          height: 13,
                          child: (i == 0 || i == row.length - 1)
                              ? Text(
                                  '${row[i].port.ifIndex ?? (i * 2 + 2)}',
                                  style: numStyle,
                                )
                              : null,
                        ),
                    ],
                  ),
                ),
                if (i < row.length - 1) const SizedBox(width: gap),
              ],
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            buildRow(topRow, labelsAbove: true),
            const SizedBox(height: 4),
            if (bottomRow.isNotEmpty) buildRow(bottomRow, labelsAbove: false),
          ],
        );
      },
    );
  }
}

class _PortTile extends StatelessWidget {
  const _PortTile({required this.item});

  final ClassifiedPort item;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final hasErrors = _portErrorCount(item.port) > 0;
    if (!item.isUp && item.isImportant) {
      return Container(
        decoration: BoxDecoration(
          color: palette.status.critical.fill,
          borderRadius: BorderRadius.circular(5),
        ),
        child: const Center(
          child: Icon(Icons.close_rounded, size: 15, color: Colors.white),
        ),
      );
    }
    if (hasErrors) {
      return Container(
        decoration: BoxDecoration(
          color: palette.colors.surface,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: palette.status.warning.fill, width: 1.8),
        ),
        padding: const EdgeInsets.all(2),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: <Widget>[
            Text(
              '!',
              style: TextStyle(
                color: palette.status.warning.foreground,
                fontSize: 10,
                fontWeight: FontWeight.w800,
                height: 1,
              ),
            ),
            Container(
              height: 4,
              decoration: BoxDecoration(
                color: palette.colors.ink,
                borderRadius: BorderRadius.circular(1.5),
              ),
            ),
          ],
        ),
      );
    }
    if (item.isUp) {
      return Container(
        decoration: BoxDecoration(
          color: palette.colors.subtle,
          borderRadius: BorderRadius.circular(5),
        ),
        padding: const EdgeInsets.all(3),
        alignment: Alignment.bottomCenter,
        child: Container(
          height: 5,
          decoration: BoxDecoration(
            color: palette.colors.ink,
            borderRadius: BorderRadius.circular(1.5),
          ),
        ),
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: palette.colors.canvas,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: palette.colors.outline, width: 1),
      ),
    );
  }
}

class _PreviewPortRow extends StatelessWidget {
  const _PreviewPortRow({
    required this.item,
    required this.now,
    required this.onTap,
  });

  final ClassifiedPort item;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final errors = _portErrorCount(item.port);
    final isDown = !item.isUp;
    final icon = isDown
        ? Icons.cancel_rounded
        : (errors > 0
              ? Icons.warning_rounded
              : Icons.check_circle_outline_rounded);
    final iconColor = isDown
        ? palette.status.critical.fill
        : (errors > 0 ? palette.status.warning.fill : palette.colors.muted);
    final title = item.neighborName != null && item.neighborName!.isNotEmpty
        ? '${item.displayName}, to ${item.neighborName}'
        : item.displayName;
    final speed = formatLinkSpeed(item.port.speedBps);
    final subtitle = isDown
        ? <String>[
            if (item.effectiveNoticedAt != null)
              'noticed at ${formatNoticedAt(item.effectiveNoticedAt!, now: now)}'
            else
              'Down',
            ?speed,
          ].join(', ')
        : (errors > 0 ? '$errors errors reported' : (speed ?? 'Up'));

    return ShiftRow(
      leading: Icon(icon, size: 20, color: iconColor),
      title: title,
      subtitle: subtitle,
      middleEllipsisTitle: true,
      trailing: ShiftTrailing.chevron,
      onTap: onTap,
    );
  }
}

class _MetricsSection extends StatelessWidget {
  const _MetricsSection({
    required this.tab,
    required this.onTabChanged,
    required this.range,
    required this.rangeLabel,
    required this.onCycleRange,
    required this.measures,
    required this.ports,
    required this.now,
  });

  final _DetailMetricTab tab;
  final ValueChanged<_DetailMetricTab> onTabChanged;
  final PortTimeRange range;
  final String rangeLabel;
  final VoidCallback onCycleRange;
  final List<DeviceMeasure> measures;
  final List<InterfaceRecord> ports;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final primarySeries = _selectPrimaryMeasures(tab, measures);
    final totalErrors = ports.fold<double>(
      0,
      (acc, p) => acc + _portErrorCount(p),
    );
    final samplesA = primarySeries.isNotEmpty
        ? primarySeries.first.samples
        : const <double>[];
    final samplesB = primarySeries.length > 1
        ? primarySeries[1].samples
        : const <double>[];

    final figures = _buildSeriesFigures(
      palette: palette,
      tab: tab,
      primarySeries: primarySeries,
      totalErrors: totalErrors,
      hasPorts: ports.isNotEmpty,
    );

    return Padding(
      key: const ValueKey<String>('device_metrics_section'),
      padding: const EdgeInsets.symmetric(horizontal: ShiftSpacing.side),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          ShiftPillSegmentedControl<_DetailMetricTab>(
            options: <ShiftSegmentOption<_DetailMetricTab>>[
              for (final t in _DetailMetricTab.values)
                ShiftSegmentOption<_DetailMetricTab>(value: t, label: t.label),
            ],
            selected: tab,
            onChanged: onTabChanged,
          ),
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Expanded(
                child: figures.isEmpty
                    ? const SizedBox.shrink()
                    : Align(
                        alignment: Alignment.centerLeft,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Row(
                            key: const ValueKey<String>(
                              'device_metrics_figures_row',
                            ),
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: <Widget>[
                              for (
                                var i = 0;
                                i < figures.length;
                                i++
                              ) ...<Widget>[
                                if (i > 0) const SizedBox(width: 20),
                                figures[i],
                              ],
                            ],
                          ),
                        ),
                      ),
              ),
              const SizedBox(width: 8),
              InkWell(
                onTap: onCycleRange,
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 2,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        rangeLabel,
                        style: ShiftTypography.label
                            .toTextStyle(
                              color: palette.colors.brand,
                              platform: palette.platform,
                            )
                            .copyWith(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 16,
                        color: palette.colors.brand,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (samplesA.length >= 2)
            _DeviceMetricsChart(
              primarySeries: primarySeries,
              samplesA: samplesA,
              samplesB: samplesB,
              range: range,
              now: now,
            )
          else
            Container(
              height: 60,
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: palette.colors.line)),
              ),
              alignment: Alignment.centerLeft,
              child: Text(
                'No ${tab.label.toLowerCase()} samples for $rangeLabel',
                style: ShiftTypography.detail.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _DeviceMetricsChart extends StatelessWidget {
  const _DeviceMetricsChart({
    required this.primarySeries,
    required this.samplesA,
    required this.samplesB,
    required this.range,
    required this.now,
  });

  final List<DeviceMeasure> primarySeries;
  final List<double> samplesA;
  final List<double> samplesB;
  final PortTimeRange range;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final hasB = primarySeries.length > 1 && samplesB.length >= 2;
    final activeSeries =
        <({DeviceMeasure measure, Color color, double fillAlpha})>[
          (
            measure: primarySeries.first,
            color: palette.chart[0],
            fillAlpha: 0.25,
          ),
          if (hasB)
            (
              measure: primarySeries[1],
              color: palette.chart[1],
              fillAlpha: 0.2,
            ),
        ];
    final primaryUnit = primarySeries.first.unit;

    var dataMin = double.infinity;
    var dataMax = double.negativeInfinity;
    for (final v in samplesA) {
      if (!v.isFinite) continue;
      if (v < dataMin) dataMin = v;
      if (v > dataMax) dataMax = v;
    }
    if (hasB) {
      for (final v in samplesB) {
        if (!v.isFinite) continue;
        if (v < dataMin) dataMin = v;
        if (v > dataMax) dataMax = v;
      }
    }
    if (!dataMin.isFinite || !dataMax.isFinite) {
      dataMin = 0;
      dataMax = 1;
    }

    final double minY;
    final double maxY;
    if (dataMin >= 0) {
      minY = 0;
      maxY = math.max(dataMax * 1.15, 1.0);
    } else {
      final span = math.max(dataMax - dataMin, 1.0);
      final pad = span * 0.15;
      minY = dataMin - pad;
      maxY = dataMax + pad;
    }
    final interval = math.max((maxY - minY) / 2, 1e-6);

    final pointCount = hasB
        ? math.max(samplesA.length, samplesB.length)
        : samplesA.length;
    final lastIndex = pointCount - 1;
    final midIndex = lastIndex ~/ 2;
    final multiDay = range == PortTimeRange.last7d;
    final startTime = now.subtract(range.duration);
    final midTime = now.subtract(
      Duration(milliseconds: range.duration.inMilliseconds ~/ 2),
    );

    return SizedBox(
      key: const ValueKey<String>('device_metrics_chart'),
      height: 156,
      child: LineChart(
        LineChartData(
          minX: 0,
          maxX: lastIndex.toDouble(),
          minY: minY,
          maxY: maxY,
          gridData: FlGridData(
            show: true,
            drawVerticalLine: false,
            horizontalInterval: interval,
            getDrawingHorizontalLine: (_) =>
                FlLine(color: palette.colors.line, strokeWidth: 1),
          ),
          titlesData: FlTitlesData(
            topTitles: const AxisTitles(
              sideTitles: SideTitles(showTitles: false),
            ),
            rightTitles: const AxisTitles(
              sideTitles: SideTitles(showTitles: false),
            ),
            leftTitles: AxisTitles(
              sideTitles: SideTitles(
                showTitles: true,
                reservedSize: 52,
                interval: interval,
                getTitlesWidget: (value, meta) {
                  if (value < meta.min || value > meta.max) {
                    return const SizedBox.shrink();
                  }
                  if (value != meta.max &&
                      (meta.max - value) < interval * 0.2) {
                    return const SizedBox.shrink();
                  }
                  if (value != meta.min &&
                      (value - meta.min) < interval * 0.2) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Text(
                      formatMetricAxisValue(value, unit: primaryUnit),
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                        tabularFigures: true,
                      ),
                    ),
                  );
                },
              ),
            ),
            bottomTitles: AxisTitles(
              sideTitles: SideTitles(
                showTitles: true,
                reservedSize: 20,
                interval: 1,
                getTitlesWidget: (value, meta) {
                  if (value != value.roundToDouble()) {
                    return const SizedBox.shrink();
                  }
                  final idx = value.round();
                  final String? label;
                  if (idx == 0) {
                    label = formatChartTimestamp(startTime, multiDay: multiDay);
                  } else if (idx == lastIndex) {
                    label = 'now';
                  } else if (pointCount >= 3 && idx == midIndex) {
                    label = formatChartTimestamp(midTime, multiDay: multiDay);
                  } else {
                    label = null;
                  }
                  if (label == null) return const SizedBox.shrink();
                  return SideTitleWidget(
                    meta: meta,
                    space: 4,
                    fitInside: SideTitleFitInsideData.fromTitleMeta(meta),
                    child: Text(
                      label,
                      maxLines: 1,
                      softWrap: false,
                      style: ShiftTypography.caption.toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                        tabularFigures: true,
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          borderData: FlBorderData(show: false),
          lineTouchData: LineTouchData(
            enabled: true,
            handleBuiltInTouches: true,
            touchTooltipData: LineTouchTooltipData(
              fitInsideHorizontally: true,
              fitInsideVertically: true,
              maxContentWidth: 220,
              tooltipMargin: 10,
              tooltipPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 8,
              ),
              tooltipBorderRadius: BorderRadius.circular(ShiftRadii.small),
              getTooltipColor: (_) => palette.colors.ink,
              getTooltipItems: (touchedSpots) => <LineTooltipItem?>[
                for (final spot in touchedSpots)
                  () {
                    if (spot.barIndex < 0 ||
                        spot.barIndex >= activeSeries.length) {
                      return null;
                    }
                    final series = activeSeries[spot.barIndex];
                    final label = series.measure.label.isNotEmpty
                        ? series.measure.label
                        : 'Value';
                    final valueText = formatMetricAxisValue(
                      spot.y,
                      unit: series.measure.unit,
                    );
                    return LineTooltipItem(
                      '$label: $valueText',
                      ShiftTypography.caption.toTextStyle(
                        color: palette.colors.surface,
                        platform: palette.platform,
                        tabularFigures: true,
                        weightOverride: FontWeight.w600,
                      ),
                      textAlign: TextAlign.left,
                    );
                  }(),
              ],
            ),
          ),
          lineBarsData: <LineChartBarData>[
            for (final series in activeSeries)
              LineChartBarData(
                spots: <FlSpot>[
                  for (var i = 0; i < series.measure.samples.length; i++)
                    FlSpot(i.toDouble(), series.measure.samples[i]),
                ],
                color: series.color,
                barWidth: 2,
                dotData: const FlDotData(show: false),
                belowBarData: BarAreaData(
                  show: true,
                  color: series.color.withValues(alpha: series.fillAlpha),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

List<Widget> _buildSeriesFigures({
  required ShiftPalette palette,
  required _DetailMetricTab tab,
  required List<DeviceMeasure> primarySeries,
  required double totalErrors,
  required bool hasPorts,
}) {
  if (tab == _DetailMetricTab.traffic || tab == _DetailMetricTab.system) {
    return <Widget>[
      if (primarySeries.isNotEmpty &&
          _hasMetricValue(primarySeries.first.value))
        _SeriesFigure(
          dotColor: palette.chart[0],
          label: primarySeries.first.label,
          value: primarySeries.first.value.trim(),
          unit: primarySeries.first.unit,
        ),
      if (primarySeries.length > 1 && _hasMetricValue(primarySeries[1].value))
        _SeriesFigure(
          dotColor: palette.chart[1],
          label: primarySeries[1].label,
          value: primarySeries[1].value.trim(),
          unit: primarySeries[1].unit,
        ),
    ];
  }
  if (tab == _DetailMetricTab.replyTime) {
    if (primarySeries.isNotEmpty &&
        _hasMetricValue(primarySeries.first.value)) {
      return <Widget>[
        _SeriesFigure(
          dotColor: palette.chart[0],
          label: primarySeries.first.label,
          value: primarySeries.first.value.trim(),
          unit: primarySeries.first.unit,
        ),
      ];
    }
    return const <Widget>[];
  }
  if (primarySeries.isNotEmpty && _hasMetricValue(primarySeries.first.value)) {
    return <Widget>[
      _SeriesFigure(
        dotColor: palette.status.warning.fill,
        label: primarySeries.first.label.isNotEmpty
            ? primarySeries.first.label
            : 'Port errors',
        value: primarySeries.first.value.trim(),
        unit: primarySeries.first.unit,
      ),
    ];
  }
  if (hasPorts || totalErrors > 0) {
    return <Widget>[
      _SeriesFigure(
        dotColor: palette.status.warning.fill,
        label: 'Port errors',
        value: totalErrors.toInt().toString(),
      ),
    ];
  }
  return const <Widget>[];
}

bool _hasMetricValue(String? raw) {
  if (raw == null) return false;
  final trimmed = raw.trim();
  return trimmed.isNotEmpty && trimmed != '-' && trimmed != '—';
}

class _SeriesFigure extends StatelessWidget {
  const _SeriesFigure({
    required this.dotColor,
    required this.label,
    required this.value,
    this.unit,
  });

  final Color dotColor;
  final String label;
  final String value;
  final String? unit;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: dotColor,
                borderRadius: BorderRadius.circular(3),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: ShiftTypography.detail.toTextStyle(
                color: palette.colors.muted,
                platform: palette.platform,
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: <Widget>[
            Text(
              value,
              style: ShiftTypography.narrow.rowFigure
                  .toTextStyle(
                    color: palette.colors.ink,
                    platform: palette.platform,
                  )
                  .copyWith(fontSize: 22, fontWeight: FontWeight.w700),
            ),
            if (unit != null && unit!.isNotEmpty) ...<Widget>[
              const SizedBox(width: 4),
              Text(
                unit!,
                style: ShiftTypography.label
                    .toTextStyle(
                      color: palette.colors.ink,
                      platform: palette.platform,
                    )
                    .copyWith(fontWeight: FontWeight.w600),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

class _DeviceFactsSection extends StatelessWidget {
  const _DeviceFactsSection({required this.device});

  final DeviceRecord device;

  @override
  Widget build(BuildContext context) {
    final rows = <(String, String)>[
      if (device.ip != null && device.ip!.trim().isNotEmpty)
        ('Address', device.ip!.trim()),
      ('Type', device.kind.name),
      if (vendorFor(device) != 'Unknown vendor') ('Vendor', vendorFor(device)),
      if (device.model != null && device.model!.trim().isNotEmpty)
        ('Model', device.model!.trim()),
      if (device.site != null && device.site!.trim().isNotEmpty)
        ('Site', device.site!.trim()),
      if (device.agentId != null && device.agentId!.trim().isNotEmpty)
        ('Agent', device.agentId!.trim()),
    ];
    return Column(
      children: <Widget>[
        for (var i = 0; i < rows.length; i++) ...<Widget>[
          ShiftRow(title: rows[i].$1, value: rows[i].$2),
          if (i < rows.length - 1)
            const ShiftHairlineDivider(
              indent: ShiftSpacing.side,
              endIndent: ShiftSpacing.side,
            ),
        ],
      ],
    );
  }
}

List<DeviceMeasure> _selectPrimaryMeasures(
  _DetailMetricTab tab,
  List<DeviceMeasure> measures,
) {
  if (measures.isEmpty) return const <DeviceMeasure>[];
  bool matches(DeviceMeasure m) {
    final lower = m.label.toLowerCase();
    return switch (tab) {
      _DetailMetricTab.traffic =>
        lower.contains('in') ||
            lower.contains('out') ||
            lower.contains('traffic') ||
            lower.contains('bps'),
      _DetailMetricTab.replyTime =>
        lower.contains('reply') ||
            lower.contains('rtt') ||
            lower.contains('latency') ||
            lower.contains('ping'),
      _DetailMetricTab.errors =>
        lower.contains('err') ||
            lower.contains('drop') ||
            lower.contains('loss'),
      _DetailMetricTab.system => lower == 'cpu' || lower == 'memory',
    };
  }

  final matched = measures.where(matches).toList(growable: false);
  if (matched.isNotEmpty) return matched;
  return const <DeviceMeasure>[];
}

DeviceDetailData _withMeasures(
  DeviceDetailData detail,
  List<DeviceMeasure> measures,
) => DeviceDetailData(
  device: detail.device,
  openAlerts: detail.openAlerts,
  availabilityHistory: detail.availabilityHistory,
  measures: measures,
  ports: detail.ports,
  neighborUids: detail.neighborUids,
  starredPortUids: detail.starredPortUids,
  portClasses: detail.portClasses,
  portNeighbors: detail.portNeighbors,
);

_DetailMetricTab _defaultMetricTab(List<DeviceMeasure> measures) {
  for (final tab in _DetailMetricTab.values) {
    if (_selectPrimaryMeasures(tab, measures).isNotEmpty) return tab;
  }
  return _DetailMetricTab.traffic;
}

class _DetailErrorBanner extends StatelessWidget {
  const _DetailErrorBanner({
    super.key,
    required this.message,
    required this.onRetry,
  });

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Padding(
      key: key == null
          ? const ValueKey<String>('device_detail_error_banner')
          : null,
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        4,
        ShiftSpacing.xsmall,
        4,
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.error_outline_rounded,
            size: 18,
            color: palette.status.critical.fill,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: ShiftTypography.label.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          TextButton(onPressed: onRetry, child: const Text('Try again')),
        ],
      ),
    );
  }
}

int _portErrorCount(InterfaceRecord port) =>
    ((port.inErrors ?? 0) + (port.outErrors ?? 0)).round();

String _shortDate(DateTime dt) {
  const months = <String>[
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return '${dt.day} ${months[dt.month - 1]}';
}

String _formatDaysOrHours(Duration d) {
  final clamped = d.isNegative ? Duration.zero : d;
  if (clamped.inDays >= 1) {
    return '${clamped.inDays} ${clamped.inDays == 1 ? 'day' : 'days'}';
  }
  if (clamped.inHours >= 1) {
    return '${clamped.inHours} ${clamped.inHours == 1 ? 'hour' : 'hours'}';
  }
  return '${math.max(1, clamped.inMinutes)} min';
}

String _singularKindLabel(String name) {
  const map = <String, String>{
    'Access points': 'access point',
    'Cameras': 'camera',
    'Desktops': 'desktop',
    'Firewalls': 'firewall',
    'Hubs': 'hub',
    'Hypervisors': 'hypervisor',
    'IoT devices': 'IoT device',
    'Laptops': 'laptop',
    'Load balancers': 'load balancer',
    'Phones': 'phone',
    'Printers': 'printer',
    'Routers': 'router',
    'Sensors': 'sensor',
    'Servers': 'server',
    'Storage': 'storage',
    'Switches': 'switch',
    'Tablets': 'tablet',
    'UPS': 'UPS',
    'Virtual machines': 'virtual machine',
  };
  return map[name] ?? name.toLowerCase();
}
