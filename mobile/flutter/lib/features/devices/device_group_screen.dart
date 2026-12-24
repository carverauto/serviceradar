import 'package:material_ui/material_ui.dart';

import '../../core/models/device.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'device_detail_screen.dart';
import 'device_models.dart';
import 'devices_widgets.dart';

/// Drill-in list for a single device group.
///
/// Strictly capped at <=100 rendered rows, with scoped search, offline-first
/// sorting, and a quiet grey folded row for >30d stale devices.
class DeviceGroupScreen extends StatefulWidget {
  const DeviceGroupScreen({
    super.key,
    required this.title,
    required this.devices,
    required this.now,
    this.dataSource,
    this.isQuiet30d = false,
    this.onOpenDevice,
  });

  final String title;
  final List<DeviceRecord> devices;
  final DateTime now;
  final DevicesDataSource? dataSource;
  final bool isQuiet30d;
  final ValueChanged<DeviceRecord>? onOpenDevice;

  @override
  State<DeviceGroupScreen> createState() => _DeviceGroupScreenState();
}

class _DeviceGroupScreenState extends State<DeviceGroupScreen> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';
  bool _showQuiet30d = false;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _openDevice(DeviceRecord device) {
    if (widget.onOpenDevice != null) {
      widget.onOpenDevice!(device);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DeviceDetailScreen(
          device: device,
          dataSource: widget.dataSource,
          now: widget.now,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final filtered = filterDevicesBySearch(widget.devices, _query);
    final sorted = sortDevicesOfflineFirst(filtered, now: widget.now);

    final active = <DeviceRecord>[];
    final stale30d = <DeviceRecord>[];
    if (widget.isQuiet30d) {
      active.addAll(sorted);
    } else {
      for (final d in sorted) {
        if (effectiveDevicePresence(d, widget.now) ==
            DevicePresence.notSeenOver30Days) {
          stale30d.add(d);
        } else {
          active.add(d);
        }
      }
    }

    final cappedActive = capDeviceRows(active);
    final wasCapped = active.length > maxVisibleDeviceRows;
    final remainingBudget = (maxVisibleDeviceRows - cappedActive.length).clamp(
      0,
      maxVisibleDeviceRows,
    );
    final visibleStale = _showQuiet30d
        ? stale30d.take(remainingBudget).toList(growable: false)
        : const <DeviceRecord>[];

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      appBar: AppBar(title: Text(widget.title)),
      body: Column(
        children: <Widget>[
          DeviceSearchBar(
            controller: _searchController,
            onChanged: (value) => setState(() => _query = value),
            hintText: 'Search in ${widget.title}',
          ),
          if (wasCapped)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                0,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Text(
                'Showing first $maxVisibleDeviceRows of ${active.length}. Search to narrow down.',
                key: const ValueKey<String>('group_cap_notice'),
                style: ShiftTypography.caption.toTextStyle(
                  color: palette.colors.muted,
                  platform: palette.platform,
                ),
              ),
            ),
          Expanded(
            child: cappedActive.isEmpty && stale30d.isEmpty
                ? ShiftEmptyView(
                    icon: Icons.search_off_rounded,
                    title: 'No matching devices',
                    actionLabel: _query.isNotEmpty ? 'Clear search' : null,
                    onAction: _query.isNotEmpty
                        ? () {
                            _searchController.clear();
                            setState(() => _query = '');
                          }
                        : null,
                  )
                : ListView(
                    key: const ValueKey<String>('device_group_list'),
                    padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
                    children: <Widget>[
                      for (var i = 0; i < cappedActive.length; i++) ...<Widget>[
                        DeviceRow(
                          device: cappedActive[i],
                          now: widget.now,
                          onTap: () => _openDevice(cappedActive[i]),
                        ),
                        if (i < cappedActive.length - 1)
                          const ShiftHairlineDivider(indent: 60),
                      ],
                      if (stale30d.isNotEmpty) ...<Widget>[
                        const SizedBox(height: ShiftSpacing.medium),
                        QuietNotSeenRow(
                          count: stale30d.length,
                          expanded: _showQuiet30d,
                          onTap: () =>
                              setState(() => _showQuiet30d = !_showQuiet30d),
                        ),
                        for (
                          var i = 0;
                          i < visibleStale.length;
                          i++
                        ) ...<Widget>[
                          DeviceRow(
                            device: visibleStale[i],
                            now: widget.now,
                            onTap: () => _openDevice(visibleStale[i]),
                          ),
                          if (i < visibleStale.length - 1)
                            const ShiftHairlineDivider(indent: 60),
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
