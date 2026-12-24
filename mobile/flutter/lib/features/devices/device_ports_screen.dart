import 'package:material_ui/material_ui.dart';

import '../../core/models/device.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'device_models.dart';
import 'port_detail_screen.dart';

/// Full port list for a single device.
///
/// Rules:
/// - Up ports come FIRST.
/// - "Ports that matter" are highlighted (inventory neighbor, class e.g. WAN,
///   starred, or solid block of >=12 adjacent down ports).
/// - Remaining down ports appear in a quiet non-red summary line.
/// - Every timestamp is labeled `"noticed at"` (never `"since"`).
class DevicePortsScreen extends StatefulWidget {
  const DevicePortsScreen({
    super.key,
    required this.deviceName,
    required this.deviceUid,
    required this.ports,
    this.neighborUids = const <String>{},
    this.starredPortUids = const <String>{},
    this.portClasses = const <String, String>{},
    this.portNeighbors = const <String, String>{},
    this.noticedAtByUid = const <String, DateTime>{},
    this.dataSource,
    this.now,
  });

  final String deviceName;
  final String deviceUid;
  final List<InterfaceRecord> ports;
  final Set<String> neighborUids;
  final Set<String> starredPortUids;
  final Map<String, String> portClasses;
  final Map<String, String> portNeighbors;
  final Map<String, DateTime> noticedAtByUid;
  final DevicesDataSource? dataSource;
  final DateTime? now;

  @override
  State<DevicePortsScreen> createState() => _DevicePortsScreenState();
}

class _DevicePortsScreenState extends State<DevicePortsScreen> {
  bool _showQuietDown = false;
  late Set<String> _starred;
  final Set<String> _unstarred = <String>{};

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _starred = Set<String>.of(widget.starredPortUids);
  }

  void _openPort(ClassifiedPort port) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PortDetailScreen(
          deviceUid: widget.deviceUid,
          deviceName: widget.deviceName,
          classifiedPort: port,
          isStarred:
              !_unstarred.contains(port.port.interfaceUid) &&
              (port.port.favorited ||
                  _starred.contains(port.port.interfaceUid)),
          onToggleStar: (next) {
            final uid = port.port.interfaceUid;
            setState(() {
              if (next) {
                _starred.add(uid);
                _unstarred.remove(uid);
              } else {
                _starred.remove(uid);
                _unstarred.add(uid);
              }
            });
          },
          dataSource: widget.dataSource,
          now: _now,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final summary = classifyPorts(
      widget.ports,
      neighborUids: widget.neighborUids,
      starredUids: _starred,
      unstarredUids: _unstarred,
      portClasses: widget.portClasses,
      portNeighbors: widget.portNeighbors,
      noticedAtByUid: widget.noticedAtByUid,
    );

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
                        '${widget.deviceName} ports',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.narrow.pageTitle.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: summary.totalCount == 0
                ? const ShiftEmptyView(
                    icon: Icons.settings_input_component_rounded,
                    title: 'No ports reported',
                  )
                : ListView(
                    key: const ValueKey<String>('device_ports_list'),
                    padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
                    children: <Widget>[
                      if (summary.upPorts.isNotEmpty) ...<Widget>[
                        ShiftSectionHeader(
                          title: 'Up (${summary.upPorts.length})',
                        ),
                        for (
                          var i = 0;
                          i < summary.upPorts.length;
                          i++
                        ) ...<Widget>[
                          _PortRow(
                            item: summary.upPorts[i],
                            now: _now,
                            onTap: () => _openPort(summary.upPorts[i]),
                          ),
                          if (i < summary.upPorts.length - 1)
                            const ShiftHairlineDivider(),
                        ],
                      ],
                      if (summary.importantDownPorts.isNotEmpty) ...<Widget>[
                        ShiftSectionHeader(
                          title:
                              'Ports that matter (${summary.importantDownPorts.length})',
                        ),
                        for (
                          var i = 0;
                          i < summary.importantDownPorts.length;
                          i++
                        ) ...<Widget>[
                          _PortRow(
                            item: summary.importantDownPorts[i],
                            now: _now,
                            highlight: true,
                            onTap: () =>
                                _openPort(summary.importantDownPorts[i]),
                          ),
                          if (i < summary.importantDownPorts.length - 1)
                            const ShiftHairlineDivider(),
                        ],
                      ],
                      if (summary.quietDownPorts.isNotEmpty) ...<Widget>[
                        const SizedBox(height: ShiftSpacing.medium),
                        InkWell(
                          key: const ValueKey<String>(
                            'quiet_other_down_ports_row',
                          ),
                          onTap: () =>
                              setState(() => _showQuietDown = !_showQuietDown),
                          child: Container(
                            margin: const EdgeInsets.symmetric(
                              horizontal: ShiftSpacing.side,
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: ShiftSpacing.medium,
                              vertical: 12,
                            ),
                            decoration: BoxDecoration(
                              color: palette.colors.subtle,
                              borderRadius: BorderRadius.circular(
                                ShiftRadii.control,
                              ),
                            ),
                            child: Row(
                              children: <Widget>[
                                Icon(
                                  Icons.remove_circle_outline_rounded,
                                  size: 18,
                                  color: palette.status.unknown.foreground,
                                ),
                                const SizedBox(width: ShiftSpacing.small),
                                Expanded(
                                  child: Text(
                                    '${summary.quietDownPorts.length} other ports down',
                                    style: ShiftTypography.detail.toTextStyle(
                                      color: palette.status.unknown.foreground,
                                      platform: palette.platform,
                                    ),
                                  ),
                                ),
                                Icon(
                                  _showQuietDown
                                      ? Icons.expand_less_rounded
                                      : Icons.expand_more_rounded,
                                  size: 20,
                                  color: palette.status.unknown.foreground,
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (_showQuietDown)
                          for (
                            var i = 0;
                            i < summary.quietDownPorts.length;
                            i++
                          ) ...<Widget>[
                            _PortRow(
                              item: summary.quietDownPorts[i],
                              now: _now,
                              muted: true,
                              onTap: () => _openPort(summary.quietDownPorts[i]),
                            ),
                            if (i < summary.quietDownPorts.length - 1)
                              const ShiftHairlineDivider(),
                          ],
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _PortRow extends StatelessWidget {
  const _PortRow({
    required this.item,
    required this.now,
    this.highlight = false,
    this.muted = false,
    this.onTap,
  });

  final ClassifiedPort item;
  final DateTime now;
  final bool highlight;
  final bool muted;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final noticed = item.effectiveNoticedAt;
    final parts = <String>[
      if (item.reasons.isNotEmpty) item.reasons.map((r) => r.label).join(' · '),
      if (item.neighborName != null && item.neighborName!.isNotEmpty)
        item.neighborName!,
      if (noticed != null) 'noticed at ${formatNoticedAt(noticed, now: now)}',
    ];
    final speed = formatLinkSpeed(item.port.speedBps);
    final iconColor = item.isUp
        ? palette.status.ok.foreground
        : highlight
        ? palette.status.critical.foreground
        : palette.status.unknown.foreground;

    return ShiftRow(
      key: ValueKey<String>('port_row_${item.port.interfaceUid}'),
      title: item.displayName,
      subtitle: parts.isEmpty ? null : parts.join(' · '),
      value: speed,
      leading: Icon(
        item.isUp
            ? Icons.check_circle_outline_rounded
            : muted
            ? Icons.remove_circle_outline_rounded
            : Icons.error_outline_rounded,
        size: 18,
        color: iconColor,
      ),
      trailing: ShiftTrailing.chevron,
      onTap: onTap,
    );
  }
}
