import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/device.dart';
import '../../theme/shift_theme.dart';
import '../../widgets/shift_chrome.dart';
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
    this.clock,
    this.onOpenDevice,
  });

  final DevicesDataSource? dataSource;
  final DeviceFleetSnapshot? initialSnapshot;
  final DateTime Function()? clock;
  final ValueChanged<DeviceRecord>? onOpenDevice;

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  final TextEditingController _searchController = TextEditingController();
  Timer? _debounce;

  DeviceFleetSnapshot? _snapshot;
  ValueListenable<DeviceFleetSnapshot?>? _fleetListenable;
  DeviceGroupBy _groupBy = DeviceGroupBy.type;
  bool _hydrating = false;
  bool _loading = false;
  bool _refreshing = false;
  String? _error;
  String? _staleError;

  static const Duration _fleetCacheTtl = Duration(seconds: 60);

  String _activeQuery = '';
  bool _searching = false;
  List<DeviceRecord>? _searchResults;
  String? _searchError;

  DateTime get _now => (widget.clock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    final source = widget.dataSource;
    _snapshot = widget.initialSnapshot ?? source?.cachedFleet;
    _attachFleetListenable(source);
    if (widget.initialSnapshot == null && source != null) {
      if (_snapshot == null &&
          source is SrqlDevicesDataSource &&
          source.loadDiskCache != null) {
        _hydrateAndLoad(source);
      } else {
        _refreshIfNeeded(source);
      }
    }
  }

  void _attachFleetListenable(DevicesDataSource? source) {
    final next = source?.fleetListenable;
    if (identical(_fleetListenable, next)) return;
    _fleetListenable?.removeListener(_onFleetListenableChanged);
    _fleetListenable = next;
    _fleetListenable?.addListener(_onFleetListenableChanged);
  }

  void _onFleetListenableChanged() {
    if (!mounted) return;
    final next = _fleetListenable?.value;
    if (next == null) {
      if (_snapshot == null) return;
      setState(() {
        _snapshot = null;
        _staleError = null;
      });
      unawaited(_loadFleet());
      return;
    }
    if (identical(next, _snapshot)) return;
    setState(() {
      _snapshot = next;
      _hydrating = false;
      _loading = false;
      _error = null;
      if (!next.hasSiteTags && _groupBy == DeviceGroupBy.site) {
        _groupBy = DeviceGroupBy.type;
      }
    });
  }

  void _refreshIfNeeded(DevicesDataSource source) {
    final cachedAt = source.cachedFleetAt;
    final age = cachedAt == null
        ? null
        : _now.toUtc().difference(cachedAt.toUtc());
    final cacheIsFresh =
        _snapshot != null &&
        age != null &&
        !age.isNegative &&
        age < _fleetCacheTtl;
    if (_snapshot == null) {
      _loadFleet();
    } else if (!cacheIsFresh) {
      _loadFleet(silent: true);
    }
  }

  Future<void> _hydrateAndLoad(SrqlDevicesDataSource source) async {
    _hydrating = true;
    await source.hydrateFromDisk();
    if (!mounted) return;
    final hydrated = source.cachedFleet;
    setState(() {
      _hydrating = false;
      if (_snapshot == null && hydrated != null) {
        _snapshot = hydrated;
        _loading = false;
        _error = null;
        if (!hydrated.hasSiteTags && _groupBy == DeviceGroupBy.site) {
          _groupBy = DeviceGroupBy.type;
        }
      }
    });
    _refreshIfNeeded(source);
  }

  @override
  void didUpdateWidget(covariant DevicesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.dataSource != oldWidget.dataSource) {
      _attachFleetListenable(widget.dataSource);
      if (widget.initialSnapshot == null && _snapshot == null) {
        final cached = widget.dataSource?.cachedFleet;
        if (cached != null) _snapshot = cached;
      }
    }
    if (widget.initialSnapshot != oldWidget.initialSnapshot &&
        widget.initialSnapshot != null) {
      _snapshot = widget.initialSnapshot;
    }
  }

  @override
  void dispose() {
    _fleetListenable?.removeListener(_onFleetListenableChanged);
    _debounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadFleet({bool silent = false}) async {
    final source = widget.dataSource;
    if (source == null) return;
    final hasCached = silent && _snapshot != null;
    setState(() {
      if (hasCached) {
        _refreshing = true;
        _staleError = null;
      } else {
        _loading = true;
        _error = null;
        _staleError = null;
      }
    });
    try {
      final snapshot = await source.loadFleet(now: _now);
      if (!mounted) return;
      setState(() {
        _snapshot = snapshot;
        _loading = false;
        _refreshing = false;
        _error = null;
        _staleError = null;
        if (!snapshot.hasSiteTags && _groupBy == DeviceGroupBy.site) {
          _groupBy = DeviceGroupBy.type;
        }
      });
    } catch (err) {
      if (!mounted) return;
      final message = sanitizeShiftErrorMessage(err.toString());
      setState(() {
        _loading = false;
        _refreshing = false;
        if (hasCached && _snapshot != null) {
          _staleError = message;
        } else {
          _error = message;
        }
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
    int? totalCount,
    int? offlineCount,
    int? onlineCount,
    DeviceGroupBy? groupBy,
    bool initialShowOnline = true,
    Future<List<DeviceRecord>> Function(bool online)? onLoadSegment,
  }) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DeviceGroupScreen(
          title: title,
          devices: devices,
          now: _now,
          dataSource: widget.dataSource,
          isQuiet30d: isQuiet30d,
          totalCount: totalCount,
          offlineCount: offlineCount,
          onlineCount: onlineCount,
          groupBy: groupBy,
          initialShowOnline: initialShowOnline,
          onLoadSegment: onLoadSegment,
          onOpenDevice: widget.onOpenDevice,
        ),
      ),
    );
  }

  Future<List<DeviceRecord>> Function(bool online)? _fleetSegmentLoader() {
    final source = widget.dataSource;
    if (source is! SrqlDevicesDataSource) return null;
    final now = _now;
    return (online) => source.loadSegmentDevices(online: online, now: now);
  }

  void _openBreakdownGroup(DeviceGroupSummary group) {
    final source = widget.dataSource;
    final needsRemoteLoad =
        source is SrqlDevicesDataSource &&
        (group.devices.isEmpty || group.devices.length < group.totalCount);
    final initialShowOnline =
        !(group.onlineCount == 0 && group.offlineCount > 0);
    if (!needsRemoteLoad) {
      _openGroup(
        group.label,
        group.devices,
        totalCount: group.totalCount,
        offlineCount: group.offlineCount,
        onlineCount: group.onlineCount,
        groupBy: group.groupBy,
        initialShowOnline: initialShowOnline,
      );
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _RemoteGroupLoaderScreen(
          title: group.label,
          groupBy: group.groupBy,
          groupKey: group.id,
          rawKeys: group.rawKeys,
          totalCount: group.totalCount,
          offlineCount: group.offlineCount,
          onlineCount: group.onlineCount,
          source: source,
          fallbackDevices: group.devices,
          now: _now,
          initialShowOnline: initialShowOnline,
          onOpenDevice: widget.onOpenDevice,
        ),
      ),
    );
  }

  List<DeviceGroupSummary> _groupsFor(
    DeviceFleetSnapshot snapshot,
    DeviceGroupBy by,
    List<DeviceRecord> activeDevices,
  ) {
    final server = snapshot.serverGroups[by];
    if (server != null && server.isNotEmpty) {
      return server;
    }
    return groupDevices(activeDevices, by, now: _now);
  }

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final snapshot = _snapshot;

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            const ShiftPageHeader(
              title: 'Devices',
              padding: EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.xsmall,
                ShiftSpacing.side,
                ShiftSpacing.xsmall + 2,
              ),
            ),
            DeviceSearchBar(
              controller: _searchController,
              onChanged: _onSearchChanged,
              onSubmitted: _executeSearch,
            ),
            if (_refreshing)
              LinearProgressIndicator(
                key: const ValueKey<String>('devices_refreshing_indicator'),
                minHeight: 2,
                backgroundColor: palette.colors.line,
                color: palette.colors.brand,
              ),
            if (_staleError != null && snapshot != null && _activeQuery.isEmpty)
              _DevicesStaleBanner(
                message: _staleError!,
                onRetry: () => _loadFleet(silent: true),
              ),
            Expanded(
              child: _activeQuery.isNotEmpty
                  ? _buildSearchBody(palette)
                  : _buildMainBody(palette, snapshot),
            ),
          ],
        ),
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
      padding: const EdgeInsets.only(bottom: 96),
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
    if (_hydrating && snapshot == null) {
      return const SizedBox.shrink();
    }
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
    final offlineDevices = <DeviceRecord>[];
    for (final device in snapshot.devices) {
      final presence = effectiveDevicePresence(device, _now);
      if (presence == DevicePresence.notSeenOver30Days) {
        stale30d.add(device);
      } else {
        activeDevices.add(device);
        if (presence == DevicePresence.offline) {
          offlineDevices.add(device);
        }
      }
    }
    final sorted = capDeviceRows(
      sortDevicesOfflineFirst(activeDevices, now: _now),
    );
    final summary = _buildSummarySentence(
      snapshot,
      _groupsFor(snapshot, DeviceGroupBy.type, activeDevices),
      _groupsFor(snapshot, DeviceGroupBy.network, activeDevices),
      _now,
    );

    return RefreshIndicator(
      onRefresh: () => _loadFleet(silent: true),
      child: ListView(
        key: const ValueKey<String>('devices_small_fleet_list'),
        padding: const EdgeInsets.only(bottom: 96),
        children: <Widget>[
          _FleetHeadline(
            snapshot: snapshot,
            summary: summary,
            onTapOffline: offlineDevices.isNotEmpty
                ? () => _openGroup(
                    'Offline devices',
                    offlineDevices,
                    initialShowOnline: false,
                  )
                : null,
          ),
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
    final offlineDevices = snapshot.devices
        .where(
          (d) => effectiveDevicePresence(d, _now) == DevicePresence.offline,
        )
        .toList(growable: false);
    final onlineDevices = snapshot.devices
        .where((d) => effectiveDevicePresence(d, _now) == DevicePresence.online)
        .toList(growable: false);

    final effectiveGroupBy =
        (!snapshot.hasSiteTags && _groupBy == DeviceGroupBy.site)
        ? DeviceGroupBy.type
        : _groupBy;
    final groups = _groupsFor(snapshot, effectiveGroupBy, activeDevices);
    final typeGroups = effectiveGroupBy == DeviceGroupBy.type
        ? groups
        : _groupsFor(snapshot, DeviceGroupBy.type, activeDevices);
    final networkGroups = effectiveGroupBy == DeviceGroupBy.network
        ? groups
        : _groupsFor(snapshot, DeviceGroupBy.network, activeDevices);
    final maxGroupTotal = groups.fold<int>(
      1,
      (acc, g) => g.totalCount > acc ? g.totalCount : acc,
    );
    final summary = _buildSummarySentence(
      snapshot,
      typeGroups,
      networkGroups,
      _now,
    );

    return RefreshIndicator(
      onRefresh: () => _loadFleet(silent: true),
      child: ListView(
        key: const ValueKey<String>('devices_large_fleet_list'),
        padding: const EdgeInsets.only(bottom: 96),
        children: <Widget>[
          _FleetHeadline(
            snapshot: snapshot,
            summary: summary,
            onTapOffline: snapshot.offlineCount > 0
                ? () => _openGroup(
                    'Offline devices',
                    <DeviceRecord>[...offlineDevices, ...onlineDevices],
                    totalCount: snapshot.offlineCount + snapshot.onlineCount,
                    offlineCount: snapshot.offlineCount,
                    onlineCount: snapshot.onlineCount,
                    initialShowOnline: false,
                    onLoadSegment: _fleetSegmentLoader(),
                  )
                : null,
          ),
          const SizedBox(height: 8),
          WentOfflineWaveChart(buckets: snapshot.wentOffline24h),
          const SizedBox(height: 10),
          const ShiftHairlineDivider(
            indent: ShiftSpacing.side,
            endIndent: ShiftSpacing.side,
          ),
          if (snapshot.onlineCount > 0 ||
              snapshot.unknownCount > 0) ...<Widget>[
            OnlineSummaryRow(
              count: snapshot.onlineCount,
              unknownCount: snapshot.unknownCount,
              onTap: () => _openGroup(
                'Online devices',
                <DeviceRecord>[...onlineDevices, ...offlineDevices],
                totalCount: snapshot.offlineCount + snapshot.onlineCount,
                offlineCount: snapshot.offlineCount,
                onlineCount: snapshot.onlineCount,
                onLoadSegment: _fleetSegmentLoader(),
              ),
            ),
            const ShiftHairlineDivider(
              indent: ShiftSpacing.side,
              endIndent: ShiftSpacing.side,
            ),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ShiftSpacing.side,
              14,
              ShiftSpacing.side,
              8,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: <Widget>[
                Expanded(
                  child: Text(
                    '${formatDeviceCount(snapshot.totalCount)} devices',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ShiftTypography.narrow.section
                        .toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        )
                        .copyWith(fontSize: 21, fontWeight: FontWeight.w700),
                  ),
                ),
                const SizedBox(width: ShiftSpacing.small),
                Text(
                  'seen in the last 30 days',
                  style: ShiftTypography.detail
                      .toTextStyle(
                        color: palette.colors.muted,
                        platform: palette.platform,
                      )
                      .copyWith(fontSize: 13.5),
                ),
              ],
            ),
          ),
          DeviceGroupBySwitcher(
            selected: effectiveGroupBy,
            includeSite: snapshot.hasSiteTags,
            onSelected: (next) => setState(() => _groupBy = next),
          ),
          const SizedBox(height: 4),
          for (var i = 0; i < groups.length; i++) ...<Widget>[
            DeviceGroupBreakdownRow(
              key: ValueKey<String>('device_group_row_${groups[i].id}'),
              group: groups[i],
              maxGroupTotal: maxGroupTotal,
              showIcon: effectiveGroupBy == DeviceGroupBy.type,
              onTap: () => _openBreakdownGroup(groups[i]),
            ),
            if (i < groups.length - 1)
              ShiftHairlineDivider(
                indent: effectiveGroupBy == DeviceGroupBy.type ? 64 : 20,
                endIndent: ShiftSpacing.side,
              ),
          ],
          if (snapshot.notSeen30dCount > 0 || stale30d.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            QuietNotSeenRow(
              count: snapshot.notSeen30dCount > stale30d.length
                  ? snapshot.notSeen30dCount
                  : stale30d.length,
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
}

String? _buildSummarySentence(
  DeviceFleetSnapshot snapshot,
  List<DeviceGroupSummary> typeGroups,
  List<DeviceGroupSummary> networkGroups,
  DateTime fallbackNow,
) {
  if (snapshot.offlineCount <= 0) {
    return null;
  }

  final parts = <String>[];
  final wave = snapshot.wentOffline24h;
  final waveTotal = wave.fold<int>(0, (a, b) => a + b);
  if (waveTotal > 0) {
    var peakVal = 0;
    var peakIdx = -1;
    for (var i = 0; i < wave.length; i++) {
      if (wave[i] > peakVal) {
        peakVal = wave[i];
        peakIdx = i;
      }
    }
    if (peakIdx >= 0 && peakVal >= 2 && wave.length == 24) {
      final ref = (snapshot.asOf ?? fallbackNow).toUtc();
      final peakTime = ref.subtract(Duration(hours: 23 - peakIdx));
      final hh = peakTime.hour.toString().padLeft(2, '0');
      parts.add(
        '${formatDeviceCount(waveTotal)} of them went offline in 24 hours, '
        '${formatDeviceCount(peakVal)} around $hh:00.',
      );
    } else {
      parts.add(
        '${formatDeviceCount(waveTotal)} of them went offline in 24 hours.',
      );
    }
  } else if (typeGroups.isNotEmpty && typeGroups.first.offlineCount > 0) {
    final top = typeGroups.first;
    if (top.offlineCount >= snapshot.offlineCount * 0.5 &&
        top.offlineCount >= 2) {
      parts.add(
        '${formatDeviceCount(top.offlineCount)} of them are '
        '${top.label.toLowerCase()}.',
      );
    } else {
      parts.add(
        'Most are ${top.label.toLowerCase()} '
        '(${formatDeviceCount(top.offlineCount)}).',
      );
    }
  }

  for (final net in networkGroups) {
    if (net.totalCount >= 2 &&
        net.offlineCount == net.totalCount &&
        net.label != 'No address') {
      parts.add(
        'In ${net.label} all ${formatDeviceCount(net.totalCount)} are offline.',
      );
      break;
    }
  }

  if (parts.isEmpty) {
    return null;
  }
  return parts.join(' ');
}

class _FleetHeadline extends StatelessWidget {
  const _FleetHeadline({
    required this.snapshot,
    this.summary,
    this.onTapOffline,
  });

  final DeviceFleetSnapshot snapshot;
  final String? summary;
  final VoidCallback? onTapOffline;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    final headerRow = Padding(
      padding: const EdgeInsets.fromLTRB(
        ShiftSpacing.side,
        10,
        ShiftSpacing.side,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  snapshot.primaryHeadline,
                  key: const ValueKey<String>('devices_headline'),
                  style: ShiftTypography.narrow.verdict
                      .toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      )
                      .copyWith(fontSize: 36, height: 1.05),
                ),
              ),
              if (onTapOffline != null)
                Icon(
                  Icons.chevron_right_rounded,
                  size: 22,
                  color: palette.colors.muted,
                ),
            ],
          ),
          if (summary != null) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              summary!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: ShiftTypography.body
                  .toTextStyle(
                    color: palette.colors.muted,
                    platform: palette.platform,
                  )
                  .copyWith(fontSize: 15, height: 1.28),
            ),
          ],
        ],
      ),
    );

    if (onTapOffline == null) return headerRow;
    return InkWell(
      onTap: onTapOffline,
      splashColor: palette.colors.selected,
      highlightColor: palette.colors.selected,
      child: headerRow,
    );
  }
}

