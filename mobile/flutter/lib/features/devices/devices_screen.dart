import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/models/device.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_rows.dart';
import '../../widgets/shift_states.dart';
import 'device_detail_screen.dart';
import 'device_group_screen.dart';
import 'device_models.dart';
import 'devices_widgets.dart';

/// Scale-safe Devices landing screen.
///
/// Invariants:
/// - NO flat "All" tab.
/// - Never renders more than 100 device rows.
/// - Small fleets (`<= 25`) show a flat list sorted offline-first, online by name.
/// - Large fleets (`> 25`) show headline true counts + unknowns grey note,
///   "went offline in 24 h" wave chart (`availability_changed_at`), worst-first
///   grouping switcher (`Type`, `Network`, `Vendor`, `Site` when tagged), quiet
///   grey folded row for >30d stale devices (never red), and an online summary.
class DevicesScreen extends StatefulWidget {
  const DevicesScreen({
    super.key,
    this.dataSource,
    this.initialSnapshot,
    this.now,
    this.onOpenDevice,
  });

  final DevicesDataSource? dataSource;
  final DeviceFleetSnapshot? initialSnapshot;
  final DateTime? now;
  final ValueChanged<DeviceRecord>? onOpenDevice;

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  final TextEditingController _searchController = TextEditingController();
  Timer? _debounce;

  DeviceFleetSnapshot? _snapshot;
  DeviceGroupBy _groupBy = DeviceGroupBy.type;
  bool _loading = false;
  String? _error;

  String _activeQuery = '';
  bool _searching = false;
  List<DeviceRecord>? _searchResults;
  String? _searchError;

