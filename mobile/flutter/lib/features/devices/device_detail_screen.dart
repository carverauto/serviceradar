import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/alert.dart';
import '../../core/models/device.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/device_icon_widget.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'device_models.dart';
import 'device_ports_screen.dart';

/// Device detail view showing icon + status, middle-truncated hostname,
/// availability timeline, open alerts (including acknowledged), reply time /
/// agent measures, and a Ports preview one tap away from full port charts.
class DeviceDetailScreen extends StatefulWidget {
  const DeviceDetailScreen({
    super.key,
    required this.device,
    this.dataSource,
    this.initialDetail,
    this.now,
    this.onOpenAlert,
  });

  final DeviceRecord device;
  final DevicesDataSource? dataSource;
  final DeviceDetailData? initialDetail;
  final DateTime? now;
  final ValueChanged<AlertRecord>? onOpenAlert;

  @override
  State<DeviceDetailScreen> createState() => _DeviceDetailScreenState();
}

class _DeviceDetailScreenState extends State<DeviceDetailScreen> {
  DeviceDetailData? _detail;
  bool _loading = false;
  String? _error;

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _detail = widget.initialDetail ?? DeviceDetailData(device: widget.device);
    if (widget.initialDetail == null && widget.dataSource != null) {
      _loadDetail();
    }
  }

  Future<void> _loadDetail() async {
    final source = widget.dataSource;
    if (source == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final loaded = await source.loadDeviceDetail(widget.device.uid);
      if (!mounted) return;
      setState(() {
        _detail = loaded;
        _loading = false;
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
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

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final detail = _detail ?? DeviceDetailData(device: widget.device);
    final device = detail.device;
    final presence = effectiveDevicePresence(device, _now);
    final badge = switch (presence) {
      DevicePresence.offline => DeviceBadgeStatus.offline,
      DevicePresence.unknown ||
      DevicePresence.notSeenOver30Days => DeviceBadgeStatus.unknown,
      DevicePresence.online => DeviceBadgeStatus.none,
    };
    final statusWord = switch (presence) {
      DevicePresence.online => 'Online',
      DevicePresence.offline => 'Offline',
      DevicePresence.notSeenOver30Days => 'Not seen >30d',
      DevicePresence.unknown => 'Unknown',
    };
    final statusColor = switch (presence) {
      DevicePresence.online => palette.status.ok.foreground,
      DevicePresence.offline => palette.status.critical.foreground,
      DevicePresence.notSeenOver30Days ||
      DevicePresence.unknown => palette.status.unknown.foreground,
    };

    final classifiedPorts = classifyPorts(
      detail.ports,
      neighborUids: detail.neighborUids,
      starredUids: detail.starredPortUids,
      portClasses: detail.portClasses,
      portNeighbors: detail.portNeighbors,
    );
    final previewPorts = <ClassifiedPort>[
      ...classifiedPorts.upPorts,
      ...classifiedPorts.importantDownPorts,
    ].take(4).toList(growable: false);

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      appBar: AppBar(title: const Text('Device')),
      body: _error != null && _detail == null
          ? ShiftErrorView(message: _error!, onRetry: _loadDetail)
          : ListView(
              key: const ValueKey<String>('device_detail_list'),
              padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ShiftSpacing.side,
                    ShiftSpacing.small,
                    ShiftSpacing.side,
                    ShiftSpacing.medium,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: <Widget>[
                      DeviceIconWidget(
                        kind: device.deviceType,
                        size: 36,
                        muted: presence == DevicePresence.notSeenOver30Days,
                        badge: badge,
                        semanticsLabel: device.kind.name,
                      ),
                      const SizedBox(width: ShiftSpacing.medium),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            MiddleEllipsisText(
                              device.displayName,
                              key: const ValueKey<String>(
                                'device_detail_hostname',
                              ),
                              style: ShiftTypography.narrow.sheetTitle
                                  .toTextStyle(
                                    color: palette.colors.ink,
                                    platform: palette.platform,
                                  ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              <String>[
                                statusWord,
                                if (device.ip != null &&
                                    device.ip!.trim().isNotEmpty)
                                  device.ip!.trim(),
                              ].join(' · '),
                              style: ShiftTypography.label.toTextStyle(
                                color: statusColor,
                                platform: palette.platform,
                              ),
                            ),
                          ],
                        ),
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
                _DeviceFactsSection(device: device),
                const ShiftSectionHeader(title: 'Availability timeline'),
                _AvailabilityTimeline(
                  events: detail.availabilityHistory,
                  now: _now,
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
                          ? () => widget.onOpenAlert!(detail.openAlerts[i])
                          : null,
                    ),
                    if (i < detail.openAlerts.length - 1)
                      const ShiftHairlineDivider(),
                  ],
                if (detail.measures.isNotEmpty) ...<Widget>[
                  const ShiftSectionHeader(title: 'Reply time & measures'),
                  for (var i = 0; i < detail.measures.length; i++) ...<Widget>[
                    _MeasureRow(measure: detail.measures[i]),
                    if (i < detail.measures.length - 1)
                      const ShiftHairlineDivider(),
                  ],
                ],
                ShiftSectionHeader(
                  title: 'Ports (${detail.ports.length})',
                  trailing: detail.ports.isNotEmpty
                      ? TextButton(
                          key: const ValueKey<String>('open_all_ports_button'),
                          onPressed: () => _openPorts(detail),
                          child: const Text('All ports'),
                        )
                      : null,
                ),
                if (detail.ports.isEmpty)
                  const ShiftRow(title: 'No ports reported')
                else ...<Widget>[
                  for (var i = 0; i < previewPorts.length; i++) ...<Widget>[
                    ShiftRow(
                      title: previewPorts[i].displayName,
                      subtitle: previewPorts[i].isUp
                          ? 'Up'
                          : previewPorts[i].reasons
                                .map((r) => r.label)
                                .join(' · '),
                      value: formatLinkSpeed(previewPorts[i].port.speedBps),
                      trailing: ShiftTrailing.chevron,
                      onTap: () => _openPorts(detail),
                    ),
                    if (i < previewPorts.length - 1)
                      const ShiftHairlineDivider(),
                  ],
                  if (classifiedPorts.quietDownPorts.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        ShiftSpacing.side,
                        ShiftSpacing.small,
                        ShiftSpacing.side,
                        0,
                      ),
                      child: Text(
                        '${classifiedPorts.quietDownPorts.length} other ports down',
                        style: ShiftTypography.detail.toTextStyle(
                          color: palette.status.unknown.foreground,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                ],
              ],
            ),
    );
  }
}

class _DeviceFactsSection extends StatelessWidget {
  const _DeviceFactsSection({required this.device});

  final DeviceRecord device;

  @override
  Widget build(BuildContext context) {
    final rows = <(String, String)>[
      ('Type', device.kind.name),
      if (vendorFor(device) != 'Unknown vendor') ('Vendor', vendorFor(device)),
      if (device.site != null && device.site!.trim().isNotEmpty)
        ('Site', device.site!.trim()),
      if (device.agentId != null && device.agentId!.trim().isNotEmpty)
        ('Agent', device.agentId!.trim()),
    ];
    return Column(
      children: <Widget>[
        for (var i = 0; i < rows.length; i++) ...<Widget>[
          ShiftRow(title: rows[i].$1, value: rows[i].$2),
          if (i < rows.length - 1) const ShiftHairlineDivider(),
        ],
      ],
    );
  }
}

class _AvailabilityTimeline extends StatelessWidget {
  const _AvailabilityTimeline({required this.events, required this.now});

  final List<DeviceAvailabilityEvent> events;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    if (events.isEmpty) {
      return const ShiftRow(title: 'No recent availability changes');
    }
    return Column(
      children: <Widget>[
        for (var i = 0; i < events.length; i++) ...<Widget>[
          ShiftRow(
            title: events[i].available ? 'Online' : 'Offline',
            subtitle: events[i].reason,
            value:
                'noticed at ${formatNoticedAt(events[i].changedAt, now: now)}',
            leading: Icon(
              events[i].available
                  ? Icons.check_circle_outline_rounded
                  : Icons.highlight_off_rounded,
              size: 18,
              color: events[i].available
                  ? palette.status.ok.foreground
                  : palette.status.critical.foreground,
            ),
          ),
          if (i < events.length - 1) const ShiftHairlineDivider(),
        ],
      ],
    );
  }
}