class _RemoteGroupLoaderScreen extends StatefulWidget {
  const _RemoteGroupLoaderScreen({
    required this.title,
    required this.groupBy,
    required this.groupKey,
    required this.rawKeys,
    required this.totalCount,
    required this.offlineCount,
    required this.onlineCount,
    required this.source,
    required this.fallbackDevices,
    required this.now,
    this.initialShowOnline = true,
    this.onOpenDevice,
  });

  final String title;
  final DeviceGroupBy groupBy;
  final String groupKey;
  final List<String> rawKeys;
  final int totalCount;
  final int offlineCount;
  final int onlineCount;
  final SrqlDevicesDataSource source;
  final List<DeviceRecord> fallbackDevices;
  final DateTime now;
  final bool initialShowOnline;
  final ValueChanged<DeviceRecord>? onOpenDevice;

  @override
  State<_RemoteGroupLoaderScreen> createState() =>
      _RemoteGroupLoaderScreenState();
}

class _RemoteGroupLoaderScreenState extends State<_RemoteGroupLoaderScreen> {
  List<DeviceRecord>? _devices;
  String? _error;
  bool _serverAnswered = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  List<DeviceRecord> _matchingFallback() {
    return widget.fallbackDevices
        .where((d) {
          final isOnline =
              effectiveDevicePresence(d, widget.now) == DevicePresence.online;
          return widget.initialShowOnline ? isOnline : !isOnline;
        })
        .toList(growable: false);
  }