  DateTime get _now => widget.now ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _snapshot = widget.initialSnapshot;
    if (_snapshot == null && widget.dataSource != null) {
      _loadFleet();
    }
  }

  @override
  void didUpdateWidget(covariant DevicesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialSnapshot != oldWidget.initialSnapshot &&
        widget.initialSnapshot != null) {
      _snapshot = widget.initialSnapshot;
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadFleet() async {
    final source = widget.dataSource;
    if (source == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final snapshot = await source.loadFleet(now: _now);
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _loading = false;
        if (!snapshot.hasSiteTags && _groupBy == DeviceGroupBy.site) {
          _groupBy = DeviceGroupBy.type;
        }
      });
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  void _onSearchChanged(String raw) {
    _debounce?.cancel();
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _activeQuery = '';
        _searching = false;
        _searchResults = null;
        _searchError = null;
      });
      return;
    }
    setState(() {
      _activeQuery = trimmed;
      _searchError = null;
    });
    _debounce = Timer(const Duration(milliseconds: 220), () {
      _executeSearch(trimmed);
    });
  }

  Future<void> _executeSearch(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;

    final source = widget.dataSource;
    if (source == null) {
      final local = filterDevicesBySearch(
        _snapshot?.devices ?? const <DeviceRecord>[],
        trimmed,
      );
      setState(() {
        _searching = false;
        _searchResults = capDeviceRows(
          sortDevicesOfflineFirst(local, now: _now),
        );
      });
      return;
    }

    setState(() {
      _searching = true;
      _searchError = null;
    });
    try {
      final rows = await source.searchDevices(
        trimmed,
        limit: maxVisibleDeviceRows,
      );
      if (!mounted || _activeQuery != trimmed) return;
      setState(() {
        _searching = false;
        _searchResults = capDeviceRows(rows);
      });
    } catch (err) {
      if (!mounted || _activeQuery != trimmed) return;
      setState(() {
        _searching = false;
        _searchError = sanitizeShiftErrorMessage(err.toString());
      });
    }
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
          now: _now,
        ),
      ),
    );
  }

  void _openGroup(
    String title,
    List<DeviceRecord> devices, {
    bool isQuiet30d = false,
  }) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DeviceGroupScreen(
          title: title,
          devices: devices,
          now: _now,
          dataSource: widget.dataSource,
          isQuiet30d: isQuiet30d,
          onOpenDevice: widget.onOpenDevice,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final snapshot = _snapshot;

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      appBar: AppBar(title: const Text('Devices')),
      body: Column(
        children: <Widget>[
          DeviceSearchBar(
            controller: _searchController,
            onChanged: _onSearchChanged,
            onSubmitted: _executeSearch,
          ),
          Expanded(
            child: _activeQuery.isNotEmpty
                ? _buildSearchBody(palette)
                : _buildMainBody(palette, snapshot),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBody(ShiftPalette palette) {
    if (_searching) {
      return const _DevicesSkeleton();
    }
    if (_searchError != null) {
      return ShiftErrorView(
        title: 'Search unavailable',
        message: _searchError!,
        onRetry: () => _executeSearch(_activeQuery),
      );
    }
    final results = _searchResults ?? const <DeviceRecord>[];
    if (results.isEmpty) {
      return ShiftEmptyView(
        icon: Icons.search_off_rounded,
        title: 'No matching devices',
        message: 'Try a different hostname, IP address, or name.',
        actionLabel: 'Clear search',
        onAction: () {
          _searchController.clear();
          _onSearchChanged('');
        },
      );
    }
    final visible = capDeviceRows(results);
    return ListView.separated(
      key: const ValueKey<String>('devices_search_results'),
      padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
      itemCount: visible.length,
      separatorBuilder: (_, _) => const ShiftHairlineDivider(indent: 60),
      itemBuilder: (context, index) => DeviceRow(
        device: visible[index],
        now: _now,
        onTap: () => _openDevice(visible[index]),
      ),
    );
  }

  Widget _buildMainBody(ShiftPalette palette, DeviceFleetSnapshot? snapshot) {
    if (_loading && snapshot == null) {
      return const _DevicesSkeleton();
    }
    if (_error != null && snapshot == null) {
      return ShiftErrorView(message: _error!, onRetry: _loadFleet);
    }
    if (snapshot == null || snapshot.totalCount == 0) {
      return const ShiftEmptyView(
        icon: Icons.devices_other_rounded,
        title: 'No devices yet',
        message:
            'Devices appear here once ServiceRadar starts discovering them.',
      );
    }

    if (snapshot.isSmallFleet) {
      return _buildSmallFleet(palette, snapshot);
    }
    return _buildLargeFleet(palette, snapshot);
  }

  Widget _buildSmallFleet(ShiftPalette palette, DeviceFleetSnapshot snapshot) {
    final activeDevices = <DeviceRecord>[];
    final stale30d = <DeviceRecord>[];
    for (final device in snapshot.devices) {
      if (effectiveDevicePresence(device, _now) ==
          DevicePresence.notSeenOver30Days) {
        stale30d.add(device);
      } else {
        activeDevices.add(device);
      }
    }
    final sorted = capDeviceRows(
      sortDevicesOfflineFirst(activeDevices, now: _now),
    );

    return RefreshIndicator(
      onRefresh: _loadFleet,
      child: ListView(
        key: const ValueKey<String>('devices_small_fleet_list'),
        padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
        children: <Widget>[
          _FleetHeadline(snapshot: snapshot),
          const SizedBox(height: ShiftSpacing.small),
          for (var i = 0; i < sorted.length; i++) ...<Widget>[
            DeviceRow(
              device: sorted[i],
              now: _now,
              onTap: () => _openDevice(sorted[i]),
            ),
            if (i < sorted.length - 1) const ShiftHairlineDivider(indent: 60),
          ],
          if (stale30d.isNotEmpty) ...<Widget>[
            const SizedBox(height: ShiftSpacing.medium),
            QuietNotSeenRow(
              count: stale30d.length,
              onTap: () => _openGroup(
                'Not seen for over 30 days',
                stale30d,
                isQuiet30d: true,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildLargeFleet(ShiftPalette palette, DeviceFleetSnapshot snapshot) {
    final activeDevices = snapshot.devices
        .where(
          (d) =>
              effectiveDevicePresence(d, _now) !=
              DevicePresence.notSeenOver30Days,
        )
        .toList(growable: false);
    final stale30d = snapshot.devices
        .where(
          (d) =>
              effectiveDevicePresence(d, _now) ==
              DevicePresence.notSeenOver30Days,
        )
        .toList(growable: false);
    final onlineDevices = snapshot.devices
        .where((d) => effectiveDevicePresence(d, _now) == DevicePresence.online)
        .toList(growable: false);

    final effectiveGroupBy =
        (!snapshot.hasSiteTags && _groupBy == DeviceGroupBy.site)
        ? DeviceGroupBy.type
        : _groupBy;
    final groups = groupDevices(activeDevices, effectiveGroupBy, now: _now);

    return RefreshIndicator(
      onRefresh: _loadFleet,
      child: ListView(
        key: const ValueKey<String>('devices_large_fleet_list'),
        padding: const EdgeInsets.only(bottom: ShiftSpacing.large),
        children: <Widget>[
          _FleetHeadline(snapshot: snapshot),
          const SizedBox(height: ShiftSpacing.medium),
          WentOfflineWaveChart(buckets: snapshot.wentOffline24h),
          const SizedBox(height: ShiftSpacing.aboveSection),
          DeviceGroupBySwitcher(
            selected: effectiveGroupBy,
            includeSite: snapshot.hasSiteTags,
            onSelected: (next) => setState(() => _groupBy = next),
          ),
          ShiftSectionHeader(
            title: 'By ${effectiveGroupBy.label.toLowerCase()}',
          ),
          for (var i = 0; i < groups.length; i++) ...<Widget>[
            ShiftGroupRow(
              key: ValueKey<String>('device_group_row_${groups[i].id}'),
              label: groups[i].label,
              count: groups[i].offlineCount > 0
                  ? groups[i].offlineCount
                  : groups[i].totalCount,
              fraction: groups[i].fraction,
              barColor: groups[i].hasActiveOffline
                  ? palette.status.critical.fill
                  : palette.colors.muted,
              trailing: ShiftTrailing.chevron,
              onTap: () => _openGroup(groups[i].label, groups[i].devices),
            ),
            if (i < groups.length - 1) const ShiftHairlineDivider(),
          ],
          if (stale30d.isNotEmpty) ...<Widget>[
            const SizedBox(height: ShiftSpacing.medium),
            QuietNotSeenRow(
              count: stale30d.length,
              onTap: () => _openGroup(
                'Not seen for over 30 days',
                stale30d,
                isQuiet30d: true,
              ),
            ),
          ],
          if (snapshot.onlineCount > 0) ...<Widget>[
            const SizedBox(height: ShiftSpacing.medium),
            const ShiftHairlineDivider(indent: 0),
            OnlineSummaryRow(
              count: snapshot.onlineCount,
              onTap: () => _openGroup('Online devices', onlineDevices),
            ),
          ],
        ],
      ),
    );
  }
}

class _FleetHeadline extends StatelessWidget {
  const _FleetHeadline({required this.snapshot});

  final DeviceFleetSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final unknownNote = snapshot.unknownNote;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        ShiftSpacing.small,
        ShiftSpacing.side,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            snapshot.headlineSentence,
            key: const ValueKey<String>('devices_headline'),
            style: ShiftTypography.narrow.pageTitle.toTextStyle(
              color: palette.colors.ink,
              platform: palette.platform,
            ),
          ),
          if (unknownNote != null) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              unknownNote,
              key: const ValueKey<String>('devices_unknown_note'),
              style: ShiftTypography.detail.toTextStyle(
                color: palette.status.unknown.foreground,
                platform: palette.platform,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _DevicesSkeleton extends StatelessWidget {
  const _DevicesSkeleton();

  @override
  Widget build(BuildContext context) {
    return ListView.separated(
      padding: const EdgeInsets.all(ShiftSpacing.side),
      itemCount: 6,
      separatorBuilder: (_, _) => const SizedBox(height: ShiftSpacing.medium),
      itemBuilder: (_, _) => ShiftSkeleton.block(height: 56),
    );
  }
}