class _MeasureRow extends StatelessWidget {
  const _MeasureRow({required this.measure});

  final DeviceMeasure measure;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final valueText = measure.unit != null
        ? '${measure.value} ${measure.unit}'
        : measure.value;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: ShiftSpacing.side,
        vertical: 12,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              measure.label,
              style: ShiftTypography.body.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          if (measure.samples.length >= 2) ...<Widget>[
            SizedBox(
              width: 72,
              height: 24,
              child: LineChart(
                LineChartData(
                  gridData: const FlGridData(show: false),
                  titlesData: const FlTitlesData(show: false),
                  borderData: FlBorderData(show: false),
                  lineTouchData: const LineTouchData(enabled: false),
                  lineBarsData: <LineChartBarData>[
                    LineChartBarData(
                      spots: <FlSpot>[
                        for (var i = 0; i < measure.samples.length; i++)
                          FlSpot(i.toDouble(), measure.samples[i]),
                      ],
                      color: palette.chart[0],
                      barWidth: 2,
                      dotData: const FlDotData(show: false),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: ShiftSpacing.medium),
          ],
          Text(
            valueText,
            style: ShiftTypography.narrow.rowFigure.toTextStyle(
              color: palette.colors.ink,
              platform: palette.platform,
            ),
          ),
        ],
      ),
    );
  }
}