  Future<void> _load() async {
    setState(() {
      _devices = null;
      _error = null;
      _serverAnswered = false;
    });
    try {
      final rows = await widget.source.loadGroupDevices(
        groupBy: widget.groupBy,
        groupKey: widget.groupKey,
        rawKeys: widget.rawKeys,
        now: widget.now,
        availability: widget.initialShowOnline ? 'available' : 'unavailable',
      );
      if (!mounted) return;
      final fallback = _matchingFallback();
      setState(() {
        _devices = rows.isNotEmpty ? rows : fallback;
        _serverAnswered = true;
      });
    } catch (err) {
      if (!mounted) return;
      final fallback = _matchingFallback();
      if (fallback.isNotEmpty) {
        setState(() => _devices = fallback);
        return;
      }
      setState(() {
        _error = sanitizeShiftErrorMessage(err.toString());
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final loaded = _devices;
    if (loaded != null) {
      return DeviceGroupScreen(
        title: widget.title,
        devices: loaded,
        now: widget.now,
        dataSource: widget.source,
        totalCount: widget.totalCount,
        offlineCount: widget.offlineCount,
        onlineCount: widget.onlineCount,
        groupBy: widget.groupBy,
        initialShowOnline: widget.initialShowOnline,
        preloadedSegmentOnline: _serverAnswered
            ? widget.initialShowOnline
            : null,
        onLoadSegment: (online) => widget.source.loadGroupDevices(
          groupBy: widget.groupBy,
          groupKey: widget.groupKey,
          rawKeys: widget.rawKeys,
          now: widget.now,
          availability: online ? 'available' : 'unavailable',
        ),
        onOpenDevice: widget.onOpenDevice,
      );
    }

    final palette = ShiftPalette.of(context);
    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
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
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      widget.totalCount > 0
                          ? '${formatDeviceCount(widget.totalCount)} ${widget.title.toLowerCase()}'
                          : widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ShiftTypography.narrow.sheetTitle.toTextStyle(
                        color: palette.colors.ink,
                        platform: palette.platform,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: _error != null
                  ? ShiftErrorView(message: _error!, onRetry: _load)
                  : const _DevicesSkeleton(),
            ),
          ],
        ),
      ),
    );
  }
}

class _DevicesStaleBanner extends StatelessWidget {
  const _DevicesStaleBanner({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final palette = ShiftPalette.of(context);
    return Container(
      key: const ValueKey<String>('devices_stale_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: ShiftSpacing.side,
        vertical: 8,
      ),
      decoration: BoxDecoration(
        color: palette.amberWash,
        border: Border(bottom: BorderSide(color: palette.colors.line)),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.info_outline_rounded,
            size: 16,
            color: palette.status.warning.foreground,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Showing saved view. $message',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: ShiftTypography.caption.toTextStyle(
                color: palette.colors.ink,
                platform: palette.platform,
              ),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: palette.colors.brand,
              minimumSize: const Size(0, 32),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: onRetry,
            child: const Text('Retry'),
          ),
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
